//! Pure-Rust `jq` subset evaluator backed by `serde_json`.

use serde_json::{Map, Value};
use std::fs;
use std::path::Path;

use crate::sandbox::SandboxPolicy;

#[derive(Debug, Default)]
struct JqOptions {
    raw_output: bool,
    compact_output: bool,
    exit_status: bool,
    sort_keys: bool,
}

#[derive(Debug, Clone)]
enum Step {
    Identity,
    Field(String),
    Index(isize),
    Slice(Option<isize>, Option<isize>),
    Iterate,
    Keys { sorted: bool },
    Length,
    Type,
    Values,
    Not,
    ToString,
    ToNumber,
    Has(String),
}

fn parse_pipeline(filter: &str) -> Result<Vec<Vec<Step>>, String> {
    let stages = split_pipes(filter)?;
    let mut pipeline = Vec::with_capacity(stages.len());
    for stage in stages {
        pipeline.push(parse_stage(stage.trim())?);
    }
    Ok(pipeline)
}

fn split_pipes(input: &str) -> Result<Vec<String>, String> {
    let mut parts = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut escape = false;
    let mut bracket_depth = 0usize;

    for ch in input.chars() {
        if escape {
            cur.push(ch);
            escape = false;
            continue;
        }
        if in_quotes {
            cur.push(ch);
            if ch == '\\' {
                escape = true;
            } else if ch == '"' {
                in_quotes = false;
            }
            continue;
        }
        match ch {
            '"' => {
                in_quotes = true;
                cur.push(ch);
            }
            '[' | '(' => {
                bracket_depth += 1;
                cur.push(ch);
            }
            ']' | ')' => {
                bracket_depth = bracket_depth.saturating_sub(1);
                cur.push(ch);
            }
            '|' if bracket_depth == 0 => {
                parts.push(cur);
                cur = String::new();
            }
            _ => cur.push(ch),
        }
    }
    if in_quotes {
        return Err("unterminated string literal in jq filter".to_string());
    }
    parts.push(cur);
    Ok(parts)
}

fn parse_stage(stage: &str) -> Result<Vec<Step>, String> {
    if stage.is_empty() || stage == "." {
        return Ok(vec![Step::Identity]);
    }

    match stage {
        "keys" => return Ok(vec![Step::Keys { sorted: true }]),
        "keys_unsorted" => return Ok(vec![Step::Keys { sorted: false }]),
        "length" => return Ok(vec![Step::Length]),
        "type" => return Ok(vec![Step::Type]),
        "values" => return Ok(vec![Step::Values]),
        "not" => return Ok(vec![Step::Not]),
        "tostring" => return Ok(vec![Step::ToString]),
        "tonumber" => return Ok(vec![Step::ToNumber]),
        _ => {}
    }

    if let Some(rest) = stage.strip_prefix("has(").and_then(|s| s.strip_suffix(')')) {
        let key = rest.trim().trim_matches('"').to_string();
        return Ok(vec![Step::Has(key)]);
    }

    if !stage.starts_with('.') {
        return Err(format!("unsupported jq filter: '{stage}'"));
    }

    let chars: Vec<char> = stage.chars().collect();
    let mut i = 1; // skip leading '.'
    let mut steps = Vec::new();

    if i == chars.len() {
        return Ok(vec![Step::Identity]);
    }

    while i < chars.len() {
        match chars[i] {
            '.' => {
                i += 1;
            }
            '[' => {
                i += 1;
                let start = i;
                while i < chars.len() && chars[i] != ']' {
                    i += 1;
                }
                if i >= chars.len() {
                    return Err("unclosed '[' in jq filter".to_string());
                }
                let inner: String = chars[start..i].iter().collect();
                let inner = inner.trim();
                i += 1; // skip ']'

                if inner.is_empty() {
                    steps.push(Step::Iterate);
                } else if inner.starts_with('"') && inner.ends_with('"') && inner.len() >= 2 {
                    steps.push(Step::Field(inner[1..inner.len() - 1].to_string()));
                } else if let Some((a, b)) = inner.split_once(':') {
                    let lo = if a.trim().is_empty() {
                        None
                    } else {
                        Some(
                            a.trim()
                                .parse::<isize>()
                                .map_err(|_| format!("invalid slice index '{a}'"))?,
                        )
                    };
                    let hi = if b.trim().is_empty() {
                        None
                    } else {
                        Some(
                            b.trim()
                                .parse::<isize>()
                                .map_err(|_| format!("invalid slice index '{b}'"))?,
                        )
                    };
                    steps.push(Step::Slice(lo, hi));
                } else {
                    let idx = inner
                        .parse::<isize>()
                        .map_err(|_| format!("invalid array index '{inner}'"))?;
                    steps.push(Step::Index(idx));
                }
            }
            '"' => {
                i += 1;
                let mut key = String::new();
                let mut esc = false;
                while i < chars.len() {
                    let c = chars[i];
                    i += 1;
                    if esc {
                        key.push(c);
                        esc = false;
                    } else if c == '\\' {
                        esc = true;
                    } else if c == '"' {
                        break;
                    } else {
                        key.push(c);
                    }
                }
                steps.push(Step::Field(key));
            }
            _ => {
                let start = i;
                while i < chars.len() && chars[i] != '.' && chars[i] != '[' {
                    i += 1;
                }
                let field: String = chars[start..i].iter().collect();
                if field.is_empty() {
                    return Err(format!("invalid field in jq filter: '{stage}'"));
                }
                steps.push(Step::Field(field));
            }
        }
    }

    Ok(steps)
}

fn eval_step(val: &Value, step: &Step) -> Result<Vec<Value>, String> {
    match step {
        Step::Identity => Ok(vec![val.clone()]),
        Step::Field(key) => match val {
            Value::Null => Ok(vec![Value::Null]),
            Value::Object(map) => Ok(vec![map.get(key).cloned().unwrap_or(Value::Null)]),
            _ => Err(format!(
                "Cannot index {} with string \"{key}\"",
                type_name(val)
            )),
        },
        Step::Index(idx) => match val {
            Value::Null => Ok(vec![Value::Null]),
            Value::Array(arr) => {
                let resolved = if *idx < 0 {
                    arr.len() as isize + *idx
                } else {
                    *idx
                };
                if resolved < 0 || (resolved as usize) >= arr.len() {
                    Ok(vec![Value::Null])
                } else {
                    Ok(vec![arr[resolved as usize].clone()])
                }
            }
            _ => Err(format!("Cannot index {} with number", type_name(val))),
        },
        Step::Slice(lo, hi) => match val {
            Value::Null => Ok(vec![Value::Null]),
            Value::Array(arr) => {
                let len = arr.len() as isize;
                let start = clamp_slice(lo.unwrap_or(0), len);
                let end = clamp_slice(hi.unwrap_or(len), len);
                if start >= end {
                    Ok(vec![Value::Array(Vec::new())])
                } else {
                    Ok(vec![Value::Array(arr[start..end].to_vec())])
                }
            }
            Value::String(s) => {
                let chars: Vec<char> = s.chars().collect();
                let len = chars.len() as isize;
                let start = clamp_slice(lo.unwrap_or(0), len);
                let end = clamp_slice(hi.unwrap_or(len), len);
                if start >= end {
                    Ok(vec![Value::String(String::new())])
                } else {
                    let sub: String = chars[start..end].iter().collect();
                    Ok(vec![Value::String(sub)])
                }
            }
            _ => Err(format!("Cannot slice {}", type_name(val))),
        },
        Step::Iterate => match val {
            Value::Array(arr) => Ok(arr.clone()),
            Value::Object(map) => Ok(map.values().cloned().collect()),
            _ => Err(format!("Cannot iterate over {}", type_name(val))),
        },
        Step::Keys { sorted } => match val {
            Value::Object(map) => {
                let mut keys: Vec<String> = map.keys().cloned().collect();
                if *sorted {
                    keys.sort();
                }
                Ok(vec![Value::Array(
                    keys.into_iter().map(Value::String).collect(),
                )])
            }
            Value::Array(arr) => {
                let indices = (0..arr.len())
                    .map(|i| Value::Number((i as u64).into()))
                    .collect();
                Ok(vec![Value::Array(indices)])
            }
            _ => Err(format!("{} has no keys", type_name(val))),
        },
        Step::Length => {
            let len = match val {
                Value::Null => 0usize,
                Value::String(s) => s.chars().count(),
                Value::Array(a) => a.len(),
                Value::Object(m) => m.len(),
                _ => return Err(format!("{} has no length", type_name(val))),
            };
            Ok(vec![Value::Number((len as u64).into())])
        }
        Step::Type => Ok(vec![Value::String(type_name(val).to_string())]),
        Step::Values => match val {
            Value::Null => Ok(Vec::new()),
            other => Ok(vec![other.clone()]),
        },
        Step::Not => {
            let truthy = !matches!(val, Value::Null | Value::Bool(false));
            Ok(vec![Value::Bool(!truthy)])
        }
        Step::ToString => match val {
            Value::String(s) => Ok(vec![Value::String(s.clone())]),
            other => Ok(vec![Value::String(other.to_string())]),
        },
        Step::ToNumber => match val {
            Value::Number(n) => Ok(vec![Value::Number(n.clone())]),
            Value::String(s) => {
                let parsed: Value = serde_json::from_str(s.trim())
                    .map_err(|_| format!("Invalid numeric literal: {s}"))?;
                if parsed.is_number() {
                    Ok(vec![parsed])
                } else {
                    Err(format!("Invalid numeric literal: {s}"))
                }
            }
            _ => Err(format!("Cannot convert {} to number", type_name(val))),
        },
        Step::Has(key) => match val {
            Value::Object(map) => Ok(vec![Value::Bool(map.contains_key(key))]),
            Value::Null => Ok(vec![Value::Bool(false)]),
            _ => Err(format!("Cannot check has({key}) on {}", type_name(val))),
        },
    }
}

fn clamp_slice(idx: isize, len: isize) -> usize {
    let resolved = if idx < 0 { len + idx } else { idx };
    resolved.clamp(0, len) as usize
}

fn type_name(val: &Value) -> &'static str {
    match val {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}

fn sort_value_keys(val: Value) -> Value {
    match val {
        Value::Object(map) => {
            let mut entries: Vec<(String, Value)> = map
                .into_iter()
                .map(|(k, v)| (k, sort_value_keys(v)))
                .collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            let mut sorted = Map::new();
            for (k, v) in entries {
                sorted.insert(k, v);
            }
            Value::Object(sorted)
        }
        Value::Array(arr) => Value::Array(arr.into_iter().map(sort_value_keys).collect()),
        other => other,
    }
}

fn format_value(val: &Value, opts: &JqOptions) -> String {
    if opts.raw_output {
        if let Value::String(s) = val {
            return s.clone();
        }
    }
    let rendered = if opts.sort_keys {
        sort_value_keys(val.clone())
    } else {
        val.clone()
    };
    if opts.compact_output {
        serde_json::to_string(&rendered).unwrap_or_else(|_| "null".to_string())
    } else {
        serde_json::to_string_pretty(&rendered).unwrap_or_else(|_| "null".to_string())
    }
}

pub fn run_jq(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut opts = JqOptions::default();
    let mut positional = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--raw-output" => opts.raw_output = true,
                "--compact-output" => opts.compact_output = true,
                "--exit-status" => opts.exit_status = true,
                "--sort-keys" => opts.sort_keys = true,
                _ => return (2, String::new(), format!("jq: unknown option '{arg}'\n")),
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'r' => opts.raw_output = true,
                    'c' => opts.compact_output = true,
                    'e' => opts.exit_status = true,
                    'S' => opts.sort_keys = true,
                    _ => return (2, String::new(), format!("jq: unknown option '-{ch}'\n")),
                }
            }
            continue;
        }
        positional.push(arg.clone());
    }

    let filter = positional.first().map(String::as_str).unwrap_or(".");
    let pipeline = match parse_pipeline(filter) {
        Ok(p) => p,
        Err(err) => return (3, String::new(), format!("jq: {err}\n")),
    };

    let mut inputs = Vec::new();
    if positional.len() <= 1 {
        inputs.push(stdin.to_string());
    } else {
        for file_arg in &positional[1..] {
            if file_arg == "-" {
                inputs.push(stdin.to_string());
            } else {
                let path = match sandbox.resolve_path(cwd, file_arg) {
                    Ok(p) => p,
                    Err(err) => return (2, String::new(), format!("jq: {err}\n")),
                };
                match fs::read_to_string(&path) {
                    Ok(contents) => inputs.push(contents),
                    Err(err) => {
                        return (2, String::new(), format!("jq: {file_arg}: {err}\n"));
                    }
                }
            }
        }
    }

    let mut out = String::new();
    let mut last_truthy = false;

    for input_text in inputs {
        let stream = serde_json::Deserializer::from_str(&input_text).into_iter::<Value>();
        for item in stream {
            let root = match item {
                Ok(v) => v,
                Err(err) => {
                    return (4, out, format!("jq: parse error: {err}\n"));
                }
            };

            let mut values = vec![root];
            for stage in &pipeline {
                let mut next_stage_values = Vec::new();
                for v in &values {
                    let mut cur = vec![v.clone()];
                    for step in stage {
                        let mut next_step_values = Vec::new();
                        for cv in &cur {
                            match eval_step(cv, step) {
                                Ok(res) => next_step_values.extend(res),
                                Err(err) => return (5, out, format!("jq: error: {err}\n")),
                            }
                        }
                        cur = next_step_values;
                    }
                    next_stage_values.extend(cur);
                }
                values = next_stage_values;
            }

            for v in values {
                last_truthy = !matches!(v, Value::Null | Value::Bool(false));
                out.push_str(&format_value(&v, &opts));
                out.push('\n');
            }
        }
    }

    let code = if opts.exit_status && !last_truthy {
        1
    } else {
        0
    };
    (code, out, String::new())
}
