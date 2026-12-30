//! Pure-Rust non-JIT `wasmi 2.0.6` WebAssembly engine for `JSContext` on iPadOS.
//!
//! Strictly enforces App Store Guideline 2.5.2 (pure-Rust bytecode interpreter,
//! zero JIT, zero `mmap(PROT_EXEC)`), per-session store isolation, bounded
//! memory/table/instance/fuel/depth limits, and sound re-entrancy via `ctx_stack`.

use serde::{Deserialize, Serialize};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr};
use std::fmt;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::{Arc, Mutex};
use std::thread::{self, ThreadId};
use wasmi::errors::{GlobalError, InstantiationError, LinkerError, MemoryError, TableError};
use wasmi::{
    AsContextMut, Caller, CompilationMode, Config, Engine, Error, Extern, ExternRef, ExternType,
    Func, FuncType, Global, GlobalType, Linker, Memory, MemoryType, Mutability, Nullable, Ref,
    RefType, Store, StoreContextMut, StoreLimits, StoreLimitsBuilder, Table, TableType, TrapCode,
    Val, ValType,
};

use crate::{into_c_string_ptr, read_optional_c_str, read_required_c_str, VibeArborMemoryFreeFn};

// ---------------------------------------------------------------------------
// C ABI Enums & Structs (mirrored in `Native/include/vibearbor_ffi_full.h`)
// ---------------------------------------------------------------------------

pub const VIBEARBOR_WASM_OK: i32 = 0;
pub const VIBEARBOR_WASM_ERR_COMPILE: i32 = 1;
pub const VIBEARBOR_WASM_ERR_LINK: i32 = 2;
pub const VIBEARBOR_WASM_ERR_RUNTIME: i32 = 3;
pub const VIBEARBOR_WASM_ERR_RANGE: i32 = 4;
pub const VIBEARBOR_WASM_ERR_TYPE: i32 = 5;
pub const VIBEARBOR_WASM_ERR_JS_EXCEPTION: i32 = 6;
pub const VIBEARBOR_WASM_ERR_PANIC: i32 = -99;

pub const VIBEARBOR_WASM_VAL_I32: i32 = 0;
pub const VIBEARBOR_WASM_VAL_I64: i32 = 1;
pub const VIBEARBOR_WASM_VAL_F32: i32 = 2;
pub const VIBEARBOR_WASM_VAL_F64: i32 = 3;
pub const VIBEARBOR_WASM_VAL_FUNCREF: i32 = 4;
pub const VIBEARBOR_WASM_VAL_EXTERNREF: i32 = 5;

const DEFAULT_MAX_MEMORY_PAGES: u32 = 4_096; // 256 MiB
const DEFAULT_MAX_TABLE_ELEMENTS: u32 = 100_000;
const DEFAULT_MAX_INSTANCES: u32 = 64;
const DEFAULT_MAX_MODULE_BYTES: usize = 64 * 1024 * 1024; // 64 MiB
// `resvg.wasm` 1200x630 PNG rendering consumes >2B fuel in pure non-JIT interpreter while
// 100B still bounds runaway infinite loops cleanly.
const DEFAULT_FUEL_PER_CALL: u64 = 100_000_000_000;
const DEFAULT_MAX_HOST_CALL_DEPTH: u32 = 128;
const WASM_PAGE_BYTES: usize = 65_536;

#[repr(C)]
#[derive(Copy, Clone, Debug, Default)]
pub struct VibeArborWasmVal {
    pub kind: i32,
    pub i32_val: i32,
    pub i64_val: i64,
    pub f32_val: f32,
    pub f64_val: f64,
    pub ref_id: u64,
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct VibeArborWasmMemoryView {
    pub data: *mut u8,
    pub byte_len: usize,
    pub current_pages: u32,
    pub max_pages: i32,
    pub generation: u64,
}

impl Default for VibeArborWasmMemoryView {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            byte_len: 0,
            current_pages: 0,
            max_pages: -1,
            generation: 0,
        }
    }
}

pub type VibeArborWasmHostCallFn = Option<
    unsafe extern "C" fn(
        cb_ctx: *mut c_void,
        import_id: u64,
        args: *const VibeArborWasmVal,
        args_len: usize,
        out_results: *mut VibeArborWasmVal,
        results_cap: usize,
        out_error_utf8: *mut *mut c_char,
    ) -> i32,
>;

// ---------------------------------------------------------------------------
// Options & JSON Descriptors
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawStoreOptions {
    max_memory_pages: Option<u32>,
    max_table_elements: Option<u32>,
    max_instances: Option<u32>,
    max_module_bytes: Option<usize>,
    fuel_per_call: Option<u64>,
    max_host_call_depth: Option<u32>,
}

#[derive(Debug, Clone)]
pub struct StoreOptions {
    pub max_memory_pages: u32,
    pub max_table_elements: u32,
    pub max_instances: u32,
    pub max_module_bytes: usize,
    pub fuel_per_call: u64,
    pub max_host_call_depth: u32,
}

impl Default for StoreOptions {
    fn default() -> Self {
        Self {
            max_memory_pages: DEFAULT_MAX_MEMORY_PAGES,
            max_table_elements: DEFAULT_MAX_TABLE_ELEMENTS,
            max_instances: DEFAULT_MAX_INSTANCES,
            max_module_bytes: DEFAULT_MAX_MODULE_BYTES,
            fuel_per_call: DEFAULT_FUEL_PER_CALL,
            max_host_call_depth: DEFAULT_MAX_HOST_CALL_DEPTH,
        }
    }
}

impl StoreOptions {
    fn from_json(opt_json: Option<&str>) -> Result<Self, String> {
        let Some(raw_str) = opt_json.map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Self::default());
        };
        let parsed: RawStoreOptions =
            serde_json::from_str(raw_str).map_err(|e| format!("invalid options_json: {e}"))?;
        let mut opts = Self::default();
        if let Some(v) = parsed.max_memory_pages {
            opts.max_memory_pages = v;
        }
        if let Some(v) = parsed.max_table_elements {
            opts.max_table_elements = v;
        }
        if let Some(v) = parsed.max_instances {
            opts.max_instances = v;
        }
        if let Some(v) = parsed.max_module_bytes {
            opts.max_module_bytes = v;
        }
        if let Some(v) = parsed.fuel_per_call {
            opts.fuel_per_call = v;
        }
        if let Some(v) = parsed.max_host_call_depth {
            opts.max_host_call_depth = v;
        }
        Ok(opts)
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ImportDescriptorJson {
    module: String,
    name: String,
    kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    results: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    element: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    min: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    val_type: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mutable: Option<bool>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ExportDescriptorJson {
    name: String,
    kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    results: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    element: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    min: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    val_type: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mutable: Option<bool>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImportBindingInput {
    module: String,
    name: String,
    kind: String,
    import_id: Option<u64>,
    func_id: Option<u64>,
    mem_id: Option<u64>,
    table_id: Option<u64>,
    global_id: Option<u64>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct InstantiatedExportJson {
    name: String,
    kind: String,
    id: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    results: Option<Vec<i32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    element: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    val_type: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mutable: Option<bool>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct FuncTypeJson {
    params: Vec<i32>,
    results: Vec<i32>,
}

// ---------------------------------------------------------------------------
// HostError & ExternRefTag
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum WasmHostError {
    JsException(String),
    Runtime(String),
    Range(String),
    Type(String),
}

impl fmt::Display for WasmHostError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::JsException(msg)
            | Self::Runtime(msg)
            | Self::Range(msg)
            | Self::Type(msg) => f.write_str(msg),
        }
    }
}

impl wasmi::errors::HostError for WasmHostError {}

#[derive(Debug)]
struct ExternRefTag {
    id: u64,
    dead_list: Arc<Mutex<Vec<u64>>>,
}

impl Drop for ExternRefTag {
    fn drop(&mut self) {
        if let Ok(mut list) = self.dead_list.lock() {
            list.push(self.id);
        }
    }
}

#[derive(Debug)]
struct TrackedMemory {
    memory: Memory,
    last_byte_len: usize,
    generation: u64,
}

pub struct HostState {
    limits: StoreLimits,
    next_id: u64,
    funcs: HashMap<u64, Func>,
    func_ids_by_key: HashMap<String, u64>,
    memories: HashMap<u64, TrackedMemory>,
    memory_ids_by_key: HashMap<String, u64>,
    tables: HashMap<u64, Table>,
    table_ids_by_key: HashMap<String, u64>,
    globals: HashMap<u64, Global>,
    global_ids_by_key: HashMap<String, u64>,
    externrefs_by_id: HashMap<u64, ExternRef>,
    dead_externrefs: Arc<Mutex<Vec<u64>>>,
}

impl HostState {
    fn new(options: &StoreOptions) -> Self {
        let max_mem_bytes = (options.max_memory_pages as usize).saturating_mul(WASM_PAGE_BYTES);
        let limits = StoreLimitsBuilder::new()
            .memory_size(max_mem_bytes)
            .table_elements(options.max_table_elements as usize)
            .instances(options.max_instances as usize)
            .build();
        Self {
            limits,
            next_id: 1,
            funcs: HashMap::new(),
            func_ids_by_key: HashMap::new(),
            memories: HashMap::new(),
            memory_ids_by_key: HashMap::new(),
            tables: HashMap::new(),
            table_ids_by_key: HashMap::new(),
            globals: HashMap::new(),
            global_ids_by_key: HashMap::new(),
            externrefs_by_id: HashMap::new(),
            dead_externrefs: Arc::new(Mutex::new(Vec::new())),
        }
    }

    fn alloc_id(&mut self) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        id
    }

    fn register_func(&mut self, func: Func) -> u64 {
        let key = format!("{func:?}");
        if let Some(&existing) = self.func_ids_by_key.get(&key) {
            return existing;
        }
        let id = self.alloc_id();
        self.func_ids_by_key.insert(key, id);
        self.funcs.insert(id, func);
        id
    }

    fn register_memory(&mut self, mem: Memory, byte_len: usize) -> u64 {
        let key = format!("{mem:?}");
        if let Some(&existing) = self.memory_ids_by_key.get(&key) {
            return existing;
        }
        let id = self.alloc_id();
        self.memory_ids_by_key.insert(key, id);
        self.memories.insert(
            id,
            TrackedMemory {
                memory: mem,
                last_byte_len: byte_len,
                generation: 0,
            },
        );
        id
    }

    fn register_table(&mut self, table: Table) -> u64 {
        let key = format!("{table:?}");
        if let Some(&existing) = self.table_ids_by_key.get(&key) {
            return existing;
        }
        let id = self.alloc_id();
        self.table_ids_by_key.insert(key, id);
        self.tables.insert(id, table);
        id
    }

    fn register_global(&mut self, global: Global) -> u64 {
        let key = format!("{global:?}");
        if let Some(&existing) = self.global_ids_by_key.get(&key) {
            return existing;
        }
        let id = self.alloc_id();
        self.global_ids_by_key.insert(key, id);
        self.globals.insert(id, global);
        id
    }
}

// ---------------------------------------------------------------------------
// Store & Module Opaque Types
// ---------------------------------------------------------------------------

pub struct VibeArborWasmStore {
    engine: Engine,
    options: StoreOptions,
    owner_thread: ThreadId,
    root_store: Cell<Option<Box<Store<HostState>>>>,
    ctx_stack: RefCell<Vec<*mut StoreContextMut<'static, HostState>>>,
    call_depth: Cell<u32>,
    dead_externrefs: Arc<Mutex<Vec<u64>>>,
}

pub struct VibeArborWasmModule {
    _engine: Engine,
    module: wasmi::Module,
    custom_sections: Vec<(String, Vec<u8>)>,
}

// RAII guards for sound re-entrancy & panic/unwind safety.

struct RootStoreGuard<'a> {
    owner: &'a VibeArborWasmStore,
    store: Option<Box<Store<HostState>>>,
}

impl<'a> RootStoreGuard<'a> {
    fn take(owner: &'a VibeArborWasmStore) -> Result<Self, String> {
        let Some(store) = owner.root_store.take() else {
            return Err("WebAssembly store is currently locked or unavailable".to_owned());
        };
        Ok(Self {
            owner,
            store: Some(store),
        })
    }

    fn store_mut(&mut self) -> &mut Store<HostState> {
        // SAFETY: `store` is always `Some` until `Drop` runs.
        self.store.as_deref_mut().expect("RootStoreGuard active")
    }
}

impl Drop for RootStoreGuard<'_> {
    fn drop(&mut self) {
        if let Some(store) = self.store.take() {
            self.owner.root_store.set(Some(store));
        }
    }
}

struct ActiveCtxGuard<'a> {
    owner: &'a VibeArborWasmStore,
}

impl<'a> ActiveCtxGuard<'a> {
    fn push(owner: &'a VibeArborWasmStore, ctx: &mut StoreContextMut<'_, HostState>) -> Self {
        let ptr = (ctx as *mut StoreContextMut<'_, HostState>)
            .cast::<StoreContextMut<'static, HostState>>();
        owner.ctx_stack.borrow_mut().push(ptr);
        Self { owner }
    }
}

impl Drop for ActiveCtxGuard<'_> {
    fn drop(&mut self) {
        self.owner.ctx_stack.borrow_mut().pop();
    }
}

struct PopCtxGuard<'a> {
    owner: &'a VibeArborWasmStore,
    ptr: Option<*mut StoreContextMut<'static, HostState>>,
}

impl<'a> PopCtxGuard<'a> {
    fn pop(owner: &'a VibeArborWasmStore) -> Option<Self> {
        let ptr = owner.ctx_stack.borrow_mut().pop()?;
        Some(Self {
            owner,
            ptr: Some(ptr),
        })
    }

    unsafe fn ctx_mut(&mut self) -> &mut StoreContextMut<'static, HostState> {
        // SAFETY: Caller guarantees `ptr` points to the active frame's `StoreContextMut`
        // and is uniquely borrowed until `PopCtxGuard` drops.
        unsafe { &mut *self.ptr.expect("PopCtxGuard active") }
    }
}

impl Drop for PopCtxGuard<'_> {
    fn drop(&mut self) {
        if let Some(ptr) = self.ptr.take() {
            self.owner.ctx_stack.borrow_mut().push(ptr);
        }
    }
}

struct DepthGuard<'a> {
    owner: &'a VibeArborWasmStore,
}

impl<'a> DepthGuard<'a> {
    fn enter(owner: &'a VibeArborWasmStore) -> Result<Self, WasmHostError> {
        let cur = owner.call_depth.get();
        if cur >= owner.options.max_host_call_depth {
            return Err(WasmHostError::Runtime(format!(
                "Maximum WebAssembly host call depth ({}) exceeded",
                owner.options.max_host_call_depth
            )));
        }
        owner.call_depth.set(cur + 1);
        Ok(Self { owner })
    }
}

impl Drop for DepthGuard<'_> {
    fn drop(&mut self) {
        let cur = self.owner.call_depth.get();
        self.owner.call_depth.set(cur.saturating_sub(1));
    }
}

// Send-safe pointer wrapper for passing `*const VibeArborWasmStore` into `Linker::func_new` closures.
// Safety is guaranteed at runtime because every C ABI entrypoint checks `owner_thread == current().id()`.
#[derive(Copy, Clone)]
struct StorePtr(*const VibeArborWasmStore);
unsafe impl Send for StorePtr {}
unsafe impl Sync for StorePtr {}

#[derive(Copy, Clone)]
struct HostCallbackCtx {
    cb: unsafe extern "C" fn(
        *mut c_void,
        u64,
        *const VibeArborWasmVal,
        usize,
        *mut VibeArborWasmVal,
        usize,
        *mut *mut c_char,
    ) -> i32,
    ctx: *mut c_void,
    free_cb: VibeArborMemoryFreeFn,
}
unsafe impl Send for HostCallbackCtx {}
unsafe impl Sync for HostCallbackCtx {}

impl VibeArborWasmStore {
    fn check_thread(&self) -> Result<(), (i32, String)> {
        if self.owner_thread != thread::current().id() {
            return Err((
                VIBEARBOR_WASM_ERR_RUNTIME,
                "WebAssembly store accessed from wrong thread".to_owned(),
            ));
        }
        Ok(())
    }

    fn with_active_ctx<R>(
        &self,
        f: impl FnOnce(StoreContextMut<'_, HostState>) -> Result<R, (i32, String)>,
    ) -> Result<R, (i32, String)> {
        self.check_thread()?;
        let has_stacked = !self.ctx_stack.borrow().is_empty();
        if has_stacked {
            let mut pop = PopCtxGuard::pop(self).ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RUNTIME,
                    "WebAssembly context stack underflow".to_owned(),
                )
            })?;
            // SAFETY: `pop` uniquely borrows the active `StoreContextMut` for the duration of `f`.
            let parent_ctx = unsafe { pop.ctx_mut() };
            f(parent_ctx.as_context_mut())
        } else {
            let mut root = RootStoreGuard::take(self)
                .map_err(|msg| (VIBEARBOR_WASM_ERR_RUNTIME, msg))?;
            f(root.store_mut().as_context_mut())
        }
    }
}

// ---------------------------------------------------------------------------
// Conversion & Error Mapping Helpers
// ---------------------------------------------------------------------------

fn make_engine(options: &StoreOptions) -> Engine {
    let mut config = Config::default();
    config.consume_fuel(options.fuel_per_call > 0);
    config.ignore_custom_sections(false);
    config.compilation_mode(CompilationMode::Eager);
    config.set_max_recursion_depth(1024);
    config.set_max_stack_height(1024 * 1024);
    config.set_max_cached_stacks(4);
    Engine::new(&config)
}

fn val_type_to_kind(ty: ValType) -> Result<i32, String> {
    match ty {
        ValType::I32 => Ok(VIBEARBOR_WASM_VAL_I32),
        ValType::I64 => Ok(VIBEARBOR_WASM_VAL_I64),
        ValType::F32 => Ok(VIBEARBOR_WASM_VAL_F32),
        ValType::F64 => Ok(VIBEARBOR_WASM_VAL_F64),
        ValType::FuncRef => Ok(VIBEARBOR_WASM_VAL_FUNCREF),
        ValType::ExternRef => Ok(VIBEARBOR_WASM_VAL_EXTERNREF),
        ValType::V128 => Err("v128 SIMD values are not supported".to_owned()),
    }
}

fn ref_type_to_string(ty: RefType) -> &'static str {
    match ty {
        RefType::Func => "funcref",
        RefType::Extern => "externref",
    }
}

fn kind_to_ref_type(kind: i32) -> Result<RefType, (i32, String)> {
    match kind {
        VIBEARBOR_WASM_VAL_FUNCREF => Ok(RefType::Func),
        VIBEARBOR_WASM_VAL_EXTERNREF => Ok(RefType::Extern),
        other => Err((
            VIBEARBOR_WASM_ERR_TYPE,
            format!("invalid table element kind: {other}"),
        )),
    }
}

fn get_or_create_externref(
    mut ctx: StoreContextMut<'_, HostState>,
    ref_id: u64,
) -> Nullable<ExternRef> {
    if ref_id == 0 {
        return Nullable::Null;
    }
    if let Some(&existing) = ctx.data().externrefs_by_id.get(&ref_id) {
        return Nullable::Val(existing);
    }
    let dead_list = Arc::clone(&ctx.data().dead_externrefs);
    let ext = ExternRef::new(&mut ctx, ExternRefTag { id: ref_id, dead_list });
    ctx.data_mut().externrefs_by_id.insert(ref_id, ext);
    Nullable::Val(ext)
}

fn externref_to_id(ctx: &StoreContextMut<'_, HostState>, ext: Nullable<&ExternRef>) -> u64 {
    match ext {
        Nullable::Null => 0,
        Nullable::Val(e) => {
            if let Some(tag) = e.data(ctx).downcast_ref::<ExternRefTag>() {
                tag.id
            } else {
                0
            }
        }
    }
}

fn c_val_to_wasm(
    ctx: StoreContextMut<'_, HostState>,
    c_val: VibeArborWasmVal,
    expected_ty: Option<ValType>,
) -> Result<Val, (i32, String)> {
    if let Some(exp) = expected_ty {
        let expected_kind = val_type_to_kind(exp).map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
        if c_val.kind != expected_kind {
            return Err((
                VIBEARBOR_WASM_ERR_TYPE,
                format!(
                    "WebAssembly value kind mismatch: expected {expected_kind}, got {}",
                    c_val.kind
                ),
            ));
        }
    }
    match c_val.kind {
        VIBEARBOR_WASM_VAL_I32 => Ok(Val::I32(c_val.i32_val)),
        VIBEARBOR_WASM_VAL_I64 => Ok(Val::I64(c_val.i64_val)),
        VIBEARBOR_WASM_VAL_F32 => Ok(Val::F32(c_val.f32_val.into())),
        VIBEARBOR_WASM_VAL_F64 => Ok(Val::F64(c_val.f64_val.into())),
        VIBEARBOR_WASM_VAL_FUNCREF => {
            if c_val.ref_id == 0 {
                Ok(Val::FuncRef(Nullable::Null))
            } else {
                let func = ctx.data().funcs.get(&c_val.ref_id).copied().ok_or_else(|| {
                    (
                        VIBEARBOR_WASM_ERR_TYPE,
                        format!("unknown funcref id {}", c_val.ref_id),
                    )
                })?;
                Ok(Val::FuncRef(Nullable::Val(func)))
            }
        }
        VIBEARBOR_WASM_VAL_EXTERNREF => {
            let ext = get_or_create_externref(ctx, c_val.ref_id);
            Ok(Val::ExternRef(ext))
        }
        other => Err((
            VIBEARBOR_WASM_ERR_TYPE,
            format!("unsupported WebAssembly value kind {other}"),
        )),
    }
}

fn wasm_val_to_c(mut ctx: StoreContextMut<'_, HostState>, val: &Val) -> Result<VibeArborWasmVal, (i32, String)> {
    match val {
        Val::I32(v) => Ok(VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I32,
            i32_val: *v,
            ..Default::default()
        }),
        Val::I64(v) => Ok(VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I64,
            i64_val: *v,
            ..Default::default()
        }),
        Val::F32(v) => Ok(VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F32,
            f32_val: (*v).into(),
            ..Default::default()
        }),
        Val::F64(v) => Ok(VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F64,
            f64_val: (*v).into(),
            ..Default::default()
        }),
        Val::FuncRef(nullable) => {
            let ref_id = match nullable.as_ref() {
                Nullable::Null => 0,
                Nullable::Val(func) => ctx.data_mut().register_func(*func),
            };
            Ok(VibeArborWasmVal {
                kind: VIBEARBOR_WASM_VAL_FUNCREF,
                ref_id,
                ..Default::default()
            })
        }
        Val::ExternRef(nullable) => {
            let ref_id = externref_to_id(&ctx, nullable.as_ref());
            Ok(VibeArborWasmVal {
                kind: VIBEARBOR_WASM_VAL_EXTERNREF,
                ref_id,
                ..Default::default()
            })
        }
        Val::V128(_) => Err((
            VIBEARBOR_WASM_ERR_TYPE,
            "v128 SIMD values are not supported".to_owned(),
        )),
    }
}

fn c_val_to_ref(
    ctx: StoreContextMut<'_, HostState>,
    c_val: VibeArborWasmVal,
    expected: RefType,
) -> Result<Ref, (i32, String)> {
    match (expected, c_val.kind) {
        (RefType::Func, VIBEARBOR_WASM_VAL_FUNCREF) => {
            if c_val.ref_id == 0 {
                Ok(Ref::Func(Nullable::Null))
            } else {
                let func = ctx.data().funcs.get(&c_val.ref_id).copied().ok_or_else(|| {
                    (
                        VIBEARBOR_WASM_ERR_TYPE,
                        format!("unknown funcref id {}", c_val.ref_id),
                    )
                })?;
                Ok(Ref::Func(Nullable::Val(func)))
            }
        }
        (RefType::Extern, VIBEARBOR_WASM_VAL_EXTERNREF) => {
            let ext = get_or_create_externref(ctx, c_val.ref_id);
            Ok(Ref::Extern(ext))
        }
        _ => Err((
            VIBEARBOR_WASM_ERR_TYPE,
            format!(
                "table element type mismatch: expected {}, got kind {}",
                ref_type_to_string(expected),
                c_val.kind
            ),
        )),
    }
}

fn ref_to_c(mut ctx: StoreContextMut<'_, HostState>, r: &Ref) -> VibeArborWasmVal {
    match r {
        Ref::Func(nullable) => {
            let ref_id = match nullable.as_ref() {
                Nullable::Null => 0,
                Nullable::Val(func) => ctx.data_mut().register_func(*func),
            };
            VibeArborWasmVal {
                kind: VIBEARBOR_WASM_VAL_FUNCREF,
                ref_id,
                ..Default::default()
            }
        }
        Ref::Extern(nullable) => {
            let ref_id = externref_to_id(&ctx, nullable.as_ref());
            VibeArborWasmVal {
                kind: VIBEARBOR_WASM_VAL_EXTERNREF,
                ref_id,
                ..Default::default()
            }
        }
    }
}

fn map_wasmi_error(err: &Error, default_status: i32) -> (i32, String) {
    if let Some(host_err) = err.downcast_ref::<WasmHostError>() {
        let code = match host_err {
            WasmHostError::JsException(_) => VIBEARBOR_WASM_ERR_JS_EXCEPTION,
            WasmHostError::Runtime(_) => VIBEARBOR_WASM_ERR_RUNTIME,
            WasmHostError::Range(_) => VIBEARBOR_WASM_ERR_RANGE,
            WasmHostError::Type(_) => VIBEARBOR_WASM_ERR_TYPE,
        };
        return (code, host_err.to_string());
    }

    if let Some(trap) = err.as_trap_code() {
        let msg = match trap {
            TrapCode::OutOfFuel => "WebAssembly execution ran out of fuel".to_owned(),
            other => format!("WebAssembly trap: {other}"),
        };
        return (VIBEARBOR_WASM_ERR_RUNTIME, msg);
    }

    use wasmi::errors::ErrorKind;
    let status = match err.kind() {
        ErrorKind::Linker(LinkerError::MissingDefinition { .. })
        | ErrorKind::Linker(LinkerError::InvalidTypeDefinition { .. })
        | ErrorKind::Linker(LinkerError::DuplicateDefinition { .. }) => VIBEARBOR_WASM_ERR_LINK,
        ErrorKind::Instantiation(inst_err) => match inst_err {
            InstantiationError::MismatchedNumberOfImports { .. }
            | InstantiationError::ImportTypeMismatch { .. }
            | InstantiationError::GlobalTypeMismatch { .. }
            | InstantiationError::FuncTypeMismatch { .. }
            | InstantiationError::TableTypeMismatch { .. }
            | InstantiationError::MemoryTypeMismatch { .. } => VIBEARBOR_WASM_ERR_LINK,
            InstantiationError::ElementSegmentDoesNotFit { .. }
            | InstantiationError::UnexpectedStartFn { .. }
            | InstantiationError::TooManyInstances
            | InstantiationError::TooManyTables
            | InstantiationError::TooManyMemories
            | InstantiationError::FailedToInstantiateMemory(_)
            | InstantiationError::FailedToInstantiateTable(_) => VIBEARBOR_WASM_ERR_RUNTIME,
        },
        ErrorKind::Wasm(_)
        | ErrorKind::Read(_)
        | ErrorKind::Translation(_)
        | ErrorKind::UserLimits(_)
        | ErrorKind::ImplementationLimits(_) => VIBEARBOR_WASM_ERR_COMPILE,
        ErrorKind::Global(GlobalError::ImmutableWrite | GlobalError::TypeMismatch { .. }) => {
            VIBEARBOR_WASM_ERR_TYPE
        }
        ErrorKind::Memory(MemoryError::OutOfBoundsGrowth | MemoryError::OutOfBoundsAccess) => {
            VIBEARBOR_WASM_ERR_RANGE
        }
        ErrorKind::Table(
            TableError::SetOutOfBounds
            | TableError::GrowOutOfBounds
            | TableError::FillOutOfBounds
            | TableError::InitOutOfBounds
            | TableError::CopyOutOfBounds,
        ) => VIBEARBOR_WASM_ERR_RANGE,
        ErrorKind::Table(TableError::ElementTypeMismatch) => VIBEARBOR_WASM_ERR_TYPE,
        ErrorKind::Func(func_err) => {
            use wasmi::errors::FuncError;
            match func_err {
                FuncError::MismatchingParameterType
                | FuncError::MismatchingParameterLen
                | FuncError::MismatchingResultType
                | FuncError::MismatchingResultLen => VIBEARBOR_WASM_ERR_TYPE,
                _ => default_status,
            }
        }
        _ => default_status,
    };
    (status, err.to_string())
}

fn build_memory_view(
    mut ctx: StoreContextMut<'_, HostState>,
    mem_id: u64,
) -> Result<VibeArborWasmMemoryView, (i32, String)> {
    let mem = ctx
        .data()
        .memories
        .get(&mem_id)
        .map(|t| t.memory)
        .ok_or_else(|| {
            (
                VIBEARBOR_WASM_ERR_RANGE,
                format!("unknown WebAssembly memory id {mem_id}"),
            )
        })?;
    let cur_len = mem.data_size(&ctx);
    let cur_pages = mem.size(&ctx);
    let max_pages = mem.ty(&ctx).maximum();
    let data_ptr = if cur_len == 0 {
        ptr::null_mut()
    } else {
        mem.data_ptr(&ctx)
    };

    if let Some(tracked) = ctx.data_mut().memories.get_mut(&mem_id) {
        if cur_len > tracked.last_byte_len {
            tracked.last_byte_len = cur_len;
            tracked.generation = tracked.generation.saturating_add(1);
        }
        Ok(VibeArborWasmMemoryView {
            data: data_ptr,
            byte_len: cur_len,
            current_pages: u32::try_from(cur_pages).unwrap_or(u32::MAX),
            max_pages: max_pages
                .and_then(|m| i32::try_from(m).ok())
                .unwrap_or(-1),
            generation: tracked.generation,
        })
    } else {
        Err((
            VIBEARBOR_WASM_ERR_RANGE,
            format!("unknown WebAssembly memory id {mem_id}"),
        ))
    }
}

unsafe fn write_out_error(out_error_utf8: *mut *mut c_char, msg: &str) {
    if !out_error_utf8.is_null() {
        // SAFETY: Caller guarantees `out_error_utf8` is writable when non-null.
        unsafe {
            *out_error_utf8 = into_c_string_ptr(msg);
        }
    }
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    let mut i = 0;
    while i + 3 <= input.len() {
        let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8) | (input[i + 2] as u32);
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3f) as usize] as char);
        out.push(TABLE[(n & 0x3f) as usize] as char);
        i += 3;
    }
    let rem = input.len() - i;
    if rem == 1 {
        let n = (input[i] as u32) << 16;
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push('=');
        out.push('=');
    } else if rem == 2 {
        let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8);
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3f) as usize] as char);
        out.push('=');
    }
    out
}

/// Fallback pure-Rust LEB128 section-0 custom-section scanner (used in addition to `wasmi`).
fn scan_custom_sections_fallback(bytes: &[u8]) -> Vec<(String, Vec<u8>)> {
    fn read_uleb128(slice: &[u8], pos: &mut usize) -> Option<u32> {
        let mut result: u32 = 0;
        let mut shift: u32 = 0;
        loop {
            let b = *slice.get(*pos)?;
            *pos += 1;
            let low = (b & 0x7f) as u32;
            result |= low.checked_shl(shift)?;
            if b & 0x80 == 0 {
                return Some(result);
            }
            shift += 7;
            if shift >= 35 {
                return None;
            }
        }
    }

    if bytes.len() < 8 || &bytes[0..4] != b"\0asm" {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut pos = 8;
    while pos < bytes.len() {
        let sec_id = bytes[pos];
        pos += 1;
        let Some(sec_len) = read_uleb128(bytes, &mut pos).map(|v| v as usize) else {
            break;
        };
        if pos.saturating_add(sec_len) > bytes.len() {
            break;
        }
        let sec_end = pos + sec_len;
        if sec_id == 0 {
            let mut name_pos = pos;
            if let Some(name_len) = read_uleb128(bytes, &mut name_pos).map(|v| v as usize) {
                if name_pos.saturating_add(name_len) <= sec_end {
                    if let Ok(name) = std::str::from_utf8(&bytes[name_pos..name_pos + name_len]) {
                        let data = bytes[name_pos + name_len..sec_end].to_vec();
                        out.push((name.to_owned(), data));
                    }
                }
            }
        }
        pos = sec_end;
    }
    out
}

// ---------------------------------------------------------------------------
// Core Implementation Functions (called by C ABI wrappers)
// ---------------------------------------------------------------------------

pub unsafe fn store_new(
    options_json: *const c_char,
    out_error_utf8: *mut *mut c_char,
) -> *mut VibeArborWasmStore {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let opt_str = match unsafe { read_optional_c_str(options_json, "options_json") } {
            Ok(s) => s,
            Err(err) => {
                unsafe { write_out_error(out_error_utf8, &err) };
                return ptr::null_mut();
            }
        };
        let options = match StoreOptions::from_json(opt_str) {
            Ok(o) => o,
            Err(err) => {
                unsafe { write_out_error(out_error_utf8, &err) };
                return ptr::null_mut();
            }
        };
        let engine = make_engine(&options);
        let host_state = HostState::new(&options);
        let dead_externrefs = Arc::clone(&host_state.dead_externrefs);
        let mut store = Box::new(Store::new(&engine, host_state));
        store.limiter(|state| &mut state.limits);
        let wrapper = Box::new(VibeArborWasmStore {
            engine,
            options,
            owner_thread: thread::current().id(),
            root_store: Cell::new(Some(store)),
            ctx_stack: RefCell::new(Vec::new()),
            call_depth: Cell::new(0),
            dead_externrefs,
        });
        Box::into_raw(wrapper)
    }));

    result.unwrap_or_else(|_| {
        unsafe { write_out_error(out_error_utf8, "vibearbor-wasm: internal panic in store_new") };
        ptr::null_mut()
    })
}

pub unsafe fn store_free(store: *mut VibeArborWasmStore) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !store.is_null() {
            // SAFETY: Allocated via `Box::into_raw` in `store_new`.
            unsafe {
                drop(Box::from_raw(store));
            }
        }
    }));
}

pub unsafe fn bytes_free(ptr: *mut u8, len: usize) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() && len > 0 {
            // SAFETY: Allocated as `Box<[u8]>` or `Vec<u8>` with exact `len == capacity`.
            unsafe {
                drop(Vec::from_raw_parts(ptr, len, len));
            }
        }
    }));
}

pub unsafe fn validate(
    bytes: *const u8,
    len: usize,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if len > DEFAULT_MAX_MODULE_BYTES {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!("WebAssembly module exceeds maximum byte size ({DEFAULT_MAX_MODULE_BYTES})"),
                )
            };
            return VIBEARBOR_WASM_ERR_RANGE;
        }
        let slice = if len == 0 {
            &[]
        } else if bytes.is_null() {
            unsafe { write_out_error(out_error_utf8, "null bytes pointer") };
            return VIBEARBOR_WASM_ERR_COMPILE;
        } else {
            // SAFETY: Caller guarantees `bytes[0..len]` is readable.
            unsafe { std::slice::from_raw_parts(bytes, len) }
        };

        let engine = make_engine(&StoreOptions::default());
        match wasmi::Module::validate(&engine, slice) {
            Ok(()) => VIBEARBOR_WASM_OK,
            Err(err) => {
                unsafe { write_out_error(out_error_utf8, &err.to_string()) };
                VIBEARBOR_WASM_ERR_COMPILE
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe { write_out_error(out_error_utf8, "vibearbor-wasm: internal panic in validate") };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn module_compile(
    store: *mut VibeArborWasmStore,
    bytes: *const u8,
    len: usize,
    out_error_utf8: *mut *mut c_char,
) -> *mut VibeArborWasmModule {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return ptr::null_mut();
        }
        // SAFETY: Caller guarantees `store` is valid for the duration of the call.
        let store_ref = unsafe { &*store };
        if let Err((_, msg)) = store_ref.check_thread() {
            unsafe { write_out_error(out_error_utf8, &msg) };
            return ptr::null_mut();
        }

        if len > store_ref.options.max_module_bytes {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!(
                        "WebAssembly module size ({len}) exceeds limit ({})",
                        store_ref.options.max_module_bytes
                    ),
                )
            };
            return ptr::null_mut();
        }
        let slice = if len == 0 {
            &[]
        } else if bytes.is_null() {
            unsafe { write_out_error(out_error_utf8, "null bytes pointer") };
            return ptr::null_mut();
        } else {
            // SAFETY: Caller guarantees `bytes[0..len]` is readable.
            unsafe { std::slice::from_raw_parts(bytes, len) }
        };

        match wasmi::Module::new(&store_ref.engine, slice) {
            Ok(module) => {
                let mut custom_sections: Vec<(String, Vec<u8>)> = module
                    .custom_sections()
                    .map(|cs| (cs.name().to_owned(), cs.data().to_vec()))
                    .collect();
                if custom_sections.is_empty() {
                    custom_sections = scan_custom_sections_fallback(slice);
                }
                Box::into_raw(Box::new(VibeArborWasmModule {
                    _engine: store_ref.engine.clone(),
                    module,
                    custom_sections,
                }))
            }
            Err(err) => {
                unsafe { write_out_error(out_error_utf8, &err.to_string()) };
                ptr::null_mut()
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe {
            write_out_error(
                out_error_utf8,
                "vibearbor-wasm: internal panic in module_compile",
            )
        };
        ptr::null_mut()
    })
}

pub unsafe fn module_free(module: *mut VibeArborWasmModule) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !module.is_null() {
            // SAFETY: Allocated via `Box::into_raw` in `module_compile`.
            unsafe {
                drop(Box::from_raw(module));
            }
        }
    }));
}

pub unsafe fn module_imports_json(module: *const VibeArborWasmModule) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if module.is_null() {
            return into_c_string_ptr("[]");
        }
        // SAFETY: Caller guarantees `module` is valid when non-null.
        let m = unsafe { &*module };
        let mut items = Vec::new();
        for imp in m.module.imports() {
            let desc = match imp.ty() {
                ExternType::Func(ft) => {
                    let params = ft
                        .params()
                        .iter()
                        .filter_map(|t| val_type_to_kind(*t).ok())
                        .collect();
                    let results = ft
                        .results()
                        .iter()
                        .filter_map(|t| val_type_to_kind(*t).ok())
                        .collect();
                    ImportDescriptorJson {
                        module: imp.module().to_owned(),
                        name: imp.name().to_owned(),
                        kind: "function".to_owned(),
                        params: Some(params),
                        results: Some(results),
                        element: None,
                        min: None,
                        max: None,
                        val_type: None,
                        mutable: None,
                    }
                }
                ExternType::Memory(mt) => ImportDescriptorJson {
                    module: imp.module().to_owned(),
                    name: imp.name().to_owned(),
                    kind: "memory".to_owned(),
                    params: None,
                    results: None,
                    element: None,
                    min: Some(mt.minimum()),
                    max: mt.maximum(),
                    val_type: None,
                    mutable: None,
                },
                ExternType::Table(tt) => ImportDescriptorJson {
                    module: imp.module().to_owned(),
                    name: imp.name().to_owned(),
                    kind: "table".to_owned(),
                    params: None,
                    results: None,
                    element: Some(ref_type_to_string(tt.element()).to_owned()),
                    min: Some(tt.minimum()),
                    max: tt.maximum(),
                    val_type: None,
                    mutable: None,
                },
                ExternType::Global(gt) => ImportDescriptorJson {
                    module: imp.module().to_owned(),
                    name: imp.name().to_owned(),
                    kind: "global".to_owned(),
                    params: None,
                    results: None,
                    element: None,
                    min: None,
                    max: None,
                    val_type: val_type_to_kind(gt.content()).ok(),
                    mutable: Some(gt.mutability() == Mutability::Var),
                },
            };
            items.push(desc);
        }
        let json = serde_json::to_string(&items).unwrap_or_else(|_| "[]".to_owned());
        into_c_string_ptr(&json)
    }));
    result.unwrap_or_else(|_| into_c_string_ptr("[]"))
}

pub unsafe fn module_exports_json(module: *const VibeArborWasmModule) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if module.is_null() {
            return into_c_string_ptr("[]");
        }
        // SAFETY: Caller guarantees `module` is valid when non-null.
        let m = unsafe { &*module };
        let mut items = Vec::new();
        for exp in m.module.exports() {
            let desc = match exp.ty() {
                ExternType::Func(ft) => {
                    let params = ft
                        .params()
                        .iter()
                        .filter_map(|t| val_type_to_kind(*t).ok())
                        .collect();
                    let results = ft
                        .results()
                        .iter()
                        .filter_map(|t| val_type_to_kind(*t).ok())
                        .collect();
                    ExportDescriptorJson {
                        name: exp.name().to_owned(),
                        kind: "function".to_owned(),
                        params: Some(params),
                        results: Some(results),
                        element: None,
                        min: None,
                        max: None,
                        val_type: None,
                        mutable: None,
                    }
                }
                ExternType::Memory(mt) => ExportDescriptorJson {
                    name: exp.name().to_owned(),
                    kind: "memory".to_owned(),
                    params: None,
                    results: None,
                    element: None,
                    min: Some(mt.minimum()),
                    max: mt.maximum(),
                    val_type: None,
                    mutable: None,
                },
                ExternType::Table(tt) => ExportDescriptorJson {
                    name: exp.name().to_owned(),
                    kind: "table".to_owned(),
                    params: None,
                    results: None,
                    element: Some(ref_type_to_string(tt.element()).to_owned()),
                    min: Some(tt.minimum()),
                    max: tt.maximum(),
                    val_type: None,
                    mutable: None,
                },
                ExternType::Global(gt) => ExportDescriptorJson {
                    name: exp.name().to_owned(),
                    kind: "global".to_owned(),
                    params: None,
                    results: None,
                    element: None,
                    min: None,
                    max: None,
                    val_type: val_type_to_kind(gt.content()).ok(),
                    mutable: Some(gt.mutability() == Mutability::Var),
                },
            };
            items.push(desc);
        }
        let json = serde_json::to_string(&items).unwrap_or_else(|_| "[]".to_owned());
        into_c_string_ptr(&json)
    }));
    result.unwrap_or_else(|_| into_c_string_ptr("[]"))
}

pub unsafe fn module_custom_sections_json(
    module: *const VibeArborWasmModule,
    section_name: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if module.is_null() {
            return into_c_string_ptr("[]");
        }
        let Ok(name) = (unsafe { read_required_c_str(section_name, "section_name") }) else {
            return into_c_string_ptr("[]");
        };
        // SAFETY: Caller guarantees `module` is valid when non-null.
        let m = unsafe { &*module };
        let encoded: Vec<String> = m
            .custom_sections
            .iter()
            .filter(|(n, _)| n == name)
            .map(|(_, data)| base64_encode(data))
            .collect();
        let json = serde_json::to_string(&encoded).unwrap_or_else(|_| "[]".to_owned());
        into_c_string_ptr(&json)
    }));
    result.unwrap_or_else(|_| into_c_string_ptr("[]"))
}

pub unsafe fn instantiate(
    store: *mut VibeArborWasmStore,
    module: *const VibeArborWasmModule,
    imports_manifest_json: *const c_char,
    host_call_cb: VibeArborWasmHostCallFn,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: *mut c_void,
    out_exports_json: *mut *mut c_char,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() || module.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store or module pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees pointers are valid.
        let store_ref = unsafe { &*store };
        let module_ref = unsafe { &*module };

        let manifest_str =
            match unsafe { read_optional_c_str(imports_manifest_json, "imports_manifest_json") } {
                Ok(s) => s,
                Err(err) => {
                    unsafe { write_out_error(out_error_utf8, &err) };
                    return VIBEARBOR_WASM_ERR_LINK;
                }
            };

        let bindings: Vec<ImportBindingInput> = match manifest_str
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(s) => match serde_json::from_str(s) {
                Ok(b) => b,
                Err(err) => {
                    unsafe {
                        write_out_error(out_error_utf8, &format!("invalid imports_manifest_json: {err}"))
                    };
                    return VIBEARBOR_WASM_ERR_LINK;
                }
            },
            None => Vec::new(),
        };

        // Pre-index module function import signatures for host closures.
        let mut func_import_types: HashMap<(String, String), FuncType> = HashMap::new();
        for imp in module_ref.module.imports() {
            if let ExternType::Func(ft) = imp.ty() {
                func_import_types.insert(
                    (imp.module().to_owned(), imp.name().to_owned()),
                    ft.clone(),
                );
            }
        }

        let exec_res = store_ref.with_active_ctx(|mut ctx| {
            let mut linker: Linker<HostState> = Linker::new(&store_ref.engine);
            let is_top_level = store_ref.ctx_stack.borrow().is_empty() && store_ref.call_depth.get() == 0;
            if is_top_level && store_ref.options.fuel_per_call > 0 {
                let _ = ctx.set_fuel(store_ref.options.fuel_per_call);
            }

            let store_ptr = StorePtr(store as *const VibeArborWasmStore);
            let cb_info = host_call_cb.map(|cb| HostCallbackCtx {
                cb,
                ctx: cb_ctx,
                free_cb,
            });

            for binding in bindings {
                match binding.kind.as_str() {
                    "function" => {
                        if let Some(func_id) = binding.func_id {
                            let func = ctx.data().funcs.get(&func_id).copied().ok_or_else(|| {
                                (
                                    VIBEARBOR_WASM_ERR_LINK,
                                    format!("unknown funcref id {func_id} in imports"),
                                )
                            })?;
                            linker
                                .define(&binding.module, &binding.name, func)
                                .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_LINK))?;
                        } else if let Some(import_id) = binding.import_id {
                            let Some(cb_ctx_info) = cb_info else {
                                return Err((
                                    VIBEARBOR_WASM_ERR_LINK,
                                    format!(
                                        "host callback missing for imported function ({}, {})",
                                        binding.module, binding.name
                                    ),
                                ));
                            };
                            let func_ty = func_import_types
                                .get(&(binding.module.clone(), binding.name.clone()))
                                .cloned()
                                .unwrap_or_else(|| FuncType::new([], []));

                            linker
                                .func_new(
                                    &binding.module,
                                    &binding.name,
                                    func_ty,
                                    move |mut caller: Caller<'_, HostState>,
                                          params: &[Val],
                                          results: &mut [Val]|
                                          -> Result<(), Error> {
                                        let store_ptr_val = store_ptr;
                                        // SAFETY: `owner_thread` was verified and `store` outlives this call.
                                        let owner = unsafe { &*store_ptr_val.0 };
                                        let _depth_guard = DepthGuard::enter(owner)
                                            .map_err(Error::host)?;

                                        let mut caller_ctx = caller.as_context_mut();
                                        let mut c_args = Vec::with_capacity(params.len());
                                        for p in params {
                                            let c_val = wasm_val_to_c(caller_ctx.as_context_mut(), p)
                                                .map_err(|(_, msg)| {
                                                    Error::host(WasmHostError::Type(msg))
                                                })?;
                                            c_args.push(c_val);
                                        }
                                        let mut c_results =
                                            vec![VibeArborWasmVal::default(); results.len()];

                                        let mut err_ptr: *mut c_char = ptr::null_mut();
                                        let cb_holder = cb_ctx_info;
                                        let rc = {
                                            let _active_guard =
                                                ActiveCtxGuard::push(owner, &mut caller_ctx);
                                            // SAFETY: Callback contract provided by caller of `instantiate`.
                                            unsafe {
                                                (cb_holder.cb)(
                                                    cb_holder.ctx,
                                                    import_id,
                                                    if c_args.is_empty() {
                                                        ptr::null()
                                                    } else {
                                                        c_args.as_ptr()
                                                    },
                                                    c_args.len(),
                                                    if c_results.is_empty() {
                                                        ptr::null_mut()
                                                    } else {
                                                        c_results.as_mut_ptr()
                                                    },
                                                    c_results.len(),
                                                    &mut err_ptr,
                                                )
                                            }
                                        };

                                        let host_err_msg = if !err_ptr.is_null() {
                                            let msg = unsafe { CStr::from_ptr(err_ptr) }
                                                .to_string_lossy()
                                                .into_owned();
                                            if let Some(free_fn) = cb_holder.free_cb {
                                                unsafe { free_fn(err_ptr.cast()) };
                                            }
                                            msg
                                        } else {
                                            String::new()
                                        };

                                        if rc != VIBEARBOR_WASM_OK {
                                            let err = match rc {
                                                VIBEARBOR_WASM_ERR_JS_EXCEPTION => {
                                                    WasmHostError::JsException(if host_err_msg.is_empty() {
                                                        "JavaScript exception in WebAssembly import".to_owned()
                                                    } else {
                                                        host_err_msg
                                                    })
                                                }
                                                VIBEARBOR_WASM_ERR_RANGE => WasmHostError::Range(host_err_msg),
                                                VIBEARBOR_WASM_ERR_TYPE => WasmHostError::Type(host_err_msg),
                                                _ => WasmHostError::Runtime(if host_err_msg.is_empty() {
                                                    format!("WebAssembly host import failed with code {rc}")
                                                } else {
                                                    host_err_msg
                                                }),
                                            };
                                            return Err(Error::host(err));
                                        }

                                        for (slot, c_res) in results.iter_mut().zip(c_results.into_iter()) {
                                            let expected_ty = slot.ty();
                                            let wasm_val = c_val_to_wasm(
                                                caller_ctx.as_context_mut(),
                                                c_res,
                                                Some(expected_ty),
                                            )
                                            .map_err(|(_, msg)| {
                                                Error::host(WasmHostError::Type(msg))
                                            })?;
                                            *slot = wasm_val;
                                        }
                                        Ok(())
                                    },
                                )
                                .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_LINK))?;
                        }
                    }
                    "memory" => {
                        let mem_id = binding.mem_id.ok_or_else(|| {
                            (
                                VIBEARBOR_WASM_ERR_LINK,
                                format!("missing memId for memory import ({}, {})", binding.module, binding.name),
                            )
                        })?;
                        let mem = ctx
                            .data()
                            .memories
                            .get(&mem_id)
                            .map(|t| t.memory)
                            .ok_or_else(|| {
                                (
                                    VIBEARBOR_WASM_ERR_LINK,
                                    format!("unknown WebAssembly memory id {mem_id}"),
                                )
                            })?;
                        linker
                            .define(&binding.module, &binding.name, mem)
                            .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_LINK))?;
                    }
                    "table" => {
                        let table_id = binding.table_id.ok_or_else(|| {
                            (
                                VIBEARBOR_WASM_ERR_LINK,
                                format!("missing tableId for table import ({}, {})", binding.module, binding.name),
                            )
                        })?;
                        let table = ctx.data().tables.get(&table_id).copied().ok_or_else(|| {
                            (
                                VIBEARBOR_WASM_ERR_LINK,
                                format!("unknown WebAssembly table id {table_id}"),
                            )
                        })?;
                        linker
                            .define(&binding.module, &binding.name, table)
                            .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_LINK))?;
                    }
                    "global" => {
                        let global_id = binding.global_id.ok_or_else(|| {
                            (
                                VIBEARBOR_WASM_ERR_LINK,
                                format!("missing globalId for global import ({}, {})", binding.module, binding.name),
                            )
                        })?;
                        let global = ctx.data().globals.get(&global_id).copied().ok_or_else(|| {
                            (
                                VIBEARBOR_WASM_ERR_LINK,
                                format!("unknown WebAssembly global id {global_id}"),
                            )
                        })?;
                        linker
                            .define(&binding.module, &binding.name, global)
                            .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_LINK))?;
                    }
                    other => {
                        return Err((
                            VIBEARBOR_WASM_ERR_LINK,
                            format!("unsupported import kind '{other}'"),
                        ));
                    }
                }
            }

            let instance = linker
                .instantiate_and_start(&mut ctx, &module_ref.module)
                .map_err(|e| map_wasmi_error(&e, VIBEARBOR_WASM_ERR_LINK))?;

            let raw_exports: Vec<(String, Extern)> = instance
                .exports(&ctx)
                .map(|exp| (exp.name().to_owned(), exp.into_extern()))
                .collect();

            let mut out_exports = Vec::with_capacity(raw_exports.len());
            for (name, ext) in raw_exports {
                match ext {
                    Extern::Func(func) => {
                        let ft = func.ty(&ctx);
                        let params = ft
                            .params()
                            .iter()
                            .map(|t| val_type_to_kind(*t))
                            .collect::<Result<Vec<_>, _>>()
                            .map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
                        let results = ft
                            .results()
                            .iter()
                            .map(|t| val_type_to_kind(*t))
                            .collect::<Result<Vec<_>, _>>()
                            .map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
                        let id = ctx.data_mut().register_func(func);
                        out_exports.push(InstantiatedExportJson {
                            name,
                            kind: "function".to_owned(),
                            id,
                            params: Some(params),
                            results: Some(results),
                            element: None,
                            val_type: None,
                            mutable: None,
                        });
                    }
                    Extern::Memory(mem) => {
                        let byte_len = mem.data_size(&ctx);
                        let id = ctx.data_mut().register_memory(mem, byte_len);
                        out_exports.push(InstantiatedExportJson {
                            name,
                            kind: "memory".to_owned(),
                            id,
                            params: None,
                            results: None,
                            element: None,
                            val_type: None,
                            mutable: None,
                        });
                    }
                    Extern::Table(table) => {
                        let tt = table.ty(&ctx);
                        let id = ctx.data_mut().register_table(table);
                        out_exports.push(InstantiatedExportJson {
                            name,
                            kind: "table".to_owned(),
                            id,
                            params: None,
                            results: None,
                            element: Some(ref_type_to_string(tt.element()).to_owned()),
                            val_type: None,
                            mutable: None,
                        });
                    }
                    Extern::Global(global) => {
                        let gt = global.ty(&ctx);
                        let val_type = val_type_to_kind(gt.content())
                            .map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
                        let id = ctx.data_mut().register_global(global);
                        out_exports.push(InstantiatedExportJson {
                            name,
                            kind: "global".to_owned(),
                            id,
                            params: None,
                            results: None,
                            element: None,
                            val_type: Some(val_type),
                            mutable: Some(gt.mutability() == Mutability::Var),
                        });
                    }
                }
            }

            serde_json::to_string(&out_exports).map_err(|e| {
                (
                    VIBEARBOR_WASM_ERR_RUNTIME,
                    format!("failed to serialize exports JSON: {e}"),
                )
            })
        });

        match exec_res {
            Ok(exports_json) => {
                if !out_exports_json.is_null() {
                    // SAFETY: Caller guarantees `out_exports_json` is writable when non-null.
                    unsafe {
                        *out_exports_json = into_c_string_ptr(&exports_json);
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe {
            write_out_error(
                out_error_utf8,
                "vibearbor-wasm: internal panic in instantiate",
            )
        };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn func_call(
    store: *mut VibeArborWasmStore,
    func_id: u64,
    args: *const VibeArborWasmVal,
    args_len: usize,
    out_results: *mut VibeArborWasmVal,
    results_cap: usize,
    out_results_len: *mut usize,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };

        let arg_slice = if args_len == 0 {
            &[]
        } else if args.is_null() {
            unsafe { write_out_error(out_error_utf8, "null args pointer with non-zero args_len") };
            return VIBEARBOR_WASM_ERR_TYPE;
        } else {
            // SAFETY: Caller guarantees `args[0..args_len]` is readable.
            unsafe { std::slice::from_raw_parts(args, args_len) }
        };

        let exec_res = store_ref.with_active_ctx(|mut ctx| {
            let is_top_level = store_ref.ctx_stack.borrow().is_empty() && store_ref.call_depth.get() == 0;
            if is_top_level && store_ref.options.fuel_per_call > 0 {
                let _ = ctx.set_fuel(store_ref.options.fuel_per_call);
            }

            let func = ctx.data().funcs.get(&func_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly function id {func_id}"),
                )
            })?;
            let ty = func.ty(&ctx);
            let param_tys = ty.params();
            let result_tys = ty.results();

            if results_cap < result_tys.len() {
                return Err((
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!(
                        "result buffer capacity ({results_cap}) smaller than function result count ({})",
                        result_tys.len()
                    ),
                ));
            }

            // WebAssembly JS API pads missing args with default (0/null) and ignores extra args.
            let mut wasm_args = Vec::with_capacity(param_tys.len());
            for (idx, param_ty) in param_tys.iter().enumerate() {
                if let Some(&c_arg) = arg_slice.get(idx) {
                    wasm_args.push(c_val_to_wasm(ctx.as_context_mut(), c_arg, Some(*param_ty))?);
                } else {
                    wasm_args.push(Val::default_for_ty(*param_ty));
                }
            }

            let mut wasm_results: Vec<Val> = result_tys
                .iter()
                .copied()
                .map(Val::default_for_ty)
                .collect();

            func.call(&mut ctx, &wasm_args, &mut wasm_results)
                .map_err(|e| map_wasmi_error(&e, VIBEARBOR_WASM_ERR_RUNTIME))?;

            let mut c_results = Vec::with_capacity(wasm_results.len());
            for r in &wasm_results {
                c_results.push(wasm_val_to_c(ctx.as_context_mut(), r)?);
            }
            Ok(c_results)
        });

        match exec_res {
            Ok(c_results) => {
                if !out_results_len.is_null() {
                    // SAFETY: Caller guarantees `out_results_len` is writable when non-null.
                    unsafe {
                        *out_results_len = c_results.len();
                    }
                }
                if !c_results.is_empty() {
                    if out_results.is_null() {
                        unsafe {
                            write_out_error(out_error_utf8, "null out_results buffer");
                        }
                        return VIBEARBOR_WASM_ERR_RANGE;
                    }
                    // SAFETY: Caller guarantees `out_results[0..results_cap]` is writable and `results_cap >= c_results.len()`.
                    let out_slice = unsafe { std::slice::from_raw_parts_mut(out_results, c_results.len()) };
                    out_slice.copy_from_slice(&c_results);
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe { write_out_error(out_error_utf8, "vibearbor-wasm: internal panic in func_call") };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn func_type_json(store: *mut VibeArborWasmStore, func_id: u64) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|ctx| {
            let func = ctx.data().funcs.get(&func_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly function id {func_id}"),
                )
            })?;
            let ft = func.ty(&ctx);
            let params = ft
                .params()
                .iter()
                .map(|t| val_type_to_kind(*t))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
            let results = ft
                .results()
                .iter()
                .map(|t| val_type_to_kind(*t))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| (VIBEARBOR_WASM_ERR_TYPE, e))?;
            serde_json::to_string(&FuncTypeJson { params, results }).map_err(|e| {
                (
                    VIBEARBOR_WASM_ERR_RUNTIME,
                    format!("failed to serialize func type JSON: {e}"),
                )
            })
        });
        match res {
            Ok(json) => into_c_string_ptr(&json),
            Err(_) => ptr::null_mut(),
        }
    }));
    result.unwrap_or(ptr::null_mut())
}

pub unsafe fn memory_new(
    store: *mut VibeArborWasmStore,
    initial_pages: u32,
    max_pages: i64,
    shared: u8,
    out_mem_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        if shared != 0 {
            unsafe {
                write_out_error(out_error_utf8, "Shared WebAssembly.Memory is not supported");
            }
            return VIBEARBOR_WASM_ERR_TYPE;
        }
        let max_opt: Option<u64> = if max_pages < 0 {
            None
        } else if max_pages > i64::from(u32::MAX) {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!("maximum memory pages ({max_pages}) out of uint32 range"),
                );
            }
            return VIBEARBOR_WASM_ERR_RANGE;
        } else {
            let max_u32 = max_pages as u32;
            if initial_pages > max_u32 {
                unsafe {
                    write_out_error(
                        out_error_utf8,
                        &format!("initial memory pages ({initial_pages}) exceeds maximum ({max_u32})"),
                    );
                }
                return VIBEARBOR_WASM_ERR_RANGE;
            }
            Some(u64::from(max_u32))
        };

        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        if initial_pages > store_ref.options.max_memory_pages {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!(
                        "initial memory pages ({initial_pages}) exceeds store limit ({})",
                        store_ref.options.max_memory_pages
                    ),
                );
            }
            return VIBEARBOR_WASM_ERR_RANGE;
        }

        let mut mem_builder = MemoryType::builder();
        mem_builder.min(u64::from(initial_pages)).max(max_opt);
        let mem_ty = match mem_builder.build() {
            Ok(ty) => ty,
            Err(err) => {
                unsafe { write_out_error(out_error_utf8, &err.to_string()) };
                return VIBEARBOR_WASM_ERR_RANGE;
            }
        };

        let res = store_ref.with_active_ctx(|mut ctx| {
            let mem = Memory::new(&mut ctx, mem_ty)
                .map_err(|e| map_wasmi_error(&e, VIBEARBOR_WASM_ERR_RANGE))?;
            let byte_len = mem.data_size(&ctx);
            let id = ctx.data_mut().register_memory(mem, byte_len);
            Ok(id)
        });

        match res {
            Ok(id) => {
                if !out_mem_id.is_null() {
                    // SAFETY: Caller guarantees `out_mem_id` is writable.
                    unsafe {
                        *out_mem_id = id;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe { write_out_error(out_error_utf8, "vibearbor-wasm: internal panic in memory_new") };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn memory_view(
    store: *mut VibeArborWasmStore,
    mem_id: u64,
    out_view: *mut VibeArborWasmMemoryView,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() || out_view.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store or out_view pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|ctx| build_memory_view(ctx, mem_id));
        match res {
            Ok(view) => {
                // SAFETY: Caller guarantees `out_view` is writable.
                unsafe {
                    *out_view = view;
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe {
            write_out_error(
                out_error_utf8,
                "vibearbor-wasm: internal panic in memory_view",
            )
        };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn memory_grow(
    store: *mut VibeArborWasmStore,
    mem_id: u64,
    delta_pages: u32,
    out_prev_pages: *mut i32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let mem = ctx
                .data()
                .memories
                .get(&mem_id)
                .map(|t| t.memory)
                .ok_or_else(|| {
                    (
                        VIBEARBOR_WASM_ERR_RANGE,
                        format!("unknown WebAssembly memory id {mem_id}"),
                    )
                })?;
            let prev = mem
                .grow(&mut ctx, u64::from(delta_pages))
                .map_err(|_| (VIBEARBOR_WASM_ERR_RANGE, "Cannot grow WebAssembly memory".to_owned()))?;
            let _ = build_memory_view(ctx, mem_id)?;
            Ok(i32::try_from(prev).unwrap_or(-1))
        });

        match res {
            Ok(prev) => {
                if !out_prev_pages.is_null() {
                    // SAFETY: Caller guarantees `out_prev_pages` is writable.
                    unsafe {
                        *out_prev_pages = prev;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe {
            write_out_error(
                out_error_utf8,
                "vibearbor-wasm: internal panic in memory_grow",
            )
        };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn table_new(
    store: *mut VibeArborWasmStore,
    elem_kind: i32,
    initial_len: u32,
    max_len: i64,
    init_val: VibeArborWasmVal,
    out_table_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        let ref_ty = match kind_to_ref_type(elem_kind) {
            Ok(t) => t,
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                return code;
            }
        };
        let max_opt: Option<u32> = if max_len < 0 {
            None
        } else if max_len > i64::from(u32::MAX) {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!("maximum table length ({max_len}) out of uint32 range"),
                );
            }
            return VIBEARBOR_WASM_ERR_RANGE;
        } else {
            let max_u32 = max_len as u32;
            if initial_len > max_u32 {
                unsafe {
                    write_out_error(
                        out_error_utf8,
                        &format!("initial table size ({initial_len}) exceeds maximum ({max_u32})"),
                    );
                }
                return VIBEARBOR_WASM_ERR_RANGE;
            }
            Some(max_u32)
        };

        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        if initial_len > store_ref.options.max_table_elements {
            unsafe {
                write_out_error(
                    out_error_utf8,
                    &format!(
                        "initial table size ({initial_len}) exceeds store limit ({})",
                        store_ref.options.max_table_elements
                    ),
                );
            }
            return VIBEARBOR_WASM_ERR_RANGE;
        }

        let table_ty = TableType::new(ref_ty, initial_len, max_opt);
        let res = store_ref.with_active_ctx(|mut ctx| {
            let init_ref = c_val_to_ref(ctx.as_context_mut(), init_val, ref_ty)?;
            let table = Table::new(&mut ctx, table_ty, init_ref)
                .map_err(|e| map_wasmi_error(&e, VIBEARBOR_WASM_ERR_RANGE))?;
            Ok(ctx.data_mut().register_table(table))
        });

        match res {
            Ok(id) => {
                if !out_table_id.is_null() {
                    // SAFETY: Caller guarantees `out_table_id` is writable.
                    unsafe {
                        *out_table_id = id;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        unsafe { write_out_error(out_error_utf8, "vibearbor-wasm: internal panic in table_new") };
        VIBEARBOR_WASM_ERR_PANIC
    })
}

pub unsafe fn table_size(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    out_size: *mut u32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|ctx| {
            let table = ctx.data().tables.get(&table_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly table id {table_id}"),
                )
            })?;
            Ok(u32::try_from(table.size(&ctx)).unwrap_or(u32::MAX))
        });
        match res {
            Ok(sz) => {
                if !out_size.is_null() {
                    // SAFETY: Caller guarantees `out_size` is writable.
                    unsafe {
                        *out_size = sz;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn table_get(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    index: u32,
    out_val: *mut VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() || out_val.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store or out_val pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|ctx| {
            let table = ctx.data().tables.get(&table_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly table id {table_id}"),
                )
            })?;
            let r = table.get(&ctx, u64::from(index)).ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("table index {index} out of bounds"),
                )
            })?;
            Ok(ref_to_c(ctx, &r))
        });
        match res {
            Ok(v) => {
                // SAFETY: Caller guarantees `out_val` is writable.
                unsafe {
                    *out_val = v;
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn table_set(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    index: u32,
    val: VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let table = ctx.data().tables.get(&table_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly table id {table_id}"),
                )
            })?;
            let elem_ty = table.ty(&ctx).element();
            let r = c_val_to_ref(ctx.as_context_mut(), val, elem_ty)?;
            table
                .set(&mut ctx, u64::from(index), r)
                .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_RANGE))
        });
        match res {
            Ok(()) => VIBEARBOR_WASM_OK,
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn table_grow(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    delta: u32,
    init_val: VibeArborWasmVal,
    out_prev_size: *mut i32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let table = ctx.data().tables.get(&table_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly table id {table_id}"),
                )
            })?;
            let elem_ty = table.ty(&ctx).element();
            let init_ref = c_val_to_ref(ctx.as_context_mut(), init_val, elem_ty)?;
            let prev = table
                .grow(&mut ctx, u64::from(delta), init_ref)
                .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_RANGE))?;
            Ok(i32::try_from(prev).unwrap_or(-1))
        });
        match res {
            Ok(prev) => {
                if !out_prev_size.is_null() {
                    // SAFETY: Caller guarantees `out_prev_size` is writable.
                    unsafe {
                        *out_prev_size = prev;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn global_new(
    store: *mut VibeArborWasmStore,
    init_val: VibeArborWasmVal,
    is_mutable: u8,
    out_global_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let mutability = if is_mutable != 0 {
            Mutability::Var
        } else {
            Mutability::Const
        };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let wasm_val = c_val_to_wasm(ctx.as_context_mut(), init_val, None)?;
            let global = Global::new(&mut ctx, wasm_val, mutability);
            Ok(ctx.data_mut().register_global(global))
        });
        match res {
            Ok(id) => {
                if !out_global_id.is_null() {
                    // SAFETY: Caller guarantees `out_global_id` is writable.
                    unsafe {
                        *out_global_id = id;
                    }
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn global_get(
    store: *mut VibeArborWasmStore,
    global_id: u64,
    out_val: *mut VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() || out_val.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store or out_val pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let global = ctx.data().globals.get(&global_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly global id {global_id}"),
                )
            })?;
            let val = global.get(&ctx);
            wasm_val_to_c(ctx.as_context_mut(), &val)
        });
        match res {
            Ok(v) => {
                // SAFETY: Caller guarantees `out_val` is writable.
                unsafe {
                    *out_val = v;
                }
                VIBEARBOR_WASM_OK
            }
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn global_set(
    store: *mut VibeArborWasmStore,
    global_id: u64,
    val: VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            unsafe { write_out_error(out_error_utf8, "null store pointer") };
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        let res = store_ref.with_active_ctx(|mut ctx| {
            let global = ctx.data().globals.get(&global_id).copied().ok_or_else(|| {
                (
                    VIBEARBOR_WASM_ERR_RANGE,
                    format!("unknown WebAssembly global id {global_id}"),
                )
            })?;
            let gt: GlobalType = global.ty(&ctx);
            if gt.mutability() != Mutability::Var {
                return Err((
                    VIBEARBOR_WASM_ERR_TYPE,
                    "Cannot assign to immutable WebAssembly.Global".to_owned(),
                ));
            }
            let wasm_val = c_val_to_wasm(ctx.as_context_mut(), val, Some(gt.content()))?;
            global
                .set(&mut ctx, wasm_val)
                .map_err(|e| map_wasmi_error(&e.into(), VIBEARBOR_WASM_ERR_TYPE))
        });
        match res {
            Ok(()) => VIBEARBOR_WASM_OK,
            Err((code, msg)) => {
                unsafe { write_out_error(out_error_utf8, &msg) };
                code
            }
        }
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

pub unsafe fn store_drain_dropped_externrefs(
    store: *mut VibeArborWasmStore,
    out_ids: *mut u64,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if store.is_null() {
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        // SAFETY: Caller guarantees `store` is valid.
        let store_ref = unsafe { &*store };
        if store_ref.check_thread().is_err() {
            return VIBEARBOR_WASM_ERR_RUNTIME;
        }
        let Ok(mut list) = store_ref.dead_externrefs.lock() else {
            return VIBEARBOR_WASM_ERR_RUNTIME;
        };
        let count = list.len().min(cap);
        if out_ids.is_null() && count > 0 {
            if !out_len.is_null() {
                // SAFETY: Caller guarantees `out_len` is writable.
                unsafe {
                    *out_len = 0;
                }
            }
            return VIBEARBOR_WASM_ERR_RANGE;
        }
        if count > 0 && !out_ids.is_null() {
            // SAFETY: Caller guarantees `out_ids[0..cap]` is writable.
            let dst = unsafe { std::slice::from_raw_parts_mut(out_ids, count) };
            for (slot, id) in dst.iter_mut().zip(list.drain(..count)) {
                *slot = id;
            }
        }
        if !out_len.is_null() {
            // SAFETY: Caller guarantees `out_len` is writable.
            unsafe {
                *out_len = count;
            }
        }
        VIBEARBOR_WASM_OK
    }));
    result.unwrap_or(VIBEARBOR_WASM_ERR_PANIC)
}

// ---------------------------------------------------------------------------
// Comprehensive Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vibearbor_runtime_string_free;
    use std::ffi::CString;

    unsafe extern "C" fn free_rust_cstring(ptr: *mut c_void) {
        if !ptr.is_null() {
            unsafe {
                drop(CString::from_raw(ptr.cast()));
            }
        }
    }

    fn take_c_string(ptr: *mut c_char) -> String {
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("valid utf8")
            .to_owned();
        unsafe { vibearbor_runtime_string_free(ptr) };
        s
    }

    // Minimal pure-Rust WASM binary builder for test modules.
    struct WasmBuilder {
        bytes: Vec<u8>,
    }

    impl WasmBuilder {
        fn new() -> Self {
            Self {
                bytes: vec![0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00],
            }
        }

        fn push_leb(out: &mut Vec<u8>, mut val: u32) {
            loop {
                let mut byte = (val & 0x7f) as u8;
                val >>= 7;
                if val != 0 {
                    byte |= 0x80;
                }
                out.push(byte);
                if val == 0 {
                    break;
                }
            }
        }

        fn push_sleb_i32(out: &mut Vec<u8>, mut val: i32) {
            loop {
                let byte = (val & 0x7f) as u8;
                val >>= 7;
                let done = (val == 0 && (byte & 0x40) == 0) || (val == -1 && (byte & 0x40) != 0);
                out.push(if done { byte } else { byte | 0x80 });
                if done {
                    break;
                }
            }
        }

        fn push_str(out: &mut Vec<u8>, s: &str) {
            Self::push_leb(out, s.len() as u32);
            out.extend_from_slice(s.as_bytes());
        }

        fn section(&mut self, id: u8, payload: &[u8]) {
            self.bytes.push(id);
            Self::push_leb(&mut self.bytes, payload.len() as u32);
            self.bytes.extend_from_slice(payload);
        }

        fn custom_section(&mut self, name: &str, data: &[u8]) {
            let mut payload = Vec::new();
            Self::push_str(&mut payload, name);
            payload.extend_from_slice(data);
            self.section(0, &payload);
        }

        fn finish(self) -> Vec<u8> {
            self.bytes
        }
    }

    fn simple_add_wasm() -> Vec<u8> {
        let mut w = WasmBuilder::new();
        // Type 1: (i32, i32) -> i32
        w.section(1, &[1, 0x60, 2, 0x7f, 0x7f, 1, 0x7f]);
        // Function 3: [type 0]
        w.section(3, &[1, 0]);
        // Export 7: "add" func 0
        let mut exp = vec![1];
        WasmBuilder::push_str(&mut exp, "add");
        exp.push(0x00);
        exp.push(0);
        w.section(7, &exp);
        // Code 10: local.get 0, local.get 1, i32.add, end
        let body = [0u8, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b];
        let mut code = vec![1];
        WasmBuilder::push_leb(&mut code, body.len() as u32);
        code.extend_from_slice(&body);
        w.section(10, &code);
        w.finish()
    }

    #[test]
    fn test_1_validate_valid_invalid_truncated_and_oversized() {
        let valid = simple_add_wasm();
        let mut err_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe { validate(valid.as_ptr(), valid.len(), &mut err_ptr) },
            VIBEARBOR_WASM_OK
        );
        assert!(err_ptr.is_null());

        let invalid = b"\0asm\x01\x00\x00\x00\x01\x05\x01\x60\x00\x00\xff";
        assert_ne!(
            unsafe { validate(invalid.as_ptr(), invalid.len(), &mut err_ptr) },
            VIBEARBOR_WASM_OK
        );
        assert!(!err_ptr.is_null());
        let _ = take_c_string(err_ptr);

        let truncated = b"\0asm\x01\x00";
        err_ptr = ptr::null_mut();
        assert_ne!(
            unsafe { validate(truncated.as_ptr(), truncated.len(), &mut err_ptr) },
            VIBEARBOR_WASM_OK
        );
        let _ = take_c_string(err_ptr);

        // Bad type: function body returns i64 when signature returns i32
        let mut bad = WasmBuilder::new();
        bad.section(1, &[1, 0x60, 0, 1, 0x7f]);
        bad.section(3, &[1, 0]);
        bad.section(10, &[1, 4, 0, 0x42, 0x01, 0x0b]);
        let bad_bytes = bad.finish();
        err_ptr = ptr::null_mut();
        assert_ne!(
            unsafe { validate(bad_bytes.as_ptr(), bad_bytes.len(), &mut err_ptr) },
            VIBEARBOR_WASM_OK
        );
        let _ = take_c_string(err_ptr);
    }

    #[test]
    fn test_2_compile_imports_exports_and_custom_sections() {
        let mut w = WasmBuilder::new();
        // Type 0: (i32) -> i32
        w.section(1, &[1, 0x60, 1, 0x7f, 1, 0x7f]);
        // Import: "env"."log" func 0
        let mut imp = vec![1];
        WasmBuilder::push_str(&mut imp, "env");
        WasmBuilder::push_str(&mut imp, "log");
        imp.push(0x00);
        imp.push(0);
        w.section(2, &imp);
        // Func 1: type 0
        w.section(3, &[1, 0]);
        // Export: "run" func 1
        let mut exp = vec![1];
        WasmBuilder::push_str(&mut exp, "run");
        exp.push(0x00);
        exp.push(1);
        w.section(7, &exp);
        // Code: local.get 0, call 0, end
        let body = [0u8, 0x20, 0x00, 0x10, 0x00, 0x0b];
        let mut code = vec![1];
        WasmBuilder::push_leb(&mut code, body.len() as u32);
        code.extend_from_slice(&body);
        w.section(10, &code);
        w.custom_section("producers", b"vibearbor-test");
        w.custom_section("producers", b"second");
        let bytes = w.finish();

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        assert!(!store.is_null());

        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        assert!(!module.is_null());

        let imps: serde_json::Value =
            serde_json::from_str(&take_c_string(unsafe { module_imports_json(module) })).unwrap();
        assert_eq!(imps.as_array().unwrap().len(), 1);
        assert_eq!(imps[0]["module"], "env");
        assert_eq!(imps[0]["name"], "log");
        assert_eq!(imps[0]["kind"], "function");

        let exps: serde_json::Value =
            serde_json::from_str(&take_c_string(unsafe { module_exports_json(module) })).unwrap();
        assert_eq!(exps.as_array().unwrap().len(), 1);
        assert_eq!(exps[0]["name"], "run");
        assert_eq!(exps[0]["kind"], "function");

        let sec_name = CString::new("producers").unwrap();
        let secs: serde_json::Value = serde_json::from_str(&take_c_string(unsafe {
            module_custom_sections_json(module, sec_name.as_ptr())
        }))
        .unwrap();
        assert_eq!(secs.as_array().unwrap().len(), 2);
        assert_eq!(secs[0], base64_encode(b"vibearbor-test"));
        assert_eq!(secs[1], base64_encode(b"second"));

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_3_mvp_arithmetic_mutable_global_and_start_function() {
        let mut w = WasmBuilder::new();
        // Type 0: () -> ()
        // Type 1: (i64, i64) -> i64
        // Type 2: (f32, f32) -> f32
        // Type 3: (f64, f64) -> f64
        // Type 4: () -> i32
        w.section(
            1,
            &[
                5, 0x60, 0, 0, 0x60, 2, 0x7e, 0x7e, 1, 0x7e, 0x60, 2, 0x7d, 0x7d, 1, 0x7d, 0x60, 2,
                0x7c, 0x7c, 1, 0x7c, 0x60, 0, 1, 0x7f,
            ],
        );
        // Functions: start(0), add64(1), addf32(2), addf64(3), getg(4)
        w.section(3, &[5, 0, 1, 2, 3, 4]);
        // Global 0: mut i32 = 10
        w.section(6, &[1, 0x7f, 1, 0x41, 10, 0x0b]);
        // Exports: add64, addf32, addf64, getg, g
        let mut exp = vec![5];
        for (name, kind, idx) in [
            ("add64", 0u8, 1u8),
            ("addf32", 0, 2),
            ("addf64", 0, 3),
            ("getg", 0, 4),
            ("g", 3, 0),
        ] {
            WasmBuilder::push_str(&mut exp, name);
            exp.push(kind);
            exp.push(idx);
        }
        w.section(7, &exp);
        // Start section 8: func 0
        w.section(8, &[0]);
        // Code:
        // f0: i32.const 42, global.set 0, end
        let b0 = [0u8, 0x41, 42, 0x24, 0x00, 0x0b];
        // f1: local.get 0, local.get 1, i64.add, end
        let b1 = [0u8, 0x20, 0x00, 0x20, 0x01, 0x7c, 0x0b];
        // f2: f32.add
        let b2 = [0u8, 0x20, 0x00, 0x20, 0x01, 0x92, 0x0b];
        // f3: f64.add
        let b3 = [0u8, 0x20, 0x00, 0x20, 0x01, 0xa0, 0x0b];
        // f4: global.get 0
        let b4 = [0u8, 0x23, 0x00, 0x0b];
        let mut code = vec![5];
        for b in [&b0[..], &b1, &b2, &b3, &b4] {
            WasmBuilder::push_leb(&mut code, b.len() as u32);
            code.extend_from_slice(b);
        }
        w.section(10, &code);
        let bytes = w.finish();

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    module,
                    ptr::null(),
                    None,
                    None,
                    ptr::null_mut(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let find_id = |name: &str| -> u64 {
            exps.as_array()
                .unwrap()
                .iter()
                .find(|e| e["name"] == name)
                .unwrap()["id"]
                .as_u64()
                .unwrap()
        };

        // Start function set g = 42
        let mut res = VibeArborWasmVal::default();
        let mut res_len = 0usize;
        assert_eq!(
            unsafe {
                func_call(
                    store,
                    find_id("getg"),
                    ptr::null(),
                    0,
                    &mut res,
                    1,
                    &mut res_len,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res_len, 1);
        assert_eq!(res.i32_val, 42);

        // Mutate global from host & verify
        let new_g = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I32,
            i32_val: 99,
            ..Default::default()
        };
        assert_eq!(
            unsafe { global_set(store, find_id("g"), new_g, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(
            unsafe { global_get(store, find_id("g"), &mut res, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, 99);

        // i64 arithmetic across > 2^53 precision
        let a64 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I64,
            i64_val: 9_007_199_254_740_993,
            ..Default::default()
        };
        let b64 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I64,
            i64_val: 4,
            ..Default::default()
        };
        assert_eq!(
            unsafe {
                func_call(
                    store,
                    find_id("add64"),
                    [a64, b64].as_ptr(),
                    2,
                    &mut res,
                    1,
                    &mut res_len,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i64_val, 9_007_199_254_740_997);

        // f32 & f64
        let af32 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F32,
            f32_val: 1.5,
            ..Default::default()
        };
        let bf32 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F32,
            f32_val: 2.25,
            ..Default::default()
        };
        assert_eq!(
            unsafe {
                func_call(
                    store,
                    find_id("addf32"),
                    [af32, bf32].as_ptr(),
                    2,
                    &mut res,
                    1,
                    &mut res_len,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        assert!((res.f32_val - 3.75).abs() < 1e-6);

        let af64 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F64,
            f64_val: 10.25,
            ..Default::default()
        };
        let bf64 = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_F64,
            f64_val: 0.5,
            ..Default::default()
        };
        assert_eq!(
            unsafe {
                func_call(
                    store,
                    find_id("addf64"),
                    [af64, bf64].as_ptr(),
                    2,
                    &mut res,
                    1,
                    &mut res_len,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        assert!((res.f64_val - 10.75).abs() < 1e-12);

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_4_multivalue_three_returns() {
        let mut w = WasmBuilder::new();
        // Type 0: (i32) -> (i32, i32, i32)
        w.section(1, &[1, 0x60, 1, 0x7f, 3, 0x7f, 0x7f, 0x7f]);
        w.section(3, &[1, 0]);
        let mut exp = vec![1];
        WasmBuilder::push_str(&mut exp, "triple");
        exp.push(0x00);
        exp.push(0);
        w.section(7, &exp);
        let body = [0u8, 0x20, 0x00, 0x20, 0x00, 0x41, 1, 0x6a, 0x20, 0x00, 0x41, 2, 0x6a, 0x0b];
        let mut code = vec![1];
        WasmBuilder::push_leb(&mut code, body.len() as u32);
        code.extend_from_slice(&body);
        w.section(10, &code);
        let bytes = w.finish();

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    module,
                    ptr::null(),
                    None,
                    None,
                    ptr::null_mut(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let fid = exps[0]["id"].as_u64().unwrap();

        let arg = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_I32,
            i32_val: 10,
            ..Default::default()
        };
        let mut results = [VibeArborWasmVal::default(); 3];
        let mut out_len = 0usize;
        assert_eq!(
            unsafe {
                func_call(
                    store,
                    fid,
                    &arg,
                    1,
                    results.as_mut_ptr(),
                    3,
                    &mut out_len,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(out_len, 3);
        assert_eq!(results[0].i32_val, 10);
        assert_eq!(results[1].i32_val, 11);
        assert_eq!(results[2].i32_val, 12);

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_5_and_10_externref_table_null_vs_undefined_and_drain_on_drop() {
        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };

        let null_ref = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_EXTERNREF,
            ref_id: 0,
            ..Default::default()
        };
        let undef_ref = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_EXTERNREF,
            ref_id: 1, // non-null id >= 1 (e.g. JS undefined)
            ..Default::default()
        };
        let obj_ref = VibeArborWasmVal {
            kind: VIBEARBOR_WASM_VAL_EXTERNREF,
            ref_id: 77,
            ..Default::default()
        };

        let mut table_id = 0u64;
        assert_eq!(
            unsafe {
                table_new(
                    store,
                    VIBEARBOR_WASM_VAL_EXTERNREF,
                    2,
                    10,
                    null_ref,
                    &mut table_id,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );

        let mut sz = 0u32;
        assert_eq!(unsafe { table_size(store, table_id, &mut sz, &mut err) }, VIBEARBOR_WASM_OK);
        assert_eq!(sz, 2);

        assert_eq!(unsafe { table_set(store, table_id, 0, undef_ref, &mut err) }, VIBEARBOR_WASM_OK);
        let mut got = VibeArborWasmVal::default();
        assert_eq!(unsafe { table_get(store, table_id, 0, &mut got, &mut err) }, VIBEARBOR_WASM_OK);
        assert_eq!(got.ref_id, 1);
        assert_eq!(unsafe { table_get(store, table_id, 1, &mut got, &mut err) }, VIBEARBOR_WASM_OK);
        assert_eq!(got.ref_id, 0);

        let mut prev = 0i32;
        assert_eq!(
            unsafe { table_grow(store, table_id, 2, obj_ref, &mut prev, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(prev, 2);
        assert_eq!(unsafe { table_get(store, table_id, 3, &mut got, &mut err) }, VIBEARBOR_WASM_OK);
        assert_eq!(got.ref_id, 77);

        let mut big_table_id = 0u64;
        assert_eq!(
            unsafe {
                table_new(
                    store,
                    VIBEARBOR_WASM_VAL_EXTERNREF,
                    0,
                    2_147_483_648i64,
                    null_ref,
                    &mut big_table_id,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );

        // Verify null out_ids with pending dead externrefs returns ERR_RANGE without draining
        {
            let mut dead = unsafe { (*store).dead_externrefs.lock().unwrap() };
            dead.push(999);
        }
        let mut drained_len = 123usize;
        assert_eq!(
            unsafe { store_drain_dropped_externrefs(store, ptr::null_mut(), 8, &mut drained_len) },
            VIBEARBOR_WASM_ERR_RANGE
        );
        assert_eq!(drained_len, 0);
        let mut drained_buf = [0u64; 8];
        assert_eq!(
            unsafe { store_drain_dropped_externrefs(store, drained_buf.as_mut_ptr(), 8, &mut drained_len) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(drained_len, 1);
        assert_eq!(drained_buf[0], 999);

        // Keep dead_externrefs Arc to verify ExternRefTag drop pushes ids when store frees
        let dead_arc = unsafe { Arc::clone(&(*store).dead_externrefs) };
        unsafe { store_free(store) };
        let drained = dead_arc.lock().unwrap();
        assert!(drained.contains(&1));
        assert!(drained.contains(&77));
    }

    #[test]
    fn test_6_bulk_memory_sign_extension_and_saturating_trunc() {
        let mut w = WasmBuilder::new();
        // Type 0: () -> i32
        // Type 1: (i32) -> i32
        // Type 2: (f32) -> i32
        w.section(1, &[3, 0x60, 0, 1, 0x7f, 0x60, 1, 0x7f, 1, 0x7f, 0x60, 1, 0x7d, 1, 0x7f]);
        w.section(3, &[3, 0, 1, 2]);
        // Memory: min 1 page
        w.section(5, &[1, 0x00, 1]);
        let mut exp = vec![3];
        for (n, idx) in [("bulk", 0u8), ("sext8", 1), ("sat", 2)] {
            WasmBuilder::push_str(&mut exp, n);
            exp.push(0x00);
            exp.push(idx);
        }
        w.section(7, &exp);
        // f0: memory.fill(dst=0, val=0x2a, len=4), memory.copy(dst=16, src=0, len=4), i32.load8_u(18)
        let b0 = [
            0u8,
            0x41, 0, 0x41, 0x2a, 0x41, 4, 0xfc, 0x0b, 0x00, // memory.fill
            0x41, 16, 0x41, 0, 0x41, 4, 0xfc, 0x0a, 0x00, 0x00, // memory.copy
            0x41, 18, 0x2d, 0x00, 0x00, // i32.load8_u
            0x0b,
        ];
        // f1: local.get 0, i32.extend8_s (0xc0), end
        let b1 = [0u8, 0x20, 0x00, 0xc0, 0x0b];
        // f2: local.get 0, i32.trunc_sat_f32_s (0xfc 0x00), end
        let b2 = [0u8, 0x20, 0x00, 0xfc, 0x00, 0x0b];
        let mut code = vec![3];
        for b in [&b0[..], &b1, &b2] {
            WasmBuilder::push_leb(&mut code, b.len() as u32);
            code.extend_from_slice(b);
        }
        w.section(10, &code);
        let bytes = w.finish();

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    module,
                    ptr::null(),
                    None,
                    None,
                    ptr::null_mut(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let fid = |n: &str| exps.as_array().unwrap().iter().find(|e| e["name"] == n).unwrap()["id"].as_u64().unwrap();

        let mut res = VibeArborWasmVal::default();
        let mut res_len = 0usize;
        assert_eq!(
            unsafe { func_call(store, fid("bulk"), ptr::null(), 0, &mut res, 1, &mut res_len, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, 0x2a);

        let arg_i32 = VibeArborWasmVal { kind: VIBEARBOR_WASM_VAL_I32, i32_val: 0xff, ..Default::default() };
        assert_eq!(
            unsafe { func_call(store, fid("sext8"), &arg_i32, 1, &mut res, 1, &mut res_len, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, -1);

        let arg_nan = VibeArborWasmVal { kind: VIBEARBOR_WASM_VAL_F32, f32_val: f32::NAN, ..Default::default() };
        assert_eq!(
            unsafe { func_call(store, fid("sat"), &arg_nan, 1, &mut res, 1, &mut res_len, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, 0);

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_7_reentrancy_with_internal_memory_grow_and_generation_bump() {
        // Module:
        // import "host"."bounce" : () -> i32
        // memory 1 page (exported "memory")
        // func "alloc" : () -> i32  => grows memory by 1 page, returns old_pages * 65536
        // func "entry" : () -> i32  => writes 0x11 at addr 0, calls host.bounce() -> ptr, reads i32.load8_u at ptr
        let mut w = WasmBuilder::new();
        w.section(1, &[1, 0x60, 0, 1, 0x7f]);
        let mut imp = vec![1];
        WasmBuilder::push_str(&mut imp, "host");
        WasmBuilder::push_str(&mut imp, "bounce");
        imp.push(0x00);
        imp.push(0);
        w.section(2, &imp);
        w.section(3, &[2, 0, 0]);
        w.section(5, &[1, 0x00, 1]);
        let mut exp = vec![3];
        for (n, kind, idx) in [("memory", 2u8, 0u8), ("alloc", 0, 1), ("entry", 0, 2)] {
            WasmBuilder::push_str(&mut exp, n);
            exp.push(kind);
            exp.push(idx);
        }
        w.section(7, &exp);
        // alloc: i32.const 1, memory.grow 0, i32.const 65536, i32.mul
        let mut b_alloc = vec![0u8, 0x41, 1, 0x40, 0x00, 0x41];
        WasmBuilder::push_sleb_i32(&mut b_alloc, 65536);
        b_alloc.push(0x6c); // i32.mul
        b_alloc.push(0x0b);
        // entry: i32.const 0, i32.const 0x11, i32.store8, call 0 (bounce), i32.load8_u
        let b_entry = [
            0u8,
            0x41, 0, 0x41, 0x11, 0x3a, 0x00, 0x00, // i32.store8
            0x10, 0x00, // call bounce -> returns ptr (65536)
            0x2d, 0x00, 0x00, // i32.load8_u
            0x0b,
        ];
        let mut code = vec![2];
        for b in [&b_alloc[..], &b_entry[..]] {
            WasmBuilder::push_leb(&mut code, b.len() as u32);
            code.extend_from_slice(b);
        }
        w.section(10, &code);
        let bytes = w.finish();

        struct ReentrantCtx {
            store: *mut VibeArborWasmStore,
            mem_id: u64,
            alloc_id: u64,
            gen_before: u64,
            gen_after: u64,
        }

        unsafe extern "C" fn bounce_cb(
            cb_ctx: *mut c_void,
            _import_id: u64,
            _args: *const VibeArborWasmVal,
            _args_len: usize,
            out_results: *mut VibeArborWasmVal,
            results_cap: usize,
            out_err: *mut *mut c_char,
        ) -> i32 {
            assert_eq!(results_cap, 1);
            let ctx = unsafe { &mut *cb_ctx.cast::<ReentrantCtx>() };
            let mut view = VibeArborWasmMemoryView::default();
            assert_eq!(
                unsafe { memory_view(ctx.store, ctx.mem_id, &mut view, out_err) },
                VIBEARBOR_WASM_OK
            );
            ctx.gen_before = view.generation;
            // Verify entry() wrote 0x11 at addr 0
            assert_eq!(unsafe { *view.data }, 0x11);

            // Re-entrant call to alloc() which executes 0x40 memory.grow!
            let mut alloc_res = VibeArborWasmVal::default();
            let mut alloc_len = 0usize;
            let rc = unsafe {
                func_call(
                    ctx.store,
                    ctx.alloc_id,
                    ptr::null(),
                    0,
                    &mut alloc_res,
                    1,
                    &mut alloc_len,
                    out_err,
                )
            };
            assert_eq!(rc, VIBEARBOR_WASM_OK);
            let ptr_offset = alloc_res.i32_val as usize;
            assert_eq!(ptr_offset, 65536);

            // Check memory_view saw the growth and bumped generation!
            assert_eq!(
                unsafe { memory_view(ctx.store, ctx.mem_id, &mut view, out_err) },
                VIBEARBOR_WASM_OK
            );
            ctx.gen_after = view.generation;
            assert!(ctx.gen_after > ctx.gen_before);
            assert_eq!(view.byte_len, 131_072);

            // Write magic byte 0x5a into newly grown page
            unsafe {
                *view.data.add(ptr_offset) = 0x5a;
                *out_results = VibeArborWasmVal {
                    kind: VIBEARBOR_WASM_VAL_I32,
                    i32_val: ptr_offset as i32,
                    ..Default::default()
                };
            }
            VIBEARBOR_WASM_OK
        }

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        let manifest = CString::new(r#"[{"module":"host","name":"bounce","kind":"function","importId":1}]"#).unwrap();
        let mut rctx = ReentrantCtx {
            store,
            mem_id: 0,
            alloc_id: 0,
            gen_before: 0,
            gen_after: 0,
        };
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    module,
                    manifest.as_ptr(),
                    Some(bounce_cb),
                    Some(free_rust_cstring),
                    (&mut rctx as *mut ReentrantCtx).cast(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let fid = |n: &str| exps.as_array().unwrap().iter().find(|e| e["name"] == n).unwrap()["id"].as_u64().unwrap();
        rctx.mem_id = fid("memory");
        rctx.alloc_id = fid("alloc");
        let entry_id = fid("entry");

        let mut res = VibeArborWasmVal::default();
        let mut res_len = 0usize;
        assert_eq!(
            unsafe { func_call(store, entry_id, ptr::null(), 0, &mut res, 1, &mut res_len, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, 0x5a);
        assert_eq!(rctx.gen_before, 0);
        assert_eq!(rctx.gen_after, 1);

        // grow(0) keeps generation unchanged
        let mut prev_pages = -1i32;
        assert_eq!(
            unsafe { memory_grow(store, rctx.mem_id, 0, &mut prev_pages, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(prev_pages, 2);
        let mut view = VibeArborWasmMemoryView::default();
        assert_eq!(
            unsafe { memory_view(store, rctx.mem_id, &mut view, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(view.generation, 1);

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_8_js_exception_tunneling_unwinds_cleanly_and_subsequent_calls_succeed() {
        let mut w = WasmBuilder::new();
        w.section(1, &[1, 0x60, 0, 1, 0x7f]);
        let mut imp = vec![1];
        WasmBuilder::push_str(&mut imp, "host");
        WasmBuilder::push_str(&mut imp, "fail");
        imp.push(0x00);
        imp.push(0);
        w.section(2, &imp);
        w.section(3, &[2, 0, 0]);
        let mut exp = vec![2];
        WasmBuilder::push_str(&mut exp, "runFail");
        exp.push(0x00);
        exp.push(1);
        WasmBuilder::push_str(&mut exp, "ok");
        exp.push(0x00);
        exp.push(2);
        w.section(7, &exp);
        let b1 = [0u8, 0x10, 0x00, 0x0b];
        let b2 = [0u8, 0x41, 7, 0x0b];
        let mut code = vec![2];
        for b in [&b1[..], &b2[..]] {
            WasmBuilder::push_leb(&mut code, b.len() as u32);
            code.extend_from_slice(b);
        }
        w.section(10, &code);
        let bytes = w.finish();

        unsafe extern "C" fn throw_cb(
            _ctx: *mut c_void,
            _import_id: u64,
            _args: *const VibeArborWasmVal,
            _args_len: usize,
            _out_results: *mut VibeArborWasmVal,
            _results_cap: usize,
            out_err: *mut *mut c_char,
        ) -> i32 {
            let msg = CString::new("custom JS boom").unwrap();
            unsafe { *out_err = msg.into_raw() };
            VIBEARBOR_WASM_ERR_JS_EXCEPTION
        }

        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(ptr::null(), &mut err) };
        let module = unsafe { module_compile(store, bytes.as_ptr(), bytes.len(), &mut err) };
        let manifest = CString::new(r#"[{"module":"host","name":"fail","kind":"function","importId":1}]"#).unwrap();
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    module,
                    manifest.as_ptr(),
                    Some(throw_cb),
                    Some(free_rust_cstring),
                    ptr::null_mut(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let fid = |n: &str| exps.as_array().unwrap().iter().find(|e| e["name"] == n).unwrap()["id"].as_u64().unwrap();

        let mut res = VibeArborWasmVal::default();
        let mut res_len = 0usize;
        let rc = unsafe {
            func_call(store, fid("runFail"), ptr::null(), 0, &mut res, 1, &mut res_len, &mut err)
        };
        assert_eq!(rc, VIBEARBOR_WASM_ERR_JS_EXCEPTION);
        assert!(take_c_string(err).contains("custom JS boom"));

        // Store & ctx_stack remain completely clean for subsequent calls!
        assert!(unsafe { (*store).ctx_stack.borrow().is_empty() });
        err = ptr::null_mut();
        assert_eq!(
            unsafe { func_call(store, fid("ok"), ptr::null(), 0, &mut res, 1, &mut res_len, &mut err) },
            VIBEARBOR_WASM_OK
        );
        assert_eq!(res.i32_val, 7);

        unsafe {
            module_free(module);
            store_free(store);
        }
    }

    #[test]
    fn test_9_limits_memory_cap_fuel_exhaustion_depth_and_wrong_thread() {
        // 1. Memory cap
        let opts = CString::new(r#"{"maxMemoryPages":2,"fuelPerCall":500,"maxHostCallDepth":3}"#).unwrap();
        let mut err: *mut c_char = ptr::null_mut();
        let store = unsafe { store_new(opts.as_ptr(), &mut err) };
        let mut mem_id = 0u64;
        assert_eq!(
            unsafe { memory_new(store, 1, -1, 0, &mut mem_id, &mut err) },
            VIBEARBOR_WASM_OK
        );
        let mut prev = 0i32;
        assert_eq!(
            unsafe { memory_grow(store, mem_id, 5, &mut prev, &mut err) },
            VIBEARBOR_WASM_ERR_RANGE
        );
        let _ = take_c_string(err);

        // 2. Fuel exhaustion on infinite loop
        let mut loop_w = WasmBuilder::new();
        loop_w.section(1, &[1, 0x60, 0, 0]);
        loop_w.section(3, &[1, 0]);
        let mut exp = vec![1];
        WasmBuilder::push_str(&mut exp, "spin");
        exp.push(0x00);
        exp.push(0);
        loop_w.section(7, &exp);
        // loop (0x03 0x40), br 0 (0x0c 0x00), end (0x0b), end (0x0b)
        loop_w.section(10, &[1, 7, 0, 0x03, 0x40, 0x0c, 0x00, 0x0b, 0x0b]);
        let loop_bytes = loop_w.finish();

        err = ptr::null_mut();
        let loop_mod = unsafe { module_compile(store, loop_bytes.as_ptr(), loop_bytes.len(), &mut err) };
        assert!(!loop_mod.is_null());
        let mut exp_ptr: *mut c_char = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(store, loop_mod, ptr::null(), None, None, ptr::null_mut(), &mut exp_ptr, &mut err)
            },
            VIBEARBOR_WASM_OK
        );
        let exps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        let spin_id = exps[0]["id"].as_u64().unwrap();
        let mut res_len = 0usize;
        assert_eq!(
            unsafe { func_call(store, spin_id, ptr::null(), 0, ptr::null_mut(), 0, &mut res_len, &mut err) },
            VIBEARBOR_WASM_ERR_RUNTIME
        );
        assert!(take_c_string(err).contains("fuel"));

        // 3. Wrong thread rejection
        let store_addr = store as usize;
        let thread_rc = thread::spawn(move || {
            let mut terr: *mut c_char = ptr::null_mut();
            let mut tmem = 0u64;
            let rc = unsafe { memory_new(store_addr as *mut VibeArborWasmStore, 1, -1, 0, &mut tmem, &mut terr) };
            if !terr.is_null() {
                unsafe { vibearbor_runtime_string_free(terr) };
            }
            rc
        })
        .join()
        .unwrap();
        assert_eq!(thread_rc, VIBEARBOR_WASM_ERR_RUNTIME);

        // 4. Max host call depth
        let mut rec_w = WasmBuilder::new();
        rec_w.section(1, &[1, 0x60, 0, 0]);
        let mut imp = vec![1];
        WasmBuilder::push_str(&mut imp, "h");
        WasmBuilder::push_str(&mut imp, "f");
        imp.push(0x00);
        imp.push(0);
        rec_w.section(2, &imp);
        rec_w.section(3, &[1, 0]);
        let mut rexp = vec![1];
        WasmBuilder::push_str(&mut rexp, "go");
        rexp.push(0x00);
        rexp.push(1);
        rec_w.section(7, &rexp);
        rec_w.section(10, &[1, 4, 0, 0x10, 0x00, 0x0b]);
        let rec_bytes = rec_w.finish();

        struct RecCtx {
            store: *mut VibeArborWasmStore,
            go_id: u64,
        }
        unsafe extern "C" fn rec_cb(
            cb_ctx: *mut c_void,
            _id: u64,
            _args: *const VibeArborWasmVal,
            _args_len: usize,
            _out: *mut VibeArborWasmVal,
            _cap: usize,
            out_err: *mut *mut c_char,
        ) -> i32 {
            let ctx = unsafe { &*cb_ctx.cast::<RecCtx>() };
            let mut out_len = 0usize;
            unsafe { func_call(ctx.store, ctx.go_id, ptr::null(), 0, ptr::null_mut(), 0, &mut out_len, out_err) }
        }

        err = ptr::null_mut();
        let rec_mod = unsafe { module_compile(store, rec_bytes.as_ptr(), rec_bytes.len(), &mut err) };
        let manifest = CString::new(r#"[{"module":"h","name":"f","kind":"function","importId":1}]"#).unwrap();
        let mut rctx = RecCtx { store, go_id: 0 };
        exp_ptr = ptr::null_mut();
        assert_eq!(
            unsafe {
                instantiate(
                    store,
                    rec_mod,
                    manifest.as_ptr(),
                    Some(rec_cb),
                    Some(free_rust_cstring),
                    (&mut rctx as *mut RecCtx).cast(),
                    &mut exp_ptr,
                    &mut err,
                )
            },
            VIBEARBOR_WASM_OK
        );
        let rexps: serde_json::Value = serde_json::from_str(&take_c_string(exp_ptr)).unwrap();
        rctx.go_id = rexps[0]["id"].as_u64().unwrap();
        let rc = unsafe {
            func_call(store, rctx.go_id, ptr::null(), 0, ptr::null_mut(), 0, &mut res_len, &mut err)
        };
        assert_eq!(rc, VIBEARBOR_WASM_ERR_RUNTIME);
        assert!(take_c_string(err).contains("depth"));

        unsafe {
            module_free(rec_mod);
            module_free(loop_mod);
            store_free(store);
        }
    }
}
