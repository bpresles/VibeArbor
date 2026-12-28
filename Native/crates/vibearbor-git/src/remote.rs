use git2::{Cred, CredentialType, FetchOptions, PushOptions, RemoteCallbacks};
use std::cell::Cell;
use std::net::IpAddr;

pub const SSH_UNAVAILABLE_MSG: &str =
    "SSH transport unavailable in this build (use HTTPS + GitHub/GitLab token)";
pub const PLAINTEXT_HTTP_TOKEN_MSG: &str =
    "Refusing to send HTTPS token over plaintext http:// to non-local host; use https://";

#[derive(Debug, Clone, Default)]
pub struct AuthConfig {
    #[allow(dead_code)]
    pub ssh_privkey_pem: Option<String>,
    #[allow(dead_code)]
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
        return Err(SSH_UNAVAILABLE_MSG.to_string());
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

pub fn build_callbacks<'a>(auth: &'a AuthConfig) -> RemoteCallbacks<'a> {
    let mut callbacks = RemoteCallbacks::new();
    let attempts = Cell::new(0u32);

    callbacks.credentials(move |url, username_from_url, allowed_types| {
        let count = attempts.get() + 1;
        attempts.set(count);
        if count > 3 {
            return Err(git2::Error::from_str(
                "Authentication failed after repeated credential attempts",
            ));
        }

        if allowed_types.contains(CredentialType::SSH_KEY) {
            return Err(git2::Error::from_str(SSH_UNAVAILABLE_MSG));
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
}
