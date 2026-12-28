//! Safe pure-Rust `.tgz` npm tarball extractor with App Store Guideline 2.5.2 binary gating.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use flate2::read::GzDecoder;
use serde::Serialize;
use tar::{Archive, EntryType};

const MAX_TOTAL_EXTRACTED_BYTES: u64 = 500 * 1024 * 1024; // 500 MiB
const MAX_FILE_COUNT: usize = 25_000;
const MIN_RATIO_CHECK_BYTES: u64 = 64 * 1024; // 64 KiB
const MAX_COMPRESSION_RATIO: u64 = 50;
const MAGIC_INSPECT_LIMIT: usize = 65_536;

static STAGING_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ExtractReport {
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    blocked_files: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    wasm_files: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    extracted_files: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    total_bytes: Option<u64>,
}

struct StagingGuard {
    path: PathBuf,
    armed: bool,
}

impl StagingGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StagingGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}

/// Safely extracts `tgz_path` into `dest_dir`.
///
/// Returns `(exit_code, report_json)`:
/// - `0`: success (`status: "ok"`) or optional package skipped due to native code (`status: "skipped_optional"`)
/// - `2`: non-optional package blocked due to native binary code (`status: "blocked_native"`)
/// - `1`: archive validation, zip-bomb, path traversal, or I/O error (`status: "error"`)
pub fn extract_npm_tgz(tgz_path: &Path, dest_dir: &Path, is_optional: bool) -> (i32, String) {
    match extract_impl(tgz_path, dest_dir, is_optional) {
        Ok((code, report)) => {
            let json = serde_json::to_string(&report).unwrap_or_else(|_| "{}".to_string());
            (code, json)
        }
        Err(err_msg) => {
            let report = ExtractReport {
                status: "error",
                reason: Some(err_msg),
                blocked_files: Vec::new(),
                wasm_files: Vec::new(),
                extracted_files: None,
                total_bytes: None,
            };
            let json = serde_json::to_string(&report).unwrap_or_else(|_| "{}".to_string());
            (1, json)
        }
    }
}

fn validate_dest_dir(dest_dir: &Path) -> Result<PathBuf, String> {
    if dest_dir.as_os_str().is_empty() {
        return Err("dest_dir must not be empty".to_string());
    }
    if dest_dir == Path::new("/") {
        return Err("dest_dir must not be filesystem root".to_string());
    }
    let parent = dest_dir
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| "dest_dir must have a valid parent directory".to_string())?;
    fs::create_dir_all(parent).map_err(|e| format!("failed to create parent directory: {e}"))?;
    Ok(parent.to_path_buf())
}

fn make_sibling_temp_dir(parent: &Path, label: &str) -> Result<PathBuf, String> {
    let seq = STAGING_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let dir = parent.join(format!(".vibearbor-{label}-{pid}-{seq}"));
    if dir.exists() {
        let _ = fs::remove_dir_all(&dir);
    }
    fs::create_dir_all(&dir).map_err(|e| format!("failed to create staging dir: {e}"))?;
    Ok(dir)
}

fn validate_tar_rel_path(raw: &Path) -> Result<PathBuf, String> {
    let raw_str = raw.to_string_lossy();
    if raw_str.contains('\0') {
        return Err("tar entry path contains NUL byte".to_string());
    }
    if raw_str.contains('\\') {
        return Err(format!("tar entry path contains backslash: {raw_str}"));
    }

    let mut clean = PathBuf::new();
    for comp in raw.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(part) => {
                let s = part.to_string_lossy();
                if s.contains('\0') {
                    return Err("tar entry component contains NUL byte".to_string());
                }
                clean.push(part);
            }
            Component::ParentDir => {
                return Err(format!("path traversal '..' rejected in tar entry: {raw_str}"));
            }
            Component::RootDir | Component::Prefix(_) => {
                return Err(format!("absolute path rejected in tar entry: {raw_str}"));
            }
        }
    }
    Ok(clean)
}

fn validate_symlink_lexical(
    rel_link_path: &Path,
    target: &Path,
) -> Result<(), String> {
    let target_str = target.to_string_lossy();
    if target_str.is_empty() || target_str.contains('\0') {
        return Err("invalid symlink target".to_string());
    }
    if target.is_absolute() || target_str.starts_with('/') || target_str.starts_with('\\') {
        return Err(format!("absolute symlink target rejected: {target_str}"));
    }

    let mut stack: Vec<std::ffi::OsString> = Vec::new();
    if let Some(parent) = rel_link_path.parent() {
        for comp in parent.components() {
            if let Component::Normal(part) = comp {
                stack.push(part.to_os_string());
            }
        }
    }

    for comp in target.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(part) => stack.push(part.to_os_string()),
            Component::ParentDir => {
                if stack.pop().is_none() {
                    return Err(format!(
                        "escaping symlink rejected: {} -> {}",
                        rel_link_path.display(),
                        target_str
                    ));
                }
            }
            Component::RootDir | Component::Prefix(_) => {
                return Err(format!("absolute symlink target rejected: {target_str}"));
            }
        }
    }
    Ok(())
}

fn is_versioned_so(lower_file_name: &str) -> bool {
    let Some((_, suffix)) = lower_file_name.rsplit_once(".so.") else {
        return false;
    };
    !suffix.is_empty()
        && suffix
            .split('.')
            .all(|seg| !seg.is_empty() && seg.bytes().all(|b| b.is_ascii_digit()))
}

fn has_blocked_native_extension(rel_path: &Path) -> bool {
    let Some(file_name) = rel_path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let lower = file_name.to_ascii_lowercase();
    lower.ends_with(".node")
        || lower.ends_with(".dylib")
        || lower.ends_with(".dll")
        || lower.ends_with(".exe")
        || lower.ends_with(".so")
        || is_versioned_so(&lower)
}

fn is_wasm_extension(rel_path: &Path) -> bool {
    rel_path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("wasm"))
}

fn detect_native_binary_magic(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() < 4 {
        return None;
    }

    let magic4 = [bytes[0], bytes[1], bytes[2], bytes[3]];

    // Mach-O 32/64 little & big endian
    if matches!(
        magic4,
        [0xFE, 0xED, 0xFA, 0xCE]
            | [0xCE, 0xFA, 0xED, 0xFE]
            | [0xFE, 0xED, 0xFA, 0xCF]
            | [0xCF, 0xFA, 0xED, 0xFE]
    ) {
        return Some("Mach-O binary");
    }

    // Mach-O Universal/Fat binary (`CA FE BA BE`, nfat_arch in 1..20)
    if magic4 == [0xCA, 0xFE, 0xBA, 0xBE] && bytes.len() >= 8 {
        let nfat_arch = u32::from_be_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        if (1..20).contains(&nfat_arch) {
            return Some("Mach-O fat binary");
        }
    }

    // ELF (`7F 45 4C 46`)
    if magic4 == [0x7F, 0x45, 0x4C, 0x46] {
        return Some("ELF binary");
    }

    // PE / DLL / EXE (`MZ` + `PE\0\0` at `e_lfanew`)
    if bytes[0] == 0x4D && bytes[1] == 0x5A && bytes.len() >= 64 {
        let e_lfanew = u32::from_le_bytes([bytes[0x3C], bytes[0x3D], bytes[0x3E], bytes[0x3F]]) as usize;
        if let Some(end) = e_lfanew.checked_add(4) {
            if end <= bytes.len() && &bytes[e_lfanew..end] == b"PE\0\0" {
                return Some("PE/COFF binary");
            }
        }
    }

    None
}

fn strip_single_top_level_dir_if_present(
    staging_dir: &Path,
    parent_dir: &Path,
) -> Result<bool, String> {
    let entries: Vec<_> = fs::read_dir(staging_dir)
        .map_err(|e| format!("failed to inspect staging dir: {e}"))?
        .filter_map(Result::ok)
        .collect();

    if entries.len() != 1 {
        return Ok(false);
    }

    let only = &entries[0];
    let Ok(ft) = only.file_type() else {
        return Ok(false);
    };
    if !ft.is_dir() {
        return Ok(false);
    }

    let top_dir = only.path();
    let promoted = make_sibling_temp_dir(parent_dir, "promoted")?;
    let mut promoted_guard = StagingGuard::new(promoted.clone());

    let inner_entries = fs::read_dir(&top_dir)
        .map_err(|e| format!("failed to read top-level package dir: {e}"))?;
    for entry_res in inner_entries {
        let entry = entry_res.map_err(|e| format!("failed to iterate top-level dir: {e}"))?;
        let target = promoted.join(entry.file_name());
        fs::rename(entry.path(), &target)
            .map_err(|e| format!("failed to promote tarball entry: {e}"))?;
    }

    fs::remove_dir_all(staging_dir)
        .map_err(|e| format!("failed to clean pre-promoted staging dir: {e}"))?;
    fs::rename(&promoted, staging_dir)
        .map_err(|e| format!("failed to move promoted staging dir: {e}"))?;
    promoted_guard.disarm();
    Ok(true)
}

/// Walks every path component from `staging_dir` through `rel_dir` using
/// `fs::symlink_metadata`, rejecting any symlink or non-directory ancestor
/// before creating missing directories.
fn ensure_safe_dir(staging_dir: &Path, rel_dir: &Path) -> Result<PathBuf, String> {
    let root_meta = fs::symlink_metadata(staging_dir)
        .map_err(|e| format!("failed to stat staging dir: {e}"))?;
    if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
        return Err("staging dir is not a real directory".to_string());
    }

    let mut cur = staging_dir.to_path_buf();
    for comp in rel_dir.components() {
        match comp {
            Component::CurDir => continue,
            Component::Normal(part) => {
                cur.push(part);
                match fs::symlink_metadata(&cur) {
                    Ok(meta) => {
                        if meta.file_type().is_symlink() {
                            return Err(format!(
                                "refusing to traverse symlink ancestor: {}",
                                rel_dir.display()
                            ));
                        }
                        if !meta.is_dir() {
                            return Err(format!(
                                "non-directory ancestor rejected: {}",
                                rel_dir.display()
                            ));
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        fs::create_dir(&cur)
                            .map_err(|err| format!("failed to create directory: {err}"))?;
                    }
                    Err(e) => {
                        return Err(format!("failed to stat directory ancestor: {e}"));
                    }
                }
            }
            _ => {
                return Err(format!(
                    "invalid path component in staging dir: {}",
                    rel_dir.display()
                ));
            }
        }
    }
    Ok(cur)
}

/// Ensures all existing ancestors of `rel_path` inside `staging_dir` are real
/// directories (not symlinks), creates missing parent directories, and returns
/// the resolved leaf path.
fn prepare_safe_leaf_path(staging_dir: &Path, rel_path: &Path) -> Result<PathBuf, String> {
    let leaf = rel_path
        .file_name()
        .ok_or_else(|| format!("tar entry missing file name: {}", rel_path.display()))?;
    let parent_dir = match rel_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        Some(parent) => ensure_safe_dir(staging_dir, parent)?,
        None => {
            let root_meta = fs::symlink_metadata(staging_dir)
                .map_err(|e| format!("failed to stat staging dir: {e}"))?;
            if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
                return Err("staging dir is not a real directory".to_string());
            }
            staging_dir.to_path_buf()
        }
    };
    Ok(parent_dir.join(leaf))
}

fn verify_no_escaping_symlinks(root: &Path, current: &Path) -> Result<(), String> {
    for entry_res in fs::read_dir(current).map_err(|e| format!("symlink audit failed: {e}"))? {
        let entry = entry_res.map_err(|e| format!("symlink audit entry failed: {e}"))?;
        let path = entry.path();
        let ft = entry
            .file_type()
            .map_err(|e| format!("symlink audit filetype failed: {e}"))?;
        if ft.is_symlink() {
            let rel = path.strip_prefix(root).unwrap_or(&path);
            let target =
                fs::read_link(&path).map_err(|e| format!("failed to read symlink: {e}"))?;
            validate_symlink_lexical(rel, &target)?;
        } else if ft.is_dir() {
            verify_no_escaping_symlinks(root, &path)?;
        }
    }
    Ok(())
}

fn extract_impl(
    tgz_path: &Path,
    dest_dir: &Path,
    is_optional: bool,
) -> Result<(i32, ExtractReport), String> {
    let meta = fs::metadata(tgz_path)
        .map_err(|e| format!("failed to stat tarball '{}': {e}", tgz_path.display()))?;
    if !meta.is_file() {
        return Err(format!("tarball '{}' is not a regular file", tgz_path.display()));
    }
    let compressed_size = meta.len().max(1);

    let parent_dir = validate_dest_dir(dest_dir)?;
    let staging_dir = make_sibling_temp_dir(&parent_dir, "staging")?;
    let mut staging_guard = StagingGuard::new(staging_dir.clone());

    let file = File::open(tgz_path)
        .map_err(|e| format!("failed to open tarball '{}': {e}", tgz_path.display()))?;
    let gz = GzDecoder::new(file);
    let mut archive = Archive::new(gz);

    let mut total_extracted: u64 = 0;
    let mut entry_count: usize = 0;
    let mut extracted_files: usize = 0;
    let mut blocked_files: Vec<String> = Vec::new();
    let mut wasm_files: Vec<String> = Vec::new();
    let mut pending_symlinks: Vec<(PathBuf, PathBuf)> = Vec::new();

    let entries = archive
        .entries()
        .map_err(|e| format!("failed to read tar entries: {e}"))?;

    for entry_res in entries {
        let mut entry = entry_res.map_err(|e| format!("corrupt tar entry: {e}"))?;
        entry_count += 1;
        if entry_count > MAX_FILE_COUNT {
            return Err(format!("tarball exceeds maximum entry count ({MAX_FILE_COUNT})"));
        }

        let header = entry.header();
        let entry_type = header.entry_type();
        let mode = header.mode().unwrap_or(0o644);

        // Reject setuid (0o4000) and setgid (0o2000) bits.
        if (mode & 0o6000) != 0 {
            return Err("tar entry with setuid/setgid bit rejected".to_string());
        }

        let raw_path = entry
            .path()
            .map_err(|e| format!("invalid tar entry path: {e}"))?
            .into_owned();
        let rel_path = validate_tar_rel_path(&raw_path)?;

        // Reject hardlinks, device nodes, FIFOs, and unknown special types.
        match entry_type {
            EntryType::Regular | EntryType::Continuous => {
                if rel_path.as_os_str().is_empty() {
                    continue;
                }
            }
            EntryType::Directory => {
                if !rel_path.as_os_str().is_empty() {
                    ensure_safe_dir(&staging_dir, &rel_path)?;
                }
                continue;
            }
            EntryType::Symlink => {
                if rel_path.as_os_str().is_empty() {
                    return Err("symlink entry has empty path".to_string());
                }
                let link_target = entry
                    .link_name()
                    .map_err(|e| format!("invalid symlink target: {e}"))?
                    .ok_or_else(|| "symlink entry missing target".to_string())?;
                validate_symlink_lexical(&rel_path, &link_target)?;
                pending_symlinks.push((rel_path, link_target.into_owned()));
                continue;
            }
            EntryType::Link => {
                return Err(format!("hardlink rejected in tar entry: {}", rel_path.display()));
            }
            EntryType::Char | EntryType::Block => {
                return Err(format!("device node rejected in tar entry: {}", rel_path.display()));
            }
            EntryType::Fifo => {
                return Err(format!("FIFO rejected in tar entry: {}", rel_path.display()));
            }
            other => {
                return Err(format!(
                    "unsupported tar entry type ({other:?}) in {}",
                    rel_path.display()
                ));
            }
        }

        let declared_size = entry.header().size().unwrap_or(0);
        if total_extracted.saturating_add(declared_size) > MAX_TOTAL_EXTRACTED_BYTES {
            return Err(format!(
                "tarball exceeds maximum extracted size ({MAX_TOTAL_EXTRACTED_BYTES} bytes)"
            ));
        }

        let dest_file = prepare_safe_leaf_path(&staging_dir, &rel_path)?;
        match fs::symlink_metadata(&dest_file) {
            Ok(leaf_meta) => {
                if leaf_meta.file_type().is_symlink() {
                    return Err(format!(
                        "refusing to write through existing symlink: {}",
                        rel_path.display()
                    ));
                }
                if leaf_meta.is_dir() {
                    return Err(format!(
                        "refusing to overwrite directory with file: {}",
                        rel_path.display()
                    ));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                return Err(format!(
                    "failed to stat target file '{}': {e}",
                    rel_path.display()
                ));
            }
        }

        // Stream file contents while enforcing zip-bomb limits and capturing leading magic bytes.
        let mut out = File::create(&dest_file)
            .map_err(|e| format!("failed to create file '{}': {e}", rel_path.display()))?;
        let mut magic_buf = Vec::with_capacity(MAGIC_INSPECT_LIMIT.min(declared_size as usize + 64));
        let mut buf = [0u8; 16_384];
        loop {
            let n = entry
                .read(&mut buf)
                .map_err(|e| format!("failed reading tar entry '{}': {e}", rel_path.display()))?;
            if n == 0 {
                break;
            }

            total_extracted = total_extracted.saturating_add(n as u64);
            if total_extracted > MAX_TOTAL_EXTRACTED_BYTES {
                return Err(format!(
                    "tarball exceeds maximum extracted size ({MAX_TOTAL_EXTRACTED_BYTES} bytes)"
                ));
            }
            if total_extracted > MIN_RATIO_CHECK_BYTES
                && total_extracted > compressed_size.saturating_mul(MAX_COMPRESSION_RATIO)
            {
                return Err(format!(
                    "tarball exceeds maximum compression ratio ({MAX_COMPRESSION_RATIO}x)"
                ));
            }

            if magic_buf.len() < MAGIC_INSPECT_LIMIT {
                let take = (MAGIC_INSPECT_LIMIT - magic_buf.len()).min(n);
                magic_buf.extend_from_slice(&buf[..take]);
            }

            out.write_all(&buf[..n])
                .map_err(|e| format!("failed writing file '{}': {e}", rel_path.display()))?;
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let safe_mode = (mode & 0o755) | 0o600;
            let _ = fs::set_permissions(&dest_file, fs::Permissions::from_mode(safe_mode));
        }

        let rel_display = rel_path.to_string_lossy().replace('\\', "/");
        if has_blocked_native_extension(&rel_path)
            || detect_native_binary_magic(&magic_buf).is_some()
        {
            blocked_files.push(rel_display);
        } else if is_wasm_extension(&rel_path) {
            wasm_files.push(rel_display);
        }

        extracted_files += 1;
    }

    // Second pass: create validated symlinks only after directories and regular files are extracted,
    // verifying every ancestor and leaf target via `symlink_metadata`.
    for (rel_path, link_target) in pending_symlinks {
        let dest_link = prepare_safe_leaf_path(&staging_dir, &rel_path)?;
        match fs::symlink_metadata(&dest_link) {
            Ok(leaf_meta) => {
                if leaf_meta.file_type().is_symlink() {
                    return Err(format!(
                        "refusing to overwrite existing symlink: {}",
                        rel_path.display()
                    ));
                }
                return Err(format!(
                    "refusing to replace existing entry with symlink: {}",
                    rel_path.display()
                ));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                return Err(format!(
                    "failed to stat symlink destination '{}': {e}",
                    rel_path.display()
                ));
            }
        }
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(link_target.as_os_str(), &dest_link)
                .map_err(|e| format!("failed to create symlink: {e}"))?;
        }
        #[cfg(not(unix))]
        {
            let _ = (&link_target, &dest_link);
        }
    }

    // Strip single top-level directory (`package/` or `<name>-<version>/`) if present.
    let stripped = strip_single_top_level_dir_if_present(&staging_dir, &parent_dir)?;
    // Re-audit symlinks against the final root (especially important after stripping top-level dir).
    verify_no_escaping_symlinks(&staging_dir, &staging_dir)?;

    // Normalize display paths if a top-level dir was stripped so reports show clean package paths.
    let normalize_report_list = |items: Vec<String>| -> Vec<String> {
        if !stripped {
            return items;
        }
        items
            .into_iter()
            .map(|p| {
                p.split_once('/')
                    .map(|(_, rest)| rest.to_string())
                    .unwrap_or(p)
            })
            .collect()
    };
    let blocked_files = normalize_report_list(blocked_files);
    let wasm_files = normalize_report_list(wasm_files);

    if !blocked_files.is_empty() {
        // StagingGuard drops and removes `staging_dir`.
        if is_optional {
            return Ok((
                0,
                ExtractReport {
                    status: "skipped_optional",
                    reason: Some(format!(
                        "optional package skipped: native binary code blocked ({} file(s))",
                        blocked_files.len()
                    )),
                    blocked_files,
                    wasm_files,
                    extracted_files: None,
                    total_bytes: None,
                },
            ));
        }
        return Ok((
            2,
            ExtractReport {
                status: "blocked_native",
                reason: Some(format!(
                    "App Store Guideline 2.5.2 gate blocked {} native binary file(s)",
                    blocked_files.len()
                )),
                blocked_files,
                wasm_files,
                extracted_files: None,
                total_bytes: None,
            },
        ));
    }

    // Atomically move staging_dir into dest_dir.
    if dest_dir.exists() {
        let backup = parent_dir.join(format!(
            ".vibearbor-old-{}-{}",
            std::process::id(),
            STAGING_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        fs::rename(dest_dir, &backup)
            .map_err(|e| format!("failed to move existing dest_dir aside: {e}"))?;
        if let Err(err) = fs::rename(&staging_dir, dest_dir) {
            let _ = fs::rename(&backup, dest_dir);
            return Err(format!("failed to rename staging dir into dest_dir: {err}"));
        }
        let _ = fs::remove_dir_all(&backup);
    } else {
        fs::rename(&staging_dir, dest_dir)
            .map_err(|e| format!("failed to rename staging dir into dest_dir: {e}"))?;
    }
    staging_guard.disarm();

    Ok((
        0,
        ExtractReport {
            status: "ok",
            reason: None,
            blocked_files: Vec::new(),
            wasm_files,
            extracted_files: Some(extracted_files),
            total_bytes: Some(total_extracted),
        },
    ))
}
