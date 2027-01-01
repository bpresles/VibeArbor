//! Pure-Rust POSIX 64-bit integer arithmetic expression evaluator for `$((...))`.

use std::collections::BTreeMap;

pub const MAX_ARITH_DEPTH: usize = 64;

struct ArithParser<'a> {
    bytes: &'a [u8],
    pos: usize,
    env: &'a mut BTreeMap<String, String>,
    depth: usize,
}

impl<'a> ArithParser<'a> {
    fn new(expr: &'a str, env: &'a mut BTreeMap<String, String>, depth: usize) -> Self {
        Self {
            bytes: expr.as_bytes(),
            pos: 0,
            env,
            depth,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn starts_with(&self, pat: &[u8]) -> bool {
        self.bytes[self.pos..].starts_with(pat)
    }

    fn remaining_str(&self) -> String {
        String::from_utf8_lossy(&self.bytes[self.pos..]).into_owned()
    }

    fn enter_depth(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > MAX_ARITH_DEPTH {
            return Err(format!(
                "arithmetic: recursion depth exceeded (max {MAX_ARITH_DEPTH})"
            ));
        }
        Ok(())
    }

    fn leave_depth(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    fn parse_comma(&mut self, eval: bool) -> Result<i64, String> {
        let mut val = self.parse_assign(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b',') {
                self.pos += 1;
                val = self.parse_assign(eval)?;
            } else {
                break;
            }
        }
        Ok(val)
    }

    fn try_read_ident(&mut self) -> Option<String> {
        self.skip_ws();
        let start = self.pos;
        let first = *self.bytes.get(start)?;
        if !(first.is_ascii_alphabetic() || first == b'_') {
            return None;
        }
        let mut end = start + 1;
        while end < self.bytes.len()
            && (self.bytes[end].is_ascii_alphanumeric() || self.bytes[end] == b'_')
        {
            end += 1;
        }
        self.pos = end;
        Some(String::from_utf8_lossy(&self.bytes[start..end]).into_owned())
    }

    fn parse_assign(&mut self, eval: bool) -> Result<i64, String> {
        let saved = self.pos;
        if let Some(ident) = self.try_read_ident() {
            self.skip_ws();
            let op = if self.starts_with(b"<<=") {
                Some("<<=")
            } else if self.starts_with(b">>=") {
                Some(">>=")
            } else if self.starts_with(b"+=") {
                Some("+=")
            } else if self.starts_with(b"-=") {
                Some("-=")
            } else if self.starts_with(b"*=") {
                Some("*=")
            } else if self.starts_with(b"/=") {
                Some("/=")
            } else if self.starts_with(b"%=") {
                Some("%=")
            } else if self.starts_with(b"&=") {
                Some("&=")
            } else if self.starts_with(b"^=") {
                Some("^=")
            } else if self.starts_with(b"|=") {
                Some("|=")
            } else if self.peek() == Some(b'=') && !self.starts_with(b"==") {
                Some("=")
            } else {
                None
            };

            if let Some(assign_op) = op {
                self.pos += assign_op.len();
                self.enter_depth()?;
                let rhs_res = self.parse_assign(eval);
                self.leave_depth();
                let rhs = rhs_res?;

                if !eval {
                    return Ok(0);
                }

                let new_val = if assign_op == "=" {
                    rhs
                } else {
                    let lhs = self.lookup_var_val(&ident)?;
                    match assign_op {
                        "+=" => lhs.wrapping_add(rhs),
                        "-=" => lhs.wrapping_sub(rhs),
                        "*=" => lhs.wrapping_mul(rhs),
                        "/=" => {
                            if rhs == 0 {
                                return Err("arithmetic: division by zero".to_string());
                            }
                            lhs.wrapping_div(rhs)
                        }
                        "%=" => {
                            if rhs == 0 {
                                return Err("arithmetic: division by zero".to_string());
                            }
                            lhs.wrapping_rem(rhs)
                        }
                        "<<=" => safe_shl(lhs, rhs)?,
                        ">>=" => safe_shr(lhs, rhs)?,
                        "&=" => lhs & rhs,
                        "^=" => lhs ^ rhs,
                        "|=" => lhs | rhs,
                        _ => unreachable!(),
                    }
                };
                self.env.insert(ident, new_val.to_string());
                return Ok(new_val);
            }
        }

        self.pos = saved;
        self.parse_ternary(eval)
    }

    fn parse_ternary(&mut self, eval: bool) -> Result<i64, String> {
        let cond = self.parse_logical_or(eval)?;
        self.skip_ws();
        if self.peek() == Some(b'?') {
            self.pos += 1;
            self.enter_depth()?;
            let then_res = self.parse_comma(eval && cond != 0);
            self.leave_depth();
            let then_val = then_res?;

            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err("arithmetic: expected ':' in ternary expression".to_string());
            }
            self.pos += 1;

            self.enter_depth()?;
            let else_res = self.parse_ternary(eval && cond == 0);
            self.leave_depth();
            let else_val = else_res?;

            return Ok(if cond != 0 { then_val } else { else_val });
        }
        Ok(cond)
    }

    fn parse_logical_or(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_logical_and(eval)?;
        loop {
            self.skip_ws();
            if self.starts_with(b"||") {
                self.pos += 2;
                let rhs = self.parse_logical_and(eval && lhs == 0)?;
                lhs = i64::from(lhs != 0 || rhs != 0);
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_logical_and(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_bit_or(eval)?;
        loop {
            self.skip_ws();
            if self.starts_with(b"&&") {
                self.pos += 2;
                let rhs = self.parse_bit_or(eval && lhs != 0)?;
                lhs = i64::from(lhs != 0 && rhs != 0);
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_bit_or(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_bit_xor(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b'|') && !self.starts_with(b"||") && !self.starts_with(b"|=") {
                self.pos += 1;
                let rhs = self.parse_bit_xor(eval)?;
                lhs |= rhs;
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_bit_xor(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_bit_and(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b'^') && !self.starts_with(b"^=") {
                self.pos += 1;
                let rhs = self.parse_bit_and(eval)?;
                lhs ^= rhs;
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_bit_and(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_eq(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b'&') && !self.starts_with(b"&&") && !self.starts_with(b"&=") {
                self.pos += 1;
                let rhs = self.parse_eq(eval)?;
                lhs &= rhs;
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_eq(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_rel(eval)?;
        loop {
            self.skip_ws();
            if self.starts_with(b"==") {
                self.pos += 2;
                let rhs = self.parse_rel(eval)?;
                lhs = i64::from(lhs == rhs);
            } else if self.starts_with(b"!=") {
                self.pos += 2;
                let rhs = self.parse_rel(eval)?;
                lhs = i64::from(lhs != rhs);
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_rel(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_shift(eval)?;
        loop {
            self.skip_ws();
            if self.starts_with(b"<=") {
                self.pos += 2;
                let rhs = self.parse_shift(eval)?;
                lhs = i64::from(lhs <= rhs);
            } else if self.starts_with(b">=") {
                self.pos += 2;
                let rhs = self.parse_shift(eval)?;
                lhs = i64::from(lhs >= rhs);
            } else if self.peek() == Some(b'<') && !self.starts_with(b"<<") {
                self.pos += 1;
                let rhs = self.parse_shift(eval)?;
                lhs = i64::from(lhs < rhs);
            } else if self.peek() == Some(b'>') && !self.starts_with(b">>") {
                self.pos += 1;
                let rhs = self.parse_shift(eval)?;
                lhs = i64::from(lhs > rhs);
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_shift(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_add(eval)?;
        loop {
            self.skip_ws();
            if self.starts_with(b"<<") && !self.starts_with(b"<<=") {
                self.pos += 2;
                let rhs = self.parse_add(eval)?;
                if eval {
                    lhs = safe_shl(lhs, rhs)?;
                }
            } else if self.starts_with(b">>") && !self.starts_with(b">>=") {
                self.pos += 2;
                let rhs = self.parse_add(eval)?;
                if eval {
                    lhs = safe_shr(lhs, rhs)?;
                }
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_add(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_mul(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b'+') && !self.starts_with(b"++") && !self.starts_with(b"+=") {
                self.pos += 1;
                let rhs = self.parse_mul(eval)?;
                lhs = lhs.wrapping_add(rhs);
            } else if self.peek() == Some(b'-')
                && !self.starts_with(b"--")
                && !self.starts_with(b"-=")
            {
                self.pos += 1;
                let rhs = self.parse_mul(eval)?;
                lhs = lhs.wrapping_sub(rhs);
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_mul(&mut self, eval: bool) -> Result<i64, String> {
        let mut lhs = self.parse_pow(eval)?;
        loop {
            self.skip_ws();
            if self.peek() == Some(b'*') && !self.starts_with(b"**") && !self.starts_with(b"*=") {
                self.pos += 1;
                let rhs = self.parse_pow(eval)?;
                lhs = lhs.wrapping_mul(rhs);
            } else if self.peek() == Some(b'/') && !self.starts_with(b"/=") {
                self.pos += 1;
                let rhs = self.parse_pow(eval)?;
                if eval {
                    if rhs == 0 {
                        return Err("arithmetic: division by zero".to_string());
                    }
                    lhs = lhs.wrapping_div(rhs);
                }
            } else if self.peek() == Some(b'%') && !self.starts_with(b"%=") {
                self.pos += 1;
                let rhs = self.parse_pow(eval)?;
                if eval {
                    if rhs == 0 {
                        return Err("arithmetic: division by zero".to_string());
                    }
                    lhs = lhs.wrapping_rem(rhs);
                }
            } else {
                break;
            }
        }
        Ok(lhs)
    }

    fn parse_pow(&mut self, eval: bool) -> Result<i64, String> {
        let lhs = self.parse_unary(eval)?;
        self.skip_ws();
        if self.starts_with(b"**") {
            self.pos += 2;
            self.enter_depth()?;
            let rhs_res = self.parse_pow(eval);
            self.leave_depth();
            let rhs = rhs_res?;
            if eval {
                if rhs < 0 {
                    return Err("arithmetic: exponent less than 0".to_string());
                }
                return Ok(wrapping_pow(lhs, rhs as u64));
            }
            return Ok(0);
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self, eval: bool) -> Result<i64, String> {
        self.skip_ws();
        if self.starts_with(b"++") {
            self.pos += 2;
            let ident = self.try_read_ident().ok_or_else(|| {
                "arithmetic: '++' operator requires a variable identifier".to_string()
            })?;
            if !eval {
                return Ok(0);
            }
            let cur = self.lookup_var_val(&ident)?;
            let next = cur.wrapping_add(1);
            self.env.insert(ident, next.to_string());
            return Ok(next);
        }
        if self.starts_with(b"--") {
            self.pos += 2;
            let ident = self.try_read_ident().ok_or_else(|| {
                "arithmetic: '--' operator requires a variable identifier".to_string()
            })?;
            if !eval {
                return Ok(0);
            }
            let cur = self.lookup_var_val(&ident)?;
            let next = cur.wrapping_sub(1);
            self.env.insert(ident, next.to_string());
            return Ok(next);
        }
        match self.peek() {
            Some(b'+') => {
                self.pos += 1;
                self.enter_depth()?;
                let r = self.parse_unary(eval);
                self.leave_depth();
                r
            }
            Some(b'-') => {
                self.pos += 1;
                self.enter_depth()?;
                let r = self.parse_unary(eval).map(i64::wrapping_neg);
                self.leave_depth();
                r
            }
            Some(b'!') if !self.starts_with(b"!=") => {
                self.pos += 1;
                self.enter_depth()?;
                let r = self.parse_unary(eval).map(|v| i64::from(v == 0));
                self.leave_depth();
                r
            }
            Some(b'~') => {
                self.pos += 1;
                self.enter_depth()?;
                let r = self.parse_unary(eval).map(|v| !v);
                self.leave_depth();
                r
            }
            _ => self.parse_postfix(eval),
        }
    }

    fn parse_postfix(&mut self, eval: bool) -> Result<i64, String> {
        self.skip_ws();
        let saved = self.pos;
        if let Some(ident) = self.try_read_ident() {
            self.skip_ws();
            if self.starts_with(b"++") {
                self.pos += 2;
                if !eval {
                    return Ok(0);
                }
                let cur = self.lookup_var_val(&ident)?;
                self.env.insert(ident, cur.wrapping_add(1).to_string());
                return Ok(cur);
            }
            if self.starts_with(b"--") {
                self.pos += 2;
                if !eval {
                    return Ok(0);
                }
                let cur = self.lookup_var_val(&ident)?;
                self.env.insert(ident, cur.wrapping_sub(1).to_string());
                return Ok(cur);
            }
            self.pos = saved;
        }
        self.parse_primary(eval)
    }

    fn parse_primary(&mut self, eval: bool) -> Result<i64, String> {
        self.skip_ws();
        let Some(b) = self.peek() else {
            return Err("arithmetic: unexpected end of expression".to_string());
        };

        if b == b'(' {
            self.pos += 1;
            self.enter_depth()?;
            let res = self.parse_comma(eval);
            self.leave_depth();
            let val = res?;
            self.skip_ws();
            if self.peek() != Some(b')') {
                return Err("arithmetic: missing ')'".to_string());
            }
            self.pos += 1;
            return Ok(val);
        }

        if b.is_ascii_digit() {
            return self.parse_number_literal();
        }

        if b == b'$' {
            self.pos += 1;
            let start = self.pos;
            if start < self.bytes.len()
                && (self.bytes[start].is_ascii_alphabetic() || self.bytes[start] == b'_')
            {
                let mut end = start + 1;
                while end < self.bytes.len()
                    && (self.bytes[end].is_ascii_alphanumeric() || self.bytes[end] == b'_')
                {
                    end += 1;
                }
                self.pos = end;
                let ident = String::from_utf8_lossy(&self.bytes[start..end]).into_owned();
                if !eval {
                    return Ok(0);
                }
                return self.lookup_var_val(&ident);
            }
            return Err(format!(
                "arithmetic: invalid variable reference near '{}'",
                self.remaining_str()
            ));
        }

        if let Some(ident) = self.try_read_ident() {
            if !eval {
                return Ok(0);
            }
            return self.lookup_var_val(&ident);
        }

        Err(format!(
            "arithmetic: unexpected token '{}'",
            self.remaining_str()
        ))
    }

    fn parse_number_literal(&mut self) -> Result<i64, String> {
        let start = self.pos;
        if self.starts_with(b"0x") || self.starts_with(b"0X") {
            self.pos += 2;
            let hex_start = self.pos;
            while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_hexdigit() {
                self.pos += 1;
            }
            if self.pos == hex_start {
                return Err("arithmetic: invalid hex literal".to_string());
            }
            let s = std::str::from_utf8(&self.bytes[hex_start..self.pos])
                .map_err(|_| "arithmetic: invalid UTF-8 in literal".to_string())?;
            let u = u64::from_str_radix(s, 16)
                .map_err(|_| format!("arithmetic: integer literal overflow: '0x{s}'"))?;
            return Ok(u as i64);
        }

        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_alphanumeric() {
            self.pos += 1;
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "arithmetic: invalid UTF-8 in literal".to_string())?;

        if s.starts_with('0') && s.len() > 1 {
            if !s.bytes().all(|c| (b'0'..=b'7').contains(&c)) {
                return Err(format!("arithmetic: invalid octal literal '{s}'"));
            }
            let u = u64::from_str_radix(s, 8)
                .map_err(|_| format!("arithmetic: integer literal overflow: '{s}'"))?;
            return Ok(u as i64);
        }

        if let Ok(v) = s.parse::<i64>() {
            Ok(v)
        } else if let Ok(u) = s.parse::<u64>() {
            Ok(u as i64)
        } else {
            Err(format!("arithmetic: invalid integer literal '{s}'"))
        }
    }

    fn lookup_var_val(&mut self, name: &str) -> Result<i64, String> {
        let raw = match self.env.get(name) {
            Some(v) => v.trim().to_string(),
            None => return Ok(0),
        };
        if raw.is_empty() {
            return Ok(0);
        }
        if self.depth >= MAX_ARITH_DEPTH {
            return Err(format!(
                "arithmetic: recursion depth exceeded (max {MAX_ARITH_DEPTH})"
            ));
        }
        eval_arith_at_depth(&raw, self.env, self.depth + 1)
    }
}

fn wrapping_pow(mut base: i64, mut exp: u64) -> i64 {
    let mut acc: i64 = 1;
    while exp > 0 {
        if exp & 1 == 1 {
            acc = acc.wrapping_mul(base);
        }
        exp >>= 1;
        if exp > 0 {
            base = base.wrapping_mul(base);
        }
    }
    acc
}

fn safe_shl(lhs: i64, rhs: i64) -> Result<i64, String> {
    if !(0..64).contains(&rhs) {
        return Err(format!(
            "arithmetic: shift count {rhs} out of range (must be 0..63)"
        ));
    }
    Ok(lhs.wrapping_shl(rhs as u32))
}

fn safe_shr(lhs: i64, rhs: i64) -> Result<i64, String> {
    if !(0..64).contains(&rhs) {
        return Err(format!(
            "arithmetic: shift count {rhs} out of range (must be 0..63)"
        ));
    }
    Ok(lhs.wrapping_shr(rhs as u32))
}

fn eval_arith_at_depth(
    expr: &str,
    env: &mut BTreeMap<String, String>,
    depth: usize,
) -> Result<i64, String> {
    if depth > MAX_ARITH_DEPTH {
        return Err(format!(
            "arithmetic: recursion depth exceeded (max {MAX_ARITH_DEPTH})"
        ));
    }
    let trimmed = expr.trim();
    if trimmed.is_empty() {
        return Ok(0);
    }
    let mut parser = ArithParser::new(trimmed, env, depth);
    let val = parser.parse_comma(true)?;
    parser.skip_ws();
    if parser.pos < parser.bytes.len() {
        return Err(format!(
            "arithmetic: unexpected trailing token '{}'",
            parser.remaining_str()
        ));
    }
    Ok(val)
}

/// Evaluates a POSIX 64-bit integer arithmetic expression, updating any assigned variables in `env`.
pub fn eval_arith(expr: &str, env: &mut BTreeMap<String, String>) -> Result<i64, String> {
    eval_arith_at_depth(expr, env, 0)
}
