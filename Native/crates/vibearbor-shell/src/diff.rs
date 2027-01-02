//! Pure-Rust `diff` utility with unified, normal, brief, and sandbox-safe recursive modes.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::output::{
    floor_char_boundary, read_file_bounded, ReadBoundedError, MAX_OUTPUT_BYTES,
    MAX_READ_FILE_BYTES,
};
use crate::sandbox::SandboxPolicy;

fn read_diff_file(p: &Path, label: &str) -> Result<String, String> {
    match read_file_bounded(p, MAX_READ_FILE_BYTES) {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes).into_owned()),
        Err(ReadBoundedError::IsDirectory) => Err(format!("diff: {label}: Is a directory\n")),
        Err(ReadBoundedError::TooLarge(_)) => Err(format!(
            "diff: {label}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
        )),
        Err(ReadBoundedError::Io(err)) => Err(format!("diff: {label}: {err}\n")),
    }
}

fn append_bounded_diff(out: &mut String, chunk: &str, err_out: &mut String) -> bool {
    if out.len() >= MAX_OUTPUT_BYTES {
        err_out.push_str(&format!(
            "diff: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        return false;
    }
    let avail = MAX_OUTPUT_BYTES - out.len();
    if chunk.len() <= avail {
        out.push_str(chunk);
        true
    } else {
        let cut = floor_char_boundary(chunk, avail);
        out.push_str(&chunk[..cut]);
        err_out.push_str(&format!(
            "diff: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        false
    }
}

#[derive(Clone, Copy)]
struct DiffOpts {
    unified: bool,
    context: usize,
    brief: bool,
    ignore_case: bool,
    ignore_space_change: bool,
    ignore_all_space: bool,
    recursive: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EditOp {
    Equal(usize, usize),
    Delete(usize),
    Insert(usize),
}

pub fn run_diff(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut opts = DiffOpts {
        unified: false,
        context: 3,
        brief: false,
        ignore_case: false,
        ignore_space_change: false,
        ignore_all_space: false,
        recursive: false,
    };
    let mut labels: Vec<String> = Vec::new();
    let mut targets: Vec<String> = Vec::new();
    let mut end_of_opts = false;

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts {
            if arg == "--unified" {
                opts.unified = true;
                opts.context = 3;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--unified=") {
                match v.parse::<usize>() {
                    Ok(n) => {
                        opts.unified = true;
                        opts.context = n;
                    }
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("diff: invalid context length '{v}'\n"),
                        )
                    }
                }
                i += 1;
                continue;
            }
            if arg == "--brief" {
                opts.brief = true;
                i += 1;
                continue;
            }
            if arg == "--ignore-case" {
                opts.ignore_case = true;
                i += 1;
                continue;
            }
            if arg == "--ignore-space-change" {
                opts.ignore_space_change = true;
                i += 1;
                continue;
            }
            if arg == "--ignore-all-space" {
                opts.ignore_all_space = true;
                i += 1;
                continue;
            }
            if arg == "--recursive" {
                opts.recursive = true;
                i += 1;
                continue;
            }
            if arg == "--label" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "diff: option '--label' requires an argument\n".to_string(),
                    );
                }
                labels.push(args[i].clone());
                i += 1;
                continue;
            }
            if let Some(lbl) = arg.strip_prefix("--label=") {
                labels.push(lbl.to_string());
                i += 1;
                continue;
            }
            if arg == "-U" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "diff: option requires an argument -- 'U'\n".to_string(),
                    );
                }
                match args[i].parse::<usize>() {
                    Ok(n) => {
                        opts.unified = true;
                        opts.context = n;
                    }
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("diff: invalid context length '{}'\n", args[i]),
                        )
                    }
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-U") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match v.parse::<usize>() {
                        Ok(n) => {
                            opts.unified = true;
                            opts.context = n;
                        }
                        Err(_) => {
                            return (
                                2,
                                String::new(),
                                format!("diff: invalid context length '{v}'\n"),
                            )
                        }
                    }
                    i += 1;
                    continue;
                }
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let mut chars = arg[1..].chars();
                while let Some(ch) = chars.next() {
                    match ch {
                        'u' => {
                            opts.unified = true;
                            opts.context = 3;
                        }
                        'q' => opts.brief = true,
                        'i' => opts.ignore_case = true,
                        'b' => opts.ignore_space_change = true,
                        'w' => opts.ignore_all_space = true,
                        'r' => opts.recursive = true,
                        'U' => {
                            let rest = chars.as_str();
                            let num_str = if !rest.is_empty() {
                                rest.to_string()
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        2,
                                        String::new(),
                                        "diff: option requires an argument -- 'U'\n".to_string(),
                                    );
                                }
                                args[i].clone()
                            };
                            match num_str.parse::<usize>() {
                                Ok(n) => {
                                    opts.unified = true;
                                    opts.context = n;
                                }
                                Err(_) => {
                                    return (
                                        2,
                                        String::new(),
                                        format!("diff: invalid context length '{num_str}'\n"),
                                    )
                                }
                            }
                            break;
                        }
                        _ => {
                            return (
                                2,
                                String::new(),
                                format!("diff: invalid option -- '{ch}'\n"),
                            )
                        }
                    }
                }
                i += 1;
                continue;
            }
        }
        targets.push(arg.clone());
        i += 1;
    }

    if targets.len() < 2 {
        return (2, String::new(), "diff: missing operand\n".to_string());
    }
    if targets.len() > 2 {
        return (
            2,
            String::new(),
            format!("diff: extra operand '{}'\n", targets[2]),
        );
    }

    let raw_a = &targets[0];
    let raw_b = &targets[1];
    let label_a = labels.first().cloned().unwrap_or_else(|| raw_a.clone());
    let label_b = labels.get(1).cloned().unwrap_or_else(|| raw_b.clone());

    if raw_a == "-" && raw_b == "-" {
        return (0, String::new(), String::new());
    }

    let path_a = if raw_a == "-" {
        None
    } else {
        match sandbox.resolve_path(cwd, raw_a) {
            Ok(p) => Some(p),
            Err(err) => return (2, String::new(), format!("diff: {err}\n")),
        }
    };
    let path_b = if raw_b == "-" {
        None
    } else {
        match sandbox.resolve_path(cwd, raw_b) {
            Ok(p) => Some(p),
            Err(err) => return (2, String::new(), format!("diff: {err}\n")),
        }
    };

    if let (Some(pa), Some(pb)) = (&path_a, &path_b) {
        if !pa.exists() {
            return (
                2,
                String::new(),
                format!("diff: {raw_a}: No such file or directory\n"),
            );
        }
        if !pb.exists() {
            return (
                2,
                String::new(),
                format!("diff: {raw_b}: No such file or directory\n"),
            );
        }
        if pa.is_dir() && pb.is_dir() {
            if !opts.recursive {
                return (
                    0,
                    format!("Common subdirectories: {raw_a} and {raw_b}\n"),
                    String::new(),
                );
            }
            return diff_dirs_recursive(
                pa,
                pb,
                raw_a,
                raw_b,
                opts,
                sandbox,
                interrupt_flag,
            );
        }
        if pa.is_dir() || pb.is_dir() {
            return (
                2,
                String::new(),
                format!("diff: cannot compare directory and file '{raw_a}' / '{raw_b}'\n"),
            );
        }
    }

    let text_a = match path_a {
        None => {
            if stdin.len() as u64 > MAX_READ_FILE_BYTES {
                return (
                    2,
                    String::new(),
                    format!("diff: {raw_a}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                );
            }
            stdin.to_string()
        }
        Some(ref p) => match read_diff_file(p, raw_a) {
            Ok(s) => s,
            Err(e) => return (2, String::new(), e),
        },
    };
    let text_b = match path_b {
        None => {
            if stdin.len() as u64 > MAX_READ_FILE_BYTES {
                return (
                    2,
                    String::new(),
                    format!("diff: {raw_b}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                );
            }
            stdin.to_string()
        }
        Some(ref p) => match read_diff_file(p, raw_b) {
            Ok(s) => s,
            Err(e) => return (2, String::new(), e),
        },
    };

    let (differ, mut output) = diff_texts(&text_a, &text_b, &label_a, &label_b, opts);
    if output.len() > MAX_OUTPUT_BYTES {
        let cut = floor_char_boundary(&output, MAX_OUTPUT_BYTES);
        output.truncate(cut);
        return (
            1,
            output,
            format!("diff: output truncated at {MAX_OUTPUT_BYTES} bytes\n"),
        );
    }
    (if differ { 1 } else { 0 }, output, String::new())
}

fn diff_dirs_recursive(
    dir_a: &Path,
    dir_b: &Path,
    disp_a: &str,
    disp_b: &str,
    opts: DiffOpts,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut files_a = BTreeMap::new();
    let mut files_b = BTreeMap::new();
    if collect_dir_files(dir_a, Path::new(""), sandbox, interrupt_flag, &mut files_a).is_err()
        || collect_dir_files(dir_b, Path::new(""), sandbox, interrupt_flag, &mut files_b).is_err()
    {
        return (130, String::new(), "Interrupted\n".to_string());
    }

    let mut all_keys: Vec<String> = files_a.keys().cloned().collect();
    for k in files_b.keys() {
        if !files_a.contains_key(k) {
            all_keys.push(k.clone());
        }
    }
    all_keys.sort();
    all_keys.dedup();

    let mut out = String::new();
    let mut err_out = String::new();
    let mut any_diff = false;
    let mut any_err = false;

    for rel in all_keys {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        match (files_a.get(&rel), files_b.get(&rel)) {
            (Some(_), None) => {
                any_diff = true;
                let (parent_rel, name) = split_rel_parent(&rel);
                let dir_label = if parent_rel.is_empty() {
                    disp_a.to_string()
                } else {
                    format!("{disp_a}/{parent_rel}")
                };
                if !append_bounded_diff(
                    &mut out,
                    &format!("Only in {dir_label}: {name}\n"),
                    &mut err_out,
                ) {
                    return (1, out, err_out);
                }
            }
            (None, Some(_)) => {
                any_diff = true;
                let (parent_rel, name) = split_rel_parent(&rel);
                let dir_label = if parent_rel.is_empty() {
                    disp_b.to_string()
                } else {
                    format!("{disp_b}/{parent_rel}")
                };
                if !append_bounded_diff(
                    &mut out,
                    &format!("Only in {dir_label}: {name}\n"),
                    &mut err_out,
                ) {
                    return (1, out, err_out);
                }
            }
            (Some(pa), Some(pb)) => {
                let ta = match read_diff_file(pa, &format!("{disp_a}/{rel}")) {
                    Ok(s) => s,
                    Err(e) => {
                        err_out.push_str(&e);
                        any_err = true;
                        continue;
                    }
                };
                let tb = match read_diff_file(pb, &format!("{disp_b}/{rel}")) {
                    Ok(s) => s,
                    Err(e) => {
                        err_out.push_str(&e);
                        any_err = true;
                        continue;
                    }
                };
                let la = format!("{disp_a}/{rel}");
                let lb = format!("{disp_b}/{rel}");
                let (differ, diff_out) = diff_texts(&ta, &tb, &la, &lb, opts);
                if differ {
                    any_diff = true;
                    if !append_bounded_diff(&mut out, &diff_out, &mut err_out) {
                        return (1, out, err_out);
                    }
                }
            }
            (None, None) => {}
        }
    }

    let code = if any_err {
        2
    } else if any_diff {
        1
    } else {
        0
    };
    (code, out, err_out)
}

fn split_rel_parent(rel: &str) -> (&str, &str) {
    match rel.rsplit_once('/') {
        Some((p, n)) => (p, n),
        None => ("", rel),
    }
}

fn collect_dir_files(
    dir: &Path,
    rel: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut BTreeMap<String, PathBuf>,
) -> Result<(), ()> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(());
    }
    if !dir.starts_with(&sandbox.root) || sandbox.is_protected_db_path(dir) {
        return Ok(());
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return Ok(());
    };
    let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted.sort_by_key(|e| e.file_name());

    for entry in sorted {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&path) {
            continue;
        }
        let child_rel = rel.join(entry.file_name());
        if ft.is_dir() {
            collect_dir_files(&path, &child_rel, sandbox, interrupt_flag, out)?;
        } else if ft.is_file() {
            out.insert(child_rel.to_string_lossy().replace('\\', "/"), path);
        }
    }
    Ok(())
}

fn normalize_line(line: &str, opts: DiffOpts) -> String {
    let mut s = if opts.ignore_all_space {
        line.chars()
            .filter(|&c| c != ' ' && c != '\t' && c != '\r')
            .collect::<String>()
    } else if opts.ignore_space_change {
        let trimmed = line.trim_end_matches([' ', '\t', '\r']);
        let mut collapsed = String::with_capacity(trimmed.len());
        let mut in_space = false;
        for ch in trimmed.chars() {
            if ch == ' ' || ch == '\t' {
                if !in_space {
                    collapsed.push(' ');
                    in_space = true;
                }
            } else {
                in_space = false;
                collapsed.push(ch);
            }
        }
        collapsed
    } else {
        line.trim_end_matches('\r').to_string()
    };
    if opts.ignore_case {
        s = s.to_lowercase();
    }
    s
}

fn diff_texts(
    text_a: &str,
    text_b: &str,
    label_a: &str,
    label_b: &str,
    opts: DiffOpts,
) -> (bool, String) {
    let lines_a: Vec<&str> = text_a.lines().collect();
    let lines_b: Vec<&str> = text_b.lines().collect();
    let no_nl_a = !text_a.is_empty() && !text_a.ends_with('\n');
    let no_nl_b = !text_b.is_empty() && !text_b.ends_with('\n');
    let norm_a: Vec<(String, bool)> = lines_a
        .iter()
        .enumerate()
        .map(|(idx, l)| {
            let has_nl = !(no_nl_a && idx + 1 == lines_a.len());
            (normalize_line(l, opts), has_nl)
        })
        .collect();
    let norm_b: Vec<(String, bool)> = lines_b
        .iter()
        .enumerate()
        .map(|(idx, l)| {
            let has_nl = !(no_nl_b && idx + 1 == lines_b.len());
            (normalize_line(l, opts), has_nl)
        })
        .collect();

    let ops = compute_edit_ops(&norm_a, &norm_b);
    let has_diff = ops
        .iter()
        .any(|op| matches!(op, EditOp::Delete(_) | EditOp::Insert(_)));
    if !has_diff {
        return (false, String::new());
    }

    if opts.brief {
        return (
            true,
            format!("Files {label_a} and {label_b} differ\n"),
        );
    }

    let rendered = if opts.unified {
        render_unified(
            &lines_a,
            &lines_b,
            no_nl_a,
            no_nl_b,
            &ops,
            label_a,
            label_b,
            opts.context,
        )
    } else {
        render_normal(&lines_a, &lines_b, no_nl_a, no_nl_b, &ops)
    };
    (true, rendered)
}

fn compute_edit_ops(a: &[(String, bool)], b: &[(String, bool)]) -> Vec<EditOp> {
    let mut prefix = 0usize;
    while prefix < a.len() && prefix < b.len() && a[prefix] == b[prefix] {
        prefix += 1;
    }

    let mut suffix = 0usize;
    while suffix + prefix < a.len()
        && suffix + prefix < b.len()
        && a[a.len() - 1 - suffix] == b[b.len() - 1 - suffix]
    {
        suffix += 1;
    }

    let mut ops = Vec::with_capacity(a.len() + b.len());
    for idx in 0..prefix {
        ops.push(EditOp::Equal(idx, idx));
    }

    let mid_a = &a[prefix..a.len() - suffix];
    let mid_b = &b[prefix..b.len() - suffix];
    let n = mid_a.len();
    let m = mid_b.len();

    if n > 0 && m > 0 {
        // Guard against quadratic DP blowup on very large files (~2000x2000 max).
        if (n + 1).saturating_mul(m + 1) <= 4_000_000 {
            let cols = m + 1;
            let mut dp = vec![0u32; (n + 1) * cols];
            for i in (0..n).rev() {
                for j in (0..m).rev() {
                    if mid_a[i] == mid_b[j] {
                        dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1;
                    } else {
                        let down = dp[(i + 1) * cols + j];
                        let right = dp[i * cols + (j + 1)];
                        dp[i * cols + j] = down.max(right);
                    }
                }
            }
            let mut i = 0;
            let mut j = 0;
            while i < n && j < m {
                if mid_a[i] == mid_b[j] {
                    ops.push(EditOp::Equal(prefix + i, prefix + j));
                    i += 1;
                    j += 1;
                } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
                    ops.push(EditOp::Delete(prefix + i));
                    i += 1;
                } else {
                    ops.push(EditOp::Insert(prefix + j));
                    j += 1;
                }
            }
            while i < n {
                ops.push(EditOp::Delete(prefix + i));
                i += 1;
            }
            while j < m {
                ops.push(EditOp::Insert(prefix + j));
                j += 1;
            }
        } else {
            for i in 0..n {
                ops.push(EditOp::Delete(prefix + i));
            }
            for j in 0..m {
                ops.push(EditOp::Insert(prefix + j));
            }
        }
    } else {
        for i in 0..n {
            ops.push(EditOp::Delete(prefix + i));
        }
        for j in 0..m {
            ops.push(EditOp::Insert(prefix + j));
        }
    }

    let a_suf_start = a.len() - suffix;
    let b_suf_start = b.len() - suffix;
    for k in 0..suffix {
        ops.push(EditOp::Equal(a_suf_start + k, b_suf_start + k));
    }

    ops
}

#[allow(clippy::too_many_arguments)]
fn render_unified(
    lines_a: &[&str],
    lines_b: &[&str],
    no_nl_a: bool,
    no_nl_b: bool,
    ops: &[EditOp],
    label_a: &str,
    label_b: &str,
    context: usize,
) -> String {
    let mut out = format!("--- {label_a}\n+++ {label_b}\n");

    let change_indices: Vec<usize> = ops
        .iter()
        .enumerate()
        .filter_map(|(idx, op)| (!matches!(op, EditOp::Equal(_, _))).then_some(idx))
        .collect();
    if change_indices.is_empty() {
        return String::new();
    }

    let mut groups: Vec<(usize, usize)> = Vec::new();
    let mut g_start = change_indices[0].saturating_sub(context);
    let mut g_end = (change_indices[0] + context).min(ops.len() - 1);

    for &c_idx in &change_indices[1..] {
        let next_start = c_idx.saturating_sub(context);
        let next_end = (c_idx + context).min(ops.len() - 1);
        if next_start <= g_end + 1 {
            g_end = next_end;
        } else {
            groups.push((g_start, g_end));
            g_start = next_start;
            g_end = next_end;
        }
    }
    groups.push((g_start, g_end));

    for (start, end) in groups {
        let mut a_count = 0usize;
        let mut b_count = 0usize;
        let mut first_a: Option<usize> = None;
        let mut first_b: Option<usize> = None;

        for &op in &ops[start..=end] {
            match op {
                EditOp::Equal(ia, ib) => {
                    first_a.get_or_insert(ia + 1);
                    first_b.get_or_insert(ib + 1);
                    a_count += 1;
                    b_count += 1;
                }
                EditOp::Delete(ia) => {
                    first_a.get_or_insert(ia + 1);
                    a_count += 1;
                }
                EditOp::Insert(ib) => {
                    first_b.get_or_insert(ib + 1);
                    b_count += 1;
                }
            }
        }

        // Compute fallback 1-based position when one side of hunk has 0 lines.
        let a_start = if a_count == 0 {
            count_a_before(&ops[..start])
        } else {
            first_a.unwrap_or(1)
        };
        let b_start = if b_count == 0 {
            count_b_before(&ops[..start])
        } else {
            first_b.unwrap_or(1)
        };

        out.push_str(&format!("@@ -{a_start},{a_count} +{b_start},{b_count} @@\n"));
        for &op in &ops[start..=end] {
            match op {
                EditOp::Equal(ia, ib) => {
                    out.push(' ');
                    out.push_str(lines_a[ia]);
                    out.push('\n');
                    if (no_nl_a && ia + 1 == lines_a.len())
                        || (no_nl_b && ib + 1 == lines_b.len())
                    {
                        out.push_str("\\ No newline at end of file\n");
                    }
                }
                EditOp::Delete(ia) => {
                    out.push('-');
                    out.push_str(lines_a[ia]);
                    out.push('\n');
                    if no_nl_a && ia + 1 == lines_a.len() {
                        out.push_str("\\ No newline at end of file\n");
                    }
                }
                EditOp::Insert(ib) => {
                    out.push('+');
                    out.push_str(lines_b[ib]);
                    out.push('\n');
                    if no_nl_b && ib + 1 == lines_b.len() {
                        out.push_str("\\ No newline at end of file\n");
                    }
                }
            }
        }
    }

    out
}

fn count_a_before(ops: &[EditOp]) -> usize {
    ops.iter()
        .filter(|op| matches!(op, EditOp::Equal(_, _) | EditOp::Delete(_)))
        .count()
}

fn count_b_before(ops: &[EditOp]) -> usize {
    ops.iter()
        .filter(|op| matches!(op, EditOp::Equal(_, _) | EditOp::Insert(_)))
        .count()
}

fn format_range(start_one: usize, count: usize) -> String {
    if count <= 1 {
        start_one.to_string()
    } else {
        format!("{},{}", start_one, start_one + count - 1)
    }
}

fn render_normal(
    lines_a: &[&str],
    lines_b: &[&str],
    no_nl_a: bool,
    no_nl_b: bool,
    ops: &[EditOp],
) -> String {
    let mut out = String::new();
    let mut i = 0;
    let mut a_pos = 0usize;
    let mut b_pos = 0usize;

    while i < ops.len() {
        if let EditOp::Equal(_, _) = ops[i] {
            a_pos += 1;
            b_pos += 1;
            i += 1;
            continue;
        }

        let mut dels = Vec::new();
        let mut ins = Vec::new();
        let a_start = a_pos;
        let b_start = b_pos;
        let mut del_no_nl = false;
        let mut ins_no_nl = false;

        while i < ops.len() && !matches!(ops[i], EditOp::Equal(_, _)) {
            match ops[i] {
                EditOp::Delete(ia) => {
                    dels.push(lines_a[ia]);
                    if no_nl_a && ia + 1 == lines_a.len() {
                        del_no_nl = true;
                    }
                    a_pos += 1;
                }
                EditOp::Insert(ib) => {
                    ins.push(lines_b[ib]);
                    if no_nl_b && ib + 1 == lines_b.len() {
                        ins_no_nl = true;
                    }
                    b_pos += 1;
                }
                EditOp::Equal(_, _) => unreachable!(),
            }
            i += 1;
        }

        match (dels.is_empty(), ins.is_empty()) {
            (false, true) => {
                out.push_str(&format!(
                    "{}d{b_start}\n",
                    format_range(a_start + 1, dels.len())
                ));
                for l in dels {
                    out.push_str(&format!("< {l}\n"));
                }
                if del_no_nl {
                    out.push_str("\\ No newline at end of file\n");
                }
            }
            (true, false) => {
                out.push_str(&format!(
                    "{a_start}a{}\n",
                    format_range(b_start + 1, ins.len())
                ));
                for l in ins {
                    out.push_str(&format!("> {l}\n"));
                }
                if ins_no_nl {
                    out.push_str("\\ No newline at end of file\n");
                }
            }
            (false, false) => {
                out.push_str(&format!(
                    "{}c{}\n",
                    format_range(a_start + 1, dels.len()),
                    format_range(b_start + 1, ins.len())
                ));
                for l in dels {
                    out.push_str(&format!("< {l}\n"));
                }
                if del_no_nl {
                    out.push_str("\\ No newline at end of file\n");
                }
                out.push_str("---\n");
                for l in ins {
                    out.push_str(&format!("> {l}\n"));
                }
                if ins_no_nl {
                    out.push_str("\\ No newline at end of file\n");
                }
            }
            (true, true) => {}
        }
    }

    out
}
