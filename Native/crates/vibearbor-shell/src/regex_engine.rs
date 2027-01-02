//! Pure-Rust Thompson NFA regular expression engine, capture matcher, and glob matcher.

use std::collections::VecDeque;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PosixClass {
    Alnum,
    Alpha,
    Ascii,
    Blank,
    Cntrl,
    Digit,
    Graph,
    Lower,
    Print,
    Punct,
    Space,
    Upper,
    Word,
    Xdigit,
}

impl PosixClass {
    fn from_name(name: &str) -> Result<Self, String> {
        match name {
            "alnum" => Ok(Self::Alnum),
            "alpha" => Ok(Self::Alpha),
            "ascii" => Ok(Self::Ascii),
            "blank" => Ok(Self::Blank),
            "cntrl" => Ok(Self::Cntrl),
            "digit" => Ok(Self::Digit),
            "graph" => Ok(Self::Graph),
            "lower" => Ok(Self::Lower),
            "print" => Ok(Self::Print),
            "punct" => Ok(Self::Punct),
            "space" => Ok(Self::Space),
            "upper" => Ok(Self::Upper),
            "word" => Ok(Self::Word),
            "xdigit" => Ok(Self::Xdigit),
            _ => Err(format!("invalid character class '[:{name}:]'")),
        }
    }

    fn matches(self, ch: char, case_insensitive: bool) -> bool {
        match self {
            Self::Alnum => ch.is_ascii_alphanumeric(),
            Self::Alpha => ch.is_ascii_alphabetic(),
            Self::Ascii => ch.is_ascii(),
            Self::Blank => ch == ' ' || ch == '\t',
            Self::Cntrl => ch.is_ascii_control(),
            Self::Digit => ch.is_ascii_digit(),
            Self::Graph => ch.is_ascii_graphic(),
            Self::Lower => {
                if case_insensitive {
                    ch.is_ascii_alphabetic()
                } else {
                    ch.is_ascii_lowercase()
                }
            }
            Self::Print => ch.is_ascii_graphic() || ch == ' ',
            Self::Punct => ch.is_ascii_punctuation(),
            Self::Space => matches!(ch, ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c'),
            Self::Upper => {
                if case_insensitive {
                    ch.is_ascii_alphabetic()
                } else {
                    ch.is_ascii_uppercase()
                }
            }
            Self::Word => ch.is_ascii_alphanumeric() || ch == '_',
            Self::Xdigit => ch.is_ascii_hexdigit(),
        }
    }
}

#[derive(Debug, Clone)]
enum Atom {
    Any,
    Char(char),
    Class {
        negated: bool,
        ranges: Vec<(char, char)>,
        singles: Vec<char>,
        shorthands: Vec<Shorthand>,
        posix_classes: Vec<PosixClass>,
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
                posix_classes,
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
                if !hit {
                    hit = posix_classes
                        .iter()
                        .any(|p| p.matches(ch, case_insensitive));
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
enum CaptureNode {
    Empty,
    Seq(Vec<CaptureNode>),
    Alt(Vec<CaptureNode>),
    Group {
        index: usize,
        inner: Box<CaptureNode>,
    },
    Repeat {
        inner: Box<CaptureNode>,
        min: usize,
        max: Option<usize>,
        greedy: bool,
    },
    Atom(Atom),
    Anchor(Anchor),
    Backref(usize),
}

#[derive(Debug, Clone)]
struct CaptureProgram {
    root: CaptureNode,
    num_groups: usize,
}

#[derive(Debug, Clone)]
pub struct RegexPattern {
    states: Vec<State>,
    start: usize,
    case_insensitive: bool,
    fixed: Option<String>,
    capture: Option<CaptureProgram>,
}

const BACKTRACK_STEP_LIMIT: usize = 100_000;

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
                capture: None,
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
            capture: None,
        })
    }

    pub fn compile_with_captures(
        pattern: &str,
        case_insensitive: bool,
    ) -> Result<Self, String> {
        let chars: Vec<char> = pattern.chars().collect();
        let mut compiler = CaptureCompiler {
            chars,
            pos: 0,
            num_groups: 0,
        };
        let root = compiler.parse_alternation()?;
        if compiler.pos < compiler.chars.len() {
            return Err(format!(
                "unexpected trailing character '{}' in regex",
                compiler.chars[compiler.pos]
            ));
        }
        Ok(Self {
            states: Vec::new(),
            start: 0,
            case_insensitive,
            fixed: None,
            capture: Some(CaptureProgram {
                root,
                num_groups: compiler.num_groups,
            }),
        })
    }

    pub fn is_match(&self, text: &str) -> bool {
        self.is_match_with_bounds(text, true, true)
    }

    pub fn is_match_with_bounds(
        &self,
        text: &str,
        at_line_start: bool,
        at_line_end: bool,
    ) -> bool {
        if self.capture.is_some() {
            return self
                .find_captures_with_bounds(text, 0, at_line_start, at_line_end)
                .is_some();
        }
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
            if self.matches_at(&chars, start_idx, at_line_start, at_line_end) {
                return true;
            }
        }
        false
    }

    /// Returns non-overlapping byte-offset ranges `(start, end)` for all matches in `text`.
    pub fn find_all_matches(&self, text: &str) -> Vec<(usize, usize)> {
        self.find_all_matches_with_bounds(text, true, true)
    }

    pub fn find_all_matches_with_bounds(
        &self,
        text: &str,
        at_line_start: bool,
        at_line_end: bool,
    ) -> Vec<(usize, usize)> {
        let (chars, byte_offsets) = chars_with_byte_offsets(text);
        let mut results = Vec::new();

        if let Some(fixed) = &self.fixed {
            let needle: Vec<char> = fixed.chars().collect();
            if needle.is_empty() {
                for idx in 0..=chars.len() {
                    let b = byte_offsets[idx];
                    results.push((b, b));
                }
                return results;
            }
            let mut idx = 0;
            while idx + needle.len() <= chars.len() {
                let matched = chars[idx..idx + needle.len()]
                    .iter()
                    .zip(needle.iter())
                    .all(|(&a, &b)| {
                        if self.case_insensitive {
                            eq_ignore_ascii_or_unicode(a, b)
                        } else {
                            a == b
                        }
                    });
                if matched {
                    results.push((byte_offsets[idx], byte_offsets[idx + needle.len()]));
                    idx += needle.len();
                } else {
                    idx += 1;
                }
            }
            return results;
        }

        if self.capture.is_some() {
            let mut idx = 0;
            while idx <= chars.len() {
                if let Some(caps) = self.find_captures_in_chars(
                    &chars,
                    &byte_offsets,
                    idx,
                    at_line_start,
                    at_line_end,
                ) {
                    if let Some((sb, eb)) = caps[0] {
                        results.push((sb, eb));
                        if eb > sb {
                            while idx < chars.len() && byte_offsets[idx] < eb {
                                idx += 1;
                            }
                        } else {
                            while idx < chars.len() && byte_offsets[idx] < sb {
                                idx += 1;
                            }
                            idx += 1;
                        }
                        continue;
                    }
                }
                break;
            }
            return results;
        }

        let mut idx = 0;
        while idx <= chars.len() {
            if let Some(end_idx) =
                self.longest_match_at(&chars, idx, at_line_start, at_line_end)
            {
                results.push((byte_offsets[idx], byte_offsets[end_idx]));
                if end_idx > idx {
                    idx = end_idx;
                } else {
                    idx += 1;
                }
            } else {
                idx += 1;
            }
        }
        results
    }

    pub fn find_captures_from(
        &self,
        text: &str,
        start_byte: usize,
    ) -> Option<Vec<Option<(usize, usize)>>> {
        self.find_captures_with_bounds(text, start_byte, true, true)
    }

    fn find_captures_with_bounds(
        &self,
        text: &str,
        start_byte: usize,
        at_line_start: bool,
        at_line_end: bool,
    ) -> Option<Vec<Option<(usize, usize)>>> {
        let (chars, byte_offsets) = chars_with_byte_offsets(text);
        let start_char = byte_offsets
            .iter()
            .position(|&b| b >= start_byte)
            .unwrap_or(chars.len());
        self.find_captures_in_chars(&chars, &byte_offsets, start_char, at_line_start, at_line_end)
    }

    fn find_captures_in_chars(
        &self,
        chars: &[char],
        byte_offsets: &[usize],
        min_start_char: usize,
        at_line_start: bool,
        at_line_end: bool,
    ) -> Option<Vec<Option<(usize, usize)>>> {
        if let Some(prog) = self.capture.as_ref() {
            let mut steps = 0usize;
            for start_idx in min_start_char..=chars.len() {
                let mut caps = vec![None; prog.num_groups + 1];
                match eval_capture_iterative(
                    &prog.root,
                    chars,
                    start_idx,
                    self.case_insensitive,
                    at_line_start,
                    at_line_end,
                    &mut caps,
                    &mut steps,
                ) {
                    Ok(Some(end_idx)) => {
                        let mut byte_caps = Vec::with_capacity(caps.len());
                        byte_caps.push(Some((byte_offsets[start_idx], byte_offsets[end_idx])));
                        for c in caps.into_iter().skip(1) {
                            byte_caps.push(c.map(|(s, e)| (byte_offsets[s], byte_offsets[e])));
                        }
                        return Some(byte_caps);
                    }
                    Ok(None) => {}
                    Err(()) => return None,
                }
            }
            return None;
        }

        if let Some(fixed) = &self.fixed {
            let needle: Vec<char> = fixed.chars().collect();
            if needle.is_empty() {
                let b = byte_offsets[min_start_char];
                return Some(vec![Some((b, b))]);
            }
            let mut idx = min_start_char;
            while idx + needle.len() <= chars.len() {
                let matched = chars[idx..idx + needle.len()]
                    .iter()
                    .zip(needle.iter())
                    .all(|(&a, &b)| {
                        if self.case_insensitive {
                            eq_ignore_ascii_or_unicode(a, b)
                        } else {
                            a == b
                        }
                    });
                if matched {
                    return Some(vec![Some((
                        byte_offsets[idx],
                        byte_offsets[idx + needle.len()],
                    ))]);
                }
                idx += 1;
            }
            return None;
        }

        for start_idx in min_start_char..=chars.len() {
            if let Some(end_idx) =
                self.longest_match_at(chars, start_idx, at_line_start, at_line_end)
            {
                return Some(vec![Some((
                    byte_offsets[start_idx],
                    byte_offsets[end_idx],
                ))]);
            }
        }
        None
    }

    fn matches_at(
        &self,
        chars: &[char],
        start_idx: usize,
        at_line_start: bool,
        at_line_end: bool,
    ) -> bool {
        self.longest_match_at(chars, start_idx, at_line_start, at_line_end)
            .is_some()
    }

    fn longest_match_at(
        &self,
        chars: &[char],
        start_idx: usize,
        at_line_start: bool,
        at_line_end: bool,
    ) -> Option<usize> {
        let mut current = Vec::new();
        let mut seen = vec![0usize; self.states.len()];
        let mut gen = 1usize;
        let mut last_match = None;

        self.add_state(
            self.start,
            chars,
            start_idx,
            at_line_start,
            at_line_end,
            &mut current,
            &mut seen,
            gen,
        );

        for idx in start_idx..=chars.len() {
            if current
                .iter()
                .any(|&s| matches!(self.states[s], State::Match))
            {
                last_match = Some(idx);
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
                        self.add_state(
                            next,
                            chars,
                            idx + 1,
                            at_line_start,
                            at_line_end,
                            &mut next_states,
                            &mut seen,
                            gen,
                        );
                    }
                }
            }

            current = next_states;
        }

        last_match
    }

    #[allow(clippy::too_many_arguments)]
    fn add_state(
        &self,
        state: usize,
        chars: &[char],
        idx: usize,
        at_line_start: bool,
        at_line_end: bool,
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
                    if check_anchor(*anchor, chars, idx, at_line_start, at_line_end) {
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

fn chars_with_byte_offsets(text: &str) -> (Vec<char>, Vec<usize>) {
    let mut chars = Vec::new();
    let mut offsets = Vec::new();
    for (byte_idx, ch) in text.char_indices() {
        chars.push(ch);
        offsets.push(byte_idx);
    }
    offsets.push(text.len());
    (chars, offsets)
}

#[derive(Clone)]
enum ContFrame<'a> {
    Seq {
        nodes: &'a [CaptureNode],
        idx: usize,
    },
    CloseGroup {
        index: usize,
        start: usize,
    },
    RepeatAfter {
        inner: &'a CaptureNode,
        min: usize,
        max: Option<usize>,
        count: usize,
        prev_pos: usize,
        greedy: bool,
    },
}

enum ChoiceAction<'a> {
    Alt {
        branches: &'a [CaptureNode],
        next_idx: usize,
    },
    RunCont,
    RepeatIter {
        inner: &'a CaptureNode,
        min: usize,
        max: Option<usize>,
        count: usize,
        prev_pos: usize,
        greedy: bool,
    },
}

struct Choice<'a> {
    pos: usize,
    caps: Vec<Option<(usize, usize)>>,
    conts: Vec<ContFrame<'a>>,
    action: ChoiceAction<'a>,
}

enum Work<'a> {
    Node(&'a CaptureNode),
    NextCont,
}

fn backtrack<'a>(
    pos: &mut usize,
    caps: &mut Vec<Option<(usize, usize)>>,
    conts: &mut Vec<ContFrame<'a>>,
    choices: &mut Vec<Choice<'a>>,
    work: &mut Work<'a>,
) -> bool {
    let Some(choice) = choices.pop() else {
        return false;
    };
    *pos = choice.pos;
    *caps = choice.caps;
    *conts = choice.conts;
    match choice.action {
        ChoiceAction::Alt { branches, next_idx } => {
            if next_idx + 1 < branches.len() {
                choices.push(Choice {
                    pos: *pos,
                    caps: caps.clone(),
                    conts: conts.clone(),
                    action: ChoiceAction::Alt {
                        branches,
                        next_idx: next_idx + 1,
                    },
                });
            }
            *work = Work::Node(&branches[next_idx]);
        }
        ChoiceAction::RunCont => {
            *work = Work::NextCont;
        }
        ChoiceAction::RepeatIter {
            inner,
            min,
            max,
            count,
            prev_pos,
            greedy,
        } => {
            conts.push(ContFrame::RepeatAfter {
                inner,
                min,
                max,
                count,
                prev_pos,
                greedy,
            });
            *work = Work::Node(inner);
        }
    }
    true
}

/// Iterative heap-allocated trampoline for capture/backref regex matching (zero stack recursion).
#[allow(clippy::too_many_arguments)]
fn eval_capture_iterative<'a>(
    root: &'a CaptureNode,
    chars: &[char],
    start_pos: usize,
    case_insensitive: bool,
    at_line_start: bool,
    at_line_end: bool,
    caps: &mut Vec<Option<(usize, usize)>>,
    steps: &mut usize,
) -> Result<Option<usize>, ()> {
    let mut pos = start_pos;
    let mut conts: Vec<ContFrame<'a>> = Vec::new();
    let mut choices: Vec<Choice<'a>> = Vec::new();
    let mut work = Work::Node(root);

    loop {
        *steps += 1;
        if *steps > BACKTRACK_STEP_LIMIT {
            return Err(());
        }

        match work {
            Work::Node(node) => match node {
                CaptureNode::Empty => {
                    work = Work::NextCont;
                }
                CaptureNode::Seq(nodes) => {
                    if nodes.is_empty() {
                        work = Work::NextCont;
                    } else {
                        if nodes.len() > 1 {
                            conts.push(ContFrame::Seq { nodes, idx: 1 });
                        }
                        work = Work::Node(&nodes[0]);
                    }
                }
                CaptureNode::Alt(branches) => {
                    if branches.is_empty() {
                        if !backtrack(&mut pos, caps, &mut conts, &mut choices, &mut work) {
                            return Ok(None);
                        }
                    } else {
                        if branches.len() > 1 {
                            choices.push(Choice {
                                pos,
                                caps: caps.clone(),
                                conts: conts.clone(),
                                action: ChoiceAction::Alt {
                                    branches,
                                    next_idx: 1,
                                },
                            });
                        }
                        work = Work::Node(&branches[0]);
                    }
                }
                CaptureNode::Group { index, inner } => {
                    conts.push(ContFrame::CloseGroup {
                        index: *index,
                        start: pos,
                    });
                    work = Work::Node(inner);
                }
                CaptureNode::Repeat {
                    inner,
                    min,
                    max,
                    greedy,
                } => {
                    conts.push(ContFrame::RepeatAfter {
                        inner,
                        min: *min,
                        max: *max,
                        count: 0,
                        prev_pos: usize::MAX,
                        greedy: *greedy,
                    });
                    work = Work::NextCont;
                }
                CaptureNode::Atom(atom) => {
                    if pos < chars.len() && atom.matches(chars[pos], case_insensitive) {
                        pos += 1;
                        work = Work::NextCont;
                    } else if !backtrack(&mut pos, caps, &mut conts, &mut choices, &mut work) {
                        return Ok(None);
                    }
                }
                CaptureNode::Anchor(anchor) => {
                    if check_anchor(*anchor, chars, pos, at_line_start, at_line_end) {
                        work = Work::NextCont;
                    } else if !backtrack(&mut pos, caps, &mut conts, &mut choices, &mut work) {
                        return Ok(None);
                    }
                }
                CaptureNode::Backref(idx) => {
                    let matched_len = if let Some((s, e)) = caps.get(*idx).copied().flatten() {
                        let len = e.saturating_sub(s);
                        if pos + len <= chars.len()
                            && (0..len).all(|offset| {
                                let a = chars[s + offset];
                                let b = chars[pos + offset];
                                if case_insensitive {
                                    eq_ignore_ascii_or_unicode(a, b)
                                } else {
                                    a == b
                                }
                            })
                        {
                            Some(len)
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    if let Some(len) = matched_len {
                        pos += len;
                        work = Work::NextCont;
                    } else if !backtrack(&mut pos, caps, &mut conts, &mut choices, &mut work) {
                        return Ok(None);
                    }
                }
            },
            Work::NextCont => match conts.pop() {
                None => return Ok(Some(pos)),
                Some(ContFrame::Seq { nodes, idx }) => {
                    if idx < nodes.len() {
                        if idx + 1 < nodes.len() {
                            conts.push(ContFrame::Seq {
                                nodes,
                                idx: idx + 1,
                            });
                        }
                        work = Work::Node(&nodes[idx]);
                    } else {
                        work = Work::NextCont;
                    }
                }
                Some(ContFrame::CloseGroup { index, start }) => {
                    caps[index] = Some((start, pos));
                    work = Work::NextCont;
                }
                Some(ContFrame::RepeatAfter {
                    inner,
                    min,
                    max,
                    count,
                    prev_pos,
                    greedy,
                }) => {
                    if count < min {
                        conts.push(ContFrame::RepeatAfter {
                            inner,
                            min,
                            max,
                            count: count + 1,
                            prev_pos: pos,
                            greedy,
                        });
                        work = Work::Node(inner);
                    } else if max.is_some_and(|m| count >= m) || (count > min && pos == prev_pos) {
                        work = Work::NextCont;
                    } else if greedy {
                        choices.push(Choice {
                            pos,
                            caps: caps.clone(),
                            conts: conts.clone(),
                            action: ChoiceAction::RunCont,
                        });
                        conts.push(ContFrame::RepeatAfter {
                            inner,
                            min,
                            max,
                            count: count + 1,
                            prev_pos: pos,
                            greedy,
                        });
                        work = Work::Node(inner);
                    } else {
                        choices.push(Choice {
                            pos,
                            caps: caps.clone(),
                            conts: conts.clone(),
                            action: ChoiceAction::RepeatIter {
                                inner,
                                min,
                                max,
                                count: count + 1,
                                prev_pos: pos,
                                greedy,
                            },
                        });
                        work = Work::NextCont;
                    }
                }
            },
        }
    }
}

pub fn is_word_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_'
}

fn check_anchor(
    anchor: Anchor,
    chars: &[char],
    idx: usize,
    at_line_start: bool,
    at_line_end: bool,
) -> bool {
    match anchor {
        Anchor::Start => (idx == 0 && at_line_start) || (idx > 0 && chars[idx - 1] == '\n'),
        Anchor::End => {
            (idx == chars.len() && at_line_end) || (idx < chars.len() && chars[idx] == '\n')
        }
        Anchor::WordBoundary => {
            let left = if idx > 0 {
                is_word_char(chars[idx - 1])
            } else if at_line_start {
                false
            } else {
                return false;
            };
            let right = if idx < chars.len() {
                is_word_char(chars[idx])
            } else if at_line_end {
                false
            } else {
                return false;
            };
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
            '[' => {
                let atom = parse_char_class(&self.chars, &mut self.pos)?;
                self.emit_atom(atom)
            }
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
}

struct CaptureCompiler {
    chars: Vec<char>,
    pos: usize,
    num_groups: usize,
}

impl CaptureCompiler {
    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn parse_alternation(&mut self) -> Result<CaptureNode, String> {
        let mut branches = vec![self.parse_concat()?];
        while self.peek() == Some('|') {
            self.pos += 1;
            branches.push(self.parse_concat()?);
        }
        if branches.len() == 1 {
            Ok(branches.into_iter().next().unwrap())
        } else {
            Ok(CaptureNode::Alt(branches))
        }
    }

    fn parse_concat(&mut self) -> Result<CaptureNode, String> {
        let mut seq = Vec::new();
        while let Some(ch) = self.peek() {
            if ch == ')' || ch == '|' {
                break;
            }
            seq.push(self.parse_quantified()?);
        }
        if seq.is_empty() {
            Ok(CaptureNode::Empty)
        } else if seq.len() == 1 {
            Ok(seq.into_iter().next().unwrap())
        } else {
            Ok(CaptureNode::Seq(seq))
        }
    }

    fn parse_quantified(&mut self) -> Result<CaptureNode, String> {
        let node = self.parse_atom()?;
        match self.peek() {
            Some('*') => {
                self.pos += 1;
                let greedy = if self.peek() == Some('?') {
                    self.pos += 1;
                    false
                } else {
                    true
                };
                Ok(CaptureNode::Repeat {
                    inner: Box::new(node),
                    min: 0,
                    max: None,
                    greedy,
                })
            }
            Some('+') => {
                self.pos += 1;
                let greedy = if self.peek() == Some('?') {
                    self.pos += 1;
                    false
                } else {
                    true
                };
                Ok(CaptureNode::Repeat {
                    inner: Box::new(node),
                    min: 1,
                    max: None,
                    greedy,
                })
            }
            Some('?') => {
                self.pos += 1;
                let greedy = if self.peek() == Some('?') {
                    self.pos += 1;
                    false
                } else {
                    true
                };
                Ok(CaptureNode::Repeat {
                    inner: Box::new(node),
                    min: 0,
                    max: Some(1),
                    greedy,
                })
            }
            Some('{') => {
                if let Some((min, max, next_pos)) = try_parse_brace_quant(&self.chars, self.pos) {
                    self.pos = next_pos;
                    let greedy = if self.peek() == Some('?') {
                        self.pos += 1;
                        false
                    } else {
                        true
                    };
                    Ok(CaptureNode::Repeat {
                        inner: Box::new(node),
                        min,
                        max,
                        greedy,
                    })
                } else {
                    Ok(node)
                }
            }
            _ => Ok(node),
        }
    }

    fn parse_atom(&mut self) -> Result<CaptureNode, String> {
        let Some(ch) = self.peek() else {
            return Err("unexpected end of regex".to_string());
        };

        match ch {
            '*' | '+' | '?' => Err(format!("dangling quantifier '{ch}' in regex")),
            '^' => {
                self.pos += 1;
                Ok(CaptureNode::Anchor(Anchor::Start))
            }
            '$' => {
                self.pos += 1;
                Ok(CaptureNode::Anchor(Anchor::End))
            }
            '.' => {
                self.pos += 1;
                Ok(CaptureNode::Atom(Atom::Any))
            }
            '(' => {
                self.pos += 1;
                let capturing = if self.peek() == Some('?') && self.chars.get(self.pos + 1) == Some(&':') {
                    self.pos += 2;
                    false
                } else {
                    true
                };
                let group_idx = if capturing {
                    self.num_groups += 1;
                    Some(self.num_groups)
                } else {
                    None
                };
                let inner = self.parse_alternation()?;
                if self.peek() != Some(')') {
                    return Err("unclosed '(' in regex".to_string());
                }
                self.pos += 1;
                if let Some(index) = group_idx {
                    Ok(CaptureNode::Group {
                        index,
                        inner: Box::new(inner),
                    })
                } else {
                    Ok(inner)
                }
            }
            '[' => {
                let atom = parse_char_class(&self.chars, &mut self.pos)?;
                Ok(CaptureNode::Atom(atom))
            }
            '\\' => {
                self.pos += 1;
                let Some(esc) = self.peek() else {
                    return Err("trailing '\\' in regex".to_string());
                };
                self.pos += 1;
                match esc {
                    'b' => Ok(CaptureNode::Anchor(Anchor::WordBoundary)),
                    'd' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::Digit))),
                    'D' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::NotDigit))),
                    'w' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::Word))),
                    'W' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::NotWord))),
                    's' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::Space))),
                    'S' => Ok(CaptureNode::Atom(Atom::Shorthand(Shorthand::NotSpace))),
                    'n' => Ok(CaptureNode::Atom(Atom::Char('\n'))),
                    't' => Ok(CaptureNode::Atom(Atom::Char('\t'))),
                    'r' => Ok(CaptureNode::Atom(Atom::Char('\r'))),
                    d if d.is_ascii_digit() && d != '0' => {
                        let idx = (d as u8 - b'0') as usize;
                        Ok(CaptureNode::Backref(idx))
                    }
                    other => Ok(CaptureNode::Atom(Atom::Char(other))),
                }
            }
            other => {
                self.pos += 1;
                Ok(CaptureNode::Atom(Atom::Char(other)))
            }
        }
    }
}

fn try_parse_brace_quant(chars: &[char], start: usize) -> Option<(usize, Option<usize>, usize)> {
    let mut i = start + 1;
    let mut min_str = String::new();
    while i < chars.len() && chars[i].is_ascii_digit() {
        min_str.push(chars[i]);
        i += 1;
    }
    if min_str.is_empty() {
        return None;
    }
    let min = min_str.parse::<usize>().ok()?;
    if i >= chars.len() {
        return None;
    }
    if chars[i] == '}' {
        return Some((min, Some(min), i + 1));
    }
    if chars[i] != ',' {
        return None;
    }
    i += 1;
    let mut max_str = String::new();
    while i < chars.len() && chars[i].is_ascii_digit() {
        max_str.push(chars[i]);
        i += 1;
    }
    if i >= chars.len() || chars[i] != '}' {
        return None;
    }
    let max = if max_str.is_empty() {
        None
    } else {
        let m = max_str.parse::<usize>().ok()?;
        if m < min {
            return None;
        }
        Some(m)
    };
    Some((min, max, i + 1))
}

fn parse_char_class(chars: &[char], pos: &mut usize) -> Result<Atom, String> {
    *pos += 1; // skip '['
    let negated = if chars.get(*pos) == Some(&'^') {
        *pos += 1;
        true
    } else {
        false
    };

    let mut singles = Vec::new();
    let mut ranges = Vec::new();
    let mut shorthands = Vec::new();
    let mut posix_classes = Vec::new();
    let mut first = true;

    while let Some(&ch) = chars.get(*pos) {
        if ch == ']' && !first {
            *pos += 1;
            return Ok(Atom::Class {
                negated,
                ranges,
                singles,
                shorthands,
                posix_classes,
            });
        }
        first = false;

        if ch == '[' && chars.get(*pos + 1) == Some(&':') {
            *pos += 2;
            let name_start = *pos;
            let mut found_end = None;
            let mut j = name_start;
            while j + 1 < chars.len() {
                if chars[j] == ':' && chars[j + 1] == ']' {
                    found_end = Some(j);
                    break;
                }
                j += 1;
            }
            let Some(name_end) = found_end else {
                return Err("unclosed POSIX character class".to_string());
            };
            let name: String = chars[name_start..name_end].iter().collect();
            *pos = name_end + 2;
            posix_classes.push(PosixClass::from_name(&name)?);
            continue;
        }

        let item_char = if ch == '\\' {
            *pos += 1;
            let Some(&esc) = chars.get(*pos) else {
                return Err("unclosed character class".to_string());
            };
            *pos += 1;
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
            *pos += 1;
            ch
        };

        if chars.get(*pos) == Some(&'-') && !matches!(chars.get(*pos + 1), None | Some(&']')) {
            *pos += 1; // skip '-'
            let end_ch = if chars.get(*pos) == Some(&'\\') {
                *pos += 1;
                let Some(&esc) = chars.get(*pos) else {
                    return Err("unclosed character class range".to_string());
                };
                *pos += 1;
                esc
            } else {
                let Some(&c) = chars.get(*pos) else {
                    return Err("unclosed character class range".to_string());
                };
                *pos += 1;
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

        if pi < p.len() && p[pi] == '\\' && pi + 1 < p.len() {
            if p[pi + 1] == t[ti] {
                pi += 2;
                ti += 1;
                continue;
            }
        } else {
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
        let start = if p[i] == '\\' && i + 1 < p.len() {
            let c = p[i + 1];
            i += 2;
            c
        } else {
            let c = p[i];
            i += 1;
            c
        };
        if i + 1 < p.len() && p[i] == '-' && p[i + 1] != ']' {
            i += 1; // skip '-'
            let end = if p[i] == '\\' && i + 1 < p.len() {
                let c = p[i + 1];
                i += 2;
                c
            } else {
                let c = p[i];
                i += 1;
                c
            };
            if ch >= start && ch <= end {
                matched = true;
            }
        } else if ch == start {
            matched = true;
        }
    }
    None
}
