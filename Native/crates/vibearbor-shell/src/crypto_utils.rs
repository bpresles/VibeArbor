//! Pure-Rust zero-dependency cryptographic & encoding utilities:
//! `sha256sum`, `shasum`, and `base64`.

use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::output::{read_file_bounded, ReadBoundedError, MAX_READ_FILE_BYTES};
use crate::sandbox::SandboxPolicy;

const STREAM_CHUNK_BYTES: usize = 64 * 1024;
const MAX_BASE64_INPUT_BYTES: usize = MAX_READ_FILE_BYTES as usize;

// FIPS 180-4 SHA-256 initial hash values (first 32 bits of fractional parts of square roots of first 8 primes).
const SHA256_H0: [u32; 8] = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

// FIPS 180-4 SHA-256 round constants (first 32 bits of fractional parts of cube roots of first 64 primes).
const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// Streaming FIPS 180-4 SHA-256 hasher.
pub struct Sha256 {
    state: [u32; 8],
    bit_len: u64,
    buffer: [u8; 64],
    buf_len: usize,
}

impl Sha256 {
    pub fn new() -> Self {
        Self {
            state: SHA256_H0,
            bit_len: 0,
            buffer: [0u8; 64],
            buf_len: 0,
        }
    }

    pub fn update(&mut self, data: &[u8]) {
        self.bit_len = self.bit_len.wrapping_add((data.len() as u64).wrapping_mul(8));
        let mut offset = 0usize;

        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buffer[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            offset += take;
            if self.buf_len == 64 {
                let block = self.buffer;
                compress_block(&mut self.state, &block);
                self.buf_len = 0;
            }
        }

        while offset + 64 <= data.len() {
            let block: [u8; 64] = data[offset..offset + 64]
                .try_into()
                .unwrap_or([0u8; 64]);
            compress_block(&mut self.state, &block);
            offset += 64;
        }

        if offset < data.len() {
            let rem = data.len() - offset;
            self.buffer[..rem].copy_from_slice(&data[offset..]);
            self.buf_len = rem;
        }
    }

    pub fn finalize(mut self) -> [u8; 32] {
        let total_bits = self.bit_len;
        self.buffer[self.buf_len] = 0x80;
        self.buf_len += 1;

        if self.buf_len > 56 {
            for b in &mut self.buffer[self.buf_len..64] {
                *b = 0;
            }
            let block = self.buffer;
            compress_block(&mut self.state, &block);
            self.buf_len = 0;
        }

        for b in &mut self.buffer[self.buf_len..56] {
            *b = 0;
        }
        self.buffer[56..64].copy_from_slice(&total_bits.to_be_bytes());
        let block = self.buffer;
        compress_block(&mut self.state, &block);

        let mut digest = [0u8; 32];
        for (i, word) in self.state.iter().enumerate() {
            digest[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
        }
        digest
    }
}

fn compress_block(state: &mut [u32; 8], block: &[u8; 64]) {
    let mut w = [0u32; 64];
    for (i, chunk) in block.chunks_exact(4).enumerate() {
        w[i] = u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
    }
    for i in 16..64 {
        let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
        let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16]
            .wrapping_add(s0)
            .wrapping_add(w[i - 7])
            .wrapping_add(s1);
    }

    let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
    for i in 0..64 {
        let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
        let ch = (e & f) ^ ((!e) & g);
        let temp1 = h
            .wrapping_add(s1)
            .wrapping_add(ch)
            .wrapping_add(SHA256_K[i])
            .wrapping_add(w[i]);
        let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
        let maj = (a & b) ^ (a & c) ^ (b & c);
        let temp2 = s0.wrapping_add(maj);

        h = g;
        g = f;
        f = e;
        e = d.wrapping_add(temp1);
        d = c;
        c = b;
        b = a;
        a = temp1.wrapping_add(temp2);
    }

    state[0] = state[0].wrapping_add(a);
    state[1] = state[1].wrapping_add(b);
    state[2] = state[2].wrapping_add(c);
    state[3] = state[3].wrapping_add(d);
    state[4] = state[4].wrapping_add(e);
    state[5] = state[5].wrapping_add(f);
    state[6] = state[6].wrapping_add(g);
    state[7] = state[7].wrapping_add(h);
}

pub fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    bytes_to_hex(&hasher.finalize())
}

fn bytes_to_hex(bytes: &[u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn hash_file_streaming(
    path: &Path,
    interrupt_flag: &AtomicBool,
) -> Result<Result<String, String>, ()> {
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(err) => return Ok(Err(err.to_string())),
    };
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; STREAM_CHUNK_BYTES];
    loop {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(());
        }
        match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => hasher.update(&buf[..n]),
            Err(err) => return Ok(Err(err.to_string())),
        }
    }
    Ok(Ok(bytes_to_hex(&hasher.finalize())))
}

pub fn run_sha256sum(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    run_sha_common("sha256sum", false, args, stdin, cwd, sandbox, interrupt_flag)
}

pub fn run_shasum(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    run_sha_common("shasum", true, args, stdin, cwd, sandbox, interrupt_flag)
}

fn run_sha_common(
    prog: &str,
    allow_alg_flag: bool,
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut check_mode = false;
    let mut quiet = false;
    let mut status_only = false;
    let mut files = Vec::new();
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
            if arg == "--check" {
                check_mode = true;
            } else if arg == "--quiet" {
                quiet = true;
            } else if arg == "--status" {
                status_only = true;
            } else if arg == "--binary" || arg == "--text" {
                // accepted no-op
            } else if allow_alg_flag && arg == "--algorithm" {
                i += 1;
                let Some(alg) = args.get(i) else {
                    return (2, String::new(), format!("{prog}: --algorithm requires an argument\n"));
                };
                if alg != "256" {
                    return (
                        2,
                        String::new(),
                        format!("{prog}: unsupported algorithm '{alg}' (supported: 256)\n"),
                    );
                }
            } else if allow_alg_flag && arg.starts_with("--algorithm=") {
                let alg = &arg["--algorithm=".len()..];
                if alg != "256" {
                    return (
                        2,
                        String::new(),
                        format!("{prog}: unsupported algorithm '{alg}' (supported: 256)\n"),
                    );
                }
            } else {
                return (2, String::new(), format!("{prog}: unknown option '{arg}'\n"));
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0usize;
            while j < chars.len() {
                match chars[j] {
                    'c' => check_mode = true,
                    'q' => quiet = true,
                    's' => status_only = true,
                    'b' | 't' => {}
                    'a' if allow_alg_flag => {
                        let rest: String = chars[j + 1..].iter().collect();
                        let alg = if !rest.is_empty() {
                            rest
                        } else {
                            i += 1;
                            let Some(next) = args.get(i) else {
                                return (
                                    2,
                                    String::new(),
                                    format!("{prog}: -a requires an algorithm argument\n"),
                                );
                            };
                            next.clone()
                        };
                        if alg != "256" {
                            return (
                                2,
                                String::new(),
                                format!("{prog}: unsupported algorithm '{alg}' (supported: 256)\n"),
                            );
                        }
                        break;
                    }
                    other => {
                        return (
                            2,
                            String::new(),
                            format!("{prog}: unknown option '-{other}'\n"),
                        );
                    }
                }
                j += 1;
            }
            i += 1;
            continue;
        }
        files.push(arg.clone());
        i += 1;
    }

    if files.is_empty() {
        files.push("-".to_string());
    }

    if check_mode {
        return run_sha_check(
            prog,
            &files,
            stdin,
            cwd,
            sandbox,
            interrupt_flag,
            quiet,
            status_only,
        );
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;

    for raw in &files {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        if raw == "-" {
            let hex = sha256_hex(stdin.as_bytes());
            out.push_str(&format!("{hex}  -\n"));
            continue;
        }
        let resolved = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(e) => {
                err.push_str(&format!("{prog}: {e}\n"));
                exit_code = 1;
                continue;
            }
        };
        if resolved.is_dir() {
            err.push_str(&format!("{prog}: {raw}: Is a directory\n"));
            exit_code = 1;
            continue;
        }
        match hash_file_streaming(&resolved, interrupt_flag) {
            Err(()) => return (130, out, "Interrupted\n".to_string()),
            Ok(Err(e)) => {
                err.push_str(&format!("{prog}: {raw}: {e}\n"));
                exit_code = 1;
            }
            Ok(Ok(hex)) => {
                out.push_str(&format!("{hex}  {raw}\n"));
            }
        }
    }

    (exit_code, out, err)
}

#[allow(clippy::too_many_arguments)]
fn run_sha_check(
    prog: &str,
    files: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    quiet: bool,
    status_only: bool,
) -> (i32, String, String) {
    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;
    let mut failed_count = 0usize;
    let mut malformed_count = 0usize;
    let mut checked_any = false;

    for list_arg in files {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let content = if list_arg == "-" {
            if stdin.len() > MAX_BASE64_INPUT_BYTES {
                err.push_str(&format!(
                    "{prog}: -: input exceeds maximum size ({MAX_BASE64_INPUT_BYTES} bytes)\n"
                ));
                exit_code = 1;
                continue;
            }
            stdin.to_string()
        } else {
            let resolved = match sandbox.resolve_path(cwd, list_arg) {
                Ok(p) => p,
                Err(e) => {
                    err.push_str(&format!("{prog}: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            let meta = match fs::metadata(&resolved) {
                Ok(m) => m,
                Err(e) => {
                    err.push_str(&format!("{prog}: {list_arg}: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            if meta.len() > MAX_BASE64_INPUT_BYTES as u64 {
                err.push_str(&format!(
                    "{prog}: {list_arg}: input exceeds maximum size ({MAX_BASE64_INPUT_BYTES} bytes)\n"
                ));
                exit_code = 1;
                continue;
            }
            let file = match File::open(&resolved) {
                Ok(f) => f,
                Err(e) => {
                    err.push_str(&format!("{prog}: {list_arg}: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            let mut buf = Vec::new();
            if let Err(e) = file
                .take((MAX_BASE64_INPUT_BYTES + 1) as u64)
                .read_to_end(&mut buf)
            {
                err.push_str(&format!("{prog}: {list_arg}: {e}\n"));
                exit_code = 1;
                continue;
            }
            if buf.len() > MAX_BASE64_INPUT_BYTES {
                err.push_str(&format!(
                    "{prog}: {list_arg}: input exceeds maximum size ({MAX_BASE64_INPUT_BYTES} bytes)\n"
                ));
                exit_code = 1;
                continue;
            }
            match String::from_utf8(buf) {
                Ok(c) => c,
                Err(e) => {
                    err.push_str(&format!("{prog}: {list_arg}: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            }
        };

        for raw_line in content.lines() {
            if interrupt_flag.load(Ordering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let line = raw_line.trim_end_matches('\r');
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let Some((expected_hex, target_name)) = parse_checksum_line(line) else {
                malformed_count += 1;
                exit_code = 1;
                continue;
            };
            checked_any = true;

            let actual_res = if target_name == "-" {
                Ok(sha256_hex(stdin.as_bytes()))
            } else {
                match sandbox.resolve_path(cwd, target_name) {
                    Ok(p) => match hash_file_streaming(&p, interrupt_flag) {
                        Err(()) => return (130, out, "Interrupted\n".to_string()),
                        Ok(res) => res,
                    },
                    Err(e) => Err(e),
                }
            };

            match actual_res {
                Ok(actual_hex) => {
                    if actual_hex.eq_ignore_ascii_case(expected_hex) {
                        if !quiet && !status_only {
                            out.push_str(&format!("{target_name}: OK\n"));
                        }
                    } else {
                        failed_count += 1;
                        exit_code = 1;
                        if !status_only {
                            out.push_str(&format!("{target_name}: FAILED\n"));
                        }
                    }
                }
                Err(e) => {
                    failed_count += 1;
                    exit_code = 1;
                    if !status_only {
                        err.push_str(&format!("{prog}: {target_name}: {e}\n"));
                        out.push_str(&format!("{target_name}: FAILED open or read\n"));
                    }
                }
            }
        }
    }

    if !checked_any {
        if !status_only {
            err.push_str(&format!("{prog}: no properly formatted SHA256 checksum lines found\n"));
        }
        exit_code = 1;
    } else if !status_only {
        if failed_count > 0 {
            err.push_str(&format!(
                "{prog}: WARNING: {failed_count} computed checksum(s) did NOT match\n"
            ));
        }
        if malformed_count > 0 {
            err.push_str(&format!(
                "{prog}: WARNING: {malformed_count} line(s) are improperly formatted\n"
            ));
        }
    }

    (exit_code, out, err)
}

fn parse_checksum_line(line: &str) -> Option<(&str, &str)> {
    // Standard format: `<64 hex chars>  <filename>` or `<64 hex chars> *<filename>`
    if line.len() < 67 {
        return None;
    }
    let bytes = line.as_bytes();
    let hex_part = &line[..64];
    if !hex_part.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    if bytes[64] != b' ' || (bytes[65] != b' ' && bytes[65] != b'*') {
        return None;
    }
    let filename = &line[66..];
    if filename.is_empty() {
        return None;
    }
    Some((hex_part, filename))
}

const B64_ALPHA: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Pure-Rust RFC 4648 base64 encoder with optional line wrap (`wrap == 0` disables wrapping).
pub fn base64_encode(input: &[u8], wrap: usize) -> String {
    if input.is_empty() {
        return String::new();
    }
    let encoded_len = input.len().div_ceil(3) * 4;
    let mut raw = String::with_capacity(encoded_len);

    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;

        raw.push(B64_ALPHA[((triple >> 18) & 0x3f) as usize] as char);
        raw.push(B64_ALPHA[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            raw.push(B64_ALPHA[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            raw.push('=');
        }
        if chunk.len() > 2 {
            raw.push(B64_ALPHA[(triple & 0x3f) as usize] as char);
        } else {
            raw.push('=');
        }
    }

    if wrap == 0 {
        raw.push('\n');
        return raw;
    }

    let mut out = String::with_capacity(raw.len() + raw.len() / wrap + 2);
    for (idx, chunk) in raw.as_bytes().chunks(wrap).enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        // raw consists strictly of ASCII characters.
        if let Ok(s) = std::str::from_utf8(chunk) {
            out.push_str(s);
        }
    }
    out.push('\n');
    out
}

fn b64_val(b: u8) -> Option<u8> {
    match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

/// Pure-Rust RFC 4648 base64 decoder. Ignores `\r` and `\n` (and optionally non-alphabet bytes).
pub fn base64_decode(input: &str, ignore_garbage: bool) -> Result<Vec<u8>, String> {
    let mut cleaned = Vec::with_capacity(input.len());
    for b in input.bytes() {
        if b == b'\n' || b == b'\r' {
            continue;
        }
        if b == b'=' || b64_val(b).is_some() {
            cleaned.push(b);
        } else if !ignore_garbage {
            return Err("invalid input".to_string());
        }
    }

    if cleaned.is_empty() {
        return Ok(Vec::new());
    }
    if cleaned.len() % 4 != 0 {
        return Err("invalid input".to_string());
    }

    let mut out = Vec::with_capacity((cleaned.len() / 4) * 3);
    let num_groups = cleaned.len() / 4;
    for (g_idx, group) in cleaned.chunks_exact(4).enumerate() {
        let is_last = g_idx + 1 == num_groups;
        let v0 = b64_val(group[0]).ok_or_else(|| "invalid input".to_string())?;
        let v1 = b64_val(group[1]).ok_or_else(|| "invalid input".to_string())?;

        match (group[2], group[3]) {
            (b'=', b'=') => {
                if !is_last {
                    return Err("invalid input".to_string());
                }
                let triple = ((v0 as u32) << 18) | ((v1 as u32) << 12);
                out.push((triple >> 16) as u8);
            }
            (c2, b'=') => {
                if !is_last {
                    return Err("invalid input".to_string());
                }
                let v2 = b64_val(c2).ok_or_else(|| "invalid input".to_string())?;
                let triple = ((v0 as u32) << 18) | ((v1 as u32) << 12) | ((v2 as u32) << 6);
                out.push((triple >> 16) as u8);
                out.push(((triple >> 8) & 0xff) as u8);
            }
            (b'=', _) => {
                return Err("invalid input".to_string());
            }
            (c2, c3) => {
                let v2 = b64_val(c2).ok_or_else(|| "invalid input".to_string())?;
                let v3 = b64_val(c3).ok_or_else(|| "invalid input".to_string())?;
                let triple = ((v0 as u32) << 18)
                    | ((v1 as u32) << 12)
                    | ((v2 as u32) << 6)
                    | (v3 as u32);
                out.push((triple >> 16) as u8);
                out.push(((triple >> 8) & 0xff) as u8);
                out.push((triple & 0xff) as u8);
            }
        }
    }

    Ok(out)
}

pub fn run_base64(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut decode = false;
    let mut ignore_garbage = false;
    let mut wrap: usize = 76;
    let mut file_arg: Option<String> = None;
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
            if arg == "--decode" {
                decode = true;
            } else if arg == "--ignore-garbage" {
                ignore_garbage = true;
            } else if arg == "--wrap" {
                i += 1;
                let Some(val) = args.get(i) else {
                    return (
                        2,
                        String::new(),
                        "base64: --wrap requires a numeric argument\n".to_string(),
                    );
                };
                match val.parse::<usize>() {
                    Ok(w) => wrap = w,
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("base64: invalid wrap size '{val}'\n"),
                        );
                    }
                }
            } else if let Some(val) = arg.strip_prefix("--wrap=") {
                match val.parse::<usize>() {
                    Ok(w) => wrap = w,
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("base64: invalid wrap size '{val}'\n"),
                        );
                    }
                }
            } else {
                return (2, String::new(), format!("base64: unknown option '{arg}'\n"));
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0usize;
            while j < chars.len() {
                match chars[j] {
                    'd' | 'D' => decode = true,
                    'i' => ignore_garbage = true,
                    'w' => {
                        let rest: String = chars[j + 1..].iter().collect();
                        let val = if !rest.is_empty() {
                            rest
                        } else {
                            i += 1;
                            let Some(next) = args.get(i) else {
                                return (
                                    2,
                                    String::new(),
                                    "base64: -w requires a numeric argument\n".to_string(),
                                );
                            };
                            next.clone()
                        };
                        match val.parse::<usize>() {
                            Ok(w) => wrap = w,
                            Err(_) => {
                                return (
                                    2,
                                    String::new(),
                                    format!("base64: invalid wrap size '{val}'\n"),
                                );
                            }
                        }
                        break;
                    }
                    other => {
                        return (
                            2,
                            String::new(),
                            format!("base64: unknown option '-{other}'\n"),
                        );
                    }
                }
                j += 1;
            }
            i += 1;
            continue;
        }
        if file_arg.is_some() {
            return (
                2,
                String::new(),
                format!("base64: extra operand '{arg}'\n"),
            );
        }
        file_arg = Some(arg.clone());
        i += 1;
    }

    if interrupt_flag.load(Ordering::SeqCst) {
        return (130, String::new(), "Interrupted\n".to_string());
    }

    let bytes: Vec<u8> = match file_arg.as_deref() {
        None | Some("-") => {
            if stdin.len() > MAX_BASE64_INPUT_BYTES {
                return (
                    1,
                    String::new(),
                    format!("base64: input exceeds maximum size ({MAX_BASE64_INPUT_BYTES} bytes)\n"),
                );
            }
            stdin.as_bytes().to_vec()
        }
        Some(raw) => {
            let resolved = match sandbox.resolve_path(cwd, raw) {
                Ok(p) => p,
                Err(e) => return (1, String::new(), format!("base64: {e}\n")),
            };
            match read_file_bounded(&resolved, MAX_READ_FILE_BYTES) {
                Ok(b) => b,
                Err(ReadBoundedError::IsDirectory) => {
                    return (1, String::new(), format!("base64: {raw}: Is a directory\n"));
                }
                Err(ReadBoundedError::TooLarge(_)) => {
                    return (
                        1,
                        String::new(),
                        format!(
                            "base64: {raw}: input exceeds maximum size ({MAX_BASE64_INPUT_BYTES} bytes)\n"
                        ),
                    );
                }
                Err(ReadBoundedError::Io(e)) => {
                    return (1, String::new(), format!("base64: {raw}: {e}\n"));
                }
            }
        }
    };

    if interrupt_flag.load(Ordering::SeqCst) {
        return (130, String::new(), "Interrupted\n".to_string());
    }

    if decode {
        let text = match std::str::from_utf8(&bytes) {
            Ok(s) => s,
            Err(_) => return (1, String::new(), "base64: invalid input\n".to_string()),
        };
        match base64_decode(text, ignore_garbage) {
            Ok(decoded) => (0, String::from_utf8_lossy(&decoded).into_owned(), String::new()),
            Err(e) => (1, String::new(), format!("base64: {e}\n")),
        }
    } else {
        (0, base64_encode(&bytes, wrap), String::new())
    }
}
