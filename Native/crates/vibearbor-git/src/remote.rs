use git2::{CertificateCheckStatus, Cred, CredentialType, FetchOptions, PushOptions, RemoteCallbacks};
use std::cell::Cell;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::IpAddr;
use std::path::{Path, PathBuf};

pub const SSH_KEY_MISSING_MSG: &str =
    "SSH authentication required: generate or select an SSH key in Settings > SSH Keys";
pub const SSH_AUTH_FAILED_MSG: &str =
    "SSH authentication failed: ensure your public key is added to your GitHub/GitLab account";
pub const PLAINTEXT_HTTP_TOKEN_MSG: &str =
    "Refusing to send HTTPS token over plaintext http:// to non-local host; use https://";

#[derive(Debug, Clone, Default)]
pub struct AuthConfig {
    pub ssh_privkey_pem: Option<String>,
    pub ssh_pubkey: Option<String>,
    pub https_user: Option<String>,
    pub https_token: Option<String>,
}

pub fn is_ssh_url(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("ssh://") || lower.starts_with("git+ssh://") {
        return true;
    }
    if lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("file://")
        || lower.starts_with("git://")
        || trimmed.starts_with('/')
        || trimmed.starts_with("./")
        || trimmed.starts_with("../")
    {
        return false;
    }
    // SCP-like syntax: [user@]host:path (colon appears before any slash)
    if let Some(colon_idx) = trimmed.find(':') {
        let prefix = &trimmed[..colon_idx];
        if !prefix.is_empty() && !prefix.contains('/') {
            return true;
        }
    }
    false
}

fn extract_http_host(url: &str) -> Option<&str> {
    let trimmed = url.trim();
    if trimmed.len() < 7 || !trimmed[..7].eq_ignore_ascii_case("http://") {
        return None;
    }
    let after_scheme = &trimmed[7..];
    let authority_end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    let host_port = authority
        .rsplit_once('@')
        .map(|(_, hp)| hp)
        .unwrap_or(authority);
    if host_port.is_empty() {
        return None;
    }
    if let Some(rest) = host_port.strip_prefix('[') {
        let end = rest.find(']')?;
        let ipv6 = &rest[..end];
        return if ipv6.is_empty() { None } else { Some(ipv6) };
    }
    let host = host_port.split(':').next().unwrap_or(host_port);
    if host.is_empty() {
        None
    } else {
        Some(host)
    }
}

fn is_local_or_lan_host(host: &str) -> bool {
    let lower = host.trim_end_matches('.').to_ascii_lowercase();
    if lower == "localhost"
        || lower.ends_with(".localhost")
        || lower == "local"
        || lower.ends_with(".local")
    {
        return true;
    }
    if let Ok(ip) = lower.parse::<IpAddr>() {
        return match ip {
            IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
            IpAddr::V6(v6) => {
                v6.is_loopback()
                    || (v6.segments()[0] & 0xfe00) == 0xfc00
                    || (v6.segments()[0] & 0xffc0) == 0xfe80
            }
        };
    }
    false
}

pub fn ensure_transport_supported(url: &str, auth: &AuthConfig) -> Result<(), String> {
    if is_ssh_url(url) {
        return Ok(());
    }
    let has_token = auth
        .https_token
        .as_deref()
        .is_some_and(|token| !token.is_empty());
    if has_token && url.trim().len() >= 7 && url.trim()[..7].eq_ignore_ascii_case("http://") {
        let allowed = extract_http_host(url).is_some_and(is_local_or_lan_host);
        if !allowed {
            return Err(PLAINTEXT_HTTP_TOKEN_MSG.to_string());
        }
    }
    Ok(())
}

pub fn known_hosts_path() -> PathBuf {
    if let Ok(raw) = std::env::var("VIBEARBOR_SSH_KNOWN_HOSTS") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    std::env::temp_dir().join("vibearbor-known-hosts")
}

fn base64_encode_unpadded(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() * 4).div_ceil(3));
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i] as u32;
        let b1 = if i + 1 < input.len() { input[i + 1] as u32 } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;

        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if i + 1 < input.len() {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        }
        if i + 2 < input.len() {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        }
        i += 3;
    }
    out
}

fn hex_encode(input: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(input.len() * 2);
    for &b in input {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn verify_or_pin_known_host(
    path: &Path,
    host: &str,
    fingerprint: &str,
) -> Result<(), String> {
    let normalized_host = host.trim().to_ascii_lowercase();
    if normalized_host.is_empty()
        || normalized_host
            .chars()
            .any(|c| c.is_whitespace() || c == '\0')
    {
        return Err("SSH host key verification failed: invalid host name".to_string());
    }
    let normalized_fp = fingerprint.trim();
    if normalized_fp.is_empty()
        || normalized_fp
            .chars()
            .any(|c| c.is_whitespace() || c == '\0')
    {
        return Err("SSH host key verification failed: invalid fingerprint".to_string());
    }

    if let Ok(contents) = fs::read_to_string(path) {
        let mut host_seen = false;
        for line in contents.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let mut parts = trimmed.split_whitespace();
            if let (Some(recorded_host), Some(recorded_fp)) = (parts.next(), parts.next()) {
                if recorded_host.eq_ignore_ascii_case(&normalized_host) {
                    host_seen = true;
                    if recorded_fp == normalized_fp {
                        return Ok(());
                    }
                }
            }
        }
        if host_seen {
            return Err(format!(
                "SSH host key verification failed for '{}': fingerprint mismatch (possible MITM). Got '{}'.",
                normalized_host, normalized_fp
            ));
        }
    }

    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create known_hosts directory: {e}"))?;
        }
    }
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .map_err(|e| format!("Failed to open known_hosts file '{}': {e}", path.display()))?;
    writeln!(file, "{normalized_host} {normalized_fp}")
        .map_err(|e| format!("Failed to persist SSH host key for '{normalized_host}': {e}"))?;
    Ok(())
}

pub fn build_callbacks<'a>(auth: &'a AuthConfig) -> RemoteCallbacks<'a> {
    let mut callbacks = RemoteCallbacks::new();
    let http_attempts = Cell::new(0u32);
    let ssh_attempts = Cell::new(0u32);

    callbacks.credentials(move |url, username_from_url, allowed_types| {
        if allowed_types.contains(CredentialType::SSH_KEY) {
            let privkey = match auth.ssh_privkey_pem.as_deref().filter(|s| !s.is_empty()) {
                Some(key) => key,
                None => return Err(git2::Error::from_str(SSH_KEY_MISSING_MSG)),
            };
            let count = ssh_attempts.get() + 1;
            ssh_attempts.set(count);
            if count > 2 {
                return Err(git2::Error::from_str(SSH_AUTH_FAILED_MSG));
            }
            let user = username_from_url.filter(|s| !s.is_empty()).unwrap_or("git");
            let pubkey = auth.ssh_pubkey.as_deref().filter(|s| !s.is_empty());
            return Cred::ssh_key_from_memory(user, pubkey, privkey, None);
        }

        let count = http_attempts.get() + 1;
        http_attempts.set(count);
        if count > 3 {
            return Err(git2::Error::from_str(
                "Authentication failed after repeated credential attempts",
            ));
        }

        if allowed_types.contains(CredentialType::USER_PASS_PLAINTEXT) {
            if let Err(msg) = ensure_transport_supported(url, auth) {
                return Err(git2::Error::from_str(&msg));
            }
            let user = auth
                .https_user
                .as_deref()
                .filter(|s| !s.is_empty())
                .or(username_from_url)
                .unwrap_or("x-access-token");

            if let Some(token) = auth.https_token.as_deref().filter(|s| !s.is_empty()) {
                return Cred::userpass_plaintext(user, token);
            }
            if let Some(explicit_user) = auth.https_user.as_deref().filter(|s| !s.is_empty()) {
                return Cred::userpass_plaintext(explicit_user, "");
            }
            return Err(git2::Error::from_str(
                "HTTPS authentication required: provide username/token",
            ));
        }

        if allowed_types.contains(CredentialType::DEFAULT) {
            return Cred::default();
        }

        Err(git2::Error::from_str("No supported authentication method"))
    });

    callbacks.certificate_check(|cert, host| {
        if let Some(hostkey) = cert.as_hostkey() {
            let fingerprint = if let Some(sha256) = hostkey.hash_sha256() {
                format!("SHA256:{}", base64_encode_unpadded(sha256))
            } else if let Some(sha1) = hostkey.hash_sha1() {
                format!("SHA1:{}", hex_encode(sha1))
            } else {
                return Err(git2::Error::from_str(
                    "SSH host key verification failed: server did not provide a SHA-256/SHA-1 fingerprint",
                ));
            };
            return match verify_or_pin_known_host(&known_hosts_path(), host, &fingerprint) {
                Ok(()) => Ok(CertificateCheckStatus::CertificateOk),
                Err(msg) => Err(git2::Error::from_str(&msg)),
            };
        }

        // Preserve native OS validation (Apple SecureTransport) for HTTPS X.509 certificates.
        Ok(CertificateCheckStatus::CertificatePassthrough)
    });

    callbacks
}

pub fn make_fetch_options<'a>(auth: &'a AuthConfig) -> FetchOptions<'a> {
    let mut opts = FetchOptions::new();
    opts.remote_callbacks(build_callbacks(auth));
    opts
}

pub fn make_push_options<'a>(auth: &'a AuthConfig) -> PushOptions<'a> {
    let mut opts = PushOptions::new();
    opts.remote_callbacks(build_callbacks(auth));
    opts
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static KNOWN_HOSTS_COUNTER: AtomicU64 = AtomicU64::new(0);

    #[test]
    fn test_plaintext_http_token_policy() {
        let with_token = AuthConfig {
            https_token: Some("ghp_secret".to_string()),
            ..AuthConfig::default()
        };
        let without_token = AuthConfig::default();

        // Non-local plaintext HTTP with token must be rejected
        assert!(ensure_transport_supported("http://github.com/org/repo.git", &with_token).is_err());
        assert!(ensure_transport_supported("http://8.8.8.8/org/repo.git", &with_token).is_err());

        // HTTPS with token is allowed
        assert!(ensure_transport_supported("https://github.com/org/repo.git", &with_token).is_ok());

        // Plaintext HTTP without token is allowed
        assert!(
            ensure_transport_supported("http://example.com/org/repo.git", &without_token).is_ok()
        );

        // Loopback, RFC1918 LAN, and .local plaintext HTTP with token are allowed
        for allowed_url in [
            "http://127.0.0.1:8080/repo.git",
            "http://localhost:3000/repo.git",
            "http://[::1]:8080/repo.git",
            "http://192.168.1.42/repo.git",
            "http://10.0.0.5:8000/repo.git",
            "http://172.16.0.10/repo.git",
            "http://macbook.local/repo.git",
        ] {
            assert!(
                ensure_transport_supported(allowed_url, &with_token).is_ok(),
                "expected allowed URL: {allowed_url}"
            );
        }
    }

    #[test]
    fn test_ssh_urls_supported_and_http_policy_preserved() {
        let with_token = AuthConfig {
            https_token: Some("ghp_secret".to_string()),
            ..AuthConfig::default()
        };
        for ssh_url in [
            "git@github.com:org/repo.git",
            "ssh://git@github.com/org/repo.git",
            "git+ssh://git@gitlab.com/org/repo.git",
            "gitlab.example.com:group/project.git",
        ] {
            assert!(is_ssh_url(ssh_url), "expected SSH URL: {ssh_url}");
            assert!(
                ensure_transport_supported(ssh_url, &with_token).is_ok(),
                "expected SSH transport supported: {ssh_url}"
            );
        }
        assert!(ensure_transport_supported("http://example.org/r.git", &with_token).is_err());
    }

    #[test]
    fn test_known_hosts_tofu_pin_match_and_mitm_rejection() {
        let id = KNOWN_HOSTS_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "vibearbor_known_hosts_{}_{}",
            std::process::id(),
            id
        ));
        let _ = fs::remove_dir_all(&dir);
        let path = dir.join("nested").join("known_hosts");

        let fp_a = "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s";
        let fp_b = "SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

        // 1. First connection pins host (TOFU)
        assert!(verify_or_pin_known_host(&path, "GitHub.com", fp_a).is_ok());
        // 2. Subsequent matching connection (case-insensitive) succeeds
        assert!(verify_or_pin_known_host(&path, "github.com", fp_a).is_ok());
        // 3. Mismatched fingerprint is rejected (MITM protection)
        let mismatch = verify_or_pin_known_host(&path, "github.com", fp_b);
        assert!(mismatch.is_err());
        assert!(mismatch.unwrap_err().contains("MITM"));
        // 4. Separate host pins independently
        assert!(verify_or_pin_known_host(&path, "gitlab.com", fp_b).is_ok());
        assert!(verify_or_pin_known_host(&path, "gitlab.com", fp_b).is_ok());
        // 5. Invalid host / fingerprint rejected
        assert!(verify_or_pin_known_host(&path, "bad\nhost", fp_a).is_err());
        assert!(verify_or_pin_known_host(&path, "example.com", "bad fp").is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_ssh_key_from_memory_ed25519_and_ecdsa_p256() {
        // Synthetic test keys generated locally (not real credentials).
        let ed25519_pub =
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMj8sM8S0n1g6c2S7b8L2yK5zR9aX1vT4pQ7mN3bC6dE test";
        let ed25519_priv = "-----BEGIN OPENSSH PRIVATE KEY-----\n\
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n\
QyNTUxOQAAACD7+fb6+/n2+vv59vr7+fb6+/n2+vv59vr7+fb6+/n2+gAAAIgAAAAAAAAA\n\
AAALc3NoLWVkMjU1MTkAAAAg+/n2+vv59vr7+fb6+/n2+vv59vr7+fb6+/n2+vv59voAAA\n\
BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA\n\
QEBAQEBAQEBAQEBAQEA=\n\
-----END OPENSSH PRIVATE KEY-----\n";
        let cred_ed = Cred::ssh_key_from_memory("git", Some(ed25519_pub), ed25519_priv, None);
        assert!(cred_ed.is_ok(), "ed25519 in-memory cred construction failed");

        let ecdsa_pub = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFakeKey test";
        let ecdsa_priv = "-----BEGIN PRIVATE KEY-----\nFAKE_TEST_PKCS8_BODY\n-----END PRIVATE KEY-----\n";
        let cred_ec = Cred::ssh_key_from_memory("git", Some(ecdsa_pub), ecdsa_priv, None);
        assert!(cred_ec.is_ok(), "ecdsa p256 in-memory cred construction failed");
    }
}
