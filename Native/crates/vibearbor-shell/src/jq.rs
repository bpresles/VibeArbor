//! Bounded pure-Rust `jq` lexer, recursive-descent AST parser, and evaluator.

use serde_json::{Map, Number, Value};
use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering as AtomicOrdering};

use crate::output::{read_file_bounded, ReadBoundedError, MAX_JQ_OUTPUT_BYTES, MAX_READ_FILE_BYTES};
use crate::sandbox::SandboxPolicy;

const MAX_DEPTH: usize = 64;
const MAX_OUTPUT_ITEMS: usize = 100_000;
const MAX_OUTPUT_BYTES: usize = MAX_JQ_OUTPUT_BYTES;

#[derive(Debug, Default)]
struct JqOptions {
    raw_output: bool,
    compact_output: bool,
    exit_status: bool,
    sort_keys: bool,
    null_input: bool,
    slurp: bool,
    vars: BTreeMap<String, Value>,
}

#[derive(Debug)]
enum JqError {
    Runtime(String),
    Fatal(String),
    Interrupted,
}

impl JqError {
    fn exit_code(&self) -> i32 {
        match self {
            JqError::Interrupted => 130,
            JqError::Runtime(_) | JqError::Fatal(_) => 5,
        }
    }

    fn message(&self) -> &str {
        match self {
            JqError::Runtime(m) | JqError::Fatal(m) => m,
            JqError::Interrupted => "Interrupted",
        }
    }
}

struct EvalBudget<'a> {
    items: usize,
    interrupt_flag: &'a AtomicBool,
}

impl<'a> EvalBudget<'a> {
    fn new(interrupt_flag: &'a AtomicBool) -> Self {
        Self {
            items: 0,
            interrupt_flag,
        }
    }

    fn check_interrupt(&self) -> Result<(), JqError> {
        if self.interrupt_flag.load(AtomicOrdering::SeqCst) {
            Err(JqError::Interrupted)
        } else {
            Ok(())
        }
    }

    fn tick_items(&mut self, count: usize) -> Result<(), JqError> {
        self.check_interrupt()?;
        self.items = self.items.saturating_add(count);
        if self.items > MAX_OUTPUT_ITEMS {
            return Err(JqError::Fatal(format!(
                "output item limit exceeded (max {MAX_OUTPUT_ITEMS})"
            )));
        }
        Ok(())
    }

    fn check_bytes(&self, bytes: usize) -> Result<(), JqError> {
        if bytes > MAX_OUTPUT_BYTES {
            Err(JqError::Fatal(format!(
                "output byte limit exceeded (max {MAX_OUTPUT_BYTES} bytes)"
            )))
        } else {
            Ok(())
        }
    }
}

#[derive(Debug, Clone)]
enum TokenKind {
    Dot,
    DotDot,
    Pipe,
    Comma,
    Semi,
    Colon,
    Question,
    LParen,
    RParen,
    LBracket,
    RBracket,
    LBrace,
    RBrace,
    Alt, // //
    Eq,           // ==
    Ne,           // !=
    Lt,           // <
    Le,           // <=
    Gt,           // >
    Ge,           // >=
    Assign,       // =
    UpdateAssign, // |=
    AddAssign,    // +=
    SubAssign,    // -=
    MulAssign,    // *=
    DivAssign,    // /=
    ModAssign,    // %=
    AltAssign,    // //=
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Ident(String),
    Var(String),
    Number(Number),
    Str(Vec<LexStrPart>),
}

#[derive(Debug, Clone)]
enum LexStrPart {
    Lit(String),
    Interp(String),
}

#[derive(Debug, Clone)]
struct Token {
    kind: TokenKind,
    space_before: bool,
}

fn is_ident_start(ch: char) -> bool {
    ch.is_ascii_alphabetic() || ch == '_'
}

fn is_ident_cont(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_'
}

fn tokenize(input: &str) -> Result<Vec<Token>, String> {
    let chars: Vec<char> = input.chars().collect();
    let len = chars.len();
    let mut i = 0usize;
    let mut tokens = Vec::new();
    let mut space_before = true;

    while i < len {
        let ch = chars[i];
        if ch.is_whitespace() {
            space_before = true;
            i += 1;
            continue;
        }
        if ch == '#' {
            while i < len && chars[i] != '\n' {
                i += 1;
            }
            space_before = true;
            continue;
        }

        let sb = space_before;
        space_before = false;

        match ch {
            '|' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::UpdateAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Pipe,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            ',' => {
                tokens.push(Token {
                    kind: TokenKind::Comma,
                    space_before: sb,
                });
                i += 1;
            }
            ';' => {
                tokens.push(Token {
                    kind: TokenKind::Semi,
                    space_before: sb,
                });
                i += 1;
            }
            ':' => {
                tokens.push(Token {
                    kind: TokenKind::Colon,
                    space_before: sb,
                });
                i += 1;
            }
            '?' => {
                tokens.push(Token {
                    kind: TokenKind::Question,
                    space_before: sb,
                });
                i += 1;
            }
            '(' => {
                tokens.push(Token {
                    kind: TokenKind::LParen,
                    space_before: sb,
                });
                i += 1;
            }
            ')' => {
                tokens.push(Token {
                    kind: TokenKind::RParen,
                    space_before: sb,
                });
                i += 1;
            }
            '[' => {
                tokens.push(Token {
                    kind: TokenKind::LBracket,
                    space_before: sb,
                });
                i += 1;
            }
            ']' => {
                tokens.push(Token {
                    kind: TokenKind::RBracket,
                    space_before: sb,
                });
                i += 1;
            }
            '{' => {
                tokens.push(Token {
                    kind: TokenKind::LBrace,
                    space_before: sb,
                });
                i += 1;
            }
            '}' => {
                tokens.push(Token {
                    kind: TokenKind::RBrace,
                    space_before: sb,
                });
                i += 1;
            }
            '+' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::AddAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Plus,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '-' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::SubAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Minus,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '*' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::MulAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Star,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '%' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::ModAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Percent,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '/' => {
                if i + 2 < len && chars[i + 1] == '/' && chars[i + 2] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::AltAssign,
                        space_before: sb,
                    });
                    i += 3;
                } else if i + 1 < len && chars[i + 1] == '/' {
                    tokens.push(Token {
                        kind: TokenKind::Alt,
                        space_before: sb,
                    });
                    i += 2;
                } else if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::DivAssign,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Slash,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '=' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::Eq,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Assign,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '!' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::Ne,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    return Err("unexpected '!' in jq filter".to_string());
                }
            }
            '<' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::Le,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Lt,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '>' => {
                if i + 1 < len && chars[i + 1] == '=' {
                    tokens.push(Token {
                        kind: TokenKind::Ge,
                        space_before: sb,
                    });
                    i += 2;
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Gt,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '.' => {
                if i + 1 < len && chars[i + 1] == '.' {
                    tokens.push(Token {
                        kind: TokenKind::DotDot,
                        space_before: sb,
                    });
                    i += 2;
                } else if i + 1 < len && chars[i + 1].is_ascii_digit() {
                    let num = lex_number(&chars, &mut i)?;
                    tokens.push(Token {
                        kind: TokenKind::Number(num),
                        space_before: sb,
                    });
                } else {
                    tokens.push(Token {
                        kind: TokenKind::Dot,
                        space_before: sb,
                    });
                    i += 1;
                }
            }
            '0'..='9' => {
                let num = lex_number(&chars, &mut i)?;
                tokens.push(Token {
                    kind: TokenKind::Number(num),
                    space_before: sb,
                });
            }
            '"' => {
                let parts = lex_string(&chars, &mut i)?;
                tokens.push(Token {
                    kind: TokenKind::Str(parts),
                    space_before: sb,
                });
            }
            '$' => {
                i += 1;
                if i >= len || !is_ident_start(chars[i]) {
                    return Err("expected variable name after '$'".to_string());
                }
                let start = i;
                while i < len && is_ident_cont(chars[i]) {
                    i += 1;
                }
                let name: String = chars[start..i].iter().collect();
                tokens.push(Token {
                    kind: TokenKind::Var(name),
                    space_before: sb,
                });
            }
            c if is_ident_start(c) => {
                let start = i;
                while i < len && is_ident_cont(chars[i]) {
                    i += 1;
                }
                let ident: String = chars[start..i].iter().collect();
                tokens.push(Token {
                    kind: TokenKind::Ident(ident),
                    space_before: sb,
                });
            }
            other => {
                return Err(format!("unexpected character '{other}' in jq filter"));
            }
        }
    }

    Ok(tokens)
}

fn lex_number(chars: &[char], i: &mut usize) -> Result<Number, String> {
    let len = chars.len();
    let start = *i;
    let mut raw = String::new();
    if chars[*i] == '.' {
        raw.push('0');
    }
    while *i < len && chars[*i].is_ascii_digit() {
        raw.push(chars[*i]);
        *i += 1;
    }
    if *i < len && chars[*i] == '.' {
        raw.push('.');
        *i += 1;
        if *i >= len || !chars[*i].is_ascii_digit() {
            return Err("invalid numeric literal in jq filter".to_string());
        }
        while *i < len && chars[*i].is_ascii_digit() {
            raw.push(chars[*i]);
            *i += 1;
        }
    }
    if *i < len && (chars[*i] == 'e' || chars[*i] == 'E') {
        raw.push(chars[*i]);
        *i += 1;
        if *i < len && (chars[*i] == '+' || chars[*i] == '-') {
            raw.push(chars[*i]);
            *i += 1;
        }
        if *i >= len || !chars[*i].is_ascii_digit() {
            return Err("invalid exponent in numeric literal".to_string());
        }
        while *i < len && chars[*i].is_ascii_digit() {
            raw.push(chars[*i]);
            *i += 1;
        }
    }
    let _ = start;
    serde_json::from_str::<Number>(&raw).map_err(|_| format!("invalid numeric literal '{raw}'"))
}

fn lex_string(chars: &[char], i: &mut usize) -> Result<Vec<LexStrPart>, String> {
    let len = chars.len();
    *i += 1; // skip opening '"'
    let mut parts = Vec::new();
    let mut cur = String::new();

    while *i < len {
        let ch = chars[*i];
        *i += 1;
        if ch == '"' {
            if !cur.is_empty() || parts.is_empty() {
                parts.push(LexStrPart::Lit(cur));
            }
            return Ok(parts);
        }
        if ch == '\\' {
            if *i >= len {
                return Err("unterminated escape sequence in string literal".to_string());
            }
            let esc = chars[*i];
            *i += 1;
            match esc {
                '"' => cur.push('"'),
                '\\' => cur.push('\\'),
                '/' => cur.push('/'),
                'b' => cur.push('\x08'),
                'f' => cur.push('\x0c'),
                'n' => cur.push('\n'),
                'r' => cur.push('\r'),
                't' => cur.push('\t'),
                'u' => {
                    if *i + 4 > len {
                        return Err("invalid \\u escape in string literal".to_string());
                    }
                    let hex: String = chars[*i..*i + 4].iter().collect();
                    *i += 4;
                    let code = u16::from_str_radix(&hex, 16)
                        .map_err(|_| format!("invalid \\u{hex} escape in string literal"))?;
                    let c = char::from_u32(code as u32)
                        .ok_or_else(|| format!("invalid unicode scalar \\u{hex}"))?;
                    cur.push(c);
                }
                '(' => {
                    if !cur.is_empty() {
                        parts.push(LexStrPart::Lit(std::mem::take(&mut cur)));
                    }
                    let interp_src = extract_interp_expr(chars, i)?;
                    parts.push(LexStrPart::Interp(interp_src));
                }
                other => {
                    return Err(format!("invalid escape '\\{other}' in string literal"));
                }
            }
        } else {
            cur.push(ch);
        }
    }

    Err("unterminated string literal in jq filter".to_string())
}

fn extract_interp_expr(chars: &[char], i: &mut usize) -> Result<String, String> {
    let len = chars.len();
    let mut depth = 1usize;
    let mut src = String::new();
    let mut in_str = false;
    let mut escape = false;

    while *i < len {
        let ch = chars[*i];
        *i += 1;
        if escape {
            src.push(ch);
            escape = false;
            continue;
        }
        if in_str {
            src.push(ch);
            if ch == '\\' {
                escape = true;
            } else if ch == '"' {
                in_str = false;
            }
            continue;
        }
        match ch {
            '"' => {
                in_str = true;
                src.push(ch);
            }
            '(' => {
                depth += 1;
                src.push(ch);
            }
            ')' => {
                depth -= 1;
                if depth == 0 {
                    return Ok(src);
                }
                src.push(ch);
            }
            _ => src.push(ch),
        }
    }

    Err("unterminated string interpolation '\\(...)'".to_string())
}

#[derive(Debug, Clone)]
enum StrPart {
    Lit(String),
    Expr(JqExpr),
}

#[derive(Debug, Clone)]
enum ObjKey {
    Lit(String),
    Interp(Vec<StrPart>),
    Expr(JqExpr),
}

#[derive(Debug, Clone, Copy)]
enum AssignOp {
    Assign,
    Update,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Alt,
}

#[derive(Debug, Clone)]
enum BinOp {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    And,
    Or,
    Alt,
}

#[derive(Debug, Clone)]
enum PostfixOp {
    Field(String),
    FieldStr(Vec<StrPart>),
    Iterate,
    Index(Box<JqExpr>),
    Slice(Option<Box<JqExpr>>, Option<Box<JqExpr>>),
    Optional,
}

#[derive(Debug, Clone)]
enum Builtin0 {
    Length,
    Keys { sorted: bool },
    Values,
    Type,
    Not,
    ToString,
    ToNumber,
    Empty,
    Reverse,
    Add,
    Sort,
    Unique,
    Flatten,
    ToEntries,
    FromEntries,
    Min,
    Max,
    Any,
    All,
    AsciiDowncase,
    AsciiUpcase,
    RecursiveDescent,
}

#[derive(Debug, Clone)]
enum Builtin1 {
    Select,
    Map,
    Has,
    SortBy,
    GroupBy,
    UniqueBy,
    Del,
    Join,
    FlattenDepth,
    WithEntries,
    Contains,
    StartsWith,
    EndsWith,
    Split,
    MinBy,
    MaxBy,
    AnyPred,
    AllPred,
}

#[derive(Debug, Clone)]
enum JqExpr {
    Identity,
    Literal(Value),
    Str(Vec<StrPart>),
    Var(String),
    Array(Option<Box<JqExpr>>),
    Object(Vec<(ObjKey, JqExpr)>),
    Pipe(Box<JqExpr>, Box<JqExpr>),
    Comma(Box<JqExpr>, Box<JqExpr>),
    BinOp {
        op: BinOp,
        left: Box<JqExpr>,
        right: Box<JqExpr>,
    },
    Assign {
        op: AssignOp,
        path: Box<JqExpr>,
        rhs: Box<JqExpr>,
    },
    Neg(Box<JqExpr>),
    Postfix {
        base: Box<JqExpr>,
        op: PostfixOp,
    },
    If {
        branches: Vec<(JqExpr, JqExpr)>,
        else_branch: Box<JqExpr>,
    },
    Reduce {
        stream: Box<JqExpr>,
        var: String,
        init: Box<JqExpr>,
        update: Box<JqExpr>,
    },
    Try {
        body: Box<JqExpr>,
        catch: Option<Box<JqExpr>>,
    },
    Call0(Builtin0),
    Call1(Builtin1, Box<JqExpr>),
}

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
    depth: usize,
}

impl Parser {
    fn new(tokens: Vec<Token>, depth: usize) -> Self {
        Self {
            tokens,
            pos: 0,
            depth,
        }
    }

    fn enter_depth(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return Err(format!("jq filter exceeds maximum recursion depth ({MAX_DEPTH})"));
        }
        Ok(())
    }

    fn leave_depth(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn peek_kind(&self) -> Option<&TokenKind> {
        self.tokens.get(self.pos).map(|t| &t.kind)
    }

    fn next(&mut self) -> Option<Token> {
        if self.pos < self.tokens.len() {
            let tok = self.tokens[self.pos].clone();
            self.pos += 1;
            Some(tok)
        } else {
            None
        }
    }

    fn is_keyword(&self, kw: &str) -> bool {
        matches!(self.peek_kind(), Some(TokenKind::Ident(s)) if s == kw)
    }

    fn consume_keyword(&mut self, kw: &str) -> bool {
        if self.is_keyword(kw) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn parse_program(&mut self) -> Result<JqExpr, String> {
        if self.tokens.is_empty() {
            return Ok(JqExpr::Identity);
        }
        let expr = self.parse_expr(true)?;
        if let Some(tok) = self.peek() {
            return Err(format!("unexpected token {:?} in jq filter", tok.kind));
        }
        Ok(expr)
    }

    fn parse_expr(&mut self, allow_comma: bool) -> Result<JqExpr, String> {
        self.enter_depth()?;
        let res = self.parse_pipe(allow_comma);
        self.leave_depth();
        res
    }

    fn parse_pipe(&mut self, allow_comma: bool) -> Result<JqExpr, String> {
        let mut left = if allow_comma {
            self.parse_comma()?
        } else {
            self.parse_assign()?
        };
        while matches!(self.peek_kind(), Some(TokenKind::Pipe)) {
            self.next();
            let right = if allow_comma {
                self.parse_comma()?
            } else {
                self.parse_assign()?
            };
            left = JqExpr::Pipe(Box::new(left), Box::new(right));
        }
        Ok(left)
    }

    fn parse_comma(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_assign()?;
        while matches!(self.peek_kind(), Some(TokenKind::Comma)) {
            self.next();
            let right = self.parse_assign()?;
            left = JqExpr::Comma(Box::new(left), Box::new(right));
        }
        Ok(left)
    }

    fn parse_assign(&mut self) -> Result<JqExpr, String> {
        let left = self.parse_alt()?;
        let op = match self.peek_kind() {
            Some(TokenKind::Assign) => Some(AssignOp::Assign),
            Some(TokenKind::UpdateAssign) => Some(AssignOp::Update),
            Some(TokenKind::AddAssign) => Some(AssignOp::Add),
            Some(TokenKind::SubAssign) => Some(AssignOp::Sub),
            Some(TokenKind::MulAssign) => Some(AssignOp::Mul),
            Some(TokenKind::DivAssign) => Some(AssignOp::Div),
            Some(TokenKind::ModAssign) => Some(AssignOp::Mod),
            Some(TokenKind::AltAssign) => Some(AssignOp::Alt),
            _ => None,
        };
        if let Some(op) = op {
            self.next();
            let right = self.parse_assign()?;
            Ok(JqExpr::Assign {
                op,
                path: Box::new(left),
                rhs: Box::new(right),
            })
        } else {
            Ok(left)
        }
    }

    fn parse_alt(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_or()?;
        while matches!(self.peek_kind(), Some(TokenKind::Alt)) {
            self.next();
            let right = self.parse_or()?;
            left = JqExpr::BinOp {
                op: BinOp::Alt,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_or(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_and()?;
        while self.consume_keyword("or") {
            let right = self.parse_and()?;
            left = JqExpr::BinOp {
                op: BinOp::Or,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_and(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_cmp()?;
        while self.consume_keyword("and") {
            let right = self.parse_cmp()?;
            left = JqExpr::BinOp {
                op: BinOp::And,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_cmp(&mut self) -> Result<JqExpr, String> {
        let left = self.parse_add()?;
        let op = match self.peek_kind() {
            Some(TokenKind::Eq) => Some(BinOp::Eq),
            Some(TokenKind::Ne) => Some(BinOp::Ne),
            Some(TokenKind::Lt) => Some(BinOp::Lt),
            Some(TokenKind::Le) => Some(BinOp::Le),
            Some(TokenKind::Gt) => Some(BinOp::Gt),
            Some(TokenKind::Ge) => Some(BinOp::Ge),
            _ => None,
        };
        if let Some(op) = op {
            self.next();
            let right = self.parse_add()?;
            Ok(JqExpr::BinOp {
                op,
                left: Box::new(left),
                right: Box::new(right),
            })
        } else {
            Ok(left)
        }
    }

    fn parse_add(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_mul()?;
        loop {
            let op = match self.peek_kind() {
                Some(TokenKind::Plus) => Some(BinOp::Add),
                Some(TokenKind::Minus) => Some(BinOp::Sub),
                _ => None,
            };
            let Some(op) = op else { break };
            self.next();
            let right = self.parse_mul()?;
            left = JqExpr::BinOp {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_mul(&mut self) -> Result<JqExpr, String> {
        let mut left = self.parse_unary()?;
        loop {
            let op = match self.peek_kind() {
                Some(TokenKind::Star) => Some(BinOp::Mul),
                Some(TokenKind::Slash) => Some(BinOp::Div),
                Some(TokenKind::Percent) => Some(BinOp::Mod),
                _ => None,
            };
            let Some(op) = op else { break };
            self.next();
            let right = self.parse_unary()?;
            left = JqExpr::BinOp {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_unary(&mut self) -> Result<JqExpr, String> {
        if matches!(self.peek_kind(), Some(TokenKind::Minus)) {
            self.next();
            self.enter_depth()?;
            let inner = self.parse_unary();
            self.leave_depth();
            return Ok(JqExpr::Neg(Box::new(inner?)));
        }
        if matches!(self.peek_kind(), Some(TokenKind::Plus)) {
            self.next();
            self.enter_depth()?;
            let inner = self.parse_unary();
            self.leave_depth();
            return inner;
        }
        self.parse_postfix()
    }

    fn parse_postfix(&mut self) -> Result<JqExpr, String> {
        let mut expr = self.parse_primary()?;
        loop {
            match self.peek() {
                Some(Token {
                    kind: TokenKind::Dot,
                    space_before,
                }) => {
                    // `.` directly after `.` (without `..`) is invalid, unless it's `(.a).b` or `{a:1}.a`
                    let dot_sb = *space_before;
                    let _ = dot_sb;
                    self.next();
                    expr = self.parse_after_dot(expr)?;
                }
                Some(Token {
                    kind: TokenKind::LBracket,
                    ..
                }) => {
                    self.next();
                    let op = self.parse_bracket_op()?;
                    expr = JqExpr::Postfix {
                        base: Box::new(expr),
                        op,
                    };
                }
                Some(Token {
                    kind: TokenKind::Question,
                    ..
                }) => {
                    self.next();
                    expr = JqExpr::Postfix {
                        base: Box::new(expr),
                        op: PostfixOp::Optional,
                    };
                }
                _ => break,
            }
        }
        Ok(expr)
    }

    fn parse_after_dot(&mut self, base: JqExpr) -> Result<JqExpr, String> {
        match self.peek().cloned() {
            Some(Token {
                kind: TokenKind::Ident(name),
                space_before: false,
            }) => {
                self.next();
                Ok(JqExpr::Postfix {
                    base: Box::new(base),
                    op: PostfixOp::Field(name),
                })
            }
            Some(Token {
                kind: TokenKind::Str(parts),
                space_before: false,
            }) => {
                self.next();
                let compiled = self.compile_str_parts(parts)?;
                Ok(JqExpr::Postfix {
                    base: Box::new(base),
                    op: PostfixOp::FieldStr(compiled),
                })
            }
            _ => Err("expected field name after '.'".to_string()),
        }
    }

    fn parse_bracket_op(&mut self) -> Result<PostfixOp, String> {
        if matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
            self.next();
            return Ok(PostfixOp::Iterate);
        }
        if matches!(self.peek_kind(), Some(TokenKind::Colon)) {
            self.next();
            let hi = if matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                None
            } else {
                Some(self.parse_expr(true)?)
            };
            if !matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                return Err("expected ']' after slice".to_string());
            }
            self.next();
            return Ok(PostfixOp::Slice(None, hi.map(Box::new)));
        }

        let first = self.parse_expr(true)?;
        if matches!(self.peek_kind(), Some(TokenKind::Colon)) {
            self.next();
            let hi = if matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                None
            } else {
                Some(self.parse_expr(true)?)
            };
            if !matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                return Err("expected ']' after slice".to_string());
            }
            self.next();
            Ok(PostfixOp::Slice(Some(Box::new(first)), hi.map(Box::new)))
        } else {
            if !matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                return Err("expected ']' after index expression".to_string());
            }
            self.next();
            Ok(PostfixOp::Index(Box::new(first)))
        }
    }

    fn parse_primary(&mut self) -> Result<JqExpr, String> {
        let Some(tok) = self.next() else {
            return Err("unexpected end of jq filter".to_string());
        };
        match tok.kind {
            TokenKind::Dot => {
                // Check for immediate `.field` or `."field"` (no space between `.` and field)
                match self.peek().cloned() {
                    Some(Token {
                        kind: TokenKind::Ident(name),
                        space_before: false,
                    }) => {
                        self.next();
                        Ok(JqExpr::Postfix {
                            base: Box::new(JqExpr::Identity),
                            op: PostfixOp::Field(name),
                        })
                    }
                    Some(Token {
                        kind: TokenKind::Str(parts),
                        space_before: false,
                    }) => {
                        self.next();
                        let compiled = self.compile_str_parts(parts)?;
                        Ok(JqExpr::Postfix {
                            base: Box::new(JqExpr::Identity),
                            op: PostfixOp::FieldStr(compiled),
                        })
                    }
                    _ => Ok(JqExpr::Identity),
                }
            }
            TokenKind::DotDot => Ok(JqExpr::Call0(Builtin0::RecursiveDescent)),
            TokenKind::Number(n) => Ok(JqExpr::Literal(Value::Number(n))),
            TokenKind::Str(parts) => {
                let compiled = self.compile_str_parts(parts)?;
                if compiled.len() == 1 {
                    if let StrPart::Lit(s) = &compiled[0] {
                        return Ok(JqExpr::Literal(Value::String(s.clone())));
                    }
                }
                Ok(JqExpr::Str(compiled))
            }
            TokenKind::Var(name) => Ok(JqExpr::Var(name)),
            TokenKind::LParen => {
                let inner = self.parse_expr(true)?;
                if !matches!(self.peek_kind(), Some(TokenKind::RParen)) {
                    return Err("expected ')' in jq filter".to_string());
                }
                self.next();
                Ok(inner)
            }
            TokenKind::LBracket => {
                if matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                    self.next();
                    return Ok(JqExpr::Array(None));
                }
                let inner = self.parse_expr(true)?;
                if !matches!(self.peek_kind(), Some(TokenKind::RBracket)) {
                    return Err("expected ']' in array constructor".to_string());
                }
                self.next();
                Ok(JqExpr::Array(Some(Box::new(inner))))
            }
            TokenKind::LBrace => self.parse_object(),
            TokenKind::Ident(ident) => self.parse_ident(ident),
            other => Err(format!("unexpected token {other:?} in jq filter")),
        }
    }

    fn parse_object(&mut self) -> Result<JqExpr, String> {
        let mut entries = Vec::new();
        if matches!(self.peek_kind(), Some(TokenKind::RBrace)) {
            self.next();
            return Ok(JqExpr::Object(entries));
        }

        loop {
            let entry = match self.next() {
                Some(Token {
                    kind: TokenKind::Ident(key),
                    ..
                }) => {
                    if matches!(self.peek_kind(), Some(TokenKind::Colon)) {
                        self.next();
                        let val = self.parse_expr(false)?;
                        (ObjKey::Lit(key), val)
                    } else {
                        let val = JqExpr::Postfix {
                            base: Box::new(JqExpr::Identity),
                            op: PostfixOp::Field(key.clone()),
                        };
                        (ObjKey::Lit(key), val)
                    }
                }
                Some(Token {
                    kind: TokenKind::Var(var_name),
                    ..
                }) => {
                    if matches!(self.peek_kind(), Some(TokenKind::Colon)) {
                        return Err(format!(
                            "variable '${var_name}' object key must be parenthesized: (${var_name})"
                        ));
                    }
                    (ObjKey::Lit(var_name.clone()), JqExpr::Var(var_name))
                }
                Some(Token {
                    kind: TokenKind::Str(parts),
                    ..
                }) => {
                    if !matches!(self.peek_kind(), Some(TokenKind::Colon)) {
                        return Err("expected ':' after string key in object constructor".to_string());
                    }
                    self.next();
                    let compiled = self.compile_str_parts(parts)?;
                    let key = if compiled.len() == 1 {
                        match &compiled[0] {
                            StrPart::Lit(s) => ObjKey::Lit(s.clone()),
                            _ => ObjKey::Interp(compiled),
                        }
                    } else {
                        ObjKey::Interp(compiled)
                    };
                    let val = self.parse_expr(false)?;
                    (key, val)
                }
                Some(Token {
                    kind: TokenKind::LParen,
                    ..
                }) => {
                    let key_expr = self.parse_expr(true)?;
                    if !matches!(self.peek_kind(), Some(TokenKind::RParen)) {
                        return Err("expected ')' after computed object key".to_string());
                    }
                    self.next();
                    if !matches!(self.peek_kind(), Some(TokenKind::Colon)) {
                        return Err("expected ':' after computed object key".to_string());
                    }
                    self.next();
                    let val = self.parse_expr(false)?;
                    (ObjKey::Expr(key_expr), val)
                }
                _ => return Err("invalid key in object constructor".to_string()),
            };

            entries.push(entry);

            match self.peek_kind() {
                Some(TokenKind::Comma) => {
                    self.next();
                }
                Some(TokenKind::RBrace) => {
                    self.next();
                    break;
                }
                _ => return Err("expected ',' or '}' in object constructor".to_string()),
            }
        }

        Ok(JqExpr::Object(entries))
    }

    fn parse_ident(&mut self, ident: String) -> Result<JqExpr, String> {
        match ident.as_str() {
            "null" => Ok(JqExpr::Literal(Value::Null)),
            "true" => Ok(JqExpr::Literal(Value::Bool(true))),
            "false" => Ok(JqExpr::Literal(Value::Bool(false))),
            "if" => self.parse_if(),
            "reduce" => self.parse_reduce(),
            "try" => self.parse_try(),
            "flatten" => {
                if matches!(self.peek_kind(), Some(TokenKind::LParen)) {
                    let arg = self.parse_single_paren_arg("flatten")?;
                    Ok(JqExpr::Call1(Builtin1::FlattenDepth, Box::new(arg)))
                } else {
                    Ok(JqExpr::Call0(Builtin0::Flatten))
                }
            }
            "any" => {
                if matches!(self.peek_kind(), Some(TokenKind::LParen)) {
                    let arg = self.parse_single_paren_arg("any")?;
                    Ok(JqExpr::Call1(Builtin1::AnyPred, Box::new(arg)))
                } else {
                    Ok(JqExpr::Call0(Builtin0::Any))
                }
            }
            "all" => {
                if matches!(self.peek_kind(), Some(TokenKind::LParen)) {
                    let arg = self.parse_single_paren_arg("all")?;
                    Ok(JqExpr::Call1(Builtin1::AllPred, Box::new(arg)))
                } else {
                    Ok(JqExpr::Call0(Builtin0::All))
                }
            }
            "length" => Ok(JqExpr::Call0(Builtin0::Length)),
            "keys" => Ok(JqExpr::Call0(Builtin0::Keys { sorted: true })),
            "keys_unsorted" => Ok(JqExpr::Call0(Builtin0::Keys { sorted: false })),
            "values" => Ok(JqExpr::Call0(Builtin0::Values)),
            "type" => Ok(JqExpr::Call0(Builtin0::Type)),
            "not" => Ok(JqExpr::Call0(Builtin0::Not)),
            "tostring" => Ok(JqExpr::Call0(Builtin0::ToString)),
            "tonumber" => Ok(JqExpr::Call0(Builtin0::ToNumber)),
            "empty" => Ok(JqExpr::Call0(Builtin0::Empty)),
            "reverse" => Ok(JqExpr::Call0(Builtin0::Reverse)),
            "add" => Ok(JqExpr::Call0(Builtin0::Add)),
            "sort" => Ok(JqExpr::Call0(Builtin0::Sort)),
            "unique" => Ok(JqExpr::Call0(Builtin0::Unique)),
            "to_entries" => Ok(JqExpr::Call0(Builtin0::ToEntries)),
            "from_entries" => Ok(JqExpr::Call0(Builtin0::FromEntries)),
            "min" => Ok(JqExpr::Call0(Builtin0::Min)),
            "max" => Ok(JqExpr::Call0(Builtin0::Max)),
            "ascii_downcase" => Ok(JqExpr::Call0(Builtin0::AsciiDowncase)),
            "ascii_upcase" => Ok(JqExpr::Call0(Builtin0::AsciiUpcase)),
            "select" => Ok(JqExpr::Call1(
                Builtin1::Select,
                Box::new(self.parse_single_paren_arg("select")?),
            )),
            "map" => Ok(JqExpr::Call1(
                Builtin1::Map,
                Box::new(self.parse_single_paren_arg("map")?),
            )),
            "has" => Ok(JqExpr::Call1(
                Builtin1::Has,
                Box::new(self.parse_single_paren_arg("has")?),
            )),
            "sort_by" => Ok(JqExpr::Call1(
                Builtin1::SortBy,
                Box::new(self.parse_single_paren_arg("sort_by")?),
            )),
            "group_by" => Ok(JqExpr::Call1(
                Builtin1::GroupBy,
                Box::new(self.parse_single_paren_arg("group_by")?),
            )),
            "unique_by" => Ok(JqExpr::Call1(
                Builtin1::UniqueBy,
                Box::new(self.parse_single_paren_arg("unique_by")?),
            )),
            "del" => Ok(JqExpr::Call1(
                Builtin1::Del,
                Box::new(self.parse_single_paren_arg("del")?),
            )),
            "join" => Ok(JqExpr::Call1(
                Builtin1::Join,
                Box::new(self.parse_single_paren_arg("join")?),
            )),
            "with_entries" => Ok(JqExpr::Call1(
                Builtin1::WithEntries,
                Box::new(self.parse_single_paren_arg("with_entries")?),
            )),
            "contains" => Ok(JqExpr::Call1(
                Builtin1::Contains,
                Box::new(self.parse_single_paren_arg("contains")?),
            )),
            "startswith" => Ok(JqExpr::Call1(
                Builtin1::StartsWith,
                Box::new(self.parse_single_paren_arg("startswith")?),
            )),
            "endswith" => Ok(JqExpr::Call1(
                Builtin1::EndsWith,
                Box::new(self.parse_single_paren_arg("endswith")?),
            )),
            "split" => Ok(JqExpr::Call1(
                Builtin1::Split,
                Box::new(self.parse_single_paren_arg("split")?),
            )),
            "min_by" => Ok(JqExpr::Call1(
                Builtin1::MinBy,
                Box::new(self.parse_single_paren_arg("min_by")?),
            )),
            "max_by" => Ok(JqExpr::Call1(
                Builtin1::MaxBy,
                Box::new(self.parse_single_paren_arg("max_by")?),
            )),
            _ => Err(format!("unsupported jq filter or function '{ident}'")),
        }
    }

    fn parse_single_paren_arg(&mut self, name: &str) -> Result<JqExpr, String> {
        if !matches!(self.peek_kind(), Some(TokenKind::LParen)) {
            return Err(format!("jq function '{name}' requires '(...)' argument"));
        }
        self.next();
        let arg = self.parse_expr(true)?;
        if !matches!(self.peek_kind(), Some(TokenKind::RParen)) {
            return Err(format!("expected ')' after '{name}' argument"));
        }
        self.next();
        Ok(arg)
    }

    fn parse_if(&mut self) -> Result<JqExpr, String> {
        let mut branches = Vec::new();
        loop {
            let cond = self.parse_expr(true)?;
            if !self.consume_keyword("then") {
                return Err("expected 'then' in if expression".to_string());
            }
            let then_branch = self.parse_expr(true)?;
            branches.push((cond, then_branch));
            if self.consume_keyword("elif") {
                continue;
            }
            break;
        }
        let else_branch = if self.consume_keyword("else") {
            self.parse_expr(true)?
        } else {
            JqExpr::Identity
        };
        if !self.consume_keyword("end") {
            return Err("expected 'end' to close if expression".to_string());
        }
        Ok(JqExpr::If {
            branches,
            else_branch: Box::new(else_branch),
        })
    }

    fn parse_reduce(&mut self) -> Result<JqExpr, String> {
        let stream = self.parse_expr(true)?;
        if !self.consume_keyword("as") {
            return Err("expected 'as' in reduce expression".to_string());
        }
        let var = match self.next() {
            Some(Token {
                kind: TokenKind::Var(name),
                ..
            }) => name,
            _ => return Err("expected '$var' after 'as' in reduce expression".to_string()),
        };
        if !matches!(self.peek_kind(), Some(TokenKind::LParen)) {
            return Err("expected '(' after '$var' in reduce expression".to_string());
        }
        self.next();
        let init = self.parse_expr(true)?;
        if !matches!(self.peek_kind(), Some(TokenKind::Semi)) {
            return Err("expected ';' between init and update in reduce".to_string());
        }
        self.next();
        let update = self.parse_expr(true)?;
        if !matches!(self.peek_kind(), Some(TokenKind::RParen)) {
            return Err("expected ')' to close reduce expression".to_string());
        }
        self.next();
        Ok(JqExpr::Reduce {
            stream: Box::new(stream),
            var,
            init: Box::new(init),
            update: Box::new(update),
        })
    }

    fn parse_try(&mut self) -> Result<JqExpr, String> {
        let body = self.parse_expr(false)?;
        let catch = if self.consume_keyword("catch") {
            Some(Box::new(self.parse_expr(false)?))
        } else {
            None
        };
        Ok(JqExpr::Try {
            body: Box::new(body),
            catch,
        })
    }

    fn compile_str_parts(&self, parts: Vec<LexStrPart>) -> Result<Vec<StrPart>, String> {
        let mut out = Vec::with_capacity(parts.len());
        for part in parts {
            match part {
                LexStrPart::Lit(s) => out.push(StrPart::Lit(s)),
                LexStrPart::Interp(src) => {
                    if self.depth + 1 > MAX_DEPTH {
                        return Err(format!(
                            "jq filter exceeds maximum recursion depth ({MAX_DEPTH})"
                        ));
                    }
                    let toks = tokenize(&src)?;
                    let mut sub = Parser::new(toks, self.depth);
                    let expr = sub.parse_program()?;
                    out.push(StrPart::Expr(expr));
                }
            }
        }
        Ok(out)
    }
}

fn parse_jq_filter(filter: &str) -> Result<JqExpr, String> {
    let tokens = tokenize(filter)?;
    let mut parser = Parser::new(tokens, 0);
    parser.parse_program()
}

fn is_truthy(val: &Value) -> bool {
    !matches!(val, Value::Null | Value::Bool(false))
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

fn value_to_string(val: &Value) -> String {
    match val {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn eval_str_parts(
    parts: &[StrPart],
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<String>, JqError> {
    let mut acc = vec![String::new()];
    for part in parts {
        budget.check_interrupt()?;
        match part {
            StrPart::Lit(lit) => {
                for s in &mut acc {
                    s.push_str(lit);
                }
            }
            StrPart::Expr(expr) => {
                let vals = eval_expr(expr, input, env, depth + 1, budget)?;
                let mut next = Vec::with_capacity(acc.len().saturating_mul(vals.len()));
                for prefix in &acc {
                    for v in &vals {
                        let mut combined = prefix.clone();
                        combined.push_str(&value_to_string(v));
                        budget.check_bytes(combined.len())?;
                        next.push(combined);
                        budget.tick_items(1)?;
                    }
                }
                acc = next;
            }
        }
    }
    Ok(acc)
}

fn eval_expr(
    expr: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    budget.check_interrupt()?;
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum evaluation depth ({MAX_DEPTH}) exceeded"
        )));
    }

    match expr {
        JqExpr::Identity => {
            budget.tick_items(1)?;
            Ok(vec![input.clone()])
        }
        JqExpr::Literal(v) => {
            budget.tick_items(1)?;
            Ok(vec![v.clone()])
        }
        JqExpr::Str(parts) => {
            let strs = eval_str_parts(parts, input, env, depth, budget)?;
            Ok(strs.into_iter().map(Value::String).collect())
        }
        JqExpr::Var(name) => {
            let val = env
                .get(name)
                .cloned()
                .ok_or_else(|| JqError::Runtime(format!("${name} is not defined")))?;
            budget.tick_items(1)?;
            Ok(vec![val])
        }
        JqExpr::Array(None) => {
            budget.tick_items(1)?;
            Ok(vec![Value::Array(Vec::new())])
        }
        JqExpr::Array(Some(inner)) => {
            let items = eval_expr(inner, input, env, depth + 1, budget)?;
            Ok(vec![Value::Array(items)])
        }
        JqExpr::Object(entries) => eval_object(entries, input, env, depth, budget),
        JqExpr::Pipe(left, right) => {
            let mid = eval_expr(left, input, env, depth + 1, budget)?;
            let mut out = Vec::new();
            for v in mid {
                let res = eval_expr(right, &v, env, depth + 1, budget)?;
                out.extend(res);
            }
            Ok(out)
        }
        JqExpr::Comma(left, right) => {
            let mut out = eval_expr(left, input, env, depth + 1, budget)?;
            let r = eval_expr(right, input, env, depth + 1, budget)?;
            out.extend(r);
            Ok(out)
        }
        JqExpr::Neg(inner) => {
            let vals = eval_expr(inner, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(vals.len());
            for v in vals {
                out.push(negate_value(&v)?);
                budget.tick_items(1)?;
            }
            Ok(out)
        }
        JqExpr::BinOp { op, left, right } => {
            eval_binop(op, left, right, input, env, depth, budget)
        }
        JqExpr::Assign { op, path, rhs } => {
            eval_assign(*op, path, rhs, input, env, depth, budget)
        }
        JqExpr::Postfix { base, op } => eval_postfix(base, op, input, env, depth, budget),
        JqExpr::If {
            branches,
            else_branch,
        } => eval_if(branches, else_branch, 0, input, env, depth, budget),
        JqExpr::Reduce {
            stream,
            var,
            init,
            update,
        } => eval_reduce(stream, var, init, update, input, env, depth, budget),
        JqExpr::Try { body, catch } => match eval_expr(body, input, env, depth + 1, budget) {
            Ok(v) => Ok(v),
            Err(JqError::Runtime(msg)) => {
                if let Some(handler) = catch {
                    eval_expr(handler, &Value::String(msg), env, depth + 1, budget)
                } else {
                    Ok(Vec::new())
                }
            }
            Err(fatal) => Err(fatal),
        },
        JqExpr::Call0(b) => eval_builtin0(b, input, depth, budget),
        JqExpr::Call1(b, arg) => eval_builtin1(b, arg, input, env, depth, budget),
    }
}

fn eval_object(
    entries: &[(ObjKey, JqExpr)],
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    let mut maps = vec![Map::new()];

    for (key_spec, val_expr) in entries {
        budget.check_interrupt()?;
        let keys: Vec<String> = match key_spec {
            ObjKey::Lit(k) => vec![k.clone()],
            ObjKey::Interp(parts) => eval_str_parts(parts, input, env, depth, budget)?,
            ObjKey::Expr(k_expr) => {
                let kvals = eval_expr(k_expr, input, env, depth + 1, budget)?;
                let mut ks = Vec::with_capacity(kvals.len());
                for kv in kvals {
                    match kv {
                        Value::String(s) => ks.push(s),
                        other => {
                            return Err(JqError::Runtime(format!(
                                "Cannot use {} as object key",
                                type_name(&other)
                            )));
                        }
                    }
                }
                ks
            }
        };

        let vals = eval_expr(val_expr, input, env, depth + 1, budget)?;
        let mut next_maps = Vec::new();
        for base_map in &maps {
            for k in &keys {
                for v in &vals {
                    budget.tick_items(1)?;
                    let mut m = base_map.clone();
                    m.insert(k.clone(), v.clone());
                    next_maps.push(m);
                }
            }
        }
        maps = next_maps;
    }

    Ok(maps.into_iter().map(Value::Object).collect())
}

fn eval_binop(
    op: &BinOp,
    left: &JqExpr,
    right: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    match op {
        BinOp::Alt => {
            let lhs = eval_expr(left, input, env, depth + 1, budget)?;
            let truthy: Vec<Value> = lhs.into_iter().filter(is_truthy).collect();
            if truthy.is_empty() {
                eval_expr(right, input, env, depth + 1, budget)
            } else {
                Ok(truthy)
            }
        }
        BinOp::And => {
            let lhs = eval_expr(left, input, env, depth + 1, budget)?;
            let mut out = Vec::new();
            for lv in lhs {
                if !is_truthy(&lv) {
                    budget.tick_items(1)?;
                    out.push(Value::Bool(false));
                } else {
                    let rhs = eval_expr(right, input, env, depth + 1, budget)?;
                    for rv in rhs {
                        budget.tick_items(1)?;
                        out.push(Value::Bool(is_truthy(&rv)));
                    }
                }
            }
            Ok(out)
        }
        BinOp::Or => {
            let lhs = eval_expr(left, input, env, depth + 1, budget)?;
            let mut out = Vec::new();
            for lv in lhs {
                if is_truthy(&lv) {
                    budget.tick_items(1)?;
                    out.push(Value::Bool(true));
                } else {
                    let rhs = eval_expr(right, input, env, depth + 1, budget)?;
                    for rv in rhs {
                        budget.tick_items(1)?;
                        out.push(Value::Bool(is_truthy(&rv)));
                    }
                }
            }
            Ok(out)
        }
        _ => {
            let lhs = eval_expr(left, input, env, depth + 1, budget)?;
            let rhs = eval_expr(right, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(lhs.len().saturating_mul(rhs.len()));
            for lv in &lhs {
                for rv in &rhs {
                    budget.tick_items(1)?;
                    let val = match op {
                        BinOp::Eq => Value::Bool(cmp_values(lv, rv) == Ordering::Equal),
                        BinOp::Ne => Value::Bool(cmp_values(lv, rv) != Ordering::Equal),
                        BinOp::Lt => Value::Bool(cmp_values(lv, rv) == Ordering::Less),
                        BinOp::Le => Value::Bool(cmp_values(lv, rv) != Ordering::Greater),
                        BinOp::Gt => Value::Bool(cmp_values(lv, rv) == Ordering::Greater),
                        BinOp::Ge => Value::Bool(cmp_values(lv, rv) != Ordering::Less),
                        BinOp::Add => add_values(lv, rv, budget)?,
                        BinOp::Sub => sub_values(lv, rv)?,
                        BinOp::Mul => mul_values(lv, rv, depth, budget)?,
                        BinOp::Div => div_values(lv, rv)?,
                        BinOp::Mod => mod_values(lv, rv)?,
                        BinOp::Alt | BinOp::And | BinOp::Or => unreachable!(),
                    };
                    out.push(val);
                }
            }
            Ok(out)
        }
    }
}

fn eval_postfix(
    base: &JqExpr,
    op: &PostfixOp,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    if matches!(op, PostfixOp::Optional) {
        return match eval_expr(base, input, env, depth + 1, budget) {
            Ok(v) => Ok(v),
            Err(JqError::Runtime(_)) => Ok(Vec::new()),
            Err(fatal) => Err(fatal),
        };
    }

    let base_vals = eval_expr(base, input, env, depth + 1, budget)?;
    let mut out = Vec::new();
    for bv in &base_vals {
        budget.check_interrupt()?;
        match op {
            PostfixOp::Field(key) => {
                budget.tick_items(1)?;
                out.push(index_field(bv, key)?);
            }
            PostfixOp::FieldStr(parts) => {
                let keys = eval_str_parts(parts, input, env, depth, budget)?;
                for key in keys {
                    budget.tick_items(1)?;
                    out.push(index_field(bv, &key)?);
                }
            }
            PostfixOp::Iterate => match bv {
                Value::Array(arr) => {
                    budget.tick_items(arr.len())?;
                    out.extend(arr.iter().cloned());
                }
                Value::Object(map) => {
                    budget.tick_items(map.len())?;
                    out.extend(map.values().cloned());
                }
                other => {
                    return Err(JqError::Runtime(format!(
                        "Cannot iterate over {}",
                        type_name(other)
                    )));
                }
            },
            PostfixOp::Index(idx_expr) => {
                let idxs = eval_expr(idx_expr, input, env, depth + 1, budget)?;
                for iv in idxs {
                    budget.tick_items(1)?;
                    out.push(index_value(bv, &iv)?);
                }
            }
            PostfixOp::Slice(lo_expr, hi_expr) => {
                let los: Vec<Option<isize>> = match lo_expr {
                    Some(e) => eval_expr(e, input, env, depth + 1, budget)?
                        .into_iter()
                        .map(|v| value_to_slice_bound(&v))
                        .collect::<Result<Vec<_>, _>>()?,
                    None => vec![None],
                };
                let his: Vec<Option<isize>> = match hi_expr {
                    Some(e) => eval_expr(e, input, env, depth + 1, budget)?
                        .into_iter()
                        .map(|v| value_to_slice_bound(&v))
                        .collect::<Result<Vec<_>, _>>()?,
                    None => vec![None],
                };
                for lo in &los {
                    for hi in &his {
                        budget.tick_items(1)?;
                        out.push(slice_value(bv, *lo, *hi)?);
                    }
                }
            }
            PostfixOp::Optional => unreachable!(),
        }
    }
    Ok(out)
}

fn index_field(val: &Value, key: &str) -> Result<Value, JqError> {
    match val {
        Value::Null => Ok(Value::Null),
        Value::Object(map) => Ok(map.get(key).cloned().unwrap_or(Value::Null)),
        other => Err(JqError::Runtime(format!(
            "Cannot index {} with string \"{key}\"",
            type_name(other)
        ))),
    }
}

fn index_value(val: &Value, idx: &Value) -> Result<Value, JqError> {
    match idx {
        Value::String(key) => index_field(val, key),
        Value::Number(n) => {
            let i = number_to_isize(n).ok_or_else(|| {
                JqError::Runtime(format!("Array index {n} is not an integer"))
            })?;
            match val {
                Value::Null => Ok(Value::Null),
                Value::Array(arr) => {
                    let resolved = if i < 0 { arr.len() as isize + i } else { i };
                    if resolved < 0 || (resolved as usize) >= arr.len() {
                        Ok(Value::Null)
                    } else {
                        Ok(arr[resolved as usize].clone())
                    }
                }
                other => Err(JqError::Runtime(format!(
                    "Cannot index {} with number",
                    type_name(other)
                ))),
            }
        }
        other => Err(JqError::Runtime(format!(
            "Cannot index {} with {}",
            type_name(val),
            type_name(other)
        ))),
    }
}

fn value_to_slice_bound(val: &Value) -> Result<Option<isize>, JqError> {
    match val {
        Value::Null => Ok(None),
        Value::Number(n) => number_to_isize(n)
            .map(Some)
            .ok_or_else(|| JqError::Runtime(format!("Slice index {n} is not an integer"))),
        other => Err(JqError::Runtime(format!(
            "Array/string slice indices must be integers, not {}",
            type_name(other)
        ))),
    }
}

fn slice_value(val: &Value, lo: Option<isize>, hi: Option<isize>) -> Result<Value, JqError> {
    match val {
        Value::Null => Ok(Value::Null),
        Value::Array(arr) => {
            let len = arr.len() as isize;
            let start = clamp_slice(lo.unwrap_or(0), len);
            let end = clamp_slice(hi.unwrap_or(len), len);
            if start >= end {
                Ok(Value::Array(Vec::new()))
            } else {
                Ok(Value::Array(arr[start..end].to_vec()))
            }
        }
        Value::String(s) => {
            let chars: Vec<char> = s.chars().collect();
            let len = chars.len() as isize;
            let start = clamp_slice(lo.unwrap_or(0), len);
            let end = clamp_slice(hi.unwrap_or(len), len);
            if start >= end {
                Ok(Value::String(String::new()))
            } else {
                Ok(Value::String(chars[start..end].iter().collect()))
            }
        }
        other => Err(JqError::Runtime(format!(
            "Cannot slice {}",
            type_name(other)
        ))),
    }
}

fn clamp_slice(idx: isize, len: isize) -> usize {
    let resolved = if idx < 0 { len + idx } else { idx };
    resolved.clamp(0, len) as usize
}

fn eval_if(
    branches: &[(JqExpr, JqExpr)],
    else_branch: &JqExpr,
    idx: usize,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    if idx >= branches.len() {
        return eval_expr(else_branch, input, env, depth + 1, budget);
    }
    let (cond, then_expr) = &branches[idx];
    let cond_vals = eval_expr(cond, input, env, depth + 1, budget)?;
    let mut out = Vec::new();
    for cv in cond_vals {
        if is_truthy(&cv) {
            out.extend(eval_expr(then_expr, input, env, depth + 1, budget)?);
        } else {
            out.extend(eval_if(
                branches,
                else_branch,
                idx + 1,
                input,
                env,
                depth + 1,
                budget,
            )?);
        }
    }
    Ok(out)
}

fn eval_reduce(
    stream: &JqExpr,
    var: &str,
    init: &JqExpr,
    update: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    let accs = eval_expr(init, input, env, depth + 1, budget)?;
    let items = eval_expr(stream, input, env, depth + 1, budget)?;
    let mut out = Vec::with_capacity(accs.len());

    for mut acc in accs {
        for item in &items {
            budget.check_interrupt()?;
            let mut child_env = env.clone();
            child_env.insert(var.to_string(), item.clone());
            let next = eval_expr(update, &acc, &child_env, depth + 1, budget)?;
            acc = next.into_iter().next().unwrap_or(Value::Null);
        }
        budget.tick_items(1)?;
        out.push(acc);
    }
    Ok(out)
}

fn eval_builtin0(
    b: &Builtin0,
    input: &Value,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    match b {
        Builtin0::Length => {
            let len = match input {
                Value::Null => 0usize,
                Value::String(s) => s.chars().count(),
                Value::Array(a) => a.len(),
                Value::Object(m) => m.len(),
                other => {
                    return Err(JqError::Runtime(format!(
                        "{} has no length",
                        type_name(other)
                    )));
                }
            };
            budget.tick_items(1)?;
            Ok(vec![Value::Number((len as u64).into())])
        }
        Builtin0::Keys { sorted } => match input {
            Value::Object(map) => {
                let mut keys: Vec<String> = map.keys().cloned().collect();
                if *sorted {
                    keys.sort();
                }
                budget.tick_items(1)?;
                Ok(vec![Value::Array(
                    keys.into_iter().map(Value::String).collect(),
                )])
            }
            Value::Array(arr) => {
                let indices = (0..arr.len())
                    .map(|i| Value::Number((i as u64).into()))
                    .collect();
                budget.tick_items(1)?;
                Ok(vec![Value::Array(indices)])
            }
            other => Err(JqError::Runtime(format!(
                "{} has no keys",
                type_name(other)
            ))),
        },
        Builtin0::Values => match input {
            Value::Null => Ok(Vec::new()),
            other => {
                budget.tick_items(1)?;
                Ok(vec![other.clone()])
            }
        },
        Builtin0::Type => {
            budget.tick_items(1)?;
            Ok(vec![Value::String(type_name(input).to_string())])
        }
        Builtin0::Not => {
            budget.tick_items(1)?;
            Ok(vec![Value::Bool(!is_truthy(input))])
        }
        Builtin0::ToString => {
            budget.tick_items(1)?;
            Ok(vec![Value::String(value_to_string(input))])
        }
        Builtin0::ToNumber => match input {
            Value::Number(n) => {
                budget.tick_items(1)?;
                Ok(vec![Value::Number(n.clone())])
            }
            Value::String(s) => {
                let parsed: Value = serde_json::from_str(s.trim())
                    .map_err(|_| JqError::Runtime(format!("Invalid numeric literal: {s}")))?;
                if parsed.is_number() {
                    budget.tick_items(1)?;
                    Ok(vec![parsed])
                } else {
                    Err(JqError::Runtime(format!("Invalid numeric literal: {s}")))
                }
            }
            other => Err(JqError::Runtime(format!(
                "Cannot convert {} to number",
                type_name(other)
            ))),
        },
        Builtin0::Empty => Ok(Vec::new()),
        Builtin0::Reverse => match input {
            Value::Array(arr) => {
                let mut rev = arr.clone();
                rev.reverse();
                budget.tick_items(1)?;
                Ok(vec![Value::Array(rev)])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot reverse {}",
                type_name(other)
            ))),
        },
        Builtin0::Add => match input {
            Value::Array(arr) => {
                let mut acc = Value::Null;
                for item in arr {
                    budget.check_interrupt()?;
                    acc = add_values(&acc, item, budget)?;
                }
                budget.tick_items(1)?;
                Ok(vec![acc])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot iterate over {}",
                type_name(other)
            ))),
        },
        Builtin0::Sort => match input {
            Value::Array(arr) => {
                let mut sorted = arr.clone();
                sorted.sort_by(cmp_values);
                budget.tick_items(1)?;
                Ok(vec![Value::Array(sorted)])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot sort {}",
                type_name(other)
            ))),
        },
        Builtin0::Unique => match input {
            Value::Array(arr) => {
                let mut sorted = arr.clone();
                sorted.sort_by(cmp_values);
                sorted.dedup_by(|a, b| cmp_values(a, b) == Ordering::Equal);
                budget.tick_items(1)?;
                Ok(vec![Value::Array(sorted)])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot deduplicate {}",
                type_name(other)
            ))),
        },
        Builtin0::Flatten => match input {
            Value::Array(arr) => {
                let mut flat = Vec::new();
                flatten_array(arr, None, depth, &mut flat, budget)?;
                budget.tick_items(1)?;
                Ok(vec![Value::Array(flat)])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot flatten {}",
                type_name(other)
            ))),
        },
        Builtin0::ToEntries => match input {
            Value::Object(map) => {
                let mut entries = Vec::with_capacity(map.len());
                for (k, v) in map {
                    budget.tick_items(1)?;
                    let mut m = Map::new();
                    m.insert("key".to_string(), Value::String(k.clone()));
                    m.insert("value".to_string(), v.clone());
                    entries.push(Value::Object(m));
                }
                Ok(vec![Value::Array(entries)])
            }
            other => Err(JqError::Runtime(format!(
                "{} has no entries",
                type_name(other)
            ))),
        },
        Builtin0::FromEntries => match input {
            Value::Array(arr) => {
                let mut map = Map::new();
                for item in arr {
                    budget.check_interrupt()?;
                    let Value::Object(obj) = item else {
                        return Err(JqError::Runtime(format!(
                            "from_entries requires array of objects, got {}",
                            type_name(item)
                        )));
                    };
                    let key_val = obj
                        .get("key")
                        .or_else(|| obj.get("Key"))
                        .or_else(|| obj.get("name"))
                        .or_else(|| obj.get("Name"))
                        .ok_or_else(|| {
                            JqError::Runtime("from_entries object missing 'key'".to_string())
                        })?;
                    let Value::String(k) = key_val else {
                        return Err(JqError::Runtime(format!(
                            "from_entries key must be string, got {}",
                            type_name(key_val)
                        )));
                    };
                    let val = obj
                        .get("value")
                        .or_else(|| obj.get("Value"))
                        .cloned()
                        .unwrap_or(Value::Null);
                    map.insert(k.clone(), val);
                }
                budget.tick_items(1)?;
                Ok(vec![Value::Object(map)])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot construct object from {}",
                type_name(other)
            ))),
        },
        Builtin0::Min => match input {
            Value::Array(arr) => {
                let res = arr.iter().min_by(|a, b| cmp_values(a, b)).cloned().unwrap_or(Value::Null);
                budget.tick_items(1)?;
                Ok(vec![res])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot take min of {}",
                type_name(other)
            ))),
        },
        Builtin0::Max => match input {
            Value::Array(arr) => {
                let res = arr.iter().max_by(|a, b| cmp_values(a, b)).cloned().unwrap_or(Value::Null);
                budget.tick_items(1)?;
                Ok(vec![res])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot take max of {}",
                type_name(other)
            ))),
        },
        Builtin0::Any => match input {
            Value::Array(arr) => {
                budget.tick_items(1)?;
                Ok(vec![Value::Bool(arr.iter().any(is_truthy))])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot iterate over {}",
                type_name(other)
            ))),
        },
        Builtin0::All => match input {
            Value::Array(arr) => {
                budget.tick_items(1)?;
                Ok(vec![Value::Bool(arr.iter().all(is_truthy))])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot iterate over {}",
                type_name(other)
            ))),
        },
        Builtin0::AsciiDowncase => match input {
            Value::String(s) => {
                budget.tick_items(1)?;
                Ok(vec![Value::String(s.to_ascii_lowercase())])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot ascii_downcase {}",
                type_name(other)
            ))),
        },
        Builtin0::AsciiUpcase => match input {
            Value::String(s) => {
                budget.tick_items(1)?;
                Ok(vec![Value::String(s.to_ascii_uppercase())])
            }
            other => Err(JqError::Runtime(format!(
                "Cannot ascii_upcase {}",
                type_name(other)
            ))),
        },
        Builtin0::RecursiveDescent => {
            let mut out = Vec::new();
            collect_recursive(input, depth, &mut out, budget)?;
            Ok(out)
        }
    }
}

fn collect_recursive(
    val: &Value,
    depth: usize,
    out: &mut Vec<Value>,
    budget: &mut EvalBudget<'_>,
) -> Result<(), JqError> {
    budget.check_interrupt()?;
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum recursion depth ({MAX_DEPTH}) exceeded"
        )));
    }
    budget.tick_items(1)?;
    out.push(val.clone());
    match val {
        Value::Array(arr) => {
            for item in arr {
                collect_recursive(item, depth + 1, out, budget)?;
            }
        }
        Value::Object(map) => {
            for item in map.values() {
                collect_recursive(item, depth + 1, out, budget)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn flatten_array(
    arr: &[Value],
    remaining_depth: Option<usize>,
    rec_depth: usize,
    out: &mut Vec<Value>,
    budget: &mut EvalBudget<'_>,
) -> Result<(), JqError> {
    budget.check_interrupt()?;
    if rec_depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum flatten recursion depth ({MAX_DEPTH}) exceeded"
        )));
    }
    for item in arr {
        budget.check_interrupt()?;
        match (item, remaining_depth) {
            (Value::Array(sub), None) => {
                flatten_array(sub, None, rec_depth + 1, out, budget)?;
            }
            (Value::Array(sub), Some(d)) if d > 0 => {
                flatten_array(sub, Some(d - 1), rec_depth + 1, out, budget)?;
            }
            _ => {
                budget.tick_items(1)?;
                out.push(item.clone());
            }
        }
    }
    Ok(())
}

fn eval_builtin1(
    b: &Builtin1,
    arg: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    match b {
        Builtin1::Select => {
            let conds = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::new();
            for cv in conds {
                if is_truthy(&cv) {
                    budget.tick_items(1)?;
                    out.push(input.clone());
                }
            }
            Ok(out)
        }
        Builtin1::Map => {
            let items: Vec<&Value> = match input {
                Value::Array(arr) => arr.iter().collect(),
                Value::Object(map) => map.values().collect(),
                other => {
                    return Err(JqError::Runtime(format!(
                        "Cannot iterate over {}",
                        type_name(other)
                    )));
                }
            };
            let mut mapped = Vec::new();
            for item in items {
                let res = eval_expr(arg, item, env, depth + 1, budget)?;
                mapped.extend(res);
            }
            Ok(vec![Value::Array(mapped)])
        }
        Builtin1::Has => {
            let keys = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(keys.len());
            for k in keys {
                budget.tick_items(1)?;
                let has = match (input, &k) {
                    (Value::Null, _) => false,
                    (Value::Object(map), Value::String(s)) => map.contains_key(s),
                    (Value::Array(arr), Value::Number(n)) => match number_to_isize(n) {
                        Some(idx) if idx >= 0 => (idx as usize) < arr.len(),
                        _ => false,
                    },
                    (other, key_val) => {
                        return Err(JqError::Runtime(format!(
                            "Cannot check has({}) on {}",
                            type_name(key_val),
                            type_name(other)
                        )));
                    }
                };
                out.push(Value::Bool(has));
            }
            Ok(out)
        }
        Builtin1::SortBy => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot sort {}",
                    type_name(input)
                )));
            };
            let mut keyed: Vec<(Vec<Value>, Value)> = Vec::with_capacity(arr.len());
            for item in arr {
                let keys = eval_expr(arg, item, env, depth + 1, budget)?;
                keyed.push((keys, item.clone()));
            }
            keyed.sort_by(|(ka, _), (kb, _)| cmp_value_slices(ka, kb));
            budget.tick_items(1)?;
            Ok(vec![Value::Array(
                keyed.into_iter().map(|(_, v)| v).collect(),
            )])
        }
        Builtin1::GroupBy => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot group {}",
                    type_name(input)
                )));
            };
            let mut keyed: Vec<(Vec<Value>, Value)> = Vec::with_capacity(arr.len());
            for item in arr {
                let keys = eval_expr(arg, item, env, depth + 1, budget)?;
                keyed.push((keys, item.clone()));
            }
            keyed.sort_by(|(ka, _), (kb, _)| cmp_value_slices(ka, kb));
            let mut groups: Vec<Value> = Vec::new();
            let mut cur_group: Vec<Value> = Vec::new();
            let mut cur_key: Option<Vec<Value>> = None;
            for (k, v) in keyed {
                if cur_key
                    .as_ref()
                    .is_some_and(|ck| cmp_value_slices(ck, &k) == Ordering::Equal)
                {
                    cur_group.push(v);
                } else {
                    if !cur_group.is_empty() {
                        groups.push(Value::Array(std::mem::take(&mut cur_group)));
                    }
                    cur_key = Some(k);
                    cur_group.push(v);
                }
            }
            if !cur_group.is_empty() {
                groups.push(Value::Array(cur_group));
            }
            budget.tick_items(1)?;
            Ok(vec![Value::Array(groups)])
        }
        Builtin1::UniqueBy => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot deduplicate {}",
                    type_name(input)
                )));
            };
            let mut keyed: Vec<(Vec<Value>, Value)> = Vec::with_capacity(arr.len());
            for item in arr {
                let keys = eval_expr(arg, item, env, depth + 1, budget)?;
                keyed.push((keys, item.clone()));
            }
            keyed.sort_by(|(ka, _), (kb, _)| cmp_value_slices(ka, kb));
            let mut out: Vec<Value> = Vec::new();
            let mut prev_key: Option<Vec<Value>> = None;
            for (k, v) in keyed {
                if prev_key
                    .as_ref()
                    .is_some_and(|pk| cmp_value_slices(pk, &k) == Ordering::Equal)
                {
                    continue;
                }
                prev_key = Some(k);
                out.push(v);
            }
            budget.tick_items(1)?;
            Ok(vec![Value::Array(out)])
        }
        Builtin1::Del => {
            let updated = eval_del(arg, input, env, depth + 1, budget)?;
            budget.tick_items(1)?;
            Ok(vec![updated])
        }
        Builtin1::Join => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot join {}",
                    type_name(input)
                )));
            };
            let seps = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(seps.len());
            for sep_val in seps {
                let Value::String(sep) = sep_val else {
                    return Err(JqError::Runtime(format!(
                        "join separator must be string, got {}",
                        type_name(&sep_val)
                    )));
                };
                let mut joined = String::new();
                for (idx, item) in arr.iter().enumerate() {
                    budget.check_interrupt()?;
                    if idx > 0 {
                        joined.push_str(&sep);
                    }
                    match item {
                        Value::Null => {}
                        Value::String(s) => joined.push_str(s),
                        Value::Bool(_) | Value::Number(_) => {
                            joined.push_str(&item.to_string());
                        }
                        other => {
                            return Err(JqError::Runtime(format!(
                                "Cannot string-join {}",
                                type_name(other)
                            )));
                        }
                    }
                    budget.check_bytes(joined.len())?;
                }
                budget.tick_items(1)?;
                out.push(Value::String(joined));
            }
            Ok(out)
        }
        Builtin1::FlattenDepth => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot flatten {}",
                    type_name(input)
                )));
            };
            let depths = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(depths.len());
            for dv in depths {
                let Value::Number(n) = dv else {
                    return Err(JqError::Runtime(format!(
                        "flatten depth must be a number, got {}",
                        type_name(&dv)
                    )));
                };
                let d = number_to_isize(&n).ok_or_else(|| {
                    JqError::Runtime("flatten depth must be an integer".to_string())
                })?;
                if d < 0 {
                    return Err(JqError::Runtime(
                        "flatten depth must not be negative".to_string(),
                    ));
                }
                let mut flat = Vec::new();
                flatten_array(arr, Some(d as usize), depth, &mut flat, budget)?;
                budget.tick_items(1)?;
                out.push(Value::Array(flat));
            }
            Ok(out)
        }
        Builtin1::WithEntries => {
            let entries = eval_builtin0(&Builtin0::ToEntries, input, depth + 1, budget)?;
            let Some(entries_arr) = entries.into_iter().next() else {
                return Ok(Vec::new());
            };
            let mapped = eval_builtin1(&Builtin1::Map, arg, &entries_arr, env, depth + 1, budget)?;
            let Some(mapped_arr) = mapped.into_iter().next() else {
                return Ok(Vec::new());
            };
            eval_builtin0(&Builtin0::FromEntries, &mapped_arr, depth + 1, budget)
        }
        Builtin1::Contains => {
            let targets = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(targets.len());
            for t in targets {
                budget.tick_items(1)?;
                out.push(Value::Bool(value_contains(input, &t, 0)?));
            }
            Ok(out)
        }
        Builtin1::StartsWith => {
            let Value::String(s) = input else {
                return Err(JqError::Runtime(format!(
                    "startswith requires string input, got {}",
                    type_name(input)
                )));
            };
            let prefixes = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(prefixes.len());
            for pv in prefixes {
                let Value::String(p) = pv else {
                    return Err(JqError::Runtime(format!(
                        "startswith argument must be string, got {}",
                        type_name(&pv)
                    )));
                };
                budget.tick_items(1)?;
                out.push(Value::Bool(s.starts_with(&p)));
            }
            Ok(out)
        }
        Builtin1::EndsWith => {
            let Value::String(s) = input else {
                return Err(JqError::Runtime(format!(
                    "endswith requires string input, got {}",
                    type_name(input)
                )));
            };
            let suffixes = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(suffixes.len());
            for sv in suffixes {
                let Value::String(suf) = sv else {
                    return Err(JqError::Runtime(format!(
                        "endswith argument must be string, got {}",
                        type_name(&sv)
                    )));
                };
                budget.tick_items(1)?;
                out.push(Value::Bool(s.ends_with(&suf)));
            }
            Ok(out)
        }
        Builtin1::Split => {
            let Value::String(s) = input else {
                return Err(JqError::Runtime(format!(
                    "split requires string input, got {}",
                    type_name(input)
                )));
            };
            let seps = eval_expr(arg, input, env, depth + 1, budget)?;
            let mut out = Vec::with_capacity(seps.len());
            for sv in seps {
                let Value::String(sep) = sv else {
                    return Err(JqError::Runtime(format!(
                        "split separator must be string, got {}",
                        type_name(&sv)
                    )));
                };
                let parts: Vec<Value> = if sep.is_empty() {
                    s.chars().map(|c| Value::String(c.to_string())).collect()
                } else {
                    s.split(&sep).map(|p| Value::String(p.to_string())).collect()
                };
                budget.tick_items(parts.len().max(1))?;
                out.push(Value::Array(parts));
            }
            Ok(out)
        }
        Builtin1::MinBy | Builtin1::MaxBy => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot take min_by/max_by of {}",
                    type_name(input)
                )));
            };
            if arr.is_empty() {
                budget.tick_items(1)?;
                return Ok(vec![Value::Null]);
            }
            let want_min = matches!(b, Builtin1::MinBy);
            let mut best_key = eval_expr(arg, &arr[0], env, depth + 1, budget)?;
            let mut best_val = arr[0].clone();
            for item in &arr[1..] {
                let k = eval_expr(arg, item, env, depth + 1, budget)?;
                let ord = cmp_value_slices(&k, &best_key);
                if (want_min && ord == Ordering::Less)
                    || (!want_min && ord == Ordering::Greater)
                {
                    best_key = k;
                    best_val = item.clone();
                }
            }
            budget.tick_items(1)?;
            Ok(vec![best_val])
        }
        Builtin1::AnyPred | Builtin1::AllPred => {
            let Value::Array(arr) = input else {
                return Err(JqError::Runtime(format!(
                    "Cannot iterate over {}",
                    type_name(input)
                )));
            };
            let is_any = matches!(b, Builtin1::AnyPred);
            let mut res = !is_any;
            for item in arr {
                let vals = eval_expr(arg, item, env, depth + 1, budget)?;
                let cond_true = vals.iter().any(is_truthy);
                if is_any && cond_true {
                    res = true;
                    break;
                }
                if !is_any && !cond_true {
                    res = false;
                    break;
                }
            }
            budget.tick_items(1)?;
            Ok(vec![Value::Bool(res)])
        }
    }
}

#[derive(Debug, Clone)]
enum DelStep {
    Field(String),
    Index(isize),
    Slice(Option<isize>, Option<isize>),
    Iterate,
}

fn flatten_del_expr<'a>(expr: &'a JqExpr, out: &mut Vec<&'a JqExpr>) {
    match expr {
        JqExpr::Comma(l, r) => {
            flatten_del_expr(l, out);
            flatten_del_expr(r, out);
        }
        other => out.push(other),
    }
}

fn extract_del_steps(
    expr: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<DelStep>, JqError> {
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum path depth ({MAX_DEPTH}) exceeded"
        )));
    }
    match expr {
        JqExpr::Identity => Ok(Vec::new()),
        JqExpr::Pipe(left, right) => {
            let mut steps = extract_del_steps(left, input, env, depth + 1, budget)?;
            steps.extend(extract_del_steps(right, input, env, depth + 1, budget)?);
            Ok(steps)
        }
        JqExpr::Postfix { base, op } => {
            let mut steps = extract_del_steps(base, input, env, depth + 1, budget)?;
            match op {
                PostfixOp::Field(k) => steps.push(DelStep::Field(k.clone())),
                PostfixOp::FieldStr(parts) => {
                    let ks = eval_str_parts(parts, input, env, depth, budget)?;
                    let k = ks.into_iter().next().ok_or_else(|| {
                        JqError::Runtime("del path key evaluated to empty".to_string())
                    })?;
                    steps.push(DelStep::Field(k));
                }
                PostfixOp::Iterate => steps.push(DelStep::Iterate),
                PostfixOp::Index(idx_expr) => {
                    let vs = eval_expr(idx_expr, input, env, depth + 1, budget)?;
                    let v = vs.into_iter().next().ok_or_else(|| {
                        JqError::Runtime("del index evaluated to empty".to_string())
                    })?;
                    match v {
                        Value::String(k) => steps.push(DelStep::Field(k)),
                        Value::Number(n) => {
                            let i = number_to_isize(&n).ok_or_else(|| {
                                JqError::Runtime(format!("Invalid array index {n} in del()"))
                            })?;
                            steps.push(DelStep::Index(i));
                        }
                        other => {
                            return Err(JqError::Runtime(format!(
                                "Invalid path index type {} in del()",
                                type_name(&other)
                            )));
                        }
                    }
                }
                PostfixOp::Slice(lo_expr, hi_expr) => {
                    let lo = match lo_expr {
                        Some(e) => {
                            let vs = eval_expr(e, input, env, depth + 1, budget)?;
                            match vs.into_iter().next() {
                                Some(v) => value_to_slice_bound(&v)?,
                                None => None,
                            }
                        }
                        None => None,
                    };
                    let hi = match hi_expr {
                        Some(e) => {
                            let vs = eval_expr(e, input, env, depth + 1, budget)?;
                            match vs.into_iter().next() {
                                Some(v) => value_to_slice_bound(&v)?,
                                None => None,
                            }
                        }
                        None => None,
                    };
                    steps.push(DelStep::Slice(lo, hi));
                }
                PostfixOp::Optional => {}
            }
            Ok(steps)
        }
        _ => Err(JqError::Runtime(
            "invalid path expression in del()".to_string(),
        )),
    }
}

fn eval_assign(
    op: AssignOp,
    path_expr: &JqExpr,
    rhs_expr: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Vec<Value>, JqError> {
    let mut paths = Vec::new();
    flatten_del_expr(path_expr, &mut paths);

    let mut all_steps = Vec::with_capacity(paths.len());
    for p in paths {
        all_steps.push(extract_del_steps(p, input, env, depth + 1, budget)?);
    }

    let rhs_vals = if matches!(op, AssignOp::Update) {
        vec![Value::Null] // computed per target node in `apply_assign_steps`
    } else {
        eval_expr(rhs_expr, input, env, depth + 1, budget)?
    };

    let mut out = Vec::with_capacity(rhs_vals.len());
    for rv in rhs_vals {
        let mut cur = input.clone();
        for steps in &all_steps {
            cur = apply_assign_steps(
                cur,
                steps,
                op,
                rhs_expr,
                &rv,
                env,
                depth + 1,
                budget,
            )?
            .unwrap_or(Value::Null);
        }
        budget.tick_items(1)?;
        out.push(cur);
    }
    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn apply_assign_steps(
    val: Value,
    steps: &[DelStep],
    op: AssignOp,
    rhs_expr: &JqExpr,
    rhs_val: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Option<Value>, JqError> {
    budget.check_interrupt()?;
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum evaluation depth ({MAX_DEPTH}) exceeded"
        )));
    }
    let Some((first, rest)) = steps.split_first() else {
        let updated = match op {
            AssignOp::Assign => Some(rhs_val.clone()),
            AssignOp::Update => {
                let res = eval_expr(rhs_expr, &val, env, depth + 1, budget)?;
                res.into_iter().next()
            }
            AssignOp::Add => Some(add_values(&val, rhs_val, budget)?),
            AssignOp::Sub => Some(sub_values(&val, rhs_val)?),
            AssignOp::Mul => Some(mul_values(&val, rhs_val, depth, budget)?),
            AssignOp::Div => Some(div_values(&val, rhs_val)?),
            AssignOp::Mod => Some(mod_values(&val, rhs_val)?),
            AssignOp::Alt => {
                if is_truthy(&val) {
                    Some(val)
                } else {
                    Some(rhs_val.clone())
                }
            }
        };
        return Ok(updated);
    };

    match (val, first) {
        (Value::Null, DelStep::Field(k)) => {
            let mut map = Map::new();
            if let Some(updated) = apply_assign_steps(
                Value::Null,
                rest,
                op,
                rhs_expr,
                rhs_val,
                env,
                depth + 1,
                budget,
            )? {
                map.insert(k.clone(), updated);
            }
            Ok(Some(Value::Object(map)))
        }
        (Value::Object(mut map), DelStep::Field(k)) => {
            let existing = map.remove(k).unwrap_or(Value::Null);
            if let Some(updated) = apply_assign_steps(
                existing,
                rest,
                op,
                rhs_expr,
                rhs_val,
                env,
                depth + 1,
                budget,
            )? {
                map.insert(k.clone(), updated);
            }
            Ok(Some(Value::Object(map)))
        }
        (Value::Array(mut arr), DelStep::Index(idx)) => {
            let len = isize::try_from(arr.len()).map_err(|_| {
                JqError::Fatal(format!("output item limit exceeded (max {MAX_OUTPUT_ITEMS})"))
            })?;
            let resolved = if *idx < 0 {
                len.checked_add(*idx).ok_or_else(|| {
                    JqError::Runtime("Out of bounds negative array index".to_string())
                })?
            } else {
                *idx
            };
            if resolved < 0 {
                return Err(JqError::Runtime(
                    "Out of bounds negative array index".to_string(),
                ));
            }
            let u = resolved as usize;
            if u >= MAX_OUTPUT_ITEMS {
                return Err(JqError::Fatal(format!(
                    "array index {u} exceeds maximum output items ({MAX_OUTPUT_ITEMS})"
                )));
            }
            let extra = (u + 1).saturating_sub(arr.len());
            budget.check_interrupt()?;
            budget.tick_items(extra)?;
            if arr.len() <= u {
                arr.resize(u + 1, Value::Null);
            }
            let existing = std::mem::replace(&mut arr[u], Value::Null);
            match apply_assign_steps(
                existing,
                rest,
                op,
                rhs_expr,
                rhs_val,
                env,
                depth + 1,
                budget,
            )? {
                Some(updated) => arr[u] = updated,
                None => {
                    arr.remove(u);
                }
            }
            Ok(Some(Value::Array(arr)))
        }
        (Value::Array(arr), DelStep::Iterate) => {
            let mut out = Vec::with_capacity(arr.len());
            for item in arr {
                if let Some(updated) = apply_assign_steps(
                    item,
                    rest,
                    op,
                    rhs_expr,
                    rhs_val,
                    env,
                    depth + 1,
                    budget,
                )? {
                    out.push(updated);
                }
            }
            Ok(Some(Value::Array(out)))
        }
        (Value::Object(map), DelStep::Iterate) => {
            let mut out = Map::new();
            for (k, v) in map {
                if let Some(updated) = apply_assign_steps(
                    v,
                    rest,
                    op,
                    rhs_expr,
                    rhs_val,
                    env,
                    depth + 1,
                    budget,
                )? {
                    out.insert(k, updated);
                }
            }
            Ok(Some(Value::Object(out)))
        }
        (other, DelStep::Field(k)) => Err(JqError::Runtime(format!(
            "Cannot index {} with string \"{k}\"",
            type_name(&other)
        ))),
        (other, DelStep::Index(_)) => Err(JqError::Runtime(format!(
            "Cannot index {} with number",
            type_name(&other)
        ))),
        (other, DelStep::Slice(_, _)) => Err(JqError::Runtime(format!(
            "Cannot slice {}",
            type_name(&other)
        ))),
        (other, DelStep::Iterate) => Err(JqError::Runtime(format!(
            "Cannot iterate over {}",
            type_name(&other)
        ))),
    }
}

fn eval_del(
    path_expr: &JqExpr,
    input: &Value,
    env: &BTreeMap<String, Value>,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Value, JqError> {
    let mut paths = Vec::new();
    flatten_del_expr(path_expr, &mut paths);

    let mut all_steps = Vec::with_capacity(paths.len());
    for p in paths {
        all_steps.push(extract_del_steps(p, input, env, depth, budget)?);
    }

    // If all paths are single direct array indices on an array, resolve indices against original
    // array and remove from highest to lowest so `del(.[0], .[2])` behaves accurately.
    if let Value::Array(arr) = input {
        if all_steps.len() > 1
            && all_steps
                .iter()
                .all(|s| matches!(s.as_slice(), [DelStep::Index(_)]))
        {
            let len = arr.len() as isize;
            let mut to_remove: Vec<usize> = all_steps
                .iter()
                .filter_map(|s| match s.as_slice() {
                    [DelStep::Index(i)] => {
                        let resolved = if *i < 0 { len + *i } else { *i };
                        if resolved >= 0 && (resolved as usize) < arr.len() {
                            Some(resolved as usize)
                        } else {
                            None
                        }
                    }
                    _ => None,
                })
                .collect();
            to_remove.sort_unstable();
            to_remove.dedup();
            let mut next = arr.clone();
            for idx in to_remove.into_iter().rev() {
                next.remove(idx);
            }
            return Ok(Value::Array(next));
        }
    }

    let mut current = input.clone();
    for steps in all_steps {
        current = apply_del_steps(current, &steps, budget)?;
    }
    Ok(current)
}

fn apply_del_steps(
    val: Value,
    steps: &[DelStep],
    budget: &mut EvalBudget<'_>,
) -> Result<Value, JqError> {
    budget.check_interrupt()?;
    let Some((first, rest)) = steps.split_first() else {
        return Ok(Value::Null);
    };

    match (val, first) {
        (Value::Null, _) => Ok(Value::Null),
        (Value::Object(mut map), DelStep::Field(k)) => {
            if rest.is_empty() {
                map.remove(k);
            } else if let Some(child) = map.remove(k) {
                let updated = apply_del_steps(child, rest, budget)?;
                map.insert(k.clone(), updated);
            }
            Ok(Value::Object(map))
        }
        (Value::Array(mut arr), DelStep::Index(idx)) => {
            let len = arr.len() as isize;
            let resolved = if *idx < 0 { len + *idx } else { *idx };
            if resolved >= 0 && (resolved as usize) < arr.len() {
                let u = resolved as usize;
                if rest.is_empty() {
                    arr.remove(u);
                } else {
                    let child = std::mem::replace(&mut arr[u], Value::Null);
                    arr[u] = apply_del_steps(child, rest, budget)?;
                }
            }
            Ok(Value::Array(arr))
        }
        (Value::Array(mut arr), DelStep::Slice(lo, hi)) => {
            let len = arr.len() as isize;
            let start = clamp_slice(lo.unwrap_or(0), len);
            let end = clamp_slice(hi.unwrap_or(len), len);
            if start < end {
                if rest.is_empty() {
                    arr.drain(start..end);
                } else {
                    for slot in &mut arr[start..end] {
                        let child = std::mem::replace(slot, Value::Null);
                        *slot = apply_del_steps(child, rest, budget)?;
                    }
                }
            }
            Ok(Value::Array(arr))
        }
        (Value::Array(arr), DelStep::Iterate) => {
            if rest.is_empty() {
                Ok(Value::Array(Vec::new()))
            } else {
                let mut out = Vec::with_capacity(arr.len());
                for item in arr {
                    out.push(apply_del_steps(item, rest, budget)?);
                }
                Ok(Value::Array(out))
            }
        }
        (Value::Object(map), DelStep::Iterate) => {
            if rest.is_empty() {
                Ok(Value::Object(Map::new()))
            } else {
                let mut out = Map::new();
                for (k, v) in map {
                    out.insert(k, apply_del_steps(v, rest, budget)?);
                }
                Ok(Value::Object(out))
            }
        }
        (other, DelStep::Field(k)) => Err(JqError::Runtime(format!(
            "Cannot index {} with string \"{k}\"",
            type_name(&other)
        ))),
        (other, DelStep::Index(_)) => Err(JqError::Runtime(format!(
            "Cannot index {} with number",
            type_name(&other)
        ))),
        (other, DelStep::Slice(_, _)) => Err(JqError::Runtime(format!(
            "Cannot slice {}",
            type_name(&other)
        ))),
        (other, DelStep::Iterate) => Err(JqError::Runtime(format!(
            "Cannot iterate over {}",
            type_name(&other)
        ))),
    }
}

fn value_contains(haystack: &Value, needle: &Value, depth: usize) -> Result<bool, JqError> {
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum contains depth ({MAX_DEPTH}) exceeded"
        )));
    }
    match (haystack, needle) {
        (Value::String(h), Value::String(n)) => Ok(h.contains(n.as_str())),
        (Value::Array(h_arr), Value::Array(n_arr)) => {
            for n_item in n_arr {
                let mut found = false;
                for h_item in h_arr {
                    if value_contains(h_item, n_item, depth + 1)? {
                        found = true;
                        break;
                    }
                }
                if !found {
                    return Ok(false);
                }
            }
            Ok(true)
        }
        (Value::Object(h_map), Value::Object(n_map)) => {
            for (k, n_val) in n_map {
                let Some(h_val) = h_map.get(k) else {
                    return Ok(false);
                };
                if !value_contains(h_val, n_val, depth + 1)? {
                    return Ok(false);
                }
            }
            Ok(true)
        }
        _ => Ok(cmp_values(haystack, needle) == Ordering::Equal),
    }
}

fn number_to_isize(n: &Number) -> Option<isize> {
    if let Some(i) = n.as_i64() {
        isize::try_from(i).ok()
    } else if let Some(u) = n.as_u64() {
        isize::try_from(u).ok()
    } else {
        None
    }
}

fn number_from_f64(f: f64) -> Result<Number, JqError> {
    if !f.is_finite() {
        return Err(JqError::Runtime("number is not finite".to_string()));
    }
    if f.fract() == 0.0 && f >= -(1i64 << 53) as f64 && f <= (1i64 << 53) as f64 {
        return Ok(Number::from(f as i64));
    }
    Number::from_f64(f).ok_or_else(|| JqError::Runtime("number is not finite".to_string()))
}

fn negate_value(val: &Value) -> Result<Value, JqError> {
    let Value::Number(n) = val else {
        return Err(JqError::Runtime(format!(
            "{} cannot be negated",
            type_name(val)
        )));
    };
    if let Some(i) = n.as_i64() {
        if let Some(neg) = i.checked_neg() {
            return Ok(Value::Number(neg.into()));
        }
    } else if let Some(u) = n.as_u64() {
        if u == (i64::MAX as u64) + 1 {
            return Ok(Value::Number(i64::MIN.into()));
        }
    }
    let f = n
        .as_f64()
        .ok_or_else(|| JqError::Runtime("numeric overflow".to_string()))?;
    Ok(Value::Number(number_from_f64(-f)?))
}

fn add_values(a: &Value, b: &Value, budget: &mut EvalBudget<'_>) -> Result<Value, JqError> {
    match (a, b) {
        (Value::Null, other) => Ok(other.clone()),
        (other, Value::Null) => Ok(other.clone()),
        (Value::Number(na), Value::Number(nb)) => {
            if let (Some(ia), Some(ib)) = (na.as_i64(), nb.as_i64()) {
                if let Some(sum) = ia.checked_add(ib) {
                    return Ok(Value::Number(sum.into()));
                }
            }
            let fa = na.as_f64().unwrap_or(f64::NAN);
            let fb = nb.as_f64().unwrap_or(f64::NAN);
            Ok(Value::Number(number_from_f64(fa + fb)?))
        }
        (Value::String(sa), Value::String(sb)) => {
            budget.check_bytes(sa.len().saturating_add(sb.len()))?;
            let mut out = String::with_capacity(sa.len() + sb.len());
            out.push_str(sa);
            out.push_str(sb);
            Ok(Value::String(out))
        }
        (Value::Array(aa), Value::Array(ab)) => {
            budget.tick_items(aa.len().saturating_add(ab.len()))?;
            let mut out = Vec::with_capacity(aa.len() + ab.len());
            out.extend(aa.iter().cloned());
            out.extend(ab.iter().cloned());
            Ok(Value::Array(out))
        }
        (Value::Object(ma), Value::Object(mb)) => {
            let mut out = ma.clone();
            for (k, v) in mb {
                out.insert(k.clone(), v.clone());
            }
            Ok(Value::Object(out))
        }
        _ => Err(JqError::Runtime(format!(
            "{} and {} cannot be added",
            type_name(a),
            type_name(b)
        ))),
    }
}

fn sub_values(a: &Value, b: &Value) -> Result<Value, JqError> {
    match (a, b) {
        (Value::Number(na), Value::Number(nb)) => {
            if let (Some(ia), Some(ib)) = (na.as_i64(), nb.as_i64()) {
                if let Some(diff) = ia.checked_sub(ib) {
                    return Ok(Value::Number(diff.into()));
                }
            }
            let fa = na.as_f64().unwrap_or(f64::NAN);
            let fb = nb.as_f64().unwrap_or(f64::NAN);
            Ok(Value::Number(number_from_f64(fa - fb)?))
        }
        (Value::Array(aa), Value::Array(ab)) => {
            let filtered: Vec<Value> = aa
                .iter()
                .filter(|item| !ab.iter().any(|r| cmp_values(item, r) == Ordering::Equal))
                .cloned()
                .collect();
            Ok(Value::Array(filtered))
        }
        _ => Err(JqError::Runtime(format!(
            "{} and {} cannot be subtracted",
            type_name(a),
            type_name(b)
        ))),
    }
}

fn mul_values(
    a: &Value,
    b: &Value,
    depth: usize,
    budget: &mut EvalBudget<'_>,
) -> Result<Value, JqError> {
    match (a, b) {
        (Value::Number(na), Value::Number(nb)) => {
            if let (Some(ia), Some(ib)) = (na.as_i64(), nb.as_i64()) {
                if let Some(prod) = ia.checked_mul(ib) {
                    return Ok(Value::Number(prod.into()));
                }
            }
            let fa = na.as_f64().unwrap_or(f64::NAN);
            let fb = nb.as_f64().unwrap_or(f64::NAN);
            Ok(Value::Number(number_from_f64(fa * fb)?))
        }
        (Value::String(s), Value::Number(n)) | (Value::Number(n), Value::String(s)) => {
            let count = number_to_isize(n).unwrap_or(-1);
            if count <= 0 {
                return Ok(Value::Null);
            }
            let total = s.len().saturating_mul(count as usize);
            budget.check_bytes(total)?;
            Ok(Value::String(s.repeat(count as usize)))
        }
        (Value::Object(ma), Value::Object(mb)) => {
            if depth > MAX_DEPTH {
                return Err(JqError::Fatal(format!(
                    "maximum merge depth ({MAX_DEPTH}) exceeded"
                )));
            }
            let mut out = ma.clone();
            for (k, vb) in mb {
                if let (Some(Value::Object(_)), Value::Object(_)) = (out.get(k), vb) {
                    let va = out.get(k).cloned().unwrap_or(Value::Null);
                    let merged = mul_values(&va, vb, depth + 1, budget)?;
                    out.insert(k.clone(), merged);
                } else {
                    out.insert(k.clone(), vb.clone());
                }
            }
            Ok(Value::Object(out))
        }
        _ => Err(JqError::Runtime(format!(
            "{} and {} cannot be multiplied",
            type_name(a),
            type_name(b)
        ))),
    }
}

fn div_values(a: &Value, b: &Value) -> Result<Value, JqError> {
    match (a, b) {
        (Value::Number(na), Value::Number(nb)) => {
            let fa = na.as_f64().unwrap_or(f64::NAN);
            let fb = nb.as_f64().unwrap_or(f64::NAN);
            if fb == 0.0 {
                return Err(JqError::Runtime("cannot divide by zero".to_string()));
            }
            Ok(Value::Number(number_from_f64(fa / fb)?))
        }
        (Value::String(s), Value::String(sep)) => {
            let parts: Vec<Value> = if sep.is_empty() {
                s.chars().map(|c| Value::String(c.to_string())).collect()
            } else {
                s.split(sep.as_str())
                    .map(|p| Value::String(p.to_string()))
                    .collect()
            };
            Ok(Value::Array(parts))
        }
        _ => Err(JqError::Runtime(format!(
            "{} and {} cannot be divided",
            type_name(a),
            type_name(b)
        ))),
    }
}

fn mod_values(a: &Value, b: &Value) -> Result<Value, JqError> {
    let (Value::Number(na), Value::Number(nb)) = (a, b) else {
        return Err(JqError::Runtime(format!(
            "{} and {} cannot be modulo'd",
            type_name(a),
            type_name(b)
        )));
    };
    let ia = na
        .as_i64()
        .or_else(|| na.as_f64().map(|f| f as i64))
        .ok_or_else(|| JqError::Runtime("invalid modulo operand".to_string()))?;
    let ib = nb
        .as_i64()
        .or_else(|| nb.as_f64().map(|f| f as i64))
        .ok_or_else(|| JqError::Runtime("invalid modulo operand".to_string()))?;
    if ib == 0 {
        return Err(JqError::Runtime("cannot divide by zero".to_string()));
    }
    let rem = ia.checked_rem(ib).unwrap_or(0);
    Ok(Value::Number(rem.into()))
}

fn type_rank(v: &Value) -> u8 {
    match v {
        Value::Null => 0,
        Value::Bool(false) => 1,
        Value::Bool(true) => 2,
        Value::Number(_) => 3,
        Value::String(_) => 4,
        Value::Array(_) => 5,
        Value::Object(_) => 6,
    }
}

fn cmp_numbers(a: &Number, b: &Number) -> Ordering {
    if let (Some(ia), Some(ib)) = (a.as_i64(), b.as_i64()) {
        return ia.cmp(&ib);
    }
    if let (Some(ua), Some(ub)) = (a.as_u64(), b.as_u64()) {
        return ua.cmp(&ub);
    }
    let fa = a.as_f64().unwrap_or(0.0);
    let fb = b.as_f64().unwrap_or(0.0);
    fa.total_cmp(&fb)
}

fn cmp_values(a: &Value, b: &Value) -> Ordering {
    let ra = type_rank(a);
    let rb = type_rank(b);
    if ra != rb {
        return ra.cmp(&rb);
    }
    match (a, b) {
        (Value::Null, Value::Null) | (Value::Bool(_), Value::Bool(_)) => Ordering::Equal,
        (Value::Number(na), Value::Number(nb)) => cmp_numbers(na, nb),
        (Value::String(sa), Value::String(sb)) => sa.cmp(sb),
        (Value::Array(aa), Value::Array(ab)) => cmp_value_slices(aa, ab),
        (Value::Object(ma), Value::Object(mb)) => {
            let mut ka: Vec<&String> = ma.keys().collect();
            let mut kb: Vec<&String> = mb.keys().collect();
            ka.sort();
            kb.sort();
            let keys_ord = ka.cmp(&kb);
            if keys_ord != Ordering::Equal {
                return keys_ord;
            }
            for k in ka {
                let ord = cmp_values(&ma[k], &mb[k]);
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            Ordering::Equal
        }
        _ => Ordering::Equal,
    }
}

fn cmp_value_slices(a: &[Value], b: &[Value]) -> Ordering {
    for (va, vb) in a.iter().zip(b.iter()) {
        let ord = cmp_values(va, vb);
        if ord != Ordering::Equal {
            return ord;
        }
    }
    a.len().cmp(&b.len())
}

fn sort_value_keys(val: Value, depth: usize) -> Result<Value, JqError> {
    if depth > MAX_DEPTH {
        return Err(JqError::Fatal(format!(
            "maximum object depth ({MAX_DEPTH}) exceeded"
        )));
    }
    match val {
        Value::Object(map) => {
            let mut entries: Vec<(String, Value)> = Vec::with_capacity(map.len());
            for (k, v) in map {
                entries.push((k, sort_value_keys(v, depth + 1)?));
            }
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            let mut sorted = Map::new();
            for (k, v) in entries {
                sorted.insert(k, v);
            }
            Ok(Value::Object(sorted))
        }
        Value::Array(arr) => {
            let mut out = Vec::with_capacity(arr.len());
            for item in arr {
                out.push(sort_value_keys(item, depth + 1)?);
            }
            Ok(Value::Array(out))
        }
        other => Ok(other),
    }
}

fn format_value(val: &Value, opts: &JqOptions) -> Result<String, JqError> {
    if opts.raw_output {
        if let Value::String(s) = val {
            return Ok(s.clone());
        }
    }
    let rendered = if opts.sort_keys {
        sort_value_keys(val.clone(), 0)?
    } else {
        val.clone()
    };
    if opts.compact_output {
        Ok(serde_json::to_string(&rendered).unwrap_or_else(|_| "null".to_string()))
    } else {
        Ok(serde_json::to_string_pretty(&rendered).unwrap_or_else(|_| "null".to_string()))
    }
}

pub fn run_jq(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut opts = JqOptions::default();
    let mut positional = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0usize;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--raw-output" => opts.raw_output = true,
                "--compact-output" => opts.compact_output = true,
                "--exit-status" => opts.exit_status = true,
                "--sort-keys" => opts.sort_keys = true,
                "--null-input" => opts.null_input = true,
                "--slurp" => opts.slurp = true,
                "--arg" => {
                    if i + 2 >= args.len() {
                        return (
                            2,
                            String::new(),
                            "jq: --arg requires two arguments: <name> <value>\n".to_string(),
                        );
                    }
                    let name = args[i + 1].clone();
                    let val = args[i + 2].clone();
                    opts.vars.insert(name, Value::String(val));
                    i += 3;
                    continue;
                }
                "--argjson" => {
                    if i + 2 >= args.len() {
                        return (
                            2,
                            String::new(),
                            "jq: --argjson requires two arguments: <name> <json>\n".to_string(),
                        );
                    }
                    let name = args[i + 1].clone();
                    let raw_json = &args[i + 2];
                    let parsed: Value = match serde_json::from_str(raw_json) {
                        Ok(v) => v,
                        Err(err) => {
                            return (
                                2,
                                String::new(),
                                format!("jq: invalid JSON for --argjson {name}: {err}\n"),
                            );
                        }
                    };
                    opts.vars.insert(name, parsed);
                    i += 3;
                    continue;
                }
                _ => return (2, String::new(), format!("jq: unknown option '{arg}'\n")),
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'r' => opts.raw_output = true,
                    'c' => opts.compact_output = true,
                    'e' => opts.exit_status = true,
                    'S' => opts.sort_keys = true,
                    'n' => opts.null_input = true,
                    's' => opts.slurp = true,
                    _ => return (2, String::new(), format!("jq: unknown option '-{ch}'\n")),
                }
            }
            i += 1;
            continue;
        }
        positional.push(arg.clone());
        i += 1;
    }

    let filter = positional.first().map(String::as_str).unwrap_or(".");
    let expr = match parse_jq_filter(filter) {
        Ok(e) => e,
        Err(err) => return (3, String::new(), format!("jq: {err}\n")),
    };

    let root_inputs: Vec<Value> = if opts.null_input {
        vec![Value::Null]
    } else {
        let mut raw_inputs = Vec::new();
        if positional.len() <= 1 {
            if stdin.len() as u64 > MAX_READ_FILE_BYTES {
                return (
                    2,
                    String::new(),
                    format!("jq: stdin exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                );
            }
            raw_inputs.push(stdin.to_string());
        } else {
            let mut cumulative_bytes: u64 = 0;
            for file_arg in &positional[1..] {
                if interrupt_flag.load(AtomicOrdering::SeqCst) {
                    return (130, String::new(), "Interrupted\n".to_string());
                }
                if file_arg == "-" {
                    cumulative_bytes = cumulative_bytes.saturating_add(stdin.len() as u64);
                    if cumulative_bytes > MAX_READ_FILE_BYTES {
                        return (
                            2,
                            String::new(),
                            format!(
                                "jq: cumulative input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                            ),
                        );
                    }
                    raw_inputs.push(stdin.to_string());
                } else {
                    let path = match sandbox.resolve_path(cwd, file_arg) {
                        Ok(p) => p,
                        Err(err) => return (2, String::new(), format!("jq: {err}\n")),
                    };
                    match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
                        Ok(bytes) => {
                            cumulative_bytes = cumulative_bytes.saturating_add(bytes.len() as u64);
                            if cumulative_bytes > MAX_READ_FILE_BYTES {
                                return (
                                    2,
                                    String::new(),
                                    format!(
                                        "jq: {file_arg}: cumulative input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                                    ),
                                );
                            }
                            raw_inputs.push(String::from_utf8_lossy(&bytes).into_owned());
                        }
                        Err(ReadBoundedError::IsDirectory) => {
                            return (2, String::new(), format!("jq: {file_arg}: Is a directory\n"));
                        }
                        Err(ReadBoundedError::TooLarge(_)) => {
                            return (
                                2,
                                String::new(),
                                format!(
                                    "jq: {file_arg}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                                ),
                            );
                        }
                        Err(ReadBoundedError::Io(err)) => {
                            return (2, String::new(), format!("jq: {file_arg}: {err}\n"));
                        }
                    }
                }
            }
        }

        let mut parsed_values = Vec::new();
        for input_text in raw_inputs {
            let stream = serde_json::Deserializer::from_str(&input_text).into_iter::<Value>();
            for item in stream {
                if interrupt_flag.load(AtomicOrdering::SeqCst) {
                    return (130, String::new(), "Interrupted\n".to_string());
                }
                match item {
                    Ok(v) => parsed_values.push(v),
                    Err(err) => {
                        return (4, String::new(), format!("jq: parse error: {err}\n"));
                    }
                }
            }
        }

        if opts.slurp {
            vec![Value::Array(parsed_values)]
        } else {
            parsed_values
        }
    };

    let mut out = String::new();
    let mut last_truthy = false;
    let mut emitted_any = false;
    let mut budget = EvalBudget::new(interrupt_flag);

    for root in root_inputs {
        let values = match eval_expr(&expr, &root, &opts.vars, 0, &mut budget) {
            Ok(vs) => vs,
            Err(err) => {
                let msg = if matches!(err, JqError::Interrupted) {
                    "Interrupted\n".to_string()
                } else {
                    format!("jq: error: {}\n", err.message())
                };
                return (err.exit_code(), out, msg);
            }
        };

        for v in values {
            emitted_any = true;
            last_truthy = is_truthy(&v);
            let rendered = match format_value(&v, &opts) {
                Ok(s) => s,
                Err(err) => {
                    return (err.exit_code(), out, format!("jq: error: {}\n", err.message()));
                }
            };
            if let Err(err) = budget.check_bytes(out.len().saturating_add(rendered.len()).saturating_add(1)) {
                return (err.exit_code(), out, format!("jq: error: {}\n", err.message()));
            }
            out.push_str(&rendered);
            out.push('\n');
        }
    }

    let code = if opts.exit_status && (!emitted_any || !last_truthy) {
        1
    } else {
        0
    };
    (code, out, String::new())
}
