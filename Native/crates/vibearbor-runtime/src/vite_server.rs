//! Pure-Rust Vite-compatible dev server handler with `/@vibearbor/runtime.js`, `/@vite/client`,
//! `/@fs/`, pre-bundled deps serving, `oxc_engine` TSX/SVGR transform + specifier rewriting,
//! 32 MiB LRU transform cache, `ETag`/`304`, CSS/proxy `dynamic_cb` delegation, and SPA fallback.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::ffi::OsStr;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::UNIX_EPOCH;

use oxc_allocator::Allocator;
use oxc_ast::ast::*;
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_resolver::Resolver;
use oxc_span::Span;
use serde::Deserialize;

use crate::dep_bundler::PrebundleMetadata;
use crate::http::{
    is_forbidden_fs_path, is_forbidden_rel_path, DynamicCallbackBridge, HttpRequestData,
    HttpResponseData,
};
use crate::oxc_engine::{get_or_create_resolver, js_str_lossy, source_type_for_filename, transform_module};
use crate::ws::{base64_decode, base64_encode, hmr_broadcast_on_port, sha1};

const MAX_LRU_BYTES: usize = 32 * 1024 * 1024; // 32 MiB

const RUNTIME_JS: &str = r#"if (typeof globalThis.process === "undefined") {
  globalThis.process = { env: { NODE_ENV: "development" } };
} else if (!globalThis.process.env) {
  globalThis.process.env = { NODE_ENV: "development" };
}
if (typeof globalThis.global === "undefined") {
  globalThis.global = globalThis;
}

export var __commonJS = (cb, mod) => function __require() {
  return mod || (0, cb[Object.getOwnPropertyNames(cb)[0]])((mod = { exports: {} }).exports, mod), mod.exports;
};

export function __toESM(mod) {
  if (mod && mod.__esModule) return mod;
  const ns = { __esModule: true, default: mod };
  if (mod && (typeof mod === "object" || typeof mod === "function")) {
    for (const k of Object.keys(mod)) {
      if (k !== "default" && !Object.prototype.hasOwnProperty.call(ns, k)) {
        Object.defineProperty(ns, k, { enumerable: true, get: () => mod[k] });
      }
    }
  }
  return ns;
}

export function __export(target, all) {
  for (const name in all) {
    Object.defineProperty(target, name, { get: all[name], enumerable: true });
  }
}

export function __exportStar(fromMod, toExports) {
  if (!fromMod || (typeof fromMod !== "object" && typeof fromMod !== "function")) return;
  for (const k of Object.keys(fromMod)) {
    if (k !== "default" && k !== "__esModule" && !Object.prototype.hasOwnProperty.call(toExports, k)) {
      Object.defineProperty(toExports, k, { enumerable: true, get: () => fromMod[k] });
    }
  }
}
"#;

fn default_replace_existing() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct DevServerConfig {
    pub mode: String,
    pub port: u16,
    #[serde(alias = "allowLan")]
    pub allow_lan: bool,
    #[serde(alias = "rootDir")]
    pub root_dir: Option<String>,
    #[serde(alias = "publicDir")]
    pub public_dir: String,
    #[serde(alias = "outDir")]
    pub out_dir: String,
    #[serde(alias = "workspaceRoots")]
    pub workspace_roots: Vec<String>,
    #[serde(alias = "proxyRules")]
    pub proxy_rules: Vec<ProxyRuleConfig>,
    pub defines: Option<BTreeMap<String, serde_json::Value>>,
    #[serde(alias = "tsconfigPath")]
    pub tsconfig_path: Option<String>,
    pub watch: Option<bool>,
    #[serde(alias = "watchIntervalMs")]
    pub watch_interval_ms: Option<u64>,
    #[serde(alias = "watcherPaused")]
    pub watcher_paused: bool,
    #[serde(default = "default_replace_existing", rename = "replaceExisting")]
    pub replace_existing: bool,
    #[serde(default, rename = "autoIncrementPort")]
    pub auto_increment_port: bool,
}

impl Default for DevServerConfig {
    fn default() -> Self {
        Self {
            mode: "vite".to_string(),
            port: 0,
            allow_lan: false,
            root_dir: None,
            public_dir: "public".to_string(),
            out_dir: "node_modules/.vibearbor/deps".to_string(),
            workspace_roots: Vec::new(),
            proxy_rules: Vec::new(),
            defines: None,
            tsconfig_path: None,
            watch: None,
            watch_interval_ms: None,
            watcher_paused: false,
            replace_existing: true,
            auto_increment_port: false,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum ProxyRuleConfig {
    Prefix(String),
    Rule { prefix: String },
}

impl ProxyRuleConfig {
    pub fn prefix(&self) -> &str {
        match self {
            ProxyRuleConfig::Prefix(s) => s.as_str(),
            ProxyRuleConfig::Rule { prefix } => prefix.as_str(),
        }
    }
}

// ---------------------------------------------------------------------------
// 32 MiB Bounded LRU Transformed-Module Cache
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct CachedModuleEntry {
    fs_path: PathBuf,
    mtime_ns: u128,
    file_size: u64,
    metadata_hash: Option<String>,
    etag: String,
    content_type: String,
    body: Arc<Vec<u8>>,
}

struct LruModuleCache {
    max_bytes: usize,
    total_bytes: usize,
    entries: HashMap<String, CachedModuleEntry>,
    order: VecDeque<String>,
}

impl LruModuleCache {
    fn new(max_bytes: usize) -> Self {
        Self {
            max_bytes,
            total_bytes: 0,
            entries: HashMap::new(),
            order: VecDeque::new(),
        }
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
        self.total_bytes = 0;
    }

    fn touch(&mut self, key: &str) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.to_string());
    }

    fn remove_key(&mut self, key: &str) {
        if let Some(old) = self.entries.remove(key) {
            self.total_bytes = self.total_bytes.saturating_sub(old.body.len());
        }
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
    }

    fn get(
        &mut self,
        key: &str,
        mtime_ns: u128,
        file_size: u64,
        metadata_hash: Option<&str>,
    ) -> Option<CachedModuleEntry> {
        let hit = self.entries.get(key).cloned();
        match hit {
            Some(entry)
                if entry.mtime_ns == mtime_ns
                    && entry.file_size == file_size
                    && entry.metadata_hash.as_deref() == metadata_hash =>
            {
                self.touch(key);
                Some(entry)
            }
            Some(_) => {
                self.remove_key(key);
                None
            }
            None => None,
        }
    }

    fn insert(&mut self, key: String, entry: CachedModuleEntry) {
        let item_bytes = entry.body.len();
        if item_bytes > self.max_bytes {
            return;
        }
        self.remove_key(&key);
        while self.total_bytes + item_bytes > self.max_bytes {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.body.len());
            }
        }
        self.total_bytes += item_bytes;
        self.order.push_back(key.clone());
        self.entries.insert(key, entry);
    }

    fn invalidate_paths(&mut self, paths: &[PathBuf]) {
        if paths.is_empty() || self.entries.is_empty() {
            return;
        }
        let keys_to_remove: Vec<String> = self
            .entries
            .iter()
            .filter(|(_, v)| paths.iter().any(|p| p == &v.fs_path))
            .map(|(k, _)| k.clone())
            .collect();
        for k in keys_to_remove {
            self.remove_key(&k);
        }
    }
}

static MODULE_LRU: OnceLock<Mutex<LruModuleCache>> = OnceLock::new();

fn module_lru() -> &'static Mutex<LruModuleCache> {
    MODULE_LRU.get_or_init(|| Mutex::new(LruModuleCache::new(MAX_LRU_BYTES)))
}

/// Clears the 32 MiB LRU transformed-module cache.
pub fn evict_caches() {
    let mut cache = module_lru().lock().unwrap_or_else(|e| e.into_inner());
    cache.clear();
}

/// Invalidates cached transformed modules matching any path in `paths`.
pub fn invalidate_paths(paths: &[String], root_dir: Option<&Path>) {
    let mut resolved_targets = Vec::new();
    for raw in paths {
        let p = Path::new(raw);
        let candidate = if p.is_absolute() {
            p.to_path_buf()
        } else if let Some(root) = root_dir {
            root.join(p)
        } else {
            p.to_path_buf()
        };
        resolved_targets.push(fs::canonicalize(&candidate).unwrap_or(candidate));
    }
    let mut cache = module_lru().lock().unwrap_or_else(|e| e.into_inner());
    cache.invalidate_paths(&resolved_targets);
}

// ---------------------------------------------------------------------------
// Active Server State
// ---------------------------------------------------------------------------

struct CachedMetadataState {
    mtime_ns: u128,
    size: u64,
    data: PrebundleMetadata,
}

pub struct ViteServerState {
    pub bound_port: u16,
    pub mode: String,
    pub root_dir: PathBuf,
    pub lexical_root: PathBuf,
    pub canon_root: PathBuf,
    pub public_dir: PathBuf,
    pub out_dir: PathBuf,
    pub deps_url_prefix: String,
    pub workspace_roots: Vec<PathBuf>,
    pub raw_workspace_roots: Vec<PathBuf>,
    pub proxy_prefixes: Vec<String>,
    pub defines_json: Option<String>,
    pub resolver_options_json: String,
    pub callback: Option<Arc<DynamicCallbackBridge>>,
    metadata_cache: Mutex<Option<CachedMetadataState>>,
}

impl ViteServerState {
    pub fn from_config(
        config: &DevServerConfig,
        bound_port: u16,
        callback: Option<Arc<DynamicCallbackBridge>>,
    ) -> Result<Self, String> {
        let raw_root = config
            .root_dir
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "rootDir is required in dev server config".to_string())?;
        let root_path = PathBuf::from(raw_root);
        let canon_root = fs::canonicalize(&root_path)
            .map_err(|e| format!("failed to canonicalize rootDir '{}': {e}", raw_root))?;
        if !canon_root.is_dir() {
            return Err(format!("rootDir '{}' is not a directory", raw_root));
        }

        let public_dir = {
            let p = Path::new(&config.public_dir);
            if p.is_absolute() {
                p.to_path_buf()
            } else {
                canon_root.join(p)
            }
        };

        let out_dir = {
            let p = Path::new(&config.out_dir);
            if p.is_absolute() {
                p.to_path_buf()
            } else {
                canon_root.join(p)
            }
        };

        let deps_url_prefix = if let Ok(rel) = out_dir.strip_prefix(&canon_root) {
            format!("/{}", rel.to_string_lossy().replace('\\', "/").trim_matches('/'))
        } else {
            "/node_modules/.vibearbor/deps".to_string()
        };

        let mut workspace_roots = Vec::new();
        let mut raw_workspace_roots = Vec::new();
        for ws in &config.workspace_roots {
            raw_workspace_roots.push(normalize_lexical(Path::new(ws)));
            if let Ok(canon_ws) = fs::canonicalize(ws) {
                workspace_roots.push(canon_ws);
            }
        }
        let lexical_root = normalize_lexical(&root_path);

        let mut proxy_prefixes: Vec<String> = config
            .proxy_rules
            .iter()
            .map(|r| r.prefix().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        if !proxy_prefixes.iter().any(|p| p == "/api") {
            proxy_prefixes.push("/api".to_string());
        }

        let mut merged_defines: BTreeMap<String, serde_json::Value> = BTreeMap::new();
        merged_defines.insert(
            "process.env.NODE_ENV".to_string(),
            serde_json::Value::String("\"development\"".to_string()),
        );
        merged_defines.insert(
            "import.meta.env.MODE".to_string(),
            serde_json::Value::String("\"development\"".to_string()),
        );
        merged_defines.insert(
            "import.meta.env.DEV".to_string(),
            serde_json::Value::String("true".to_string()),
        );
        merged_defines.insert(
            "import.meta.env.PROD".to_string(),
            serde_json::Value::String("false".to_string()),
        );
        if let Some(defs) = &config.defines {
            for (k, v) in defs {
                merged_defines.insert(k.clone(), v.clone());
            }
        }
        let defines_json = serde_json::to_string(&merged_defines).ok();

        let resolver_opts = serde_json::json!({
            "conditions": ["browser", "import", "module", "development", "default"],
            "mainFields": ["browser", "module", "main"],
            "tsconfigPath": config.tsconfig_path.clone().or_else(|| {
                let p = canon_root.join("tsconfig.json");
                if p.is_file() { Some(p.to_string_lossy().into_owned()) } else { None }
            }),
        });

        Ok(Self {
            bound_port,
            mode: config.mode.clone(),
            root_dir: root_path,
            lexical_root,
            canon_root,
            public_dir,
            out_dir,
            deps_url_prefix,
            workspace_roots,
            raw_workspace_roots,
            proxy_prefixes,
            defines_json,
            resolver_options_json: resolver_opts.to_string(),
            callback,
            metadata_cache: Mutex::new(None),
        })
    }

    fn load_prebundle_metadata(&self) -> Option<PrebundleMetadata> {
        let meta_path = self.out_dir.join("_metadata.json");
        let Ok(meta) = fs::metadata(&meta_path) else {
            let had_cached = {
                let mut guard = self.metadata_cache.lock().unwrap_or_else(|e| e.into_inner());
                guard.take().is_some()
            };
            if had_cached {
                evict_caches();
            }
            return None;
        };
        let mtime_ns = file_mtime_ns(&meta);
        let size = meta.len();

        let old_hash = {
            let guard = self.metadata_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cached) = guard.as_ref() {
                if cached.mtime_ns == mtime_ns && cached.size == size {
                    return Some(cached.data.clone());
                }
                Some(cached.data.hash.clone())
            } else {
                None
            }
        };

        let raw = fs::read_to_string(&meta_path).ok()?;
        let parsed: PrebundleMetadata = serde_json::from_str(&raw).ok()?;
        let hash_changed = old_hash.as_deref() != Some(parsed.hash.as_str());
        {
            let mut guard = self.metadata_cache.lock().unwrap_or_else(|e| e.into_inner());
            *guard = Some(CachedMetadataState {
                mtime_ns,
                size,
                data: parsed.clone(),
            });
        }
        if hash_changed {
            evict_caches();
        }
        Some(parsed)
    }

    fn is_path_allowed(&self, canon_path: &Path) -> bool {
        canon_path.starts_with(&self.canon_root)
            || self
                .workspace_roots
                .iter()
                .any(|ws| canon_path.starts_with(ws))
    }

    fn is_lexical_path_allowed(&self, lexical_path: &Path) -> bool {
        lexical_path.starts_with(&self.canon_root)
            || lexical_path.starts_with(&self.lexical_root)
            || self
                .workspace_roots
                .iter()
                .any(|ws| lexical_path.starts_with(ws))
            || self
                .raw_workspace_roots
                .iter()
                .any(|ws| lexical_path.starts_with(ws))
    }

    fn resolver(&self) -> Option<Arc<Resolver>> {
        get_or_create_resolver(Some(&self.resolver_options_json)).ok()
    }
}

// ---------------------------------------------------------------------------
// Request Routing & Handling
// ---------------------------------------------------------------------------

pub fn handle_request(state: &ViteServerState, req: &HttpRequestData) -> HttpResponseData {
    if state.mode.eq_ignore_ascii_case("bun_serve") {
        return invoke_dynamic_request(state, req);
    }

    let path = req.path.as_str();

    if path == "/health" {
        let body = format!(
            r#"{{"status":"ok","runtime":"vibearbor-runtime","mode":"{}","port":{}}}"#,
            state.mode, state.bound_port
        );
        return json_response("200 OK", body.into_bytes());
    }

    if path == "/@vibearbor/runtime.js" {
        return HttpResponseData {
            status_line: "200 OK".to_string(),
            content_type: "text/javascript; charset=utf-8".to_string(),
            extra_headers: vec![("Cache-Control".to_string(), "no-cache".to_string())],
            body: RUNTIME_JS.as_bytes().to_vec(),
        };
    }

    if path == "/@vite/client" {
        return invoke_vite_client(state);
    }

    // Pre-bundled dependencies under `/node_modules/.vibearbor/deps/*`
    if let Some(sub) = path.strip_prefix(&state.deps_url_prefix) {
        if sub.starts_with('/') {
            return serve_prebundled_dep(state, sub.trim_start_matches('/'));
        }
    }

    // Proxy / API routes
    if matches_proxy_rule(path, &state.proxy_prefixes) {
        return invoke_dynamic_request(state, req);
    }

    // `/@fs/<abs_path>` workspace asset or module
    if let Some(raw_fs_path) = path.strip_prefix("/@fs") {
        if raw_fs_path.starts_with('/') {
            return serve_fs_path(state, req, Path::new(raw_fs_path));
        }
        return text_response("403 Forbidden", "Forbidden\n");
    }

    // `index.html`
    if path == "/" || path == "/index.html" {
        return serve_index_html(state);
    }

    let rel_path = path.trim_start_matches('/');
    if is_forbidden_rel_path(rel_path) {
        return text_response("403 Forbidden", "Forbidden\n");
    }

    // Check `publicDir` first (unless transform query like ?import/?raw/?url/?react is specified)
    let has_transform_query = has_query_flag(&req.query, "import")
        || has_query_flag(&req.query, "raw")
        || has_query_flag(&req.query, "url")
        || has_query_flag(&req.query, "react");

    if !has_transform_query {
        if let Some(resp) = try_serve_public_file(state, rel_path) {
            return resp;
        }
    }

    // Resolve inside `root_dir`
    let candidate = state.canon_root.join(rel_path);
    match resolve_contained_target(&candidate, &state.canon_root, &state.workspace_roots) {
        ContainedFile::Forbidden => return text_response("403 Forbidden", "Forbidden\n"),
        ContainedFile::Ok(canon_file) => {
            return serve_resolved_file(state, req, &canon_file);
        }
        ContainedFile::NotFound => {}
    }

    // SPA fallback for extensionless GET/HEAD accepting text/html
    if (req.method == "GET" || req.method == "HEAD") && accepts_html(req) && !has_file_extension(path)
    {
        return serve_index_html(state);
    }

    text_response("404 Not Found", "Not Found\n")
}

fn matches_proxy_rule(path: &str, prefixes: &[String]) -> bool {
    for prefix in prefixes {
        let p = prefix.trim_end_matches('/');
        if p.is_empty() {
            continue;
        }
        if path == p || path.starts_with(&format!("{p}/")) {
            return true;
        }
    }
    false
}

fn has_file_extension(path: &str) -> bool {
    Path::new(path).extension().is_some()
}

fn accepts_html(req: &HttpRequestData) -> bool {
    req.headers
        .get("accept")
        .map(|v| v.contains("text/html") || v.contains("*/*"))
        .unwrap_or(false)
}

fn serve_prebundled_dep(state: &ViteServerState, rel_file: &str) -> HttpResponseData {
    if rel_file.is_empty() || is_forbidden_rel_path(rel_file) {
        return text_response("403 Forbidden", "Forbidden\n");
    }
    let Ok(canon_out) = fs::canonicalize(&state.out_dir) else {
        return text_response("404 Not Found", "Not Found\n");
    };
    let candidate = canon_out.join(rel_file);
    match resolve_contained_target(&candidate, &canon_out, &[]) {
        ContainedFile::Forbidden => text_response("403 Forbidden", "Forbidden\n"),
        ContainedFile::NotFound => text_response("404 Not Found", "Not Found\n"),
        ContainedFile::Ok(canon_file) => {
            let Ok(bytes) = fs::read(&canon_file) else {
                return text_response("404 Not Found", "Not Found\n");
            };
            let is_json = canon_file
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("json"));
            let cache_ctrl = if is_json {
                "no-cache"
            } else {
                "public, max-age=31536000, immutable"
            };
            HttpResponseData {
                status_line: "200 OK".to_string(),
                content_type: if is_json {
                    "application/json; charset=utf-8".to_string()
                } else {
                    "text/javascript; charset=utf-8".to_string()
                },
                extra_headers: vec![("Cache-Control".to_string(), cache_ctrl.to_string())],
                body: bytes,
            }
        }
    }
}

fn serve_fs_path(
    state: &ViteServerState,
    req: &HttpRequestData,
    raw_fs_path: &Path,
) -> HttpResponseData {
    let raw_str = raw_fs_path.to_string_lossy();
    if is_forbidden_rel_path(&raw_str) {
        return text_response("403 Forbidden", "Forbidden\n");
    }
    if raw_fs_path
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return text_response("403 Forbidden", "Forbidden\n");
    }
    // Reject lexical paths outside allowed roots BEFORE `fs::canonicalize` to prevent
    // an existence oracle (404 vs 403) on arbitrary host filesystem paths.
    let lexical = normalize_lexical(raw_fs_path);
    if !state.is_lexical_path_allowed(&lexical) || is_forbidden_fs_path(&lexical) {
        return text_response("403 Forbidden", "Forbidden\n");
    }
    let Ok(canon_file) = fs::canonicalize(raw_fs_path) else {
        return text_response("404 Not Found", "Not Found\n");
    };
    if !state.is_path_allowed(&canon_file) || is_forbidden_fs_path(&canon_file) {
        return text_response("403 Forbidden", "Forbidden\n");
    }
    if !canon_file.is_file() {
        return text_response("404 Not Found", "Not Found\n");
    }
    serve_resolved_file(state, req, &canon_file)
}

fn try_serve_public_file(state: &ViteServerState, rel_path: &str) -> Option<HttpResponseData> {
    let canon_public = fs::canonicalize(&state.public_dir).ok()?;
    let rel_stripped = rel_path.strip_prefix("public/").unwrap_or(rel_path);
    if is_forbidden_rel_path(rel_stripped) {
        return Some(text_response("403 Forbidden", "Forbidden\n"));
    }
    let candidate = canon_public.join(rel_stripped);
    match resolve_contained_target(&candidate, &canon_public, &[]) {
        ContainedFile::Forbidden => Some(text_response("403 Forbidden", "Forbidden\n")),
        ContainedFile::NotFound => None,
        ContainedFile::Ok(canon_file) => {
            let bytes = fs::read(&canon_file).ok()?;
            let ct = mime_type_for_path(&canon_file);
            Some(HttpResponseData {
                status_line: "200 OK".to_string(),
                content_type: ct.to_string(),
                extra_headers: vec![("Cache-Control".to_string(), "no-cache".to_string())],
                body: bytes,
            })
        }
    }
}

fn serve_index_html(state: &ViteServerState) -> HttpResponseData {
    let candidate = state.canon_root.join("index.html");
    match resolve_contained_target(&candidate, &state.canon_root, &[]) {
        ContainedFile::Forbidden => text_response("403 Forbidden", "Forbidden\n"),
        ContainedFile::NotFound => text_response("404 Not Found", "index.html not found\n"),
        ContainedFile::Ok(canon_file) => {
            let Ok(html) = fs::read_to_string(&canon_file) else {
                return text_response("500 Internal Server Error", "Failed to read index.html\n");
            };
            let injected = inject_vite_client_script(&html);
            HttpResponseData {
                status_line: "200 OK".to_string(),
                content_type: "text/html; charset=utf-8".to_string(),
                extra_headers: vec![("Cache-Control".to_string(), "no-store".to_string())],
                body: injected.into_bytes(),
            }
        }
    }
}

fn inject_vite_client_script(html: &str) -> String {
    let tag = r#"<script type="module" src="/@vite/client"></script>"#;
    if html.contains("/@vite/client") {
        return html.to_string();
    }
    if let Some(head_pos) = find_ascii_ci(html, "<head") {
        if let Some(gt_rel) = html[head_pos..].find('>') {
            let insert_at = head_pos + gt_rel + 1;
            let mut out = String::with_capacity(html.len() + tag.len() + 4);
            out.push_str(&html[..insert_at]);
            out.push('\n');
            out.push_str(tag);
            out.push_str(&html[insert_at..]);
            return out;
        }
    }
    if let Some(body_pos) = find_ascii_ci(html, "<body") {
        let mut out = String::with_capacity(html.len() + tag.len() + 4);
        out.push_str(&html[..body_pos]);
        out.push_str(tag);
        out.push('\n');
        out.push_str(&html[body_pos..]);
        return out;
    }
    format!("{tag}\n{html}")
}

fn find_ascii_ci(haystack: &str, needle: &str) -> Option<usize> {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() || h.len() < n.len() {
        return None;
    }
    h.windows(n.len())
        .position(|w| w.eq_ignore_ascii_case(n))
}

fn serve_resolved_file(
    state: &ViteServerState,
    req: &HttpRequestData,
    canon_file: &Path,
) -> HttpResponseData {
    let ext = canon_file
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();

    // 1. CSS handling (delegates to Swift `dynamic_cb` for Tailwind/PostCSS compilation)
    if ext == "css" && !has_query_flag(&req.query, "raw") && !has_query_flag(&req.query, "url") {
        let is_script_dest = req
            .headers
            .get("sec-fetch-dest")
            .is_some_and(|v| v.eq_ignore_ascii_case("script"));
        let is_module_import = has_query_flag(&req.query, "import") || is_script_dest;
        return invoke_css_callback(state, req, canon_file, is_module_import);
    }

    let Ok(meta) = fs::metadata(canon_file) else {
        return text_response("404 Not Found", "Not Found\n");
    };
    let mtime_ns = file_mtime_ns(&meta);
    let file_size = meta.len();

    // 2. ?url query -> ESM module exporting the URL string
    if has_query_flag(&req.query, "url") {
        let url_literal = serde_json::to_string(&req.path).unwrap_or_else(|_| "\"\"".to_string());
        let js = format!("export default {url_literal};\n");
        return serve_cached_or_etag(req, canon_file, mtime_ns, file_size, "text/javascript; charset=utf-8", js.into_bytes());
    }

    // 3. ?raw query -> ESM module exporting raw file text
    if has_query_flag(&req.query, "raw") {
        let Ok(raw_bytes) = fs::read(canon_file) else {
            return text_response("500 Internal Server Error", "Failed to read file\n");
        };
        let raw_text = String::from_utf8_lossy(&raw_bytes);
        let lit = serde_json::to_string(raw_text.as_ref()).unwrap_or_else(|_| "\"\"".to_string());
        let js = format!("export default {lit};\n");
        return serve_cached_or_etag(req, canon_file, mtime_ns, file_size, "text/javascript; charset=utf-8", js.into_bytes());
    }

    // 4. .svg?react -> oxc_engine "svgr" + specifier rewrite + LRU cache + ETag
    let is_svgr = ext == "svg" && has_query_flag(&req.query, "react");

    // 5. .json imported as script (or ?import) -> `export default <json>;`
    let is_json_module = ext == "json"
        && (has_query_flag(&req.query, "import")
            || req
                .headers
                .get("sec-fetch-dest")
                .map(|v| !v.eq_ignore_ascii_case("empty"))
                .unwrap_or(true));

    let is_js_module = matches!(
        ext.as_str(),
        "ts" | "tsx" | "jsx" | "mts" | "mjs" | "js" | "cjs"
    );

    if is_svgr || is_json_module || is_js_module {
        let metadata_hash = state.load_prebundle_metadata().map(|m| m.hash);
        let cache_key = format!("{}?{}", canon_file.to_string_lossy(), req.query);
        {
            let mut lru = module_lru().lock().unwrap_or_else(|e| e.into_inner());
            if let Some(hit) =
                lru.get(&cache_key, mtime_ns, file_size, metadata_hash.as_deref())
            {
                if if_none_match_hits(req, &hit.etag) {
                    return not_modified_response(&hit.etag);
                }
                return HttpResponseData {
                    status_line: "200 OK".to_string(),
                    content_type: hit.content_type,
                    extra_headers: vec![
                        ("ETag".to_string(), hit.etag),
                        ("Cache-Control".to_string(), "no-cache".to_string()),
                    ],
                    body: (*hit.body).clone(),
                };
            }
        }

        let Ok(source) = fs::read_to_string(canon_file) else {
            return text_response("500 Internal Server Error", "Failed to read module\n");
        };

        let js_code = if is_json_module {
            let trimmed = source.trim();
            let val = if trimmed.is_empty() { "{}" } else { trimmed };
            if let Err(err) = serde_json::from_str::<serde_json::Value>(val) {
                return text_response(
                    "500 Internal Server Error",
                    &format!("Invalid JSON in {}: {err}\n", req.path),
                );
            }
            format!("export default {val};\n")
        } else {
            let mode = if is_svgr { "svgr" } else { "browser_esm" };
            let filename = canon_file.to_string_lossy();
            let res = transform_module(&source, &filename, mode, state.defines_json.as_deref());
            if res.exit_code != 0 {
                let err_msg = res
                    .error
                    .unwrap_or_else(|| "Transform error".to_string());
                let payload = serde_json::json!({
                    "type": "error",
                    "message": format!("{}: {}", req.path, err_msg),
                })
                .to_string();
                let _ = hmr_broadcast_on_port(state.bound_port, &payload);
                return text_response("500 Internal Server Error", &err_msg);
            }
            let raw_js = res.code.unwrap_or_default();
            rewrite_module_specifiers(state, canon_file, &req.path, &raw_js)
        };

        let bytes = js_code.into_bytes();
        let etag = compute_etag(canon_file, mtime_ns, file_size, &req.query, &bytes);
        let content_type = "text/javascript; charset=utf-8".to_string();

        {
            let mut lru = module_lru().lock().unwrap_or_else(|e| e.into_inner());
            lru.insert(
                cache_key,
                CachedModuleEntry {
                    fs_path: canon_file.to_path_buf(),
                    mtime_ns,
                    file_size,
                    metadata_hash,
                    etag: etag.clone(),
                    content_type: content_type.clone(),
                    body: Arc::new(bytes.clone()),
                },
            );
        }

        if if_none_match_hits(req, &etag) {
            return not_modified_response(&etag);
        }

        return HttpResponseData {
            status_line: "200 OK".to_string(),
            content_type,
            extra_headers: vec![
                ("ETag".to_string(), etag),
                ("Cache-Control".to_string(), "no-cache".to_string()),
            ],
            body: bytes,
        };
    }

    // 6. Static asset (woff2, png, svg, wasm, etc.)
    let Ok(bytes) = fs::read(canon_file) else {
        return text_response("404 Not Found", "Not Found\n");
    };
    let ct = mime_type_for_path(canon_file);
    serve_cached_or_etag(req, canon_file, mtime_ns, file_size, ct, bytes)
}

fn serve_cached_or_etag(
    req: &HttpRequestData,
    canon_file: &Path,
    mtime_ns: u128,
    file_size: u64,
    content_type: &str,
    bytes: Vec<u8>,
) -> HttpResponseData {
    let etag = compute_etag(canon_file, mtime_ns, file_size, &req.query, &bytes);
    if if_none_match_hits(req, &etag) {
        return not_modified_response(&etag);
    }
    HttpResponseData {
        status_line: "200 OK".to_string(),
        content_type: content_type.to_string(),
        extra_headers: vec![
            ("ETag".to_string(), etag),
            ("Cache-Control".to_string(), "no-cache".to_string()),
        ],
        body: bytes,
    }
}

fn compute_etag(
    canon_file: &Path,
    mtime_ns: u128,
    file_size: u64,
    query: &str,
    body: &[u8],
) -> String {
    let mut material = Vec::with_capacity(128 + 20);
    material.extend_from_slice(canon_file.to_string_lossy().as_bytes());
    material.extend_from_slice(&mtime_ns.to_le_bytes());
    material.extend_from_slice(&file_size.to_le_bytes());
    material.extend_from_slice(query.as_bytes());
    material.extend_from_slice(&sha1(body));
    let digest = sha1(&material);
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        hex.push_str(&format!("{b:02x}"));
    }
    format!("\"{hex}\"")
}

fn if_none_match_hits(req: &HttpRequestData, etag: &str) -> bool {
    let Some(hdr) = req.headers.get("if-none-match") else {
        return false;
    };
    hdr.split(',').any(|part| {
        let trimmed = part.trim();
        trimmed == "*" || trimmed == etag || trimmed.trim_start_matches("W/") == etag
    })
}

fn not_modified_response(etag: &str) -> HttpResponseData {
    HttpResponseData {
        status_line: "304 Not Modified".to_string(),
        content_type: String::new(),
        extra_headers: vec![
            ("ETag".to_string(), etag.to_string()),
            ("Cache-Control".to_string(), "no-cache".to_string()),
        ],
        body: Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// Import-Specifier Rewriting
// ---------------------------------------------------------------------------

struct SpecifierSpanCollector {
    spans: Vec<(Span, String)>,
}

impl<'a> Visit<'a> for SpecifierSpanCollector {
    fn visit_import_declaration(&mut self, it: &ImportDeclaration<'a>) {
        self.spans
            .push((it.source.span, js_str_lossy(it.source.value)));
    }
    fn visit_export_from_declaration(&mut self, it: &ExportFromDeclaration<'a>) {
        self.spans
            .push((it.source.span, js_str_lossy(it.source.value)));
    }
    fn visit_export_all_declaration(&mut self, it: &ExportAllDeclaration<'a>) {
        self.spans
            .push((it.source.span, js_str_lossy(it.source.value)));
    }
    fn visit_import_expression(&mut self, it: &ImportExpression<'a>) {
        if let Expression::StringLiteral(lit) = &it.source {
            self.spans.push((lit.span, js_str_lossy(lit.value)));
        }
        walk::walk_import_expression(self, it);
    }
}

fn rewrite_module_specifiers(
    state: &ViteServerState,
    importer_canon: &Path,
    req_url_path: &str,
    js_source: &str,
) -> String {
    let allocator = Allocator::default();
    let parsed = Parser::new(
        &allocator,
        js_source,
        source_type_for_filename("module.mjs"),
    )
    .parse();

    let mut collector = SpecifierSpanCollector { spans: Vec::new() };
    collector.visit_program(&parsed.program);

    let metadata = state.load_prebundle_metadata();
    let resolver = state.resolver();

    let mut replacements: Vec<(usize, usize, String)> = Vec::new();
    for (span, spec) in collector.spans {
        let rewritten = rewrite_single_specifier(
            state,
            importer_canon,
            &spec,
            metadata.as_ref(),
            resolver.as_deref(),
        );
        if rewritten != spec {
            let quoted = serde_json::to_string(&rewritten).unwrap_or_else(|_| "\"\"".to_string());
            replacements.push((span.start as usize, span.end as usize, quoted));
        }
    }

    replacements.sort_by_key(|(start, _, _)| *start);

    let mut out = String::with_capacity(js_source.len() + 128);
    if js_source.contains("import.meta.hot") {
        let url_lit = serde_json::to_string(req_url_path).unwrap_or_else(|_| "\"/\"".to_string());
        out.push_str(&format!(
            "if (import.meta && !import.meta.hot && globalThis.__vibearborHMR) {{ import.meta.hot = globalThis.__vibearborHMR.createHotContext({url_lit}); }}\n"
        ));
    }

    let mut cursor = 0usize;
    for (start, end, rep) in replacements {
        if start >= cursor && end <= js_source.len() {
            out.push_str(&js_source[cursor..start]);
            out.push_str(&rep);
            cursor = end;
        }
    }
    if cursor < js_source.len() {
        out.push_str(&js_source[cursor..]);
    }
    out
}

fn rewrite_single_specifier(
    state: &ViteServerState,
    importer_canon: &Path,
    spec: &str,
    metadata: Option<&PrebundleMetadata>,
    resolver: Option<&Resolver>,
) -> String {
    if spec.is_empty()
        || spec.starts_with("http://")
        || spec.starts_with("https://")
        || spec.starts_with("data:")
        || spec.starts_with("blob:")
        || spec.starts_with("/@")
        || spec.starts_with(&state.deps_url_prefix)
    {
        return spec.to_string();
    }

    let (base_spec, query_suffix) = match spec.split_once('?') {
        Some((b, q)) => (b, Some(q)),
        None => (spec, None),
    };

    // 1. Bare specifier -> check `_metadata.json` pre-bundled dependencies first
    let is_relative_or_root =
        base_spec.starts_with("./") || base_spec.starts_with("../") || base_spec.starts_with('/');
    if !is_relative_or_root {
        if let Some(meta) = metadata {
            if let Some(info) = meta.optimized.get(base_spec) {
                return format!("{}/{}", state.deps_url_prefix, info.file);
            }
        }
    }

    // 2. Relative CSS or asset with query (?raw, ?url, ?react)
    let is_css = Path::new(base_spec)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("css"));

    // Resolve via `oxc_resolver` (handles missing .ts/.tsx extensions, index.ts, tsconfig paths, unbundled node_modules)
    if let Some(res) = resolver {
        if let Ok(resolved) = res.resolve_file(importer_canon, base_spec) {
            if let Ok(canon_target) = fs::canonicalize(resolved.full_path()) {
                let url_base = if let Ok(rel) = canon_target.strip_prefix(&state.canon_root) {
                    format!("/{}", rel.to_string_lossy().replace('\\', "/"))
                } else if state.is_path_allowed(&canon_target) {
                    format!("/@fs{}", canon_target.to_string_lossy().replace('\\', "/"))
                } else {
                    return spec.to_string();
                };

                if let Some(q) = query_suffix {
                    return format!("{url_base}?{q}");
                }
                if is_css
                    || canon_target
                        .extension()
                        .and_then(|e| e.to_str())
                        .is_some_and(|e| e.eq_ignore_ascii_case("css"))
                {
                    return format!("{url_base}?import");
                }
                return url_base;
            }
        }
    }

    // Fallback: lexical resolution for relative CSS/assets if file isn't handled by JS resolver
    if base_spec.starts_with("./") || base_spec.starts_with("../") {
        if let Some(parent) = importer_canon.parent() {
            let joined = normalize_lexical(&parent.join(base_spec));
            if let Ok(rel) = joined.strip_prefix(&state.canon_root) {
                let url_base = format!("/{}", rel.to_string_lossy().replace('\\', "/"));
                if let Some(q) = query_suffix {
                    return format!("{url_base}?{q}");
                }
                if is_css {
                    return format!("{url_base}?import");
                }
                return url_base;
            }
        }
    }

    spec.to_string()
}

fn normalize_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Dynamic Callback Delegation (`vite_client`, `css`, `css_module`, `dynamic_request`)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DynamicCallbackResponseJson {
    status: Option<u16>,
    headers: Option<BTreeMap<String, String>>,
    body: Option<String>,
    body_base64: Option<String>,
}

fn invoke_vite_client(state: &ViteServerState) -> HttpResponseData {
    let req_json = serde_json::json!({ "kind": "vite_client" }).to_string();
    invoke_callback_to_http(state, &req_json, "text/javascript; charset=utf-8")
}

fn invoke_css_callback(
    state: &ViteServerState,
    req: &HttpRequestData,
    canon_file: &Path,
    is_module: bool,
) -> HttpResponseData {
    let (kind, default_ct, raw_flag) = if is_module {
        ("css_module", "text/javascript; charset=utf-8", false)
    } else {
        ("css", "text/css; charset=utf-8", true)
    };
    let payload = serde_json::json!({
        "kind": kind,
        "path": req.path,
        "fsPath": canon_file.to_string_lossy(),
        "query": req.query,
        "raw": raw_flag,
    })
    .to_string();
    invoke_callback_to_http(state, &payload, default_ct)
}

fn invoke_dynamic_request(state: &ViteServerState, req: &HttpRequestData) -> HttpResponseData {
    let body_b64 = base64_encode(&req.body);
    let payload = serde_json::json!({
        "kind": "dynamic_request",
        "method": req.method,
        "path": req.path,
        "query": req.query,
        "headers": req.headers,
        "bodyBase64": body_b64,
    })
    .to_string();
    invoke_callback_to_http(state, &payload, "application/octet-stream")
}

fn invoke_callback_to_http(
    state: &ViteServerState,
    request_json: &str,
    default_content_type: &str,
) -> HttpResponseData {
    let Some(cb) = &state.callback else {
        return text_response("502 Bad Gateway", "Dynamic callback not configured\n");
    };
    let Some(raw_resp) = cb.invoke(request_json) else {
        return text_response("502 Bad Gateway", "Dynamic callback returned null\n");
    };

    let parsed: DynamicCallbackResponseJson = match serde_json::from_str(&raw_resp) {
        Ok(v) => v,
        Err(err) => {
            return text_response(
                "502 Bad Gateway",
                &format!("Invalid JSON from dynamic callback: {err}\n"),
            );
        }
    };

    let status_code = parsed.status.unwrap_or(200);
    let status_line = status_line_for_code(status_code);
    let mut content_type = default_content_type.to_string();
    let mut extra_headers = Vec::new();

    if let Some(hdrs) = parsed.headers {
        for (k, v) in hdrs {
            if k.eq_ignore_ascii_case("content-type") {
                content_type = v;
            } else if !k.eq_ignore_ascii_case("content-length")
                && !k.eq_ignore_ascii_case("connection")
                && !k.eq_ignore_ascii_case("transfer-encoding")
            {
                extra_headers.push((k, v));
            }
        }
    }

    let body = if let Some(b64) = parsed.body_base64 {
        base64_decode(&b64).unwrap_or_default()
    } else if let Some(txt) = parsed.body {
        txt.into_bytes()
    } else {
        Vec::new()
    };

    HttpResponseData {
        status_line,
        content_type,
        extra_headers,
        body,
    }
}

fn status_line_for_code(code: u16) -> String {
    let reason = match code {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "OK",
    };
    format!("{code} {reason}")
}

// ---------------------------------------------------------------------------
// Helpers & Path Containment
// ---------------------------------------------------------------------------

enum ContainedFile {
    Ok(PathBuf),
    NotFound,
    Forbidden,
}

fn resolve_contained_target(
    candidate: &Path,
    canon_root: &Path,
    extra_roots: &[PathBuf],
) -> ContainedFile {
    let is_allowed = |p: &Path| -> bool {
        p.starts_with(canon_root) || extra_roots.iter().any(|r| p.starts_with(r))
    };

    match fs::symlink_metadata(candidate) {
        Ok(meta) => {
            let Ok(canon) = fs::canonicalize(candidate) else {
                return ContainedFile::Forbidden;
            };
            if !is_allowed(&canon) || is_forbidden_fs_path(&canon) {
                return ContainedFile::Forbidden;
            }
            if meta.file_type().is_symlink() && !canon.is_file() {
                return ContainedFile::NotFound;
            }
            if canon.is_file() {
                ContainedFile::Ok(canon)
            } else {
                ContainedFile::NotFound
            }
        }
        Err(_) => {
            // Check if any existing ancestor symlink escapes root
            let mut cur = candidate.parent();
            while let Some(anc) = cur {
                if anc == canon_root {
                    break;
                }
                if fs::symlink_metadata(anc).is_ok() {
                    if let Ok(canon_anc) = fs::canonicalize(anc) {
                        if !is_allowed(&canon_anc) || is_forbidden_fs_path(&canon_anc) {
                            return ContainedFile::Forbidden;
                        }
                    }
                    break;
                }
                cur = anc.parent();
            }
            ContainedFile::NotFound
        }
    }
}

fn has_query_flag(query: &str, flag: &str) -> bool {
    if query.is_empty() {
        return false;
    }
    query.split('&').any(|pair| {
        let key = pair.split('=').next().unwrap_or("");
        key == flag
    })
}

fn file_mtime_ns(meta: &fs::Metadata) -> u128 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

fn text_response(status: &str, text: &str) -> HttpResponseData {
    HttpResponseData {
        status_line: status.to_string(),
        content_type: "text/plain; charset=utf-8".to_string(),
        extra_headers: vec![("Cache-Control".to_string(), "no-store".to_string())],
        body: text.as_bytes().to_vec(),
    }
}

fn json_response(status: &str, body: Vec<u8>) -> HttpResponseData {
    HttpResponseData {
        status_line: status.to_string(),
        content_type: "application/json; charset=utf-8".to_string(),
        extra_headers: vec![("Cache-Control".to_string(), "no-store".to_string())],
        body,
    }
}

pub fn mime_type_for_path(path: &Path) -> &'static str {
    let ext = path
        .extension()
        .and_then(OsStr::to_str)
        .map(|s| s.to_ascii_lowercase());
    match ext.as_deref() {
        Some("html") | Some("htm") => "text/html; charset=utf-8",
        Some("js") | Some("mjs") | Some("cjs") => "text/javascript; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("json") | Some("map") => "application/json; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg") | Some("jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("avif") => "image/avif",
        Some("ico") => "image/x-icon",
        Some("woff2") => "font/woff2",
        Some("woff") => "font/woff",
        Some("ttf") => "font/ttf",
        Some("otf") => "font/otf",
        Some("eot") => "application/vnd.ms-fontobject",
        Some("wasm") => "application/wasm",
        Some("txt") | Some("md") => "text/plain; charset=utf-8",
        Some("xml") => "application/xml; charset=utf-8",
        Some("mp3") => "audio/mpeg",
        Some("mp4") => "video/mp4",
        Some("webm") => "video/webm",
        Some("pdf") => "application/pdf",
        _ => "application/octet-stream",
    }
}
