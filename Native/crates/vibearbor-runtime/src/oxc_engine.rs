//! In-process pure-Rust `oxc` JS/TS/JSX/SVGR compiler, checker, and module resolver.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use oxc_allocator::{Allocator, CloneIn};
use oxc_ast::ast::*;
use oxc_ast_visit::{walk_mut, VisitMut};
use oxc_codegen::{Codegen, CodegenOptions, CommentOptions, IndentChar};
use oxc_diagnostics::{OxcDiagnostic, Severity};
use oxc_parser::Parser;
use oxc_resolver::{
    AliasValue, ResolveOptions, Resolver, TsconfigDiscovery, TsconfigOptions, TsconfigReferences,
};
use oxc_semantic::{Scoping, SemanticBuilder};
use oxc_span::{SourceType, Span, SPAN};
use oxc_str::JSStr;
use oxc_transformer::{
    DecoratorOptions, JsxOptions, JsxRuntime, Module, TransformOptions, Transformer,
    TypeScriptOptions,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Internal output from `transform_module`.
pub struct TransformOutput {
    pub exit_code: i32,
    pub code: Option<String>,
    pub map: Option<String>,
    pub exports_json: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Serialize)]
struct DiagnosticJson {
    message: String,
    severity: &'static str,
    line: usize,
    column: usize,
    offset: usize,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ModuleMetadataJson {
    pub(crate) imports: Vec<String>,
    pub(crate) exports: Vec<String>,
    pub(crate) reexports: Vec<String>,
    pub(crate) dynamic_imports: Vec<String>,
    pub(crate) has_top_level_await: bool,
}

static RESOLVER_CACHE: OnceLock<Mutex<HashMap<String, Arc<Resolver>>>> = OnceLock::new();

fn resolver_cache() -> &'static Mutex<HashMap<String, Arc<Resolver>>> {
    RESOLVER_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Evicts cached `oxc_resolver` instances and their internal filesystem caches.
pub fn evict_caches() {
    let mut cache = resolver_cache().lock().unwrap_or_else(|e| e.into_inner());
    for resolver in cache.values() {
        resolver.clear_cache();
    }
    cache.clear();
}

/// Transforms or syntax-checks a module according to `mode`:
/// `"browser_esm"`, `"worker_cjs"`, `"check"`, or `"svgr"`.
pub fn transform_module(
    source: &str,
    filename: &str,
    mode: &str,
    defines_json: Option<&str>,
) -> TransformOutput {
    match mode {
        "check" => run_check(source, filename),
        "browser_esm" => run_transform(source, filename, false, defines_json),
        "worker_cjs" => run_transform(source, filename, true, defines_json),
        "svgr" => run_svgr(source, filename, defines_json),
        other => TransformOutput {
            exit_code: 1,
            code: None,
            map: None,
            exports_json: None,
            error: Some(format!("unsupported transform mode: '{other}'")),
        },
    }
}

pub(crate) fn source_type_for_filename(filename: &str) -> SourceType {
    let ext = Path::new(filename)
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase());

    match ext.as_deref() {
        Some("tsx") => SourceType::tsx(),
        Some("ts") | Some("mts") => SourceType::ts(),
        Some("cts") => SourceType::ts().with_script(true),
        Some("jsx") | Some("js") => SourceType::jsx(),
        Some("mjs") => SourceType::mjs(),
        Some("cjs") => SourceType::cjs(),
        _ => SourceType::from_path(filename).unwrap_or_else(|_| SourceType::tsx()),
    }
}

fn offset_to_line_col(source: &str, offset: usize) -> (usize, usize) {
    let clamped = offset.min(source.len());
    let prefix = &source[..clamped];
    let line = prefix.bytes().filter(|&b| b == b'\n').count() + 1;
    let last_nl = prefix.rfind('\n').map(|idx| idx + 1).unwrap_or(0);
    let column = prefix[last_nl..].chars().count() + 1;
    (line, column)
}

pub(crate) fn diagnostics_to_json_and_text(source: &str, diagnostics: &[OxcDiagnostic]) -> (String, String) {
    let mut items = Vec::with_capacity(diagnostics.len());
    let mut messages = Vec::with_capacity(diagnostics.len());

    for diag in diagnostics {
        let offset = diag
            .labels
            .first()
            .map(|lbl| lbl.offset() as usize)
            .unwrap_or(0);
        let (line, column) = offset_to_line_col(source, offset);
        let severity = match diag.severity {
            Severity::Warning => "warning",
            Severity::Advice => "advice",
            Severity::Error => "error",
        };
        let msg = diag.message.to_string();
        messages.push(format!("{line}:{column} {severity}: {msg}"));
        items.push(DiagnosticJson {
            message: msg,
            severity,
            line,
            column,
            offset,
        });
    }

    let json = serde_json::to_string(&items).unwrap_or_else(|_| "[]".to_string());
    (json, messages.join("\n"))
}

fn run_check(source: &str, filename: &str) -> TransformOutput {
    let allocator = Allocator::default();
    let source_type = source_type_for_filename(filename);
    let parsed = Parser::new(&allocator, source, source_type).parse();

    if !parsed.diagnostics.has_errors() {
        return TransformOutput {
            exit_code: 0,
            code: None,
            map: None,
            exports_json: Some("[]".to_string()),
            error: None,
        };
    }

    let (diag_json, err_text) = diagnostics_to_json_and_text(source, &parsed.diagnostics);
    TransformOutput {
        exit_code: 1,
        code: None,
        map: None,
        exports_json: Some(diag_json),
        error: Some(err_text),
    }
}

fn run_transform(
    source: &str,
    filename: &str,
    to_cjs: bool,
    defines_json: Option<&str>,
) -> TransformOutput {
    let defines = match parse_defines(defines_json) {
        Ok(d) => d,
        Err(msg) => {
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: None,
                error: Some(msg),
            };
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

    let sem_ret = SemanticBuilder::new()
        .with_excess_capacity(2.0)
        .with_enum_eval(true)
        .build(&program);
    let scoping = sem_ret.semantic.into_scoping();

    // Apply static `defines_json` replacements before transformer runs.
    if !defines.is_empty() {
        apply_defines(&allocator, &mut program, &scoping, &defines);
    }

    // Re-build scoping if defines modified identifiers, or pass fresh scoping to Transformer.
    let sem_for_tx = if defines.is_empty() {
        scoping
    } else {
        SemanticBuilder::new()
            .with_excess_capacity(2.0)
            .with_enum_eval(true)
            .build(&program)
            .semantic
            .into_scoping()
    };

    let mut tx_options = TransformOptions::default();
    tx_options.typescript = TypeScriptOptions {
        only_remove_type_imports: false,
        ..TypeScriptOptions::default()
    };
    tx_options.decorator = DecoratorOptions {
        legacy: true,
        emit_decorator_metadata: true,
        ..DecoratorOptions::default()
    };
    tx_options.jsx = JsxOptions {
        runtime: JsxRuntime::Automatic,
        development: false,
        ..JsxOptions::default()
    };
    if to_cjs {
        tx_options.env.module = Module::CommonJS;
    }

    let tx_ret = Transformer::new(&allocator, Path::new(filename), &tx_options)
        .build_with_scoping(sem_for_tx, &mut program);

    if tx_ret.diagnostics.has_errors() {
        let errs: Vec<OxcDiagnostic> = tx_ret.diagnostics.into_vec();
        let (diag_json, err_text) = diagnostics_to_json_and_text(source, &errs);
        return TransformOutput {
            exit_code: 1,
            code: None,
            map: None,
            exports_json: Some(diag_json),
            error: Some(err_text),
        };
    }

    // Collect runtime module metadata after TS erasure so `import type` / `export type` are excluded.
    let metadata = collect_module_metadata(&program);
    let exports_json = serde_json::to_string(&metadata).unwrap_or_else(|_| "{}".to_string());

    if to_cjs {
        convert_esm_to_cjs(&allocator, &mut program);
        program.comments.clear();
    }

    let codegen_options = CodegenOptions {
        source_map_path: Some(PathBuf::from(filename)),
        indent_char: IndentChar::Space,
        indent_width: 2,
        comments: if to_cjs {
            CommentOptions::disabled()
        } else {
            CommentOptions::default()
        },
        ..CodegenOptions::default()
    };
    let generated = Codegen::new()
        .with_options(codegen_options)
        .build(&program);

    let map_json = generated.map.map(|m| m.to_json_string());

    TransformOutput {
        exit_code: 0,
        code: Some(generated.code),
        map: map_json,
        exports_json: Some(exports_json),
        error: None,
    }
}

// ---------------------------------------------------------------------------
// Static defines replacement (`defines_json`)
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) struct DefineEntry {
    pub(crate) segments: Vec<String>,
    pub(crate) replacement_js: String,
}

pub(crate) fn parse_defines(defines_json: Option<&str>) -> Result<Vec<DefineEntry>, String> {
    let Some(raw) = defines_json.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(Vec::new());
    };
    let value: Value =
        serde_json::from_str(raw).map_err(|e| format!("invalid defines_json: {e}"))?;
    let obj = value
        .as_object()
        .ok_or_else(|| "defines_json must be a JSON object".to_string())?;

    let mut entries = Vec::with_capacity(obj.len());
    for (key, val) in obj {
        let segments: Vec<String> = key
            .split('.')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if segments.is_empty() {
            continue;
        }
        let replacement_js = match val {
            Value::String(s) => s.clone(),
            Value::Bool(b) => b.to_string(),
            Value::Number(n) => n.to_string(),
            Value::Null => "null".to_string(),
            other => other.to_string(),
        };
        entries.push(DefineEntry {
            segments,
            replacement_js,
        });
    }

    // Match longest dotted chains first (e.g. `process.env.NODE_ENV` before `process.env`).
    entries.sort_by(|a, b| b.segments.len().cmp(&a.segments.len()));
    Ok(entries)
}

pub(crate) struct SpanZeroer;

impl<'a> VisitMut<'a> for SpanZeroer {
    fn visit_span(&mut self, it: &mut Span) {
        *it = SPAN;
    }
}

pub(crate) fn parse_replacement_expr<'a>(allocator: &'a Allocator, js_expr: &str) -> Expression<'a> {
    let wrapped = allocator.alloc_str(&format!("({js_expr});"));
    let mut parsed = Parser::new(allocator, wrapped, SourceType::mjs()).parse();
    if !parsed.diagnostics.has_errors() {
        SpanZeroer.visit_program(&mut parsed.program);
        if let Some(Statement::ExpressionStatement(stmt)) = parsed.program.body.into_iter().next()
        {
            let mut expr = stmt.unbox().expression;
            if let Expression::ParenthesizedExpression(paren) = expr {
                expr = paren.unbox().expression;
            }
            return expr;
        }
    }
    // Fallback: emit as a string literal if caller passed an unquoted string like `"production"`.
    let fallback_lit = serde_json::to_string(js_expr).unwrap_or_else(|_| "\"\"".to_string());
    let wrapped_lit = allocator.alloc_str(&format!("{fallback_lit};"));
    let mut parsed_lit = Parser::new(allocator, wrapped_lit, SourceType::mjs()).parse();
    SpanZeroer.visit_program(&mut parsed_lit.program);
    if let Some(Statement::ExpressionStatement(stmt)) = parsed_lit.program.body.into_iter().next()
    {
        return stmt.unbox().expression;
    }
    let null_src = allocator.alloc_str("null;");
    let mut parsed_null = Parser::new(allocator, null_src, SourceType::mjs()).parse();
    SpanZeroer.visit_program(&mut parsed_null.program);
    match parsed_null.program.body.into_iter().next() {
        Some(Statement::ExpressionStatement(stmt)) => stmt.unbox().expression,
        _ => unreachable!(),
    }
}

struct DefineReplacer<'a, 's> {
    allocator: &'a Allocator,
    scoping: &'s Scoping,
    defines: Vec<(Vec<String>, Expression<'a>)>,
}

enum ChainRoot<'a, 'b> {
    Ident(&'b IdentifierReference<'a>),
    ImportMeta,
}

impl<'a, 's> DefineReplacer<'a, 's> {
    fn is_unbound_root(&self, ident: &IdentifierReference<'a>) -> bool {
        ident
            .reference_id
            .get()
            .and_then(|rid| self.scoping.get_reference(rid).symbol_id())
            .is_none()
    }

    fn extract_member_chain<'b>(
        &self,
        expr: &'b Expression<'a>,
        out: &mut Vec<&'b str>,
    ) -> Option<ChainRoot<'a, 'b>> {
        match expr {
            Expression::Identifier(id) => {
                out.push(id.name.as_str());
                Some(ChainRoot::Ident(id))
            }
            Expression::ImportMeta(_) => {
                out.push("import");
                out.push("meta");
                Some(ChainRoot::ImportMeta)
            }
            Expression::StaticMemberExpression(mem) => {
                let root = self.extract_member_chain(&mem.object, out)?;
                out.push(mem.property.name.as_str());
                Some(root)
            }
            _ => None,
        }
    }

    fn match_define(&self, expr: &Expression<'a>) -> Option<&Expression<'a>> {
        let mut chain = Vec::new();
        let root = self.extract_member_chain(expr, &mut chain)?;
        if let ChainRoot::Ident(ident) = root {
            if !self.is_unbound_root(ident) {
                return None;
            }
        }
        for (segments, replacement) in &self.defines {
            if segments.len() == chain.len()
                && segments
                    .iter()
                    .zip(chain.iter())
                    .all(|(a, b)| a.as_str() == *b)
            {
                return Some(replacement);
            }
        }
        None
    }
}

impl<'a, 's> VisitMut<'a> for DefineReplacer<'a, 's> {
    fn visit_assignment_expression(&mut self, it: &mut AssignmentExpression<'a>) {
        // Do not replace LHS assignment target; only visit right-hand side.
        self.visit_expression(&mut it.right);
    }

    fn visit_update_expression(&mut self, _it: &mut UpdateExpression<'a>) {
        // Do not replace operand of `++` / `--`.
    }

    fn visit_unary_expression(&mut self, it: &mut UnaryExpression<'a>) {
        if it.operator == UnaryOperator::Delete {
            return;
        }
        walk_mut::walk_unary_expression(self, it);
    }

    fn visit_object_property(&mut self, it: &mut ObjectProperty<'a>) {
        self.visit_property_key(&mut it.key);
        if it.shorthand && self.match_define(&it.value).is_some() {
            it.shorthand = false;
        }
        self.visit_expression(&mut it.value);
    }

    fn visit_expression(&mut self, it: &mut Expression<'a>) {
        if let Some(replacement) = self.match_define(it) {
            *it = replacement.clone_in(self.allocator);
            return;
        }
        walk_mut::walk_expression(self, it);
    }
}

pub(crate) fn apply_defines<'a>(
    allocator: &'a Allocator,
    program: &mut Program<'a>,
    scoping: &Scoping,
    defines: &[DefineEntry],
) {
    let parsed_defines = defines
        .iter()
        .map(|entry| {
            let expr = parse_replacement_expr(allocator, &entry.replacement_js);
            (entry.segments.clone(), expr)
        })
        .collect();

    let mut replacer = DefineReplacer {
        allocator,
        scoping,
        defines: parsed_defines,
    };
    replacer.visit_program(program);
}

// ---------------------------------------------------------------------------
// Module Metadata Collection (`exports_json`)
// ---------------------------------------------------------------------------

pub(crate) fn js_str_lossy(s: JSStr<'_>) -> String {
    s.as_str()
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| String::from_utf8_lossy(s.as_bytes()).into_owned())
}

pub(crate) fn module_export_name_str<'a>(name: &'a ModuleExportName<'a>) -> &'a str {
    match name {
        ModuleExportName::IdentifierName(id) => id.name.as_str(),
        ModuleExportName::IdentifierReference(id) => id.name.as_str(),
        ModuleExportName::StringLiteral(s) => s.value.as_str().unwrap_or(""),
    }
}

pub(crate) fn collect_binding_names<'a>(pattern: &BindingPattern<'a>, out: &mut Vec<String>) {
    match pattern {
        BindingPattern::BindingIdentifier(id) => out.push(id.name.to_string()),
        BindingPattern::ObjectPattern(obj) => {
            for prop in &obj.properties {
                collect_binding_names(&prop.value, out);
            }
            if let Some(rest) = &obj.rest {
                collect_binding_names(&rest.argument, out);
            }
        }
        BindingPattern::ArrayPattern(arr) => {
            for elem in &arr.elements {
                match elem {
                    ArrayPatternElement::Elision(_) => {}
                    ArrayPatternElement::BindingIdentifier(id) => out.push(id.name.to_string()),
                    ArrayPatternElement::ObjectPattern(obj) => {
                        for prop in &obj.properties {
                            collect_binding_names(&prop.value, out);
                        }
                        if let Some(rest) = &obj.rest {
                            collect_binding_names(&rest.argument, out);
                        }
                    }
                    ArrayPatternElement::ArrayPattern(nested) => {
                        for nested_elem in &nested.elements {
                            if let Some(pat) = nested_elem.as_binding_pattern() {
                                collect_binding_names(pat, out);
                            }
                        }
                        if let Some(rest) = &nested.rest {
                            collect_binding_names(&rest.argument, out);
                        }
                    }
                    ArrayPatternElement::AssignmentPattern(assign) => {
                        collect_binding_names(&assign.left, out);
                    }
                }
            }
            if let Some(rest) = &arr.rest {
                collect_binding_names(&rest.argument, out);
            }
        }
        BindingPattern::AssignmentPattern(assign) => {
            collect_binding_names(&assign.left, out);
        }
    }
}

struct DynamicImportCollector {
    seen: BTreeSet<String>,
    items: Vec<String>,
}

impl<'a> oxc_ast_visit::Visit<'a> for DynamicImportCollector {
    fn visit_import_expression(&mut self, it: &ImportExpression<'a>) {
        if let Expression::StringLiteral(lit) = &it.source {
            let s = js_str_lossy(lit.value);
            if self.seen.insert(s.clone()) {
                self.items.push(s);
            }
        }
        oxc_ast_visit::walk::walk_import_expression(self, it);
    }
}

#[derive(Default)]
struct TopLevelAwaitDetector {
    found: bool,
}

impl<'a> oxc_ast_visit::Visit<'a> for TopLevelAwaitDetector {
    fn visit_function(&mut self, _it: &Function<'a>, _flags: oxc_semantic::ScopeFlags) {
        // Do not descend into function declarations/expressions/methods.
    }

    fn visit_arrow_function_expression(&mut self, _it: &ArrowFunctionExpression<'a>) {
        // Do not descend into arrow function bodies.
    }

    fn visit_static_block(&mut self, _it: &StaticBlock<'a>) {
        // Do not descend into class static initialization blocks.
    }

    fn visit_await_expression(&mut self, _it: &AwaitExpression<'a>) {
        self.found = true;
    }

    fn visit_for_of_statement(&mut self, it: &ForOfStatement<'a>) {
        if it.r#await {
            self.found = true;
            return;
        }
        oxc_ast_visit::walk::walk_for_of_statement(self, it);
    }

    fn visit_variable_declaration(&mut self, it: &VariableDeclaration<'a>) {
        if it.kind == VariableDeclarationKind::AwaitUsing {
            self.found = true;
            return;
        }
        oxc_ast_visit::walk::walk_variable_declaration(self, it);
    }
}

pub(crate) fn collect_module_metadata(program: &Program<'_>) -> ModuleMetadataJson {
    let mut meta = ModuleMetadataJson::default();
    let mut seen_imports = BTreeSet::new();
    let mut seen_exports = BTreeSet::new();
    let mut seen_reexports = BTreeSet::new();

    for stmt in &program.body {
        match stmt {
            Statement::ImportDeclaration(decl) => {
                let spec = js_str_lossy(decl.source.value);
                if seen_imports.insert(spec.clone()) {
                    meta.imports.push(spec);
                }
            }
            Statement::ExportDeclaration(decl) => {
                let mut names = Vec::new();
                match &decl.declaration {
                    Declaration::VariableDeclaration(var) => {
                        for declarator in &var.declarations {
                            collect_binding_names(&declarator.id, &mut names);
                        }
                    }
                    Declaration::FunctionDeclaration(func) => {
                        if let Some(id) = &func.id {
                            names.push(id.name.to_string());
                        }
                    }
                    Declaration::ClassDeclaration(cls) => {
                        if let Some(id) = &cls.id {
                            names.push(id.name.to_string());
                        }
                    }
                    _ => {}
                }
                for name in names {
                    if seen_exports.insert(name.clone()) {
                        meta.exports.push(name);
                    }
                }
            }
            Statement::ExportNamedDeclaration(decl) => {
                for spec in &decl.specifiers {
                    let name = module_export_name_str(&spec.exported).to_string();
                    if seen_exports.insert(name.clone()) {
                        meta.exports.push(name);
                    }
                }
            }
            Statement::ExportFromDeclaration(decl) => {
                let src = js_str_lossy(decl.source.value);
                if seen_imports.insert(src.clone()) {
                    meta.imports.push(src);
                }
                for spec in &decl.specifiers {
                    let name = module_export_name_str(&spec.exported).to_string();
                    if seen_exports.insert(name.clone()) {
                        meta.exports.push(name);
                    }
                }
            }
            Statement::ExportDefaultDeclaration(_) => {
                if seen_exports.insert("default".to_string()) {
                    meta.exports.push("default".to_string());
                }
            }
            Statement::ExportAllDeclaration(decl) => {
                let src = js_str_lossy(decl.source.value);
                if seen_imports.insert(src.clone()) {
                    meta.imports.push(src.clone());
                }
                if let Some(exported) = &decl.exported {
                    let name = module_export_name_str(exported).to_string();
                    if seen_exports.insert(name.clone()) {
                        meta.exports.push(name);
                    }
                } else {
                    let entry = format!("* from {src}");
                    if seen_reexports.insert(entry.clone()) {
                        meta.reexports.push(entry);
                    }
                }
            }
            _ => {}
        }
    }

    let mut dyn_collector = DynamicImportCollector {
        seen: BTreeSet::new(),
        items: Vec::new(),
    };
    oxc_ast_visit::Visit::visit_program(&mut dyn_collector, program);
    meta.dynamic_imports = dyn_collector.items;

    let mut tla_detector = TopLevelAwaitDetector::default();
    for stmt in &program.body {
        if tla_detector.found {
            break;
        }
        oxc_ast_visit::Visit::visit_statement(&mut tla_detector, stmt);
    }
    meta.has_top_level_await = tla_detector.found;

    meta
}

// ---------------------------------------------------------------------------
// ESM -> CommonJS Live-Binding Lowering (`worker_cjs`)
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) struct ImportBindingTarget {
    pub(crate) temp_var: String,
    /// `None` means namespace import (`_imp_N`); `Some(name)` means property access `_imp_N.name`.
    pub(crate) imported_prop: Option<String>,
}

impl ImportBindingTarget {
    pub(crate) fn to_js_expr(&self) -> String {
        match &self.imported_prop {
            None => self.temp_var.clone(),
            Some(prop) => {
                if is_simple_js_ident(prop) {
                    format!("{}.{prop}", self.temp_var)
                } else {
                    let quoted = serde_json::to_string(prop).unwrap_or_else(|_| "\"\"".to_string());
                    format!("{}[{quoted}]", self.temp_var)
                }
            }
        }
    }
}

pub(crate) enum ExportGetterSource {
    Expr(String),
    LocalOrImport {
        local_name: String,
        symbol_id: Option<oxc_semantic::SymbolId>,
    },
}

pub(crate) struct CjsReferenceRewriter<'a, 's> {
    pub(crate) allocator: &'a Allocator,
    pub(crate) scoping: &'s Scoping,
    pub(crate) bindings: HashMap<oxc_semantic::SymbolId, ImportBindingTarget>,
    pub(crate) saw_import_meta: bool,
}

impl<'a, 's> CjsReferenceRewriter<'a, 's> {
    fn lookup_ident(&self, ident: &IdentifierReference<'a>) -> Option<&ImportBindingTarget> {
        let rid = ident.reference_id.get()?;
        let sym_id = self.scoping.get_reference(rid).symbol_id()?;
        self.bindings.get(&sym_id)
    }

    fn build_target_expr(&self, target: &ImportBindingTarget) -> Expression<'a> {
        parse_replacement_expr(self.allocator, &target.to_js_expr())
    }
}

pub(crate) fn is_simple_js_ident(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_' || first == '$') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}

impl<'a, 's> VisitMut<'a> for CjsReferenceRewriter<'a, 's> {
    fn visit_object_property(&mut self, it: &mut ObjectProperty<'a>) {
        self.visit_property_key(&mut it.key);
        if it.shorthand {
            if let Expression::Identifier(ident) = &it.value {
                if self.lookup_ident(ident).is_some() {
                    it.shorthand = false;
                }
            }
        }
        self.visit_expression(&mut it.value);
    }

    fn visit_call_expression(&mut self, it: &mut CallExpression<'a>) {
        // Direct call to an imported function `foo(...)` -> `(0, _imp_0.foo)(...)` to keep `this === undefined`.
        let mut replaced_callee = false;
        if let Expression::Identifier(ident) = &it.callee {
            if let Some(target) = self.lookup_ident(ident).cloned() {
                if let Some(prop) = &target.imported_prop {
                    let expr_str = if is_simple_js_ident(prop) {
                        format!("(0, {}.{prop})", target.temp_var)
                    } else {
                        let quoted =
                            serde_json::to_string(prop).unwrap_or_else(|_| "\"\"".to_string());
                        format!("(0, {}[{quoted}])", target.temp_var)
                    };
                    it.callee = parse_replacement_expr(self.allocator, &expr_str);
                    replaced_callee = true;
                }
            }
        }
        if !replaced_callee {
            self.visit_expression(&mut it.callee);
        }
        for arg in it.arguments.iter_mut() {
            self.visit_argument(arg);
        }
    }

    fn visit_expression(&mut self, it: &mut Expression<'a>) {
        match it {
            Expression::Identifier(ident) => {
                if let Some(target) = self.lookup_ident(ident) {
                    *it = self.build_target_expr(target);
                    return;
                }
            }
            Expression::ImportMeta(_) => {
                self.saw_import_meta = true;
                *it = parse_replacement_expr(
                    self.allocator,
                    "(typeof __vaImportMeta !== \"undefined\" ? __vaImportMeta : { url: typeof __filename !== \"undefined\" ? \"file://\" + __filename : \"\", dirname: typeof __dirname !== \"undefined\" ? __dirname : \"\", dir: typeof __dirname !== \"undefined\" ? __dirname : \"\", filename: typeof __filename !== \"undefined\" ? __filename : \"\", path: typeof __filename !== \"undefined\" ? __filename : \"\" })",
                );
                return;
            }
            _ => {}
        }
        walk_mut::walk_expression(self, it);
    }
}

pub(crate) fn parse_statements<'a>(allocator: &'a Allocator, code: &str) -> Vec<Statement<'a>> {
    let arena_src = allocator.alloc_str(code);
    let mut parsed = Parser::new(allocator, arena_src, SourceType::cjs()).parse();
    SpanZeroer.visit_program(&mut parsed.program);
    parsed.program.body.into_iter().collect()
}

pub(crate) fn convert_esm_to_cjs<'a>(allocator: &'a Allocator, program: &mut Program<'a>) {
    convert_esm_to_cjs_opts(allocator, program, true);
}

pub(crate) fn convert_esm_to_cjs_opts<'a>(
    allocator: &'a Allocator,
    program: &mut Program<'a>,
    emit_runtime_helpers: bool,
) {
    // Check if there are any ESM declarations or `import.meta` at all.
    let has_esm_stmts = program.body.iter().any(|s| {
        matches!(
            s,
            Statement::ImportDeclaration(_)
                | Statement::ExportDeclaration(_)
                | Statement::ExportNamedDeclaration(_)
                | Statement::ExportFromDeclaration(_)
                | Statement::ExportDefaultDeclaration(_)
                | Statement::ExportAllDeclaration(_)
        )
    });

    // Build scoping on the post-TS-erasure program to track exact SymbolIds of imports.
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();

    let mut import_bindings: HashMap<oxc_semantic::SymbolId, ImportBindingTarget> = HashMap::new();
    let mut temp_counter: usize = 0;
    let mut need_to_esm = false;
    let mut need_export_star = false;
    let mut has_exports = false;

    let mut export_getters: Vec<(String, ExportGetterSource)> = Vec::new();
    let mut import_stmts: Vec<Statement<'a>> = Vec::new();
    let mut body_stmts: Vec<Statement<'a>> = Vec::new();

    let old_body: Vec<Statement<'a>> = program.body.drain(..).collect();

    for stmt in old_body {
        match stmt {
            Statement::ImportDeclaration(decl) => {
                let source_str = js_str_lossy(decl.source.value);
                let source_lit =
                    serde_json::to_string(&source_str).unwrap_or_else(|_| "\"\"".to_string());
                match &decl.specifiers {
                    None => {
                        import_stmts.extend(parse_statements(
                            allocator,
                            &format!("require({source_lit});"),
                        ));
                    }
                    Some(specs) if specs.is_empty() => {
                        import_stmts.extend(parse_statements(
                            allocator,
                            &format!("require({source_lit});"),
                        ));
                    }
                    Some(specs) => {
                        let tmp = format!("__vibearbor_imp_{temp_counter}");
                        temp_counter += 1;
                        need_to_esm = true;
                        import_stmts.extend(parse_statements(
                            allocator,
                            &format!("const {tmp} = __toESM(require({source_lit}));"),
                        ));

                        for spec in specs {
                            match spec {
                                ImportDeclarationSpecifier::ImportDefaultSpecifier(s) => {
                                    if let Some(sym_id) = s.local.symbol_id.get() {
                                        import_bindings.insert(
                                            sym_id,
                                            ImportBindingTarget {
                                                temp_var: tmp.clone(),
                                                imported_prop: Some("default".to_string()),
                                            },
                                        );
                                    }
                                }
                                ImportDeclarationSpecifier::ImportNamespaceSpecifier(s) => {
                                    if let Some(sym_id) = s.local.symbol_id.get() {
                                        import_bindings.insert(
                                            sym_id,
                                            ImportBindingTarget {
                                                temp_var: tmp.clone(),
                                                imported_prop: None,
                                            },
                                        );
                                    }
                                }
                                ImportDeclarationSpecifier::ImportSpecifier(s) => {
                                    if let Some(sym_id) = s.local.symbol_id.get() {
                                        let prop_name =
                                            module_export_name_str(&s.imported).to_string();
                                        import_bindings.insert(
                                            sym_id,
                                            ImportBindingTarget {
                                                temp_var: tmp.clone(),
                                                imported_prop: Some(prop_name),
                                            },
                                        );
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Statement::ExportDeclaration(decl) => {
                has_exports = true;
                let inner_decl = decl.unbox().declaration;
                let mut names = Vec::new();
                match &inner_decl {
                    Declaration::VariableDeclaration(var) => {
                        for declarator in &var.declarations {
                            collect_binding_names(&declarator.id, &mut names);
                        }
                    }
                    Declaration::FunctionDeclaration(func) => {
                        if let Some(id) = &func.id {
                            names.push(id.name.to_string());
                        }
                    }
                    Declaration::ClassDeclaration(cls) => {
                        if let Some(id) = &cls.id {
                            names.push(id.name.to_string());
                        }
                    }
                    _ => {}
                }
                for name in names {
                    export_getters.push((name.clone(), ExportGetterSource::Expr(name)));
                }
                body_stmts.push(Statement::from(inner_decl));
            }
            Statement::ExportNamedDeclaration(decl) => {
                has_exports = true;
                for spec in &decl.specifiers {
                    let local_name = module_export_name_str(&spec.local).to_string();
                    let exported_name = module_export_name_str(&spec.exported).to_string();
                    let symbol_id = match &spec.local {
                        ModuleExportName::IdentifierReference(id) => id
                            .reference_id
                            .get()
                            .and_then(|rid| scoping.get_reference(rid).symbol_id()),
                        _ => None,
                    };
                    export_getters.push((
                        exported_name,
                        ExportGetterSource::LocalOrImport {
                            local_name,
                            symbol_id,
                        },
                    ));
                }
            }
            Statement::ExportFromDeclaration(decl) => {
                has_exports = true;
                let source_str = js_str_lossy(decl.source.value);
                let source_lit =
                    serde_json::to_string(&source_str).unwrap_or_else(|_| "\"\"".to_string());
                let tmp = format!("__vibearbor_re_{temp_counter}");
                temp_counter += 1;
                need_to_esm = true;
                import_stmts.extend(parse_statements(
                    allocator,
                    &format!("const {tmp} = __toESM(require({source_lit}));"),
                ));

                for spec in &decl.specifiers {
                    let local_name = module_export_name_str(&spec.local);
                    let exported_name = module_export_name_str(&spec.exported).to_string();
                    let expr = if is_simple_js_ident(local_name) {
                        format!("{tmp}.{local_name}")
                    } else {
                        let q = serde_json::to_string(local_name).unwrap_or_else(|_| "\"\"".to_string());
                        format!("{tmp}[{q}]")
                    };
                    export_getters.push((exported_name, ExportGetterSource::Expr(expr)));
                }
            }
            Statement::ExportDefaultDeclaration(decl) => {
                has_exports = true;
                let default_decl = decl.unbox().declaration;
                match default_decl {
                    ExportDefaultDeclarationKind::FunctionDeclaration(mut func) => {
                        let local_name = if let Some(id) = &func.id {
                            id.name.to_string()
                        } else {
                            let name = "__vibearbor_default__".to_string();
                            let mut parsed_fn = parse_statements(
                                allocator,
                                &format!("function {name}() {{}}"),
                            );
                            if let Some(Statement::FunctionDeclaration(stub)) = parsed_fn.pop() {
                                func.id = stub.unbox().id;
                            }
                            name
                        };
                        export_getters
                            .push(("default".to_string(), ExportGetterSource::Expr(local_name)));
                        body_stmts.push(Statement::FunctionDeclaration(func));
                    }
                    ExportDefaultDeclarationKind::ClassDeclaration(mut cls) => {
                        let local_name = if let Some(id) = &cls.id {
                            id.name.to_string()
                        } else {
                            let name = "__vibearbor_default__".to_string();
                            let mut parsed_cls = parse_statements(
                                allocator,
                                &format!("class {name} {{}}"),
                            );
                            if let Some(Statement::ClassDeclaration(stub)) = parsed_cls.pop() {
                                cls.id = stub.unbox().id;
                            }
                            name
                        };
                        export_getters
                            .push(("default".to_string(), ExportGetterSource::Expr(local_name)));
                        body_stmts.push(Statement::ClassDeclaration(cls));
                    }
                    ExportDefaultDeclarationKind::TSInterfaceDeclaration(_) => {}
                    other_expr => {
                        if let Some(expr) = other_expr.into_expression_opt() {
                            let default_var = "__vibearbor_default__";
                            let mut stmts = parse_statements(
                                allocator,
                                &format!("const {default_var} = null;"),
                            );
                            if let Some(Statement::VariableDeclaration(var_decl)) = stmts.first_mut() {
                                if let Some(declarator) = var_decl.declarations.first_mut() {
                                    declarator.init = Some(expr);
                                }
                            }
                            body_stmts.extend(stmts);
                            export_getters.push((
                                "default".to_string(),
                                ExportGetterSource::Expr(default_var.to_string()),
                            ));
                        }
                    }
                }
            }
            Statement::ExportAllDeclaration(decl) => {
                has_exports = true;
                let source_str = js_str_lossy(decl.source.value);
                let source_lit =
                    serde_json::to_string(&source_str).unwrap_or_else(|_| "\"\"".to_string());
                if let Some(exported) = &decl.exported {
                    let exported_name = module_export_name_str(exported).to_string();
                    let tmp = format!("__vibearbor_ns_{temp_counter}");
                    temp_counter += 1;
                    need_to_esm = true;
                    import_stmts.extend(parse_statements(
                        allocator,
                        &format!("const {tmp} = __toESM(require({source_lit}));"),
                    ));
                    export_getters.push((exported_name, ExportGetterSource::Expr(tmp)));
                } else {
                    need_export_star = true;
                    body_stmts.extend(parse_statements(
                        allocator,
                        &format!("__exportStar(require({source_lit}), exports);"),
                    ));
                }
            }
            other => body_stmts.push(other),
        }
    }

    // Rewrite references to imported symbols and `import.meta` across `body_stmts`.
    for s in body_stmts {
        program.body.push(s);
    }

    let mut rewriter = CjsReferenceRewriter {
        allocator,
        scoping: &scoping,
        bindings: import_bindings,
        saw_import_meta: false,
    };
    rewriter.visit_program(program);
    let saw_import_meta = rewriter.saw_import_meta;

    let resolved_getters: Vec<(String, String)> = export_getters
        .into_iter()
        .map(|(exported_name, source)| {
            let expr = match source {
                ExportGetterSource::Expr(expr) => expr,
                ExportGetterSource::LocalOrImport {
                    local_name,
                    symbol_id,
                } => symbol_id
                    .and_then(|sid| rewriter.bindings.get(&sid))
                    .map(ImportBindingTarget::to_js_expr)
                    .unwrap_or(local_name),
            };
            (exported_name, expr)
        })
        .collect();

    if !has_esm_stmts && !saw_import_meta {
        // Pure CommonJS or script module; keep untouched.
        return;
    }

    let body_after_rewrite: Vec<Statement<'a>> = program.body.drain(..).collect();

    if need_to_esm && emit_runtime_helpers {
        program.body.extend(parse_statements(
            allocator,
            "function __toESM(mod) {\n\
             \x20 if (mod && mod.__esModule && Object.prototype.hasOwnProperty.call(mod, \"default\")) return mod;\n\
             \x20 const ns = { __esModule: true, default: mod };\n\
             \x20 if (mod && (typeof mod === \"object\" || typeof mod === \"function\")) {\n\
             \x20   if (!Object.prototype.hasOwnProperty.call(ns, \"__vaCjsTarget\")) {\n\
             \x20     Object.defineProperty(ns, \"__vaCjsTarget\", { value: mod });\n\
             \x20   }\n\
             \x20   for (const k of Object.keys(mod)) {\n\
             \x20     if (k !== \"default\" && k !== \"__esModule\" && !Object.prototype.hasOwnProperty.call(ns, k)) {\n\
             \x20       Object.defineProperty(ns, k, { enumerable: true, configurable: true, get: () => mod[k], set: (v) => { mod[k] = v; } });\n\
             \x20     }\n\
             \x20   }\n\
             \x20 }\n\
             \x20 return ns;\n\
             }",
        ));
    }

    if need_export_star && emit_runtime_helpers {
        program.body.extend(parse_statements(
            allocator,
            "function __exportStar(fromMod, toExports) {\n\
             \x20 if (!fromMod || (typeof fromMod !== \"object\" && typeof fromMod !== \"function\")) return;\n\
             \x20 for (const k of Object.keys(fromMod)) {\n\
             \x20   if (k !== \"default\" && k !== \"__esModule\" && !Object.prototype.hasOwnProperty.call(toExports, k)) {\n\
             \x20     Object.defineProperty(toExports, k, { enumerable: true, configurable: true, get: () => fromMod[k] });\n\
             \x20   }\n\
             \x20 }\n\
             }",
        ));
    }

    if has_exports {
        program.body.extend(parse_statements(
            allocator,
            "Object.defineProperty(exports, \"__esModule\", { value: true });",
        ));
    }

    for (exported_name, getter_expr) in resolved_getters {
        let key_lit = serde_json::to_string(&exported_name).unwrap_or_else(|_| "\"\"".to_string());
        program.body.extend(parse_statements(
            allocator,
            &format!(
                "Object.defineProperty(exports, {key_lit}, {{ enumerable: true, configurable: true, get: () => {getter_expr} }});"
            ),
        ));
    }

    for s in import_stmts {
        program.body.push(s);
    }
    for s in body_after_rewrite {
        program.body.push(s);
    }
}

pub(crate) trait IntoExpressionOpt<'a> {
    fn into_expression_opt(self) -> Option<Expression<'a>>;
}

impl<'a> IntoExpressionOpt<'a> for ExportDefaultDeclarationKind<'a> {
    fn into_expression_opt(self) -> Option<Expression<'a>> {
        // `ExportDefaultDeclarationKind` inherits `Expression` variants via `oxc_ast`.
        // Use `try_into()` if implemented or match the non-expression variants first.
        match self {
            ExportDefaultDeclarationKind::FunctionDeclaration(_)
            | ExportDefaultDeclarationKind::ClassDeclaration(_)
            | ExportDefaultDeclarationKind::TSInterfaceDeclaration(_) => None,
            other => other.try_into().ok(),
        }
    }
}

// ---------------------------------------------------------------------------
// Pure-Rust SVGR Transform (`svgr`)
// ---------------------------------------------------------------------------

fn run_svgr(source: &str, filename: &str, defines_json: Option<&str>) -> TransformOutput {
    let jsx_source = match svg_to_react_jsx(source, filename) {
        Ok(jsx) => jsx,
        Err(msg) => {
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: None,
                error: Some(msg),
            };
        }
    };
    let jsx_filename = format!("{filename}.jsx");
    run_transform(&jsx_source, &jsx_filename, false, defines_json)
}

fn component_name_from_filename(filename: &str) -> String {
    let stem = Path::new(filename)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("Component");
    let mut out = String::from("Svg");
    let mut upper_next = true;
    for ch in stem.chars() {
        if ch.is_ascii_alphanumeric() {
            if upper_next {
                out.push(ch.to_ascii_uppercase());
                upper_next = false;
            } else {
                out.push(ch);
            }
        } else {
            upper_next = true;
        }
    }
    if out == "Svg" {
        "SvgComponent".to_string()
    } else {
        out
    }
}

fn strip_xml_comments_and_prolog(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while !rest.is_empty() {
        if rest.starts_with("<![CDATA[") {
            if let Some(end) = rest[9..].find("]]>") {
                let take = 9 + end + 3;
                out.push_str(&rest[..take]);
                rest = &rest[take..];
                continue;
            }
        }
        if rest.starts_with("<?") {
            if let Some(end) = rest.find("?>") {
                rest = &rest[end + 2..];
                continue;
            }
        }
        if rest.starts_with("<!DOCTYPE") || rest.starts_with("<!doctype") {
            if let Some(end) = rest.find('>') {
                rest = &rest[end + 1..];
                continue;
            }
        }
        if rest.starts_with("<!--") {
            if let Some(end) = rest.find("-->") {
                rest = &rest[end + 3..];
                continue;
            }
        }
        if let Some(next_lt) = rest[1..].find('<') {
            out.push_str(&rest[..next_lt + 1]);
            rest = &rest[next_lt + 1..];
        } else {
            out.push_str(rest);
            break;
        }
    }
    out
}

fn escape_jsx_text(text: &str) -> String {
    if !text.contains(['{', '}']) {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len() + 16);
    for ch in text.chars() {
        match ch {
            '{' => out.push_str("{\"{\"}"),
            '}' => out.push_str("{\"}\"}"),
            _ => out.push(ch),
        }
    }
    out
}

fn find_ascii_ci(haystack: &str, needle: &str) -> Option<usize> {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() || h.len() < n.len() {
        return None;
    }
    h.windows(n.len()).position(|w| w.eq_ignore_ascii_case(n))
}

fn unwrap_cdata_segments(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = rest.find("<![CDATA[") {
        out.push_str(&rest[..pos]);
        let after = &rest[pos + 9..];
        if let Some(end) = after.find("]]>") {
            out.push_str(&after[..end]);
            rest = &after[end + 3..];
        } else {
            out.push_str(after);
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    out
}

fn camel_case_attr(name: &str) -> String {
    match name {
        "class" => return "className".to_string(),
        "for" => return "htmlFor".to_string(),
        "tabindex" => return "tabIndex".to_string(),
        "readonly" => return "readOnly".to_string(),
        "maxlength" => return "maxLength".to_string(),
        "colspan" => return "colSpan".to_string(),
        "rowspan" => return "rowSpan".to_string(),
        "xmlns:xlink" => return "xmlnsXlink".to_string(),
        "xlink:href" => return "xlinkHref".to_string(),
        "xml:space" => return "xmlSpace".to_string(),
        _ => {}
    }

    if name.starts_with("data-") || name.starts_with("aria-") {
        return name.to_string();
    }

    let mut out = String::with_capacity(name.len());
    let mut upper_next = false;
    for ch in name.chars() {
        if ch == '-' || ch == ':' {
            upper_next = true;
        } else if upper_next {
            out.push(ch.to_ascii_uppercase());
            upper_next = false;
        } else {
            out.push(ch);
        }
    }
    out
}

fn css_style_to_jsx(style_val: &str) -> String {
    let mut entries = Vec::new();
    for decl in style_val.split(';') {
        let trimmed = decl.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some((prop, val)) = trimmed.split_once(':') {
            let prop_camel = camel_case_attr(prop.trim());
            let val_escaped =
                serde_json::to_string(val.trim()).unwrap_or_else(|_| "\"\"".to_string());
            entries.push(format!("{prop_camel}: {val_escaped}"));
        }
    }
    format!("{{{{ {} }}}}", entries.join(", "))
}

fn rewrite_svg_tag_attrs(tag_inner: &str, is_root_svg: bool) -> String {
    // `tag_inner` is everything between `<` and `>` (or `/>`).
    let bytes = tag_inner.as_bytes();
    let len = bytes.len();
    let mut idx = 0;

    while idx < len && bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    let name_start = idx;
    while idx < len && !bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    let tag_name = &tag_inner[name_start..idx];

    let mut result = String::from(tag_name);

    while idx < len {
        while idx < len && bytes[idx].is_ascii_whitespace() {
            idx += 1;
        }
        if idx >= len {
            break;
        }
        let attr_start = idx;
        while idx < len && !bytes[idx].is_ascii_whitespace() && bytes[idx] != b'=' {
            idx += 1;
        }
        let raw_attr = &tag_inner[attr_start..idx];
        if raw_attr.is_empty() {
            idx += 1;
            continue;
        }

        while idx < len && bytes[idx].is_ascii_whitespace() {
            idx += 1;
        }

        let jsx_attr = camel_case_attr(raw_attr);

        if idx < len && bytes[idx] == b'=' {
            idx += 1;
            while idx < len && bytes[idx].is_ascii_whitespace() {
                idx += 1;
            }
            let val = if idx < len && (bytes[idx] == b'"' || bytes[idx] == b'\'') {
                let quote = bytes[idx];
                idx += 1;
                let v_start = idx;
                while idx < len && bytes[idx] != quote {
                    idx += 1;
                }
                let v = &tag_inner[v_start..idx];
                if idx < len {
                    idx += 1;
                }
                v
            } else {
                let v_start = idx;
                while idx < len && !bytes[idx].is_ascii_whitespace() {
                    idx += 1;
                }
                &tag_inner[v_start..idx]
            };

            if jsx_attr == "style" {
                result.push_str(&format!(" style={}", css_style_to_jsx(val)));
            } else {
                let escaped = serde_json::to_string(val).unwrap_or_else(|_| "\"\"".to_string());
                result.push_str(&format!(" {jsx_attr}={escaped}"));
            }
        } else {
            result.push_str(&format!(" {jsx_attr}"));
        }
    }

    if is_root_svg {
        result.push_str(" {...props}");
    }
    result
}

fn svg_to_react_jsx(source: &str, filename: &str) -> Result<String, String> {
    let cleaned = strip_xml_comments_and_prolog(source);
    let trimmed = cleaned.trim();

    let Some(svg_start) = trimmed.find("<svg") else {
        return Err("svgr: input does not contain an <svg> element".to_string());
    };
    let svg_slice = &trimmed[svg_start..];
    let svg_end = if let Some(pos) = svg_slice.rfind("</svg>") {
        pos + "</svg>".len()
    } else if svg_slice.ends_with("/>") {
        svg_slice.len()
    } else {
        return Err("svgr: unterminated <svg> element".to_string());
    };
    let svg_body = &svg_slice[..svg_end];

    let mut out = String::with_capacity(svg_body.len() + 128);
    let mut rest = svg_body;
    let mut is_first_tag = true;

    while let Some(lt_pos) = rest.find('<') {
        out.push_str(&escape_jsx_text(&rest[..lt_pos]));
        let after_lt = &rest[lt_pos + 1..];

        if let Some(after_cdata) = after_lt.strip_prefix("![CDATA[") {
            let Some(cdata_end) = after_cdata.find("]]>") else {
                return Err("svgr: unterminated CDATA section".to_string());
            };
            let cdata_text = &after_cdata[..cdata_end];
            let lit = serde_json::to_string(cdata_text).unwrap_or_else(|_| "\"\"".to_string());
            out.push('{');
            out.push_str(&lit);
            out.push('}');
            rest = &after_cdata[cdata_end + 3..];
            continue;
        }

        if after_lt.starts_with('/') {
            if let Some(gt_pos) = after_lt.find('>') {
                out.push('<');
                out.push_str(&after_lt[..=gt_pos]);
                rest = &after_lt[gt_pos + 1..];
                continue;
            }
            return Err("svgr: malformed closing tag".to_string());
        }

        // Find closing `>` respecting quotes inside tag attributes.
        let mut in_quote: Option<u8> = None;
        let mut gt_pos = None;
        for (i, &b) in after_lt.as_bytes().iter().enumerate() {
            match in_quote {
                Some(q) if b == q => in_quote = None,
                Some(_) => {}
                None if b == b'"' || b == b'\'' => in_quote = Some(b),
                None if b == b'>' => {
                    gt_pos = Some(i);
                    break;
                }
                None => {}
            }
        }
        let Some(gt) = gt_pos else {
            return Err("svgr: unterminated SVG tag".to_string());
        };

        let raw_inner = &after_lt[..gt];
        let self_closing = raw_inner.trim_end().ends_with('/');
        let inner = if self_closing {
            raw_inner.trim_end().trim_end_matches('/')
        } else {
            raw_inner
        };
        let tag_name = inner.split_whitespace().next().unwrap_or("");

        if tag_name.eq_ignore_ascii_case("script") {
            let after_tag = &after_lt[gt + 1..];
            if self_closing {
                rest = after_tag;
            } else if let Some(close_pos) = find_ascii_ci(after_tag, "</script") {
                let after_close = &after_tag[close_pos..];
                if let Some(close_gt) = after_close.find('>') {
                    rest = &after_close[close_gt + 1..];
                } else {
                    rest = "";
                }
            } else {
                rest = "";
            }
            continue;
        }

        if tag_name.eq_ignore_ascii_case("style") {
            let rewritten = rewrite_svg_tag_attrs(inner, false);
            out.push('<');
            out.push_str(&rewritten);
            let after_tag = &after_lt[gt + 1..];
            if self_closing {
                out.push_str(" />");
                rest = after_tag;
            } else {
                out.push('>');
                let Some(close_pos) = find_ascii_ci(after_tag, "</style") else {
                    return Err("svgr: unterminated <style> element".to_string());
                };
                let after_close = &after_tag[close_pos..];
                let Some(close_gt) = after_close.find('>') else {
                    return Err("svgr: malformed </style> tag".to_string());
                };
                let css_text = unwrap_cdata_segments(&after_tag[..close_pos]);
                let lit =
                    serde_json::to_string(&css_text).unwrap_or_else(|_| "\"\"".to_string());
                out.push('{');
                out.push_str(&lit);
                out.push_str("}</style>");
                rest = &after_close[close_gt + 1..];
            }
            continue;
        }

        let rewritten = rewrite_svg_tag_attrs(inner, is_first_tag);
        is_first_tag = false;
        out.push('<');
        out.push_str(&rewritten);
        if self_closing {
            out.push_str(" />");
        } else {
            out.push('>');
        }
        rest = &after_lt[gt + 1..];
    }
    out.push_str(&escape_jsx_text(rest));

    let comp_name = component_name_from_filename(filename);
    Ok(format!(
        "export default function {comp_name}(props) {{\n  return (\n    {out}\n  );\n}}\n"
    ))
}

// ---------------------------------------------------------------------------
// Module Resolution (`oxc_resolver`)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum StringOrVec {
    One(String),
    Many(Vec<String>),
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct ResolverOptionsJson {
    conditions: Option<Vec<String>>,
    #[serde(alias = "mainFields")]
    main_fields: Option<Vec<String>>,
    extensions: Option<Vec<String>>,
    #[serde(alias = "tsconfigPath")]
    tsconfig_path: Option<String>,
    alias: Option<BTreeMap<String, StringOrVec>>,
}

pub(crate) fn get_or_create_resolver(options_json: Option<&str>) -> Result<Arc<Resolver>, String> {
    let key = options_json.map(str::trim).unwrap_or("").to_string();

    {
        let cache = resolver_cache().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = cache.get(&key) {
            return Ok(Arc::clone(existing));
        }
    }

    let parsed: ResolverOptionsJson = if key.is_empty() {
        ResolverOptionsJson::default()
    } else {
        serde_json::from_str(&key).map_err(|e| format!("invalid options_json: {e}"))?
    };

    let mut opts = ResolveOptions::default();
    opts.node_path = false;
    opts.condition_names = parsed.conditions.unwrap_or_else(|| {
        vec![
            "browser".to_string(),
            "import".to_string(),
            "module".to_string(),
            "default".to_string(),
        ]
    });
    opts.main_fields = parsed.main_fields.unwrap_or_else(|| {
        vec![
            "browser".to_string(),
            "module".to_string(),
            "main".to_string(),
        ]
    });
    opts.extensions = parsed.extensions.unwrap_or_else(|| {
        vec![
            ".tsx".to_string(),
            ".ts".to_string(),
            ".jsx".to_string(),
            ".js".to_string(),
            ".mjs".to_string(),
            ".cjs".to_string(),
            ".json".to_string(),
        ]
    });
    opts.extension_alias = vec![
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

    if let Some(tsconfig_path) = parsed.tsconfig_path.filter(|s| !s.is_empty()) {
        opts.tsconfig = Some(TsconfigDiscovery::Manual(TsconfigOptions {
            config_file: PathBuf::from(tsconfig_path),
            references: TsconfigReferences::Auto,
        }));
    } else {
        opts.tsconfig = Some(TsconfigDiscovery::Auto);
    }

    if let Some(alias_map) = parsed.alias {
        let mut compiled = Vec::with_capacity(alias_map.len());
        for (alias_key, val) in alias_map {
            let targets = match val {
                StringOrVec::One(s) => vec![AliasValue::Path(s)],
                StringOrVec::Many(list) => list.into_iter().map(AliasValue::Path).collect(),
            };
            compiled.push((alias_key, targets));
        }
        opts.alias = compiled;
    }

    let resolver = Arc::new(Resolver::new(opts));
    let mut cache = resolver_cache().lock().unwrap_or_else(|e| e.into_inner());
    cache.insert(key, Arc::clone(&resolver));
    Ok(resolver)
}

/// Resolves `specifier` relative to `importer_path` and returns JSON
/// `{"resolved":"/abs/path"}` or `{"error":"..."}`.
pub fn resolve_specifier(
    specifier: &str,
    importer_path: &str,
    options_json: Option<&str>,
) -> String {
    let resolver = match get_or_create_resolver(options_json) {
        Ok(r) => r,
        Err(msg) => {
            return serde_json::json!({ "error": msg }).to_string();
        }
    };

    let importer = Path::new(importer_path);
    let resolution = if importer.is_dir() {
        resolver.resolve(importer, specifier)
    } else {
        resolver.resolve_file(importer, specifier)
    };

    match resolution {
        Ok(res) => {
            let resolved_str = res.full_path().to_string_lossy().into_owned();
            serde_json::json!({ "resolved": resolved_str }).to_string()
        }
        Err(err) => {
            serde_json::json!({ "error": err.to_string() }).to_string()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn has_top_level_await_for(source: &str, filename: &str) -> bool {
        let out = transform_module(source, filename, "worker_cjs", None);
        assert_eq!(out.exit_code, 0, "transform failed: {:?}", out.error);
        let json_str = out.exports_json.expect("expected exports_json");
        let parsed: Value = serde_json::from_str(&json_str).expect("valid exports_json");
        parsed
            .get("hasTopLevelAwait")
            .and_then(|v| v.as_bool())
            .expect("expected boolean hasTopLevelAwait field")
    }

    #[test]
    fn detects_top_level_await_expression() {
        assert!(has_top_level_await_for(
            "const val = await Promise.resolve(42);\nexport default val;",
            "tla.mjs"
        ));
    }

    #[test]
    fn detects_top_level_for_await_of() {
        assert!(has_top_level_await_for(
            "export const items = [];\nfor await (const x of asyncIterable) { items.push(x); }",
            "for_await.mjs"
        ));
    }

    #[test]
    fn ignores_await_inside_async_function() {
        assert!(!has_top_level_await_for(
            "export async function load() { return await Promise.resolve(1); }",
            "async_fn.mjs"
        ));
    }

    #[test]
    fn ignores_await_inside_async_arrow_function() {
        assert!(!has_top_level_await_for(
            "export const load = async () => await Promise.resolve(2);",
            "async_arrow.mjs"
        ));
    }

    #[test]
    fn ignores_await_inside_class_async_method() {
        assert!(!has_top_level_await_for(
            "export class Loader {\n  async run() { return await Promise.resolve(3); }\n}",
            "async_method.mjs"
        ));
    }

    #[test]
    fn sync_esm_reports_has_top_level_await_false() {
        assert!(!has_top_level_await_for(
            "import { x } from './dep.mjs';\nexport const y = x + 1;",
            "sync.mjs"
        ));
    }

    #[test]
    fn detects_top_level_await_using() {
        assert!(has_top_level_await_for(
            "await using res = getResource();\nexport const ok = true;",
            "await_using.mjs"
        ));
    }

    #[test]
    fn ignores_await_using_inside_async_function() {
        assert!(!has_top_level_await_for(
            "export async function run() { await using res = getResource(); return res; }",
            "async_fn_using.mjs"
        ));
    }

    #[test]
    fn worker_cjs_emits_configurable_exports_and_to_esm_target() {
        let out = transform_module(
            "import * as ns from './cjs';\nexport * from './star';\nexport const val = ns.foo;\n",
            "mod.ts",
            "worker_cjs",
            None,
        );
        assert_eq!(out.exit_code, 0, "transform failed: {:?}", out.error);
        let code = out.code.expect("expected code");
        assert!(
            code.contains("Object.defineProperty(exports, \"val\", { enumerable: true, configurable: true, get:")
                || code.contains("Object.defineProperty(exports, \"val\", {\n  enumerable: true,\n  configurable: true,"),
            "expected configurable: true on export getter: {code}"
        );
        assert!(
            code.contains("Object.defineProperty(toExports, k, { enumerable: true, configurable: true, get:")
                || code.contains("Object.defineProperty(toExports, k, {\n        enumerable: true,\n        configurable: true,"),
            "expected configurable: true inside __exportStar: {code}"
        );
        assert!(
            code.contains("Object.defineProperty(ns, \"__vaCjsTarget\", { value: mod })")
                || code.contains("Object.defineProperty(ns, \"__vaCjsTarget\", {\n      value: mod\n    })")
                || (code.contains("__vaCjsTarget") && code.contains("value: mod")),
            "expected __vaCjsTarget in __toESM: {code}"
        );
        assert!(
            code.contains("configurable: true, get: () => mod[k], set: (v) => { mod[k] = v; }")
                || (code.contains("configurable: true") && code.contains("set: (v)") && code.contains("mod[k] = v")),
            "expected configurable + setter in __toESM: {code}"
        );
    }

    #[test]
    fn worker_cjs_rewrites_import_meta_properties_via_va_import_meta() {
        let out = transform_module(
            "export const info = {\n  url: import.meta.url,\n  dirname: import.meta.dirname,\n  dir: import.meta.dir,\n  filename: import.meta.filename,\n};\n",
            "meta.ts",
            "worker_cjs",
            None,
        );
        assert_eq!(out.exit_code, 0, "transform failed: {:?}", out.error);
        let code = out.code.expect("expected code");
        assert!(!code.contains("import.meta"), "import.meta leaked: {code}");
        assert!(code.contains("__vaImportMeta"), "expected __vaImportMeta in {code}");
        assert!(code.contains(".dirname"), "expected .dirname access in {code}");
        assert!(code.contains(".dir"), "expected .dir access in {code}");
        assert!(code.contains(".filename"), "expected .filename access in {code}");
        assert!(code.contains(".url"), "expected .url access in {code}");
    }

    #[test]
    fn worker_cjs_to_esm_handles_esmodule_without_default_and_trailing_comments() {
        let out = transform_module(
            "import tslib from './tslib';\nconst noop = (any) => any;\nexport { noop };\n//# sourceMappingURL=noop.mjs.map\n// normal comment\n",
            "noop.mjs",
            "worker_cjs",
            None,
        );
        assert_eq!(out.exit_code, 0, "transform failed: {:?}", out.error);
        let code = out.code.expect("expected code");
        assert!(
            code.contains("Object.prototype.hasOwnProperty.call(mod, \"default\")"),
            "expected __esModule without default check in __toESM: {code}"
        );
        assert!(
            !code.contains("sourceMappingURL"),
            "stale comments must not be emitted in worker_cjs: {code}"
        );
        assert!(
            !code.contains("normal comment"),
            "stale normal comments must not be emitted in worker_cjs: {code}"
        );
        let allocator = Allocator::default();
        let reparse = Parser::new(&allocator, &code, SourceType::cjs()).parse();
        assert!(
            reparse.diagnostics.is_empty(),
            "generated code must parse cleanly without SyntaxError: {:?}\n{code}",
            reparse.diagnostics
        );
    }

    #[test]
    fn worker_cjs_supports_legacy_decorators_and_metadata() {
        let src = r#"
function Injectable(): ClassDecorator {
    return () => {};
}
function Inject(_token: string): ParameterDecorator {
    return () => {};
}
class DepService {}
@Injectable()
export class ExampleController {
    constructor(@Inject("DEP") private readonly dep: DepService) {}
}
"#;
        let out = transform_module(src, "example.controller.ts", "worker_cjs", None);
        assert_eq!(out.exit_code, 0, "transform failed: {:?}", out.error);
        let code = out.code.expect("expected code");
        assert!(!code.contains("@Injectable"), "decorator syntax leaked: {code}");
        assert!(!code.contains("@Inject"), "parameter decorator leaked: {code}");
        assert!(code.contains("design:paramtypes"), "expected emitDecoratorMetadata output: {code}");
        let allocator = Allocator::default();
        let reparse = Parser::new(&allocator, &code, SourceType::cjs()).parse();
        assert!(
            reparse.diagnostics.is_empty(),
            "generated decorator code must parse cleanly: {:?}\n{code}",
            reparse.diagnostics
        );
    }
}
