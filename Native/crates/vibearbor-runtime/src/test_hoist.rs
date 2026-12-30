//! AST-based mock & `vi.hoisted` hoisting transform for Vitest / Jest test files.
//!
//! Gated under `#[cfg(feature = "full-tooling")]` and exposed via
//! `vibearbor_runtime_transform_module_ex`.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use oxc_allocator::Allocator;
use oxc_ast::ast::*;
use oxc_ast_visit::{Visit, VisitMut};
use oxc_codegen::{Codegen, CodegenOptions, CommentOptions, IndentChar};
use oxc_diagnostics::OxcDiagnostic;
use oxc_parser::Parser;
use oxc_semantic::{Scoping, SemanticBuilder, SymbolFlags, SymbolId};
use oxc_transformer::{
    DecoratorOptions, JsxOptions, JsxRuntime, Module, TransformOptions, Transformer,
    TypeScriptOptions,
};
use serde::Deserialize;
use serde_json::Value;

use crate::oxc_engine::{
    apply_defines, collect_binding_names, collect_module_metadata, diagnostics_to_json_and_text,
    is_simple_js_ident, js_str_lossy, module_export_name_str, parse_defines, parse_statements,
    source_type_for_filename, CjsReferenceRewriter, ExportGetterSource, ImportBindingTarget,
    IntoExpressionOpt, TransformOutput,
};

#[derive(Debug, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct TransformExOptions {
    hoist_mocks: Option<bool>,
    jsx_runtime: Option<String>,
    defines: Option<serde_json::Map<String, Value>>,
}

/// Extended module transform supporting `"test_worker_cjs"` and `options_json.hoistMocks`.
pub fn transform_module_ex(
    source: &str,
    filename: &str,
    mode: &str,
    options_json: Option<&str>,
) -> TransformOutput {
    let parsed_opts = match parse_options_json(options_json) {
        Ok(o) => o,
        Err(err) => {
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: None,
                error: Some(err),
            };
        }
    };

    let defines_json_str = parsed_opts
        .defines
        .as_ref()
        .filter(|m| !m.is_empty())
        .and_then(|m| serde_json::to_string(m).ok());

    let should_hoist = mode == "test_worker_cjs" || parsed_opts.hoist_mocks == Some(true);
    if !should_hoist {
        return crate::oxc_engine::transform_module(
            source,
            filename,
            mode,
            defines_json_str.as_deref(),
        );
    }

    let to_cjs = match mode {
        "test_worker_cjs" | "worker_cjs" => true,
        "browser_esm" => false,
        other => {
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: None,
                error: Some(format!("unsupported transform mode for hoisting: '{other}'")),
            };
        }
    };

    let jsx_runtime = match parsed_opts
        .jsx_runtime
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some("classic") => JsxRuntime::Classic,
        _ => JsxRuntime::Automatic,
    };

    run_hoisted_transform(
        source,
        filename,
        to_cjs,
        jsx_runtime,
        defines_json_str.as_deref(),
    )
}

fn parse_options_json(options_json: Option<&str>) -> Result<TransformExOptions, String> {
    let Some(raw) = options_json.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(TransformExOptions::default());
    };
    serde_json::from_str(raw).map_err(|e| format!("invalid options_json: {e}"))
}

fn run_hoisted_transform(
    source: &str,
    filename: &str,
    to_cjs: bool,
    jsx_runtime: JsxRuntime,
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

    if !defines.is_empty() {
        apply_defines(&allocator, &mut program, &scoping, &defines);
    }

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
        runtime: jsx_runtime,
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

    let mut metadata = collect_module_metadata(&program);

    match hoist_and_lower(&allocator, &mut program, to_cjs) {
        Ok(has_async_mock) => {
            if has_async_mock {
                metadata.has_top_level_await = true;
            }
        }
        Err(tdz_err) => {
            let exports_json = serde_json::to_string(&metadata).unwrap_or_else(|_| "{}".to_string());
            return TransformOutput {
                exit_code: 1,
                code: None,
                map: None,
                exports_json: Some(exports_json),
                error: Some(tdz_err),
            };
        }
    }
    let exports_json = serde_json::to_string(&metadata).unwrap_or_else(|_| "{}".to_string());

    program.comments.clear();
    let codegen_options = CodegenOptions {
        source_map_path: Some(PathBuf::from(filename)),
        indent_char: IndentChar::Space,
        indent_width: 2,
        comments: CommentOptions::disabled(),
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

#[derive(Clone, Copy, PartialEq, Eq)]
enum StmtKind {
    HoistedDecl,
    HoistedMock,
    StaticImport,
    Body,
}

fn unwrap_parens_and_await<'a, 'b>(mut expr: &'b Expression<'a>) -> &'b Expression<'a> {
    loop {
        match expr {
            Expression::ParenthesizedExpression(p) => expr = &p.expression,
            Expression::AwaitExpression(a) => expr = &a.argument,
            _ => return expr,
        }
    }
}

fn unwrap_parens<'a, 'b>(mut expr: &'b Expression<'a>) -> &'b Expression<'a> {
    while let Expression::ParenthesizedExpression(p) = expr {
        expr = &p.expression;
    }
    expr
}

fn is_test_helper_call<'a>(expr: &Expression<'a>, methods: &[&str]) -> bool {
    let inner = unwrap_parens_and_await(expr);
    let Expression::CallExpression(call) = inner else {
        return false;
    };
    let callee = unwrap_parens(&call.callee);
    let Expression::StaticMemberExpression(mem) = callee else {
        return false;
    };
    let obj = unwrap_parens(&mem.object);
    let Expression::Identifier(obj_id) = obj else {
        return false;
    };
    let obj_name = obj_id.name.as_str();
    (obj_name == "vi" || obj_name == "jest") && methods.contains(&mem.property.name.as_str())
}

fn is_hoisted_var_decl(var_decl: &VariableDeclaration<'_>) -> bool {
    var_decl.declarations.iter().any(|decl| {
        decl.init
            .as_ref()
            .is_some_and(|init| is_test_helper_call(init, &["hoisted"]))
    })
}

fn collect_pattern_symbol_ids(pattern: &BindingPattern<'_>, out: &mut HashSet<SymbolId>) {
    match pattern {
        BindingPattern::BindingIdentifier(id) => {
            if let Some(sym_id) = id.symbol_id.get() {
                out.insert(sym_id);
            }
        }
        BindingPattern::ObjectPattern(obj) => {
            for prop in &obj.properties {
                collect_pattern_symbol_ids(&prop.value, out);
            }
            if let Some(rest) = &obj.rest {
                collect_pattern_symbol_ids(&rest.argument, out);
            }
        }
        BindingPattern::ArrayPattern(arr) => {
            for elem in &arr.elements {
                match elem {
                    ArrayPatternElement::Elision(_) => {}
                    ArrayPatternElement::BindingIdentifier(id) => {
                        if let Some(sym_id) = id.symbol_id.get() {
                            out.insert(sym_id);
                        }
                    }
                    ArrayPatternElement::ObjectPattern(obj) => {
                        for prop in &obj.properties {
                            collect_pattern_symbol_ids(&prop.value, out);
                        }
                        if let Some(rest) = &obj.rest {
                            collect_pattern_symbol_ids(&rest.argument, out);
                        }
                    }
                    ArrayPatternElement::ArrayPattern(nested) => {
                        for nested_elem in &nested.elements {
                            if let Some(pat) = nested_elem.as_binding_pattern() {
                                collect_pattern_symbol_ids(pat, out);
                            }
                        }
                        if let Some(rest) = &nested.rest {
                            collect_pattern_symbol_ids(&rest.argument, out);
                        }
                    }
                    ArrayPatternElement::AssignmentPattern(assign) => {
                        collect_pattern_symbol_ids(&assign.left, out);
                    }
                }
            }
            if let Some(rest) = &arr.rest {
                collect_pattern_symbol_ids(&rest.argument, out);
            }
        }
        BindingPattern::AssignmentPattern(assign) => {
            collect_pattern_symbol_ids(&assign.left, out);
        }
    }
}

fn collect_test_runner_import_symbols(program: &Program<'_>) -> HashSet<SymbolId> {
    let mut set = HashSet::new();
    for stmt in &program.body {
        let Statement::ImportDeclaration(decl) = stmt else {
            continue;
        };
        let src = js_str_lossy(decl.source.value);
        if src != "vitest" && src != "bun:test" && src != "@jest/globals" {
            continue;
        }
        if let Some(specs) = &decl.specifiers {
            for spec in specs {
                if let ImportDeclarationSpecifier::ImportSpecifier(s) = spec {
                    let imported = module_export_name_str(&s.imported);
                    if imported == "vi" || imported == "jest" || imported == "expect" {
                        if let Some(sym_id) = s.local.symbol_id.get() {
                            set.insert(sym_id);
                        }
                    }
                }
            }
        }
    }
    set
}

fn collect_jsx_runtime_import_symbols(program: &Program<'_>) -> HashSet<SymbolId> {
    let mut set = HashSet::new();
    for stmt in &program.body {
        let Statement::ImportDeclaration(decl) = stmt else {
            continue;
        };
        let src = js_str_lossy(decl.source.value);
        if src != "react/jsx-runtime" && src != "react/jsx-dev-runtime" {
            continue;
        }
        if let Some(specs) = &decl.specifiers {
            for spec in specs {
                match spec {
                    ImportDeclarationSpecifier::ImportSpecifier(s) => {
                        if let Some(sym_id) = s.local.symbol_id.get() {
                            set.insert(sym_id);
                        }
                    }
                    ImportDeclarationSpecifier::ImportDefaultSpecifier(s) => {
                        if let Some(sym_id) = s.local.symbol_id.get() {
                            set.insert(sym_id);
                        }
                    }
                    ImportDeclarationSpecifier::ImportNamespaceSpecifier(s) => {
                        if let Some(sym_id) = s.local.symbol_id.get() {
                            set.insert(sym_id);
                        }
                    }
                }
            }
        }
    }
    set
}

struct HoistedCaptureChecker<'s> {
    scoping: &'s Scoping,
    allowed_hoisted: &'s HashSet<SymbolId>,
    test_runner_imports: &'s HashSet<SymbolId>,
    jsx_runtime_imports: &'s HashSet<SymbolId>,
    tdz_error: Option<String>,
}

impl<'a, 's> Visit<'a> for HoistedCaptureChecker<'s> {
    fn visit_identifier_reference(&mut self, it: &IdentifierReference<'a>) {
        if self.tdz_error.is_some() {
            return;
        }
        if let Some(rid) = it.reference_id.get() {
            if let Some(sym_id) = self.scoping.get_reference(rid).symbol_id() {
                if self.scoping.symbol_scope_id(sym_id) == self.scoping.root_scope_id()
                    && !self.allowed_hoisted.contains(&sym_id)
                    && !self.test_runner_imports.contains(&sym_id)
                    && !self.jsx_runtime_imports.contains(&sym_id)
                {
                    let flags = self.scoping.symbol_flags(sym_id);
                    // Top-level `function f() {}` declarations are hoisted in JS;
                    // imports, `const`, `let`, `var`, and `class` are not initialized when mocks run.
                    if !flags.contains(SymbolFlags::Function) {
                        let name = it.name.as_str();
                        self.tdz_error = Some(format!(
                            "ReferenceError: Cannot access '{name}' before initialization (mock factory is hoisted above imports)"
                        ));
                    }
                }
            }
        }
    }
}

fn classify_statement(stmt: &Statement<'_>) -> StmtKind {
    match stmt {
        Statement::VariableDeclaration(var_decl) if is_hoisted_var_decl(var_decl) => {
            StmtKind::HoistedDecl
        }
        Statement::ExportDeclaration(exp_decl) => match &exp_decl.declaration {
            Declaration::VariableDeclaration(var_decl) if is_hoisted_var_decl(var_decl) => {
                StmtKind::HoistedDecl
            }
            _ => StmtKind::Body,
        },
        Statement::ExpressionStatement(expr_stmt)
            if is_test_helper_call(&expr_stmt.expression, &["hoisted"]) =>
        {
            StmtKind::HoistedDecl
        }
        Statement::ExpressionStatement(expr_stmt)
            if is_test_helper_call(&expr_stmt.expression, &["mock", "unmock"]) =>
        {
            StmtKind::HoistedMock
        }
        Statement::ImportDeclaration(_) => StmtKind::StaticImport,
        _ => StmtKind::Body,
    }
}

fn validate_hoisted_tdz(
    program: &Program<'_>,
    scoping: &Scoping,
    test_runner_imports: &HashSet<SymbolId>,
    jsx_runtime_imports: &HashSet<SymbolId>,
) -> Result<(), String> {
    let mut allowed_hoisted = HashSet::new();
    let mut mock_indices = Vec::new();

    // Pass 1: validate `vi.hoisted(...)` declarations in source order, building `allowed_hoisted`.
    for (idx, stmt) in program.body.iter().enumerate() {
        match classify_statement(stmt) {
            StmtKind::HoistedDecl => {
                let mut checker = HoistedCaptureChecker {
                    scoping,
                    allowed_hoisted: &allowed_hoisted,
                    test_runner_imports,
                    jsx_runtime_imports,
                    tdz_error: None,
                };
                checker.visit_statement(stmt);
                if let Some(err) = checker.tdz_error {
                    return Err(err);
                }
                match stmt {
                    Statement::VariableDeclaration(var_decl) => {
                        for decl in &var_decl.declarations {
                            collect_pattern_symbol_ids(&decl.id, &mut allowed_hoisted);
                        }
                    }
                    Statement::ExportDeclaration(exp_decl) => {
                        if let Declaration::VariableDeclaration(var_decl) = &exp_decl.declaration {
                            for decl in &var_decl.declarations {
                                collect_pattern_symbol_ids(&decl.id, &mut allowed_hoisted);
                            }
                        }
                    }
                    _ => {}
                }
            }
            StmtKind::HoistedMock => {
                mock_indices.push(idx);
            }
            _ => {}
        }
    }

    // Pass 2: validate all hoisted `vi.mock` / `jest.mock` / `unmock` statements against full `allowed_hoisted`.
    for idx in mock_indices {
        let stmt = &program.body[idx];
        let mut checker = HoistedCaptureChecker {
            scoping,
            allowed_hoisted: &allowed_hoisted,
            test_runner_imports,
            jsx_runtime_imports,
            tdz_error: None,
        };
        checker.visit_statement(stmt);
        if let Some(err) = checker.tdz_error {
            return Err(err);
        }
    }

    Ok(())
}

fn contains_async_mock_factory(stmts: &[Statement<'_>]) -> bool {
    for stmt in stmts {
        let Statement::ExpressionStatement(expr_stmt) = stmt else {
            continue;
        };
        let inner = unwrap_parens_and_await(&expr_stmt.expression);
        if !is_test_helper_call(inner, &["mock"]) {
            continue;
        }
        let Expression::CallExpression(call) = inner else {
            continue;
        };
        let Some(factory_expr) = call.arguments.get(1).and_then(|arg| arg.as_expression()) else {
            continue;
        };
        match unwrap_parens(factory_expr) {
            Expression::FunctionExpression(func) if func.r#async => return true,
            Expression::ArrowFunctionExpression(arrow) if arrow.r#async => return true,
            _ => {}
        }
    }
    false
}

fn hoist_and_lower<'a>(
    allocator: &'a Allocator,
    program: &mut Program<'a>,
    to_cjs: bool,
) -> Result<bool, String> {
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
    let test_runner_imports = collect_test_runner_import_symbols(program);
    let jsx_runtime_imports = collect_jsx_runtime_import_symbols(program);
    validate_hoisted_tdz(program, &scoping, &test_runner_imports, &jsx_runtime_imports)?;

    if !to_cjs {
        // Pure ESM hoisting: jsx runtime imports -> hoisted decls -> hoisted mocks -> flush async mocks -> static imports -> remaining body
        let old_body: Vec<Statement<'a>> = program.body.drain(..).collect();
        let mut jsx_runtime_imports_esm = Vec::new();
        let mut hoisted_decls = Vec::new();
        let mut hoisted_mocks = Vec::new();
        let mut imports = Vec::new();
        let mut body = Vec::new();
        for stmt in old_body {
            match classify_statement(&stmt) {
                StmtKind::HoistedDecl => hoisted_decls.push(stmt),
                StmtKind::HoistedMock => hoisted_mocks.push(stmt),
                StmtKind::StaticImport => {
                    let is_jsx_rt = matches!(
                        &stmt,
                        Statement::ImportDeclaration(decl)
                            if {
                                let s = js_str_lossy(decl.source.value);
                                s == "react/jsx-runtime" || s == "react/jsx-dev-runtime"
                            }
                    );
                    if is_jsx_rt {
                        jsx_runtime_imports_esm.push(stmt);
                    } else {
                        imports.push(stmt);
                    }
                }
                StmtKind::Body => body.push(stmt),
            }
        }
        let has_async_mock = contains_async_mock_factory(&hoisted_mocks);
        program.body.extend(jsx_runtime_imports_esm);
        program.body.extend(hoisted_decls);
        program.body.extend(hoisted_mocks);
        if has_async_mock {
            program.body.extend(parse_statements(
                allocator,
                "if (typeof globalThis.__vaFlushAsyncMocks === \"function\") await globalThis.__vaFlushAsyncMocks();",
            ));
        }
        program.body.extend(imports);
        program.body.extend(body);
        return Ok(has_async_mock);
    }

    // Combined ESM -> CJS lowering + mock hoisting.
    let mut import_bindings: HashMap<SymbolId, ImportBindingTarget> = HashMap::new();
    let mut temp_counter: usize = 0;
    let mut need_to_esm = false;
    let mut need_export_star = false;
    let mut has_exports = false;

    let mut export_getters: Vec<(String, ExportGetterSource)> = Vec::new();
    let mut jsx_runtime_import_stmts: Vec<Statement<'a>> = Vec::new();
    let mut import_stmts: Vec<Statement<'a>> = Vec::new();
    let mut hoisted_decls: Vec<Statement<'a>> = Vec::new();
    let mut hoisted_mocks: Vec<Statement<'a>> = Vec::new();
    let mut body_stmts: Vec<Statement<'a>> = Vec::new();

    let old_body: Vec<Statement<'a>> = program.body.drain(..).collect();

    for stmt in old_body {
        let kind = classify_statement(&stmt);
        match stmt {
            Statement::ImportDeclaration(decl) => {
                let source_str = js_str_lossy(decl.source.value);
                let is_jsx_runtime =
                    source_str == "react/jsx-runtime" || source_str == "react/jsx-dev-runtime";
                let target_imports = if is_jsx_runtime {
                    &mut jsx_runtime_import_stmts
                } else {
                    &mut import_stmts
                };
                let source_lit =
                    serde_json::to_string(&source_str).unwrap_or_else(|_| "\"\"".to_string());
                match &decl.specifiers {
                    None => {
                        target_imports.extend(parse_statements(
                            allocator,
                            &format!("require({source_lit});"),
                        ));
                    }
                    Some(specs) if specs.is_empty() => {
                        target_imports.extend(parse_statements(
                            allocator,
                            &format!("require({source_lit});"),
                        ));
                    }
                    Some(specs) => {
                        let tmp = format!("__vibearbor_imp_{temp_counter}");
                        temp_counter += 1;
                        need_to_esm = true;
                        target_imports.extend(parse_statements(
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
                let lowered = Statement::from(inner_decl);
                if kind == StmtKind::HoistedDecl {
                    hoisted_decls.push(lowered);
                } else {
                    body_stmts.push(lowered);
                }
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
                        let q = serde_json::to_string(local_name)
                            .unwrap_or_else(|_| "\"\"".to_string());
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
                            let mut parsed_fn =
                                parse_statements(allocator, &format!("function {name}() {{}}"));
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
                            let mut parsed_cls =
                                parse_statements(allocator, &format!("class {name} {{}}"));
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
                            if let Some(Statement::VariableDeclaration(var_decl)) =
                                stmts.first_mut()
                            {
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
            other => match kind {
                StmtKind::HoistedDecl => hoisted_decls.push(other),
                StmtKind::HoistedMock => hoisted_mocks.push(other),
                _ => body_stmts.push(other),
            },
        }
    }

    // Rewrite hoisted statements WITHOUT rewriting `test_runner_imports` (`vi`, `jest`, `expect`),
    // because hoisted statements execute BEFORE `require("vitest")` and use the global test harness bindings.
    let hoisted_bindings: HashMap<SymbolId, ImportBindingTarget> = import_bindings
        .iter()
        .filter(|(sym_id, _)| !test_runner_imports.contains(sym_id))
        .map(|(k, v)| (*k, v.clone()))
        .collect();

    let mut hoisted_rewriter = CjsReferenceRewriter {
        allocator,
        scoping: &scoping,
        bindings: hoisted_bindings,
        saw_import_meta: false,
    };
    for stmt in hoisted_decls.iter_mut() {
        hoisted_rewriter.visit_statement(stmt);
    }
    for stmt in hoisted_mocks.iter_mut() {
        hoisted_rewriter.visit_statement(stmt);
    }

    let mut body_rewriter = CjsReferenceRewriter {
        allocator,
        scoping: &scoping,
        bindings: import_bindings,
        saw_import_meta: false,
    };
    for stmt in body_stmts.iter_mut() {
        body_rewriter.visit_statement(stmt);
    }

    let resolved_getters: Vec<(String, String)> = export_getters
        .into_iter()
        .map(|(exported_name, source)| {
            let expr = match source {
                ExportGetterSource::Expr(expr) => expr,
                ExportGetterSource::LocalOrImport {
                    local_name,
                    symbol_id,
                } => symbol_id
                    .and_then(|sid| body_rewriter.bindings.get(&sid))
                    .map(ImportBindingTarget::to_js_expr)
                    .unwrap_or(local_name),
            };
            (exported_name, expr)
        })
        .collect();

    if need_to_esm {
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

    if need_export_star {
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

    // 0. JSX automatic runtime imports BEFORE hoisted decls/mocks (so hoisted JSX factories don't hit TDZ)
    program.body.extend(jsx_runtime_import_stmts);

    // 1. Hoisted `vi.hoisted(...)` declarations FIRST
    program.body.extend(hoisted_decls);

    // 2. Hoisted `vi.mock` / `jest.mock` / `vi.unmock` / `jest.unmock` registrations SECOND
    let has_async_mock = contains_async_mock_factory(&hoisted_mocks);
    program.body.extend(hoisted_mocks);
    if has_async_mock {
        program.body.extend(parse_statements(
            allocator,
            "if (typeof globalThis.__vaFlushAsyncMocks === \"function\") await globalThis.__vaFlushAsyncMocks();",
        ));
    }

    // 3. Export descriptors (if any) + static `require(...)` statements THIRD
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
    program.body.extend(import_stmts);

    // 4. Remaining module body FOURTH
    program.body.extend(body_stmts);

    Ok(has_async_mock)
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hoists_vi_hoisted_and_vi_mock_before_imports_preserving_ts() {
        let src = r#"
import { vi, expect, test } from "vitest";
import { compute } from "./math";

const { mockCompute } = await vi.hoisted(async () => ({
    mockCompute: vi.fn((x: number): number => x * 10),
}));

vi.mock("./math", () => ({
    compute: mockCompute,
}));

test("uses hoisted mock", () => {
    expect(compute(3)).toBe(30);
});
"#;
        let out = transform_module_ex(src, "suite.test.ts", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");
        assert!(!code.contains(": number"), "TS types should be erased");

        let pos_hoisted = code.find("vi.hoisted").expect("vi.hoisted emitted");
        let pos_mock = code.find("vi.mock(\"./math\"").expect("vi.mock emitted");
        let pos_req = code.find("require(\"./math\")").expect("require emitted");
        let pos_test = code.find("uses hoisted mock").expect("test body emitted");

        assert!(
            pos_hoisted < pos_mock && pos_mock < pos_req && pos_req < pos_test,
            "expected order hoisted < mock < require < test, got:\n{code}"
        );
    }

    #[test]
    fn hoists_jest_mock_and_vi_unmock_above_imports_and_requires() {
        let src = r#"
import { foo } from "./foo";
const bar = require("./bar");

jest.mock("./foo", () => ({ foo: () => "mocked" }));
vi.unmock("./bar");

export const result = foo() + String(bar);
"#;
        let out = transform_module_ex(src, "jest_unmock.test.ts", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");

        let pos_jest_mock = code.find("jest.mock(\"./foo\"").expect("jest.mock");
        let pos_vi_unmock = code.find("vi.unmock(\"./bar\"").expect("vi.unmock");
        let pos_req_foo = code.find("require(\"./foo\")").expect("require(./foo)");
        let pos_req_bar = code.find("require(\"./bar\")").expect("require(./bar)");

        assert!(pos_jest_mock < pos_req_foo);
        assert!(pos_vi_unmock < pos_req_foo);
        assert!(pos_vi_unmock < pos_req_bar);
    }

    #[test]
    fn leaves_vi_domock_and_jest_domock_in_original_position() {
        let src = r#"
import { greet } from "./greet";

const localGreeting = "hello-dynamic";
vi.doMock("./greet", () => ({
    greet: () => localGreeting,
}));
jest.doMock("./other", () => ({ ok: true }));
export const out = greet();
"#;
        let out = transform_module_ex(src, "domock.test.ts", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");

        let pos_req = code.find("require(\"./greet\")").expect("require");
        let pos_local = code.find("const localGreeting").expect("localGreeting");
        let pos_domock = code.find("vi.doMock(\"./greet\"").expect("vi.doMock");
        let pos_jest_domock = code.find("jest.doMock(\"./other\"").expect("jest.doMock");

        assert!(
            pos_req < pos_local && pos_local < pos_domock && pos_domock < pos_jest_domock,
            "doMock must stay after require and localGreeting, got:\n{code}"
        );
    }

    #[test]
    fn detects_unhoisted_local_variable_capture_tdz_error() {
        let src = r#"
import { greet } from "./greet";

const secretValue = "not-hoisted";
vi.mock("./greet", () => ({
    greet: () => secretValue,
}));
"#;
        let out = transform_module_ex(src, "tdz.test.ts", "test_worker_cjs", None);
        assert_ne!(out.exit_code, 0, "expected TDZ diagnostic error");
        let err = out.error.expect("error message");
        assert_eq!(
            err,
            "ReferenceError: Cannot access 'secretValue' before initialization (mock factory is hoisted above imports)"
        );
    }

    #[test]
    fn detects_imported_binding_capture_tdz_error() {
        let src = r#"
import { helper } from "./helper";

jest.mock("./greet", () => ({
    greet: () => helper(),
}));
"#;
        let out = transform_module_ex(src, "tdz_import.test.ts", "test_worker_cjs", None);
        assert_ne!(out.exit_code, 0, "expected TDZ diagnostic error for imported binding");
        let err = out.error.expect("error message");
        assert_eq!(
            err,
            "ReferenceError: Cannot access 'helper' before initialization (mock factory is hoisted above imports)"
        );
    }

    #[test]
    fn allows_local_params_and_hoisted_option_via_options_json() {
        let src = r#"
import { greet } from "./greet";
const prefix = vi.hoisted(() => "hi");
vi.mock("./greet", () => {
    const suffix = "!";
    return { greet: (name: string) => `${prefix} ${name}${suffix}` };
});
export const msg = greet("world");
"#;
        let out = transform_module_ex(
            src,
            "opts.test.ts",
            "worker_cjs",
            Some(r#"{"hoistMocks":true}"#),
        );
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");
        let pos_prefix = code.find("vi.hoisted").unwrap();
        let pos_mock = code.find("vi.mock").unwrap();
        let pos_req = code.find("require(\"./greet\")").unwrap();
        assert!(pos_prefix < pos_mock && pos_mock < pos_req);
    }

    #[test]
    fn test_worker_cjs_emits_configurable_to_esm_and_clears_stale_comments() {
        let src = "import * as ns from './ns';\nconst noop = (any) => any;\nexport { noop };\n//# sourceMappingURL=noop.mjs.map\n// normal comment\n";
        let out = transform_module_ex(src, "noop.test.mjs", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");
        assert!(code.contains("__vaCjsTarget"), "expected __vaCjsTarget: {code}");
        assert!(
            code.contains("Object.prototype.hasOwnProperty.call(mod, \"default\")"),
            "expected __esModule without default check: {code}"
        );
        assert!(code.contains("configurable: true"), "expected configurable: true: {code}");
        assert!(code.contains("mod[k] = v"), "expected setter in __toESM: {code}");
        assert!(!code.contains("sourceMappingURL"), "stale comment leaked: {code}");
        assert!(!code.contains("normal comment"), "stale comment leaked: {code}");
        let allocator = Allocator::default();
        let reparse = Parser::new(&allocator, &code, oxc_span::SourceType::cjs()).parse();
        assert!(
            reparse.diagnostics.is_empty(),
            "generated code must parse cleanly: {:?}\n{code}",
            reparse.diagnostics
        );
    }

    #[test]
    fn test_worker_cjs_allows_jsx_inside_hoisted_vi_mock_without_tdz() {
        let src = r#"
import { vi, describe, test } from "vitest";
import { Child } from "./Child";

vi.mock("./Child", () => ({
    Child: () => <div className="mocked">ok</div>,
}));

describe("jsx mock", () => {
    test("renders", () => {
        expect(Child).toBeDefined();
    });
});
"#;
        let out = transform_module_ex(src, "App.test.tsx", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "unexpected TDZ/transform failure: {:?}", out.error);
        let code = out.code.expect("code");
        let pos_jsx_req = code
            .find("require(\"react/jsx-runtime\")")
            .expect("expected react/jsx-runtime require");
        let pos_mock = code.find("vi.mock").expect("expected vi.mock");
        let pos_child_req = code
            .find("require(\"./Child\")")
            .expect("expected ./Child require");
        assert!(
            pos_jsx_req < pos_mock && pos_mock < pos_child_req,
            "expected jsx-runtime before vi.mock and vi.mock before ./Child:\n{code}"
        );
    }

    #[test]
    fn test_worker_cjs_supports_legacy_decorators_and_metadata() {
        let src = r#"
function Injectable(): ClassDecorator {
    return () => {};
}
function Inject(_token: string): ParameterDecorator {
    return () => {};
}
class Dep {}
@Injectable()
export class TestController {
    constructor(@Inject("DEP") private readonly dep: Dep) {}
}
"#;
        let out = transform_module_ex(src, "ctrl.test.ts", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");
        assert!(!code.contains("@Injectable"), "decorator syntax leaked: {code}");
        assert!(!code.contains("@Inject"), "param decorator syntax leaked: {code}");
        assert!(code.contains("design:paramtypes"), "expected metadata emit: {code}");
    }

    #[test]
    fn sync_mock_factory_with_nested_async_method_does_not_inject_tla() {
        let src = r#"
import { fetchUser } from "./api";
vi.mock("./api", () => ({
    fetchUser: async () => ({ id: 1 }),
}));
test("sync factory", async () => {
    expect(await fetchUser()).toEqual({ id: 1 });
});
"#;
        let out = transform_module_ex(src, "sync_nested_async.test.ts", "test_worker_cjs", None);
        assert_eq!(out.exit_code, 0, "error: {:?}", out.error);
        let code = out.code.expect("code");
        let meta: serde_json::Value = serde_json::from_str(
            out.exports_json.as_deref().expect("exports_json"),
        )
        .expect("valid exports_json");
        assert_eq!(
            meta["hasTopLevelAwait"],
            serde_json::Value::Bool(false),
            "sync factory with nested async method should NOT set hasTopLevelAwait: {meta}"
        );
        assert!(
            !code.contains("__vaFlushAsyncMocks"),
            "sync factory with nested async method should NOT inject __vaFlushAsyncMocks:\n{code}"
        );
    }
}
