//! Hashline reader and atomic multi-edit applier with stale-hash verification.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

use serde_json::Value;

use crate::diff::unified_diff;
use crate::sandbox::resolve_worktree_path;

/// Deterministic 3-hex-char FNV-1a anchor hash of trimmed line content.
pub fn line_hash(line: &str) -> String {
    let mut hash: u32 = 0x811c_9dc5;
    for &b in line.trim().as_bytes() {
        hash ^= b as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }
    format!("{:03x}", hash & 0x0fff)
}

fn split_file_lines(text: &str) -> (Vec<String>, bool) {
    if text.is_empty() {
        return (Vec::new(), false);
    }
    let had_trailing_nl = text.ends_with('\n');
    let stripped = text
        .strip_suffix("\r\n")
        .or_else(|| text.strip_suffix('\n'))
        .unwrap_or(text);
    let lines = stripped
        .split('\n')
        .map(|l| l.trim_end_matches('\r').to_string())
        .collect();
    (lines, had_trailing_nl)
}

fn split_content_lines(content: &str) -> Vec<String> {
    if content.is_empty() {
        return vec![String::new()];
    }
    let stripped = content
        .strip_suffix("\r\n")
        .or_else(|| content.strip_suffix('\n'))
        .unwrap_or(content);
    stripped
        .split('\n')
        .map(|l| l.trim_end_matches('\r').to_string())
        .collect()
}

pub fn hashline_read(
    worktree_root: &str,
    relative_path: &str,
    start_line: i32,
    end_line: i32,
) -> Result<String, String> {
    let (_, resolved) = resolve_worktree_path(worktree_root, relative_path)?;
    let contents = fs::read_to_string(&resolved)
        .map_err(|e| format!("failed to read '{relative_path}': {e}"))?;
    let (lines, _) = split_file_lines(&contents);
    if lines.is_empty() {
        return Ok(String::new());
    }

    let start = if start_line <= 0 {
        1usize
    } else {
        start_line as usize
    };
    let end = if end_line <= 0 {
        lines.len()
    } else {
        (end_line as usize).min(lines.len())
    };

    if start > lines.len() || start > end {
        return Ok(String::new());
    }

    let mut out = String::new();
    for line_no in start..=end {
        let line = &lines[line_no - 1];
        let hash = line_hash(line);
        out.push_str(&format!("{line_no}#{hash}|{line}\n"));
    }
    Ok(out)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EditOp {
    Replace,
    InsertAfter,
    Delete,
}

#[derive(Debug, Clone)]
struct ParsedEdit {
    op: EditOp,
    start_line: usize,
    end_line: usize,
    replacement: Vec<String>,
}

fn op_sort_rank(op: EditOp) -> u8 {
    match op {
        EditOp::InsertAfter => 0,
        EditOp::Replace | EditOp::Delete => 1,
    }
}

fn parse_anchor(anchor: &str) -> Result<(usize, String), String> {
    let trimmed = anchor.trim();
    let Some((line_str, hash_str)) = trimmed.split_once('#') else {
        return Err(format!(
            "invalid anchor '{anchor}': expected '<line>#<3hex>'"
        ));
    };
    let line_no = line_str
        .parse::<usize>()
        .map_err(|_| format!("invalid line number in anchor '{anchor}'"))?;
    if line_no == 0 {
        return Err(format!("line numbers are 1-based in anchor '{anchor}'"));
    }
    let hash_lower = hash_str.to_ascii_lowercase();
    if hash_lower.len() != 3 || !hash_lower.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(format!(
            "invalid hash in anchor '{anchor}': expected 3 lowercase hex chars"
        ));
    }
    Ok((line_no, hash_lower))
}

fn verify_anchor(lines: &[String], line_no: usize, expected_hash: &str) -> Result<(), String> {
    if line_no == 0 || line_no > lines.len() {
        return Err(format!(
            "anchor line {line_no} out of range (file has {} lines)",
            lines.len()
        ));
    }
    let actual_line = &lines[line_no - 1];
    let actual_hash = line_hash(actual_line);
    if actual_hash != expected_hash {
        return Err(format!(
            "stale hash mismatch at line {line_no}: expected #{expected_hash}, actual #{actual_hash} (content: {actual_line:?})"
        ));
    }
    Ok(())
}

pub fn hashline_apply(
    worktree_root: &str,
    relative_path: &str,
    edits_json: &str,
) -> Result<String, String> {
    let (_, resolved) = resolve_worktree_path(worktree_root, relative_path)?;
    let old_text = fs::read_to_string(&resolved)
        .map_err(|e| format!("failed to read '{relative_path}': {e}"))?;
    let (mut lines, had_trailing_nl) = split_file_lines(&old_text);

    let parsed_json: Value =
        serde_json::from_str(edits_json).map_err(|e| format!("invalid edits_json: {e}"))?;
    let Value::Array(items) = parsed_json else {
        return Err("edits_json must be a JSON array".to_string());
    };
    if items.is_empty() {
        return Ok(String::new());
    }

    let mut edits = Vec::with_capacity(items.len());

    // Pre-flight validation: verify every edit & anchor hash before mutating anything.
    for (idx, item) in items.iter().enumerate() {
        let obj = item
            .as_object()
            .ok_or_else(|| format!("edit[{idx}] must be a JSON object"))?;
        let op_str = obj
            .get("op")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("edit[{idx}] missing string field 'op'"))?;
        let op = match op_str {
            "replace" => EditOp::Replace,
            "insert_after" => EditOp::InsertAfter,
            "delete" => EditOp::Delete,
            other => return Err(format!("edit[{idx}] unsupported op '{other}'")),
        };

        let anchor_str = obj
            .get("anchor")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("edit[{idx}] missing string field 'anchor'"))?;
        let (start_line, start_hash) = parse_anchor(anchor_str)?;
        verify_anchor(&lines, start_line, &start_hash)?;

        let end_line = match obj.get("end_anchor").and_then(Value::as_str) {
            Some(end_str) if !end_str.trim().is_empty() => {
                if op == EditOp::InsertAfter {
                    return Err(format!(
                        "edit[{idx}] 'insert_after' does not accept 'end_anchor'"
                    ));
                }
                let (end_ln, end_hash) = parse_anchor(end_str)?;
                if end_ln < start_line {
                    return Err(format!(
                        "edit[{idx}] end_anchor line {end_ln} precedes anchor line {start_line}"
                    ));
                }
                verify_anchor(&lines, end_ln, &end_hash)?;
                end_ln
            }
            _ => start_line,
        };

        let replacement = match op {
            EditOp::Delete => Vec::new(),
            EditOp::Replace | EditOp::InsertAfter => {
                let content = obj
                    .get("content")
                    .and_then(Value::as_str)
                    .ok_or_else(|| format!("edit[{idx}] missing string field 'content'"))?;
                split_content_lines(content)
            }
        };

        edits.push(ParsedEdit {
            op,
            start_line,
            end_line,
            replacement,
        });
    }

    // Sort descending by start_line, then end_line, then InsertAfter before Replace/Delete
    // so edit order in JSON never causes spurious overlap errors.
    edits.sort_by(|a, b| {
        b.start_line
            .cmp(&a.start_line)
            .then_with(|| b.end_line.cmp(&a.end_line))
            .then_with(|| op_sort_rank(a.op).cmp(&op_sort_rank(b.op)))
    });

    for pair in edits.windows(2) {
        let later = &pair[0];
        let earlier = &pair[1];
        // Since sorted descending by start_line, `earlier.start_line <= later.start_line`.
        let overlaps = match (earlier.op, later.op) {
            (EditOp::InsertAfter, EditOp::InsertAfter) => earlier.start_line == later.start_line,
            (EditOp::InsertAfter, _) => earlier.start_line >= later.start_line,
            (_, EditOp::InsertAfter) => {
                // `earlier` spans [earlier.start_line..=earlier.end_line];
                // `later` inserts after `later.start_line` (>= earlier.start_line).
                // Overlap only if `later.start_line < earlier.end_line`.
                later.start_line < earlier.end_line
            }
            _ => earlier.end_line >= later.start_line,
        };
        if overlaps {
            return Err(format!(
                "overlapping edits at lines {}-{} and {}-{}",
                earlier.start_line, earlier.end_line, later.start_line, later.end_line
            ));
        }
    }

    for edit in edits {
        match edit.op {
            EditOp::Replace => {
                lines.splice((edit.start_line - 1)..edit.end_line, edit.replacement);
            }
            EditOp::Delete => {
                lines.splice((edit.start_line - 1)..edit.end_line, std::iter::empty());
            }
            EditOp::InsertAfter => {
                lines.splice(edit.start_line..edit.start_line, edit.replacement);
            }
        }
    }

    let mut new_text = lines.join("\n");
    if !lines.is_empty() && (had_trailing_nl || old_text.is_empty()) {
        new_text.push('\n');
    }

    write_atomic(&resolved, new_text.as_bytes())?;

    Ok(unified_diff(
        relative_path,
        &old_text,
        relative_path,
        &new_text,
    ))
}

fn write_atomic(target: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = target
        .parent()
        .ok_or_else(|| format!("target '{}' has no parent directory", target.display()))?;
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp_path = parent.join(format!(
        ".vibearbor-omp-tmp-{}-{nonce}-{seq}",
        std::process::id()
    ));

    let write_res = (|| -> Result<(), String> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)
            .map_err(|e| format!("failed to create temp file: {e}"))?;
        file.write_all(bytes)
            .map_err(|e| format!("failed to write temp file: {e}"))?;
        file.sync_all()
            .map_err(|e| format!("failed to sync temp file: {e}"))?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    if let Err(err) = fs::rename(&tmp_path, target) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to rename temp file into place: {err}"));
    }

    Ok(())
}
