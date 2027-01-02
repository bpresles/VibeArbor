//! Pure-Rust AWK interpreter with BEGIN/END, patterns, expressions, arrays, and built-in functions.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::output::{
    floor_char_boundary, read_file_bounded, ReadBoundedError, MAX_OUTPUT_BYTES,
    MAX_READ_FILE_BYTES,
};
use crate::regex_engine::RegexPattern;
use crate::sandbox::SandboxPolicy;

const AWK_STEP_LIMIT: usize = 500_000;
const AWK_REGEX_CACHE_LIMIT: usize = 256;
const AWK_PRINTF_MAX_WIDTH: usize = 4096;

#[derive(Clone, Debug)]
enum Val {
    Uninit,
    Num(f64),
    Str(String),
    NumStr(String, f64),
}

impl Val {
    fn from_input(s: &str) -> Self {
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            if let Ok(n) = trimmed.parse::<f64>() {
                if n.is_finite() {
                    return Val::NumStr(s.to_string(), n);
                }
            }
        }
        Val::Str(s.to_string())
    }

    fn as_f64(&self) -> f64 {
        match self {
            Val::Uninit => 0.0,
            Val::Num(n) | Val::NumStr(_, n) => *n,
            Val::Str(s) => parse_leading_f64(s),
        }
    }

    fn as_string(&self) -> String {
        match self {
            Val::Uninit => String::new(),
            Val::Str(s) | Val::NumStr(s, _) => s.clone(),
            Val::Num(n) => format_awk_num(*n),
        }
    }

    fn is_truthy(&self) -> bool {
        match self {
            Val::Uninit => false,
            Val::Num(n) => *n != 0.0 && !n.is_nan(),
            Val::Str(s) | Val::NumStr(s, _) => !s.is_empty(),
        }
    }

    fn is_numeric_for_cmp(&self) -> bool {
        matches!(self, Val::Num(_) | Val::NumStr(_, _))
    }
}

fn format_awk_num(n: f64) -> String {
    if n == 0.0 {
        return "0".to_string();
    }
    if n.is_finite() && n.fract() == 0.0 && n.abs() < 1e15 {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

fn parse_leading_f64(s: &str) -> f64 {
    let trimmed = s.trim_start();
    if trimmed.is_empty() {
        return 0.0;
    }
    let bytes = trimmed.as_bytes();
    let mut end = 0;
    if matches!(bytes.first(), Some(b'+' | b'-')) {
        end += 1;
    }
    let mut has_digit = false;
    while end < bytes.len() && bytes[end].is_ascii_digit() {
        has_digit = true;
        end += 1;
    }
    if end < bytes.len() && bytes[end] == b'.' {
        end += 1;
        while end < bytes.len() && bytes[end].is_ascii_digit() {
            has_digit = true;
            end += 1;
        }
    }
    if !has_digit {
        return 0.0;
    }
    if end < bytes.len() && matches!(bytes[end], b'e' | b'E') {
        let exp_start = end;
        end += 1;
        if end < bytes.len() && matches!(bytes[end], b'+' | b'-') {
            end += 1;
        }
        let mut exp_digits = false;
        while end < bytes.len() && bytes[end].is_ascii_digit() {
            exp_digits = true;
            end += 1;
        }
        if !exp_digits {
            end = exp_start;
        }
    }
    trimmed[..end].parse::<f64>().unwrap_or(0.0)
}

#[derive(Clone, Debug, PartialEq)]
enum Tok {
    Begin,
    End,
    If,
    Else,
    While,
    Do,
    For,
    In,
    Delete,
    Break,
    Continue,
    Next,
    Exit,
    Print,
    Printf,
    Ident(String),
    Number(f64),
    Str(String),
    Regex(String),
    LBrace,
    RBrace,
    LParen,
    RParen,
    LBracket,
    RBracket,
    Semi,
    Newline,
    Comma,
    Dollar,
    Question,
    Colon,
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Caret,
    Bang,
    PlusPlus,
    MinusMinus,
    Assign,
    PlusAssign,
    MinusAssign,
    StarAssign,
    SlashAssign,
    PercentAssign,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    Tilde,
    NotTilde,
    And,
    Or,
}

impl Tok {
    fn is_value_end(&self) -> bool {
        matches!(
            self,
            Tok::Ident(_)
                | Tok::Number(_)
                | Tok::Str(_)
                | Tok::RParen
                | Tok::RBracket
                | Tok::PlusPlus
                | Tok::MinusMinus
        )
    }

    fn can_start_concat_rhs(&self) -> bool {
        matches!(
            self,
            Tok::Ident(_)
                | Tok::Number(_)
                | Tok::Str(_)
                | Tok::Regex(_)
                | Tok::Dollar
                | Tok::LParen
                | Tok::Bang
                | Tok::PlusPlus
                | Tok::MinusMinus
        )
    }
}

fn tokenize_awk(src: &str) -> Result<Vec<Tok>, String> {
    let bytes = src.as_bytes();
    let len = bytes.len();
    let mut i = 0;
    let mut toks: Vec<Tok> = Vec::new();

    while i < len {
        let b = bytes[i];
        if b == b' ' || b == b'\t' || b == b'\r' {
            i += 1;
            continue;
        }
        if b == b'\\' && i + 1 < len && bytes[i + 1] == b'\n' {
            i += 2;
            continue;
        }
        if b == b'#' {
            while i < len && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'\n' {
            toks.push(Tok::Newline);
            i += 1;
            continue;
        }

        if b == b'"' {
            i += 1;
            let mut s = String::new();
            while i < len && bytes[i] != b'"' {
                if bytes[i] == b'\\' {
                    i += 1;
                    if i >= len {
                        return Err("unterminated string literal".to_string());
                    }
                    match bytes[i] {
                        b'n' => {
                            s.push('\n');
                            i += 1;
                        }
                        b't' => {
                            s.push('\t');
                            i += 1;
                        }
                        b'r' => {
                            s.push('\r');
                            i += 1;
                        }
                        b'\\' => {
                            s.push('\\');
                            i += 1;
                        }
                        b'"' => {
                            s.push('"');
                            i += 1;
                        }
                        _ => {
                            let ch = src[i..].chars().next().unwrap();
                            s.push(ch);
                            i += ch.len_utf8();
                        }
                    }
                } else {
                    let ch = src[i..].chars().next().unwrap();
                    s.push(ch);
                    i += ch.len_utf8();
                }
            }
            if i >= len {
                return Err("unterminated string literal".to_string());
            }
            i += 1;
            toks.push(Tok::Str(s));
            continue;
        }

        if b == b'/' {
            let allow_regex = !toks.last().is_some_and(Tok::is_value_end);
            if allow_regex {
                i += 1;
                let mut pat = String::new();
                while i < len && bytes[i] != b'/' {
                    if bytes[i] == b'\n' {
                        return Err("unterminated regex literal".to_string());
                    }
                    if bytes[i] == b'\\' {
                        i += 1;
                        if i >= len {
                            return Err("unterminated regex literal".to_string());
                        }
                        let ch = src[i..].chars().next().unwrap();
                        if ch != '/' {
                            pat.push('\\');
                        }
                        pat.push(ch);
                        i += ch.len_utf8();
                    } else {
                        let ch = src[i..].chars().next().unwrap();
                        pat.push(ch);
                        i += ch.len_utf8();
                    }
                }
                if i >= len {
                    return Err("unterminated regex literal".to_string());
                }
                i += 1;
                toks.push(Tok::Regex(pat));
                continue;
            }
        }

        if b.is_ascii_digit() || (b == b'.' && i + 1 < len && bytes[i + 1].is_ascii_digit()) {
            let start = i;
            while i < len && bytes[i].is_ascii_digit() {
                i += 1;
            }
            if i < len && bytes[i] == b'.' {
                i += 1;
                while i < len && bytes[i].is_ascii_digit() {
                    i += 1;
                }
            }
            if i < len && matches!(bytes[i], b'e' | b'E') {
                let save = i;
                i += 1;
                if i < len && matches!(bytes[i], b'+' | b'-') {
                    i += 1;
                }
                if i < len && bytes[i].is_ascii_digit() {
                    while i < len && bytes[i].is_ascii_digit() {
                        i += 1;
                    }
                } else {
                    i = save;
                }
            }
            let num: f64 = src[start..i]
                .parse()
                .map_err(|_| format!("invalid number '{}'", &src[start..i]))?;
            toks.push(Tok::Number(num));
            continue;
        }

        if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            while i < len && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
            let word = &src[start..i];
            let tok = match word {
                "BEGIN" => Tok::Begin,
                "END" => Tok::End,
                "if" => Tok::If,
                "else" => Tok::Else,
                "while" => Tok::While,
                "do" => Tok::Do,
                "for" => Tok::For,
                "in" => Tok::In,
                "delete" => Tok::Delete,
                "break" => Tok::Break,
                "continue" => Tok::Continue,
                "next" => Tok::Next,
                "exit" => Tok::Exit,
                "print" => Tok::Print,
                "printf" => Tok::Printf,
                _ => Tok::Ident(word.to_string()),
            };
            toks.push(tok);
            continue;
        }

        let two = bytes.get(i..i + 2);
        match two {
            Some(b"++") => {
                toks.push(Tok::PlusPlus);
                i += 2;
                continue;
            }
            Some(b"--") => {
                toks.push(Tok::MinusMinus);
                i += 2;
                continue;
            }
            Some(b"+=") => {
                toks.push(Tok::PlusAssign);
                i += 2;
                continue;
            }
            Some(b"-=") => {
                toks.push(Tok::MinusAssign);
                i += 2;
                continue;
            }
            Some(b"*=") => {
                toks.push(Tok::StarAssign);
                i += 2;
                continue;
            }
            Some(b"/=") => {
                toks.push(Tok::SlashAssign);
                i += 2;
                continue;
            }
            Some(b"%=") => {
                toks.push(Tok::PercentAssign);
                i += 2;
                continue;
            }
            Some(b"==") => {
                toks.push(Tok::Eq);
                i += 2;
                continue;
            }
            Some(b"!=") => {
                toks.push(Tok::Ne);
                i += 2;
                continue;
            }
            Some(b"<=") => {
                toks.push(Tok::Le);
                i += 2;
                continue;
            }
            Some(b">=") => {
                toks.push(Tok::Ge);
                i += 2;
                continue;
            }
            Some(b"!~") => {
                toks.push(Tok::NotTilde);
                i += 2;
                continue;
            }
            Some(b"&&") => {
                toks.push(Tok::And);
                i += 2;
                continue;
            }
            Some(b"||") => {
                toks.push(Tok::Or);
                i += 2;
                continue;
            }
            _ => {}
        }

        let single = match b {
            b'{' => Tok::LBrace,
            b'}' => Tok::RBrace,
            b'(' => Tok::LParen,
            b')' => Tok::RParen,
            b'[' => Tok::LBracket,
            b']' => Tok::RBracket,
            b';' => Tok::Semi,
            b',' => Tok::Comma,
            b'$' => Tok::Dollar,
            b'?' => Tok::Question,
            b':' => Tok::Colon,
            b'+' => Tok::Plus,
            b'-' => Tok::Minus,
            b'*' => Tok::Star,
            b'/' => Tok::Slash,
            b'%' => Tok::Percent,
            b'^' => Tok::Caret,
            b'!' => Tok::Bang,
            b'=' => Tok::Assign,
            b'<' => Tok::Lt,
            b'>' => Tok::Gt,
            b'~' => Tok::Tilde,
            other => {
                return Err(format!("unexpected character '{}'", other as char));
            }
        };
        toks.push(single);
        i += 1;
    }

    Ok(toks)
}

#[derive(Clone, Debug)]
enum AssignOp {
    Set,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
}

#[derive(Clone, Debug)]
enum BinOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Pow,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    Match,
    NotMatch,
    And,
    Or,
    Concat,
}

#[derive(Clone, Debug)]
enum Expr {
    Num(f64),
    Str(String),
    Regex(String),
    Var(String),
    Field(Box<Expr>),
    ArrayElem(String, Vec<Expr>),
    In(Vec<Expr>, String),
    UnaryMinus(Box<Expr>),
    UnaryPlus(Box<Expr>),
    Not(Box<Expr>),
    PreInc(Box<Expr>, i8),
    PostInc(Box<Expr>, i8),
    Binary(BinOp, Box<Expr>, Box<Expr>),
    Ternary(Box<Expr>, Box<Expr>, Box<Expr>),
    Assign(Box<Expr>, AssignOp, Box<Expr>),
    Call(String, Vec<Expr>),
}

#[derive(Clone, Debug)]
enum Stmt {
    Block(Vec<Stmt>),
    Expr(Expr),
    Print(Vec<Expr>),
    Printf(Vec<Expr>),
    If(Expr, Box<Stmt>, Option<Box<Stmt>>),
    While(Expr, Box<Stmt>),
    DoWhile(Box<Stmt>, Expr),
    For(Option<Expr>, Option<Expr>, Option<Expr>, Box<Stmt>),
    ForIn(String, String, Box<Stmt>),
    Delete(String, Option<Vec<Expr>>),
    Break,
    Continue,
    Next,
    Exit(Option<Expr>),
}

#[derive(Clone, Debug)]
enum Pattern {
    Regex(String),
    Expr(Expr),
    Range(Expr, Expr),
}

struct Rule {
    pattern: Option<Pattern>,
    action: Vec<Stmt>,
}

struct AwkProgram {
    begin: Vec<Stmt>,
    rules: Vec<Rule>,
    end: Vec<Stmt>,
}

struct AwkParser {
    toks: Vec<Tok>,
    pos: usize,
}

impl AwkParser {
    fn peek(&self) -> Option<&Tok> {
        self.toks.get(self.pos)
    }

    fn next(&mut self) -> Option<Tok> {
        let t = self.toks.get(self.pos).cloned();
        if t.is_some() {
            self.pos += 1;
        }
        t
    }

    fn skip_newlines(&mut self) {
        while matches!(self.peek(), Some(Tok::Newline)) {
            self.pos += 1;
        }
    }

    fn skip_seps(&mut self) {
        while matches!(self.peek(), Some(Tok::Newline | Tok::Semi)) {
            self.pos += 1;
        }
    }

    fn expect(&mut self, expected: Tok, msg: &str) -> Result<(), String> {
        if self.peek() == Some(&expected) {
            self.pos += 1;
            Ok(())
        } else {
            Err(msg.to_string())
        }
    }

    fn parse_program(&mut self) -> Result<AwkProgram, String> {
        let mut begin = Vec::new();
        let mut rules = Vec::new();
        let mut end = Vec::new();

        self.skip_seps();
        while let Some(tok) = self.peek().cloned() {
            match tok {
                Tok::Begin => {
                    self.next();
                    self.skip_newlines();
                    let mut stmts = self.parse_block()?;
                    begin.append(&mut stmts);
                }
                Tok::End => {
                    self.next();
                    self.skip_newlines();
                    let mut stmts = self.parse_block()?;
                    end.append(&mut stmts);
                }
                Tok::LBrace => {
                    let action = self.parse_block()?;
                    rules.push(Rule {
                        pattern: None,
                        action,
                    });
                }
                _ => {
                    let pat = self.parse_pattern()?;
                    self.skip_newlines();
                    let action = if matches!(self.peek(), Some(Tok::LBrace)) {
                        self.parse_block()?
                    } else {
                        vec![Stmt::Print(Vec::new())]
                    };
                    rules.push(Rule {
                        pattern: Some(pat),
                        action,
                    });
                }
            }
            self.skip_seps();
        }

        Ok(AwkProgram { begin, rules, end })
    }

    fn parse_pattern(&mut self) -> Result<Pattern, String> {
        let first = self.parse_expr()?;
        if matches!(self.peek(), Some(Tok::Comma)) {
            self.next();
            self.skip_newlines();
            let second = self.parse_expr()?;
            return Ok(Pattern::Range(first, second));
        }
        match first {
            Expr::Regex(r) => Ok(Pattern::Regex(r)),
            other => Ok(Pattern::Expr(other)),
        }
    }

    fn parse_block(&mut self) -> Result<Vec<Stmt>, String> {
        self.expect(Tok::LBrace, "expected '{'")?;
        let mut stmts = Vec::new();
        self.skip_seps();
        while !matches!(self.peek(), Some(Tok::RBrace) | None) {
            stmts.push(self.parse_stmt()?);
            self.skip_seps();
        }
        self.expect(Tok::RBrace, "expected '}'")?;
        Ok(stmts)
    }

    fn parse_stmt(&mut self) -> Result<Stmt, String> {
        self.skip_newlines();
        match self.peek().cloned() {
            Some(Tok::LBrace) => Ok(Stmt::Block(self.parse_block()?)),
            Some(Tok::If) => {
                self.next();
                self.expect(Tok::LParen, "expected '(' after if")?;
                let cond = self.parse_expr()?;
                self.expect(Tok::RParen, "expected ')' after if condition")?;
                self.skip_newlines();
                let then_branch = Box::new(self.parse_stmt()?);
                let save = self.pos;
                self.skip_seps();
                let else_branch = if matches!(self.peek(), Some(Tok::Else)) {
                    self.next();
                    self.skip_newlines();
                    Some(Box::new(self.parse_stmt()?))
                } else {
                    self.pos = save;
                    None
                };
                Ok(Stmt::If(cond, then_branch, else_branch))
            }
            Some(Tok::While) => {
                self.next();
                self.expect(Tok::LParen, "expected '(' after while")?;
                let cond = self.parse_expr()?;
                self.expect(Tok::RParen, "expected ')' after while condition")?;
                self.skip_newlines();
                let body = Box::new(self.parse_stmt()?);
                Ok(Stmt::While(cond, body))
            }
            Some(Tok::Do) => {
                self.next();
                self.skip_newlines();
                let body = Box::new(self.parse_stmt()?);
                self.skip_seps();
                self.expect(Tok::While, "expected 'while' after do body")?;
                self.expect(Tok::LParen, "expected '(' after while")?;
                let cond = self.parse_expr()?;
                self.expect(Tok::RParen, "expected ')'")?;
                Ok(Stmt::DoWhile(body, cond))
            }
            Some(Tok::For) => {
                self.next();
                self.expect(Tok::LParen, "expected '(' after for")?;
                // Check for `for (k in arr)`
                if let (Some(Tok::Ident(var)), Some(Tok::In)) =
                    (self.toks.get(self.pos).cloned(), self.toks.get(self.pos + 1))
                {
                    self.pos += 2;
                    let arr = match self.next() {
                        Some(Tok::Ident(a)) => a,
                        _ => return Err("expected array name in 'for (k in arr)'".to_string()),
                    };
                    self.expect(Tok::RParen, "expected ')' in for-in")?;
                    self.skip_newlines();
                    let body = Box::new(self.parse_stmt()?);
                    return Ok(Stmt::ForIn(var, arr, body));
                }

                let init = if matches!(self.peek(), Some(Tok::Semi)) {
                    None
                } else {
                    Some(self.parse_expr()?)
                };
                self.expect(Tok::Semi, "expected ';' in for header")?;
                let cond = if matches!(self.peek(), Some(Tok::Semi)) {
                    None
                } else {
                    Some(self.parse_expr()?)
                };
                self.expect(Tok::Semi, "expected ';' in for header")?;
                let step = if matches!(self.peek(), Some(Tok::RParen)) {
                    None
                } else {
                    Some(self.parse_expr()?)
                };
                self.expect(Tok::RParen, "expected ')' in for header")?;
                self.skip_newlines();
                let body = Box::new(self.parse_stmt()?);
                Ok(Stmt::For(init, cond, step, body))
            }
            Some(Tok::Delete) => {
                self.next();
                let arr = match self.next() {
                    Some(Tok::Ident(a)) => a,
                    _ => return Err("expected array name after delete".to_string()),
                };
                if matches!(self.peek(), Some(Tok::LBracket)) {
                    self.next();
                    let keys = self.parse_arg_list(Tok::RBracket)?;
                    Ok(Stmt::Delete(arr, Some(keys)))
                } else {
                    Ok(Stmt::Delete(arr, None))
                }
            }
            Some(Tok::Break) => {
                self.next();
                Ok(Stmt::Break)
            }
            Some(Tok::Continue) => {
                self.next();
                Ok(Stmt::Continue)
            }
            Some(Tok::Next) => {
                self.next();
                Ok(Stmt::Next)
            }
            Some(Tok::Exit) => {
                self.next();
                let code = if self.at_stmt_end() {
                    None
                } else {
                    Some(self.parse_expr()?)
                };
                Ok(Stmt::Exit(code))
            }
            Some(Tok::Print) => {
                self.next();
                let args = self.parse_print_args()?;
                Ok(Stmt::Print(args))
            }
            Some(Tok::Printf) => {
                self.next();
                let args = self.parse_print_args()?;
                if args.is_empty() {
                    return Err("printf requires format string".to_string());
                }
                Ok(Stmt::Printf(args))
            }
            _ => {
                let expr = self.parse_expr()?;
                Ok(Stmt::Expr(expr))
            }
        }
    }

    fn at_stmt_end(&self) -> bool {
        matches!(
            self.peek(),
            None | Some(Tok::Semi | Tok::Newline | Tok::RBrace | Tok::Else)
        )
    }

    fn parse_print_args(&mut self) -> Result<Vec<Expr>, String> {
        let mut args = Vec::new();
        if self.at_stmt_end() {
            return Ok(args);
        }
        args.push(self.parse_expr()?);
        while matches!(self.peek(), Some(Tok::Comma)) {
            self.next();
            self.skip_newlines();
            args.push(self.parse_expr()?);
        }
        Ok(args)
    }

    fn parse_arg_list(&mut self, closing: Tok) -> Result<Vec<Expr>, String> {
        let mut args = Vec::new();
        self.skip_newlines();
        if self.peek() == Some(&closing) {
            self.next();
            return Ok(args);
        }
        args.push(self.parse_expr()?);
        while matches!(self.peek(), Some(Tok::Comma)) {
            self.next();
            self.skip_newlines();
            args.push(self.parse_expr()?);
        }
        self.skip_newlines();
        self.expect(closing, "expected closing delimiter")?;
        Ok(args)
    }

    fn parse_expr(&mut self) -> Result<Expr, String> {
        self.parse_assign()
    }

    fn parse_assign(&mut self) -> Result<Expr, String> {
        let lhs = self.parse_ternary()?;
        let op = match self.peek() {
            Some(Tok::Assign) => AssignOp::Set,
            Some(Tok::PlusAssign) => AssignOp::Add,
            Some(Tok::MinusAssign) => AssignOp::Sub,
            Some(Tok::StarAssign) => AssignOp::Mul,
            Some(Tok::SlashAssign) => AssignOp::Div,
            Some(Tok::PercentAssign) => AssignOp::Mod,
            _ => return Ok(lhs),
        };
        self.next();
        self.skip_newlines();
        let rhs = self.parse_assign()?;
        Ok(Expr::Assign(Box::new(lhs), op, Box::new(rhs)))
    }

    fn parse_ternary(&mut self) -> Result<Expr, String> {
        let cond = self.parse_or()?;
        if matches!(self.peek(), Some(Tok::Question)) {
            self.next();
            self.skip_newlines();
            let then_e = self.parse_expr()?;
            self.expect(Tok::Colon, "expected ':' in ternary expression")?;
            self.skip_newlines();
            let else_e = self.parse_ternary()?;
            return Ok(Expr::Ternary(
                Box::new(cond),
                Box::new(then_e),
                Box::new(else_e),
            ));
        }
        Ok(cond)
    }

    fn parse_or(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_and()?;
        while matches!(self.peek(), Some(Tok::Or)) {
            self.next();
            self.skip_newlines();
            let rhs = self.parse_and()?;
            lhs = Expr::Binary(BinOp::Or, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_and(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_in()?;
        while matches!(self.peek(), Some(Tok::And)) {
            self.next();
            self.skip_newlines();
            let rhs = self.parse_in()?;
            lhs = Expr::Binary(BinOp::And, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_in(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_match()?;
        while matches!(self.peek(), Some(Tok::In)) {
            self.next();
            let arr = match self.next() {
                Some(Tok::Ident(a)) => a,
                _ => return Err("expected array name after 'in'".to_string()),
            };
            lhs = Expr::In(vec![lhs], arr);
        }
        Ok(lhs)
    }

    fn parse_match(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_rel()?;
        loop {
            let op = match self.peek() {
                Some(Tok::Tilde) => BinOp::Match,
                Some(Tok::NotTilde) => BinOp::NotMatch,
                _ => break,
            };
            self.next();
            let rhs = self.parse_rel()?;
            lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_rel(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_concat()?;
        loop {
            let op = match self.peek() {
                Some(Tok::Eq) => BinOp::Eq,
                Some(Tok::Ne) => BinOp::Ne,
                Some(Tok::Lt) => BinOp::Lt,
                Some(Tok::Le) => BinOp::Le,
                Some(Tok::Gt) => BinOp::Gt,
                Some(Tok::Ge) => BinOp::Ge,
                _ => break,
            };
            self.next();
            let rhs = self.parse_concat()?;
            lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_concat(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_add()?;
        while self.peek().is_some_and(Tok::can_start_concat_rhs) {
            let rhs = self.parse_add()?;
            lhs = Expr::Binary(BinOp::Concat, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_add(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_mul()?;
        loop {
            let op = match self.peek() {
                Some(Tok::Plus) => BinOp::Add,
                Some(Tok::Minus) => BinOp::Sub,
                _ => break,
            };
            self.next();
            let rhs = self.parse_mul()?;
            lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_mul(&mut self) -> Result<Expr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            let op = match self.peek() {
                Some(Tok::Star) => BinOp::Mul,
                Some(Tok::Slash) => BinOp::Div,
                Some(Tok::Percent) => BinOp::Mod,
                _ => break,
            };
            self.next();
            let rhs = self.parse_unary()?;
            lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<Expr, String> {
        match self.peek() {
            Some(Tok::Bang) => {
                self.next();
                Ok(Expr::Not(Box::new(self.parse_unary()?)))
            }
            Some(Tok::Minus) => {
                self.next();
                Ok(Expr::UnaryMinus(Box::new(self.parse_unary()?)))
            }
            Some(Tok::Plus) => {
                self.next();
                Ok(Expr::UnaryPlus(Box::new(self.parse_unary()?)))
            }
            Some(Tok::PlusPlus) => {
                self.next();
                Ok(Expr::PreInc(Box::new(self.parse_unary()?), 1))
            }
            Some(Tok::MinusMinus) => {
                self.next();
                Ok(Expr::PreInc(Box::new(self.parse_unary()?), -1))
            }
            _ => self.parse_pow(),
        }
    }

    fn parse_pow(&mut self) -> Result<Expr, String> {
        let base = self.parse_postfix()?;
        if matches!(self.peek(), Some(Tok::Caret)) {
            self.next();
            let exp = self.parse_unary()?;
            return Ok(Expr::Binary(BinOp::Pow, Box::new(base), Box::new(exp)));
        }
        Ok(base)
    }

    fn parse_postfix(&mut self) -> Result<Expr, String> {
        let mut expr = self.parse_primary()?;
        loop {
            match self.peek() {
                Some(Tok::PlusPlus) => {
                    self.next();
                    expr = Expr::PostInc(Box::new(expr), 1);
                }
                Some(Tok::MinusMinus) => {
                    self.next();
                    expr = Expr::PostInc(Box::new(expr), -1);
                }
                _ => break,
            }
        }
        Ok(expr)
    }

    fn parse_primary(&mut self) -> Result<Expr, String> {
        match self.next() {
            Some(Tok::Number(n)) => Ok(Expr::Num(n)),
            Some(Tok::Str(s)) => Ok(Expr::Str(s)),
            Some(Tok::Regex(r)) => Ok(Expr::Regex(r)),
            Some(Tok::Dollar) => {
                let inner = self.parse_primary()?;
                Ok(Expr::Field(Box::new(inner)))
            }
            Some(Tok::LParen) => {
                self.skip_newlines();
                let first = self.parse_expr()?;
                if matches!(self.peek(), Some(Tok::Comma)) {
                    let mut items = vec![first];
                    while matches!(self.peek(), Some(Tok::Comma)) {
                        self.next();
                        self.skip_newlines();
                        items.push(self.parse_expr()?);
                    }
                    self.expect(Tok::RParen, "expected ')'")?;
                    if matches!(self.peek(), Some(Tok::In)) {
                        self.next();
                        let arr = match self.next() {
                            Some(Tok::Ident(a)) => a,
                            _ => return Err("expected array name after 'in'".to_string()),
                        };
                        return Ok(Expr::In(items, arr));
                    }
                    return Err("multi-expression tuple only valid before 'in'".to_string());
                }
                self.expect(Tok::RParen, "expected ')'")?;
                Ok(first)
            }
            Some(Tok::Ident(name)) => {
                if matches!(self.peek(), Some(Tok::LParen)) {
                    self.next();
                    let args = self.parse_arg_list(Tok::RParen)?;
                    Ok(Expr::Call(name, args))
                } else if matches!(self.peek(), Some(Tok::LBracket)) {
                    self.next();
                    let keys = self.parse_arg_list(Tok::RBracket)?;
                    if keys.is_empty() {
                        return Err("empty array subscript".to_string());
                    }
                    Ok(Expr::ArrayElem(name, keys))
                } else {
                    Ok(Expr::Var(name))
                }
            }
            other => Err(format!("unexpected token in expression: {other:?}")),
        }
    }
}

enum Flow {
    None,
    Break,
    Continue,
    Next,
    Exit(i32),
    Abort(String),
    Interrupted,
}

struct AwkVm<'a> {
    vars: BTreeMap<String, Val>,
    arrays: BTreeMap<String, BTreeMap<String, Val>>,
    fields: Vec<Val>,
    record: String,
    out: String,
    steps: usize,
    interrupt_flag: &'a AtomicBool,
    range_active: Vec<bool>,
    regex_cache: HashMap<String, Rc<RegexPattern>>,
}

impl<'a> AwkVm<'a> {
    fn new(interrupt_flag: &'a AtomicBool) -> Self {
        let mut vars = BTreeMap::new();
        vars.insert("FS".to_string(), Val::Str(" ".to_string()));
        vars.insert("OFS".to_string(), Val::Str(" ".to_string()));
        vars.insert("ORS".to_string(), Val::Str("\n".to_string()));
        vars.insert("SUBSEP".to_string(), Val::Str("\x1c".to_string()));
        vars.insert("NR".to_string(), Val::Num(0.0));
        vars.insert("FNR".to_string(), Val::Num(0.0));
        vars.insert("NF".to_string(), Val::Num(0.0));
        vars.insert("RSTART".to_string(), Val::Num(0.0));
        vars.insert("RLENGTH".to_string(), Val::Num(-1.0));
        vars.insert("FILENAME".to_string(), Val::Str(String::new()));
        Self {
            vars,
            arrays: BTreeMap::new(),
            fields: Vec::new(),
            record: String::new(),
            out: String::new(),
            steps: 0,
            interrupt_flag,
            range_active: Vec::new(),
            regex_cache: HashMap::new(),
        }
    }

    fn compile_regex(&mut self, pat: &str) -> Result<Rc<RegexPattern>, Flow> {
        if let Some(cached) = self.regex_cache.get(pat) {
            return Ok(Rc::clone(cached));
        }
        let re = Rc::new(
            RegexPattern::compile(pat, false, false)
                .map_err(|e| Flow::Abort(format!("awk: invalid regex '{pat}': {e}")))?,
        );
        if self.regex_cache.len() < AWK_REGEX_CACHE_LIMIT {
            self.regex_cache.insert(pat.to_string(), Rc::clone(&re));
        }
        Ok(re)
    }

    fn tick(&mut self) -> Result<(), Flow> {
        if self.interrupt_flag.load(Ordering::SeqCst) {
            return Err(Flow::Interrupted);
        }
        self.steps += 1;
        if self.steps > AWK_STEP_LIMIT {
            return Err(Flow::Abort("awk: execution step limit exceeded".to_string()));
        }
        Ok(())
    }

    fn set_record(&mut self, line: &str) {
        self.record = line.to_string();
        let fs = self
            .vars
            .get("FS")
            .map(Val::as_string)
            .unwrap_or_else(|| " ".to_string());
        let parts = split_by_fs(line, &fs);
        self.fields = parts.into_iter().map(|s| Val::from_input(&s)).collect();
        self.vars
            .insert("NF".to_string(), Val::Num(self.fields.len() as f64));
    }

    fn rebuild_record_from_fields(&mut self) {
        let ofs = self
            .vars
            .get("OFS")
            .map(Val::as_string)
            .unwrap_or_else(|| " ".to_string());
        let strs: Vec<String> = self.fields.iter().map(Val::as_string).collect();
        self.record = strs.join(&ofs);
        self.vars
            .insert("NF".to_string(), Val::Num(self.fields.len() as f64));
    }

    fn get_field(&self, idx: usize) -> Val {
        if idx == 0 {
            Val::from_input(&self.record)
        } else {
            self.fields.get(idx - 1).cloned().unwrap_or(Val::Uninit)
        }
    }

    fn set_field(&mut self, idx: usize, val: Val) {
        if idx == 0 {
            let s = val.as_string();
            self.set_record(&s);
        } else {
            while self.fields.len() < idx {
                self.fields.push(Val::Str(String::new()));
            }
            self.fields[idx - 1] = val;
            self.rebuild_record_from_fields();
        }
    }

    fn join_keys(&mut self, key_exprs: &[Expr]) -> Result<String, Flow> {
        let subsep = self
            .vars
            .get("SUBSEP")
            .map(Val::as_string)
            .unwrap_or_else(|| "\x1c".to_string());
        let mut parts = Vec::with_capacity(key_exprs.len());
        for e in key_exprs {
            parts.push(self.eval_expr(e)?.as_string());
        }
        Ok(parts.join(&subsep))
    }

    fn get_lvalue(&mut self, target: &Expr) -> Result<Val, Flow> {
        match target {
            Expr::Var(name) => Ok(self.vars.get(name).cloned().unwrap_or(Val::Uninit)),
            Expr::Field(idx_expr) => {
                let idx = self.eval_expr(idx_expr)?.as_f64().max(0.0) as usize;
                Ok(self.get_field(idx))
            }
            Expr::ArrayElem(arr, keys) => {
                let k = self.join_keys(keys)?;
                Ok(self
                    .arrays
                    .get(arr)
                    .and_then(|m| m.get(&k))
                    .cloned()
                    .unwrap_or(Val::Uninit))
            }
            _ => Err(Flow::Abort("awk: invalid lvalue".to_string())),
        }
    }

    fn set_lvalue(&mut self, target: &Expr, val: Val) -> Result<(), Flow> {
        match target {
            Expr::Var(name) => {
                self.vars.insert(name.clone(), val);
                Ok(())
            }
            Expr::Field(idx_expr) => {
                let idx = self.eval_expr(idx_expr)?.as_f64().max(0.0) as usize;
                self.set_field(idx, val);
                Ok(())
            }
            Expr::ArrayElem(arr, keys) => {
                let k = self.join_keys(keys)?;
                self.arrays.entry(arr.clone()).or_default().insert(k, val);
                Ok(())
            }
            _ => Err(Flow::Abort("awk: invalid assignment target".to_string())),
        }
    }

    fn exec_stmts(&mut self, stmts: &[Stmt]) -> Flow {
        for stmt in stmts {
            match self.exec_stmt(stmt) {
                Flow::None => {}
                other => return other,
            }
        }
        Flow::None
    }

    fn exec_stmt(&mut self, stmt: &Stmt) -> Flow {
        if let Err(flow) = self.tick() {
            return flow;
        }
        match stmt {
            Stmt::Block(stmts) => self.exec_stmts(stmts),
            Stmt::Expr(expr) => match self.eval_expr(expr) {
                Ok(_) => Flow::None,
                Err(f) => f,
            },
            Stmt::Print(args) => {
                let ofs = self
                    .vars
                    .get("OFS")
                    .map(Val::as_string)
                    .unwrap_or_else(|| " ".to_string());
                let ors = self
                    .vars
                    .get("ORS")
                    .map(Val::as_string)
                    .unwrap_or_else(|| "\n".to_string());
                if args.is_empty() {
                    self.out.push_str(&self.record);
                    self.out.push_str(&ors);
                } else {
                    for (idx, arg) in args.iter().enumerate() {
                        if idx > 0 {
                            self.out.push_str(&ofs);
                        }
                        match self.eval_expr(arg) {
                            Ok(v) => self.out.push_str(&v.as_string()),
                            Err(f) => return f,
                        }
                    }
                    self.out.push_str(&ors);
                }
                if self.out.len() > MAX_OUTPUT_BYTES {
                    let cut = floor_char_boundary(&self.out, MAX_OUTPUT_BYTES);
                    self.out.truncate(cut);
                    return Flow::Abort(format!(
                        "awk: output truncated at {MAX_OUTPUT_BYTES} bytes"
                    ));
                }
                Flow::None
            }
            Stmt::Printf(args) => {
                let mut vals = Vec::with_capacity(args.len());
                for a in args {
                    match self.eval_expr(a) {
                        Ok(v) => vals.push(v),
                        Err(f) => return f,
                    }
                }
                let fmt = vals[0].as_string();
                let formatted = format_awk_printf(&fmt, &vals[1..]);
                self.out.push_str(&formatted);
                if self.out.len() > MAX_OUTPUT_BYTES {
                    let cut = floor_char_boundary(&self.out, MAX_OUTPUT_BYTES);
                    self.out.truncate(cut);
                    return Flow::Abort(format!(
                        "awk: output truncated at {MAX_OUTPUT_BYTES} bytes"
                    ));
                }
                Flow::None
            }
            Stmt::If(cond, then_b, else_b) => {
                let ok = match self.eval_expr(cond) {
                    Ok(v) => v.is_truthy(),
                    Err(f) => return f,
                };
                if ok {
                    self.exec_stmt(then_b)
                } else if let Some(eb) = else_b {
                    self.exec_stmt(eb)
                } else {
                    Flow::None
                }
            }
            Stmt::While(cond, body) => loop {
                if let Err(flow) = self.tick() {
                    return flow;
                }
                let ok = match self.eval_expr(cond) {
                    Ok(v) => v.is_truthy(),
                    Err(f) => return f,
                };
                if !ok {
                    break Flow::None;
                }
                match self.exec_stmt(body) {
                    Flow::None | Flow::Continue => {}
                    Flow::Break => break Flow::None,
                    other => return other,
                }
            },
            Stmt::DoWhile(body, cond) => loop {
                if let Err(flow) = self.tick() {
                    return flow;
                }
                match self.exec_stmt(body) {
                    Flow::None | Flow::Continue => {}
                    Flow::Break => break Flow::None,
                    other => return other,
                }
                let ok = match self.eval_expr(cond) {
                    Ok(v) => v.is_truthy(),
                    Err(f) => return f,
                };
                if !ok {
                    break Flow::None;
                }
            },
            Stmt::For(init, cond, step, body) => {
                if let Some(init_e) = init {
                    if let Err(f) = self.eval_expr(init_e) {
                        return f;
                    }
                }
                loop {
                    if let Err(flow) = self.tick() {
                        return flow;
                    }
                    if let Some(cond_e) = cond {
                        let ok = match self.eval_expr(cond_e) {
                            Ok(v) => v.is_truthy(),
                            Err(f) => return f,
                        };
                        if !ok {
                            break Flow::None;
                        }
                    }
                    match self.exec_stmt(body) {
                        Flow::None | Flow::Continue => {}
                        Flow::Break => break Flow::None,
                        other => return other,
                    }
                    if let Some(step_e) = step {
                        if let Err(f) = self.eval_expr(step_e) {
                            return f;
                        }
                    }
                }
            }
            Stmt::ForIn(var, arr, body) => {
                let keys: Vec<String> = self
                    .arrays
                    .get(arr)
                    .map(|m| m.keys().cloned().collect())
                    .unwrap_or_default();
                for k in keys {
                    if let Err(flow) = self.tick() {
                        return flow;
                    }
                    self.vars.insert(var.clone(), Val::Str(k));
                    match self.exec_stmt(body) {
                        Flow::None | Flow::Continue => {}
                        Flow::Break => return Flow::None,
                        other => return other,
                    }
                }
                Flow::None
            }
            Stmt::Delete(arr, opt_keys) => {
                if let Some(keys) = opt_keys {
                    match self.join_keys(keys) {
                        Ok(k) => {
                            if let Some(map) = self.arrays.get_mut(arr) {
                                map.remove(&k);
                            }
                        }
                        Err(f) => return f,
                    }
                } else {
                    self.arrays.remove(arr);
                }
                Flow::None
            }
            Stmt::Break => Flow::Break,
            Stmt::Continue => Flow::Continue,
            Stmt::Next => Flow::Next,
            Stmt::Exit(opt_code) => {
                let code = match opt_code {
                    Some(e) => match self.eval_expr(e) {
                        Ok(v) => v.as_f64() as i32,
                        Err(f) => return f,
                    },
                    None => 0,
                };
                Flow::Exit(code)
            }
        }
    }

    fn eval_expr(&mut self, expr: &Expr) -> Result<Val, Flow> {
        self.tick()?;
        match expr {
            Expr::Num(n) => Ok(Val::Num(*n)),
            Expr::Str(s) => Ok(Val::Str(s.clone())),
            Expr::Regex(pat) => {
                let re = self.compile_regex(pat)?;
                Ok(Val::Num(if re.is_match(&self.record) { 1.0 } else { 0.0 }))
            }
            Expr::Var(name) => Ok(self.vars.get(name).cloned().unwrap_or(Val::Uninit)),
            Expr::Field(idx_expr) => {
                let idx = self.eval_expr(idx_expr)?.as_f64().max(0.0) as usize;
                Ok(self.get_field(idx))
            }
            Expr::ArrayElem(arr, keys) => {
                let k = self.join_keys(keys)?;
                Ok(self
                    .arrays
                    .get(arr)
                    .and_then(|m| m.get(&k))
                    .cloned()
                    .unwrap_or(Val::Uninit))
            }
            Expr::In(keys, arr) => {
                let k = self.join_keys(keys)?;
                let present = self.arrays.get(arr).is_some_and(|m| m.contains_key(&k));
                Ok(Val::Num(if present { 1.0 } else { 0.0 }))
            }
            Expr::UnaryMinus(e) => Ok(Val::Num(-self.eval_expr(e)?.as_f64())),
            Expr::UnaryPlus(e) => Ok(Val::Num(self.eval_expr(e)?.as_f64())),
            Expr::Not(e) => Ok(Val::Num(if self.eval_expr(e)?.is_truthy() {
                0.0
            } else {
                1.0
            })),
            Expr::PreInc(target, delta) => {
                let old = self.get_lvalue(target)?.as_f64();
                let new_val = Val::Num(old + (*delta as f64));
                self.set_lvalue(target, new_val.clone())?;
                Ok(new_val)
            }
            Expr::PostInc(target, delta) => {
                let old = self.get_lvalue(target)?.as_f64();
                let new_val = Val::Num(old + (*delta as f64));
                self.set_lvalue(target, new_val)?;
                Ok(Val::Num(old))
            }
            Expr::Ternary(cond, then_e, else_e) => {
                if self.eval_expr(cond)?.is_truthy() {
                    self.eval_expr(then_e)
                } else {
                    self.eval_expr(else_e)
                }
            }
            Expr::Assign(target, op, rhs_expr) => {
                let rhs = self.eval_expr(rhs_expr)?;
                let result = match op {
                    AssignOp::Set => rhs,
                    AssignOp::Add => Val::Num(self.get_lvalue(target)?.as_f64() + rhs.as_f64()),
                    AssignOp::Sub => Val::Num(self.get_lvalue(target)?.as_f64() - rhs.as_f64()),
                    AssignOp::Mul => Val::Num(self.get_lvalue(target)?.as_f64() * rhs.as_f64()),
                    AssignOp::Div => {
                        let d = rhs.as_f64();
                        if d == 0.0 {
                            return Err(Flow::Abort("awk: division by zero".to_string()));
                        }
                        Val::Num(self.get_lvalue(target)?.as_f64() / d)
                    }
                    AssignOp::Mod => {
                        let d = rhs.as_f64();
                        if d == 0.0 {
                            return Err(Flow::Abort("awk: division by zero".to_string()));
                        }
                        Val::Num(self.get_lvalue(target)?.as_f64() % d)
                    }
                };
                self.set_lvalue(target, result.clone())?;
                Ok(result)
            }
            Expr::Binary(op, lhs_e, rhs_e) => match op {
                BinOp::And => {
                    let ok = self.eval_expr(lhs_e)?.is_truthy()
                        && self.eval_expr(rhs_e)?.is_truthy();
                    Ok(Val::Num(if ok { 1.0 } else { 0.0 }))
                }
                BinOp::Or => {
                    let ok = self.eval_expr(lhs_e)?.is_truthy()
                        || self.eval_expr(rhs_e)?.is_truthy();
                    Ok(Val::Num(if ok { 1.0 } else { 0.0 }))
                }
                BinOp::Match | BinOp::NotMatch => {
                    let hay = self.eval_expr(lhs_e)?.as_string();
                    let pat = match &**rhs_e {
                        Expr::Regex(r) => r.clone(),
                        other => self.eval_expr(other)?.as_string(),
                    };
                    let re = self.compile_regex(&pat)?;
                    let matched = re.is_match(&hay);
                    let res = if matches!(op, BinOp::Match) {
                        matched
                    } else {
                        !matched
                    };
                    Ok(Val::Num(if res { 1.0 } else { 0.0 }))
                }
                _ => {
                    let lv = self.eval_expr(lhs_e)?;
                    let rv = self.eval_expr(rhs_e)?;
                    match op {
                        BinOp::Add => Ok(Val::Num(lv.as_f64() + rv.as_f64())),
                        BinOp::Sub => Ok(Val::Num(lv.as_f64() - rv.as_f64())),
                        BinOp::Mul => Ok(Val::Num(lv.as_f64() * rv.as_f64())),
                        BinOp::Div => {
                            let d = rv.as_f64();
                            if d == 0.0 {
                                return Err(Flow::Abort("awk: division by zero".to_string()));
                            }
                            Ok(Val::Num(lv.as_f64() / d))
                        }
                        BinOp::Mod => {
                            let d = rv.as_f64();
                            if d == 0.0 {
                                return Err(Flow::Abort("awk: division by zero".to_string()));
                            }
                            Ok(Val::Num(lv.as_f64() % d))
                        }
                        BinOp::Pow => Ok(Val::Num(lv.as_f64().powf(rv.as_f64()))),
                        BinOp::Concat => Ok(Val::Str(format!("{}{}", lv.as_string(), rv.as_string()))),
                        BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                            let cmp = compare_vals(&lv, &rv);
                            let res = match op {
                                BinOp::Eq => cmp == std::cmp::Ordering::Equal,
                                BinOp::Ne => cmp != std::cmp::Ordering::Equal,
                                BinOp::Lt => cmp == std::cmp::Ordering::Less,
                                BinOp::Le => cmp != std::cmp::Ordering::Greater,
                                BinOp::Gt => cmp == std::cmp::Ordering::Greater,
                                BinOp::Ge => cmp != std::cmp::Ordering::Less,
                                _ => unreachable!(),
                            };
                            Ok(Val::Num(if res { 1.0 } else { 0.0 }))
                        }
                        _ => unreachable!(),
                    }
                }
            },
            Expr::Call(name, args) => self.eval_call(name, args),
        }
    }

    fn eval_call(&mut self, name: &str, args: &[Expr]) -> Result<Val, Flow> {
        match name {
            "length" => {
                if args.is_empty() {
                    Ok(Val::Num(self.record.chars().count() as f64))
                } else {
                    if let Expr::Var(vname) = &args[0] {
                        if let Some(arr) = self.arrays.get(vname) {
                            if !self.vars.contains_key(vname) {
                                return Ok(Val::Num(arr.len() as f64));
                            }
                        }
                    }
                    let s = self.eval_expr(&args[0])?.as_string();
                    Ok(Val::Num(s.chars().count() as f64))
                }
            }
            "substr" => {
                if args.len() < 2 {
                    return Err(Flow::Abort("awk: substr requires at least 2 arguments".to_string()));
                }
                let s = self.eval_expr(&args[0])?.as_string();
                let chars: Vec<char> = s.chars().collect();
                let start_f = self.eval_expr(&args[1])?.as_f64();
                let start_1 = if start_f.is_nan() || start_f < 1.0 {
                    1usize
                } else if start_f > (chars.len() + 1) as f64 {
                    chars.len() + 1
                } else {
                    start_f as usize
                };
                let start_0 = start_1 - 1;
                if start_0 >= chars.len() {
                    return Ok(Val::Str(String::new()));
                }
                let slice = if args.len() >= 3 {
                    let count_f = self.eval_expr(&args[2])?.as_f64();
                    let count = if count_f.is_nan() || count_f <= 0.0 {
                        0usize
                    } else if count_f >= chars.len() as f64 {
                        chars.len()
                    } else {
                        count_f as usize
                    };
                    let end = start_0.saturating_add(count).min(chars.len());
                    &chars[start_0..end]
                } else {
                    &chars[start_0..]
                };
                Ok(Val::Str(slice.iter().collect()))
            }
            "index" => {
                if args.len() < 2 {
                    return Err(Flow::Abort("awk: index requires 2 arguments".to_string()));
                }
                let hay = self.eval_expr(&args[0])?.as_string();
                let needle = self.eval_expr(&args[1])?.as_string();
                if needle.is_empty() {
                    return Ok(Val::Num(1.0));
                }
                let pos = hay
                    .find(&needle)
                    .map(|byte_idx| hay[..byte_idx].chars().count() + 1)
                    .unwrap_or(0);
                Ok(Val::Num(pos as f64))
            }
            "tolower" => {
                let s = if let Some(a) = args.first() {
                    self.eval_expr(a)?.as_string()
                } else {
                    self.record.clone()
                };
                Ok(Val::Str(s.to_lowercase()))
            }
            "toupper" => {
                let s = if let Some(a) = args.first() {
                    self.eval_expr(a)?.as_string()
                } else {
                    self.record.clone()
                };
                Ok(Val::Str(s.to_uppercase()))
            }
            "int" => {
                let n = if let Some(a) = args.first() {
                    self.eval_expr(a)?.as_f64()
                } else {
                    0.0
                };
                Ok(Val::Num(n.trunc()))
            }
            "sprintf" => {
                if args.is_empty() {
                    return Ok(Val::Str(String::new()));
                }
                let mut vals = Vec::with_capacity(args.len());
                for a in args {
                    vals.push(self.eval_expr(a)?);
                }
                let fmt = vals[0].as_string();
                Ok(Val::Str(format_awk_printf(&fmt, &vals[1..])))
            }
            "split" => {
                if args.len() < 2 {
                    return Err(Flow::Abort("awk: split requires at least 2 arguments".to_string()));
                }
                let s = self.eval_expr(&args[0])?.as_string();
                let arr_name = match &args[1] {
                    Expr::Var(n) => n.clone(),
                    _ => return Err(Flow::Abort("awk: split 2nd argument must be an array".to_string())),
                };
                let fs = if args.len() >= 3 {
                    match &args[2] {
                        Expr::Regex(r) => r.clone(),
                        other => self.eval_expr(other)?.as_string(),
                    }
                } else {
                    self.vars
                        .get("FS")
                        .map(Val::as_string)
                        .unwrap_or_else(|| " ".to_string())
                };
                let parts = split_by_fs(&s, &fs);
                let map = self.arrays.entry(arr_name).or_default();
                map.clear();
                for (idx, p) in parts.iter().enumerate() {
                    map.insert((idx + 1).to_string(), Val::from_input(p));
                }
                Ok(Val::Num(parts.len() as f64))
            }
            "sub" | "gsub" => {
                if args.len() < 2 {
                    return Err(Flow::Abort(format!("awk: {name} requires at least 2 arguments")));
                }
                let pat = match &args[0] {
                    Expr::Regex(r) => r.clone(),
                    other => self.eval_expr(other)?.as_string(),
                };
                let repl = self.eval_expr(&args[1])?.as_string();
                let re = self.compile_regex(&pat)?;

                let target_expr = args.get(2);
                let orig = match target_expr {
                    Some(t) => self.get_lvalue(t)?.as_string(),
                    None => self.record.clone(),
                };
                let (new_s, count) = awk_subst(&orig, &re, &repl, name == "gsub");
                if count > 0 {
                    match target_expr {
                        Some(t) => self.set_lvalue(t, Val::Str(new_s))?,
                        None => self.set_record(&new_s),
                    }
                }
                Ok(Val::Num(count as f64))
            }
            "match" => {
                if args.len() < 2 {
                    return Err(Flow::Abort("awk: match requires 2 arguments".to_string()));
                }
                let s = self.eval_expr(&args[0])?.as_string();
                let pat = match &args[1] {
                    Expr::Regex(r) => r.clone(),
                    other => self.eval_expr(other)?.as_string(),
                };
                let re = self.compile_regex(&pat)?;
                if let Some((sb, eb)) = re.find_all_matches(&s).into_iter().next() {
                    let rstart = s[..sb].chars().count() + 1;
                    let rlen = s[sb..eb].chars().count();
                    self.vars.insert("RSTART".to_string(), Val::Num(rstart as f64));
                    self.vars.insert("RLENGTH".to_string(), Val::Num(rlen as f64));
                    Ok(Val::Num(rstart as f64))
                } else {
                    self.vars.insert("RSTART".to_string(), Val::Num(0.0));
                    self.vars.insert("RLENGTH".to_string(), Val::Num(-1.0));
                    Ok(Val::Num(0.0))
                }
            }
            other => Err(Flow::Abort(format!("awk: unknown function '{other}'"))),
        }
    }

    fn eval_rule_pattern(&mut self, rule_idx: usize, pat: &Pattern) -> Result<bool, Flow> {
        match pat {
            Pattern::Regex(r) => {
                let re = self.compile_regex(r)?;
                Ok(re.is_match(&self.record))
            }
            Pattern::Expr(e) => Ok(self.eval_expr(e)?.is_truthy()),
            Pattern::Range(e1, e2) => {
                if !self.range_active[rule_idx] {
                    if self.eval_expr(e1)?.is_truthy() {
                        if !self.eval_expr(e2)?.is_truthy() {
                            self.range_active[rule_idx] = true;
                        }
                        Ok(true)
                    } else {
                        Ok(false)
                    }
                } else {
                    if self.eval_expr(e2)?.is_truthy() {
                        self.range_active[rule_idx] = false;
                    }
                    Ok(true)
                }
            }
        }
    }
}

fn compare_vals(a: &Val, b: &Val) -> std::cmp::Ordering {
    if a.is_numeric_for_cmp() && b.is_numeric_for_cmp() {
        a.as_f64()
            .partial_cmp(&b.as_f64())
            .unwrap_or(std::cmp::Ordering::Equal)
    } else if matches!(a, Val::Uninit) && matches!(b, Val::Uninit) {
        std::cmp::Ordering::Equal
    } else if matches!(a, Val::Num(_)) && matches!(b, Val::Uninit) {
        a.as_f64()
            .partial_cmp(&0.0)
            .unwrap_or(std::cmp::Ordering::Equal)
    } else if matches!(a, Val::Uninit) && matches!(b, Val::Num(_)) {
        0.0f64
            .partial_cmp(&b.as_f64())
            .unwrap_or(std::cmp::Ordering::Equal)
    } else {
        a.as_string().cmp(&b.as_string())
    }
}

fn split_by_fs(line: &str, fs: &str) -> Vec<String> {
    if line.is_empty() {
        return Vec::new();
    }
    if fs == " " {
        return line.split_whitespace().map(ToString::to_string).collect();
    }
    if fs.is_empty() {
        return line.chars().map(|c| c.to_string()).collect();
    }
    if fs.chars().count() == 1 {
        let ch = fs.chars().next().unwrap();
        return line.split(ch).map(ToString::to_string).collect();
    }
    let Ok(re) = RegexPattern::compile(fs, false, false) else {
        return line.split(fs).map(ToString::to_string).collect();
    };
    let matches = re.find_all_matches(line);
    if matches.is_empty() {
        return vec![line.to_string()];
    }
    let mut out = Vec::new();
    let mut pos = 0;
    for (s, e) in matches {
        if s == e {
            continue;
        }
        out.push(line[pos..s].to_string());
        pos = e;
    }
    out.push(line[pos..].to_string());
    out
}

fn awk_subst(text: &str, re: &RegexPattern, repl: &str, global: bool) -> (String, usize) {
    let matches = re.find_all_matches(text);
    if matches.is_empty() {
        return (text.to_string(), 0);
    }
    let limit = if global { matches.len() } else { 1 };
    let mut out = String::with_capacity(text.len());
    let mut pos = 0usize;
    let mut count = 0usize;
    for (s, e) in matches.into_iter().take(limit) {
        out.push_str(&text[pos..s]);
        let matched = &text[s..e];
        let mut chars = repl.chars();
        while let Some(c) = chars.next() {
            if c == '&' {
                out.push_str(matched);
            } else if c == '\\' {
                match chars.next() {
                    Some('&') => out.push('&'),
                    Some('\\') => out.push('\\'),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                }
            } else {
                out.push(c);
            }
        }
        pos = e;
        count += 1;
    }
    out.push_str(&text[pos..]);
    (out, count)
}

fn format_awk_printf(fmt: &str, args: &[Val]) -> String {
    let chars: Vec<char> = fmt.chars().collect();
    let mut i = 0;
    let mut arg_idx = 0usize;
    let mut out = String::new();

    while i < chars.len() {
        let ch = chars[i];
        if ch == '\\' && i + 1 < chars.len() {
            i += 1;
            match chars[i] {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                'r' => out.push('\r'),
                '\\' => out.push('\\'),
                other => {
                    out.push('\\');
                    out.push(other);
                }
            }
            i += 1;
            continue;
        }
        if ch == '%' {
            i += 1;
            if i < chars.len() && chars[i] == '%' {
                out.push('%');
                i += 1;
                continue;
            }
            let mut left_align = false;
            if i < chars.len() && chars[i] == '-' {
                left_align = true;
                i += 1;
            }
            let mut width_str = String::new();
            while i < chars.len() && chars[i].is_ascii_digit() {
                width_str.push(chars[i]);
                i += 1;
            }
            let mut prec: Option<usize> = None;
            if i < chars.len() && chars[i] == '.' {
                i += 1;
                let mut prec_str = String::new();
                while i < chars.len() && chars[i].is_ascii_digit() {
                    prec_str.push(chars[i]);
                    i += 1;
                }
                let p = if prec_str.is_empty() {
                    0
                } else {
                    prec_str
                        .parse::<usize>()
                        .unwrap_or(AWK_PRINTF_MAX_WIDTH)
                        .min(AWK_PRINTF_MAX_WIDTH)
                };
                prec = Some(p);
            }
            let width = if width_str.is_empty() {
                0
            } else {
                width_str
                    .parse::<usize>()
                    .unwrap_or(AWK_PRINTF_MAX_WIDTH)
                    .min(AWK_PRINTF_MAX_WIDTH)
            };
            if i < chars.len() {
                let spec = chars[i];
                i += 1;
                let val = args.get(arg_idx).cloned().unwrap_or(Val::Uninit);
                arg_idx += 1;
                let raw_str = match spec {
                    's' => {
                        let s = val.as_string();
                        if let Some(p) = prec {
                            s.chars().take(p).collect()
                        } else {
                            s
                        }
                    }
                    'd' | 'i' => format!("{}", val.as_f64() as i64),
                    'u' => format!("{}", val.as_f64().max(0.0) as u64),
                    'x' => format!("{:x}", val.as_f64().max(0.0) as u64),
                    'X' => format!("{:X}", val.as_f64().max(0.0) as u64),
                    'f' | 'g' => {
                        let n = val.as_f64();
                        let p = prec.unwrap_or(6);
                        format!("{n:.p$}")
                    }
                    'c' => {
                        if let Some(c) = val.as_string().chars().next() {
                            c.to_string()
                        } else {
                            String::new()
                        }
                    }
                    other => format!("%{other}"),
                };
                if width > raw_str.len() {
                    let pad = " ".repeat(width - raw_str.len());
                    if left_align {
                        out.push_str(&raw_str);
                        out.push_str(&pad);
                    } else {
                        out.push_str(&pad);
                        out.push_str(&raw_str);
                    }
                } else {
                    out.push_str(&raw_str);
                }
                continue;
            }
        }
        out.push(ch);
        i += 1;
    }

    out
}

fn unescape_awk_flag_str(raw: &str) -> String {
    let mut out = String::new();
    let mut chars = raw.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('t') => out.push('\t'),
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('\\') => out.push('\\'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub fn run_awk(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut fs_override: Option<String> = None;
    let mut preset_vars: Vec<(String, String)> = Vec::new();
    let mut positional: Vec<String> = Vec::new();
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
            if arg == "-F" {
                i += 1;
                if i >= args.len() {
                    return (1, String::new(), "awk: option '-F' requires an argument\n".to_string());
                }
                fs_override = Some(unescape_awk_flag_str(&args[i]));
                i += 1;
                continue;
            }
            if let Some(sep) = arg.strip_prefix("-F") {
                fs_override = Some(unescape_awk_flag_str(sep));
                i += 1;
                continue;
            }
            if arg == "-v" {
                i += 1;
                if i >= args.len() {
                    return (1, String::new(), "awk: option '-v' requires an argument\n".to_string());
                }
                if let Some((k, v)) = args[i].split_once('=') {
                    preset_vars.push((k.to_string(), unescape_awk_flag_str(v)));
                } else {
                    return (
                        1,
                        String::new(),
                        format!("awk: invalid -v assignment '{}'\n", args[i]),
                    );
                }
                i += 1;
                continue;
            }
            if let Some(rest) = arg.strip_prefix("-v") {
                if let Some((k, v)) = rest.split_once('=') {
                    preset_vars.push((k.to_string(), unescape_awk_flag_str(v)));
                    i += 1;
                    continue;
                }
            }
            if arg.starts_with('-') && arg.len() > 1 {
                return (1, String::new(), format!("awk: invalid option '{arg}'\n"));
            }
        }
        positional.push(arg.clone());
        i += 1;
    }

    let Some((prog_src, files)) = positional.split_first() else {
        return (1, String::new(), "awk: missing program\n".to_string());
    };

    let toks = match tokenize_awk(prog_src) {
        Ok(t) => t,
        Err(err) => return (1, String::new(), format!("awk: {err}\n")),
    };
    let mut parser = AwkParser { toks, pos: 0 };
    let prog = match parser.parse_program() {
        Ok(p) => p,
        Err(err) => return (1, String::new(), format!("awk: syntax error: {err}\n")),
    };

    let mut vm = AwkVm::new(interrupt_flag);
    vm.range_active = vec![false; prog.rules.len()];
    if let Some(sep) = fs_override {
        vm.vars.insert("FS".to_string(), Val::Str(sep));
    }
    for (k, v) in preset_vars {
        vm.vars.insert(k, Val::from_input(&v));
    }

    let mut exit_code = 0i32;
    let mut exiting = false;

    if !prog.begin.is_empty() {
        match vm.exec_stmts(&prog.begin) {
            Flow::None | Flow::Next => {}
            Flow::Exit(c) => {
                exit_code = c;
                exiting = true;
            }
            Flow::Interrupted => return (130, vm.out, "Interrupted\n".to_string()),
            Flow::Abort(msg) => return (1, vm.out, format!("{msg}\n")),
            Flow::Break | Flow::Continue => {
                return (1, vm.out, "awk: break/continue outside loop\n".to_string())
            }
        }
    }

    if !exiting && !prog.rules.is_empty() {
        let inputs: Vec<(String, String)> = if files.is_empty() {
            if stdin.len() as u64 > MAX_READ_FILE_BYTES {
                return (
                    1,
                    vm.out,
                    format!("awk: stdin exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                );
            }
            vec![("-".to_string(), stdin.to_string())]
        } else {
            let mut list = Vec::with_capacity(files.len());
            let mut total_bytes: u64 = 0;
            for raw in files {
                if raw == "-" {
                    total_bytes = total_bytes.saturating_add(stdin.len() as u64);
                    if total_bytes > MAX_READ_FILE_BYTES {
                        return (
                            1,
                            vm.out,
                            format!("awk: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                        );
                    }
                    list.push(("-".to_string(), stdin.to_string()));
                    continue;
                }
                let path = match sandbox.resolve_path(cwd, raw) {
                    Ok(p) => p,
                    Err(err) => return (1, vm.out, format!("awk: {err}\n")),
                };
                match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
                    Ok(bytes) => {
                        total_bytes = total_bytes.saturating_add(bytes.len() as u64);
                        if total_bytes > MAX_READ_FILE_BYTES {
                            return (
                                1,
                                vm.out,
                                format!(
                                    "awk: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                                ),
                            );
                        }
                        list.push((raw.clone(), String::from_utf8_lossy(&bytes).into_owned()));
                    }
                    Err(ReadBoundedError::IsDirectory) => {
                        return (1, vm.out, format!("awk: {raw}: Is a directory\n"));
                    }
                    Err(ReadBoundedError::TooLarge(_)) => {
                        return (
                            1,
                            vm.out,
                            format!(
                                "awk: {raw}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                            ),
                        );
                    }
                    Err(ReadBoundedError::Io(err)) => {
                        return (1, vm.out, format!("awk: {raw}: {err}\n"));
                    }
                }
            }
            list
        };

        let mut nr = 0usize;
        'outer: for (fname, content) in inputs {
            vm.vars
                .insert("FILENAME".to_string(), Val::Str(fname));
            let mut fnr = 0usize;
            for line in content.lines() {
                if interrupt_flag.load(Ordering::SeqCst) {
                    return (130, vm.out, "Interrupted\n".to_string());
                }
                nr += 1;
                fnr += 1;
                vm.vars.insert("NR".to_string(), Val::Num(nr as f64));
                vm.vars.insert("FNR".to_string(), Val::Num(fnr as f64));
                vm.set_record(line);

                for (rule_idx, rule) in prog.rules.iter().enumerate() {
                    let matched = match &rule.pattern {
                        None => true,
                        Some(pat) => match vm.eval_rule_pattern(rule_idx, pat) {
                            Ok(m) => m,
                            Err(Flow::Interrupted) => {
                                return (130, vm.out, "Interrupted\n".to_string())
                            }
                            Err(Flow::Abort(msg)) => return (1, vm.out, format!("{msg}\n")),
                            Err(_) => false,
                        },
                    };
                    if matched {
                        match vm.exec_stmts(&rule.action) {
                            Flow::None => {}
                            Flow::Next => break,
                            Flow::Exit(c) => {
                                exit_code = c;
                                exiting = true;
                                break 'outer;
                            }
                            Flow::Interrupted => {
                                return (130, vm.out, "Interrupted\n".to_string())
                            }
                            Flow::Abort(msg) => return (1, vm.out, format!("{msg}\n")),
                            Flow::Break | Flow::Continue => {
                                return (
                                    1,
                                    vm.out,
                                    "awk: break/continue outside loop\n".to_string(),
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    let _ = exiting;
    if !prog.end.is_empty() {
        match vm.exec_stmts(&prog.end) {
            Flow::None | Flow::Next | Flow::Exit(_) => {}
            Flow::Interrupted => return (130, vm.out, "Interrupted\n".to_string()),
            Flow::Abort(msg) => return (1, vm.out, format!("{msg}\n")),
            Flow::Break | Flow::Continue => {
                return (1, vm.out, "awk: break/continue outside loop\n".to_string())
            }
        }
    }

    (exit_code, vm.out, String::new())
}
