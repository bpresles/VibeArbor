//! Pure-Rust Thompson NFA regular expression engine and glob matcher.

use std::collections::VecDeque;

#[derive(Debug, Clone)]
enum Atom {
    Any,
    Char(char),
    Class {
        negated: bool,
        ranges: Vec<(char, char)>,
        singles: Vec<char>,
        shorthands: Vec<Shorthand>,
    },
    Shorthand(Shorthand),
}

#[derive(Debug, Clone, Copy)]
enum Shorthand {
    Digit,
    NotDigit,
    Word,
    NotWord,
    Space,
    NotSpace,
}

impl Shorthand {
    fn matches(self, ch: char) -> bool {
        match self {
            Shorthand::Digit => ch.is_ascii_digit(),
            Shorthand::NotDigit => !ch.is_ascii_digit(),
            Shorthand::Word => ch.is_ascii_alphanumeric() || ch == '_',
            Shorthand::NotWord => !(ch.is_ascii_alphanumeric() || ch == '_'),
            Shorthand::Space => ch.is_whitespace(),
            Shorthand::NotSpace => !ch.is_whitespace(),
        }
    }
}

impl Atom {
    fn matches(&self, ch: char, case_insensitive: bool) -> bool {
        match self {
            Atom::Any => ch != '\n',
            Atom::Char(expected) => {
                if case_insensitive {
                    eq_ignore_ascii_or_unicode(ch, *expected)
                } else {
                    ch == *expected
                }
            }
            Atom::Shorthand(s) => s.matches(ch),
            Atom::Class {
                negated,
                ranges,
                singles,
                shorthands,
            } => {
                let mut hit = singles.iter().any(|&c| {
                    if case_insensitive {
                        eq_ignore_ascii_or_unicode(ch, c)
                    } else {
                        ch == c
                    }
                });
                if !hit {
                    hit = ranges.iter().any(|&(lo, hi)| {
                        if case_insensitive {
                            let c_low = ch.to_ascii_lowercase();
                            let lo_low = lo.to_ascii_lowercase();
                            let hi_low = hi.to_ascii_lowercase();
                            c_low >= lo_low && c_low <= hi_low
                        } else {
                            ch >= lo && ch <= hi
                        }
                    });
                }
                if !hit {
                    hit = shorthands.iter().any(|s| s.matches(ch));
                }
                if *negated {
                    !hit
                } else {
                    hit
                }
            }
        }
    }
}

fn eq_ignore_ascii_or_unicode(a: char, b: char) -> bool {
    if a == b {
        return true;
    }
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(&b);
    }
    a.to_lowercase().eq(b.to_lowercase())
}

#[derive(Debug, Clone, Copy)]
enum Anchor {
    Start,
    End,
    WordBoundary,
}

#[derive(Debug, Clone)]
enum State {
    Match,
    Atom { atom: Atom, next: usize },
    Anchor { anchor: Anchor, next: usize },
    Split { a: usize, b: usize },
    Jump(usize),
}

#[derive(Debug, Clone)]
pub struct RegexPattern {
    states: Vec<State>,
    start: usize,
    case_insensitive: bool,
    fixed: Option<String>,
}

impl RegexPattern {
    pub fn compile(
        pattern: &str,
        case_insensitive: bool,
        fixed_string: bool,
    ) -> Result<Self, String> {
        if fixed_string {
            return Ok(Self {
                states: Vec::new(),
                start: 0,
                case_insensitive,
                fixed: Some(pattern.to_string()),
            });
        }

        let chars: Vec<char> = pattern.chars().collect();
        let mut compiler = Compiler {
            chars,
            pos: 0,
            states: Vec::new(),
        };
        let frag = compiler.parse_alternation()?;
        if compiler.pos < compiler.chars.len() {
            return Err(format!(
                "unexpected trailing character '{}' in regex",
                compiler.chars[compiler.pos]
            ));
        }
        let match_state = compiler.emit(State::Match);
        compiler.patch(frag.out, match_state);

        Ok(Self {
            states: compiler.states,
            start: frag.start,
            case_insensitive,
            fixed: None,
        })
    }

    pub fn is_match(&self, text: &str) -> bool {
        if let Some(fixed) = &self.fixed {
            if fixed.is_empty() {
                return true;
            }
            if !self.case_insensitive {
                return text.contains(fixed);
            }
            let hay_lower = text.to_lowercase();
            let needle_lower = fixed.to_lowercase();
            return hay_lower.contains(&needle_lower);
        }

        let chars: Vec<char> = text.chars().collect();
        for start_idx in 0..=chars.len() {
            if self.matches_at(&chars, start_idx) {
                return true;
            }
        }
        false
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
            let mut next_states = Vec::new();

            for &s in &current {
                if let State::Atom { ref atom, next } = self.states[s] {
                    if atom.matches(ch, self.case_insensitive) {
                        self.add_state(next, chars, idx + 1, &mut next_states, &mut seen, gen);
                    }
                }
            }

            current = next_states;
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
                State::Jump(target) => queue.push_back(*target),
                State::Split { a, b } => {
                    queue.push_back(*a);
                    queue.push_back(*b);
                }
                State::Anchor { anchor, next } => {
                    if check_anchor(*anchor, chars, idx) {
                        queue.push_back(*next);
                    }
                }
                State::Match | State::Atom { .. } => {
                    out.push(s);
                }
            }
        }
    }
}

fn is_word_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_'
}

fn check_anchor(anchor: Anchor, chars: &[char], idx: usize) -> bool {
    match anchor {
        Anchor::Start => idx == 0 || chars[idx - 1] == '\n',
        Anchor::End => idx == chars.len() || chars[idx] == '\n',
        Anchor::WordBoundary => {
            let left = idx > 0 && is_word_char(chars[idx - 1]);
            let right = idx < chars.len() && is_word_char(chars[idx]);
            left != right
        }
    }
}

#[derive(Clone)]
struct Frag {
    start: usize,
    out: Vec<usize>,
}

struct Compiler {
    chars: Vec<char>,
    pos: usize,
    states: Vec<State>,
}

impl Compiler {
    fn emit(&mut self, state: State) -> usize {
        let id = self.states.len();
        self.states.push(state);
        id
    }

    fn patch(&mut self, list: Vec<usize>, target: usize) {
        for idx in list {
            match &mut self.states[idx] {
                State::Atom { next, .. } | State::Anchor { next, .. } | State::Jump(next) => {
                    *next = target
                }
                State::Split { b, .. } => *b = target,
                State::Match => {}
            }
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn parse_alternation(&mut self) -> Result<Frag, String> {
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
        let mut current: Option<Frag> = None;

        while let Some(ch) = self.peek() {
            if ch == ')' || ch == '|' {
                break;
            }
            let atom_frag = self.parse_quantified()?;
            current = Some(match current {
                None => atom_frag,
                Some(prev) => {
                    self.patch(prev.out, atom_frag.start);
                    Frag {
                        start: prev.start,
                        out: atom_frag.out,
                    }
                }
            });
        }

        Ok(current.unwrap_or_else(|| {
            let s = self.emit(State::Jump(0));
            Frag {
                start: s,
                out: vec![s],
            }
        }))
    }

    fn parse_quantified(&mut self) -> Result<Frag, String> {
        let frag = self.parse_atom()?;

        match self.peek() {
            Some('*') => {
                self.pos += 1;
                if self.peek() == Some('?') {
                    self.pos += 1;
                }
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
                if self.peek() == Some('?') {
                    self.pos += 1;
                }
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
                if self.peek() == Some('?') {
                    self.pos += 1;
                }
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
            '*' | '+' | '?' => Err(format!("dangling quantifier '{ch}' in regex")),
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
                // Support non-capturing `(?:...)`.
                if self.peek() == Some('?') && self.chars.get(self.pos + 1) == Some(&':') {
                    self.pos += 2;
                }
                let inner = self.parse_alternation()?;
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
                match esc {
                    'b' => {
                        let s = self.emit(State::Anchor {
                            anchor: Anchor::WordBoundary,
                            next: 0,
                        });
                        Ok(Frag {
                            start: s,
                            out: vec![s],
                        })
                    }
                    'd' => self.emit_atom(Atom::Shorthand(Shorthand::Digit)),
                    'D' => self.emit_atom(Atom::Shorthand(Shorthand::NotDigit)),
                    'w' => self.emit_atom(Atom::Shorthand(Shorthand::Word)),
                    'W' => self.emit_atom(Atom::Shorthand(Shorthand::NotWord)),
                    's' => self.emit_atom(Atom::Shorthand(Shorthand::Space)),
                    'S' => self.emit_atom(Atom::Shorthand(Shorthand::NotSpace)),
                    'n' => self.emit_atom(Atom::Char('\n')),
                    't' => self.emit_atom(Atom::Char('\t')),
                    'r' => self.emit_atom(Atom::Char('\r')),
                    other => self.emit_atom(Atom::Char(other)),
                }
            }
            other => {
                self.pos += 1;
                self.emit_atom(Atom::Char(other))
            }
        }
    }

    fn emit_atom(&mut self, atom: Atom) -> Result<Frag, String> {
        let s = self.emit(State::Atom { atom, next: 0 });
        Ok(Frag {
            start: s,
            out: vec![s],
        })
    }

    fn parse_class(&mut self) -> Result<Frag, String> {
        self.pos += 1; // skip '['
        let negated = if self.peek() == Some('^') {
            self.pos += 1;
            true
        } else {
            false
        };

        let mut singles = Vec::new();
        let mut ranges = Vec::new();
        let mut shorthands = Vec::new();
        let mut first = true;

        while let Some(ch) = self.peek() {
            if ch == ']' && !first {
                self.pos += 1;
                return self.emit_atom(Atom::Class {
                    negated,
                    ranges,
                    singles,
                    shorthands,
                });
            }
            first = false;

            let item_char = if ch == '\\' {
                self.pos += 1;
                let Some(esc) = self.peek() else {
                    return Err("unclosed character class".to_string());
                };
                self.pos += 1;
                match esc {
                    'd' => {
                        shorthands.push(Shorthand::Digit);
                        continue;
                    }
                    'D' => {
                        shorthands.push(Shorthand::NotDigit);
                        continue;
                    }
                    'w' => {
                        shorthands.push(Shorthand::Word);
                        continue;
                    }
                    'W' => {
                        shorthands.push(Shorthand::NotWord);
                        continue;
                    }
                    's' => {
                        shorthands.push(Shorthand::Space);
                        continue;
                    }
                    'S' => {
                        shorthands.push(Shorthand::NotSpace);
                        continue;
                    }
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    other => other,
                }
            } else {
                self.pos += 1;
                ch
            };

            if self.peek() == Some('-') && !matches!(self.chars.get(self.pos + 1), None | Some(']'))
            {
                self.pos += 1; // skip '-'
                let end_ch = if self.peek() == Some('\\') {
                    self.pos += 1;
                    let Some(esc) = self.peek() else {
                        return Err("unclosed character class range".to_string());
                    };
                    self.pos += 1;
                    esc
                } else {
                    let Some(c) = self.peek() else {
                        return Err("unclosed character class range".to_string());
                    };
                    self.pos += 1;
                    c
                };
                if item_char > end_ch {
                    return Err("invalid range in character class".to_string());
                }
                ranges.push((item_char, end_ch));
            } else {
                singles.push(item_char);
            }
        }

        Err("unclosed '[' in regex".to_string())
    }
}

/// Glob matching supporting `*`, `?`, `[...]`, and `**` across path separators.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    glob_match_slice(&p, &t, false)
}

pub fn glob_match_path(pattern: &str, rel_path: &str) -> bool {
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

        if pi < p.len() && p[pi] == '[' {
            if let Some((matched, next_pi)) = match_glob_class(&p[pi..], t[ti]) {
                if matched {
                    pi += next_pi;
                    ti += 1;
                    continue;
                }
            }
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

fn match_glob_class(p: &[char], ch: char) -> Option<(bool, usize)> {
    let mut i = 1;
    let mut negated = false;
    if i < p.len() && (p[i] == '!' || p[i] == '^') {
        negated = true;
        i += 1;
    }
    let mut matched = false;
    let mut first = true;
    while i < p.len() {
        if p[i] == ']' && !first {
            return Some((if negated { !matched } else { matched }, i + 1));
        }
        first = false;
        let start = p[i];
        i += 1;
        if i + 1 < p.len() && p[i] == '-' && p[i + 1] != ']' {
            let end = p[i + 1];
            i += 2;
            if ch >= start && ch <= end {
                matched = true;
            }
        } else if ch == start {
            matched = true;
        }
    }
    None
}
