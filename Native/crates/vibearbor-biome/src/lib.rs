//! VibeArbor iOS native Biome v2.6.12 FFI crate.
//!
//! Exposes a panic-safe C ABI matching `Native/include-biome/vibearbor_biome_ffi.h`.

use std::collections::HashSet;
use std::ffi::{CStr, CString, c_char};
use std::fs;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Component, Path, PathBuf};
use std::ptr;
use std::str::FromStr;
use std::sync::Arc;

use biome_analyze::RuleCategoriesBuilder;
use biome_configuration::Configuration;
use biome_configuration::analyzer::AnalyzerSelector;
use biome_deserialize::json::deserialize_from_json_str;
use biome_diagnostics::{Diagnostic as _, PrintDescription, Severity};
use biome_fs::{BiomePath, MemoryFileSystem};
use biome_json_parser::JsonParserOptions;
use biome_service::Workspace;
use biome_service::workspace::{
    ChangeFileParams, CloseFileParams, CloseProjectParams, FileContent, FixFileMode,
    FixFileParams, FormatFileParams, OpenFileParams, OpenProjectParams, PullDiagnosticsParams,
    UpdateSettingsParams,
};
use serde::{Deserialize, Serialize};

const BIOME_VERSION: &[u8] = b"2.6.12-vibearbor-native\0";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BiomeDiagnosticItem {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_path: Option<String>,
    pub line: usize,
    pub column: usize,
    pub severity: String,
    pub rule: String,
    pub message: String,
    pub category: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct CheckFileResponse {
    formatted_code: String,
    changed: bool,
    diagnostics: Vec<BiomeDiagnosticItem>,
    fixed_count: usize,
    error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct TransformFileResponse {
    formatted_code: String,
    changed: bool,
    error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct CheckProjectResponse {
    checked_files: usize,
    changed_files: usize,
    error_count: usize,
    warning_count: usize,
    diagnostics: Vec<BiomeDiagnosticItem>,
    changed_paths: Vec<String>,
    error: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CheckProjectOptions {
    #[serde(default = "default_mode")]
    mode: String,
    #[serde(default)]
    paths: Option<Vec<String>>,
    #[serde(default)]
    write: bool,
    #[serde(rename = "unsafe", default)]
    unsafe_fixes: bool,
    #[serde(default)]
    diagnostic_level: Option<String>,
    #[serde(default)]
    config_path: Option<String>,
}

fn default_mode() -> String {
    "check".to_string()
}

fn into_c_string_ptr(s: &str) -> *mut c_char {
    let sanitized = if s.contains('\0') {
        s.replace('\0', "")
    } else {
        s.to_owned()
    };
    match CString::new(sanitized) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

unsafe fn read_required_c_str<'a>(ptr: *const c_char, label: &str) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err(format!("null pointer for required argument '{label}'"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| format!("invalid UTF-8 in argument '{label}'"))
}

unsafe fn read_optional_c_str<'a>(ptr: *const c_char, label: &str) -> Result<Option<&'a str>, String> {
    if ptr.is_null() {
        return Ok(None);
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(Some)
        .map_err(|_| format!("invalid UTF-8 in argument '{label}'"))
}

fn parse_configuration_str(json_str: &str, source_label: &str) -> Result<Configuration, String> {
    let trimmed = json_str.trim();
    if trimmed.is_empty() {
        return Ok(Configuration::default());
    }
    let parser_options = JsonParserOptions::default()
        .with_allow_comments()
        .with_allow_trailing_commas();
    let deserialized = deserialize_from_json_str::<Configuration>(trimmed, parser_options, source_label);
    if deserialized.has_errors() {
        let messages: Vec<String> = deserialized
            .into_diagnostics()
            .into_iter()
            .map(|diag| PrintDescription(&diag).to_string())
            .collect();
        return Err(format!("Invalid Biome configuration ({source_label}): {}", messages.join("; ")));
    }
    Ok(deserialized.into_deserialized().unwrap_or_default())
}

fn load_configuration(config_json_or_path: Option<&str>) -> Result<Configuration, String> {
    let Some(raw) = config_json_or_path.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(Configuration::default());
    };
    if raw.contains('\0') {
        return Err("Invalid Biome config path: contains NUL byte".to_string());
    }
    if raw.starts_with('{') {
        return parse_configuration_str(raw, "inline-biome.json");
    }
    if path_has_parent_traversal(raw) {
        return Err(format!(
            "Sandbox violation: Biome config path '{raw}' contains '..' traversal"
        ));
    }
    let canonical = fs::canonicalize(raw)
        .map_err(|err| format!("Failed to resolve Biome config at '{raw}': {err}"))?;
    if !canonical.is_file() {
        return Err(format!("Biome config path '{raw}' is not a regular file"));
    }
    if is_skipped_path(&canonical) {
        return Err(format!(
            "Sandbox violation: refusing Biome config inside restricted directory '{raw}'"
        ));
    }
    let contents = fs::read_to_string(&canonical)
        .map_err(|err| format!("Failed to read Biome config at '{raw}': {err}"))?;
    parse_configuration_str(&contents, &canonical.to_string_lossy())
}

fn normalize_virtual_workspace_paths(file_path: &str) -> (String, String) {
    let normalized = file_path.replace('\\', "/");
    if normalized.starts_with('/') {
        let path = Path::new(&normalized);
        let parent = path
            .parent()
            .and_then(|p| p.to_str())
            .filter(|p| !p.is_empty())
            .unwrap_or("/");
        (parent.to_string(), normalized)
    } else {
        let stripped = normalized.trim_start_matches("./");
        let full = format!("/workspace/{stripped}");
        ("/workspace".to_string(), full)
    }
}

fn open_virtual_workspace(
    project_root: &str,
    file_path: &str,
    source: &str,
    configuration: Configuration,
) -> Result<(Box<dyn Workspace>, biome_service::workspace::ProjectKey, BiomePath), String> {
    let fs = Arc::new(MemoryFileSystem::default());
    let workspace = biome_service::workspace::server(fs, None);
    let project_result = workspace
        .open_project(OpenProjectParams {
            path: BiomePath::new(project_root),
            open_uninitialized: true,
        })
        .map_err(|err| format!("Biome open_project failed: {err}"))?;
    let project_key = project_result.project_key;

    workspace
        .update_settings(UpdateSettingsParams {
            project_key,
            configuration,
            workspace_directory: Some(BiomePath::new(project_root)),
            extended_configurations: vec![],
            module_graph_resolution_kind: Default::default(),
        })
        .map_err(|err| format!("Biome update_settings failed: {err}"))?;

    let biome_path = BiomePath::new(file_path);
    workspace
        .open_file(OpenFileParams {
            project_key,
            path: biome_path.clone(),
            content: FileContent::from_client(source),
            document_file_source: None,
            persist_node_cache: false,
            inline_config: None,
            editor_features: None,
        })
        .map_err(|err| format!("Biome open_file failed: {err}"))?;

    Ok((workspace, project_key, biome_path))
}

fn byte_offset_to_line_col(source: &str, byte_offset: usize) -> (usize, usize) {
    let clamped = byte_offset.min(source.len());
    let prefix = &source[..clamped];
    let mut line = 1usize;
    let mut last_newline_idx = 0usize;
    for (idx, b) in prefix.bytes().enumerate() {
        if b == b'\n' {
            line += 1;
            last_newline_idx = idx + 1;
        }
    }
    let col = prefix[last_newline_idx..].chars().count() + 1;
    (line, col)
}

fn severity_label(severity: Severity) -> &'static str {
    match severity {
        Severity::Fatal | Severity::Error => "error",
        Severity::Warning => "warning",
        Severity::Information | Severity::Hint => "info",
    }
}

fn convert_diagnostic(
    diag: &biome_diagnostics::serde::Diagnostic,
    source: &str,
    file_path: Option<&str>,
) -> BiomeDiagnosticItem {
    let (line, column) = diag
        .location()
        .span
        .map(|span| byte_offset_to_line_col(source, usize::from(span.start())))
        .unwrap_or((1, 1));

    let rule_name = diag
        .category()
        .map(|cat| cat.name().to_string())
        .unwrap_or_else(|| "biome".to_string());

    let category = rule_name
        .split('/')
        .next()
        .unwrap_or("biome")
        .to_string();

    let message = PrintDescription(diag).to_string();

    BiomeDiagnosticItem {
        file_path: file_path.map(ToString::to_string),
        line,
        column,
        severity: severity_label(diag.severity()).to_string(),
        rule: rule_name,
        message,
        category,
    }
}

fn is_supported_biome_extension(path: &Path) -> bool {
    let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "js" | "jsx" | "mjs" | "cjs" | "ts" | "tsx" | "mts" | "cts" | "json" | "jsonc" | "css" | "html"
    )
}

fn check_file_impl(
    source: &str,
    file_path: &str,
    config_json_or_path: Option<&str>,
    apply_fixes: bool,
    unsafe_fixes: bool,
) -> CheckFileResponse {
    let config = match load_configuration(config_json_or_path) {
        Ok(c) => c,
        Err(err) => {
            return CheckFileResponse {
                formatted_code: source.to_string(),
                changed: false,
                diagnostics: vec![],
                fixed_count: 0,
                error: Some(err),
            };
        }
    };

    let (project_root, virtual_path) = normalize_virtual_workspace_paths(file_path);
    let (workspace, project_key, biome_path) =
        match open_virtual_workspace(&project_root, &virtual_path, source, config) {
            Ok(v) => v,
            Err(err) => {
                return CheckFileResponse {
                    formatted_code: source.to_string(),
                    changed: false,
                    diagnostics: vec![],
                    fixed_count: 0,
                    error: Some(err),
                };
            }
        };

    let mut current_code = source.to_string();
    let mut fixed_count = 0usize;

    if apply_fixes {
        let fix_mode = if unsafe_fixes {
            FixFileMode::SafeAndUnsafeFixes
        } else {
            FixFileMode::SafeFixes
        };
        match workspace.fix_file(FixFileParams {
            project_key,
            path: biome_path.clone(),
            fix_file_mode: fix_mode,
            should_format: true,
            only: vec![],
            skip: vec![],
            enabled_rules: vec![],
            rule_categories: RuleCategoriesBuilder::default()
                .with_syntax()
                .with_lint()
                .with_assist()
                .build(),
            suppression_reason: None,
            inline_config: None,
        }) {
            Ok(res) => {
                fixed_count = res.actions.len();
                if res.code != current_code {
                    current_code = res.code;
                    let _ = workspace.change_file(ChangeFileParams {
                        project_key,
                        path: biome_path.clone(),
                        content: current_code.clone(),
                        version: 1,
                        inline_config: None,
                        editor_features: None,
                    });
                }
            }
            Err(_) => {
                // Fall through and report diagnostics on unmodified source.
            }
        }
    } else if let Ok(printed) = workspace.format_file(FormatFileParams {
        project_key,
        path: biome_path.clone(),
        inline_config: None,
    }) {
        current_code = printed.into_code();
    }

    let diagnostics = match workspace.pull_diagnostics(PullDiagnosticsParams {
        project_key,
        path: biome_path.clone(),
        categories: RuleCategoriesBuilder::default()
            .with_syntax()
            .with_lint()
            .with_assist()
            .build(),
        only: vec![],
        skip: vec![],
        enabled_rules: vec![],
        include_code_fix: false,
        inline_config: None,
        max_diagnostics: None,
        diagnostic_level: Severity::Hint,
        enforce_assist: false,
    }) {
        Ok(res) => res
            .diagnostics
            .iter()
            .map(|d| convert_diagnostic(d, &current_code, None))
            .collect(),
        Err(err) => {
            let _ = workspace.close_file(CloseFileParams {
                project_key,
                path: biome_path,
            });
            let _ = workspace.close_project(CloseProjectParams { project_key });
            return CheckFileResponse {
                formatted_code: current_code.clone(),
                changed: current_code != source,
                diagnostics: vec![],
                fixed_count,
                error: Some(format!("Biome pull_diagnostics failed: {err}")),
            };
        }
    };

    let _ = workspace.close_file(CloseFileParams {
        project_key,
        path: biome_path,
    });
    let _ = workspace.close_project(CloseProjectParams { project_key });

    let changed = current_code != source;
    CheckFileResponse {
        formatted_code: current_code,
        changed,
        diagnostics,
        fixed_count,
        error: None,
    }
}

fn format_file_impl(
    source: &str,
    file_path: &str,
    config_json_or_path: Option<&str>,
) -> TransformFileResponse {
    let config = match load_configuration(config_json_or_path) {
        Ok(c) => c,
        Err(err) => {
            return TransformFileResponse {
                formatted_code: source.to_string(),
                changed: false,
                error: Some(err),
            };
        }
    };

    let (project_root, virtual_path) = normalize_virtual_workspace_paths(file_path);
    let (workspace, project_key, biome_path) =
        match open_virtual_workspace(&project_root, &virtual_path, source, config) {
            Ok(v) => v,
            Err(err) => {
                return TransformFileResponse {
                    formatted_code: source.to_string(),
                    changed: false,
                    error: Some(err),
                };
            }
        };

    let result = workspace.format_file(FormatFileParams {
        project_key,
        path: biome_path.clone(),
        inline_config: None,
    });

    let _ = workspace.close_file(CloseFileParams {
        project_key,
        path: biome_path,
    });
    let _ = workspace.close_project(CloseProjectParams { project_key });

    match result {
        Ok(printed) => {
            let formatted = printed.into_code();
            let changed = formatted != source;
            TransformFileResponse {
                formatted_code: formatted,
                changed,
                error: None,
            }
        }
        Err(err) => TransformFileResponse {
            formatted_code: source.to_string(),
            changed: false,
            error: Some(format!("Biome format_file failed: {err}")),
        },
    }
}

fn organize_imports_impl(
    source: &str,
    file_path: &str,
    config_json_or_path: Option<&str>,
) -> TransformFileResponse {
    let config = match load_configuration(config_json_or_path) {
        Ok(c) => c,
        Err(err) => {
            return TransformFileResponse {
                formatted_code: source.to_string(),
                changed: false,
                error: Some(err),
            };
        }
    };

    let selector = match AnalyzerSelector::from_str("assist/source/organizeImports") {
        Ok(s) => s,
        Err(err) => {
            return TransformFileResponse {
                formatted_code: source.to_string(),
                changed: false,
                error: Some(format!("Failed to build organizeImports selector: {err}")),
            };
        }
    };

    let (project_root, virtual_path) = normalize_virtual_workspace_paths(file_path);
    let (workspace, project_key, biome_path) =
        match open_virtual_workspace(&project_root, &virtual_path, source, config) {
            Ok(v) => v,
            Err(err) => {
                return TransformFileResponse {
                    formatted_code: source.to_string(),
                    changed: false,
                    error: Some(err),
                };
            }
        };

    let result = workspace.fix_file(FixFileParams {
        project_key,
        path: biome_path.clone(),
        fix_file_mode: FixFileMode::SafeFixes,
        should_format: false,
        only: vec![selector.clone()],
        skip: vec![],
        enabled_rules: vec![selector],
        rule_categories: RuleCategoriesBuilder::default().with_assist().build(),
        suppression_reason: None,
        inline_config: None,
    });

    let _ = workspace.close_file(CloseFileParams {
        project_key,
        path: biome_path,
    });
    let _ = workspace.close_project(CloseProjectParams { project_key });

    match result {
        Ok(fixed) => {
            let changed = fixed.code != source;
            TransformFileResponse {
                formatted_code: fixed.code,
                changed,
                error: None,
            }
        }
        Err(err) => TransformFileResponse {
            formatted_code: source.to_string(),
            changed: false,
            error: Some(format!("Biome organize_imports failed: {err}")),
        },
    }
}

fn path_has_parent_traversal(raw_path: &str) -> bool {
    Path::new(raw_path)
        .components()
        .any(|c| matches!(c, Component::ParentDir))
}

fn is_skipped_path(path: &Path) -> bool {
    let mut saw_internal = false;
    for component in path.components() {
        if let Component::Normal(os_str) = component {
            let part = os_str.to_string_lossy();
            if part.eq_ignore_ascii_case(".git") || part.eq_ignore_ascii_case("node_modules") {
                return true;
            }
            if saw_internal && part.eq_ignore_ascii_case("db") {
                return true;
            }
            saw_internal = part.eq_ignore_ascii_case("VibeArborInternal.noindex");
        }
    }
    false
}

fn is_inside_canonical_root(candidate: &Path, canonical_root: &Path) -> bool {
    candidate == canonical_root || candidate.starts_with(canonical_root)
}

fn resolve_explicit_target_inside_root(
    raw_target: &str,
    canonical_root: &Path,
) -> Result<PathBuf, String> {
    if path_has_parent_traversal(raw_target) {
        return Err(format!(
            "Sandbox violation: path '{raw_target}' contains '..' traversal"
        ));
    }
    let joined = if Path::new(raw_target).is_absolute() {
        PathBuf::from(raw_target)
    } else {
        canonical_root.join(raw_target)
    };
    let canonical_target = fs::canonicalize(&joined).map_err(|err| {
        format!("Sandbox violation or missing path '{raw_target}': {err}")
    })?;
    if !is_inside_canonical_root(&canonical_target, canonical_root) {
        return Err(format!(
            "Sandbox violation: path '{raw_target}' resolves outside workspace root"
        ));
    }
    if is_skipped_path(&canonical_target) {
        return Err(format!(
            "Refusing restricted directory target '{raw_target}'"
        ));
    }
    Ok(canonical_target)
}

fn collect_project_files(
    dir: &Path,
    canonical_root: &Path,
    visited_dirs: &mut HashSet<PathBuf>,
    out_files: &mut Vec<PathBuf>,
) -> Result<(), String> {
    let canon_dir = fs::canonicalize(dir)
        .map_err(|err| format!("Failed to canonicalize directory '{}': {err}", dir.display()))?;
    if !is_inside_canonical_root(&canon_dir, canonical_root) || is_skipped_path(&canon_dir) {
        return Ok(());
    }
    if !visited_dirs.insert(canon_dir.clone()) {
        return Ok(());
    }

    let entries = fs::read_dir(&canon_dir)
        .map_err(|err| format!("Failed to read directory '{}': {err}", canon_dir.display()))?;

    let mut sorted_entries: Vec<fs::DirEntry> = entries.filter_map(Result::ok).collect();
    sorted_entries.sort_by_key(|e| e.file_name());

    for entry in sorted_entries {
        let entry_path = entry.path();
        if is_skipped_path(&entry_path) {
            continue;
        }
        let Ok(symlink_meta) = fs::symlink_metadata(&entry_path) else {
            continue;
        };
        if symlink_meta.file_type().is_symlink() {
            let Ok(resolved) = fs::canonicalize(&entry_path) else {
                // Broken symlink or unreadable target -> skip safely
                continue;
            };
            if !is_inside_canonical_root(&resolved, canonical_root) || is_skipped_path(&resolved) {
                // Refuse symlink escaping root_dir
                continue;
            }
            if resolved.is_dir() {
                collect_project_files(&resolved, canonical_root, visited_dirs, out_files)?;
            } else if resolved.is_file() && is_supported_biome_extension(&resolved) {
                out_files.push(resolved);
            }
            continue;
        }

        if symlink_meta.is_dir() {
            collect_project_files(&entry_path, canonical_root, visited_dirs, out_files)?;
        } else if symlink_meta.is_file() && is_supported_biome_extension(&entry_path) {
            out_files.push(entry_path);
        }
    }
    Ok(())
}

fn discover_biome_config(
    canonical_root: &Path,
    explicit_config: Option<&str>,
) -> Result<Configuration, String> {
    if let Some(raw_cfg) = explicit_config.map(str::trim).filter(|s| !s.is_empty()) {
        if raw_cfg.starts_with('{') {
            return parse_configuration_str(raw_cfg, "inline-biome.json");
        }
        let cfg_path = resolve_explicit_target_inside_root(raw_cfg, canonical_root)?;
        let contents = fs::read_to_string(&cfg_path)
            .map_err(|err| format!("Failed to read Biome config '{}': {err}", cfg_path.display()))?;
        return parse_configuration_str(&contents, &cfg_path.to_string_lossy());
    }

    for name in ["biome.json", "biome.jsonc"] {
        let candidate = canonical_root.join(name);
        if candidate.exists() {
            if let Ok(resolved) = fs::canonicalize(&candidate)
                && is_inside_canonical_root(&resolved, canonical_root)
                && resolved.is_file()
            {
                let contents = fs::read_to_string(&resolved).map_err(|err| {
                    format!("Failed to read '{}': {err}", resolved.display())
                })?;
                return parse_configuration_str(&contents, &resolved.to_string_lossy());
            }
        }
    }

    Ok(Configuration::default())
}

fn parse_diagnostic_level(raw: Option<&str>) -> Severity {
    match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("error") => Severity::Error,
        Some("warn") | Some("warning") => Severity::Warning,
        _ => Severity::Hint,
    }
}

fn check_project_impl(root_dir: &str, options_json: &str) -> CheckProjectResponse {
    let empty_err = |msg: String| CheckProjectResponse {
        checked_files: 0,
        changed_files: 0,
        error_count: 0,
        warning_count: 0,
        diagnostics: vec![],
        changed_paths: vec![],
        error: Some(msg),
    };

    let canonical_root = match fs::canonicalize(root_dir) {
        Ok(p) if p.is_dir() => p,
        Ok(_) => return empty_err(format!("Workspace root '{root_dir}' is not a directory")),
        Err(err) => return empty_err(format!("Failed to resolve workspace root '{root_dir}': {err}")),
    };

    let options: CheckProjectOptions = if options_json.trim().is_empty() {
        CheckProjectOptions::default()
    } else {
        match serde_json::from_str(options_json) {
            Ok(opts) => opts,
            Err(err) => return empty_err(format!("Invalid options_json: {err}")),
        }
    };

    let mode = options.mode.trim().to_ascii_lowercase();
    if !matches!(mode.as_str(), "check" | "lint" | "format" | "ci") {
        return empty_err(format!("Unsupported Biome mode '{}'", options.mode));
    }

    let allow_write = options.write && mode != "ci";
    let min_severity = parse_diagnostic_level(options.diagnostic_level.as_deref());

    let configuration = match discover_biome_config(&canonical_root, options.config_path.as_deref()) {
        Ok(c) => c,
        Err(err) => return empty_err(err),
    };

    let mut target_files: Vec<PathBuf> = Vec::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::new();
    if let Some(paths) = options.paths.as_ref().filter(|p| !p.is_empty()) {
        for raw_target in paths {
            let resolved = match resolve_explicit_target_inside_root(raw_target, &canonical_root) {
                Ok(p) => p,
                Err(err) => return empty_err(err),
            };
            if resolved.is_dir() {
                if let Err(err) = collect_project_files(
                    &resolved,
                    &canonical_root,
                    &mut visited_dirs,
                    &mut target_files,
                ) {
                    return empty_err(err);
                }
            } else if resolved.is_file() && is_supported_biome_extension(&resolved) {
                target_files.push(resolved);
            }
        }
    } else if let Err(err) = collect_project_files(
        &canonical_root,
        &canonical_root,
        &mut visited_dirs,
        &mut target_files,
    ) {
        return empty_err(err);
    }

    // Deduplicate while preserving deterministic order
    target_files.sort();
    target_files.dedup();

    let fs_mem = Arc::new(MemoryFileSystem::default());
    let workspace = biome_service::workspace::server(fs_mem, None);
    let root_str = canonical_root.to_string_lossy().to_string();
    let project_key = match workspace.open_project(OpenProjectParams {
        path: BiomePath::new(&root_str),
        open_uninitialized: true,
    }) {
        Ok(res) => res.project_key,
        Err(err) => return empty_err(format!("Biome open_project failed: {err}")),
    };

    if let Err(err) = workspace.update_settings(UpdateSettingsParams {
        project_key,
        configuration,
        workspace_directory: Some(BiomePath::new(&root_str)),
        extended_configurations: vec![],
        module_graph_resolution_kind: Default::default(),
    }) {
        let _ = workspace.close_project(CloseProjectParams { project_key });
        return empty_err(format!("Biome update_settings failed: {err}"));
    }

    let mut checked_files = 0usize;
    let mut changed_files = 0usize;
    let mut error_count = 0usize;
    let mut warning_count = 0usize;
    let mut all_diagnostics: Vec<BiomeDiagnosticItem> = Vec::new();
    let mut changed_paths: Vec<String> = Vec::new();

    for abs_path in target_files {
        // Re-verify canonical confinement before reading or writing.
        let Ok(canon_file) = fs::canonicalize(&abs_path) else {
            continue;
        };
        if !is_inside_canonical_root(&canon_file, &canonical_root) || is_skipped_path(&canon_file) {
            let _ = workspace.close_project(CloseProjectParams { project_key });
            return empty_err(format!(
                "Sandbox violation: refused file outside root_dir '{}'",
                abs_path.display()
            ));
        }

        let Ok(source) = fs::read_to_string(&canon_file) else {
            continue;
        };

        let rel_display = canon_file
            .strip_prefix(&canonical_root)
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|_| canon_file.to_string_lossy().to_string());
        let full_str = canon_file.to_string_lossy().to_string();
        let biome_path = BiomePath::new(&full_str);

        if workspace
            .open_file(OpenFileParams {
                project_key,
                path: biome_path.clone(),
                content: FileContent::from_client(&source),
                document_file_source: None,
                persist_node_cache: false,
                inline_config: None,
                editor_features: None,
            })
            .is_err()
        {
            continue;
        }

        checked_files += 1;
        let mut active_source = source.clone();

        if allow_write {
            match mode.as_str() {
                "format" => {
                    if let Ok(printed) = workspace.format_file(FormatFileParams {
                        project_key,
                        path: biome_path.clone(),
                        inline_config: None,
                    }) {
                        active_source = printed.into_code();
                    }
                }
                "lint" | "check" => {
                    let should_format = mode == "check";
                    let categories = if mode == "check" {
                        RuleCategoriesBuilder::default()
                            .with_syntax()
                            .with_lint()
                            .with_assist()
                            .build()
                    } else {
                        RuleCategoriesBuilder::default()
                            .with_syntax()
                            .with_lint()
                            .build()
                    };
                    let fix_mode = if options.unsafe_fixes {
                        FixFileMode::SafeAndUnsafeFixes
                    } else {
                        FixFileMode::SafeFixes
                    };
                    if let Ok(fixed) = workspace.fix_file(FixFileParams {
                        project_key,
                        path: biome_path.clone(),
                        fix_file_mode: fix_mode,
                        should_format,
                        only: vec![],
                        skip: vec![],
                        enabled_rules: vec![],
                        rule_categories: categories,
                        suppression_reason: None,
                        inline_config: None,
                    }) {
                        active_source = fixed.code;
                    }
                }
                _ => {}
            }

            if active_source != source {
                // Strict write confinement check.
                let Ok(write_target) = fs::canonicalize(&canon_file) else {
                    let _ = workspace.close_file(CloseFileParams { project_key, path: biome_path });
                    let _ = workspace.close_project(CloseProjectParams { project_key });
                    return empty_err("Sandbox violation: write target disappeared".to_string());
                };
                if !is_inside_canonical_root(&write_target, &canonical_root) || is_skipped_path(&write_target) {
                    let _ = workspace.close_file(CloseFileParams { project_key, path: biome_path });
                    let _ = workspace.close_project(CloseProjectParams { project_key });
                    return empty_err(format!(
                        "Sandbox violation: refused writing outside root_dir '{}'",
                        write_target.display()
                    ));
                }
                if let Err(err) = fs::write(&write_target, active_source.as_bytes()) {
                    let _ = workspace.close_file(CloseFileParams { project_key, path: biome_path });
                    let _ = workspace.close_project(CloseProjectParams { project_key });
                    return empty_err(format!("Failed writing '{}': {err}", rel_display));
                }
                changed_files += 1;
                changed_paths.push(rel_display.clone());
                let _ = workspace.change_file(ChangeFileParams {
                    project_key,
                    path: biome_path.clone(),
                    content: active_source.clone(),
                    version: 1,
                    inline_config: None,
                    editor_features: None,
                });
            }
        } else if mode == "format" || mode == "check" || mode == "ci" {
            if let Ok(printed) = workspace.format_file(FormatFileParams {
                project_key,
                path: biome_path.clone(),
                inline_config: None,
            }) {
                let formatted = printed.into_code();
                if formatted != source {
                    changed_files += 1;
                    changed_paths.push(rel_display.clone());
                    if matches!(min_severity, Severity::Hint | Severity::Information | Severity::Warning | Severity::Error) {
                        error_count += 1;
                        all_diagnostics.push(BiomeDiagnosticItem {
                            file_path: Some(rel_display.clone()),
                            line: 1,
                            column: 1,
                            severity: "error".to_string(),
                            rule: "format".to_string(),
                            message: "File content differs from Biome formatting output".to_string(),
                            category: "format".to_string(),
                        });
                    }
                }
            }
        }

        if mode != "format" {
            let categories = if mode == "lint" {
                RuleCategoriesBuilder::default()
                    .with_syntax()
                    .with_lint()
                    .build()
            } else {
                RuleCategoriesBuilder::default()
                    .with_syntax()
                    .with_lint()
                    .with_assist()
                    .build()
            };
            if let Ok(pulled) = workspace.pull_diagnostics(PullDiagnosticsParams {
                project_key,
                path: biome_path.clone(),
                categories,
                only: vec![],
                skip: vec![],
                enabled_rules: vec![],
                include_code_fix: false,
                inline_config: None,
                max_diagnostics: None,
                diagnostic_level: min_severity,
                enforce_assist: false,
            }) {
                for diag in &pulled.diagnostics {
                    let item = convert_diagnostic(diag, &active_source, Some(&rel_display));
                    match item.severity.as_str() {
                        "error" => error_count += 1,
                        "warning" => warning_count += 1,
                        _ => {}
                    }
                    all_diagnostics.push(item);
                }
            }
        }

        let _ = workspace.close_file(CloseFileParams {
            project_key,
            path: biome_path,
        });
    }

    let _ = workspace.close_project(CloseProjectParams { project_key });

    CheckProjectResponse {
        checked_files,
        changed_files,
        error_count,
        warning_count,
        diagnostics: all_diagnostics,
        changed_paths,
        error: None,
    }
}

// MARK: - C ABI Exports

#[unsafe(no_mangle)]
pub extern "C" fn vibearbor_biome_version() -> *const c_char {
    BIOME_VERSION.as_ptr().cast::<c_char>()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn vibearbor_biome_check_file(
    source_utf8: *const c_char,
    file_path: *const c_char,
    config_json_or_path: *const c_char,
    apply_fixes: u8,
    unsafe_fixes: u8,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let source = unsafe { read_required_c_str(source_utf8, "source_utf8") }?;
        let path = unsafe { read_required_c_str(file_path, "file_path") }?;
        let config = unsafe { read_optional_c_str(config_json_or_path, "config_json_or_path") }?;
        let resp = check_file_impl(source, path, config, apply_fixes != 0, unsafe_fixes != 0);
        serde_json::to_string(&resp).map_err(|err| format!("JSON serialization error: {err}"))
    }));

    match result {
        Ok(Ok(json)) => into_c_string_ptr(&json),
        Ok(Err(err)) => {
            let fallback = serde_json::to_string(&CheckFileResponse {
                formatted_code: String::new(),
                changed: false,
                diagnostics: vec![],
                fixed_count: 0,
                error: Some(err),
            })
            .unwrap_or_else(|_| "{\"formattedCode\":\"\",\"changed\":false,\"diagnostics\":[],\"fixedCount\":0,\"error\":\"internal error\"}".to_string());
            into_c_string_ptr(&fallback)
        }
        Err(_) => {
            let fallback = "{\"formattedCode\":\"\",\"changed\":false,\"diagnostics\":[],\"fixedCount\":0,\"error\":\"panic in vibearbor_biome_check_file\"}";
            into_c_string_ptr(fallback)
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn vibearbor_biome_format_file(
    source_utf8: *const c_char,
    file_path: *const c_char,
    config_json_or_path: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let source = unsafe { read_required_c_str(source_utf8, "source_utf8") }?;
        let path = unsafe { read_required_c_str(file_path, "file_path") }?;
        let config = unsafe { read_optional_c_str(config_json_or_path, "config_json_or_path") }?;
        let resp = format_file_impl(source, path, config);
        serde_json::to_string(&resp).map_err(|err| format!("JSON serialization error: {err}"))
    }));

    match result {
        Ok(Ok(json)) => into_c_string_ptr(&json),
        Ok(Err(err)) => {
            let fallback = serde_json::to_string(&TransformFileResponse {
                formatted_code: String::new(),
                changed: false,
                error: Some(err),
            })
            .unwrap_or_else(|_| "{\"formattedCode\":\"\",\"changed\":false,\"error\":\"internal error\"}".to_string());
            into_c_string_ptr(&fallback)
        }
        Err(_) => {
            into_c_string_ptr("{\"formattedCode\":\"\",\"changed\":false,\"error\":\"panic in vibearbor_biome_format_file\"}")
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn vibearbor_biome_organize_imports(
    source_utf8: *const c_char,
    file_path: *const c_char,
    config_json_or_path: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let source = unsafe { read_required_c_str(source_utf8, "source_utf8") }?;
        let path = unsafe { read_required_c_str(file_path, "file_path") }?;
        let config = unsafe { read_optional_c_str(config_json_or_path, "config_json_or_path") }?;
        let resp = organize_imports_impl(source, path, config);
        serde_json::to_string(&resp).map_err(|err| format!("JSON serialization error: {err}"))
    }));

    match result {
        Ok(Ok(json)) => into_c_string_ptr(&json),
        Ok(Err(err)) => {
            let fallback = serde_json::to_string(&TransformFileResponse {
                formatted_code: String::new(),
                changed: false,
                error: Some(err),
            })
            .unwrap_or_else(|_| "{\"formattedCode\":\"\",\"changed\":false,\"error\":\"internal error\"}".to_string());
            into_c_string_ptr(&fallback)
        }
        Err(_) => {
            into_c_string_ptr("{\"formattedCode\":\"\",\"changed\":false,\"error\":\"panic in vibearbor_biome_organize_imports\"}")
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn vibearbor_biome_check_project(
    root_dir: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let root = unsafe { read_required_c_str(root_dir, "root_dir") }?;
        let opts = unsafe { read_required_c_str(options_json, "options_json") }?;
        let resp = check_project_impl(root, opts);
        serde_json::to_string(&resp).map_err(|err| format!("JSON serialization error: {err}"))
    }));

    match result {
        Ok(Ok(json)) => into_c_string_ptr(&json),
        Ok(Err(err)) => {
            let fallback = serde_json::to_string(&CheckProjectResponse {
                checked_files: 0,
                changed_files: 0,
                error_count: 0,
                warning_count: 0,
                diagnostics: vec![],
                changed_paths: vec![],
                error: Some(err),
            })
            .unwrap_or_else(|_| "{\"checkedFiles\":0,\"changedFiles\":0,\"errorCount\":0,\"warningCount\":0,\"diagnostics\":[],\"changedPaths\":[],\"error\":\"internal error\"}".to_string());
            into_c_string_ptr(&fallback)
        }
        Err(_) => {
            into_c_string_ptr("{\"checkedFiles\":0,\"changedFiles\":0,\"errorCount\":0,\"warningCount\":0,\"diagnostics\":[],\"changedPaths\":[],\"error\":\"panic in vibearbor_biome_check_project\"}")
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn vibearbor_biome_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `ptr` was created by `CString::into_raw` in this crate.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_temp_dir(prefix: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("{prefix}-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn test_version_string() {
        let ver = unsafe { CStr::from_ptr(vibearbor_biome_version()) }
            .to_str()
            .unwrap();
        assert_eq!(ver, "2.6.12-vibearbor-native");
    }

    #[test]
    fn test_check_file_lint_syntax_and_apply_fixes() {
        // Lint violation (`noDebugger` / `useConst` / `noDoubleEquals`) + apply_fixes
        let src = "let x = 1;\nif (x == 1) { debugger; }\nconsole.log(x)\n";
        let no_fix = check_file_impl(src, "/project/src/app.ts", None, false, false);
        assert!(no_fix.error.is_none());
        assert!(!no_fix.diagnostics.is_empty(), "expected lint diagnostics");
        assert!(
            no_fix.diagnostics.iter().any(|d| d.rule.contains("Debugger") || d.rule.contains("DoubleEquals")),
            "unexpected diagnostics: {:?}",
            no_fix.diagnostics
        );

        let with_safe_fix = check_file_impl("let x = 1;\nconsole.log(x);\n", "/project/src/fix.ts", None, true, false);
        assert!(with_safe_fix.error.is_none());
        assert!(with_safe_fix.formatted_code.contains("const x = 1;") || with_safe_fix.fixed_count > 0 || with_safe_fix.changed);

        // Syntax error
        let syntax = check_file_impl("const x = ;\n", "/project/src/bad.ts", None, false, false);
        assert!(syntax.error.is_none());
        assert!(syntax.diagnostics.iter().any(|d| d.severity == "error"));
    }

    #[test]
    fn test_format_file_with_inline_biome_json() {
        let inline_cfg = r#"{"formatter":{"indentStyle":"space","indentWidth":4},"javascript":{"formatter":{"quoteStyle":"single"}}}"#;
        let res = format_file_impl("export function hi( ){return \"hello\"}\n", "/project/src/hi.ts", Some(inline_cfg));
        assert!(res.error.is_none(), "unexpected error: {:?}", res.error);
        assert!(res.changed);
        assert!(res.formatted_code.contains("'hello'"));
        assert!(res.formatted_code.contains("    return 'hello';"));
    }

    #[test]
    fn test_organize_imports() {
        let src = "import { z } from \"./z\";\nimport { a } from \"node:fs\";\nimport { b } from \"./a\";\nconsole.log(a, b, z);\n";
        let res = organize_imports_impl(src, "/project/src/imports.ts", None);
        assert!(res.error.is_none(), "unexpected error: {:?}", res.error);
        assert!(res.changed, "expected imports to be reordered: {}", res.formatted_code);
        let pos_fs = res.formatted_code.find("node:fs").unwrap();
        let pos_a = res.formatted_code.find("./a").unwrap();
        let pos_z = res.formatted_code.find("./z").unwrap();
        assert!(pos_fs < pos_a && pos_a < pos_z, "got:\n{}", res.formatted_code);
    }

    #[test]
    fn test_check_project_modes_and_sandbox_confinement() {
        let root = make_temp_dir("vibearbor-biome-proj");
        let outside = make_temp_dir("vibearbor-biome-outside");
        let src_dir = root.join("src");
        let git_dir = root.join(".git");
        let nm_dir = root.join("node_modules/pkg");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&git_dir).unwrap();
        fs::create_dir_all(&nm_dir).unwrap();

        fs::write(src_dir.join("index.ts"), "export const  a=1\n").unwrap();
        fs::write(git_dir.join("ignored.ts"), "debugger;\n").unwrap();
        fs::write(nm_dir.join("dep.ts"), "debugger;\n").unwrap();
        fs::write(outside.join("secret.ts"), "debugger;\n").unwrap();

        #[cfg(unix)]
        {
            let _ = std::os::unix::fs::symlink(outside.join("secret.ts"), src_dir.join("escape.ts"));
        }

        // Check without write: detects unformatted file, skips .git/node_modules/escaping symlink
        let check_res = check_project_impl(&root.to_string_lossy(), r#"{"mode":"check","write":false}"#);
        assert!(check_res.error.is_none(), "error: {:?}", check_res.error);
        assert_eq!(check_res.checked_files, 1, "only src/index.ts should be checked");
        assert_eq!(check_res.changed_files, 1);

        // Format with write
        let fmt_res = check_project_impl(&root.to_string_lossy(), r#"{"mode":"format","write":true}"#);
        assert!(fmt_res.error.is_none(), "error: {:?}", fmt_res.error);
        assert_eq!(fmt_res.changed_files, 1);
        let updated = fs::read_to_string(src_dir.join("index.ts")).unwrap();
        assert_eq!(updated, "export const a = 1;\n");

        // Explicit `..` traversal in paths[] must be refused
        let escape_res = check_project_impl(
            &root.to_string_lossy(),
            r#"{"mode":"check","paths":["../outside.ts"]}"#,
        );
        assert!(escape_res.error.is_some());

        // Explicit symlink escaping root in paths[] must be refused
        #[cfg(unix)]
        {
            let sym_res = check_project_impl(
                &root.to_string_lossy(),
                r#"{"mode":"check","paths":["src/escape.ts"]}"#,
            );
            assert!(sym_res.error.is_some());
        }

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[cfg(unix)]
    #[test]
    fn test_directory_symlink_cycle_terminates_cleanly() {
        let root = make_temp_dir("vibearbor-biome-cycle");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();
        fs::write(src_dir.join("main.ts"), "export const ok = 1;\n").unwrap();
        std::os::unix::fs::symlink(&root, src_dir.join("loop")).unwrap();

        let res = check_project_impl(&root.to_string_lossy(), r#"{"mode":"check","write":false}"#);
        assert!(res.error.is_none(), "error: {:?}", res.error);
        assert_eq!(res.checked_files, 1);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn test_load_configuration_sandbox_and_case_insensitive_skips() {
        let root = make_temp_dir("vibearbor-biome-cfg-sec");
        let outside = make_temp_dir("vibearbor-biome-cfg-outside");
        let git_upper = root.join(".GIT");
        let db_lower = root.join("vibearborinternal.noindex/db");
        fs::create_dir_all(&git_upper).unwrap();
        fs::create_dir_all(&db_lower).unwrap();

        fs::write(outside.join("biome.json"), "{}").unwrap();
        fs::write(git_upper.join("config"), "{}").unwrap();
        fs::write(db_lower.join("store.sqlite"), "{}").unwrap();

        // Rejects `..` traversal
        let traversal = root.join("../outside/biome.json");
        let err_trav = load_configuration(Some(&traversal.to_string_lossy())).unwrap_err();
        assert!(err_trav.contains(".."));

        // Rejects case-insensitive `.GIT/config` and `vibearborinternal.noindex/db/store.sqlite`
        let err_git = load_configuration(Some(&git_upper.join("config").to_string_lossy())).unwrap_err();
        assert!(err_git.contains("restricted directory"));

        let err_db = load_configuration(Some(&db_lower.join("store.sqlite").to_string_lossy())).unwrap_err();
        assert!(err_db.contains("restricted directory"));

        // Rejects non-file directory path
        let err_dir = load_configuration(Some(&root.to_string_lossy())).unwrap_err();
        assert!(err_dir.contains("not a regular file"));

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }
}
