//! Multi-entry CJS->ESM dependency pre-bundler using `oxc` with dead-branch folding,
//! shared React singleton chunk splitting, barrel flattening, and `_metadata.json` caching.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

use oxc_allocator::Allocator;
use oxc_ast::ast::*;
use oxc_ast_visit::{walk, walk_mut, Visit, VisitMut};
use oxc_codegen::{Codegen, CodegenOptions, IndentChar};
use oxc_parser::Parser;
use oxc_resolver::{
    AliasValue, ResolveError, ResolveOptions, Resolver, TsconfigDiscovery, TsconfigOptions,
    TsconfigReferences,
};
use oxc_semantic::SemanticBuilder;
use oxc_span::SourceType;
use oxc_transformer::{JsxOptions, JsxRuntime, TransformOptions, Transformer, TypeScriptOptions};
use serde::{Deserialize, Serialize};

use crate::oxc_engine::{
    apply_defines, convert_esm_to_cjs_opts, is_simple_js_ident, js_str_lossy, parse_defines,
    parse_replacement_expr, source_type_for_filename, DefineEntry, SpanZeroer,
};
use crate::ws::sha1;

const SEED_ENTRIES: &[&str] = &[
    "react",
    "react/jsx-runtime",
    "react/jsx-dev-runtime",
    "react-dom",
    "react-dom/client",
    "scheduler",
    "use-sync-external-store/shim",
    "lucide-react",
    "zustand",
    "zod",
    "motion",
    "@tanstack/react-router",
    "@tanstack/react-query",
    "axios",
];

const STATIC_EXTS: &[&str] = &[
    "css", "scss", "sass", "less", "styl", "woff", "woff2", "ttf", "otf", "eot", "svg", "png",
    "jpg", "jpeg", "gif", "webp", "avif", "ico", "wasm", "mp3", "mp4", "webm", "pdf",
];

const SKIPPED_SCAN_DIRS: &[&str] = &["node_modules", ".git", "dist", "build", ".vibearbor"];

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub struct PrebundleOptions {
    pub entries: Option<Vec<String>>,
    pub include: Option<Vec<String>>,
    pub exclude: Option<Vec<String>>,
    pub defines: Option<BTreeMap<String, serde_json::Value>>,
    pub force: Option<bool>,
    #[serde(alias = "workspaceRoots")]
    pub workspace_roots: Option<Vec<String>>,
    #[serde(alias = "tsconfigPath")]
    pub tsconfig_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OptimizedDepInfo {
    pub file: String,
    pub needs_interop: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PrebundleMetadata {
    pub hash: String,
    pub shared_file: Option<String>,
    pub optimized: BTreeMap<String, OptimizedDepInfo>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct PrebundleReport {
    status: &'static str,
    cached: bool,
    hash: String,
    shared_file: Option<String>,
    optimized: BTreeMap<String, OptimizedDepInfo>,
    warnings: Vec<String>,
}

#[derive(Debug, Clone)]
enum EdgeTarget {
    Module(String),
    IgnoredStub,
    External,
    Missing(String),
}

struct BundledModule {
    id: String,
    display_path: String,
    is_cjs: bool,
    generated_body: String,
    edges: Vec<String>,
    named_exports: BTreeSet<String>,
    cjs_reexport_targets: Vec<String>,
    reexport_star_targets: Vec<String>,
}

/// Pre-bundles CJS/ESM dependencies for `project_root` into `out_dir`.
/// Returns JSON report string on success or `Err(message)`.
pub fn prebundle_deps(
    project_root: &Path,
    out_dir: &Path,
    options_json: Option<&str>,
) -> Result<String, String> {
    if project_root.as_os_str().is_empty() {
        return Err("project_root must not be empty".to_string());
    }
    if out_dir.as_os_str().is_empty() {
        return Err("out_dir must not be empty".to_string());
    }

    let canon_root = fs::canonicalize(project_root)
        .map_err(|e| format!("failed to canonicalize project_root: {e}"))?;
    if !canon_root.is_dir() {
        return Err(format!(
            "project_root '{}' is not a directory",
            project_root.display()
        ));
    }

    let opts: PrebundleOptions = match options_json.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => serde_json::from_str(raw).map_err(|e| format!("invalid options_json: {e}"))?,
        None => PrebundleOptions::default(),
    };

    let defines = build_defines(&opts)?;
    let resolver = build_bundler_resolver(&canon_root, &opts);

    let candidate_entries = discover_candidate_entries(&canon_root, &opts);
    let mut resolved_entries: BTreeMap<String, PathBuf> = BTreeMap::new();
    let mut warnings: Vec<String> = Vec::new();
    let is_auto_discovery = opts.entries.is_none();

    for spec in candidate_entries {
        if is_external_or_static_spec(&spec) {
            continue;
        }
        match resolve_from_dir(&resolver, &canon_root, &spec) {
            ResolveOutcome::Resolved(path) => {
                if is_auto_discovery {
                    let in_node_modules = path
                        .components()
                        .any(|c| matches!(c, Component::Normal(s) if s == "node_modules"));
                    let outside_root = !path.starts_with(&canon_root);
                    if !in_node_modules && !outside_root {
                        continue;
                    }
                }
                resolved_entries.insert(spec, path);
            }
            ResolveOutcome::Ignored | ResolveOutcome::External => {}
            ResolveOutcome::Missing(_) => {
                // Seed entries that aren't installed are silently skipped; explicit entries warn.
                let is_explicit = opts
                    .entries
                    .as_ref()
                    .is_some_and(|v| v.iter().any(|s| s == &spec))
                    || opts
                        .include
                        .as_ref()
                        .is_some_and(|v| v.iter().any(|s| s == &spec));
                if is_explicit {
                    warnings.push(format!("entry '{spec}' could not be resolved"));
                }
            }
        }
    }

    let lockhash16 = compute_lockhash(&canon_root, &resolved_entries, &defines);
    let lockhash8 = &lockhash16[..8];

    fs::create_dir_all(out_dir)
        .map_err(|e| format!("failed to create out_dir '{}': {e}", out_dir.display()))?;
    let canon_out = fs::canonicalize(out_dir)
        .map_err(|e| format!("failed to canonicalize out_dir: {e}"))?;

    // Fast cache check via `_metadata.json`
    if !opts.force.unwrap_or(false) {
        if let Some(cached) = try_load_cached_metadata(&canon_out, &lockhash16, &resolved_entries) {
            let report = PrebundleReport {
                status: "ok",
                cached: true,
                hash: cached.hash,
                shared_file: cached.shared_file,
                optimized: cached.optimized,
                warnings: cached.warnings,
            };
            return serde_json::to_string(&report)
                .map_err(|e| format!("failed to serialize report: {e}"));
        }
    }

    if resolved_entries.is_empty() {
        let meta = PrebundleMetadata {
            hash: lockhash16.clone(),
            shared_file: None,
            optimized: BTreeMap::new(),
            warnings: warnings.clone(),
        };
        write_metadata(&canon_out, &meta)?;
        let report = PrebundleReport {
            status: "ok",
            cached: false,
            hash: meta.hash,
            shared_file: None,
            optimized: BTreeMap::new(),
            warnings,
        };
        return serde_json::to_string(&report)
            .map_err(|e| format!("failed to serialize report: {e}"));
    }

    // Build combined graph keyed by canonical path hash `m_<16hex>`
    let mut modules: HashMap<String, BundledModule> = HashMap::new();
    let mut path_to_id: HashMap<PathBuf, String> = HashMap::new();
    let mut queue: VecDeque<PathBuf> = VecDeque::new();
    let mut entry_root_ids: BTreeMap<String, String> = BTreeMap::new();

    for (spec, path) in &resolved_entries {
        let id = module_id_for_path(path);
        path_to_id.insert(path.clone(), id.clone());
        entry_root_ids.insert(spec.clone(), id.clone());
        queue.push_back(path.clone());
    }

    while let Some(mod_path) = queue.pop_front() {
        let id = path_to_id
            .get(&mod_path)
            .cloned()
            .unwrap_or_else(|| module_id_for_path(&mod_path));
        if modules.contains_key(&id) {
            continue;
        }

        let built = process_graph_module(
            &id,
            &mod_path,
            &canon_root,
            &resolver,
            &defines,
            &mut path_to_id,
            &mut queue,
            &mut warnings,
        );
        modules.insert(id, built);
    }

    // Determine reachability count per module from each entry
    let mut reach_count: HashMap<String, usize> = HashMap::new();
    let mut per_entry_reachable: BTreeMap<String, Vec<String>> = BTreeMap::new();

    for (spec, root_id) in &entry_root_ids {
        let mut visited = HashSet::new();
        let mut order = Vec::new();
        let mut bfs = VecDeque::new();
        visited.insert(root_id.clone());
        bfs.push_back(root_id.clone());

        while let Some(cur) = bfs.pop_front() {
            order.push(cur.clone());
            if let Some(m) = modules.get(&cur) {
                for dep_id in &m.edges {
                    if modules.contains_key(dep_id) && visited.insert(dep_id.clone()) {
                        bfs.push_back(dep_id.clone());
                    }
                }
            }
        }

        for mod_id in &order {
            *reach_count.entry(mod_id.clone()).or_insert(0) += 1;
        }
        per_entry_reachable.insert(spec.clone(), order);
    }

    let mut shared_ids: Vec<String> = reach_count
        .iter()
        .filter(|(_, &cnt)| cnt >= 2)
        .map(|(id, _)| id.clone())
        .collect();
    shared_ids.sort();
    let shared_set: HashSet<String> = shared_ids.iter().cloned().collect();

    clean_stale_chunks(&canon_out, lockhash8);

    // Emit shared chunk if any module is reachable from >= 2 entries
    let shared_file = if !shared_ids.is_empty() {
        let fname = format!("_shared-{lockhash8}.js");
        let code = emit_shared_chunk(&shared_ids, &modules);
        fs::write(canon_out.join(&fname), code)
            .map_err(|e| format!("failed to write shared chunk '{fname}': {e}"))?;
        Some(fname)
    } else {
        None
    };

    // Emit each entry chunk
    let mut optimized: BTreeMap<String, OptimizedDepInfo> = BTreeMap::new();
    for (spec, root_id) in &entry_root_ids {
        let safe_name = sanitize_entry_filename(spec);
        let fname = format!("{safe_name}-{lockhash8}.js");

        let reachable = per_entry_reachable
            .get(spec)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let local_ids: Vec<String> = reachable
            .iter()
            .filter(|id| !shared_set.contains(*id))
            .cloned()
            .collect();

        let (code, needs_interop) = emit_entry_chunk(
            spec,
            root_id,
            &local_ids,
            &shared_set,
            shared_file.as_deref(),
            &modules,
        );
        fs::write(canon_out.join(&fname), code)
            .map_err(|e| format!("failed to write entry chunk '{fname}': {e}"))?;

        optimized.insert(
            spec.clone(),
            OptimizedDepInfo {
                file: fname,
                needs_interop,
            },
        );
    }

    let meta = PrebundleMetadata {
        hash: lockhash16.clone(),
        shared_file: shared_file.clone(),
        optimized: optimized.clone(),
        warnings: warnings.clone(),
    };
    write_metadata(&canon_out, &meta)?;

    let report = PrebundleReport {
        status: "ok",
        cached: false,
        hash: lockhash16,
        shared_file,
        optimized,
        warnings,
    };
    serde_json::to_string(&report).map_err(|e| format!("failed to serialize report: {e}"))
}

fn build_defines(opts: &PrebundleOptions) -> Result<Vec<DefineEntry>, String> {
    let mut merged: BTreeMap<String, serde_json::Value> = BTreeMap::new();
    merged.insert(
        "process.env.NODE_ENV".to_string(),
        serde_json::Value::String("\"development\"".to_string()),
    );
    merged.insert(
        "__DEV__".to_string(),
        serde_json::Value::String("true".to_string()),
    );
    merged.insert(
        "import.meta.env.MODE".to_string(),
        serde_json::Value::String("\"development\"".to_string()),
    );
    merged.insert(
        "import.meta.env.DEV".to_string(),
        serde_json::Value::String("true".to_string()),
    );
    merged.insert(
        "import.meta.env.PROD".to_string(),
        serde_json::Value::String("false".to_string()),
    );

    if let Some(user_defs) = &opts.defines {
        for (k, v) in user_defs {
            merged.insert(k.clone(), v.clone());
        }
    }

    let json = serde_json::to_string(&merged).map_err(|e| format!("defines error: {e}"))?;
    parse_defines(Some(&json))
}

fn build_bundler_resolver(canon_root: &Path, opts: &PrebundleOptions) -> Resolver {
    let mut resolve_opts = ResolveOptions::default();
    resolve_opts.node_path = false;
    resolve_opts.condition_names = vec![
        "browser".to_string(),
        "import".to_string(),
        "module".to_string(),
        "development".to_string(),
        "default".to_string(),
    ];
    resolve_opts.main_fields = vec![
        "browser".to_string(),
        "module".to_string(),
        "main".to_string(),
    ];
    resolve_opts.extensions = vec![
        ".mjs".to_string(),
        ".js".to_string(),
        ".mts".to_string(),
        ".ts".to_string(),
        ".jsx".to_string(),
        ".tsx".to_string(),
        ".cjs".to_string(),
        ".json".to_string(),
    ];
    resolve_opts.extension_alias = vec![
        (
            ".js".to_string(),
            vec![".ts".to_string(), ".tsx".to_string(), ".js".to_string()],
        ),
        (
            ".jsx".to_string(),
            vec![".tsx".to_string(), ".jsx".to_string()],
        ),
        (
            ".mjs".to_string(),
            vec![".mts".to_string(), ".mjs".to_string()],
        ),
        (
            ".cjs".to_string(),
            vec![".cts".to_string(), ".cjs".to_string()],
        ),
    ];

    if let Some(tsconfig) = opts.tsconfig_path.as_deref().filter(|s| !s.is_empty()) {
        resolve_opts.tsconfig = Some(TsconfigDiscovery::Manual(TsconfigOptions {
            config_file: PathBuf::from(tsconfig),
            references: TsconfigReferences::Auto,
        }));
    } else {
        let root_tsconfig = canon_root.join("tsconfig.json");
        if root_tsconfig.is_file() {
            resolve_opts.tsconfig = Some(TsconfigDiscovery::Manual(TsconfigOptions {
                config_file: root_tsconfig,
                references: TsconfigReferences::Auto,
            }));
        }
    }

    // Add workspace root node_modules if specified
    if let Some(ws_roots) = &opts.workspace_roots {
        let mut modules = vec!["node_modules".to_string()];
        for root in ws_roots {
            let nm = Path::new(root).join("node_modules");
            if nm.is_dir() {
                modules.push(nm.to_string_lossy().into_owned());
            }
        }
        resolve_opts.modules = modules;
    }

    let _ = AliasValue::Path; // keep import tidy if unused
    Resolver::new(resolve_opts)
}

fn discover_candidate_entries(canon_root: &Path, opts: &PrebundleOptions) -> Vec<String> {
    let exclude: HashSet<&str> = opts
        .exclude
        .as_deref()
        .unwrap_or(&[])
        .iter()
        .map(String::as_str)
        .collect();
    let mut set: BTreeSet<String> = BTreeSet::new();

    if let Some(explicit) = &opts.entries {
        for s in explicit {
            if !exclude.contains(s.as_str()) {
                set.insert(s.clone());
            }
        }
    } else {
        for &seed in SEED_ENTRIES {
            if !exclude.contains(seed) {
                set.insert(seed.to_string());
            }
        }

        // Scan package.json dependencies
        let pkg_json_path = canon_root.join("package.json");
        if let Ok(raw) = fs::read_to_string(&pkg_json_path) {
            if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) {
                for field in ["dependencies", "peerDependencies"] {
                    if let Some(obj) = val.get(field).and_then(|v| v.as_object()) {
                        for dep in obj.keys() {
                            if !exclude.contains(dep.as_str()) {
                                set.insert(dep.clone());
                            }
                        }
                    }
                }
            }
        }

        // Scan installed @radix-ui/* packages
        let radix_dir = canon_root.join("node_modules/@radix-ui");
        if let Ok(entries) = fs::read_dir(&radix_dir) {
            for entry in entries.filter_map(Result::ok) {
                let name = format!("@radix-ui/{}", entry.file_name().to_string_lossy());
                if !exclude.contains(name.as_str()) {
                    set.insert(name);
                }
            }
        }

        // Scan src/ and root-level source files for bare imports
        let src_dir = canon_root.join("src");
        if src_dir.is_dir() {
            scan_source_imports(&src_dir, &mut set, &exclude);
            if let Ok(entries) = fs::read_dir(canon_root) {
                for entry in entries.filter_map(Result::ok) {
                    if let Ok(ft) = entry.file_type() {
                        if ft.is_file() {
                            scan_source_file(&entry.path(), &mut set, &exclude);
                        }
                    }
                }
            }
        } else {
            scan_source_imports(canon_root, &mut set, &exclude);
        }
    }

    if let Some(include) = &opts.include {
        for s in include {
            if !exclude.contains(s.as_str()) {
                set.insert(s.clone());
            }
        }
    }

    set.into_iter().collect()
}

fn scan_source_file(path: &Path, out: &mut BTreeSet<String>, exclude: &HashSet<&str>) {
    let is_js = path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| {
            matches!(
                e.to_ascii_lowercase().as_str(),
                "ts" | "tsx" | "js" | "jsx" | "mts" | "mjs"
            )
        });
    if !is_js {
        return;
    }
    let Ok(source) = fs::read_to_string(path) else {
        return;
    };
    let allocator = Allocator::default();
    let source_type = source_type_for_filename(&path.to_string_lossy());
    let parsed = Parser::new(&allocator, &source, source_type).parse();
    let mut collector = BareImportCollector { specs: Vec::new() };
    collector.visit_program(&parsed.program);
    for spec in collector.specs {
        if !exclude.contains(spec.as_str()) && is_bare_specifier(&spec) {
            out.insert(spec);
        }
    }
}

fn scan_source_imports(dir: &Path, out: &mut BTreeSet<String>, exclude: &HashSet<&str>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.filter_map(Result::ok) {
        let fname = entry.file_name();
        let name_str = fname.to_string_lossy();
        if name_str.starts_with('.') || SKIPPED_SCAN_DIRS.iter().any(|&d| d == name_str) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if ft.is_dir() {
            scan_source_imports(&path, out, exclude);
        } else if ft.is_file() {
            scan_source_file(&path, out, exclude);
        }
    }
}

struct BareImportCollector {
    specs: Vec<String>,
}

impl<'a> Visit<'a> for BareImportCollector {
    fn visit_import_declaration(&mut self, it: &ImportDeclaration<'a>) {
        if !it.import_kind.is_type() {
            self.specs.push(js_str_lossy(it.source.value));
        }
    }
    fn visit_export_from_declaration(&mut self, it: &ExportFromDeclaration<'a>) {
        if !it.export_kind.is_type() {
            self.specs.push(js_str_lossy(it.source.value));
        }
    }
    fn visit_export_all_declaration(&mut self, it: &ExportAllDeclaration<'a>) {
        if !it.export_kind.is_type() {
            self.specs.push(js_str_lossy(it.source.value));
        }
    }
    fn visit_import_expression(&mut self, it: &ImportExpression<'a>) {
        if let Expression::StringLiteral(lit) = &it.source {
            self.specs.push(js_str_lossy(lit.value));
        }
        walk::walk_import_expression(self, it);
    }
}

fn is_bare_specifier(spec: &str) -> bool {
    !spec.is_empty()
        && !spec.starts_with('.')
        && !spec.starts_with('/')
        && (!spec.starts_with('@')
            || (spec.contains('/') && !spec.starts_with("@/")))
        && !spec.starts_with("http:")
        && !spec.starts_with("https:")
        && !spec.starts_with("data:")
        && !spec.starts_with("blob:")
        && !spec.starts_with("node:")
}

fn is_external_or_static_spec(spec: &str) -> bool {
    let base = spec.split(['?', '#']).next().unwrap_or(spec);
    if base.starts_with("http:")
        || base.starts_with("https:")
        || base.starts_with("data:")
        || base.starts_with("blob:")
        || base.starts_with("node:")
        || base.starts_with("/@")
        || base == "vite"
        || base.starts_with("vite/")
    {
        return true;
    }
    Path::new(base)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| STATIC_EXTS.contains(&ext.to_ascii_lowercase().as_str()))
}

enum ResolveOutcome {
    Resolved(PathBuf),
    Ignored,
    External,
    Missing(String),
}

fn resolve_from_dir(resolver: &Resolver, dir: &Path, spec: &str) -> ResolveOutcome {
    if is_external_or_static_spec(spec) {
        return ResolveOutcome::External;
    }
    let clean_spec = spec.split(['?', '#']).next().unwrap_or(spec);
    match resolver.resolve(dir, clean_spec) {
        Ok(res) => match fs::canonicalize(res.full_path()) {
            Ok(canon) if canon.is_file() => ResolveOutcome::Resolved(canon),
            _ => ResolveOutcome::Missing(format!("non-file target for {spec}")),
        },
        Err(ResolveError::Ignored(_)) => ResolveOutcome::Ignored,
        Err(err) => ResolveOutcome::Missing(err.to_string()),
    }
}

fn resolve_from_file(resolver: &Resolver, importer: &Path, spec: &str) -> ResolveOutcome {
    if is_external_or_static_spec(spec) {
        return ResolveOutcome::External;
    }
    let clean_spec = spec.split(['?', '#']).next().unwrap_or(spec);
    match resolver.resolve_file(importer, clean_spec) {
        Ok(res) => match fs::canonicalize(res.full_path()) {
            Ok(canon) if canon.is_file() => ResolveOutcome::Resolved(canon),
            _ => ResolveOutcome::Missing(format!("non-file target for {spec}")),
        },
        Err(ResolveError::Ignored(_)) => ResolveOutcome::Ignored,
        Err(err) => ResolveOutcome::Missing(err.to_string()),
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

fn module_id_for_path(canon_path: &Path) -> String {
    let digest = sha1(canon_path.to_string_lossy().as_bytes());
    format!("m_{}", hex_encode(&digest[..8]))
}

fn sanitize_entry_filename(spec: &str) -> String {
    spec.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '.' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn compute_lockhash(
    canon_root: &Path,
    entries: &BTreeMap<String, PathBuf>,
    defines: &[DefineEntry],
) -> String {
    let mut acc = String::from("vibearbor-prebundle-v1\n");
    for (spec, path) in entries {
        acc.push_str(spec);
        acc.push('=');
        acc.push_str(&path.to_string_lossy());
        if let Ok(meta) = fs::metadata(path) {
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            acc.push_str(&format!(":{mtime}:{}", meta.len()));
        }
        acc.push('\n');
    }
    for def in defines {
        acc.push_str(&def.segments.join("."));
        acc.push('=');
        acc.push_str(&def.replacement_js);
        acc.push('\n');
    }
    for lockfile in ["package.json", "bun.lock", "package-lock.json", "pnpm-lock.yaml"] {
        let p = canon_root.join(lockfile);
        if let Ok(meta) = fs::metadata(&p) {
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            acc.push_str(&format!("lock:{lockfile}:{mtime}:{}\n", meta.len()));
        }
    }
    let digest = sha1(acc.as_bytes());
    hex_encode(&digest[..8])
}

fn try_load_cached_metadata(
    out_dir: &Path,
    expected_hash: &str,
    entries: &BTreeMap<String, PathBuf>,
) -> Option<PrebundleMetadata> {
    let meta_path = out_dir.join("_metadata.json");
    let raw = fs::read_to_string(&meta_path).ok()?;
    let meta: PrebundleMetadata = serde_json::from_str(&raw).ok()?;
    if meta.hash != expected_hash {
        return None;
    }
    if let Some(shared) = &meta.shared_file {
        if !out_dir.join(shared).is_file() {
            return None;
        }
    }
    if meta.optimized.len() != entries.len() {
        return None;
    }
    for spec in entries.keys() {
        let info = meta.optimized.get(spec)?;
        if !out_dir.join(&info.file).is_file() {
            return None;
        }
    }
    Some(meta)
}

fn write_metadata(out_dir: &Path, meta: &PrebundleMetadata) -> Result<(), String> {
    let json = serde_json::to_string_pretty(meta)
        .map_err(|e| format!("failed to serialize _metadata.json: {e}"))?;
    fs::write(out_dir.join("_metadata.json"), json)
        .map_err(|e| format!("failed to write _metadata.json: {e}"))
}

fn clean_stale_chunks(out_dir: &Path, keep_hash8: &str) {
    let Ok(entries) = fs::read_dir(out_dir) else {
        return;
    };
    let suffix = format!("-{keep_hash8}.js");
    for entry in entries.filter_map(Result::ok) {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str.ends_with(".js") && !name_str.ends_with(&suffix) {
            let _ = fs::remove_file(entry.path());
        }
    }
}

// ---------------------------------------------------------------------------
// Constant-Condition Dead-Branch Folder
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum ConstVal {
    Bool(bool),
    Str(String),
    Num(f64),
    Null,
    Undefined,
}

impl ConstVal {
    fn is_truthy(&self) -> bool {
        match self {
            ConstVal::Bool(b) => *b,
            ConstVal::Str(s) => !s.is_empty(),
            ConstVal::Num(n) => *n != 0.0 && !n.is_nan(),
            ConstVal::Null | ConstVal::Undefined => false,
        }
    }

    fn strict_eq(&self, other: &ConstVal) -> bool {
        match (self, other) {
            (ConstVal::Bool(a), ConstVal::Bool(b)) => a == b,
            (ConstVal::Str(a), ConstVal::Str(b)) => a == b,
            (ConstVal::Num(a), ConstVal::Num(b)) => a == b,
            (ConstVal::Null, ConstVal::Null) => true,
            (ConstVal::Undefined, ConstVal::Undefined) => true,
            _ => false,
        }
    }

    fn loose_eq(&self, other: &ConstVal) -> bool {
        if self.strict_eq(other) {
            return true;
        }
        matches!(
            (self, other),
            (ConstVal::Null, ConstVal::Undefined) | (ConstVal::Undefined, ConstVal::Null)
        )
    }
}

fn eval_const_expr(expr: &Expression<'_>) -> Option<ConstVal> {
    match expr {
        Expression::ParenthesizedExpression(p) => eval_const_expr(&p.expression),
        Expression::BooleanLiteral(b) => Some(ConstVal::Bool(b.value)),
        Expression::StringLiteral(s) => Some(ConstVal::Str(js_str_lossy(s.value))),
        Expression::NumericLiteral(n) => Some(ConstVal::Num(n.value)),
        Expression::NullLiteral(_) => Some(ConstVal::Null),
        Expression::Identifier(id) if id.name == "undefined" => Some(ConstVal::Undefined),
        Expression::UnaryExpression(u) => match u.operator {
            UnaryOperator::LogicalNot => {
                let inner = eval_const_expr(&u.argument)?;
                Some(ConstVal::Bool(!inner.is_truthy()))
            }
            UnaryOperator::Void => {
                let _ = eval_const_expr(&u.argument)?;
                Some(ConstVal::Undefined)
            }
            _ => None,
        },
        Expression::BinaryExpression(b) => {
            let lhs = eval_const_expr(&b.left)?;
            let rhs = eval_const_expr(&b.right)?;
            match b.operator {
                BinaryOperator::StrictEquality => Some(ConstVal::Bool(lhs.strict_eq(&rhs))),
                BinaryOperator::StrictInequality => Some(ConstVal::Bool(!lhs.strict_eq(&rhs))),
                BinaryOperator::Equality => Some(ConstVal::Bool(lhs.loose_eq(&rhs))),
                BinaryOperator::Inequality => Some(ConstVal::Bool(!lhs.loose_eq(&rhs))),
                _ => None,
            }
        }
        Expression::LogicalExpression(l) => {
            let lhs = eval_const_expr(&l.left)?;
            match l.operator {
                LogicalOperator::And => {
                    if !lhs.is_truthy() {
                        Some(lhs)
                    } else {
                        eval_const_expr(&l.right)
                    }
                }
                LogicalOperator::Or => {
                    if lhs.is_truthy() {
                        Some(lhs)
                    } else {
                        eval_const_expr(&l.right)
                    }
                }
                LogicalOperator::Coalesce => match lhs {
                    ConstVal::Null | ConstVal::Undefined => eval_const_expr(&l.right),
                    _ => Some(lhs),
                },
            }
        }
        _ => None,
    }
}

struct ConstantBranchFolder<'a> {
    allocator: &'a Allocator,
}

fn make_empty_stmt<'a>(allocator: &'a Allocator) -> Statement<'a> {
    let mut parsed = Parser::new(allocator, ";", SourceType::mjs()).parse();
    SpanZeroer.visit_program(&mut parsed.program);
    parsed.program.body.pop().unwrap()
}

impl<'a> VisitMut<'a> for ConstantBranchFolder<'a> {
    fn visit_statement(&mut self, it: &mut Statement<'a>) {
        if let Statement::IfStatement(_) = it {
            let owned = std::mem::replace(it, make_empty_stmt(self.allocator));
            if let Statement::IfStatement(if_box) = owned {
                let mut if_stmt = if_box.unbox();
                self.visit_expression(&mut if_stmt.test);
                if let Some(val) = eval_const_expr(&if_stmt.test) {
                    if val.is_truthy() {
                        *it = if_stmt.consequent;
                        self.visit_statement(it);
                    } else if let Some(alt) = if_stmt.alternate {
                        *it = alt;
                        self.visit_statement(it);
                    } else {
                        // Leave EmptyStatement
                    }
                    return;
                } else {
                    self.visit_statement(&mut if_stmt.consequent);
                    if let Some(alt) = &mut if_stmt.alternate {
                        self.visit_statement(alt);
                    }
                    *it = Statement::IfStatement(oxc_allocator::Box::new_in(
                        if_stmt,
                        &self.allocator,
                    ));
                    return;
                }
            }
        }
        walk_mut::walk_statement(self, it);
    }

    fn visit_expression(&mut self, it: &mut Expression<'a>) {
        match it {
            Expression::ConditionalExpression(_) => {
                let dummy = parse_replacement_expr(self.allocator, "null");
                let owned = std::mem::replace(it, dummy);
                if let Expression::ConditionalExpression(cond_box) = owned {
                    let mut cond = cond_box.unbox();
                    self.visit_expression(&mut cond.test);
                    if let Some(val) = eval_const_expr(&cond.test) {
                        *it = if val.is_truthy() {
                            cond.consequent
                        } else {
                            cond.alternate
                        };
                        self.visit_expression(it);
                        return;
                    }
                    self.visit_expression(&mut cond.consequent);
                    self.visit_expression(&mut cond.alternate);
                    *it = Expression::ConditionalExpression(oxc_allocator::Box::new_in(
                        cond,
                        &self.allocator,
                    ));
                    return;
                }
            }
            Expression::LogicalExpression(_) => {
                let dummy = parse_replacement_expr(self.allocator, "null");
                let owned = std::mem::replace(it, dummy);
                if let Expression::LogicalExpression(log_box) = owned {
                    let mut log = log_box.unbox();
                    self.visit_expression(&mut log.left);
                    if let Some(lhs) = eval_const_expr(&log.left) {
                        match log.operator {
                            LogicalOperator::And => {
                                if !lhs.is_truthy() {
                                    *it = log.left;
                                    return;
                                } else {
                                    *it = log.right;
                                    self.visit_expression(it);
                                    return;
                                }
                            }
                            LogicalOperator::Or => {
                                if lhs.is_truthy() {
                                    *it = log.left;
                                    return;
                                } else {
                                    *it = log.right;
                                    self.visit_expression(it);
                                    return;
                                }
                            }
                            LogicalOperator::Coalesce => {}
                        }
                    }
                    self.visit_expression(&mut log.right);
                    *it = Expression::LogicalExpression(oxc_allocator::Box::new_in(
                        log,
                        &self.allocator,
                    ));
                    return;
                }
            }
            _ => {}
        }
        walk_mut::walk_expression(self, it);
    }
}

// ---------------------------------------------------------------------------
// Module Processing, Edge Collection & Rewriting
// ---------------------------------------------------------------------------

struct EdgeAndExportCollector<'s> {
    scoping: &'s oxc_semantic::Scoping,
    require_specs: Vec<String>,
    esm_import_specs: Vec<String>,
    esm_reexport_star_specs: Vec<String>,
    esm_named_exports: BTreeSet<String>,
    has_default_export: bool,
    has_esm_syntax: bool,
    cjs_named_exports: BTreeSet<String>,
    cjs_reexport_require: Vec<String>,
    module_export_idents: BTreeSet<String>,
}

impl<'s> EdgeAndExportCollector<'s> {
    fn is_unbound_ident(&self, ident: &IdentifierReference<'_>) -> bool {
        ident
            .reference_id
            .get()
            .and_then(|rid| self.scoping.get_reference(rid).symbol_id())
            .is_none()
    }

    fn is_require_call<'a>(&self, expr: &'a Expression<'a>) -> Option<String> {
        if let Expression::CallExpression(call) = expr {
            if let Expression::Identifier(id) = &call.callee {
                if id.name == "require"
                    && self.is_unbound_ident(id)
                    && call.arguments.len() == 1
                {
                    if let Argument::StringLiteral(lit) = &call.arguments[0] {
                        return Some(js_str_lossy(lit.value));
                    }
                }
            }
        }
        None
    }

    fn is_exports_or_module_exports(&self, expr: &Expression<'_>) -> bool {
        match expr {
            Expression::Identifier(id) => id.name == "exports",
            Expression::StaticMemberExpression(mem) => {
                matches!(&mem.object, Expression::Identifier(id) if id.name == "module")
                    && mem.property.name == "exports"
            }
            _ => false,
        }
    }

    fn collect_object_keys(&mut self, obj: &ObjectExpression<'_>) {
        for prop in &obj.properties {
            if let ObjectPropertyKind::ObjectProperty(p) = prop {
                match &p.key {
                    PropertyKey::StaticIdentifier(id) => {
                        self.cjs_named_exports.insert(id.name.to_string());
                    }
                    PropertyKey::StringLiteral(s) => {
                        self.cjs_named_exports.insert(js_str_lossy(s.value));
                    }
                    _ => {}
                }
            }
        }
    }
}

impl<'a, 's> Visit<'a> for EdgeAndExportCollector<'s> {
    fn visit_import_declaration(&mut self, it: &ImportDeclaration<'a>) {
        self.has_esm_syntax = true;
        self.esm_import_specs.push(js_str_lossy(it.source.value));
    }

    fn visit_export_declaration(&mut self, it: &ExportDeclaration<'a>) {
        self.has_esm_syntax = true;
        match &it.declaration {
            Declaration::VariableDeclaration(var) => {
                for decl in &var.declarations {
                    collect_pattern_names(&decl.id, &mut self.esm_named_exports);
                }
            }
            Declaration::FunctionDeclaration(f) => {
                if let Some(id) = &f.id {
                    self.esm_named_exports.insert(id.name.to_string());
                }
            }
            Declaration::ClassDeclaration(c) => {
                if let Some(id) = &c.id {
                    self.esm_named_exports.insert(id.name.to_string());
                }
            }
            _ => {}
        }
        walk::walk_export_declaration(self, it);
    }

    fn visit_export_named_declaration(&mut self, it: &ExportNamedDeclaration<'a>) {
        self.has_esm_syntax = true;
        for spec in &it.specifiers {
            self.esm_named_exports
                .insert(export_name_str(&spec.exported).to_string());
        }
    }

    fn visit_export_from_declaration(&mut self, it: &ExportFromDeclaration<'a>) {
        self.has_esm_syntax = true;
        self.esm_import_specs.push(js_str_lossy(it.source.value));
        for spec in &it.specifiers {
            self.esm_named_exports
                .insert(export_name_str(&spec.exported).to_string());
        }
    }

    fn visit_export_default_declaration(&mut self, it: &ExportDefaultDeclaration<'a>) {
        self.has_esm_syntax = true;
        self.has_default_export = true;
        walk::walk_export_default_declaration(self, it);
    }

    fn visit_export_all_declaration(&mut self, it: &ExportAllDeclaration<'a>) {
        self.has_esm_syntax = true;
        let src = js_str_lossy(it.source.value);
        self.esm_import_specs.push(src.clone());
        if let Some(exported) = &it.exported {
            self.esm_named_exports
                .insert(export_name_str(exported).to_string());
        } else {
            self.esm_reexport_star_specs.push(src);
        }
    }

    fn visit_import_expression(&mut self, it: &ImportExpression<'a>) {
        if let Expression::StringLiteral(lit) = &it.source {
            self.esm_import_specs.push(js_str_lossy(lit.value));
        }
        walk::walk_import_expression(self, it);
    }

    fn visit_call_expression(&mut self, it: &CallExpression<'a>) {
        // Detect `require("...")`
        if let Expression::Identifier(id) = &it.callee {
            if id.name == "require" && self.is_unbound_ident(id) && it.arguments.len() == 1 {
                if let Argument::StringLiteral(lit) = &it.arguments[0] {
                    self.require_specs.push(js_str_lossy(lit.value));
                }
            }
        }

        // Detect `Object.defineProperty(exports, "foo", ...)`
        if let Expression::StaticMemberExpression(mem) = &it.callee {
            if matches!(&mem.object, Expression::Identifier(id) if id.name == "Object") {
                if mem.property.name == "defineProperty" && it.arguments.len() >= 2 {
                    if let Some(target_expr) = it.arguments[0].as_expression() {
                        if self.is_exports_or_module_exports(target_expr) {
                            if let Argument::StringLiteral(prop_lit) = &it.arguments[1] {
                                self.cjs_named_exports.insert(js_str_lossy(prop_lit.value));
                            }
                        }
                    }
                } else if mem.property.name == "assign" && it.arguments.len() >= 2 {
                    if let Some(target_expr) = it.arguments[0].as_expression() {
                        if self.is_exports_or_module_exports(target_expr) {
                            for arg in &it.arguments[1..] {
                                if let Some(Expression::ObjectExpression(obj)) = arg.as_expression()
                                {
                                    self.collect_object_keys(obj);
                                }
                            }
                        }
                    }
                }
            }
        }

        walk::walk_call_expression(self, it);
    }

    fn visit_expression(&mut self, it: &Expression<'a>) {
        if let Expression::AssignmentExpression(assign) = it {
            match &assign.left {
                AssignmentTarget::StaticMemberExpression(mem) => {
                    if self.is_exports_or_module_exports(&mem.object) {
                        // `exports.foo = ...` or `module.exports.foo = ...`
                        self.cjs_named_exports.insert(mem.property.name.to_string());
                    } else if matches!(&mem.object, Expression::Identifier(id) if id.name == "module")
                        && mem.property.name == "exports"
                    {
                        // `module.exports = ...`
                        match &assign.right {
                            Expression::ObjectExpression(obj) => {
                                self.collect_object_keys(obj);
                            }
                            Expression::Identifier(id) => {
                                self.module_export_idents.insert(id.name.to_string());
                            }
                            other => {
                                if let Some(req_spec) = self.is_require_call(other) {
                                    self.cjs_reexport_require.push(req_spec);
                                }
                            }
                        }
                    } else if let Expression::Identifier(obj_id) = &mem.object {
                        if self.module_export_idents.contains(obj_id.name.as_str()) {
                            self.cjs_named_exports.insert(mem.property.name.to_string());
                        }
                    }
                }
                AssignmentTarget::ComputedMemberExpression(mem) => {
                    if self.is_exports_or_module_exports(&mem.object) {
                        if let Expression::StringLiteral(s) = &mem.expression {
                            self.cjs_named_exports.insert(js_str_lossy(s.value));
                        }
                    }
                }
                _ => {}
            }
        }
        walk::walk_expression(self, it);
    }
}

fn export_name_str<'a>(name: &'a ModuleExportName<'a>) -> &'a str {
    match name {
        ModuleExportName::IdentifierName(id) => id.name.as_str(),
        ModuleExportName::IdentifierReference(id) => id.name.as_str(),
        ModuleExportName::StringLiteral(s) => s.value.as_str().unwrap_or(""),
    }
}

fn collect_pattern_names(pattern: &BindingPattern<'_>, out: &mut BTreeSet<String>) {
    match pattern {
        BindingPattern::BindingIdentifier(id) => {
            out.insert(id.name.to_string());
        }
        BindingPattern::ObjectPattern(obj) => {
            for p in &obj.properties {
                collect_pattern_names(&p.value, out);
            }
            if let Some(rest) = &obj.rest {
                collect_pattern_names(&rest.argument, out);
            }
        }
        BindingPattern::ArrayPattern(arr) => {
            for elem in &arr.elements {
                if let Some(pat) = elem.as_binding_pattern() {
                    collect_pattern_names(pat, out);
                }
            }
            if let Some(rest) = &arr.rest {
                collect_pattern_names(&rest.argument, out);
            }
        }
        BindingPattern::AssignmentPattern(assign) => {
            collect_pattern_names(&assign.left, out);
        }
    }
}

struct RequireCallRewriter<'a, 's, 'm> {
    allocator: &'a Allocator,
    scoping: &'s oxc_semantic::Scoping,
    edge_map: &'m HashMap<String, EdgeTarget>,
}

impl<'a, 's, 'm> VisitMut<'a> for RequireCallRewriter<'a, 's, 'm> {
    fn visit_expression(&mut self, it: &mut Expression<'a>) {
        if let Expression::CallExpression(call) = it {
            if let Expression::Identifier(id) = &call.callee {
                let is_unbound = id
                    .reference_id
                    .get()
                    .and_then(|rid| self.scoping.get_reference(rid).symbol_id())
                    .is_none();
                if id.name == "require" && is_unbound && call.arguments.len() == 1 {
                    if let Argument::StringLiteral(lit) = &call.arguments[0] {
                        let spec = js_str_lossy(lit.value);
                        if let Some(target) = self.edge_map.get(&spec) {
                            let replacement_js = match target {
                                EdgeTarget::Module(target_id) => format!("require_{target_id}()"),
                                EdgeTarget::IgnoredStub | EdgeTarget::External => {
                                    "({})".to_string()
                                }
                                EdgeTarget::Missing(s) => {
                                    let q = serde_json::to_string(s)
                                        .unwrap_or_else(|_| "\"\"".to_string());
                                    format!("(function(){{ throw new Error(\"Cannot find module \" + {q}); }})()")
                                }
                            };
                            *it = parse_replacement_expr(self.allocator, &replacement_js);
                            return;
                        }
                    }
                }
            }
        }
        walk_mut::walk_expression(self, it);
    }
}

fn process_graph_module(
    id: &str,
    mod_path: &Path,
    canon_root: &Path,
    resolver: &Resolver,
    defines: &[DefineEntry],
    path_to_id: &mut HashMap<PathBuf, String>,
    queue: &mut VecDeque<PathBuf>,
    warnings: &mut Vec<String>,
) -> BundledModule {
    let display_path = mod_path
        .strip_prefix(canon_root)
        .unwrap_or(mod_path)
        .to_string_lossy()
        .replace('\\', "/");

    let ext = mod_path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();

    let source = match fs::read_to_string(mod_path) {
        Ok(s) => s,
        Err(err) => {
            warnings.push(format!("failed reading '{}': {err}", mod_path.display()));
            return BundledModule {
                id: id.to_string(),
                display_path,
                is_cjs: true,
                generated_body: "module.exports = {};\n".to_string(),
                edges: Vec::new(),
                named_exports: BTreeSet::new(),
                cjs_reexport_targets: Vec::new(),
                reexport_star_targets: Vec::new(),
            };
        }
    };

    if ext == "json" {
        let trimmed = source.trim();
        let body = if trimmed.is_empty() {
            "module.exports = {};\n".to_string()
        } else {
            format!("module.exports = {trimmed};\n")
        };
        return BundledModule {
            id: id.to_string(),
            display_path,
            is_cjs: true,
            generated_body: body,
            edges: Vec::new(),
            named_exports: BTreeSet::new(),
            cjs_reexport_targets: Vec::new(),
            reexport_star_targets: Vec::new(),
        };
    }

    let allocator = Allocator::default();
    let source_type = source_type_for_filename(&mod_path.to_string_lossy());
    let parsed = Parser::new(&allocator, &source, source_type).parse();
    if parsed.diagnostics.has_errors() {
        warnings.push(format!(
            "parse warning in '{}': {}",
            display_path,
            parsed
                .diagnostics
                .first()
                .map(|d| d.message.to_string())
                .unwrap_or_default()
        ));
        return BundledModule {
            id: id.to_string(),
            display_path,
            is_cjs: true,
            generated_body: "module.exports = {};\n".to_string(),
            edges: Vec::new(),
            named_exports: BTreeSet::new(),
            cjs_reexport_targets: Vec::new(),
            reexport_star_targets: Vec::new(),
        };
    }

    let mut program = parsed.program;

    // 1. Apply static defines
    let scoping = SemanticBuilder::new()
        .with_excess_capacity(2.0)
        .with_enum_eval(true)
        .build(&program)
        .semantic
        .into_scoping();
    if !defines.is_empty() {
        apply_defines(&allocator, &mut program, &scoping, defines);
    }

    // 2. Transform TS/JSX if needed
    let needs_tx = matches!(ext.as_str(), "ts" | "tsx" | "mts" | "cts" | "jsx");
    if needs_tx {
        let sem_for_tx = SemanticBuilder::new()
            .with_excess_capacity(2.0)
            .with_enum_eval(true)
            .build(&program)
            .semantic
            .into_scoping();
        let mut tx_opts = TransformOptions::default();
        tx_opts.typescript = TypeScriptOptions {
            only_remove_type_imports: false,
            ..TypeScriptOptions::default()
        };
        tx_opts.jsx = JsxOptions {
            runtime: JsxRuntime::Automatic,
            development: false,
            ..JsxOptions::default()
        };
        let _ = Transformer::new(&allocator, mod_path, &tx_opts)
            .build_with_scoping(sem_for_tx, &mut program);
    }

    // 3. Fold constant dead branches BEFORE collecting edges!
    let mut folder = ConstantBranchFolder {
        allocator: &allocator,
    };
    folder.visit_program(&mut program);
    SpanZeroer.visit_program(&mut program);

    // 4. Collect edges and exports on the folded AST
    let scoping_post_fold = SemanticBuilder::new()
        .build(&program)
        .semantic
        .into_scoping();
    let mut collector = EdgeAndExportCollector {
        scoping: &scoping_post_fold,
        require_specs: Vec::new(),
        esm_import_specs: Vec::new(),
        esm_reexport_star_specs: Vec::new(),
        esm_named_exports: BTreeSet::new(),
        has_default_export: false,
        has_esm_syntax: false,
        cjs_named_exports: BTreeSet::new(),
        cjs_reexport_require: Vec::new(),
        module_export_idents: BTreeSet::new(),
    };
    collector.visit_program(&program);

    // Resolve all collected specifiers
    let mut edge_map: HashMap<String, EdgeTarget> = HashMap::new();
    let mut edges: Vec<String> = Vec::new();
    let mut all_specs = Vec::new();
    all_specs.extend(collector.require_specs.iter().cloned());
    all_specs.extend(collector.esm_import_specs.iter().cloned());

    for spec in all_specs {
        if edge_map.contains_key(&spec) {
            continue;
        }
        match resolve_from_file(resolver, mod_path, &spec) {
            ResolveOutcome::Resolved(target_path) => {
                let target_id = path_to_id
                    .entry(target_path.clone())
                    .or_insert_with(|| {
                        queue.push_back(target_path.clone());
                        module_id_for_path(&target_path)
                    })
                    .clone();
                if !edges.contains(&target_id) {
                    edges.push(target_id.clone());
                }
                edge_map.insert(spec, EdgeTarget::Module(target_id));
            }
            ResolveOutcome::Ignored => {
                edge_map.insert(spec, EdgeTarget::IgnoredStub);
            }
            ResolveOutcome::External => {
                edge_map.insert(spec, EdgeTarget::External);
            }
            ResolveOutcome::Missing(reason) => {
                warnings.push(format!("unresolved '{spec}' in '{display_path}': {reason}"));
                edge_map.insert(spec.clone(), EdgeTarget::Missing(spec));
            }
        }
    }

    let cjs_reexport_targets: Vec<String> = collector
        .cjs_reexport_require
        .iter()
        .filter_map(|s| match edge_map.get(s) {
            Some(EdgeTarget::Module(tid)) => Some(tid.clone()),
            _ => None,
        })
        .collect();

    let reexport_star_targets: Vec<String> = collector
        .esm_reexport_star_specs
        .iter()
        .filter_map(|s| match edge_map.get(s) {
            Some(EdgeTarget::Module(tid)) => Some(tid.clone()),
            _ => None,
        })
        .collect();

    // 5. Lower ESM -> CJS if needed (without repeating __toESM/__exportStar runtime helpers)
    let is_cjs = !collector.has_esm_syntax;
    if collector.has_esm_syntax {
        convert_esm_to_cjs_opts(&allocator, &mut program, false);
    }

    // 6. Rewrite all `require("...")` calls (both original CJS and lowered ESM) to `require_<id>()`
    let scoping_final = SemanticBuilder::new()
        .build(&program)
        .semantic
        .into_scoping();
    let mut req_rewriter = RequireCallRewriter {
        allocator: &allocator,
        scoping: &scoping_final,
        edge_map: &edge_map,
    };
    req_rewriter.visit_program(&mut program);

    let generated = Codegen::new()
        .with_options(CodegenOptions {
            indent_char: IndentChar::Space,
            indent_width: 2,
            ..CodegenOptions::default()
        })
        .build(&program);

    let named_exports = if collector.has_esm_syntax {
        collector.esm_named_exports
    } else {
        collector.cjs_named_exports
    };

    BundledModule {
        id: id.to_string(),
        display_path,
        is_cjs,
        generated_body: generated.code,
        edges,
        named_exports,
        cjs_reexport_targets,
        reexport_star_targets,
    }
}

fn format_module_factory(m: &BundledModule) -> String {
    let label = serde_json::to_string(&m.display_path).unwrap_or_else(|_| "\"module\"".to_string());
    let mut out = String::with_capacity(m.generated_body.len() + 128);
    out.push_str(&format!(
        "var require_{} = __commonJS({{\n  {label}(exports, module) {{\n",
        m.id
    ));
    out.push_str(&m.generated_body);
    if !m.generated_body.ends_with('\n') {
        out.push('\n');
    }
    out.push_str("  }\n});\n\n");
    out
}

fn emit_shared_chunk(shared_ids: &[String], modules: &HashMap<String, BundledModule>) -> String {
    let mut out = String::from(
        "import { __commonJS, __toESM, __exportStar } from \"/@vibearbor/runtime.js\";\n\n",
    );
    for id in shared_ids {
        if let Some(m) = modules.get(id) {
            out.push_str(&format_module_factory(m));
        }
    }
    out.push_str("export {\n");
    for (idx, id) in shared_ids.iter().enumerate() {
        if idx > 0 {
            out.push_str(",\n");
        }
        out.push_str(&format!("  require_{id}"));
    }
    out.push_str("\n};\n");
    out
}

fn collect_all_entry_exports(
    root_id: &str,
    modules: &HashMap<String, BundledModule>,
    specifier: &str,
) -> BTreeSet<String> {
    let mut exports = BTreeSet::new();
    let mut visited = HashSet::new();
    let mut stack = vec![(root_id.to_string(), 0usize)];

    while let Some((id, depth)) = stack.pop() {
        if depth > 32 || !visited.insert(id.clone()) {
            continue;
        }
        if let Some(m) = modules.get(&id) {
            for name in &m.named_exports {
                exports.insert(name.clone());
            }
            for target in &m.cjs_reexport_targets {
                stack.push((target.clone(), depth + 1));
            }
            for target in &m.reexport_star_targets {
                stack.push((target.clone(), depth + 1));
            }
        }
    }

    for &fallback in react_fallback_exports(specifier) {
        exports.insert(fallback.to_string());
    }

    exports.remove("default");
    exports.remove("__esModule");
    exports
}

fn react_fallback_exports(specifier: &str) -> &'static [&'static str] {
    match specifier {
        "react" => &[
            "Children",
            "Component",
            "Fragment",
            "Profiler",
            "PureComponent",
            "StrictMode",
            "Suspense",
            "act",
            "cache",
            "cloneElement",
            "createContext",
            "createElement",
            "createRef",
            "forwardRef",
            "isValidElement",
            "lazy",
            "memo",
            "startTransition",
            "use",
            "useActionState",
            "useCallback",
            "useContext",
            "useDebugValue",
            "useDeferredValue",
            "useEffect",
            "useId",
            "useImperativeHandle",
            "useInsertionEffect",
            "useLayoutEffect",
            "useMemo",
            "useOptimistic",
            "useReducer",
            "useRef",
            "useState",
            "useSyncExternalStore",
            "useTransition",
            "version",
            "__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE",
        ],
        "react/jsx-runtime" => &["Fragment", "jsx", "jsxs"],
        "react/jsx-dev-runtime" => &["Fragment", "jsxDEV"],
        "react-dom" => &[
            "createPortal",
            "flushSync",
            "preconnect",
            "prefetchDNS",
            "preinit",
            "preinitModule",
            "preload",
            "preloadModule",
            "requestFormReset",
            "useFormState",
            "useFormStatus",
            "version",
        ],
        "react-dom/client" => &["createRoot", "hydrateRoot"],
        "scheduler" => &[
            "unstable_IdlePriority",
            "unstable_ImmediatePriority",
            "unstable_LowPriority",
            "unstable_NormalPriority",
            "unstable_UserBlockingPriority",
            "unstable_cancelCallback",
            "unstable_forceFrameRate",
            "unstable_getCurrentPriorityLevel",
            "unstable_next",
            "unstable_now",
            "unstable_pauseExecution",
            "unstable_requestPaint",
            "unstable_runWithPriority",
            "unstable_scheduleCallback",
            "unstable_shouldYield",
            "unstable_wrapCallback",
        ],
        "use-sync-external-store/shim" => &["useSyncExternalStore"],
        _ => &[],
    }
}

fn is_reserved_js_keyword(name: &str) -> bool {
    matches!(
        name,
        "await"
            | "break"
            | "case"
            | "catch"
            | "class"
            | "const"
            | "continue"
            | "debugger"
            | "default"
            | "delete"
            | "do"
            | "else"
            | "enum"
            | "export"
            | "extends"
            | "false"
            | "finally"
            | "for"
            | "function"
            | "if"
            | "implements"
            | "import"
            | "in"
            | "instanceof"
            | "interface"
            | "let"
            | "new"
            | "null"
            | "package"
            | "private"
            | "protected"
            | "public"
            | "return"
            | "static"
            | "super"
            | "switch"
            | "this"
            | "throw"
            | "true"
            | "try"
            | "typeof"
            | "var"
            | "void"
            | "while"
            | "with"
            | "yield"
    )
}

fn emit_entry_chunk(
    specifier: &str,
    root_id: &str,
    local_ids: &[String],
    shared_set: &HashSet<String>,
    shared_file: Option<&str>,
    modules: &HashMap<String, BundledModule>,
) -> (String, bool) {
    let mut out = String::from(
        "import { __commonJS, __toESM, __exportStar } from \"/@vibearbor/runtime.js\";\n",
    );

    // Collect shared imports actually referenced by local modules or by the entry itself
    let mut needed_shared: BTreeSet<String> = BTreeSet::new();
    if shared_set.contains(root_id) {
        needed_shared.insert(root_id.to_string());
    }
    for lid in local_ids {
        if let Some(m) = modules.get(lid) {
            for dep in &m.edges {
                if shared_set.contains(dep) {
                    needed_shared.insert(dep.clone());
                }
            }
        }
    }

    if let Some(sf) = shared_file {
        if !needed_shared.is_empty() {
            out.push_str("import {\n");
            for (idx, sid) in needed_shared.iter().enumerate() {
                if idx > 0 {
                    out.push_str(",\n");
                }
                out.push_str(&format!("  require_{sid}"));
            }
            out.push_str(&format!("\n}} from \"./{sf}\";\n"));
        }
    }
    out.push('\n');

    for lid in local_ids {
        if let Some(m) = modules.get(lid) {
            out.push_str(&format_module_factory(m));
        }
    }

    let root_mod = modules.get(root_id);
    let needs_interop = root_mod.map(|m| m.is_cjs).unwrap_or(true);
    let named_exports = collect_all_entry_exports(root_id, modules, specifier);

    out.push_str(&format!("const __mod = require_{root_id}();\n"));
    out.push_str(
        "export default (__mod && __mod.__esModule && \"default\" in __mod) ? __mod.default : __mod;\n",
    );

    let mut alias_seq = 0usize;
    for name in named_exports {
        if name == "__mod" {
            continue;
        }
        if is_simple_js_ident(&name) && !is_reserved_js_keyword(&name) {
            out.push_str(&format!("export const {name} = __mod.{name};\n"));
        } else {
            let quoted = serde_json::to_string(&name).unwrap_or_else(|_| "\"\"".to_string());
            let tmp = format!("__vb_exp_{alias_seq}");
            alias_seq += 1;
            out.push_str(&format!(
                "const {tmp} = __mod[{quoted}];\nexport {{ {tmp} as {quoted} }};\n"
            ));
        }
    }

    (out, needs_interop)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(name: &str) -> PathBuf {
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let p = std::env::temp_dir().join(format!("vibearbor-dep-{name}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn prebundler_folds_dead_branches_splits_shared_singleton_discovers_exports_and_caches() {
        let root = temp_dir("react-fixture");
        let out_dir = root.join("node_modules/.vibearbor/deps");

        // Create React-like CJS fixture + shared dep + two entries + ESM barrel
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(root.join("node_modules/react/cjs")).unwrap();
        fs::create_dir_all(root.join("node_modules/react-dom/cjs")).unwrap();
        fs::create_dir_all(root.join("node_modules/lucide-react/icons")).unwrap();

        fs::write(
            root.join("package.json"),
            r#"{"name":"app","dependencies":{"react":"19.0.0","react-dom":"19.0.0","lucide-react":"0.400.0"}}"#,
        )
        .unwrap();

        fs::write(
            root.join("node_modules/react/package.json"),
            r#"{"name":"react","main":"index.js"}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react/index.js"),
            r#"
            'use strict';
            if (process.env.NODE_ENV === 'production') {
              module.exports = require('./cjs/react.production.js');
            } else {
              module.exports = require('./cjs/react.development.js');
            }
            "#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react/cjs/react.development.js"),
            r#"
            'use strict';
            var secret = { instanceId: Math.random() };
            exports.useState = function useState(init) { return [init, function(){}]; };
            exports.createElement = function createElement() { return {}; };
            Object.defineProperty(exports, "version", { value: "19.0.0-dev" });
            exports.__SECRET = secret;
            "#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react/cjs/react.production.js"),
            r#"
            'use strict';
            exports.SHOULD_NEVER_BE_BUNDLED = true;
            "#,
        )
        .unwrap();

        fs::write(
            root.join("node_modules/react-dom/package.json"),
            r#"{"name":"react-dom","exports":{".":"./index.js","./client":"./client.js"}}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react-dom/index.js"),
            "exports.version = '19.0.0';\n",
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react-dom/client.js"),
            r#"
            'use strict';
            if (process.env.NODE_ENV === 'production') {
              module.exports = require('./cjs/react-dom-client.production.js');
            } else {
              module.exports = require('./cjs/react-dom-client.development.js');
            }
            "#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react-dom/cjs/react-dom-client.development.js"),
            r#"
            var React = require('react');
            exports.createRoot = function createRoot(el) { return { el: el, reactSecret: React.__SECRET }; };
            "#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react-dom/cjs/react-dom-client.production.js"),
            "exports.PROD_ONLY = true;\n",
        )
        .unwrap();

        // Multi-file ESM barrel fixture (lucide-react) also importing `react`
        fs::write(
            root.join("node_modules/lucide-react/package.json"),
            r#"{"name":"lucide-react","module":"index.js"}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/lucide-react/index.js"),
            "export { default as Activity } from './icons/activity.js';\nexport { default as Zap } from './icons/zap.js';\n",
        )
        .unwrap();
        fs::write(
            root.join("node_modules/lucide-react/icons/activity.js"),
            "import { createElement } from 'react';\nexport default function Activity() { return createElement('svg'); }\n",
        )
        .unwrap();
        fs::write(
            root.join("node_modules/lucide-react/icons/zap.js"),
            "import { createElement } from 'react';\nexport default function Zap() { return createElement('svg'); }\n",
        )
        .unwrap();

        fs::write(
            root.join("src/App.tsx"),
            "import { useState } from 'react';\nimport { createRoot } from 'react-dom/client';\nimport { Activity } from 'lucide-react';\n",
        )
        .unwrap();

        let report1_s = prebundle_deps(&root, &out_dir, None).unwrap();
        let report1: serde_json::Value = serde_json::from_str(&report1_s).unwrap();
        assert_eq!(report1["status"], "ok");
        assert_eq!(report1["cached"], false);

        // Shared chunk created for `react` (reachable from react, react-dom/client, lucide-react)
        let shared_file = report1["sharedFile"].as_str().unwrap();
        assert!(shared_file.starts_with("_shared-"));
        let shared_code = fs::read_to_string(out_dir.join(shared_file)).unwrap();
        assert!(shared_code.contains("react.development.js"));
        assert!(!shared_code.contains("SHOULD_NEVER_BE_BUNDLED"));
        assert!(!shared_code.contains("PROD_ONLY"));
        // Single `require_` instance of react.development.js in shared chunk
        let dev_id = module_id_for_path(
            &fs::canonicalize(root.join("node_modules/react/cjs/react.development.js")).unwrap(),
        );
        let occurrences = shared_code.matches(&format!("var require_{dev_id}")).count();
        assert_eq!(occurrences, 1, "expected 1 singleton factory in {shared_code}");

        // Entry chunks import from shared chunk and export named exports
        let react_file = report1["optimized"]["react"]["file"].as_str().unwrap();
        let react_code = fs::read_to_string(out_dir.join(react_file)).unwrap();
        assert!(react_code.contains(shared_file));
        assert!(react_code.contains("export const useState = __mod.useState;"));
        assert!(react_code.contains("export const version = __mod.version;"));
        assert!(react_code.contains("export const __SECRET = __mod.__SECRET;"));

        let rdc_file = report1["optimized"]["react-dom/client"]["file"].as_str().unwrap();
        let rdc_code = fs::read_to_string(out_dir.join(rdc_file)).unwrap();
        assert!(rdc_code.contains(shared_file));
        assert!(rdc_code.contains("export const createRoot = __mod.createRoot;"));

        // Barrel flattened into single ESM chunk
        let lucide_file = report1["optimized"]["lucide-react"]["file"].as_str().unwrap();
        let lucide_code = fs::read_to_string(out_dir.join(lucide_file)).unwrap();
        assert!(lucide_code.contains("icons/activity.js"));
        assert!(lucide_code.contains("icons/zap.js"));
        assert!(lucide_code.contains("export const Activity = __mod.Activity;"));
        assert!(lucide_code.contains("export const Zap = __mod.Zap;"));

        // Second run -> cache hit!
        let report2_s = prebundle_deps(&root, &out_dir, None).unwrap();
        let report2: serde_json::Value = serde_json::from_str(&report2_s).unwrap();
        assert_eq!(report2["cached"], true);
        assert_eq!(report2["hash"], report1["hash"]);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn barrel_reexporting_40_submodules_emits_all_40_named_exports() {
        let root = temp_dir("barrel-40");
        let out_dir = root.join("node_modules/.vibearbor/deps");
        fs::create_dir_all(root.join("node_modules/big-barrel/sub")).unwrap();
        fs::write(
            root.join("package.json"),
            r#"{"name":"app","dependencies":{"big-barrel":"1.0.0"}}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/big-barrel/package.json"),
            r#"{"name":"big-barrel","module":"index.js"}"#,
        )
        .unwrap();

        let mut barrel_index = String::new();
        for i in 0..40 {
            barrel_index.push_str(&format!("export * from './sub/m_{i}.js';\n"));
            fs::write(
                root.join(format!("node_modules/big-barrel/sub/m_{i}.js")),
                format!("export const Export{i} = {i};\n"),
            )
            .unwrap();
        }
        fs::write(root.join("node_modules/big-barrel/index.js"), barrel_index).unwrap();

        let report_s = prebundle_deps(&root, &out_dir, None).unwrap();
        let report: serde_json::Value = serde_json::from_str(&report_s).unwrap();
        let chunk_file = report["optimized"]["big-barrel"]["file"].as_str().unwrap();
        let chunk_code = fs::read_to_string(out_dir.join(chunk_file)).unwrap();

        for i in 0..40 {
            let expected = format!("export const Export{i} = __mod.Export{i};");
            assert!(
                chunk_code.contains(&expected),
                "missing {expected} in emitted chunk"
            );
        }

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn auto_discovery_skips_tsconfig_local_aliases_and_scans_root_ts_files() {
        let root = temp_dir("tsconfig-alias-root");
        let out_dir = root.join("node_modules/.vibearbor/deps");
        fs::create_dir_all(root.join("src/components")).unwrap();
        fs::create_dir_all(root.join("node_modules/root-only-pkg")).unwrap();

        fs::write(root.join("package.json"), r#"{"name":"app"}"#).unwrap();
        fs::write(
            root.join("tsconfig.json"),
            r#"{"compilerOptions":{"baseUrl":".","paths":{"@components/*":["./src/components/*"]}}}"#,
        )
        .unwrap();
        fs::write(
            root.join("src/components/Button.tsx"),
            "export const Button = () => 'btn';\n",
        )
        .unwrap();
        fs::write(
            root.join("src/App.tsx"),
            "import { Button } from '@components/Button';\nexport const App = () => Button();\n",
        )
        .unwrap();
        fs::write(
            root.join("node_modules/root-only-pkg/package.json"),
            r#"{"name":"root-only-pkg","main":"index.js"}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/root-only-pkg/index.js"),
            "exports.hello = 'world';\n",
        )
        .unwrap();
        // Root-level .tsx file even though src/ exists
        fs::write(
            root.join("main.tsx"),
            "import { hello } from 'root-only-pkg';\nconsole.log(hello);\n",
        )
        .unwrap();

        let report_s = prebundle_deps(&root, &out_dir, None).unwrap();
        let report: serde_json::Value = serde_json::from_str(&report_s).unwrap();
        let optimized = report["optimized"].as_object().unwrap();

        assert!(
            !optimized.contains_key("@components/Button"),
            "local tsconfig alias @components/Button must not be prebundled: {optimized:?}"
        );
        assert!(
            optimized.contains_key("root-only-pkg"),
            "root-level main.tsx import root-only-pkg must be discovered even when src/ exists: {optimized:?}"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn format_module_factory_preserves_multiline_template_literal_whitespace() {
        let root = temp_dir("multiline-tpl");
        let out_dir = root.join("node_modules/.vibearbor/deps");
        fs::create_dir_all(root.join("node_modules/tpl-pkg")).unwrap();

        fs::write(
            root.join("package.json"),
            r#"{"name":"app","dependencies":{"tpl-pkg":"1.0.0"}}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/tpl-pkg/package.json"),
            r#"{"name":"tpl-pkg","main":"index.js"}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/tpl-pkg/index.js"),
            "exports.SQL = `SELECT *\nFROM users\nWHERE active = 1`;\n",
        )
        .unwrap();

        let report_s = prebundle_deps(&root, &out_dir, None).unwrap();
        let report: serde_json::Value = serde_json::from_str(&report_s).unwrap();
        let chunk_file = report["optimized"]["tpl-pkg"]["file"].as_str().unwrap();
        let chunk_code = fs::read_to_string(out_dir.join(chunk_file)).unwrap();

        assert!(
            chunk_code.contains("SELECT *\nFROM users\nWHERE active = 1"),
            "multiline template literal corrupted: {chunk_code}"
        );
        assert!(
            !chunk_code.contains("    FROM users"),
            "unexpected indentation injected into template literal: {chunk_code}"
        );

        let _ = fs::remove_dir_all(&root);
    }
}
