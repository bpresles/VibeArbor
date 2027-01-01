//! Re-entrant, zero-fork POSIX shell AST evaluator.

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU8, Ordering};
use std::sync::Arc;

use crate::builtins::{execute_builtin, is_builtin, is_external_delegated, BuiltinContext};
use crate::pager::{self, PagerRequest};
use crate::parser::{
    parse, Command, ListNode, ListOp, Pipeline, RedirKind, RedirTarget, Redirection, SimpleCommand,
    Word, WordPart,
};
use crate::sandbox::SandboxPolicy;

/// C callback signature matching `VibeArborExternalCmdFn` in `vibearbor_shell_ffi.h`.
pub type VibeArborExternalCmdFn = unsafe extern "C" fn(
    context: *mut c_void,
    argc: i32,
    argv: *const *const c_char,
    cwd: *const c_char,
    stdin_utf8: *const c_char,
    out_stdout_utf8: *mut *mut c_char,
    out_stderr_utf8: *mut *mut c_char,
) -> i32;

#[derive(Clone)]
pub struct ShellSession {
    pub cwd: PathBuf,
    pub sandbox: SandboxPolicy,
    pub env: BTreeMap<String, String>,
    pub last_exit_code: i32,
    pub ext_cb: Option<VibeArborExternalCmdFn>,
    pub ext_ctx: usize,
    pub ext_allow_live_stream: Arc<AtomicBool>,
    pub is_tty: bool,
    pub term_cols: u16,
    pub term_rows: u16,
    pub pending_pager: Option<PagerRequest>,
    pub ext_stdout_is_tty: Arc<AtomicBool>,
    pub ext_no_color: Arc<AtomicBool>,
    pub ext_term_cols: Arc<AtomicU16>,
    pub ext_pager_policy: Arc<AtomicU8>,
    pub ext_pager_requested: Arc<AtomicBool>,
}

#[derive(Debug, Clone)]
pub struct EvalOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub pager: Option<PagerRequest>,
}

#[derive(Clone)]
enum StreamDest {
    CaptureOut,
    CaptureErr,
    DevNull,
    File { path: PathBuf, append: bool },
}

pub fn eval_script(
    session: &mut ShellSession,
    script: &str,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    session.pending_pager = None;
    if interrupt_flag.load(Ordering::SeqCst) {
        session.last_exit_code = 130;
        return EvalOutput {
            exit_code: 130,
            stdout: String::new(),
            stderr: "Interrupted\n".to_string(),
            pager: None,
        };
    }

    let lists = match parse(script) {
        Ok(lists) => lists,
        Err(err) => {
            session.last_exit_code = 2;
            return EvalOutput {
                exit_code: 2,
                stdout: String::new(),
                stderr: format!("vibearbor-shell: {err}\n"),
                pager: None,
            };
        }
    };

    eval_lists(session, &lists, "", false, false, false, interrupt_flag)
}

fn eval_lists(
    session: &mut ShellSession,
    lists: &[ListNode],
    initial_stdin: &str,
    outer_from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut total_out = String::new();
    let mut total_err = String::new();
    let mut first_cmd = true;

    for list in lists {
        if interrupt_flag.load(Ordering::SeqCst) {
            if let Some(prev) = session.pending_pager.take() {
                total_out.push_str(&prev.content);
            }
            session.last_exit_code = 130;
            total_err.push_str("Interrupted\n");
            return EvalOutput {
                exit_code: 130,
                stdout: total_out,
                stderr: total_err,
                pager: None,
            };
        }

        if let Some(prev) = session.pending_pager.take() {
            total_out.push_str(&prev.content);
        }

        let (stdin_for_first, from_pipeline_for_first) = if first_cmd {
            first_cmd = false;
            (initial_stdin, outer_from_pipeline)
        } else {
            ("", false)
        };
        let res = eval_pipeline(
            session,
            &list.first,
            stdin_for_first,
            from_pipeline_for_first,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
        );
        if let Some(pager_req) = res.pager {
            if let Some(prev) = session.pending_pager.take() {
                total_out.push_str(&prev.content);
            }
            session.pending_pager = Some(pager_req);
        }
        total_out.push_str(&res.stdout);
        total_err.push_str(&res.stderr);
        session.last_exit_code = res.exit_code;

        for (op, pipeline) in &list.rest {
            if interrupt_flag.load(Ordering::SeqCst) {
                if let Some(prev) = session.pending_pager.take() {
                    total_out.push_str(&prev.content);
                }
                session.last_exit_code = 130;
                total_err.push_str("Interrupted\n");
                return EvalOutput {
                    exit_code: 130,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                };
            }

            let should_run = match op {
                ListOp::Seq => true,
                ListOp::And => session.last_exit_code == 0,
                ListOp::Or => session.last_exit_code != 0,
            };
            if !should_run {
                continue;
            }

            if let Some(prev) = session.pending_pager.take() {
                total_out.push_str(&prev.content);
            }

            let res = eval_pipeline(
                session,
                pipeline,
                "",
                false,
                outer_stdout_captured,
                outer_stderr_captured,
                interrupt_flag,
            );
            if let Some(pager_req) = res.pager {
                if let Some(prev) = session.pending_pager.take() {
                    total_out.push_str(&prev.content);
                }
                session.pending_pager = Some(pager_req);
            }
            total_out.push_str(&res.stdout);
            total_err.push_str(&res.stderr);
            session.last_exit_code = res.exit_code;
        }
    }

    EvalOutput {
        exit_code: session.last_exit_code,
        stdout: total_out,
        stderr: total_err,
        pager: session.pending_pager.take(),
    }
}

fn eval_pipeline(
    session: &mut ShellSession,
    pipeline: &Pipeline,
    initial_stdin: &str,
    outer_from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut pipe_stdin = initial_stdin.to_string();
    let mut total_err = String::new();
    let mut last_code = 0;
    let mut last_pager: Option<PagerRequest> = None;

    for (idx, cmd) in pipeline.commands.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return EvalOutput {
                exit_code: 130,
                stdout: String::new(),
                stderr: format!("{total_err}Interrupted\n"),
                pager: None,
            };
        }

        let cmd_stdout_captured = outer_stdout_captured || (idx + 1 < pipeline.commands.len());
        let cmd_from_pipeline = if idx == 0 { outer_from_pipeline } else { true };
        let res = eval_command(
            session,
            cmd,
            &pipe_stdin,
            cmd_from_pipeline,
            cmd_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
        );
        pipe_stdin = res.stdout;
        total_err.push_str(&res.stderr);
        last_code = res.exit_code;
        last_pager = res.pager;
    }

    EvalOutput {
        exit_code: last_code,
        stdout: pipe_stdin,
        stderr: total_err,
        pager: last_pager,
    }
}

fn eval_command(
    session: &mut ShellSession,
    cmd: &Command,
    stdin: &str,
    from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    match cmd {
        Command::Simple(simple) => eval_simple_command(
            session,
            simple,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
        ),
        Command::Subshell { body, redirections } => eval_subshell(
            session,
            body,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
        ),
    }
}

#[allow(clippy::too_many_arguments)]
fn eval_subshell(
    session: &ShellSession,
    body: &[ListNode],
    redirections: &[Redirection],
    stdin: &str,
    from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let (input_override, stdout_dest, stderr_dest) = match resolve_redirections(
        redirections,
        &session.cwd,
        &session.sandbox,
        &session.env,
        session.last_exit_code,
    ) {
        Ok(v) => v,
        Err(err) => {
            return EvalOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: err,
                pager: None,
            }
        }
    };

    let sub_stdout_captured =
        outer_stdout_captured || !matches!(stdout_dest, StreamDest::CaptureOut);
    let sub_stderr_captured =
        outer_stderr_captured || !matches!(stderr_dest, StreamDest::CaptureErr);
    let effective_stdin = input_override.as_deref().unwrap_or(stdin);
    let sub_from_pipeline = input_override.is_some() || from_pipeline;
    let mut sub_session = session.clone();
    sub_session.pending_pager = None;
    sub_session.is_tty = session.is_tty && !sub_stdout_captured;
    let out = eval_lists(
        &mut sub_session,
        body,
        effective_stdin,
        sub_from_pipeline,
        sub_stdout_captured,
        sub_stderr_captured,
        interrupt_flag,
    );
    apply_stream_destinations(out, stdout_dest, stderr_dest)
}

fn eval_simple_command(
    session: &mut ShellSession,
    simple: &SimpleCommand,
    stdin: &str,
    from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let (input_override, stdout_dest, stderr_dest) = match resolve_redirections(
        &simple.redirections,
        &session.cwd,
        &session.sandbox,
        &session.env,
        session.last_exit_code,
    ) {
        Ok(v) => v,
        Err(err) => {
            return EvalOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: err,
                pager: None,
            }
        }
    };

    let mut expanded_args = Vec::new();
    for word in &simple.args {
        let val = expand_word(word, &session.env, session.last_exit_code);
        if !word.quoted && val.is_empty() {
            continue;
        }
        expanded_args.push(val);
    }

    // Pure variable assignment(s) without a command name mutate the session environment.
    if expanded_args.is_empty() {
        for (name, val_word) in &simple.assignments {
            let val = expand_word(val_word, &session.env, session.last_exit_code);
            session.env.insert(name.clone(), val);
        }
        return apply_stream_destinations(
            EvalOutput {
                exit_code: 0,
                stdout: String::new(),
                stderr: String::new(),
                pager: None,
            },
            stdout_dest,
            stderr_dest,
        );
    }

    // Build scoped env if inline assignments precede a command (`FOO=bar cmd`).
    let mut scoped_env = if simple.assignments.is_empty() {
        None
    } else {
        let mut cloned = session.env.clone();
        for (name, val_word) in &simple.assignments {
            let val = expand_word(val_word, &cloned, session.last_exit_code);
            cloned.insert(name.clone(), val);
        }
        Some(cloned)
    };

    let cmd_name = &expanded_args[0];
    let cmd_args = &expanded_args[1..];
    let effective_stdin = input_override.as_deref().unwrap_or(stdin);
    let stdout_redirected =
        outer_stdout_captured || !matches!(stdout_dest, StreamDest::CaptureOut);
    let stdout_is_tty = session.is_tty && !stdout_redirected;
    let has_stdin_input = input_override.is_some() || from_pipeline;

    let raw_out = if is_builtin(cmd_name) {
        let mut builtin_pager: Option<PagerRequest> = None;
        let (code, out, err) = match scoped_env.as_mut() {
            Some(temp_env) => {
                // Builtin mutates temp_env when prefixed by inline assignments,
                // except `cd` updates `session.cwd`.
                let snapshot = temp_env.clone();
                let mut ctx = BuiltinContext {
                    cwd: &mut session.cwd,
                    sandbox: &session.sandbox,
                    env: temp_env,
                    scoped_env: &snapshot,
                    stdin: effective_stdin,
                    interrupt_flag,
                    stdout_is_tty,
                    has_stdin_input,
                    pending_pager: &mut builtin_pager,
                };
                execute_builtin(cmd_name, cmd_args, &mut ctx)
            }
            None => {
                let snapshot = session.env.clone();
                let mut ctx = BuiltinContext {
                    cwd: &mut session.cwd,
                    sandbox: &session.sandbox,
                    env: &mut session.env,
                    scoped_env: &snapshot,
                    stdin: effective_stdin,
                    interrupt_flag,
                    stdout_is_tty,
                    has_stdin_input,
                    pending_pager: &mut builtin_pager,
                };
                execute_builtin(cmd_name, cmd_args, &mut ctx)
            }
        };
        EvalOutput {
            exit_code: code,
            stdout: out,
            stderr: err,
            pager: builtin_pager,
        }
    } else if is_external_delegated(cmd_name) {
        let stderr_redirected =
            outer_stderr_captured || !matches!(stderr_dest, StreamDest::CaptureErr);
        let allow_live_streaming = !stdout_redirected && !stderr_redirected;
        let effective_env = scoped_env.as_ref().unwrap_or(&session.env);
        let no_color = effective_env.get("NO_COLOR").is_some_and(|v| !v.is_empty());
        let pager_policy = pager::compute_pager_policy(effective_env);
        let (mut out, pager_requested) = invoke_external_callback(
            session,
            &expanded_args,
            effective_stdin,
            allow_live_streaming,
            stdout_is_tty,
            no_color,
            pager_policy,
        );
        if stdout_is_tty && pager_requested && !out.stdout.is_empty() {
            let content = std::mem::take(&mut out.stdout);
            out.pager = Some(pager::build_git_pager_request_from_approved_signal(
                content,
                &expanded_args,
                effective_env,
            ));
        }
        out
    } else {
        EvalOutput {
            exit_code: 127,
            stdout: String::new(),
            stderr: format!("{cmd_name}: command not found\n"),
            pager: None,
        }
    };

    apply_stream_destinations(raw_out, stdout_dest, stderr_dest)
}

struct LiveStreamGuard<'a> {
    flag: &'a AtomicBool,
    previous: bool,
}

impl Drop for LiveStreamGuard<'_> {
    fn drop(&mut self) {
        self.flag.store(self.previous, Ordering::SeqCst);
    }
}

struct U16Guard<'a> {
    flag: &'a AtomicU16,
    previous: u16,
}

impl Drop for U16Guard<'_> {
    fn drop(&mut self) {
        self.flag.store(self.previous, Ordering::SeqCst);
    }
}

struct U8Guard<'a> {
    flag: &'a AtomicU8,
    previous: u8,
}

impl Drop for U8Guard<'_> {
    fn drop(&mut self) {
        self.flag.store(self.previous, Ordering::SeqCst);
    }
}

struct PagerRequestResetGuard<'a> {
    flag: &'a AtomicBool,
}

impl Drop for PagerRequestResetGuard<'_> {
    fn drop(&mut self) {
        self.flag.store(false, Ordering::SeqCst);
    }
}

fn invoke_external_callback(
    session: &ShellSession,
    argv: &[String],
    stdin: &str,
    allow_live_streaming: bool,
    stdout_is_tty: bool,
    no_color: bool,
    pager_policy: u8,
) -> (EvalOutput, bool) {
    let Some(cb) = session.ext_cb else {
        let cmd_name = argv.first().map(String::as_str).unwrap_or("");
        return (
            EvalOutput {
                exit_code: 127,
                stdout: String::new(),
                stderr: format!("{cmd_name}: command not found (external callback unavailable)\n"),
                pager: None,
            },
            false,
        );
    };

    let c_args: Vec<CString> = argv
        .iter()
        .map(|s| CString::new(s.replace('\0', "")).unwrap_or_default())
        .collect();
    let ptrs: Vec<*const c_char> = c_args.iter().map(|c| c.as_ptr()).collect();

    let cwd_str = session.cwd.to_string_lossy();
    let c_cwd = CString::new(cwd_str.replace('\0', "")).unwrap_or_default();
    let c_stdin = if stdin.is_empty() {
        None
    } else {
        Some(CString::new(stdin.replace('\0', "")).unwrap_or_default())
    };
    let stdin_ptr = c_stdin.as_ref().map(|s| s.as_ptr()).unwrap_or(ptr::null());

    let mut out_stdout: *mut c_char = ptr::null_mut();
    let mut out_stderr: *mut c_char = ptr::null_mut();

    let previous_live = session
        .ext_allow_live_stream
        .swap(allow_live_streaming, Ordering::SeqCst);
    let _live_guard = LiveStreamGuard {
        flag: &session.ext_allow_live_stream,
        previous: previous_live,
    };

    let previous_tty = session
        .ext_stdout_is_tty
        .swap(stdout_is_tty, Ordering::SeqCst);
    let _tty_guard = LiveStreamGuard {
        flag: &session.ext_stdout_is_tty,
        previous: previous_tty,
    };

    let previous_no_color = session.ext_no_color.swap(no_color, Ordering::SeqCst);
    let _no_color_guard = LiveStreamGuard {
        flag: &session.ext_no_color,
        previous: previous_no_color,
    };

    let effective_cols = if session.term_cols == 0 {
        80
    } else {
        session.term_cols
    };
    let previous_cols = session.ext_term_cols.swap(effective_cols, Ordering::SeqCst);
    let _cols_guard = U16Guard {
        flag: &session.ext_term_cols,
        previous: previous_cols,
    };

    let previous_policy = session
        .ext_pager_policy
        .swap(pager_policy, Ordering::SeqCst);
    let _policy_guard = U8Guard {
        flag: &session.ext_pager_policy,
        previous: previous_policy,
    };

    session.ext_pager_requested.store(false, Ordering::SeqCst);
    let _pager_guard = PagerRequestResetGuard {
        flag: &session.ext_pager_requested,
    };

    // SAFETY: All pointers passed (`ptrs`, `c_cwd`, `stdin_ptr`, `&mut out_stdout`, `&mut out_stderr`)
    // remain valid for the duration of the synchronous FFI callback invocation.
    let exit_code = unsafe {
        cb(
            session.ext_ctx as *mut c_void,
            ptrs.len() as i32,
            ptrs.as_ptr(),
            c_cwd.as_ptr(),
            stdin_ptr,
            &mut out_stdout,
            &mut out_stderr,
        )
    };

    let pager_requested = session.ext_pager_requested.swap(false, Ordering::SeqCst);
    let stdout = read_and_free_c_string(out_stdout);
    let stderr = read_and_free_c_string(out_stderr);

    (
        EvalOutput {
            exit_code,
            stdout,
            stderr,
            pager: None,
        },
        pager_requested,
    )
}

fn read_and_free_c_string(ptr: *mut c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    // SAFETY: Callback allocated `ptr` as a valid NUL-terminated C string compatible with CString::from_raw.
    unsafe {
        let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
        let _ = CString::from_raw(ptr);
        s
    }
}

fn resolve_redirections(
    redirections: &[Redirection],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    env: &BTreeMap<String, String>,
    last_exit_code: i32,
) -> Result<(Option<String>, StreamDest, StreamDest), String> {
    let mut input_override: Option<String> = None;
    let mut stdout_dest = StreamDest::CaptureOut;
    let mut stderr_dest = StreamDest::CaptureErr;

    let to_dest = |target: &RedirTarget, append: bool| -> Result<StreamDest, String> {
        match target {
            RedirTarget::DevNull => Ok(StreamDest::DevNull),
            RedirTarget::File(word) => {
                let raw = expand_word(word, env, last_exit_code);
                let resolved = sandbox
                    .resolve_path(cwd, &raw)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                Ok(StreamDest::File {
                    path: resolved,
                    append,
                })
            }
            RedirTarget::Fd(1) => Ok(StreamDest::CaptureOut),
            RedirTarget::Fd(_) => Ok(StreamDest::CaptureErr),
        }
    };

    for redir in redirections {
        match redir.kind {
            RedirKind::Input => match &redir.target {
                RedirTarget::DevNull => input_override = Some(String::new()),
                RedirTarget::File(word) => {
                    let raw = expand_word(word, env, last_exit_code);
                    let path = sandbox
                        .resolve_path(cwd, &raw)
                        .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                    let content = fs::read_to_string(&path)
                        .map_err(|e| format!("vibearbor-shell: {raw}: {e}\n"))?;
                    input_override = Some(content);
                }
                RedirTarget::Fd(_) => {}
            },
            RedirKind::OutputTrunc => {
                let dest = to_dest(&redir.target, false)?;
                truncate_if_file(&dest)?;
                stdout_dest = dest;
            }
            RedirKind::OutputAppend => {
                stdout_dest = to_dest(&redir.target, true)?;
            }
            RedirKind::ErrTrunc => {
                let dest = to_dest(&redir.target, false)?;
                truncate_if_file(&dest)?;
                stderr_dest = dest;
            }
            RedirKind::ErrAppend => {
                stderr_dest = to_dest(&redir.target, true)?;
            }
            RedirKind::BothTrunc => {
                let dest = to_dest(&redir.target, false)?;
                truncate_if_file(&dest)?;
                stdout_dest = dest.clone();
                stderr_dest = dest;
            }
            RedirKind::BothAppend => {
                let dest = to_dest(&redir.target, true)?;
                stdout_dest = dest.clone();
                stderr_dest = dest;
            }
            RedirKind::DupErrToOut => {
                stderr_dest = stdout_dest.clone();
            }
            RedirKind::DupOutToErr => {
                stdout_dest = stderr_dest.clone();
            }
        }
    }

    Ok((input_override, stdout_dest, stderr_dest))
}

fn truncate_if_file(dest: &StreamDest) -> Result<(), String> {
    if let StreamDest::File {
        path,
        append: false,
    } = dest
    {
        OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(path)
            .map_err(|e| format!("vibearbor-shell: {}: {e}\n", path.display()))?;
    }
    Ok(())
}

fn write_to_file(path: &Path, content: &str, append: bool) -> Result<(), String> {
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .append(append)
        .truncate(!append)
        .open(path)
        .map_err(|e| format!("vibearbor-shell: {}: {e}\n", path.display()))?;
    file.write_all(content.as_bytes())
        .map_err(|e| format!("vibearbor-shell: {}: {e}\n", path.display()))
}

fn apply_stream_destinations(
    output: EvalOutput,
    stdout_dest: StreamDest,
    stderr_dest: StreamDest,
) -> EvalOutput {
    let mut captured_out = String::new();
    let mut captured_err = String::new();
    let mut exit_code = output.exit_code;

    // Handle case where both stdout and stderr go to the same file (`>f 2>&1`).
    if let (
        StreamDest::File {
            path: p1,
            append: a1,
        },
        StreamDest::File { path: p2, .. },
    ) = (&stdout_dest, &stderr_dest)
    {
        if p1 == p2 {
            let mut combined = output.stdout;
            combined.push_str(&output.stderr);
            if let Err(err) = write_to_file(p1, &combined, *a1) {
                captured_err.push_str(&err);
                exit_code = 1;
            }
            return EvalOutput {
                exit_code,
                stdout: captured_out,
                stderr: captured_err,
                pager: None,
            };
        }
    }

    let pager = if matches!(stdout_dest, StreamDest::CaptureOut) {
        output.pager
    } else {
        None
    };

    match stdout_dest {
        StreamDest::CaptureOut => captured_out.push_str(&output.stdout),
        StreamDest::CaptureErr => captured_err.push_str(&output.stdout),
        StreamDest::DevNull => {}
        StreamDest::File { path, append } => {
            if let Err(err) = write_to_file(&path, &output.stdout, append) {
                captured_err.push_str(&err);
                exit_code = 1;
            }
        }
    }

    match stderr_dest {
        StreamDest::CaptureOut => captured_out.push_str(&output.stderr),
        StreamDest::CaptureErr => captured_err.push_str(&output.stderr),
        StreamDest::DevNull => {}
        StreamDest::File { path, append } => {
            if let Err(err) = write_to_file(&path, &output.stderr, append) {
                captured_err.push_str(&err);
                exit_code = 1;
            }
        }
    }

    EvalOutput {
        exit_code,
        stdout: captured_out,
        stderr: captured_err,
        pager,
    }
}

pub fn expand_word(word: &Word, env: &BTreeMap<String, String>, last_exit_code: i32) -> String {
    let mut out = String::new();
    for part in &word.parts {
        match part {
            WordPart::Literal(s) => out.push_str(s),
            WordPart::Var(name) => out.push_str(&lookup_var(name, env, last_exit_code)),
            WordPart::BracedVar(expr) => out.push_str(&eval_braced_var(expr, env, last_exit_code)),
        }
    }

    if !word.quoted && word.tilde_prefix {
        if out == "~" {
            if let Some(home) = env.get("HOME") {
                return home.clone();
            }
        } else if let Some(rest) = out.strip_prefix("~/") {
            if let Some(home) = env.get("HOME") {
                return format!("{home}/{rest}");
            }
        }
    }

    out
}

fn lookup_var(name: &str, env: &BTreeMap<String, String>, last_exit_code: i32) -> String {
    match name {
        "?" => last_exit_code.to_string(),
        "$" => std::process::id().to_string(),
        _ => env.get(name).cloned().unwrap_or_default(),
    }
}

fn eval_braced_var(expr: &str, env: &BTreeMap<String, String>, last_exit_code: i32) -> String {
    if let Some((name, default_val)) = expr.split_once(":-") {
        let val = lookup_var(name, env, last_exit_code);
        if val.is_empty() {
            default_val.to_string()
        } else {
            val
        }
    } else if let Some((name, default_val)) = expr.split_once('-') {
        if name == "?" || env.contains_key(name) {
            lookup_var(name, env, last_exit_code)
        } else {
            default_val.to_string()
        }
    } else {
        lookup_var(expr, env, last_exit_code)
    }
}
