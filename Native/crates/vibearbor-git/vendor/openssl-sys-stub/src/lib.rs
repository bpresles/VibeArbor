//! Minimal `openssl-sys` shim for Apple targets (`macOS` / `iOS`) where
//! `libgit2-sys` compiles against Apple `Security.framework` (`GIT_SECURE_TRANSPORT`)
//! and `CommonCrypto` (`GIT_SHA256_COMMON_CRYPTO`), never linking OpenSSL.

pub fn init() {}
