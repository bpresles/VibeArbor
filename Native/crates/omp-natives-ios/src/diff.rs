//! Pure-Rust LCS unified line diff generator with 3 lines of context.

const CONTEXT_LINES: usize = 3;
const MAX_DP_CELLS: usize = 4_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DiffOp<'a> {
    Equal(&'a str),
    Delete(&'a str),
    Insert(&'a str),
}

fn split_lines(text: &str) -> Vec<&str> {
    if text.is_empty() {
        return Vec::new();
    }
    let stripped = text
        .strip_suffix("\r\n")
        .or_else(|| text.strip_suffix('\n'))
        .unwrap_or(text);
    stripped
        .split('\n')
        .map(|l| l.trim_end_matches('\r'))
        .collect()
}

fn compute_ops<'a>(old_lines: &[&'a str], new_lines: &[&'a str]) -> Vec<DiffOp<'a>> {
    // Trim common prefix and suffix to keep LCS table minimal.
    let mut prefix = 0usize;
    while prefix < old_lines.len()
        && prefix < new_lines.len()
        && old_lines[prefix] == new_lines[prefix]
    {
        prefix += 1;
    }

    let mut suffix = 0usize;
    while suffix < (old_lines.len() - prefix)
        && suffix < (new_lines.len() - prefix)
        && old_lines[old_lines.len() - 1 - suffix] == new_lines[new_lines.len() - 1 - suffix]
    {
        suffix += 1;
    }

    let mut ops = Vec::with_capacity(old_lines.len() + new_lines.len());
    for line in &old_lines[..prefix] {
        ops.push(DiffOp::Equal(line));
    }

    let old_mid = &old_lines[prefix..old_lines.len() - suffix];
    let new_mid = &new_lines[prefix..new_lines.len() - suffix];
    let m = old_mid.len();
    let n = new_mid.len();

    if m == 0 {
        for line in new_mid {
            ops.push(DiffOp::Insert(line));
        }
    } else if n == 0 {
        for line in old_mid {
            ops.push(DiffOp::Delete(line));
        }
    } else if (m + 1).saturating_mul(n + 1) > MAX_DP_CELLS {
        // Linear-space fallback for huge diffs so ExtensionKit workers never OOM.
        for line in old_mid {
            ops.push(DiffOp::Delete(line));
        }
        for line in new_mid {
            ops.push(DiffOp::Insert(line));
        }
    } else {
        // Standard bottom-up LCS DP table over the changed middle slice.
        let mut dp = vec![0u32; (m + 1) * (n + 1)];
        let cols = n + 1;
        for i in (0..m).rev() {
            for j in (0..n).rev() {
                dp[i * cols + j] = if old_mid[i] == new_mid[j] {
                    dp[(i + 1) * cols + (j + 1)] + 1
                } else {
                    dp[(i + 1) * cols + j].max(dp[i * cols + (j + 1)])
                };
            }
        }

        let mut i = 0usize;
        let mut j = 0usize;
        while i < m && j < n {
            if old_mid[i] == new_mid[j] {
                ops.push(DiffOp::Equal(old_mid[i]));
                i += 1;
                j += 1;
            } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
                ops.push(DiffOp::Delete(old_mid[i]));
                i += 1;
            } else {
                ops.push(DiffOp::Insert(new_mid[j]));
                j += 1;
            }
        }
        while i < m {
            ops.push(DiffOp::Delete(old_mid[i]));
            i += 1;
        }
        while j < n {
            ops.push(DiffOp::Insert(new_mid[j]));
            j += 1;
        }
    }

    for line in &old_lines[old_lines.len() - suffix..] {
        ops.push(DiffOp::Equal(line));
    }

    ops
}

/// Generates a unified diff (`--- a/<old_path>`, `+++ b/<new_path>`, `@@ ... @@`)
/// with 3 lines of context. Returns an empty string if `old_text == new_text`.
pub fn unified_diff(old_path: &str, old_text: &str, new_path: &str, new_text: &str) -> String {
    if old_text == new_text {
        return String::new();
    }

    let old_lines = split_lines(old_text);
    let new_lines = split_lines(new_text);
    let ops = compute_ops(&old_lines, &new_lines);

    // Find ranges of indices in `ops` that contain non-Equal ops, expanded by CONTEXT_LINES.
    let mut change_spans: Vec<(usize, usize)> = Vec::new();
    let mut idx = 0usize;
    while idx < ops.len() {
        if !matches!(ops[idx], DiffOp::Equal(_)) {
            let start = idx.saturating_sub(CONTEXT_LINES);
            let mut end = idx + 1;
            while end < ops.len() {
                if !matches!(ops[end], DiffOp::Equal(_)) {
                    end += 1;
                    continue;
                }
                let lookahead_end = (end + 2 * CONTEXT_LINES + 1).min(ops.len());
                if ops[end..lookahead_end]
                    .iter()
                    .any(|op| !matches!(op, DiffOp::Equal(_)))
                {
                    end += 1;
                } else {
                    break;
                }
            }
            let hunk_end = (end + CONTEXT_LINES).min(ops.len());
            change_spans.push((start, hunk_end));
            idx = hunk_end;
        } else {
            idx += 1;
        }
    }

    if change_spans.is_empty() {
        return String::new();
    }

    // Precompute 1-based line numbers before each op in old and new.
    let mut old_pos_before = Vec::with_capacity(ops.len() + 1);
    let mut new_pos_before = Vec::with_capacity(ops.len() + 1);
    let mut o_line = 1usize;
    let mut n_line = 1usize;
    for op in &ops {
        old_pos_before.push(o_line);
        new_pos_before.push(n_line);
        match op {
            DiffOp::Equal(_) => {
                o_line += 1;
                n_line += 1;
            }
            DiffOp::Delete(_) => o_line += 1,
            DiffOp::Insert(_) => n_line += 1,
        }
    }
    old_pos_before.push(o_line);
    new_pos_before.push(n_line);

    let mut out = String::new();
    out.push_str(&format!("--- a/{old_path}\n"));
    out.push_str(&format!("+++ b/{new_path}\n"));

    for (span_start, span_end) in change_spans {
        let old_count = ops[span_start..span_end]
            .iter()
            .filter(|op| matches!(op, DiffOp::Equal(_) | DiffOp::Delete(_)))
            .count();
        let new_count = ops[span_start..span_end]
            .iter()
            .filter(|op| matches!(op, DiffOp::Equal(_) | DiffOp::Insert(_)))
            .count();

        let old_start = if old_count == 0 {
            old_pos_before[span_start].saturating_sub(1)
        } else {
            old_pos_before[span_start]
        };
        let new_start = if new_count == 0 {
            new_pos_before[span_start].saturating_sub(1)
        } else {
            new_pos_before[span_start]
        };

        out.push_str(&format!(
            "@@ -{old_start},{old_count} +{new_start},{new_count} @@\n"
        ));
        for op in &ops[span_start..span_end] {
            match op {
                DiffOp::Equal(line) => {
                    out.push(' ');
                    out.push_str(line);
                    out.push('\n');
                }
                DiffOp::Delete(line) => {
                    out.push('-');
                    out.push_str(line);
                    out.push('\n');
                }
                DiffOp::Insert(line) => {
                    out.push('+');
                    out.push_str(line);
                    out.push('\n');
                }
            }
        }
    }

    out
}
