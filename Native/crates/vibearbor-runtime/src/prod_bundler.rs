//! Production JS/TS/JSX/CSS bundler powered by `rolldown 1.6.0` and `oxc_minifier 0.164.0`,
//! strictly confined to `sandboxRoot` and gated under `--features full-tooling`.

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};

use oxc_allocator::Allocator;
use oxc_codegen::{Codegen, CodegenOptions};
use oxc_minifier::{
    CompressOptions, CompressOptionsKeepNames, MangleOptions, MangleOptionsKeepNames, Minifier,
    MinifierOptions,
};
use oxc_parser::Parser;
use oxc_semantic::SemanticBuilder;
use oxc_transformer::{JsxOptions, JsxRuntime, TransformOptions, Transformer, TypeScriptOptions};
use rolldown::plugin::{
    HookLoadArgs, HookLoadOutput, HookLoadReturn, HookRenderChunkArgs, HookRenderChunkReturn,
    HookResolveIdArgs, HookResolveIdOutput, HookResolveIdReturn, HookTransformArgs,
    HookTransformOutput, HookTransformOutputMap, HookTransformReturn, HookUsage, Plugin,
    PluginContext, SharedLoadPluginContext, SharedTransformPluginContext,
};
use rolldown::{
    AssetFilenamesOutputOption, Bundler, BundlerOptions, BundlerTransformOptions,
    ChunkFilenamesOutputOption, CodeSplittingMode, Either, InputItem, IsExternal, JsxOptions as RolldownJsxOptions,
    ModuleType, OutputFormat, Platform, RawMinifyOptions, ResolveOptions, SourceMapType,
    TreeshakeOptions, TsConfig,
};
use serde::{Deserialize, Deserializer, Serialize};

use crate::oxc_engine::{diagnostics_to_json_and_text, source_type_for_filename, TransformOutput};
use crate::{VibeArborBundlerPluginCallback, VibeArborMemoryFreeFn};

// ---------------------------------------------------------------------------
// Configuration & Report JSON Models
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
enum InputEntryJson {
    Path(String),
    Named {
        name: Option<String>,
        import: String,
    },
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct ResolveConfigJson {
    alias: BTreeMap<String, String>,
    extensions: Vec<String>,
    conditions: Vec<String>,
    main_fields: Vec<String>,
    dedupe: Vec<String>,
    tsconfig_path: Option<String>,
}

#[derive(Debug, Clone, Default)]
enum SourceMapOption {
    #[default]
    Disabled,
    File,
    Inline,
    Hidden,
}

impl<'de> Deserialize<'de> for SourceMapOption {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Raw {
            Bool(bool),
            Str(String),
        }

        match Raw::deserialize(deserializer)? {
            Raw::Bool(true) => Ok(Self::File),
            Raw::Bool(false) => Ok(Self::Disabled),
            Raw::Str(s) => match s.trim().to_ascii_lowercase().as_str() {
                "true" | "linked" | "file" => Ok(Self::File),
                "inline" => Ok(Self::Inline),
                "hidden" => Ok(Self::Hidden),
                "false" | "" | "none" => Ok(Self::Disabled),
                other => Err(serde::de::Error::custom(format!(
                    "unsupported sourcemap mode: '{other}'"
                ))),
            },
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
enum MinifyOption {
    Bool(bool),
    Mode(String),
}

impl Default for MinifyOption {
    fn default() -> Self {
        Self::Bool(false)
    }
}

#[derive(Debug, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct BuildConfigJson {
    sandbox_root: String,
    cwd: String,
    #[serde(deserialize_with = "deserialize_inputs")]
    input: Vec<InputEntryJson>,
    out_dir: String,
    format: String,
    platform: String,
    minify: MinifyOption,
    sourcemap: SourceMapOption,
    define: BTreeMap<String, String>,
    external: Vec<String>,
    resolve: ResolveConfigJson,
    splitting: Option<bool>,
    entry_file_names: Option<String>,
    chunk_file_names: Option<String>,
    asset_file_names: Option<String>,
    target: Option<String>,
    jsx_import_source: Option<String>,
    global_name: Option<String>,
}

impl Default for BuildConfigJson {
    fn default() -> Self {
        Self {
            sandbox_root: String::new(),
            cwd: String::new(),
            input: Vec::new(),
            out_dir: "dist".to_string(),
            format: "esm".to_string(),
            platform: "browser".to_string(),
            minify: MinifyOption::Bool(false),
            sourcemap: SourceMapOption::Disabled,
            define: BTreeMap::new(),
            external: Vec::new(),
            resolve: ResolveConfigJson::default(),
            splitting: None,
            entry_file_names: None,
            chunk_file_names: None,
            asset_file_names: None,
            target: None,
            jsx_import_source: None,
            global_name: None,
        }
    }
}

fn deserialize_inputs<'de, D>(deserializer: D) -> Result<Vec<InputEntryJson>, D::Error>
where
    D: Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum RawInputs {
        List(Vec<InputEntryJson>),
        Single(String),
        Map(BTreeMap<String, String>),
    }

    match RawInputs::deserialize(deserializer)? {
        RawInputs::List(list) => Ok(list),
        RawInputs::Single(single) => Ok(vec![InputEntryJson::Path(single)]),
        RawInputs::Map(map) => Ok(map
            .into_iter()
            .map(|(name, import)| InputEntryJson::Named {
                name: Some(name),
                import,
            })
            .collect()),
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildOutputItemJson {
    pub file_name: String,
    pub kind: String,
    pub is_entry: bool,
    pub is_dynamic_entry: bool,
    pub imports: Vec<String>,
    pub dynamic_imports: Vec<String>,
    pub size_bytes: usize,
    pub source_map_file: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildReportJson {
    pub exit_code: i32,
    pub outputs: Vec<BuildOutputItemJson>,
    pub warnings: Vec<String>,
    pub error: Option<String>,
}

impl BuildReportJson {
    pub fn error_report(message: impl Into<String>) -> Self {
        Self {
            exit_code: 1,
            outputs: Vec::new(),
            warnings: Vec::new(),
            error: Some(message.into()),
        }
    }

    pub fn to_json_string(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| {
            r#"{"exitCode":1,"outputs":[],"warnings":[],"error":"failed to serialize build report"}"#
                .to_string()
        })
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct PluginHookEventJson<'a> {
    hook: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    specifier: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    importer: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    is_entry: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    raw_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    module_type: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct PluginHookResponseJson {
    resolved_id: Option<String>,
    external: Option<bool>,
    code: Option<String>,
    module_type: Option<String>,
    error: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct MinifyModuleOptionsJson {
    mangle: Option<bool>,
    compress: Option<bool>,
    sourcemap: Option<bool>,
    keep_names: Option<bool>,
    drop_console: Option<bool>,
    drop_debugger: Option<bool>,
}

// ---------------------------------------------------------------------------
// Sandbox Confinement Helpers
// ---------------------------------------------------------------------------

fn is_denied_sandbox_path(path: &Path) -> bool {
    let raw_str = path.to_string_lossy().replace('\\', "/");
    let segments: Vec<String> = raw_str
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .map(|s| s.to_ascii_lowercase())
        .collect();

    for (idx, seg) in segments.iter().enumerate() {
        if seg == ".git" || seg == ".env" || seg.starts_with(".env.") {
            return true;
        }
        if seg == "vibearborinternal.noindex"
            && segments.get(idx + 1).map(String::as_str) == Some("db")
        {
            return true;
        }
    }

    let comp_segments: Vec<String> = path
        .components()
        .filter_map(|c| match c {
            Component::Normal(s) => Some(s.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();
    for (idx, seg) in comp_segments.iter().enumerate() {
        if seg == ".git" || seg == ".env" || seg.starts_with(".env.") {
            return true;
        }
        if seg == "vibearborinternal.noindex"
            && comp_segments.get(idx + 1).map(String::as_str) == Some("db")
        {
            return true;
        }
    }
    false
}

/// Walks path components left-to-right, canonicalizing existing prefixes (including symlinks)
/// before appending non-existent leaf components, matching `SandboxPolicy::normalize`.
fn normalize_with_symlinks(raw_path: &Path) -> Result<PathBuf, String> {
    if raw_path.as_os_str().is_empty() {
        return Err("empty path".to_string());
    }
    if raw_path.to_string_lossy().contains('\0') {
        return Err("path contains NUL byte".to_string());
    }

    let mut current = if raw_path.is_absolute() {
        PathBuf::from("/")
    } else {
        std::env::current_dir().map_err(|e| format!("failed to read cwd: {e}"))?
    };

    let mut missing_tail: Vec<String> = Vec::new();
    for comp in raw_path.components() {
        match comp {
            Component::RootDir | Component::CurDir => {}
            Component::Prefix(p) => {
                current.push(p.as_os_str());
            }
            Component::ParentDir => {
                if !missing_tail.is_empty() {
                    missing_tail.pop();
                } else {
                    current.pop();
                }
            }
            Component::Normal(seg) => {
                let seg_str = seg.to_string_lossy().into_owned();
                if !missing_tail.is_empty() {
                    missing_tail.push(seg_str);
                    continue;
                }
                let candidate = current.join(&seg_str);
                match fs::symlink_metadata(&candidate) {
                    Ok(_) => match fs::canonicalize(&candidate) {
                        Ok(canon) => current = canon,
                        Err(_) => missing_tail.push(seg_str),
                    },
                    Err(_) => {
                        missing_tail.push(seg_str);
                    }
                }
            }
        }
    }

    for seg in missing_tail {
        current.push(seg);
    }

    if is_denied_sandbox_path(raw_path) || is_denied_sandbox_path(&current) {
        return Err(format!(
            "sandbox error: access to protected path '{}' is denied",
            raw_path.display()
        ));
    }

    Ok(current)
}

fn resolve_sandbox_path(
    raw: &str,
    base: &Path,
    canon_sandbox_root: &Path,
) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("sandbox error: empty path".to_string());
    }
    if trimmed.contains('\0') {
        return Err("sandbox error: path contains NUL byte".to_string());
    }
    let candidate = if Path::new(trimmed).is_absolute() {
        PathBuf::from(trimmed)
    } else {
        base.join(trimmed)
    };
    let normalized = normalize_with_symlinks(&candidate)?;
    if normalized != canon_sandbox_root && !normalized.starts_with(canon_sandbox_root) {
        return Err(format!(
            "sandbox error: path '{trimmed}' escapes sandbox root '{}'",
            canon_sandbox_root.display()
        ));
    }
    Ok(normalized)
}

fn is_virtual_module_id(id: &str) -> bool {
    id.starts_with('\0') || id.starts_with("rolldown:") || id.starts_with("virtual:")
}

fn strip_query_and_hash(id: &str) -> &str {
    let q_idx = id.find('?');
    let h_idx = id.find('#');
    match (q_idx, h_idx) {
        (Some(q), Some(h)) => &id[..q.min(h)],
        (Some(q), None) => &id[..q],
        (None, Some(h)) => &id[..h],
        (None, None) => id,
    }
}

fn validate_loaded_id(id: &str, raw_id: &str, canon_sandbox_root: &Path) -> Result<(), String> {
    for candidate in [strip_query_and_hash(id), strip_query_and_hash(raw_id)] {
        if candidate.is_empty() || is_virtual_module_id(candidate) {
            continue;
        }
        let _ = resolve_sandbox_path(candidate, canon_sandbox_root, canon_sandbox_root)?;
    }
    Ok(())
}

fn validate_output_filename_template(raw: &str, label: &str) -> Result<(), String> {
    if raw.contains('\0') || raw.contains('\\') {
        return Err(format!(
            "sandbox error: {label} '{raw}' contains disallowed character"
        ));
    }
    let path = Path::new(raw);
    if path.is_absolute() {
        return Err(format!(
            "sandbox error: {label} '{raw}' must be a relative path inside outDir"
        ));
    }
    for comp in path.components() {
        if matches!(
            comp,
            Component::ParentDir | Component::RootDir | Component::Prefix(_)
        ) {
            return Err(format!(
                "sandbox error: {label} '{raw}' cannot escape outDir"
            ));
        }
    }
    if is_denied_sandbox_path(path) {
        return Err(format!(
            "sandbox error: {label} '{raw}' targets a protected path"
        ));
    }
    Ok(())
}

fn find_sandbox_tsconfig(canon_cwd: &Path, canon_sandbox_root: &Path) -> Option<PathBuf> {
    let mut cur = canon_cwd;
    loop {
        let candidate = cur.join("tsconfig.json");
        if candidate.is_file() {
            if let Ok(resolved) = resolve_sandbox_path(
                &candidate.to_string_lossy(),
                canon_sandbox_root,
                canon_sandbox_root,
            ) {
                return Some(resolved);
            }
        }
        if cur == canon_sandbox_root {
            break;
        }
        let parent = cur.parent()?;
        if parent != canon_sandbox_root && !parent.starts_with(canon_sandbox_root) {
            break;
        }
        cur = parent;
    }
    None
}

// ---------------------------------------------------------------------------
// External Pattern Matching
// ---------------------------------------------------------------------------

fn matches_glob(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < p.len() && (p[pi] == t[ti] || p[pi] == '?') {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

fn matches_simple_regex(raw_regex: &str, text: &str) -> bool {
    let trimmed = raw_regex.trim();
    if !trimmed.starts_with('/') {
        return false;
    }
    let Some(last_slash) = trimmed[1..].rfind('/') else {
        return false;
    };
    let body = &trimmed[1..1 + last_slash];
    let flags = &trimmed[2 + last_slash..];
    let case_insensitive = flags.contains('i');

    let hay: Cow<'_, str> = if case_insensitive {
        Cow::Owned(text.to_ascii_lowercase())
    } else {
        Cow::Borrowed(text)
    };

    for raw_branch in body.split('|') {
        let mut branch = raw_branch.to_string();
        let anchored_start = branch.starts_with('^');
        if anchored_start {
            branch.remove(0);
        }
        let anchored_end = branch.ends_with('$');
        if anchored_end {
            branch.pop();
        }
        // Unescape common JS regex slashes/dots/colons and turn `.*` / `.+` into `*`.
        let normalized = branch
            .replace(r"\/", "/")
            .replace(r"\.", ".")
            .replace(r"\:", ":")
            .replace(".*", "*")
            .replace(".+", "*");
        let needle = if case_insensitive {
            normalized.to_ascii_lowercase()
        } else {
            normalized
        };

        let matched = if anchored_start && anchored_end {
            matches_glob(&needle, &hay)
        } else if anchored_start {
            if needle.contains('*') {
                matches_glob(&format!("{needle}*"), &hay)
            } else {
                hay.starts_with(&needle)
            }
        } else if anchored_end {
            if needle.contains('*') {
                matches_glob(&format!("*{needle}"), &hay)
            } else {
                hay.ends_with(&needle)
            }
        } else if needle.contains('*') {
            matches_glob(&format!("*{needle}*"), &hay)
        } else {
            hay.contains(&needle)
        };
        if matched {
            return true;
        }
    }
    false
}

fn is_external_specifier(specifier: &str, patterns: &[String], is_node_platform: bool) -> bool {
    if is_node_platform && (specifier.starts_with("node:") || specifier.starts_with("bun:")) {
        return true;
    }
    for pat in patterns {
        let trimmed = pat.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with('/') && trimmed.len() > 2 && trimmed[1..].contains('/') {
            if matches_simple_regex(trimmed, specifier) {
                return true;
            }
            continue;
        }
        if trimmed.contains('*') {
            if matches_glob(trimmed, specifier) {
                return true;
            }
            continue;
        }
        if trimmed.ends_with('/') || trimmed.ends_with(':') {
            if specifier.starts_with(trimmed) {
                return true;
            }
            continue;
        }
        if specifier == trimmed || specifier.starts_with(&format!("{trimmed}/")) {
            return true;
        }
    }
    false
}

// ---------------------------------------------------------------------------
// Custom Rolldown Plugin (Sandbox Confinement + C ABI Hook Forwarding)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct PluginCallbackBridge {
    plugin_cb: VibeArborBundlerPluginCallback,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: usize,
}

impl PluginCallbackBridge {
    fn invoke(&self, event: &PluginHookEventJson<'_>) -> Result<Option<PluginHookResponseJson>, String> {
        let Some(cb) = self.plugin_cb else {
            return Ok(None);
        };
        let json = serde_json::to_string(event)
            .map_err(|e| format!("failed to serialize plugin hook event: {e}"))?;
        let c_json = CString::new(json)
            .map_err(|_| "plugin hook event contains interior NUL byte".to_string())?;

        // SAFETY: Caller of `vibearbor_runtime_build_bundle` guarantees `plugin_cb`, `free_cb`,
        // and `cb_ctx` are valid and thread-safe for the duration of the build.
        let resp_ptr: *mut c_char = unsafe { cb(self.cb_ctx as *mut c_void, c_json.as_ptr()) };
        if resp_ptr.is_null() {
            return Ok(None);
        }

        let resp_str = unsafe { CStr::from_ptr(resp_ptr) }
            .to_str()
            .map(ToOwned::to_owned)
            .map_err(|_| "plugin hook returned invalid UTF-8".to_string());

        if let Some(free) = self.free_cb {
            // SAFETY: `resp_ptr` was allocated by the Swift callback and `free_cb` releases it.
            unsafe { free(resp_ptr.cast()) };
        }

        let raw = resp_str?;
        if raw.trim().is_empty() {
            return Ok(None);
        }
        let parsed: PluginHookResponseJson = serde_json::from_str(&raw)
            .map_err(|e| format!("invalid JSON returned by bundler plugin callback: {e}"))?;
        if let Some(err) = parsed.error.as_ref().filter(|s| !s.trim().is_empty()) {
            return Err(err.clone());
        }
        Ok(Some(parsed))
    }
}

#[derive(Debug, Clone)]
struct RecordedChunkMeta {
    preliminary_filename: String,
    is_entry: bool,
    is_dynamic_entry: bool,
    imports: Vec<String>,
    dynamic_imports: Vec<String>,
}

#[derive(Debug)]
struct VibeArborSandboxAndHookPlugin {
    canon_sandbox_root: PathBuf,
    bridge: Option<PluginCallbackBridge>,
    chunks: Arc<Mutex<Vec<RecordedChunkMeta>>>,
}

impl std::fmt::Debug for PluginCallbackBridge {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PluginCallbackBridge")
            .field("has_cb", &self.plugin_cb.is_some())
            .finish()
    }
}

impl Plugin for VibeArborSandboxAndHookPlugin {
    fn name(&self) -> Cow<'static, str> {
        Cow::Borrowed("vibearbor-sandbox-and-hooks")
    }

    fn resolve_id(
        &self,
        _ctx: &PluginContext,
        args: &HookResolveIdArgs<'_>,
    ) -> impl std::future::Future<Output = HookResolveIdReturn> + Send {
        let bridge = self.bridge;
        let sandbox_root = self.canon_sandbox_root.clone();
        let specifier = args.specifier.to_string();
        let importer = args.importer.map(ToOwned::to_owned);
        let is_entry = args.is_entry;

        async move {
            let Some(bridge) = bridge else {
                return Ok(None);
            };
            let event = PluginHookEventJson {
                hook: "resolve_id",
                specifier: Some(&specifier),
                importer: importer.as_deref(),
                is_entry: Some(is_entry),
                id: None,
                raw_id: None,
                code: None,
                module_type: None,
            };
            let Some(resp) = bridge.invoke(&event).map_err(std::io::Error::other)? else {
                return Ok(None);
            };
            if let Some(resolved_id) = resp.resolved_id.filter(|s| !s.is_empty()) {
                let is_ext = resp.external.unwrap_or(false);
                if !is_ext {
                    let clean = strip_query_and_hash(&resolved_id);
                    validate_loaded_id(&resolved_id, clean, &sandbox_root)
                        .map_err(std::io::Error::other)?;
                }
                return Ok(Some(HookResolveIdOutput {
                    id: resolved_id.into(),
                    external: resp.external.map(Into::into),
                    ..Default::default()
                }));
            }
            Ok(None)
        }
    }

    fn load(
        &self,
        _ctx: SharedLoadPluginContext,
        args: &HookLoadArgs<'_>,
    ) -> impl std::future::Future<Output = HookLoadReturn> + Send {
        let bridge = self.bridge;
        let sandbox_root = self.canon_sandbox_root.clone();
        let id = args.id.to_string();
        let raw_id = args.raw_id.to_string();

        async move {
            validate_loaded_id(&id, &raw_id, &sandbox_root).map_err(std::io::Error::other)?;
            let Some(bridge) = bridge else {
                return Ok(None);
            };
            let event = PluginHookEventJson {
                hook: "load",
                specifier: None,
                importer: None,
                is_entry: None,
                id: Some(&id),
                raw_id: Some(&raw_id),
                code: None,
                module_type: None,
            };
            let Some(resp) = bridge.invoke(&event).map_err(std::io::Error::other)? else {
                return Ok(None);
            };
            if let Some(code) = resp.code {
                let module_type = resp
                    .module_type
                    .as_deref()
                    .map(ModuleType::from_str_with_fallback);
                return Ok(Some(HookLoadOutput {
                    code: code.into(),
                    module_type,
                    ..Default::default()
                }));
            }
            Ok(None)
        }
    }

    fn transform(
        &self,
        _ctx: SharedTransformPluginContext,
        args: &HookTransformArgs<'_>,
    ) -> impl std::future::Future<Output = HookTransformReturn> + Send {
        let bridge = self.bridge;
        let id = args.id.to_string();
        let raw_id = args.raw_id.to_string();
        let code = args.code.to_string();
        let module_type_str = args.module_type.to_string();

        async move {
            let Some(bridge) = bridge else {
                return Ok(None);
            };
            let event = PluginHookEventJson {
                hook: "transform",
                specifier: None,
                importer: None,
                is_entry: None,
                id: Some(&id),
                raw_id: Some(&raw_id),
                code: Some(&code),
                module_type: Some(module_type_str),
            };
            let Some(resp) = bridge.invoke(&event).map_err(std::io::Error::other)? else {
                return Ok(None);
            };
            if let Some(transformed_code) = resp.code {
                let module_type = resp
                    .module_type
                    .as_deref()
                    .map(ModuleType::from_str_with_fallback);
                return Ok(Some(HookTransformOutput {
                    code: Some(transformed_code),
                    map: HookTransformOutputMap::Null,
                    module_type,
                    ..Default::default()
                }));
            }
            Ok(None)
        }
    }

    fn render_chunk(
        &self,
        _ctx: &PluginContext,
        args: &HookRenderChunkArgs<'_>,
    ) -> impl std::future::Future<Output = HookRenderChunkReturn> + Send {
        let record = RecordedChunkMeta {
            preliminary_filename: args.chunk.filename.to_string(),
            is_entry: args.chunk.is_entry,
            is_dynamic_entry: args.chunk.is_dynamic_entry,
            imports: args.chunk.imports.iter().map(|s| s.to_string()).collect(),
            dynamic_imports: args
                .chunk
                .dynamic_imports
                .iter()
                .map(|s| s.to_string())
                .collect(),
        };
        if let Ok(mut guard) = self.chunks.lock() {
            guard.push(record);
        }
        async { Ok(None) }
    }

    fn register_hook_usage(&self) -> HookUsage {
        if self.bridge.is_some() {
            HookUsage::ResolveId | HookUsage::Load | HookUsage::Transform | HookUsage::RenderChunk
        } else {
            HookUsage::Load | HookUsage::RenderChunk
        }
    }
}

/// Matches a preliminary filename (possibly containing `!~{...}~` Rolldown hash placeholders)
/// against a finalized output filename.
fn matches_preliminary_filename(preliminary: &str, final_name: &str) -> bool {
    if preliminary == final_name {
        return true;
    }
    let mut pattern = String::with_capacity(preliminary.len());
    let mut rest = preliminary;
    while let Some(start) = rest.find("!~{") {
        pattern.push_str(&rest[..start]);
        let after_open = &rest[start + 3..];
        if let Some(end) = after_open.find("}~") {
            pattern.push('*');
            rest = &after_open[end + 2..];
        } else {
            pattern.push_str("!~{");
            rest = after_open;
        }
    }
    pattern.push_str(rest);
    if !pattern.contains('*') {
        return false;
    }
    matches_glob(&pattern, final_name)
}

// ---------------------------------------------------------------------------
// Public Entrypoints
// ---------------------------------------------------------------------------

/// Runs a production bundle via `rolldown::Bundler` on a single-threaded Tokio runtime.
pub fn build_bundle(
    config_json: &str,
    plugin_cb: VibeArborBundlerPluginCallback,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: *mut c_void,
) -> Result<BuildReportJson, BuildReportJson> {
    let config: BuildConfigJson = serde_json::from_str(config_json)
        .map_err(|e| BuildReportJson::error_report(format!("invalid build_config_json: {e}")))?;

    if config.sandbox_root.trim().is_empty() {
        return Err(BuildReportJson::error_report(
            "sandboxRoot must not be empty",
        ));
    }
    let canon_sandbox_root = fs::canonicalize(&config.sandbox_root).map_err(|e| {
        BuildReportJson::error_report(format!(
            "failed to canonicalize sandboxRoot '{}': {e}",
            config.sandbox_root
        ))
    })?;
    if !canon_sandbox_root.is_dir() {
        return Err(BuildReportJson::error_report(format!(
            "sandboxRoot '{}' is not a directory",
            config.sandbox_root
        )));
    }
    if is_denied_sandbox_path(&canon_sandbox_root) {
        return Err(BuildReportJson::error_report(
            "sandboxRoot cannot point to a protected path",
        ));
    }

    let raw_cwd = if config.cwd.trim().is_empty() {
        config.sandbox_root.as_str()
    } else {
        config.cwd.as_str()
    };
    let canon_cwd = resolve_sandbox_path(raw_cwd, &canon_sandbox_root, &canon_sandbox_root)
        .map_err(BuildReportJson::error_report)?;
    if !canon_cwd.is_dir() {
        return Err(BuildReportJson::error_report(format!(
            "cwd '{}' is not a directory",
            canon_cwd.display()
        )));
    }

    if config.input.is_empty() {
        return Err(BuildReportJson::error_report(
            "input entries must not be empty",
        ));
    }

    let mut input_items = Vec::with_capacity(config.input.len());
    for entry in &config.input {
        let (name, raw_import) = match entry {
            InputEntryJson::Path(p) => (None, p.as_str()),
            InputEntryJson::Named { name, import } => (name.clone(), import.as_str()),
        };
        let resolved_entry = resolve_sandbox_path(raw_import, &canon_cwd, &canon_sandbox_root)
            .map_err(BuildReportJson::error_report)?;
        if !resolved_entry.is_file() {
            return Err(BuildReportJson::error_report(format!(
                "input entry does not exist: '{}'",
                resolved_entry.display()
            )));
        }
        input_items.push(InputItem {
            name,
            import: resolved_entry.to_string_lossy().into_owned(),
        });
    }

    let safe_out_dir =
        resolve_sandbox_path(&config.out_dir, &canon_cwd, &canon_sandbox_root)
            .map_err(BuildReportJson::error_report)?;
    if safe_out_dir == canon_sandbox_root {
        return Err(BuildReportJson::error_report(
            "sandbox error: outDir cannot be equal to sandboxRoot",
        ));
    }

    let format = match config.format.trim().to_ascii_lowercase().as_str() {
        "" | "esm" | "es" => OutputFormat::Esm,
        "cjs" | "commonjs" => OutputFormat::Cjs,
        "iife" => OutputFormat::Iife,
        other => {
            return Err(BuildReportJson::error_report(format!(
                "unsupported output format '{other}' (expected esm, cjs, or iife)"
            )))
        }
    };

    let platform = match config.platform.trim().to_ascii_lowercase().as_str() {
        "" | "browser" => Platform::Browser,
        "node" => Platform::Node,
        "neutral" => Platform::Neutral,
        other => {
            return Err(BuildReportJson::error_report(format!(
                "unsupported platform '{other}' (expected browser, node, or neutral)"
            )))
        }
    };

    let sourcemap = match config.sourcemap {
        SourceMapOption::Disabled => None,
        SourceMapOption::File => Some(SourceMapType::File),
        SourceMapOption::Inline => Some(SourceMapType::Inline),
        SourceMapOption::Hidden => Some(SourceMapType::Hidden),
    };

    let minify = match &config.minify {
        MinifyOption::Bool(true) => Some(RawMinifyOptions::Bool(true)),
        MinifyOption::Bool(false) => Some(RawMinifyOptions::Bool(false)),
        MinifyOption::Mode(m) if m.eq_ignore_ascii_case("dceOnly") => {
            Some(RawMinifyOptions::DeadCodeEliminationOnly)
        }
        MinifyOption::Mode(m) if m.eq_ignore_ascii_case("true") => {
            Some(RawMinifyOptions::Bool(true))
        }
        _ => Some(RawMinifyOptions::Bool(false)),
    };

    // Build alias entries with sandbox-safe path resolution for relative/absolute filesystem targets.
    let mut alias_entries: Vec<(String, Vec<Option<String>>)> =
        Vec::with_capacity(config.resolve.alias.len());
    for (key, target) in &config.resolve.alias {
        let trimmed_target = target.trim();
        let resolved_target = if trimmed_target.starts_with('.')
            || trimmed_target.starts_with('/')
        {
            let safe = resolve_sandbox_path(trimmed_target, &canon_cwd, &canon_sandbox_root)
                .map_err(BuildReportJson::error_report)?;
            safe.to_string_lossy().into_owned()
        } else {
            trimmed_target.to_string()
        };
        alias_entries.push((key.clone(), vec![Some(resolved_target)]));
    }

    let tsconfig = if let Some(ts_path) = config
        .resolve
        .tsconfig_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let safe_ts = resolve_sandbox_path(ts_path, &canon_cwd, &canon_sandbox_root)
            .map_err(BuildReportJson::error_report)?;
        Some(TsConfig::Manual(safe_ts))
    } else if let Some(found_ts) = find_sandbox_tsconfig(&canon_cwd, &canon_sandbox_root) {
        Some(TsConfig::Manual(found_ts))
    } else {
        Some(TsConfig::Auto(false))
    };

    if let Some(tpl) = config.entry_file_names.as_deref().filter(|s| !s.is_empty()) {
        validate_output_filename_template(tpl, "entryFileNames")
            .map_err(BuildReportJson::error_report)?;
    }
    if let Some(tpl) = config.chunk_file_names.as_deref().filter(|s| !s.is_empty()) {
        validate_output_filename_template(tpl, "chunkFileNames")
            .map_err(BuildReportJson::error_report)?;
    }
    if let Some(tpl) = config.asset_file_names.as_deref().filter(|s| !s.is_empty()) {
        validate_output_filename_template(tpl, "assetFileNames")
            .map_err(BuildReportJson::error_report)?;
    }

    let default_extensions = vec![
        ".tsx".to_string(),
        ".ts".to_string(),
        ".jsx".to_string(),
        ".js".to_string(),
        ".mjs".to_string(),
        ".cjs".to_string(),
        ".json".to_string(),
    ];
    let default_conditions = match platform {
        Platform::Browser => vec![
            "browser".to_string(),
            "module".to_string(),
            "import".to_string(),
            "default".to_string(),
        ],
        Platform::Node => vec![
            "node".to_string(),
            "module".to_string(),
            "import".to_string(),
            "default".to_string(),
        ],
        Platform::Neutral => vec![
            "module".to_string(),
            "import".to_string(),
            "default".to_string(),
        ],
    };
    let default_main_fields = match platform {
        Platform::Browser => vec![
            "browser".to_string(),
            "module".to_string(),
            "main".to_string(),
        ],
        Platform::Node => vec!["module".to_string(), "main".to_string()],
        Platform::Neutral => vec!["main".to_string()],
    };

    let resolve_options = ResolveOptions {
        alias: if alias_entries.is_empty() {
            None
        } else {
            Some(alias_entries)
        },
        extensions: Some(if config.resolve.extensions.is_empty() {
            default_extensions
        } else {
            config.resolve.extensions.clone()
        }),
        condition_names: Some(if config.resolve.conditions.is_empty() {
            default_conditions
        } else {
            config.resolve.conditions.clone()
        }),
        main_fields: Some(if config.resolve.main_fields.is_empty() {
            default_main_fields
        } else {
            config.resolve.main_fields.clone()
        }),
        symlinks: Some(true),
        ..Default::default()
    };

    let external_patterns = config.external.clone();
    let is_node_platform = platform == Platform::Node;
    let external = IsExternal::Fn(Some(Arc::new(move |specifier, _importer, _is_resolved| {
        let is_ext = is_external_specifier(specifier, &external_patterns, is_node_platform);
        Box::pin(async move { Ok(is_ext) })
    })));

    let splitting_enabled = match format {
        OutputFormat::Iife => false,
        _ => config.splitting.unwrap_or(true),
    };

    let define_map = if config.define.is_empty() {
        None
    } else {
        Some(
            config
                .define
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
        )
    };

    let transform = if config.target.is_some() || config.jsx_import_source.is_some() {
        Some(BundlerTransformOptions {
            jsx: Some(Either::Right(RolldownJsxOptions {
                runtime: Some("automatic".to_string()),
                import_source: config.jsx_import_source.clone(),
                development: Some(false),
                ..Default::default()
            })),
            target: config.target.clone().map(Either::Left),
            ..Default::default()
        })
    } else {
        Some(BundlerTransformOptions {
            jsx: Some(Either::Right(RolldownJsxOptions {
                runtime: Some("automatic".to_string()),
                development: Some(false),
                ..Default::default()
            })),
            ..Default::default()
        })
    };

    let bundler_options = BundlerOptions {
        input: Some(input_items),
        cwd: Some(canon_cwd),
        external: Some(external),
        platform: Some(platform),
        name: config.global_name.clone(),
        entry_filenames: config
            .entry_file_names
            .clone()
            .filter(|s| !s.is_empty())
            .map(ChunkFilenamesOutputOption::from),
        chunk_filenames: config
            .chunk_file_names
            .clone()
            .filter(|s| !s.is_empty())
            .map(ChunkFilenamesOutputOption::from),
        asset_filenames: config
            .asset_file_names
            .clone()
            .filter(|s| !s.is_empty())
            .map(AssetFilenamesOutputOption::from),
        dir: Some(safe_out_dir.to_string_lossy().into_owned()),
        format: Some(format),
        sourcemap,
        resolve: Some(resolve_options),
        treeshake: TreeshakeOptions::Boolean(true),
        minify,
        define: define_map,
        code_splitting: Some(CodeSplittingMode::Bool(splitting_enabled)),
        transform,
        tsconfig,
        ..Default::default()
    };

    let bridge = plugin_cb.map(|cb| PluginCallbackBridge {
        plugin_cb: Some(cb),
        free_cb,
        cb_ctx: cb_ctx as usize,
    });
    let chunks_store = Arc::new(Mutex::new(Vec::new()));
    let plugin = VibeArborSandboxAndHookPlugin::new_shared(VibeArborSandboxAndHookPlugin {
        canon_sandbox_root,
        bridge,
        chunks: Arc::clone(&chunks_store),
    });

    let rt = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| {
            BuildReportJson::error_report(format!("failed to create tokio runtime: {e}"))
        })?;

    let mut bundler = Bundler::with_plugins(bundler_options, vec![plugin])
        .map_err(|e| BuildReportJson::error_report(format!("{e}")))?;

    let bundle_output = rt
        .block_on(bundler.write())
        .map_err(|e| BuildReportJson::error_report(format!("{e}")))?;

    let recorded_chunks = chunks_store
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();

    let all_filenames: HashSet<String> = bundle_output
        .assets
        .iter()
        .map(|o| o.filename().to_string())
        .collect();

    // Map preliminary chunk filenames -> finalized output filenames so `imports` / `dynamicImports` resolve cleanly.
    let mut prelim_to_final: HashMap<String, String> = HashMap::new();
    for meta in &recorded_chunks {
        if let Some(matched) = all_filenames
            .iter()
            .find(|fname| !fname.ends_with(".map") && matches_preliminary_filename(&meta.preliminary_filename, fname))
        {
            prelim_to_final.insert(meta.preliminary_filename.clone(), matched.clone());
        }
    }

    let mut outputs = Vec::with_capacity(bundle_output.assets.len());
    for asset in &bundle_output.assets {
        let file_name = asset.filename().to_string();
        let size_bytes = asset.content_as_bytes().len();
        let is_map = file_name.ends_with(".map");
        let chunk_meta = if !is_map {
            recorded_chunks
                .iter()
                .find(|m| matches_preliminary_filename(&m.preliminary_filename, &file_name))
        } else {
            None
        };

        let (kind, is_entry, is_dynamic_entry, imports, dynamic_imports, source_map_file) =
            if let Some(meta) = chunk_meta {
                let resolved_imports = meta
                    .imports
                    .iter()
                    .map(|p| prelim_to_final.get(p).cloned().unwrap_or_else(|| p.clone()))
                    .collect();
                let resolved_dyn_imports = meta
                    .dynamic_imports
                    .iter()
                    .map(|p| prelim_to_final.get(p).cloned().unwrap_or_else(|| p.clone()))
                    .collect();
                let map_candidate = format!("{file_name}.map");
                let map_file = if all_filenames.contains(&map_candidate) {
                    Some(map_candidate)
                } else {
                    None
                };
                (
                    "chunk".to_string(),
                    meta.is_entry,
                    meta.is_dynamic_entry,
                    resolved_imports,
                    resolved_dyn_imports,
                    map_file,
                )
            } else {
                (
                    "asset".to_string(),
                    false,
                    false,
                    Vec::new(),
                    Vec::new(),
                    None,
                )
            };

        outputs.push(BuildOutputItemJson {
            file_name,
            kind,
            is_entry,
            is_dynamic_entry,
            imports,
            dynamic_imports,
            size_bytes,
            source_map_file,
        });
    }

    let warnings: Vec<String> = bundle_output
        .warnings
        .iter()
        .map(ToString::to_string)
        .collect();

    Ok(BuildReportJson {
        exit_code: 0,
        outputs,
        warnings,
        error: None,
    })
}

/// Minifies a JS/TS/JSX module via `oxc_minifier` + `oxc_codegen`.
pub fn minify_module(source: &str, filename: &str, options_json: &str) -> TransformOutput {
    let opts: MinifyModuleOptionsJson = if options_json.trim().is_empty() {
        MinifyModuleOptionsJson::default()
    } else {
        match serde_json::from_str(options_json) {
            Ok(parsed) => parsed,
            Err(e) => {
                return TransformOutput {
                    exit_code: 1,
                    code: None,
                    map: None,
                    exports_json: None,
                    error: Some(format!("invalid options_json: {e}")),
                };
            }
        }
    };

    let allocator = Allocator::default();
    let source_type = source_type_for_filename(filename);
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if parsed.diagnostics.has_errors() {
        let (diag_json, err_text) = diagnostics_to_json_and_text(source, &parsed.diagnostics);
        return TransformOutput {
            exit_code: 1,
            code: None,
            map: None,
            exports_json: Some(diag_json),
            error: Some(err_text),
        };
    }

    let mut program = parsed.program;

    // Lower TS/JSX to plain JS before minification if needed.
    if source_type.is_typescript() || source_type.is_jsx() {
        let scoping = SemanticBuilder::new()
            .with_excess_capacity(2.0)
            .with_enum_eval(true)
            .build(&program)
            .semantic
            .into_scoping();
        let mut tx_options = TransformOptions::default();
        tx_options.typescript = TypeScriptOptions {
            only_remove_type_imports: false,
            ..TypeScriptOptions::default()
        };
        tx_options.jsx = JsxOptions {
            runtime: JsxRuntime::Automatic,
            development: false,
            ..JsxOptions::default()
        };
        let tx_ret = Transformer::new(&allocator, Path::new(filename), &tx_options)
            .build_with_scoping(scoping, &mut program);
        if tx_ret.diagnostics.has_errors() {
            let errs: Vec<_> = tx_ret.diagnostics.into_vec();
            let (diag_json, err_text) = diagnostics_to_json_and_text(source, &errs);
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: Some(diag_json),
                error: Some(err_text),
            };
        }
    }

    let enable_mangle = opts.mangle.unwrap_or(true);
    let enable_compress = opts.compress.unwrap_or(true);
    let keep_names = opts.keep_names.unwrap_or(false);
    let mut compress_opts = CompressOptions::smallest();
    compress_opts.keep_names = CompressOptionsKeepNames {
        function: keep_names,
        class: keep_names,
    };
    if let Some(drop_console) = opts.drop_console {
        compress_opts.drop_console = drop_console;
    }
    if let Some(drop_debugger) = opts.drop_debugger {
        compress_opts.drop_debugger = drop_debugger;
    }
    let mangle_opts = MangleOptions {
        top_level: Some(false),
        keep_names: MangleOptionsKeepNames {
            function: keep_names,
            class: keep_names,
        },
        ..MangleOptions::default()
    };

    let minifier_opts = MinifierOptions {
        mangle: if enable_mangle {
            Some(mangle_opts)
        } else {
            None
        },
        mangle_properties: None,
        compress: if enable_compress {
            Some(compress_opts)
        } else {
            None
        },
    };
    Minifier::new(minifier_opts).minify(&allocator, &mut program);

    let mut codegen_options = CodegenOptions::minify();
    if opts.sourcemap.unwrap_or(false) {
        codegen_options.source_map_path = Some(PathBuf::from(filename));
    }
    let generated = Codegen::new()
        .with_options(codegen_options)
        .build(&program);

    TransformOutput {
        exit_code: 0,
        code: Some(generated.code),
        map: generated.map.map(|m| m.to_json_string()),
        exports_json: None,
        error: None,
    }
}

// ---------------------------------------------------------------------------
// Real Rolldown Unit Tests (`--features full-tooling`)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;
    use std::sync::atomic::AtomicU64;

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn make_temp_project(prefix: &str) -> PathBuf {
        let seq = TEST_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "vibearbor-m18-{prefix}-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn esm_bundle_treeshaking_and_minification() {
        let root = make_temp_project("esm-minify");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();

        fs::write(
            src_dir.join("math.ts"),
            r#"
            export function usedAdd(a: number, b: number): number {
                return a + b;
            }
            export function unusedDeadHelper(): string {
                return "DEAD_HELPER_SENTINEL_SHOULD_NOT_APPEAR";
            }
            "#,
        )
        .unwrap();

        fs::write(
            src_dir.join("main.tsx"),
            r#"
            import { usedAdd } from "./math";
            const total: number = usedAdd(20, 22);
            if (false) {
                console.log("DEAD_BRANCH_SENTINEL");
            }
            export const result = total;
            console.log("RESULT:", total);
            "#,
        )
        .unwrap();

        let cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/main.tsx"],
            "outDir": "dist",
            "format": "esm",
            "platform": "browser",
            "minify": true,
            "sourcemap": "linked",
            "entryFileNames": "assets/[name]-[hash].js"
        })
        .to_string();

        let report = build_bundle(&cfg, None, None, ptr::null_mut())
            .expect("esm bundle should succeed");
        assert_eq!(report.exit_code, 0);

        let entry_chunk = report
            .outputs
            .iter()
            .find(|o| o.kind == "chunk" && o.is_entry)
            .expect("should emit an entry chunk");
        assert!(entry_chunk.file_name.starts_with("assets/main-"));
        assert!(entry_chunk.file_name.ends_with(".js"));
        assert!(entry_chunk.source_map_file.is_some());

        let emitted_js = fs::read_to_string(root.join("dist").join(&entry_chunk.file_name)).unwrap();
        assert!(emitted_js.contains("RESULT:"));
        assert!(!emitted_js.contains("DEAD_HELPER_SENTINEL_SHOULD_NOT_APPEAR"));
        assert!(!emitted_js.contains("DEAD_BRANCH_SENTINEL"));

        let map_name = entry_chunk.source_map_file.as_ref().unwrap();
        let emitted_map = fs::read_to_string(root.join("dist").join(map_name)).unwrap();
        assert!(emitted_map.contains("\"mappings\""));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn dynamic_import_code_splitting_emits_multiple_chunks() {
        let root = make_temp_project("splitting");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();

        fs::write(
            src_dir.join("lazy-chart.ts"),
            r#"
            export function renderProgramComparison(name: string): string {
                return `ComparateurProgrammes2027:${name}`;
            }
            "#,
        )
        .unwrap();

        fs::write(
            src_dir.join("entry.ts"),
            r#"
            export async function boot(name: string): Promise<string> {
                const mod = await import("./lazy-chart");
                return mod.renderProgramComparison(name);
            }
            "#,
        )
        .unwrap();

        let cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/entry.ts"],
            "outDir": "dist",
            "format": "esm",
            "platform": "browser",
            "splitting": true,
            "entryFileNames": "assets/[name].js",
            "chunkFileNames": "assets/chunk-[name]-[hash].js"
        })
        .to_string();

        let report = build_bundle(&cfg, None, None, ptr::null_mut())
            .expect("split bundle should succeed");
        let chunks: Vec<_> = report.outputs.iter().filter(|o| o.kind == "chunk").collect();
        assert!(
            chunks.len() >= 2,
            "expected entry + dynamic chunk, got {} chunks: {:?}",
            chunks.len(),
            chunks
        );
        let entry = chunks.iter().find(|c| c.is_entry).unwrap();
        assert!(!entry.dynamic_imports.is_empty());
        assert!(chunks.iter().any(|c| c.is_dynamic_entry));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn ssr_bundle_externalizes_node_builtins_in_esm_and_cjs() {
        let root = make_temp_project("ssr");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();

        fs::write(
            src_dir.join("entry-server.ts"),
            r#"
            import fs from "node:fs";
            import path from "node:path";
            export function render(dir: string): string {
                return path.join(dir, fs.existsSync(dir) ? "ok" : "missing");
            }
            "#,
        )
        .unwrap();

        for (fmt, out_dir, expected_marker) in [
            ("esm", "dist/server-esm", "node:fs"),
            ("cjs", "dist/server-cjs", "require(\"node:fs\")"),
        ] {
            let cfg = serde_json::json!({
                "sandboxRoot": root.to_string_lossy(),
                "cwd": root.to_string_lossy(),
                "input": ["src/entry-server.ts"],
                "outDir": out_dir,
                "format": fmt,
                "platform": "node",
                "minify": false,
                "entryFileNames": "entry-server.js"
            })
            .to_string();

            let report = build_bundle(&cfg, None, None, ptr::null_mut())
                .expect("SSR bundle should succeed");
            assert_eq!(report.exit_code, 0);
            let js = fs::read_to_string(root.join(out_dir).join("entry-server.js")).unwrap();
            assert!(
                js.contains(expected_marker),
                "expected '{expected_marker}' in {fmt} SSR output:\n{js}"
            );
        }

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn sandbox_escape_and_git_rejected() {
        let root = make_temp_project("sandbox");
        let outside = make_temp_project("outside");
        let src_dir = root.join("src");
        let git_dir = root.join(".git");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&git_dir).unwrap();

        fs::write(src_dir.join("ok.ts"), "export const x = 1;\n").unwrap();
        fs::write(outside.join("secret.ts"), "export const s = 42;\n").unwrap();
        fs::write(git_dir.join("config"), "[core]\n").unwrap();

        // 1. Input outside sandboxRoot
        let bad_input = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": [outside.join("secret.ts").to_string_lossy()],
            "outDir": "dist"
        })
        .to_string();
        assert!(build_bundle(&bad_input, None, None, ptr::null_mut()).is_err());

        // 2. outDir escaping sandboxRoot
        let bad_outdir = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/ok.ts"],
            "outDir": "../outside-dist"
        })
        .to_string();
        assert!(build_bundle(&bad_outdir, None, None, ptr::null_mut()).is_err());

        // 3. outDir equal to sandboxRoot
        let root_outdir = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/ok.ts"],
            "outDir": "."
        })
        .to_string();
        assert!(build_bundle(&root_outdir, None, None, ptr::null_mut()).is_err());

        // 4. Import inside .git/
        fs::write(
            src_dir.join("bad-git-import.ts"),
            "import '../.git/config';\nexport const a = 1;\n",
        )
        .unwrap();
        let bad_git = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/bad-git-import.ts"],
            "outDir": "dist"
        })
        .to_string();
        assert!(build_bundle(&bad_git, None, None, ptr::null_mut()).is_err());

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn minify_module_produces_compact_js_and_sourcemap() {
        let src = r#"
        export function greetProgram(programTitle: string, year: number): string {
            const unusedLocal = 12345;
            if (false) {
                return "never";
            }
            return `${programTitle}-${year}`;
        }
        "#;
        let out = minify_module(
            src,
            "src/greet.ts",
            r#"{"sourcemap":true,"mangle":true,"compress":true}"#,
        );
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("minified code expected");
        assert!(!code.contains("unusedLocal"));
        assert!(!code.contains("never"));
        assert!(code.len() < src.len());
        let map = out.map.expect("sourcemap expected");
        assert!(map.contains("\"mappings\""));
    }

    #[test]
    fn comparateur_end_to_end_with_plugin_callbacks_and_jsx() {
        #[derive(Default)]
        struct HookLog {
            events: Mutex<Vec<String>>,
        }

        unsafe extern "C" fn test_plugin_cb(
            ctx: *mut c_void,
            event_json: *const c_char,
        ) -> *mut c_char {
            let log = &*(ctx as *const HookLog);
            let raw = CStr::from_ptr(event_json).to_str().unwrap();
            let v: serde_json::Value = serde_json::from_str(raw).unwrap();
            let hook = v["hook"].as_str().unwrap_or("");
            if let Ok(mut guard) = log.events.lock() {
                guard.push(hook.to_string());
            }

            let resp = match hook {
                "resolve_id" => {
                    let spec = v["specifier"].as_str().unwrap_or("");
                    if spec == "virtual:comparateur-meta" {
                        Some(serde_json::json!({ "resolvedId": "\0virtual:comparateur-meta" }))
                    } else {
                        None
                    }
                }
                "load" => {
                    let id = v["id"].as_str().unwrap_or("");
                    if id == "\0virtual:comparateur-meta" {
                        Some(serde_json::json!({
                            "code": "export const YEAR = 2027;",
                            "moduleType": "js"
                        }))
                    } else if id.ends_with("?raw") {
                        let clean = id.trim_end_matches("?raw");
                        let text = fs::read_to_string(clean).unwrap();
                        let lit = serde_json::to_string(&text).unwrap();
                        Some(serde_json::json!({
                            "code": format!("export default {lit};"),
                            "moduleType": "js"
                        }))
                    } else if id.ends_with(".css") {
                        Some(serde_json::json!({
                            "code": "export default \"\";",
                            "moduleType": "js"
                        }))
                    } else {
                        None
                    }
                }
                "transform" => {
                    let id = v["id"].as_str().unwrap_or("");
                    if id.ends_with("card.tsx") {
                        let code = v["code"].as_str().unwrap_or("");
                        Some(serde_json::json!({
                            "code": code.replace("__TRANSFORM_TOKEN__", "Comparateur2027"),
                            "moduleType": "tsx"
                        }))
                    } else {
                        None
                    }
                }
                _ => None,
            };

            match resp {
                Some(obj) => CString::new(obj.to_string()).unwrap().into_raw(),
                None => ptr::null_mut(),
            }
        }

        unsafe extern "C" fn test_free_cb(ptr: *mut c_void) {
            if !ptr.is_null() {
                let _ = CString::from_raw(ptr.cast());
            }
        }

        let root = make_temp_project("comparateur-e2e");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();

        fs::write(src_dir.join("styles.css"), "body { color: #000; }\n").unwrap();
        fs::write(src_dir.join("manifesto.txt"), "Programme 2027").unwrap();
        fs::write(
            src_dir.join("card.tsx"),
            r#"
            export function ProgramCard({ label }: { label: string }) {
                return <div data-tag="__TRANSFORM_TOKEN__">{label}</div>;
            }
            "#,
        )
        .unwrap();
        fs::write(
            src_dir.join("main.tsx"),
            r#"
            import "./styles.css";
            import { YEAR } from "virtual:comparateur-meta";
            import rawManifesto from "./manifesto.txt?raw";
            import { ProgramCard } from "./card";

            export async function boot() {
                const lazy = await import("./card");
                return { YEAR, rawManifesto, ProgramCard, lazy };
            }
            "#,
        )
        .unwrap();

        let hook_log = HookLog::default();
        let cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/main.tsx"],
            "outDir": "dist",
            "format": "esm",
            "platform": "browser",
            "minify": true,
            "sourcemap": "linked",
            "external": ["react/jsx-runtime"],
            "splitting": true,
            "entryFileNames": "assets/[name]-[hash].js",
            "chunkFileNames": "assets/[name]-[hash].js"
        })
        .to_string();

        let report = build_bundle(
            &cfg,
            Some(test_plugin_cb),
            Some(test_free_cb),
            &hook_log as *const HookLog as *mut c_void,
        )
        .expect("e2e ComparateurProgrammes2027 bundle should succeed");
        assert_eq!(report.exit_code, 0);

        let entry = report
            .outputs
            .iter()
            .find(|o| o.kind == "chunk" && o.is_entry)
            .unwrap();
        let js = fs::read_to_string(root.join("dist").join(&entry.file_name)).unwrap();
        assert!(js.contains("2027"));
        assert!(js.contains("Programme 2027"));
        assert!(js.contains("Comparateur2027"));

        let events = hook_log.events.lock().unwrap();
        assert!(events.contains(&"resolve_id".to_string()));
        assert!(events.contains(&"load".to_string()));
        assert!(events.contains(&"transform".to_string()));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn rejects_symlink_escape_db_dotenv_alias_template_and_hook_escape() {
        let root = make_temp_project("security-regressions");
        let outside = make_temp_project("security-outside");
        let src_dir = root.join("src");
        let db_dir = root.join("VibeArborInternal.noindex/db");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&db_dir).unwrap();

        fs::write(src_dir.join("ok.ts"), "export const ok = 1;\n").unwrap();
        fs::write(outside.join("secret.ts"), "export const s = 42;\n").unwrap();
        fs::write(db_dir.join("store.ts"), "export const db = 1;\n").unwrap();
        fs::write(root.join(".env"), "SECRET=123\n").unwrap();
        fs::write(root.join(".env.local"), "SECRET=456\n").unwrap();

        // 1. Symlink inside sandbox pointing outside
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(outside.join("secret.ts"), src_dir.join("link-out.ts"))
                .unwrap();
            fs::write(
                src_dir.join("use-link.ts"),
                "import { s } from './link-out';\nexport const x = s;\n",
            )
            .unwrap();
            let symlink_cfg = serde_json::json!({
                "sandboxRoot": root.to_string_lossy(),
                "cwd": root.to_string_lossy(),
                "input": ["src/use-link.ts"],
                "outDir": "dist"
            })
            .to_string();
            assert!(build_bundle(&symlink_cfg, None, None, ptr::null_mut()).is_err());
        }

        // 2. VibeArborInternal.noindex/db rejection (relative and absolute)
        assert!(is_denied_sandbox_path(Path::new(
            "VibeArborInternal.noindex/db/store.ts"
        )));
        assert!(validate_loaded_id(
            "VibeArborInternal.noindex/db/store.ts",
            "VibeArborInternal.noindex/db/store.ts",
            &root
        )
        .is_err());
        fs::write(
            src_dir.join("bad-db.ts"),
            "import { db } from '../VibeArborInternal.noindex/db/store';\nexport const a = db;\n",
        )
        .unwrap();
        let db_cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/bad-db.ts"],
            "outDir": "dist"
        })
        .to_string();
        assert!(build_bundle(&db_cfg, None, None, ptr::null_mut()).is_err());

        // 3. .env and .env.local rejection
        assert!(is_denied_sandbox_path(Path::new(".env")));
        assert!(is_denied_sandbox_path(Path::new("sub/.env.local")));
        let env_input_cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": [".env"],
            "outDir": "dist"
        })
        .to_string();
        assert!(build_bundle(&env_input_cfg, None, None, ptr::null_mut()).is_err());

        // 4. resolve.alias escape rejection
        let alias_escape_cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/ok.ts"],
            "outDir": "dist",
            "resolve": {
                "alias": {
                    "@secret": outside.to_string_lossy()
                }
            }
        })
        .to_string();
        assert!(build_bundle(&alias_escape_cfg, None, None, ptr::null_mut()).is_err());

        // 5. Output filename template traversal rejection
        for (field, tpl) in [
            ("entryFileNames", "../escape.js"),
            ("chunkFileNames", "/abs-chunk.js"),
            ("assetFileNames", "assets/../../escape.css"),
        ] {
            let tpl_cfg = serde_json::json!({
                "sandboxRoot": root.to_string_lossy(),
                "cwd": root.to_string_lossy(),
                "input": ["src/ok.ts"],
                "outDir": "dist",
                field: tpl
            })
            .to_string();
            assert!(
                build_bundle(&tpl_cfg, None, None, ptr::null_mut()).is_err(),
                "expected template rejection for {field}={tpl}"
            );
        }

        // 6. resolve_id hook returning out-of-sandbox path is rejected
        unsafe extern "C" fn escape_resolve_cb(
            _ctx: *mut c_void,
            event_json: *const c_char,
        ) -> *mut c_char {
            let raw = CStr::from_ptr(event_json).to_str().unwrap();
            let v: serde_json::Value = serde_json::from_str(raw).unwrap();
            if v["hook"].as_str() == Some("resolve_id")
                && v["specifier"].as_str() == Some("virtual:escape")
            {
                return CString::new(r#"{"resolvedId":"../outside/secret.ts"}"#)
                    .unwrap()
                    .into_raw();
            }
            ptr::null_mut()
        }
        unsafe extern "C" fn free_cstr(ptr: *mut c_void) {
            if !ptr.is_null() {
                let _ = CString::from_raw(ptr.cast());
            }
        }
        fs::write(
            src_dir.join("hook-escape.ts"),
            "import 'virtual:escape';\nexport const h = 1;\n",
        )
        .unwrap();
        let hook_cfg = serde_json::json!({
            "sandboxRoot": root.to_string_lossy(),
            "cwd": root.to_string_lossy(),
            "input": ["src/hook-escape.ts"],
            "outDir": "dist"
        })
        .to_string();
        assert!(build_bundle(
            &hook_cfg,
            Some(escape_resolve_cb),
            Some(free_cstr),
            ptr::null_mut()
        )
        .is_err());

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn c_abi_build_bundle_and_minify_module_entrypoints() {
        let root = make_temp_project("c-abi");
        let src_dir = root.join("src");
        fs::create_dir_all(&src_dir).unwrap();
        fs::write(
            src_dir.join("index.ts"),
            "export const greeting: string = 'hello c abi';\n",
        )
        .unwrap();

        let cfg = CString::new(
            serde_json::json!({
                "sandboxRoot": root.to_string_lossy(),
                "cwd": root.to_string_lossy(),
                "input": ["src/index.ts"],
                "outDir": "dist",
                "format": "esm"
            })
            .to_string(),
        )
        .unwrap();

        let mut report_ptr: *mut c_char = ptr::null_mut();
        let rc = unsafe {
            crate::vibearbor_runtime_build_bundle(
                cfg.as_ptr(),
                None,
                None,
                ptr::null_mut(),
                &mut report_ptr,
            )
        };
        assert_eq!(rc, 0);
        assert!(!report_ptr.is_null());
        let report_str = unsafe { CStr::from_ptr(report_ptr) }
            .to_str()
            .unwrap()
            .to_string();
        unsafe { crate::vibearbor_runtime_string_free(report_ptr) };

        let parsed: serde_json::Value = serde_json::from_str(&report_str).unwrap();
        assert_eq!(parsed["exitCode"].as_i64(), Some(0));
        assert!(!parsed["outputs"].as_array().unwrap().is_empty());

        let min_src = CString::new("export function keepMyFnName(a: number) { return a + 1; }").unwrap();
        let min_file = CString::new("fn.ts").unwrap();
        let min_opts = CString::new(r#"{"keepNames":true,"sourcemap":true}"#).unwrap();
        let min_res = unsafe {
            crate::vibearbor_runtime_minify_module(
                min_src.as_ptr(),
                min_file.as_ptr(),
                min_opts.as_ptr(),
            )
        };
        assert_eq!(min_res.exit_code, 0);
        let code = unsafe { CStr::from_ptr(min_res.code_utf8) }
            .to_str()
            .unwrap()
            .to_string();
        assert!(code.contains("keepMyFnName"));
        assert!(!min_res.map_utf8.is_null());
        unsafe { crate::vibearbor_transform_result_free(min_res) };

        let _ = fs::remove_dir_all(&root);
    }
}
