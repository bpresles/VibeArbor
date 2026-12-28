//! Fast `.gitignore`-aware recursive workspace search returning structured JSON matches.

use std::collections::VecDeque;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::hashline::line_hash;
use crate::sandbox::{is_protected_db_path, resolve_worktree_root};

const DEFAULT_MAX_RESULTS: usize = 200;

#[derive(Debug, Clone)]
struct IgnoreRule {
    base_dir: PathBuf,
    pattern: String,
    negated: bool,
    dir_only: bool,
    anchored: bool,
}

impl IgnoreRule {
    fn parse(base_dir: &Path, raw_line: &str) -> Option<Self> {
        let trimmed = raw_line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() || trimmed.starts_with('#') {
            return None;
        }
        let mut s = trimmed;
        let mut negated = false;
        if let Some(rest) = s.strip_prefix('!') {
            negated = true;
            s = rest;
        } else if let Some(rest) = s.strip_prefix("\\#") {
            s = rest;
        } else if let Some(rest) = s.strip_prefix("\\!") {
            s = rest;
        }

        let s = s.trim_end();
        if s.is_empty() {
            return None;
        }

        let dir_only = s.ends_with('/');
        let s = s.trim_end_matches('/');
        if s.is_empty() {
            return None;
        }

        let anchored = s.starts_with('/') || s.contains('/');
        let pattern = s.trim_start_matches('/').to_string();

        Some(Self {
            base_dir: base_dir.to_path_buf(),
            pattern,
            negated,
            dir_only,
            anchored,
        })
    }

    fn matches(&self, path: &Path, is_dir: bool) -> bool {
        if self.dir_only && !is_dir {
            return false;
        }
        let Ok(rel) = path.strip_prefix(&self.base_dir) else {
            return false;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        if rel_str.is_empty() {
            return false;
        }
        if self.anchored {
            if let Some(tail) = self.pattern.strip_prefix("**/") {
                return glob_match_path(&self.pattern, &rel_str) || glob_match_path(tail, &rel_str);
            }
            glob_match_path(&self.pattern, &rel_str)
        } else {
            let file_name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            glob_match(&self.pattern, &file_name) || glob_match_path(&self.pattern, &rel_str)
        }
    }
}

fn load_gitignore_rules(dir: &Path) -> Vec<IgnoreRule> {
    let gitignore_path = dir.join(".gitignore");
    let Ok(contents) = fs::read_to_string(&gitignore_path) else {
        return Vec::new();
    };
    contents
        .lines()
        .filter_map(|line| IgnoreRule::parse(dir, line))
        .collect()
}

fn is_ignored(rules: &[IgnoreRule], path: &Path, is_dir: bool) -> bool {
    let mut ignored = false;
    for rule in rules {
        if rule.matches(path, is_dir) {
            ignored = !rule.negated;
        }
    }
    ignored
}

fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    glob_match_slice(&p, &t, false)
}

fn glob_match_path(pattern: &str, rel_path: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = rel_path.chars().collect();
    glob_match_slice(&p, &t, true)
}

fn glob_match_slice(p: &[char], t: &[char], path_mode: bool) -> bool {
    let mut pi = 0;
    let mut ti = 0;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0;
    let mut star_is_double = false;

    while ti < t.len() {
        if pi < p.len() && p[pi] == '*' {
            let is_double = path_mode && pi + 1 < p.len() && p[pi + 1] == '*';
            if is_double {
                pi += 2;
                if pi < p.len() && p[pi] == '/' {
                    pi += 1;
                }
            } else {
                pi += 1;
            }
            star_pi = Some(pi);
            star_ti = ti;
            star_is_double = is_double;
            continue;
        }

        if pi < p.len() && p[pi] == '?' && (!path_mode || t[ti] != '/') {
            pi += 1;
            ti += 1;
            continue;
        }

        if pi < p.len() && p[pi] == t[ti] {
            pi += 1;
            ti += 1;
            continue;
        }

        if let Some(sp) = star_pi {
            if path_mode && !star_is_double && t[star_ti] == '/' {
                return false;
            }
            star_ti += 1;
            ti = star_ti;
            pi = sp;
            continue;
        }

        return false;
    }

    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

// --- Pure-Rust Thompson NFA Regex Matcher ---

#[derive(Debug, Clone)]
enum Atom {
    Any,
    Char(char),
    Digit,
    Word,
    Space,
    Class {
        negated: bool,
        ranges: Vec<(char, char)>,
        singles: Vec<char>,
    },
}

impl Atom {
    fn matches(&self, ch: char) -> bool {
        match self {
            Atom::Any => ch != '\n',
            Atom::Char(c) => ch == *c,
            Atom::Digit => ch.is_ascii_digit(),
            Atom::Word => ch.is_ascii_alphanumeric() || ch == '_',
            Atom::Space => ch.is_whitespace(),
            Atom::Class {
                negated,
                ranges,
                singles,
            } => {
                let hit =
                    singles.contains(&ch) || ranges.iter().any(|&(lo, hi)| ch >= lo && ch <= hi);
                if *negated {
                    !hit
                } else {
                    hit
                }
            }
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Anchor {
    Start,
    End,
}

#[derive(Debug, Clone)]
enum State {
    Match,
    Atom { atom: Atom, next: usize },
    Anchor { anchor: Anchor, next: usize },
    Split { a: usize, b: usize },
    Jump(usize),
}

struct SimpleRegex {
    states: Vec<State>,
    start: usize,
}

impl SimpleRegex {
    fn compile(pattern: &str) -> Result<Self, String> {
        let chars: Vec<char> = pattern.chars().collect();
        let mut compiler = RegexCompiler {
            chars,
            pos: 0,
            states: Vec::new(),
        };
        let frag = compiler.parse_alt()?;
        if compiler.pos < compiler.chars.len() {
            return Err(format!(
                "unexpected '{}' in regex",
                compiler.chars[compiler.pos]
            ));
        }
        let match_id = compiler.emit(State::Match);
        compiler.patch(frag.out, match_id);
        Ok(Self {
            states: compiler.states,
            start: frag.start,
        })
    }

    fn is_match(&self, text: &str) -> bool {
        let chars: Vec<char> = text.chars().collect();
        (0..=chars.len()).any(|idx| self.matches_at(&chars, idx))
    }

    fn matches_at(&self, chars: &[char], start_idx: usize) -> bool {
        let mut current = Vec::new();
        let mut seen = vec![0usize; self.states.len()];
        let mut gen = 1usize;
        self.add_state(self.start, chars, start_idx, &mut current, &mut seen, gen);

        for idx in start_idx..=chars.len() {
            if current
                .iter()
                .any(|&s| matches!(self.states[s], State::Match))
            {
                return true;
            }
            if idx == chars.len() || current.is_empty() {
                break;
            }
            let ch = chars[idx];
            gen += 1;
            let mut next = Vec::new();
            for &s in &current {
                if let State::Atom { ref atom, next: n } = self.states[s] {
                    if atom.matches(ch) {
                        self.add_state(n, chars, idx + 1, &mut next, &mut seen, gen);
                    }
                }
            }
            current = next;
        }
        false
    }

    fn add_state(
        &self,
        state: usize,
        chars: &[char],
        idx: usize,
        out: &mut Vec<usize>,
        seen: &mut [usize],
        gen: usize,
    ) {
        let mut queue = VecDeque::new();
        queue.push_back(state);
        while let Some(s) = queue.pop_front() {
            if seen[s] == gen {
                continue;
            }
            seen[s] = gen;
            match &self.states[s] {
                State::Jump(t) => queue.push_back(*t),
                State::Split { a, b } => {
                    queue.push_back(*a);
                    queue.push_back(*b);
                }
                State::Anchor { anchor, next } => {
                    let ok = match anchor {
                        Anchor::Start => idx == 0,
                        Anchor::End => idx == chars.len(),
                    };
                    if ok {
                        queue.push_back(*next);
                    }
                }
                State::Match | State::Atom { .. } => out.push(s),
            }
        }
    }
}

struct Frag {
    start: usize,
    out: Vec<usize>,
}

struct RegexCompiler {
    chars: Vec<char>,
    pos: usize,
    states: Vec<State>,
}

impl RegexCompiler {
    fn emit(&mut self, s: State) -> usize {
        let id = self.states.len();
        self.states.push(s);
        id
    }

    fn patch(&mut self, list: Vec<usize>, target: usize) {
        for idx in list {
            match &mut self.states[idx] {
                State::Atom { next, .. } | State::Anchor { next, .. } | State::Jump(next) => {
                    *next = target;
                }
                State::Split { b, .. } => *b = target,
                State::Match => {}
            }
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn parse_alt(&mut self) -> Result<Frag, String> {
        let mut lhs = self.parse_concat()?;
        while self.peek() == Some('|') {
            self.pos += 1;
            let rhs = self.parse_concat()?;
            let split = self.emit(State::Split {
                a: lhs.start,
                b: rhs.start,
            });
            let mut out = lhs.out;
            out.extend(rhs.out);
            lhs = Frag { start: split, out };
        }
        Ok(lhs)
    }

    fn parse_concat(&mut self) -> Result<Frag, String> {
        let mut cur: Option<Frag> = None;
        while let Some(ch) = self.peek() {
            if ch == ')' || ch == '|' {
                break;
            }
            let frag = self.parse_quant()?;
            cur = Some(match cur {
                None => frag,
                Some(prev) => {
                    self.patch(prev.out, frag.start);
                    Frag {
                        start: prev.start,
                        out: frag.out,
                    }
                }
            });
        }
        Ok(cur.unwrap_or_else(|| {
            let s = self.emit(State::Jump(0));
            Frag {
                start: s,
                out: vec![s],
            }
        }))
    }

    fn parse_quant(&mut self) -> Result<Frag, String> {
        let frag = self.parse_atom()?;
        match self.peek() {
            Some('*') => {
                self.pos += 1;
                let split = self.emit(State::Split {
                    a: frag.start,
                    b: 0,
                });
                self.patch(frag.out, split);
                Ok(Frag {
                    start: split,
                    out: vec![split],
                })
            }
            Some('+') => {
                self.pos += 1;
                let split = self.emit(State::Split {
                    a: frag.start,
                    b: 0,
                });
                self.patch(frag.out, split);
                Ok(Frag {
                    start: frag.start,
                    out: vec![split],
                })
            }
            Some('?') => {
                self.pos += 1;
                let split = self.emit(State::Split {
                    a: frag.start,
                    b: 0,
                });
                let mut out = frag.out;
                out.push(split);
                Ok(Frag { start: split, out })
            }
            _ => Ok(frag),
        }
    }

    fn parse_atom(&mut self) -> Result<Frag, String> {
        let Some(ch) = self.peek() else {
            return Err("unexpected end of regex".to_string());
        };
        match ch {
            '*' | '+' | '?' => Err(format!("dangling quantifier '{ch}'")),
            '^' => {
                self.pos += 1;
                let s = self.emit(State::Anchor {
                    anchor: Anchor::Start,
                    next: 0,
                });
                Ok(Frag {
                    start: s,
                    out: vec![s],
                })
            }
            '$' => {
                self.pos += 1;
                let s = self.emit(State::Anchor {
                    anchor: Anchor::End,
                    next: 0,
                });
                Ok(Frag {
                    start: s,
                    out: vec![s],
                })
            }
            '.' => {
                self.pos += 1;
                let s = self.emit(State::Atom {
                    atom: Atom::Any,
                    next: 0,
                });
                Ok(Frag {
                    start: s,
                    out: vec![s],
                })
            }
            '(' => {
                self.pos += 1;
                let inner = self.parse_alt()?;
                if self.peek() != Some(')') {
                    return Err("unclosed '(' in regex".to_string());
                }
                self.pos += 1;
                Ok(inner)
            }
            '[' => self.parse_class(),
            '\\' => {
                self.pos += 1;
                let Some(esc) = self.peek() else {
                    return Err("trailing '\\' in regex".to_string());
                };
                self.pos += 1;
                let atom = match esc {
                    'd' => Atom::Digit,
                    'w' => Atom::Word,
                    's' => Atom::Space,
                    'n' => Atom::Char('\n'),
                    't' => Atom::Char('\t'),
                    other => Atom::Char(other),
                };
                let s = self.emit(State::Atom { atom, next: 0 });
                Ok(Frag {
                    start: s,
                    out: vec![s],
                })
            }
            other => {
                self.pos += 1;
                let s = self.emit(State::Atom {
                    atom: Atom::Char(other),
                    next: 0,
                });
                Ok(Frag {
                    start: s,
                    out: vec![s],
                })
            }
        }
    }

    fn parse_class(&mut self) -> Result<Frag, String> {
        self.pos += 1;
        let negated = if self.peek() == Some('^') {
            self.pos += 1;
            true
        } else {
            false
        };
        let mut singles = Vec::new();
        let mut ranges = Vec::new();
        let mut first = true;
        while let Some(ch) = self.peek() {
            if ch == ']' && !first {
                self.pos += 1;
                let s = self.emit(State::Atom {
                    atom: Atom::Class {
                        negated,
                        ranges,
                        singles,
                    },
                    next: 0,
                });
                return Ok(Frag {
                    start: s,
                    out: vec![s],
                });
            }
            first = false;
            self.pos += 1;
            if self.peek() == Some('-') && !matches!(self.chars.get(self.pos + 1), None | Some(']'))
            {
                self.pos += 1;
                let Some(end_c) = self.peek() else {
                    return Err("unclosed '['".to_string());
                };
                self.pos += 1;
                ranges.push((ch, end_c));
            } else {
                singles.push(ch);
            }
        }
        Err("unclosed '[' in regex".to_string())
    }
}

enum Matcher {
    Literal(String),
    Regex(SimpleRegex),
}

impl Matcher {
    fn is_match(&self, line: &str) -> bool {
        match self {
            Matcher::Literal(q) => !q.is_empty() && line.contains(q),
            Matcher::Regex(re) => re.is_match(line),
        }
    }
}

fn is_probably_binary(bytes: &[u8]) -> bool {
    let check_len = bytes.len().min(8192);
    bytes[..check_len].contains(&0)
}

/// Searches `worktree_root` recursively (skipping `.git`, `node_modules`, symlinks,
/// hidden entries, `VibeArborInternal.noindex/db`, and `.gitignore` matches) and returns
/// a JSON array of `{"file":"...","line":N,"hash":"abc","preview":"..."}`.
pub fn workspace_search(
    worktree_root: &str,
    query: &str,
    is_regex: bool,
    max_results: i32,
) -> Result<String, String> {
    if query.is_empty() {
        return Err("query must not be empty".to_string());
    }
    let canon_root = resolve_worktree_root(worktree_root)?;
    let limit = if max_results <= 0 {
        DEFAULT_MAX_RESULTS
    } else {
        max_results as usize
    };

    let matcher = if is_regex {
        Matcher::Regex(SimpleRegex::compile(query)?)
    } else {
        Matcher::Literal(query.to_string())
    };

    let mut rules = Vec::new();
    let mut matches = Vec::new();
    walk_search(
        &canon_root,
        &canon_root,
        &mut rules,
        &matcher,
        limit,
        &mut matches,
    );

    serde_json::to_string(&Value::Array(matches))
        .map_err(|e| format!("failed to serialize search results: {e}"))
}

fn walk_search(
    root: &Path,
    dir: &Path,
    rules: &mut Vec<IgnoreRule>,
    matcher: &Matcher,
    limit: usize,
    out: &mut Vec<Value>,
) {
    if out.len() >= limit || is_protected_db_path(dir) {
        return;
    }

    let prev_len = rules.len();
    rules.extend(load_gitignore_rules(dir));

    let Ok(entries) = fs::read_dir(dir) else {
        rules.truncate(prev_len);
        return;
    };

    let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted.sort_by_key(|e| e.file_name());

    for entry in sorted {
        if out.len() >= limit {
            break;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str == ".git" || name_str == "node_modules" || name_str.starts_with('.') {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if is_protected_db_path(&path) || is_ignored(rules, &path, ft.is_dir()) {
            continue;
        }

        if ft.is_dir() {
            walk_search(root, &path, rules, matcher, limit, out);
        } else if ft.is_file() {
            let Ok(bytes) = fs::read(&path) else {
                continue;
            };
            if is_probably_binary(&bytes) {
                continue;
            }
            let rel = path
                .strip_prefix(root)
                .unwrap_or(&path)
                .to_string_lossy()
                .replace('\\', "/");
            let text = String::from_utf8_lossy(&bytes);
            for (idx, raw_line) in text.lines().enumerate() {
                if out.len() >= limit {
                    break;
                }
                let line = raw_line.trim_end_matches('\r');
                if matcher.is_match(line) {
                    out.push(json!({
                        "file": rel,
                        "line": idx + 1,
                        "hash": line_hash(line),
                        "preview": line,
                    }));
                }
            }
        }
    }

    rules.truncate(prev_len);
}
