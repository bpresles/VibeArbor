//! Pure-Rust POSIX shell lexer and recursive-descent AST parser.

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WordPart {
    Literal(String),
    Var(String),
    BracedVar(String),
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
            tokens.push(Token::Semi);
            i += 1;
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

fn push_literal(parts: &mut Vec<WordPart>, ch: char) {
    if let Some(WordPart::Literal(s)) = parts.last_mut() {
        s.push(ch);
    } else {
        parts.push(WordPart::Literal(ch.to_string()));
    }
}

fn push_literal_str(parts: &mut Vec<WordPart>, text: &str) {
    if text.is_empty() {
        return;
    }
    if let Some(WordPart::Literal(s)) = parts.last_mut() {
        s.push_str(text);
    } else {
        parts.push(WordPart::Literal(text.to_string()));
    }
}

fn parse_dollar(input: &str, start: usize, parts: &mut Vec<WordPart>) -> Result<usize, ParseError> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    // `start` points at `$`.
    if start + 1 >= len {
        push_literal(parts, '$');
        return Ok(start + 1);
    }

    let next = bytes[start + 1];
    if next == b'{' {
        let mut j = start + 2;
        while j < len && bytes[j] != b'}' {
            j += 1;
        }
        if j >= len {
            return Err(ParseError::new("unterminated ${...} variable expansion"));
        }
        let expr = &input[start + 2..j];
        if expr.is_empty() {
            return Err(ParseError::new("empty ${} variable expansion"));
        }
        parts.push(WordPart::BracedVar(expr.to_string()));
        return Ok(j + 1);
    }

    if is_special_var_char(next) {
        parts.push(WordPart::Var((next as char).to_string()));
        return Ok(start + 2);
    }

    if is_var_start(next) {
        let mut j = start + 2;
        while j < len && is_var_char(bytes[j]) {
            j += 1;
        }
        parts.push(WordPart::Var(input[start + 1..j].to_string()));
        return Ok(j);
    }

    push_literal(parts, '$');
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
                push_literal_str(&mut parts, &input[quote_start..i]);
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
                            push_literal(&mut parts, esc as char);
                            i += 2;
                            continue;
                        }
                        // POSIX preserves literal backslash before non-special chars in double quotes.
                        push_literal(&mut parts, '\\');
                        i += 1;
                        continue;
                    }
                    if db == b'$' {
                        i = parse_dollar(input, i, &mut parts)?;
                        continue;
                    }
                    let ch = input[i..].chars().next().ok_or_else(|| {
                        ParseError::new("invalid UTF-8 inside double-quoted string")
                    })?;
                    push_literal(&mut parts, ch);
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
                push_literal(&mut parts, ch);
                i += 1 + ch.len_utf8();
            }
            b'$' => {
                i = parse_dollar(input, i, &mut parts)?;
            }
            _ => {
                let ch = input[i..]
                    .chars()
                    .next()
                    .ok_or_else(|| ParseError::new("invalid UTF-8 in word"))?;
                push_literal(&mut parts, ch);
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

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
}

impl Parser {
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

    fn parse_program(&mut self, stop_on_rparen: bool) -> Result<Vec<ListNode>, ParseError> {
        let mut lists = Vec::new();
        self.skip_separators();

        while let Some(tok) = self.peek() {
            if stop_on_rparen && matches!(tok, Token::RParen) {
                break;
            }
            if matches!(tok, Token::RParen) {
                return Err(ParseError::new("unexpected ')'"));
            }

            let list = self.parse_list(stop_on_rparen)?;
            lists.push(list);
            self.skip_separators();
        }

        Ok(lists)
    }

    fn parse_list(&mut self, stop_on_rparen: bool) -> Result<ListNode, ParseError> {
        let first = self.parse_pipeline()?;
        let mut rest = Vec::new();

        loop {
            let op = match self.peek() {
                Some(Token::AndIf) => ListOp::And,
                Some(Token::OrIf) => ListOp::Or,
                Some(Token::Semi) => {
                    self.next();
                    self.skip_newlines();
                    if self.at_list_end(stop_on_rparen) {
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

    fn at_list_end(&self, stop_on_rparen: bool) -> bool {
        match self.peek() {
            None | Some(Token::Newline | Token::Semi) => true,
            Some(Token::RParen) => stop_on_rparen,
            _ => false,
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

    fn parse_command(&mut self) -> Result<Command, ParseError> {
        if matches!(self.peek(), Some(Token::LParen)) {
            self.next();
            let body = self.parse_program(true)?;
            if !matches!(self.next(), Some(Token::RParen)) {
                return Err(ParseError::new("expected ')' to close subshell"));
            }
            if body.is_empty() {
                return Err(ParseError::new("empty subshell '( )' is invalid"));
            }
            let mut redirections = Vec::new();
            while self.is_redir_token() {
                redirections.push(self.parse_redirection()?);
            }
            return Ok(Command::Subshell { body, redirections });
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
                    && matches!(&target_word.parts[0], WordPart::Literal(s) if s == "/dev/null")
                {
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
    let WordPart::Literal(lit) = first else {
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
        val_parts.push(WordPart::Literal(rest_of_first.to_string()));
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
    let mut parser = Parser { tokens, pos: 0 };
    parser.parse_program(false)
}
