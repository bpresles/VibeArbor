//! Pure-Rust POSIX shell lexer and recursive-descent AST parser.

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WordPart {
    Literal { text: String, quoted: bool },
    Var { name: String, quoted: bool },
    BracedVar { expr: String, quoted: bool },
    CommandSubst { script: String, quoted: bool },
    Arith { expr: String, quoted: bool },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Word {
    pub parts: Vec<WordPart>,
    pub quoted: bool,
    pub tilde_prefix: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RedirTarget {
    File(Word),
    DevNull,
    Fd(u8),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RedirKind {
    Input,
    OutputTrunc,
    OutputAppend,
    ErrTrunc,
    ErrAppend,
    BothTrunc,
    BothAppend,
    DupOutToErr,
    DupErrToOut,
    DupIdentity,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Redirection {
    pub kind: RedirKind,
    pub target: RedirTarget,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SimpleCommand {
    pub assignments: Vec<(String, Word)>,
    pub args: Vec<Word>,
    pub redirections: Vec<Redirection>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Simple(SimpleCommand),
    Subshell {
        body: Vec<ListNode>,
        redirections: Vec<Redirection>,
    },
    BraceGroup {
        body: Vec<ListNode>,
        redirections: Vec<Redirection>,
    },
    For {
        var: String,
        items: Option<Vec<Word>>,
        body: Vec<ListNode>,
        redirections: Vec<Redirection>,
    },
    If {
        branches: Vec<(Vec<ListNode>, Vec<ListNode>)>,
        else_body: Option<Vec<ListNode>>,
        redirections: Vec<Redirection>,
    },
    While {
        until: bool,
        cond: Vec<ListNode>,
        body: Vec<ListNode>,
        redirections: Vec<Redirection>,
    },
    Case {
        word: Word,
        arms: Vec<(Vec<Word>, Vec<ListNode>)>,
        redirections: Vec<Redirection>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pipeline {
    pub commands: Vec<Command>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ListOp {
    Seq,
    And,
    Or,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListNode {
    pub first: Pipeline,
    pub rest: Vec<(ListOp, Pipeline)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseError {
    pub message: String,
}

impl ParseError {
    fn new(msg: impl Into<String>) -> Self {
        Self {
            message: msg.into(),
        }
    }
}

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "syntax error: {}", self.message)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Token {
    Word(Word),
    Pipe,
    AndIf,
    OrIf,
    Semi,
    DoubleSemi,
    Newline,
    LParen,
    RParen,
    RedirOp { fd: Option<u8>, op: RedirOpKind },
    DupOp { src_fd: u8, dst_fd: u8 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RedirOpKind {
    Less,
    Greater,
    DGreater,
    AndGreater,
    AndDGreater,
}

fn is_var_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

fn is_var_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_special_var_char(b: u8) -> bool {
    matches!(b, b'?' | b'$' | b'#' | b'@' | b'*' | b'-') || b.is_ascii_digit()
}

pub fn is_valid_assignment_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    !bytes.is_empty() && is_var_start(bytes[0]) && bytes[1..].iter().all(|&b| is_var_char(b))
}

fn tokenize(input: &str) -> Result<Vec<Token>, ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut i = 0;
    let mut tokens = Vec::new();

    while i < len {
        let b = bytes[i];

        // Skip horizontal whitespace.
        if b == b' ' || b == b'\t' || b == b'\r' {
            i += 1;
            continue;
        }

        // Line continuation outside quotes: `\<newline>`.
        if b == b'\\' && i + 1 < len && bytes[i + 1] == b'\n' {
            i += 2;
            continue;
        }

        // Comment until end of line.
        if b == b'#' {
            while i < len && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }

        if b == b'\n' {
            tokens.push(Token::Newline);
            i += 1;
            continue;
        }

        if b == b';' {
            if i + 1 < len && bytes[i + 1] == b';' {
                tokens.push(Token::DoubleSemi);
                i += 2;
            } else {
                tokens.push(Token::Semi);
                i += 1;
            }
            continue;
        }

        if b == b'(' {
            tokens.push(Token::LParen);
            i += 1;
            continue;
        }

        if b == b')' {
            tokens.push(Token::RParen);
            i += 1;
            continue;
        }

        if b == b'|' {
            if i + 1 < len && bytes[i + 1] == b'|' {
                tokens.push(Token::OrIf);
                i += 2;
            } else {
                tokens.push(Token::Pipe);
                i += 1;
            }
            continue;
        }

        if b == b'&' {
            if i + 1 < len && bytes[i + 1] == b'&' {
                tokens.push(Token::AndIf);
                i += 2;
                continue;
            }
            if i + 1 < len && bytes[i + 1] == b'>' {
                if i + 2 < len && bytes[i + 2] == b'>' {
                    tokens.push(Token::RedirOp {
                        fd: None,
                        op: RedirOpKind::AndDGreater,
                    });
                    i += 3;
                } else {
                    tokens.push(Token::RedirOp {
                        fd: None,
                        op: RedirOpKind::AndGreater,
                    });
                    i += 2;
                }
                continue;
            }
            return Err(ParseError::new("background '&' is not supported"));
        }

        // Optional fd prefix on redirection: `1>`, `2>`, `2>>`, `2>&1`, `1>&2`.
        if (b == b'0' || b == b'1' || b == b'2')
            && i + 1 < len
            && matches!(bytes[i + 1], b'>' | b'<')
        {
            let fd = b - b'0';
            if bytes[i + 1] == b'<' {
                tokens.push(Token::RedirOp {
                    fd: Some(fd),
                    op: RedirOpKind::Less,
                });
                i += 2;
                continue;
            }
            // `fd>&N`
            if i + 3 < len && bytes[i + 2] == b'&' && bytes[i + 3].is_ascii_digit() {
                let dst_fd = bytes[i + 3] - b'0';
                tokens.push(Token::DupOp { src_fd: fd, dst_fd });
                i += 4;
                continue;
            }
            if i + 2 < len && bytes[i + 2] == b'>' {
                tokens.push(Token::RedirOp {
                    fd: Some(fd),
                    op: RedirOpKind::DGreater,
                });
                i += 3;
                continue;
            }
            tokens.push(Token::RedirOp {
                fd: Some(fd),
                op: RedirOpKind::Greater,
            });
            i += 2;
            continue;
        }

        if b == b'<' {
            tokens.push(Token::RedirOp {
                fd: None,
                op: RedirOpKind::Less,
            });
            i += 1;
            continue;
        }

        if b == b'>' {
            if i + 2 < len && bytes[i + 1] == b'&' && bytes[i + 2].is_ascii_digit() {
                let dst_fd = bytes[i + 2] - b'0';
                tokens.push(Token::DupOp { src_fd: 1, dst_fd });
                i += 3;
                continue;
            }
            if i + 1 < len && bytes[i + 1] == b'>' {
                tokens.push(Token::RedirOp {
                    fd: None,
                    op: RedirOpKind::DGreater,
                });
                i += 2;
            } else {
                tokens.push(Token::RedirOp {
                    fd: None,
                    op: RedirOpKind::Greater,
                });
                i += 1;
            }
            continue;
        }

        // Parse a word token.
        let (word, next_i) = parse_word(input, i)?;
        tokens.push(Token::Word(word));
        i = next_i;
    }

    Ok(tokens)
}

fn push_literal(parts: &mut Vec<WordPart>, ch: char, quoted: bool) {
    if let Some(WordPart::Literal {
        text: s,
        quoted: prev_q,
    }) = parts.last_mut()
    {
        if *prev_q == quoted {
            s.push(ch);
            return;
        }
    }
    parts.push(WordPart::Literal {
        text: ch.to_string(),
        quoted,
    });
}

fn push_literal_str(parts: &mut Vec<WordPart>, text: &str, quoted: bool) {
    if text.is_empty() {
        return;
    }
    if let Some(WordPart::Literal {
        text: s,
        quoted: prev_q,
    }) = parts.last_mut()
    {
        if *prev_q == quoted {
            s.push_str(text);
            return;
        }
    }
    parts.push(WordPart::Literal {
        text: text.to_string(),
        quoted,
    });
}

const MAX_SCAN_DEPTH: usize = 64;

pub(crate) fn scan_command_subst(
    input: &str,
    open_paren_idx: usize,
    depth: usize,
) -> Result<(String, usize), ParseError> {
    if depth > MAX_SCAN_DEPTH {
        return Err(ParseError::new(format!(
            "maximum command substitution nesting depth ({MAX_SCAN_DEPTH}) exceeded"
        )));
    }
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut i = open_paren_idx + 1;
    let mut paren_depth = 1usize;

    while i < len {
        let b = bytes[i];
        match b {
            b'\\' => {
                if i + 1 >= len {
                    return Err(ParseError::new("unterminated $(...) command substitution"));
                }
                let ch = input[i + 1..].chars().next().ok_or_else(|| {
                    ParseError::new("invalid UTF-8 inside $(...) command substitution")
                })?;
                i += 1 + ch.len_utf8();
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'\'' => {
                let mut dummy = Vec::new();
                i = parse_ansi_c_quote(input, i, &mut dummy)?;
            }
            b'$' if i + 2 < len && bytes[i + 1] == b'(' && bytes[i + 2] == b'(' => {
                let (_, next_i) = scan_arith(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                let (_, next_i) = scan_command_subst(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'\'' => {
                i += 1;
                while i < len && bytes[i] != b'\'' {
                    i += 1;
                }
                if i >= len {
                    return Err(ParseError::new(
                        "unterminated single-quoted string inside $(...)",
                    ));
                }
                i += 1;
            }
            b'"' => {
                i += 1;
                while i < len && bytes[i] != b'"' {
                    match bytes[i] {
                        b'\\' => {
                            if i + 1 >= len {
                                return Err(ParseError::new(
                                    "unterminated double-quoted string inside $(...)",
                                ));
                            }
                            let ch = input[i + 1..].chars().next().ok_or_else(|| {
                                ParseError::new("invalid UTF-8 inside $(...) double quote")
                            })?;
                            i += 1 + ch.len_utf8();
                        }
                        b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                            let (_, next_i) = scan_command_subst(input, i + 1, depth + 1)?;
                            i = next_i;
                        }
                        b'`' => {
                            let (_, next_i) = scan_backtick(input, i, true)?;
                            i = next_i;
                        }
                        _ => {
                            let ch = input[i..].chars().next().ok_or_else(|| {
                                ParseError::new("invalid UTF-8 inside $(...) double quote")
                            })?;
                            i += ch.len_utf8();
                        }
                    }
                }
                if i >= len {
                    return Err(ParseError::new(
                        "unterminated double-quoted string inside $(...)",
                    ));
                }
                i += 1;
            }
            b'`' => {
                let (_, next_i) = scan_backtick(input, i, false)?;
                i = next_i;
            }
            b'#' if i == open_paren_idx + 1
                || matches!(bytes[i - 1], b' ' | b'\t' | b'\n' | b';' | b'(' | b'|' | b'&') =>
            {
                while i < len && bytes[i] != b'\n' {
                    i += 1;
                }
            }
            b'(' => {
                paren_depth += 1;
                i += 1;
            }
            b')' => {
                paren_depth -= 1;
                if paren_depth == 0 {
                    return Ok((input[open_paren_idx + 1..i].to_string(), i + 1));
                }
                i += 1;
            }
            _ => {
                let ch = input[i..].chars().next().ok_or_else(|| {
                    ParseError::new("invalid UTF-8 inside $(...) command substitution")
                })?;
                i += ch.len_utf8();
            }
        }
    }

    Err(ParseError::new("unterminated $(...) command substitution"))
}

pub(crate) fn scan_backtick(
    input: &str,
    tick_idx: usize,
    in_double_quotes: bool,
) -> Result<(String, usize), ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut i = tick_idx + 1;
    let mut script = String::new();

    while i < len {
        let b = bytes[i];
        if b == b'`' {
            return Ok((script, i + 1));
        }
        if b == b'\\' {
            if i + 1 >= len {
                return Err(ParseError::new("unterminated backtick command substitution"));
            }
            let next = bytes[i + 1];
            if matches!(next, b'$' | b'`' | b'\\') || (in_double_quotes && next == b'"') {
                script.push(next as char);
                i += 2;
                continue;
            }
            if next == b'\n' {
                i += 2;
                continue;
            }
            script.push('\\');
            i += 1;
            continue;
        }
        let ch = input[i..].chars().next().ok_or_else(|| {
            ParseError::new("invalid UTF-8 inside backtick command substitution")
        })?;
        script.push(ch);
        i += ch.len_utf8();
    }

    Err(ParseError::new("unterminated backtick command substitution"))
}

pub(crate) fn scan_arith(
    input: &str,
    open_paren_idx: usize,
    depth: usize,
) -> Result<(String, usize), ParseError> {
    if depth > MAX_SCAN_DEPTH {
        return Err(ParseError::new(format!(
            "maximum arithmetic nesting depth ({MAX_SCAN_DEPTH}) exceeded"
        )));
    }
    let bytes = input.as_bytes();
    let len = bytes.len();
    // `open_paren_idx` points at the first `(` of `((`.
    let mut i = open_paren_idx + 2;
    let mut paren_depth = 0usize;

    while i < len {
        let b = bytes[i];
        match b {
            b'\\' => {
                if i + 1 >= len {
                    return Err(ParseError::new("unterminated $((...)) arithmetic expansion"));
                }
                let ch = input[i + 1..].chars().next().ok_or_else(|| {
                    ParseError::new("invalid UTF-8 inside $((...)) arithmetic expansion")
                })?;
                i += 1 + ch.len_utf8();
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'\'' => {
                let mut dummy = Vec::new();
                i = parse_ansi_c_quote(input, i, &mut dummy)?;
            }
            b'$' if i + 2 < len && bytes[i + 1] == b'(' && bytes[i + 2] == b'(' => {
                let (_, next_i) = scan_arith(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                let (_, next_i) = scan_command_subst(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'\'' => {
                i += 1;
                while i < len && bytes[i] != b'\'' {
                    let ch = input[i..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside $((...)) single quote")
                    })?;
                    i += ch.len_utf8();
                }
                if i >= len {
                    return Err(ParseError::new(
                        "unterminated single-quoted string inside $((...))",
                    ));
                }
                i += 1;
            }
            b'"' => {
                i += 1;
                while i < len && bytes[i] != b'"' {
                    match bytes[i] {
                        b'\\' => {
                            if i + 1 >= len {
                                return Err(ParseError::new(
                                    "unterminated double-quoted string inside $((...))",
                                ));
                            }
                            let ch = input[i + 1..].chars().next().ok_or_else(|| {
                                ParseError::new("invalid UTF-8 inside $((...)) double quote")
                            })?;
                            i += 1 + ch.len_utf8();
                        }
                        b'$' if i + 2 < len && bytes[i + 1] == b'(' && bytes[i + 2] == b'(' => {
                            let (_, next_i) = scan_arith(input, i + 1, depth + 1)?;
                            i = next_i;
                        }
                        b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                            let (_, next_i) = scan_command_subst(input, i + 1, depth + 1)?;
                            i = next_i;
                        }
                        b'`' => {
                            let (_, next_i) = scan_backtick(input, i, true)?;
                            i = next_i;
                        }
                        _ => {
                            let ch = input[i..].chars().next().ok_or_else(|| {
                                ParseError::new("invalid UTF-8 inside $((...)) double quote")
                            })?;
                            i += ch.len_utf8();
                        }
                    }
                }
                if i >= len {
                    return Err(ParseError::new(
                        "unterminated double-quoted string inside $((...))",
                    ));
                }
                i += 1;
            }
            b'$' if i + 2 < len && bytes[i + 1] == b'(' && bytes[i + 2] == b'(' => {
                let (_, next_i) = scan_arith(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                let (_, next_i) = scan_command_subst(input, i + 1, depth + 1)?;
                i = next_i;
            }
            b'`' => {
                let (_, next_i) = scan_backtick(input, i, false)?;
                i = next_i;
            }
            b'(' => {
                paren_depth += 1;
                i += 1;
            }
            b')' => {
                if paren_depth > 0 {
                    paren_depth -= 1;
                    i += 1;
                } else if i + 1 < len && bytes[i + 1] == b')' {
                    return Ok((input[open_paren_idx + 2..i].to_string(), i + 2));
                } else {
                    return Err(ParseError::new("unterminated $((...)) arithmetic expansion"));
                }
            }
            _ => {
                let ch = input[i..].chars().next().ok_or_else(|| {
                    ParseError::new("invalid UTF-8 inside $((...)) arithmetic expansion")
                })?;
                i += ch.len_utf8();
            }
        }
    }

    Err(ParseError::new("unterminated $((...)) arithmetic expansion"))
}

fn parse_ansi_c_quote(
    input: &str,
    start: usize,
    parts: &mut Vec<WordPart>,
) -> Result<usize, ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    // `start` points at `$`, `start + 1` points at `'`.
    let mut i = start + 2;
    let mut text = String::new();

    while i < len {
        let b = bytes[i];
        if b == b'\'' {
            push_literal_str(parts, &text, true);
            return Ok(i + 1);
        }
        if b == b'\\' {
            i += 1;
            if i >= len {
                return Err(ParseError::new("unterminated $'...' ANSI-C string"));
            }
            let esc = bytes[i];
            match esc {
                b'a' => {
                    text.push('\x07');
                    i += 1;
                }
                b'b' => {
                    text.push('\x08');
                    i += 1;
                }
                b'e' | b'E' => {
                    text.push('\x1b');
                    i += 1;
                }
                b'f' => {
                    text.push('\x0c');
                    i += 1;
                }
                b'n' => {
                    text.push('\n');
                    i += 1;
                }
                b'r' => {
                    text.push('\r');
                    i += 1;
                }
                b't' => {
                    text.push('\t');
                    i += 1;
                }
                b'v' => {
                    text.push('\x0b');
                    i += 1;
                }
                b'\\' => {
                    text.push('\\');
                    i += 1;
                }
                b'\'' => {
                    text.push('\'');
                    i += 1;
                }
                b'"' => {
                    text.push('"');
                    i += 1;
                }
                b'?' => {
                    text.push('?');
                    i += 1;
                }
                b'x' => {
                    i += 1;
                    let mut val = 0u32;
                    let mut count = 0;
                    while count < 2 && i < len && bytes[i].is_ascii_hexdigit() {
                        let d = (bytes[i] as char).to_digit(16).unwrap_or(0);
                        val = (val << 4) | d;
                        i += 1;
                        count += 1;
                    }
                    if count == 0 {
                        text.push('\\');
                        text.push('x');
                    } else {
                        text.push(char::from((val & 0xFF) as u8));
                    }
                }
                b'u' | b'U' => {
                    let max_digits = if esc == b'u' { 4 } else { 8 };
                    i += 1;
                    let mut val = 0u32;
                    let mut count = 0;
                    while count < max_digits && i < len && bytes[i].is_ascii_hexdigit() {
                        let d = (bytes[i] as char).to_digit(16).unwrap_or(0);
                        val = (val << 4) | d;
                        i += 1;
                        count += 1;
                    }
                    if count == 0 {
                        text.push('\\');
                        text.push(esc as char);
                    } else if let Some(c) = char::from_u32(val) {
                        text.push(c);
                    } else {
                        return Err(ParseError::new("invalid Unicode escape in $'...' string"));
                    }
                }
                b'0'..=b'7' => {
                    let mut val = 0u32;
                    let mut count = 0;
                    while count < 3 && i < len && (b'0'..=b'7').contains(&bytes[i]) {
                        val = (val << 3) | u32::from(bytes[i] - b'0');
                        i += 1;
                        count += 1;
                    }
                    text.push(char::from((val & 0xFF) as u8));
                }
                b'c' => {
                    i += 1;
                    if i >= len {
                        return Err(ParseError::new("unterminated $'...' ANSI-C string"));
                    }
                    let ctrl = bytes[i];
                    i += 1;
                    let ch = if ctrl == b'?' {
                        '\x7f'
                    } else {
                        char::from(ctrl.to_ascii_uppercase() & 0x1F)
                    };
                    text.push(ch);
                }
                _ => {
                    let ch = input[i..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside $'...' ANSI-C string")
                    })?;
                    text.push('\\');
                    text.push(ch);
                    i += ch.len_utf8();
                }
            }
            continue;
        }
        let ch = input[i..]
            .chars()
            .next()
            .ok_or_else(|| ParseError::new("invalid UTF-8 inside $'...' ANSI-C string"))?;
        text.push(ch);
        i += ch.len_utf8();
    }

    Err(ParseError::new("unterminated $'...' ANSI-C string"))
}

fn parse_dollar(
    input: &str,
    start: usize,
    parts: &mut Vec<WordPart>,
    quoted: bool,
) -> Result<usize, ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    // `start` points at `$`.
    if start + 1 >= len {
        push_literal(parts, '$', quoted);
        return Ok(start + 1);
    }

    let next = bytes[start + 1];
    if !quoted && next == b'\'' {
        return parse_ansi_c_quote(input, start, parts);
    }
    if next == b'(' {
        if start + 2 < len && bytes[start + 2] == b'(' {
            let (expr, next_i) = scan_arith(input, start + 1, 0)?;
            parts.push(WordPart::Arith { expr, quoted });
            return Ok(next_i);
        }
        let (script, next_i) = scan_command_subst(input, start + 1, 0)?;
        parts.push(WordPart::CommandSubst { script, quoted });
        return Ok(next_i);
    }

    if next == b'{' {
        let mut j = start + 2;
        let mut brace_depth = 1usize;
        while j < len && brace_depth > 0 {
            match bytes[j] {
                b'\\' => {
                    if j + 1 >= len {
                        return Err(ParseError::new("unterminated ${...} variable expansion"));
                    }
                    let ch = input[j + 1..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside ${...} variable expansion")
                    })?;
                    j += 1 + ch.len_utf8();
                }
                b'\'' if !quoted => {
                    j += 1;
                    while j < len && bytes[j] != b'\'' {
                        let ch = input[j..].chars().next().ok_or_else(|| {
                            ParseError::new("invalid UTF-8 inside ${...} single quote")
                        })?;
                        j += ch.len_utf8();
                    }
                    if j >= len {
                        return Err(ParseError::new(
                            "unterminated single-quoted string inside ${...}",
                        ));
                    }
                    j += 1;
                }
                b'"' => {
                    j += 1;
                    while j < len && bytes[j] != b'"' {
                        match bytes[j] {
                            b'\\' => {
                                if j + 1 >= len {
                                    return Err(ParseError::new(
                                        "unterminated double-quoted string inside ${...}",
                                    ));
                                }
                                let ch = input[j + 1..].chars().next().ok_or_else(|| {
                                    ParseError::new("invalid UTF-8 inside ${...} double quote")
                                })?;
                                j += 1 + ch.len_utf8();
                            }
                            _ => {
                                let ch = input[j..].chars().next().ok_or_else(|| {
                                    ParseError::new("invalid UTF-8 inside ${...} double quote")
                                })?;
                                j += ch.len_utf8();
                            }
                        }
                    }
                    if j >= len {
                        return Err(ParseError::new(
                            "unterminated double-quoted string inside ${...}",
                        ));
                    }
                    j += 1;
                }
                b'{' => {
                    brace_depth += 1;
                    j += 1;
                }
                b'}' => {
                    brace_depth -= 1;
                    if brace_depth == 0 {
                        break;
                    }
                    j += 1;
                }
                _ => {
                    let ch = input[j..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside ${...} variable expansion")
                    })?;
                    j += ch.len_utf8();
                }
            }
        }
        if j >= len || brace_depth != 0 {
            return Err(ParseError::new("unterminated ${...} variable expansion"));
        }
        let expr = &input[start + 2..j];
        if expr.is_empty() {
            return Err(ParseError::new("empty ${} variable expansion"));
        }
        parts.push(WordPart::BracedVar {
            expr: expr.to_string(),
            quoted,
        });
        return Ok(j + 1);
    }

    if is_special_var_char(next) {
        parts.push(WordPart::Var {
            name: (next as char).to_string(),
            quoted,
        });
        return Ok(start + 2);
    }

    if is_var_start(next) {
        let mut j = start + 2;
        while j < len && is_var_char(bytes[j]) {
            j += 1;
        }
        parts.push(WordPart::Var {
            name: input[start + 1..j].to_string(),
            quoted,
        });
        return Ok(j);
    }

    push_literal(parts, '$', quoted);
    Ok(start + 1)
}

fn parse_word(input: &str, start: usize) -> Result<(Word, usize), ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut i = start;
    let mut parts = Vec::new();
    let mut quoted = false;
    let tilde_prefix = bytes[i] == b'~';

    while i < len {
        let b = bytes[i];
        if matches!(
            b,
            b' ' | b'\t' | b'\r' | b'\n' | b';' | b'|' | b'&' | b'<' | b'>' | b'(' | b')'
        ) {
            break;
        }

        match b {
            b'\'' => {
                quoted = true;
                i += 1;
                let quote_start = i;
                while i < len && bytes[i] != b'\'' {
                    i += 1;
                }
                if i >= len {
                    return Err(ParseError::new("unterminated single-quoted string"));
                }
                push_literal_str(&mut parts, &input[quote_start..i], true);
                i += 1;
            }
            b'"' => {
                quoted = true;
                i += 1;
                loop {
                    if i >= len {
                        return Err(ParseError::new("unterminated double-quoted string"));
                    }
                    let db = bytes[i];
                    if db == b'"' {
                        i += 1;
                        break;
                    }
                    if db == b'\\' {
                        if i + 1 >= len {
                            return Err(ParseError::new("trailing backslash inside double quotes"));
                        }
                        let esc = bytes[i + 1];
                        if esc == b'\n' {
                            i += 2;
                            continue;
                        }
                        if matches!(esc, b'"' | b'\\' | b'$' | b'`') {
                            push_literal(&mut parts, esc as char, true);
                            i += 2;
                            continue;
                        }
                        // POSIX preserves literal backslash before non-special chars in double quotes.
                        push_literal(&mut parts, '\\', true);
                        i += 1;
                        continue;
                    }
                    if db == b'$' {
                        i = parse_dollar(input, i, &mut parts, true)?;
                        continue;
                    }
                    if db == b'`' {
                        let (script, next_i) = scan_backtick(input, i, true)?;
                        parts.push(WordPart::CommandSubst {
                            script,
                            quoted: true,
                        });
                        i = next_i;
                        continue;
                    }
                    let ch = input[i..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside double-quoted string")
                    })?;
                    push_literal(&mut parts, ch, true);
                    i += ch.len_utf8();
                }
            }
            b'\\' => {
                if i + 1 >= len {
                    i += 1;
                    break;
                }
                if bytes[i + 1] == b'\n' {
                    i += 2;
                    continue;
                }
                let ch = input[i + 1..]
                    .chars()
                    .next()
                    .ok_or_else(|| ParseError::new("invalid UTF-8 after backslash"))?;
                push_literal(&mut parts, ch, true);
                i += 1 + ch.len_utf8();
            }
            b'$' => {
                if i + 1 < len && bytes[i + 1] == b'\'' {
                    quoted = true;
                }
                i = parse_dollar(input, i, &mut parts, false)?;
            }
            b'`' => {
                let (script, next_i) = scan_backtick(input, i, false)?;
                parts.push(WordPart::CommandSubst {
                    script,
                    quoted: false,
                });
                i = next_i;
            }
            _ => {
                let ch = input[i..]
                    .chars()
                    .next()
                    .ok_or_else(|| ParseError::new("invalid UTF-8 in word"))?;
                push_literal(&mut parts, ch, false);
                i += ch.len_utf8();
            }
        }
    }

    Ok((
        Word {
            parts,
            quoted,
            tilde_prefix,
        },
        i,
    ))
}

fn as_unquoted_keyword(tok: &Token) -> Option<&str> {
    let Token::Word(w) = tok else {
        return None;
    };
    if w.quoted || w.parts.len() != 1 {
        return None;
    }
    match &w.parts[0] {
        WordPart::Literal {
            text,
            quoted: false,
        } => Some(text.as_str()),
        _ => None,
    }
}

const MAX_PARSE_DEPTH: usize = 64;

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
    depth: usize,
}

impl Parser {
    fn enter_depth(&mut self) -> Result<(), ParseError> {
        self.depth += 1;
        if self.depth > MAX_PARSE_DEPTH {
            return Err(ParseError::new(format!(
                "maximum compound command nesting depth ({MAX_PARSE_DEPTH}) exceeded"
            )));
        }
        Ok(())
    }

    fn leave_depth(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn next(&mut self) -> Option<Token> {
        let tok = self.tokens.get(self.pos).cloned();
        if tok.is_some() {
            self.pos += 1;
        }
        tok
    }

    fn skip_newlines(&mut self) {
        while matches!(self.peek(), Some(Token::Newline)) {
            self.pos += 1;
        }
    }

    fn skip_separators(&mut self) {
        while matches!(self.peek(), Some(Token::Newline | Token::Semi)) {
            self.pos += 1;
        }
    }

    fn peek_keyword(&self) -> Option<&str> {
        self.peek().and_then(as_unquoted_keyword)
    }

    fn consume_keyword(&mut self, expected: &str) -> bool {
        if self.peek_keyword() == Some(expected) {
            self.next();
            true
        } else {
            false
        }
    }

    fn parse_program_until(
        &mut self,
        stop_keywords: &[&str],
        stop_on_rparen: bool,
        stop_on_double_semi: bool,
    ) -> Result<Vec<ListNode>, ParseError> {
        self.enter_depth()?;
        let res = self.parse_program_until_inner(stop_keywords, stop_on_rparen, stop_on_double_semi);
        self.leave_depth();
        res
    }

    fn parse_program_until_inner(
        &mut self,
        stop_keywords: &[&str],
        stop_on_rparen: bool,
        stop_on_double_semi: bool,
    ) -> Result<Vec<ListNode>, ParseError> {
        let mut lists = Vec::new();
        self.skip_separators();

        while let Some(tok) = self.peek() {
            if stop_on_rparen && matches!(tok, Token::RParen) {
                break;
            }
            if stop_on_double_semi && matches!(tok, Token::DoubleSemi) {
                break;
            }
            if matches!(tok, Token::RParen) {
                return Err(ParseError::new("unexpected ')'"));
            }
            if matches!(tok, Token::DoubleSemi) {
                return Err(ParseError::new("unexpected ';;'"));
            }
            if let Some(kw) = as_unquoted_keyword(tok) {
                if stop_keywords.contains(&kw) {
                    break;
                }
            }

            let list = self.parse_list_until(stop_keywords, stop_on_rparen, stop_on_double_semi)?;
            lists.push(list);
            self.skip_separators();
        }

        Ok(lists)
    }

    fn parse_list_until(
        &mut self,
        stop_keywords: &[&str],
        stop_on_rparen: bool,
        stop_on_double_semi: bool,
    ) -> Result<ListNode, ParseError> {
        let first = self.parse_pipeline()?;
        let mut rest = Vec::new();

        loop {
            let op = match self.peek() {
                Some(Token::AndIf) => ListOp::And,
                Some(Token::OrIf) => ListOp::Or,
                Some(Token::Semi) => {
                    self.next();
                    self.skip_newlines();
                    if self.at_list_end_until(stop_keywords, stop_on_rparen, stop_on_double_semi) {
                        break;
                    }
                    ListOp::Seq
                }
                _ => break,
            };

            if op != ListOp::Seq {
                self.next();
                self.skip_newlines();
            }

            let next_pipeline = self.parse_pipeline()?;
            rest.push((op, next_pipeline));
        }

        Ok(ListNode { first, rest })
    }

    fn at_list_end_until(
        &self,
        stop_keywords: &[&str],
        stop_on_rparen: bool,
        stop_on_double_semi: bool,
    ) -> bool {
        match self.peek() {
            None | Some(Token::Newline | Token::Semi) => true,
            Some(Token::RParen) => stop_on_rparen,
            Some(Token::DoubleSemi) => stop_on_double_semi,
            Some(tok) => as_unquoted_keyword(tok).is_some_and(|kw| stop_keywords.contains(&kw)),
        }
    }

    fn parse_pipeline(&mut self) -> Result<Pipeline, ParseError> {
        let mut commands = vec![self.parse_command()?];

        while matches!(self.peek(), Some(Token::Pipe)) {
            self.next();
            self.skip_newlines();
            commands.push(self.parse_command()?);
        }

        Ok(Pipeline { commands })
    }

    fn parse_trailing_redirections(&mut self) -> Result<Vec<Redirection>, ParseError> {
        let mut redirections = Vec::new();
        while self.is_redir_token() {
            redirections.push(self.parse_redirection()?);
        }
        Ok(redirections)
    }

    fn parse_command(&mut self) -> Result<Command, ParseError> {
        if matches!(self.peek(), Some(Token::LParen)) {
            self.next();
            let body = self.parse_program_until(&[], true, false)?;
            if !matches!(self.next(), Some(Token::RParen)) {
                return Err(ParseError::new("expected ')' to close subshell"));
            }
            if body.is_empty() {
                return Err(ParseError::new("empty subshell '( )' is invalid"));
            }
            let redirections = self.parse_trailing_redirections()?;
            return Ok(Command::Subshell { body, redirections });
        }

        if let Some(kw) = self.peek_keyword().map(str::to_owned) {
            match kw.as_str() {
                "{" => return self.parse_brace_group(),
                "for" => return self.parse_for(),
                "if" => return self.parse_if(),
                "while" => return self.parse_while(false),
                "until" => return self.parse_while(true),
                "case" => return self.parse_case(),
                "done" | "fi" | "then" | "elif" | "else" | "}" | "do" | "esac" => {
                    return Err(ParseError::new(format!("unexpected keyword '{kw}'")));
                }
                _ => {}
            }
        }

        let mut assignments = Vec::new();
        let mut args = Vec::new();
        let mut redirections = Vec::new();

        loop {
            if self.is_redir_token() {
                redirections.push(self.parse_redirection()?);
                continue;
            }
            match self.peek() {
                Some(Token::Word(_)) => {
                    let Some(Token::Word(word)) = self.next() else {
                        unreachable!();
                    };
                    if args.is_empty() {
                        if let Some((name, val_word)) = try_split_assignment(&word) {
                            assignments.push((name, val_word));
                            continue;
                        }
                    }
                    args.push(word);
                }
                _ => break,
            }
        }

        if assignments.is_empty() && args.is_empty() && redirections.is_empty() {
            return Err(ParseError::new("expected command"));
        }

        Ok(Command::Simple(SimpleCommand {
            assignments,
            args,
            redirections,
        }))
    }

    fn parse_brace_group(&mut self) -> Result<Command, ParseError> {
        self.next(); // consume '{'
        let body = self.parse_program_until(&["}"], false, false)?;
        if !self.consume_keyword("}") {
            return Err(ParseError::new("expected '}' to close brace group"));
        }
        if body.is_empty() {
            return Err(ParseError::new("empty brace group '{ }' is invalid"));
        }
        let redirections = self.parse_trailing_redirections()?;
        Ok(Command::BraceGroup { body, redirections })
    }

    fn parse_for(&mut self) -> Result<Command, ParseError> {
        self.next(); // consume 'for'
        let var_word = match self.next() {
            Some(Token::Word(w)) => w,
            _ => return Err(ParseError::new("expected loop variable name after 'for'")),
        };
        if var_word.quoted || var_word.parts.len() != 1 {
            return Err(ParseError::new("invalid loop variable name after 'for'"));
        }
        let var = match &var_word.parts[0] {
            WordPart::Literal {
                text,
                quoted: false,
            } if is_valid_assignment_name(text) => text.clone(),
            _ => return Err(ParseError::new("invalid loop variable name after 'for'")),
        };

        self.skip_newlines();
        let items = if self.consume_keyword("in") {
            let mut list = Vec::new();
            while let Some(tok) = self.peek() {
                if matches!(tok, Token::Semi | Token::Newline) {
                    break;
                }
                match self.next() {
                    Some(Token::Word(w)) => list.push(w),
                    _ => return Err(ParseError::new("unexpected token in 'for ... in' list")),
                }
            }
            if !matches!(self.peek(), Some(Token::Semi | Token::Newline)) {
                return Err(ParseError::new("expected ';' or newline after 'for' items"));
            }
            Some(list)
        } else {
            None
        };

        self.skip_separators();
        if !self.consume_keyword("do") {
            return Err(ParseError::new("expected 'do' in 'for' loop"));
        }
        let body = self.parse_program_until(&["done"], false, false)?;
        if !self.consume_keyword("done") {
            return Err(ParseError::new("expected 'done' to close 'for' loop"));
        }
        if body.is_empty() {
            return Err(ParseError::new("empty body in 'for' loop"));
        }
        let redirections = self.parse_trailing_redirections()?;
        Ok(Command::For {
            var,
            items,
            body,
            redirections,
        })
    }

    fn parse_if(&mut self) -> Result<Command, ParseError> {
        self.next(); // consume 'if'
        let mut branches = Vec::new();

        loop {
            let cond = self.parse_program_until(&["then"], false, false)?;
            if cond.is_empty() {
                return Err(ParseError::new("expected condition in 'if'/'elif'"));
            }
            if !self.consume_keyword("then") {
                return Err(ParseError::new("expected 'then' in 'if' statement"));
            }
            let body = self.parse_program_until(&["elif", "else", "fi"], false, false)?;
            if body.is_empty() {
                return Err(ParseError::new("expected body after 'then'"));
            }
            branches.push((cond, body));

            if !self.consume_keyword("elif") {
                break;
            }
        }

        let else_body = if self.consume_keyword("else") {
            let eb = self.parse_program_until(&["fi"], false, false)?;
            if eb.is_empty() {
                return Err(ParseError::new("expected body after 'else'"));
            }
            Some(eb)
        } else {
            None
        };

        if !self.consume_keyword("fi") {
            return Err(ParseError::new("expected 'fi' to close 'if' statement"));
        }
        let redirections = self.parse_trailing_redirections()?;
        Ok(Command::If {
            branches,
            else_body,
            redirections,
        })
    }

    fn parse_while(&mut self, until: bool) -> Result<Command, ParseError> {
        self.next(); // consume 'while' or 'until'
        let cond = self.parse_program_until(&["do"], false, false)?;
        if cond.is_empty() {
            return Err(ParseError::new("expected condition in loop"));
        }
        if !self.consume_keyword("do") {
            return Err(ParseError::new("expected 'do' in loop"));
        }
        let body = self.parse_program_until(&["done"], false, false)?;
        if !self.consume_keyword("done") {
            return Err(ParseError::new("expected 'done' to close loop"));
        }
        if body.is_empty() {
            return Err(ParseError::new("empty body in loop"));
        }
        let redirections = self.parse_trailing_redirections()?;
        Ok(Command::While {
            until,
            cond,
            body,
            redirections,
        })
    }

    fn parse_case(&mut self) -> Result<Command, ParseError> {
        self.next(); // consume 'case'
        let word = match self.next() {
            Some(Token::Word(w)) => w,
            _ => return Err(ParseError::new("expected word after 'case'")),
        };

        self.skip_newlines();
        if !self.consume_keyword("in") {
            return Err(ParseError::new("expected 'in' in 'case' statement"));
        }
        self.skip_newlines();

        let mut arms = Vec::new();
        loop {
            self.skip_newlines();
            if self.consume_keyword("esac") {
                break;
            }
            if self.peek().is_none() {
                return Err(ParseError::new("expected 'esac' to close 'case' statement"));
            }

            if matches!(self.peek(), Some(Token::LParen)) {
                self.next();
            }

            let mut patterns = Vec::new();
            loop {
                match self.next() {
                    Some(Token::Word(w)) => patterns.push(w),
                    _ => return Err(ParseError::new("expected pattern in 'case' arm")),
                }
                if matches!(self.peek(), Some(Token::Pipe)) {
                    self.next();
                    continue;
                }
                break;
            }

            if !matches!(self.next(), Some(Token::RParen)) {
                return Err(ParseError::new("expected ')' after 'case' pattern"));
            }

            let body = self.parse_program_until(&["esac"], false, true)?;
            arms.push((patterns, body));

            if matches!(self.peek(), Some(Token::DoubleSemi)) {
                self.next();
                continue;
            }

            self.skip_newlines();
            if self.consume_keyword("esac") {
                break;
            }

            return Err(ParseError::new("expected ';;' or 'esac' after 'case' arm"));
        }

        let redirections = self.parse_trailing_redirections()?;
        Ok(Command::Case {
            word,
            arms,
            redirections,
        })
    }

    fn is_redir_token(&self) -> bool {
        matches!(
            self.peek(),
            Some(Token::RedirOp { .. } | Token::DupOp { .. })
        )
    }

    fn parse_redirection(&mut self) -> Result<Redirection, ParseError> {
        match self.next() {
            Some(Token::DupOp { src_fd, dst_fd }) => match (src_fd, dst_fd) {
                (2, 1) => Ok(Redirection {
                    kind: RedirKind::DupErrToOut,
                    target: RedirTarget::Fd(1),
                }),
                (1, 2) => Ok(Redirection {
                    kind: RedirKind::DupOutToErr,
                    target: RedirTarget::Fd(2),
                }),
                (1, 1) => Ok(Redirection {
                    kind: RedirKind::DupIdentity,
                    target: RedirTarget::Fd(1),
                }),
                (2, 2) => Ok(Redirection {
                    kind: RedirKind::DupIdentity,
                    target: RedirTarget::Fd(2),
                }),
                _ => Err(ParseError::new(format!(
                    "unsupported fd duplication {src_fd}>&{dst_fd}"
                ))),
            },
            Some(Token::RedirOp { fd, op }) => {
                let target_word = match self.next() {
                    Some(Token::Word(w)) => w,
                    _ => return Err(ParseError::new("expected redirection target path")),
                };
                let target = if !target_word.quoted
                    && target_word.parts.len() == 1
                    && matches!(
                        &target_word.parts[0],
                        WordPart::Literal {
                            text: s,
                            quoted: false
                        } if s == "/dev/null"
                    ) {
                    RedirTarget::DevNull
                } else {
                    RedirTarget::File(target_word)
                };

                let kind = match (fd, op) {
                    (None | Some(0), RedirOpKind::Less) => RedirKind::Input,
                    (None | Some(1), RedirOpKind::Greater) => RedirKind::OutputTrunc,
                    (None | Some(1), RedirOpKind::DGreater) => RedirKind::OutputAppend,
                    (Some(2), RedirOpKind::Greater) => RedirKind::ErrTrunc,
                    (Some(2), RedirOpKind::DGreater) => RedirKind::ErrAppend,
                    (None, RedirOpKind::AndGreater) => RedirKind::BothTrunc,
                    (None, RedirOpKind::AndDGreater) => RedirKind::BothAppend,
                    _ => return Err(ParseError::new("unsupported redirection file descriptor")),
                };

                Ok(Redirection { kind, target })
            }
            _ => Err(ParseError::new("expected redirection")),
        }
    }
}

fn try_split_assignment(word: &Word) -> Option<(String, Word)> {
    let first = word.parts.first()?;
    let WordPart::Literal {
        text: lit,
        quoted: false,
    } = first
    else {
        return None;
    };
    let eq_pos = lit.find('=')?;
    let name = &lit[..eq_pos];
    if !is_valid_assignment_name(name) {
        return None;
    }

    let mut val_parts = Vec::new();
    let rest_of_first = &lit[eq_pos + 1..];
    if !rest_of_first.is_empty() {
        val_parts.push(WordPart::Literal {
            text: rest_of_first.to_string(),
            quoted: false,
        });
    }
    val_parts.extend(word.parts.iter().skip(1).cloned());

    Some((
        name.to_string(),
        Word {
            parts: val_parts,
            quoted: word.quoted,
            tilde_prefix: rest_of_first.starts_with('~'),
        },
    ))
}

/// Parses a POSIX shell command string into a sequence of list nodes.
pub fn parse(input: &str) -> Result<Vec<ListNode>, ParseError> {
    let tokens = tokenize(input)?;
    let mut parser = Parser {
        tokens,
        pos: 0,
        depth: 0,
    };
    parser.parse_program_until(&[], false, false)
}
