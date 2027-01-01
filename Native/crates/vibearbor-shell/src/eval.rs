//! Re-entrant, zero-fork POSIX shell AST evaluator.

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::builtins::{
    execute_builtin, is_builtin, is_external_delegated, parse_duration_arg, BuiltinContext,
};
use crate::pager::{self, PagerRequest};
use crate::parser::{
    parse, Command, ListNode, ListOp, Pipeline, RedirKind, RedirTarget, Redirection, SimpleCommand,
    Word, WordPart,
};
use crate::sandbox::SandboxPolicy;

const MAX_SUBST_DEPTH: usize = 16;
const MAX_LOOP_ITERATIONS: usize = 100_000;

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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlowControl {
    None,
    Break(usize),
    Continue(usize),
}

#[derive(Debug, Clone)]
pub struct StdinCursor {
    pub data: Arc<str>,
    pub pos: usize,
}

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
    pub subst_depth: usize,
    pub loop_depth: usize,
    pub stdin_cursor: Option<Arc<Mutex<StdinCursor>>>,
}

fn with_stdin_cursor<R, F>(
    session: &mut ShellSession,
    new_cursor: Option<Arc<Mutex<StdinCursor>>>,
    f: F,
) -> R
where
    F: FnOnce(&mut ShellSession) -> R,
{
    struct CursorGuard<'a> {
        session: &'a mut ShellSession,
        prev: Option<Arc<Mutex<StdinCursor>>>,
    }
    impl Drop for CursorGuard<'_> {
        fn drop(&mut self) {
            self.session.stdin_cursor = self.prev.take();
        }
    }
    let prev = std::mem::replace(&mut session.stdin_cursor, new_cursor);
    let guard = CursorGuard { session, prev };
    f(guard.session)
}

#[derive(Debug, Clone)]
pub struct EvalOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub pager: Option<PagerRequest>,
    pub flow: FlowControl,
}

impl EvalOutput {
    fn simple(exit_code: i32, stdout: String, stderr: String) -> Self {
        Self {
            exit_code,
            stdout,
            stderr,
            pager: None,
            flow: FlowControl::None,
        }
    }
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
        return EvalOutput::simple(130, String::new(), "Interrupted\n".to_string());
    }

    let lists = match parse(script) {
        Ok(lists) => lists,
        Err(err) => {
            session.last_exit_code = 2;
            return EvalOutput::simple(2, String::new(), format!("vibearbor-shell: {err}\n"));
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
            return EvalOutput::simple(130, total_out, total_err);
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

        if res.flow != FlowControl::None {
            return EvalOutput {
                exit_code: session.last_exit_code,
                stdout: total_out,
                stderr: total_err,
                pager: session.pending_pager.take(),
                flow: res.flow,
            };
        }

        for (op, pipeline) in &list.rest {
            if interrupt_flag.load(Ordering::SeqCst) {
                if let Some(prev) = session.pending_pager.take() {
                    total_out.push_str(&prev.content);
                }
                session.last_exit_code = 130;
                total_err.push_str("Interrupted\n");
                return EvalOutput::simple(130, total_out, total_err);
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

            if res.flow != FlowControl::None {
                return EvalOutput {
                    exit_code: session.last_exit_code,
                    stdout: total_out,
                    stderr: total_err,
                    pager: session.pending_pager.take(),
                    flow: res.flow,
                };
            }
        }
    }

    EvalOutput {
        exit_code: session.last_exit_code,
        stdout: total_out,
        stderr: total_err,
        pager: session.pending_pager.take(),
        flow: FlowControl::None,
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
    let mut last_flow = FlowControl::None;

    for (idx, cmd) in pipeline.commands.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return EvalOutput::simple(130, String::new(), format!("{total_err}Interrupted\n"));
        }

        let cmd_stdout_captured = outer_stdout_captured || (idx + 1 < pipeline.commands.len());
        let cmd_from_pipeline = if idx == 0 { outer_from_pipeline } else { true };
        let res = if idx >= 1 {
            with_stdin_cursor(session, None, |sess| {
                eval_command(
                    sess,
                    cmd,
                    &pipe_stdin,
                    cmd_from_pipeline,
                    cmd_stdout_captured,
                    outer_stderr_captured,
                    interrupt_flag,
                )
            })
        } else {
            eval_command(
                session,
                cmd,
                &pipe_stdin,
                cmd_from_pipeline,
                cmd_stdout_captured,
                outer_stderr_captured,
                interrupt_flag,
            )
        };
        pipe_stdin = res.stdout;
        total_err.push_str(&res.stderr);
        last_code = res.exit_code;
        last_pager = res.pager;
        last_flow = res.flow;
        if last_flow != FlowControl::None {
            break;
        }
    }

    EvalOutput {
        exit_code: last_code,
        stdout: pipe_stdin,
        stderr: total_err,
        pager: last_pager,
        flow: last_flow,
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
        Command::BraceGroup { body, redirections } => eval_with_redirections(
            session,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
            |sess, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag| {
                eval_lists(sess, body, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag)
            },
        ),
        Command::For {
            var,
            items,
            body,
            redirections,
        } => eval_with_redirections(
            session,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
            |sess, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag| {
                eval_for(
                    sess,
                    var,
                    items.as_deref(),
                    body,
                    eff_stdin,
                    sub_pipe,
                    sub_out_cap,
                    sub_err_cap,
                    flag,
                )
            },
        ),
        Command::If {
            branches,
            else_body,
            redirections,
        } => eval_with_redirections(
            session,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
            |sess, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag| {
                eval_if(
                    sess,
                    branches,
                    else_body.as_deref(),
                    eff_stdin,
                    sub_pipe,
                    sub_out_cap,
                    sub_err_cap,
                    flag,
                )
            },
        ),
        Command::While {
            until,
            cond,
            body,
            redirections,
        } => eval_with_redirections(
            session,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
            |sess, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag| {
                eval_while(
                    sess,
                    *until,
                    cond,
                    body,
                    eff_stdin,
                    sub_pipe,
                    sub_out_cap,
                    sub_err_cap,
                    flag,
                )
            },
        ),
        Command::Case {
            word,
            arms,
            redirections,
        } => eval_with_redirections(
            session,
            redirections,
            stdin,
            from_pipeline,
            outer_stdout_captured,
            outer_stderr_captured,
            interrupt_flag,
            |sess, eff_stdin, sub_pipe, sub_out_cap, sub_err_cap, flag| {
                eval_case(
                    sess,
                    word,
                    arms,
                    eff_stdin,
                    sub_pipe,
                    sub_out_cap,
                    sub_err_cap,
                    flag,
                )
            },
        ),
    }
}

#[allow(clippy::too_many_arguments)]
fn eval_with_redirections<F>(
    session: &mut ShellSession,
    redirections: &[Redirection],
    stdin: &str,
    from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
    f: F,
) -> EvalOutput
where
    F: FnOnce(&mut ShellSession, &str, bool, bool, bool, &AtomicBool) -> EvalOutput,
{
    let (input_override, stdout_dest, stderr_dest) =
        match resolve_redirections(redirections, session, interrupt_flag) {
            Ok(v) => v,
            Err(err) => return EvalOutput::simple(1, String::new(), err),
        };

    let sub_stdout_captured =
        outer_stdout_captured || !matches!(stdout_dest, StreamDest::CaptureOut);
    let sub_stderr_captured =
        outer_stderr_captured || !matches!(stderr_dest, StreamDest::CaptureErr);
    let effective_stdin = input_override.as_deref().unwrap_or(stdin);
    let sub_from_pipeline = input_override.is_some() || from_pipeline;

    let prev_tty = session.is_tty;
    session.is_tty = prev_tty && !sub_stdout_captured;
    let out = if input_override.is_some() {
        with_stdin_cursor(session, None, |sess| {
            f(
                sess,
                effective_stdin,
                sub_from_pipeline,
                sub_stdout_captured,
                sub_stderr_captured,
                interrupt_flag,
            )
        })
    } else {
        f(
            session,
            effective_stdin,
            sub_from_pipeline,
            sub_stdout_captured,
            sub_stderr_captured,
            interrupt_flag,
        )
    };
    session.is_tty = prev_tty;

    apply_stream_destinations(out, stdout_dest, stderr_dest)
}

#[allow(clippy::too_many_arguments)]
fn eval_subshell(
    session: &mut ShellSession,
    body: &[ListNode],
    redirections: &[Redirection],
    stdin: &str,
    from_pipeline: bool,
    outer_stdout_captured: bool,
    outer_stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let (input_override, stdout_dest, stderr_dest) =
        match resolve_redirections(redirections, session, interrupt_flag) {
            Ok(v) => v,
            Err(err) => return EvalOutput::simple(1, String::new(), err),
        };

    let sub_stdout_captured =
        outer_stdout_captured || !matches!(stdout_dest, StreamDest::CaptureOut);
    let sub_stderr_captured =
        outer_stderr_captured || !matches!(stderr_dest, StreamDest::CaptureErr);
    let effective_stdin = input_override.as_deref().unwrap_or(stdin);
    let sub_from_pipeline = input_override.is_some() || from_pipeline;
    let mut sub_session = session.clone();
    if input_override.is_some() {
        sub_session.stdin_cursor = None;
    }
    sub_session.pending_pager = None;
    sub_session.is_tty = session.is_tty && !sub_stdout_captured;
    sub_session.loop_depth = 0;
    let mut out = eval_lists(
        &mut sub_session,
        body,
        effective_stdin,
        sub_from_pipeline,
        sub_stdout_captured,
        sub_stderr_captured,
        interrupt_flag,
    );
    out.flow = FlowControl::None;
    apply_stream_destinations(out, stdout_dest, stderr_dest)
}

#[allow(clippy::too_many_arguments)]
fn eval_if(
    session: &mut ShellSession,
    branches: &[(Vec<ListNode>, Vec<ListNode>)],
    else_body: Option<&[ListNode]>,
    stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut total_out = String::new();
    let mut total_err = String::new();

    for (cond, body) in branches {
        let cond_res = eval_lists(
            session,
            cond,
            stdin,
            from_pipeline,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        );
        total_out.push_str(&cond_res.stdout);
        total_err.push_str(&cond_res.stderr);
        if cond_res.flow != FlowControl::None {
            return EvalOutput {
                exit_code: cond_res.exit_code,
                stdout: total_out,
                stderr: total_err,
                pager: cond_res.pager,
                flow: cond_res.flow,
            };
        }
        if interrupt_flag.load(Ordering::SeqCst) {
            return EvalOutput::simple(130, total_out, total_err);
        }
        if cond_res.exit_code == 0 {
            let body_res = eval_lists(
                session,
                body,
                stdin,
                from_pipeline,
                stdout_captured,
                stderr_captured,
                interrupt_flag,
            );
            total_out.push_str(&body_res.stdout);
            total_err.push_str(&body_res.stderr);
            return EvalOutput {
                exit_code: body_res.exit_code,
                stdout: total_out,
                stderr: total_err,
                pager: body_res.pager,
                flow: body_res.flow,
            };
        }
    }

    if let Some(eb) = else_body {
        let else_res = eval_lists(
            session,
            eb,
            stdin,
            from_pipeline,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        );
        total_out.push_str(&else_res.stdout);
        total_err.push_str(&else_res.stderr);
        return EvalOutput {
            exit_code: else_res.exit_code,
            stdout: total_out,
            stderr: total_err,
            pager: else_res.pager,
            flow: else_res.flow,
        };
    }

    session.last_exit_code = 0;
    EvalOutput::simple(0, total_out, total_err)
}

#[allow(clippy::too_many_arguments)]
fn eval_case(
    session: &mut ShellSession,
    word: &Word,
    arms: &[(Vec<Word>, Vec<ListNode>)],
    stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let subject = match expand_word_single(word, session, interrupt_flag) {
        Ok(s) => s,
        Err(err) => return EvalOutput::simple(1, String::new(), err),
    };

    for (patterns, body) in arms {
        if interrupt_flag.load(Ordering::SeqCst) {
            return EvalOutput::simple(130, String::new(), "Interrupted\n".to_string());
        }
        for pat_word in patterns {
            let pat = match expand_case_pattern(pat_word, session, interrupt_flag) {
                Ok(p) => p,
                Err(err) => return EvalOutput::simple(1, String::new(), err),
            };
            if crate::regex_engine::glob_match(&pat, &subject) {
                if body.is_empty() {
                    session.last_exit_code = 0;
                    return EvalOutput::simple(0, String::new(), String::new());
                }
                return eval_lists(
                    session,
                    body,
                    stdin,
                    from_pipeline,
                    stdout_captured,
                    stderr_captured,
                    interrupt_flag,
                );
            }
        }
    }

    session.last_exit_code = 0;
    EvalOutput::simple(0, String::new(), String::new())
}

fn push_case_pattern_fragment(out: &mut String, text: &str, quoted: bool) {
    if quoted {
        for ch in text.chars() {
            if matches!(ch, '*' | '?' | '[' | ']' | '\\') {
                out.push('\\');
            }
            out.push(ch);
        }
    } else {
        out.push_str(text);
    }
}

fn expand_case_pattern(
    word: &Word,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<String, String> {
    let mut out = String::new();
    let mut skip_leading_tilde = false;

    if !word.quoted && word.tilde_prefix {
        if let Some(WordPart::Literal {
            text,
            quoted: false,
        }) = word.parts.first()
        {
            let applies = (text == "~" && word.parts.len() == 1) || text.starts_with("~/");
            if applies {
                if let Some(home) = session.env.get("HOME").cloned() {
                    push_case_pattern_fragment(&mut out, &home, true);
                    skip_leading_tilde = true;
                }
            }
        }
    }

    for (idx, part) in word.parts.iter().enumerate() {
        match part {
            WordPart::Literal { text, quoted } => {
                let slice = if idx == 0 && skip_leading_tilde {
                    text.strip_prefix('~').unwrap_or(text.as_str())
                } else {
                    text.as_str()
                };
                push_case_pattern_fragment(&mut out, slice, *quoted);
            }
            WordPart::Var { name, quoted } => {
                let val = lookup_var(name, &session.env, session.last_exit_code);
                push_case_pattern_fragment(&mut out, &val, *quoted);
            }
            WordPart::BracedVar { expr, quoted } => {
                let val = eval_braced_var(expr, &session.env, session.last_exit_code);
                push_case_pattern_fragment(&mut out, &val, *quoted);
            }
            WordPart::CommandSubst { script, quoted } => {
                let (val, _) = eval_command_subst(script, session, interrupt_flag)?;
                push_case_pattern_fragment(&mut out, &val, *quoted);
            }
            WordPart::Arith { expr, quoted } => {
                let expanded_expr = expand_arith_expr(expr, session, interrupt_flag)?;
                let val = crate::arith::eval_arith(&expanded_expr, &mut session.env)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?
                    .to_string();
                push_case_pattern_fragment(&mut out, &val, *quoted);
            }
        }
    }

    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn eval_for(
    session: &mut ShellSession,
    var: &str,
    items: Option<&[Word]>,
    body: &[ListNode],
    initial_stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut expanded_items = Vec::new();
    if let Some(words) = items {
        for word in words {
            match expand_word_to_args(word, session, interrupt_flag) {
                Ok(mut args) => expanded_items.append(&mut args),
                Err(err) => return EvalOutput::simple(1, String::new(), err),
            }
        }
    }

    if expanded_items.is_empty() {
        session.last_exit_code = 0;
        return EvalOutput::simple(0, String::new(), String::new());
    }

    session.loop_depth += 1;
    let out = eval_for_loop_body(
        session,
        var,
        &expanded_items,
        body,
        initial_stdin,
        from_pipeline,
        stdout_captured,
        stderr_captured,
        interrupt_flag,
    );
    session.loop_depth = session.loop_depth.saturating_sub(1);
    out
}

#[allow(clippy::too_many_arguments)]
fn eval_for_loop_body(
    session: &mut ShellSession,
    var: &str,
    expanded_items: &[String],
    body: &[ListNode],
    initial_stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut total_out = String::new();
    let mut total_err = String::new();
    let mut last_code = 0;

    for (iter_idx, item) in expanded_items.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            total_err.push_str("Interrupted\n");
            return EvalOutput::simple(130, total_out, total_err);
        }
        if iter_idx >= MAX_LOOP_ITERATIONS {
            total_err.push_str("vibearbor-shell: loop iteration limit exceeded\n");
            return EvalOutput::simple(1, total_out, total_err);
        }
        session.env.insert(var.to_string(), item.clone());
        let (iter_stdin, iter_pipe) = if iter_idx == 0 {
            (initial_stdin, from_pipeline)
        } else {
            ("", false)
        };
        let res = eval_lists(
            session,
            body,
            iter_stdin,
            iter_pipe,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        );
        total_out.push_str(&res.stdout);
        if let Some(pager_req) = res.pager {
            total_out.push_str(&pager_req.content);
        }
        total_err.push_str(&res.stderr);
        last_code = res.exit_code;

        match res.flow {
            FlowControl::None => {}
            FlowControl::Break(n) => {
                if n <= 1 {
                    last_code = 0;
                    break;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Break(n - 1),
                };
            }
            FlowControl::Continue(n) => {
                if n <= 1 {
                    last_code = 0;
                    continue;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Continue(n - 1),
                };
            }
        }
    }

    session.last_exit_code = last_code;
    EvalOutput::simple(last_code, total_out, total_err)
}

#[allow(clippy::too_many_arguments)]
fn eval_while(
    session: &mut ShellSession,
    until: bool,
    cond: &[ListNode],
    body: &[ListNode],
    initial_stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    session.loop_depth += 1;
    let out = if !initial_stdin.is_empty() {
        let cursor = Arc::new(Mutex::new(StdinCursor {
            data: Arc::from(initial_stdin),
            pos: 0,
        }));
        with_stdin_cursor(session, Some(cursor), |sess| {
            eval_while_loop_body(
                sess,
                until,
                cond,
                body,
                initial_stdin,
                from_pipeline,
                stdout_captured,
                stderr_captured,
                interrupt_flag,
            )
        })
    } else {
        eval_while_loop_body(
            session,
            until,
            cond,
            body,
            initial_stdin,
            from_pipeline,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        )
    };
    session.loop_depth = session.loop_depth.saturating_sub(1);
    out
}

#[allow(clippy::too_many_arguments)]
fn eval_while_loop_body(
    session: &mut ShellSession,
    until: bool,
    cond: &[ListNode],
    body: &[ListNode],
    initial_stdin: &str,
    from_pipeline: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {

    let mut total_out = String::new();
    let mut total_err = String::new();
    let mut last_code = 0;

    for iter_idx in 0..MAX_LOOP_ITERATIONS {
        if interrupt_flag.load(Ordering::SeqCst) {
            total_err.push_str("Interrupted\n");
            return EvalOutput::simple(130, total_out, total_err);
        }

        let (iter_stdin, iter_pipe) = if iter_idx == 0 {
            (initial_stdin, from_pipeline)
        } else {
            ("", false)
        };

        let cond_res = eval_lists(
            session,
            cond,
            iter_stdin,
            iter_pipe,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        );
        total_out.push_str(&cond_res.stdout);
        if let Some(pager_req) = cond_res.pager {
            total_out.push_str(&pager_req.content);
        }
        total_err.push_str(&cond_res.stderr);

        match cond_res.flow {
            FlowControl::None => {}
            FlowControl::Break(n) => {
                if n <= 1 {
                    last_code = 0;
                    break;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Break(n - 1),
                };
            }
            FlowControl::Continue(n) => {
                if n <= 1 {
                    continue;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Continue(n - 1),
                };
            }
        }

        let cond_ok = if until {
            cond_res.exit_code != 0
        } else {
            cond_res.exit_code == 0
        };
        if !cond_ok {
            break;
        }

        let body_res = eval_lists(
            session,
            body,
            iter_stdin,
            iter_pipe,
            stdout_captured,
            stderr_captured,
            interrupt_flag,
        );
        total_out.push_str(&body_res.stdout);
        if let Some(pager_req) = body_res.pager {
            total_out.push_str(&pager_req.content);
        }
        total_err.push_str(&body_res.stderr);
        last_code = body_res.exit_code;

        match body_res.flow {
            FlowControl::None => {}
            FlowControl::Break(n) => {
                if n <= 1 {
                    last_code = 0;
                    break;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Break(n - 1),
                };
            }
            FlowControl::Continue(n) => {
                if n <= 1 {
                    last_code = 0;
                    continue;
                }
                return EvalOutput {
                    exit_code: 0,
                    stdout: total_out,
                    stderr: total_err,
                    pager: None,
                    flow: FlowControl::Continue(n - 1),
                };
            }
        }

        if iter_idx + 1 == MAX_LOOP_ITERATIONS {
            total_err.push_str("vibearbor-shell: loop iteration limit exceeded\n");
            return EvalOutput::simple(1, total_out, total_err);
        }
    }

    session.last_exit_code = last_code;
    EvalOutput::simple(last_code, total_out, total_err)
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
    let (input_override, stdout_dest, stderr_dest) =
        match resolve_redirections(&simple.redirections, session, interrupt_flag) {
            Ok(v) => v,
            Err(err) => return EvalOutput::simple(1, String::new(), err),
        };

    let mut expanded_args = Vec::new();
    for word in &simple.args {
        match expand_word_to_args(word, session, interrupt_flag) {
            Ok(mut vals) => expanded_args.append(&mut vals),
            Err(err) => return EvalOutput::simple(1, String::new(), err),
        }
    }

    // Pure variable assignment(s) without a command name mutate the session environment.
    if expanded_args.is_empty() {
        let mut assign_exit = 0;
        for (name, val_word) in &simple.assignments {
            let (val, subst_code) = match expand_word_single_with_status(val_word, session, interrupt_flag) {
                Ok(v) => v,
                Err(err) => return EvalOutput::simple(1, String::new(), err),
            };
            if let Some(c) = subst_code {
                assign_exit = c;
            }
            session.env.insert(name.clone(), val);
        }
        return apply_stream_destinations(
            EvalOutput::simple(assign_exit, String::new(), String::new()),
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
            let val = match expand_word_single(val_word, session, interrupt_flag) {
                Ok(v) => v,
                Err(err) => return EvalOutput::simple(1, String::new(), err),
            };
            cloned.insert(name.clone(), val);
        }
        Some(cloned)
    };

    let effective_stdin = input_override.as_deref().unwrap_or(stdin);
    let stdout_redirected =
        outer_stdout_captured || !matches!(stdout_dest, StreamDest::CaptureOut);
    let stderr_redirected =
        outer_stderr_captured || !matches!(stderr_dest, StreamDest::CaptureErr);
    let stdout_is_tty = session.is_tty && !stdout_redirected;
    let allow_live_streaming = !stdout_redirected && !stderr_redirected;
    let has_stdin_input = input_override.is_some() || from_pipeline;

    let raw_out = if input_override.is_some() {
        with_stdin_cursor(session, None, |sess| {
            run_command_argv(
                sess,
                scoped_env.as_mut(),
                &expanded_args,
                effective_stdin,
                has_stdin_input,
                stdout_is_tty,
                allow_live_streaming,
                interrupt_flag,
            )
        })
    } else {
        run_command_argv(
            session,
            scoped_env.as_mut(),
            &expanded_args,
            effective_stdin,
            has_stdin_input,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        )
    };

    apply_stream_destinations(raw_out, stdout_dest, stderr_dest)
}

#[allow(clippy::too_many_arguments)]
fn run_command_argv(
    session: &mut ShellSession,
    mut scoped_env: Option<&mut BTreeMap<String, String>>,
    argv: &[String],
    stdin: &str,
    has_stdin_input: bool,
    stdout_is_tty: bool,
    allow_live_streaming: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    if argv.is_empty() {
        return EvalOutput::simple(0, String::new(), String::new());
    }
    let cmd_name = &argv[0];
    let cmd_args = &argv[1..];

    if cmd_name == "break" || cmd_name == "continue" {
        return eval_loop_control(cmd_name, cmd_args, session.loop_depth);
    }

    if cmd_name == "read" {
        let cursor = session.stdin_cursor.clone();
        let (code, out, err) = crate::builtins::cmd_read_with_cursor(
            cmd_args,
            scoped_env.as_deref(),
            &mut session.env,
            stdin,
            cursor.as_ref(),
        );
        return EvalOutput::simple(code, out, err);
    }

    if cmd_name == "command" {
        return eval_builtin_command(
            session,
            scoped_env,
            cmd_args,
            stdin,
            has_stdin_input,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        );
    }

    if cmd_name == "xargs" {
        return eval_xargs(
            session,
            scoped_env,
            cmd_args,
            stdin,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        );
    }

    if cmd_name == "timeout" {
        return eval_timeout(
            session,
            scoped_env,
            cmd_args,
            stdin,
            has_stdin_input,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        );
    }

    if is_builtin(cmd_name) {
        let mut builtin_pager: Option<PagerRequest> = None;
        let (code, out, err) = match scoped_env.as_deref_mut() {
            Some(temp_env) => {
                let snapshot = temp_env.clone();
                let mut ctx = BuiltinContext {
                    cwd: &mut session.cwd,
                    sandbox: &session.sandbox,
                    env: temp_env,
                    scoped_env: &snapshot,
                    stdin,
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
                    stdin,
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
            flow: FlowControl::None,
        }
    } else if is_external_delegated(cmd_name) {
        let effective_env = scoped_env.as_deref().unwrap_or(&session.env);
        let no_color = effective_env.get("NO_COLOR").is_some_and(|v| !v.is_empty());
        let pager_policy = pager::compute_pager_policy(effective_env);
        let (mut out, pager_requested) = invoke_external_callback(
            session,
            argv,
            stdin,
            allow_live_streaming,
            stdout_is_tty,
            no_color,
            pager_policy,
        );
        if stdout_is_tty && pager_requested && !out.stdout.is_empty() {
            let content = std::mem::take(&mut out.stdout);
            out.pager = Some(pager::build_git_pager_request_from_approved_signal(
                content,
                argv,
                effective_env,
            ));
        }
        out
    } else {
        EvalOutput::simple(127, String::new(), format!("{cmd_name}: command not found\n"))
    }
}

fn eval_loop_control(cmd: &str, args: &[String], loop_depth: usize) -> EvalOutput {
    let n = if let Some(raw) = args.first() {
        match raw.parse::<usize>() {
            Ok(v) if v >= 1 => v,
            _ => {
                return EvalOutput::simple(
                    1,
                    String::new(),
                    format!("{cmd}: '{raw}': numeric argument required (>= 1)\n"),
                )
            }
        }
    } else {
        1
    };

    if loop_depth == 0 {
        return EvalOutput::simple(0, String::new(), String::new());
    }

    let flow = if cmd == "break" {
        FlowControl::Break(n)
    } else {
        FlowControl::Continue(n)
    };
    EvalOutput {
        exit_code: 0,
        stdout: String::new(),
        stderr: String::new(),
        pager: None,
        flow,
    }
}

#[allow(clippy::too_many_arguments)]
fn eval_builtin_command(
    session: &mut ShellSession,
    scoped_env: Option<&mut BTreeMap<String, String>>,
    args: &[String],
    stdin: &str,
    has_stdin_input: bool,
    stdout_is_tty: bool,
    allow_live_streaming: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut short_desc = false;
    let mut verbose_desc = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        if arg == "--" {
            idx += 1;
            break;
        }
        if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'p' => {}
                    'v' => {
                        short_desc = true;
                        verbose_desc = false;
                    }
                    'V' => {
                        verbose_desc = true;
                        short_desc = false;
                    }
                    _ => {
                        return EvalOutput::simple(
                            2,
                            String::new(),
                            format!("command: invalid option -- '{ch}'\n"),
                        )
                    }
                }
            }
            idx += 1;
        } else {
            break;
        }
    }

    let rest = &args[idx..];
    if short_desc || verbose_desc {
        let mut out = String::new();
        let mut err = String::new();
        let mut code = 0;
        for name in rest {
            if is_builtin(name) {
                if verbose_desc {
                    out.push_str(&format!("{name} is a shell builtin\n"));
                } else {
                    out.push_str(&format!("{name}\n"));
                }
            } else if is_external_delegated(name) {
                if verbose_desc {
                    out.push_str(&format!("{name} is /usr/local/bin/{name}\n"));
                } else {
                    out.push_str(&format!("/usr/local/bin/{name}\n"));
                }
            } else {
                if verbose_desc {
                    err.push_str(&format!("command: {name}: not found\n"));
                }
                code = 1;
            }
        }
        return EvalOutput::simple(code, out, err);
    }

    if rest.is_empty() {
        return EvalOutput::simple(0, String::new(), String::new());
    }

    run_command_argv(
        session,
        scoped_env,
        rest,
        stdin,
        has_stdin_input,
        stdout_is_tty,
        allow_live_streaming,
        interrupt_flag,
    )
}

#[allow(clippy::too_many_arguments)]
fn eval_xargs(
    session: &mut ShellSession,
    mut scoped_env: Option<&mut BTreeMap<String, String>>,
    args: &[String],
    stdin: &str,
    stdout_is_tty: bool,
    allow_live_streaming: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut max_args: Option<usize> = None;
    let mut max_lines: Option<usize> = None;
    let mut replace_str: Option<String> = None;
    let mut nul_delim = false;
    let mut custom_delim: Option<char> = None;
    let mut no_run_if_empty = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        if arg == "--" {
            idx += 1;
            break;
        }
        if arg == "-0" || arg == "--null" {
            nul_delim = true;
            idx += 1;
            continue;
        }
        if arg == "-r" || arg == "--no-run-if-empty" {
            no_run_if_empty = true;
            idx += 1;
            continue;
        }
        if arg == "-n" {
            idx += 1;
            if idx >= args.len() {
                return EvalOutput::simple(
                    1,
                    String::new(),
                    "xargs: option requires an argument -- 'n'\n".to_string(),
                );
            }
            match args[idx].parse::<usize>().ok().filter(|&v| v > 0) {
                Some(n) => max_args = Some(n),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid number for -n: '{}'\n", args[idx]),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("-n") {
            match rest.parse::<usize>().ok().filter(|&v| v > 0) {
                Some(n) => max_args = Some(n),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid number for -n: '{rest}'\n"),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if arg == "-L" {
            idx += 1;
            if idx >= args.len() {
                return EvalOutput::simple(
                    1,
                    String::new(),
                    "xargs: option requires an argument -- 'L'\n".to_string(),
                );
            }
            match args[idx].parse::<usize>().ok().filter(|&v| v > 0) {
                Some(n) => max_lines = Some(n),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid number for -L: '{}'\n", args[idx]),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("-L") {
            match rest.parse::<usize>().ok().filter(|&v| v > 0) {
                Some(n) => max_lines = Some(n),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid number for -L: '{rest}'\n"),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if arg == "-I" {
            idx += 1;
            if idx >= args.len() {
                return EvalOutput::simple(
                    1,
                    String::new(),
                    "xargs: option requires an argument -- 'I'\n".to_string(),
                );
            }
            replace_str = Some(args[idx].clone());
            idx += 1;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("-I") {
            replace_str = Some(rest.to_string());
            idx += 1;
            continue;
        }
        if arg == "-d" {
            idx += 1;
            if idx >= args.len() {
                return EvalOutput::simple(
                    1,
                    String::new(),
                    "xargs: option requires an argument -- 'd'\n".to_string(),
                );
            }
            match parse_xargs_delim(&args[idx]) {
                Some(c) => custom_delim = Some(c),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid delimiter '{}'\n", args[idx]),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("-d") {
            match parse_xargs_delim(rest) {
                Some(c) => custom_delim = Some(c),
                None => {
                    return EvalOutput::simple(
                        1,
                        String::new(),
                        format!("xargs: invalid delimiter '{rest}'\n"),
                    )
                }
            }
            idx += 1;
            continue;
        }
        if arg.starts_with('-') && arg.len() > 1 {
            return EvalOutput::simple(
                1,
                String::new(),
                format!("xargs: invalid option '{arg}'\n"),
            );
        }
        break;
    }

    let template: Vec<String> = if idx < args.len() {
        args[idx..].to_vec()
    } else {
        vec!["echo".to_string()]
    };

    let mut batches: Vec<Vec<String>> = Vec::new();
    if let Some(ref repl) = replace_str {
        let lines: Vec<String> = if nul_delim {
            split_delim_raw(stdin, '\0')
        } else if let Some(d) = custom_delim {
            split_delim_raw(stdin, d)
        } else {
            stdin
                .lines()
                .map(|l| l.trim_end_matches('\r'))
                .filter(|l| !l.trim().is_empty())
                .map(ToString::to_string)
                .collect()
        };
        if lines.is_empty() {
            return EvalOutput::simple(0, String::new(), String::new());
        }
        for item in lines {
            let argv = template
                .iter()
                .map(|arg| arg.replace(repl, &item))
                .collect();
            batches.push(argv);
        }
    } else if nul_delim || custom_delim.is_some() {
        let delim = if nul_delim {
            '\0'
        } else {
            custom_delim.unwrap()
        };
        let items = split_delim_raw(stdin, delim);
        if items.is_empty() {
            if no_run_if_empty {
                return EvalOutput::simple(0, String::new(), String::new());
            }
            batches.push(template.clone());
        } else {
            let chunk_size = max_args.unwrap_or(items.len()).max(1);
            for chunk in items.chunks(chunk_size) {
                let mut argv = template.clone();
                argv.extend(chunk.iter().cloned());
                batches.push(argv);
            }
        }
    } else if let Some(n_lines) = max_lines {
        let mut non_empty_lines = Vec::new();
        for line in stdin.lines() {
            let items = match parse_xargs_quoted_items(line) {
                Ok(v) => v,
                Err(e) => return EvalOutput::simple(1, String::new(), format!("xargs: {e}\n")),
            };
            if !items.is_empty() {
                non_empty_lines.push(items);
            }
        }
        if non_empty_lines.is_empty() {
            if no_run_if_empty {
                return EvalOutput::simple(0, String::new(), String::new());
            }
            batches.push(template.clone());
        } else {
            for line_group in non_empty_lines.chunks(n_lines) {
                let mut argv = template.clone();
                for items in line_group {
                    argv.extend(items.iter().cloned());
                }
                batches.push(argv);
            }
        }
    } else {
        let items = match parse_xargs_quoted_items(stdin) {
            Ok(v) => v,
            Err(e) => return EvalOutput::simple(1, String::new(), format!("xargs: {e}\n")),
        };
        if items.is_empty() {
            if no_run_if_empty {
                return EvalOutput::simple(0, String::new(), String::new());
            }
            batches.push(template.clone());
        } else {
            let chunk_size = max_args.unwrap_or(items.len()).max(1);
            for chunk in items.chunks(chunk_size) {
                let mut argv = template.clone();
                argv.extend(chunk.iter().cloned());
                batches.push(argv);
            }
        }
    }

    let mut total_out = String::new();
    let mut total_err = String::new();
    let mut exit_code = 0i32;

    for batch_argv in batches {
        if interrupt_flag.load(Ordering::SeqCst) {
            total_err.push_str("Interrupted\n");
            return EvalOutput::simple(130, total_out, total_err);
        }
        let res = run_command_argv(
            session,
            scoped_env.as_deref_mut(),
            &batch_argv,
            "",
            false,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        );
        total_out.push_str(&res.stdout);
        total_err.push_str(&res.stderr);
        if res.exit_code == 130 {
            return EvalOutput::simple(130, total_out, total_err);
        }
        if res.exit_code == 126 || res.exit_code == 127 {
            exit_code = res.exit_code;
            break;
        }
        if res.exit_code == 255 {
            exit_code = 124;
            break;
        }
        if (1..=125).contains(&res.exit_code) {
            exit_code = 123;
        }
    }

    EvalOutput::simple(exit_code, total_out, total_err)
}

fn parse_xargs_delim(raw: &str) -> Option<char> {
    if raw.starts_with('\\') {
        match raw {
            "\\n" => Some('\n'),
            "\\t" => Some('\t'),
            "\\r" => Some('\r'),
            "\\0" => Some('\0'),
            "\\\\" => Some('\\'),
            _ => raw.chars().nth(1),
        }
    } else {
        raw.chars().next()
    }
}

fn split_delim_raw(input: &str, delim: char) -> Vec<String> {
    if input.is_empty() {
        return Vec::new();
    }
    let trimmed = input.strip_suffix(delim).unwrap_or(input);
    if trimmed.is_empty() {
        return Vec::new();
    }
    trimmed.split(delim).map(ToString::to_string).collect()
}

fn parse_xargs_quoted_items(input: &str) -> Result<Vec<String>, String> {
    let mut items = Vec::new();
    let mut cur: Option<String> = None;
    let mut chars = input.chars().peekable();

    while let Some(ch) = chars.next() {
        if ch.is_ascii_whitespace() {
            if let Some(item) = cur.take() {
                items.push(item);
            }
            continue;
        }
        let buf = cur.get_or_insert_with(String::new);
        match ch {
            '\'' => loop {
                match chars.next() {
                    Some('\'') => break,
                    Some(c) => buf.push(c),
                    None => return Err("unterminated single quote".to_string()),
                }
            },
            '"' => loop {
                match chars.next() {
                    Some('"') => break,
                    Some('\\') => match chars.next() {
                        Some(esc) => buf.push(esc),
                        None => return Err("unterminated double quote".to_string()),
                    },
                    Some(c) => buf.push(c),
                    None => return Err("unterminated double quote".to_string()),
                }
            },
            '\\' => {
                if let Some(esc) = chars.next() {
                    buf.push(esc);
                }
            }
            other => buf.push(other),
        }
    }

    if let Some(item) = cur {
        items.push(item);
    }
    Ok(items)
}

#[allow(clippy::too_many_arguments)]
fn eval_timeout(
    session: &mut ShellSession,
    scoped_env: Option<&mut BTreeMap<String, String>>,
    args: &[String],
    stdin: &str,
    has_stdin_input: bool,
    stdout_is_tty: bool,
    allow_live_streaming: bool,
    interrupt_flag: &AtomicBool,
) -> EvalOutput {
    let mut preserve_status = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        if arg == "--" {
            idx += 1;
            break;
        }
        if arg == "--preserve-status" {
            preserve_status = true;
            idx += 1;
            continue;
        }
        if arg == "-k" || arg == "--kill-after" || arg == "-s" || arg == "--signal" {
            idx += 1;
            if idx >= args.len() {
                return EvalOutput::simple(
                    125,
                    String::new(),
                    format!("timeout: option '{arg}' requires an argument\n"),
                );
            }
            if arg == "-k" || arg == "--kill-after" {
                if parse_duration_arg(&args[idx]).is_none() {
                    return EvalOutput::simple(
                        125,
                        String::new(),
                        format!("timeout: invalid time interval '{}'\n", args[idx]),
                    );
                }
            }
            idx += 1;
            continue;
        }
        if let Some(v) = arg
            .strip_prefix("--kill-after=")
            .or_else(|| arg.strip_prefix("-k"))
        {
            if parse_duration_arg(v).is_none() {
                return EvalOutput::simple(
                    125,
                    String::new(),
                    format!("timeout: invalid time interval '{v}'\n"),
                );
            }
            idx += 1;
            continue;
        }
        if arg.starts_with("--signal=") || (arg.starts_with("-s") && arg.len() > 2) {
            idx += 1;
            continue;
        }
        if arg.starts_with('-') && arg.len() > 1 {
            return EvalOutput::simple(
                125,
                String::new(),
                format!("timeout: invalid option '{arg}'\n"),
            );
        }
        break;
    }

    let Some(dur_str) = args.get(idx) else {
        return EvalOutput::simple(125, String::new(), "timeout: missing duration\n".to_string());
    };
    let Some(dur) = parse_duration_arg(dur_str) else {
        return EvalOutput::simple(
            125,
            String::new(),
            format!("timeout: invalid time interval '{dur_str}'\n"),
        );
    };
    let cmd_argv = &args[idx + 1..];
    if cmd_argv.is_empty() {
        return EvalOutput::simple(125, String::new(), "timeout: missing command\n".to_string());
    }

    if dur.is_zero() {
        return run_command_argv(
            session,
            scoped_env,
            cmd_argv,
            stdin,
            has_stdin_input,
            stdout_is_tty,
            allow_live_streaming,
            interrupt_flag,
        );
    }

    let child_flag = AtomicBool::new(interrupt_flag.load(Ordering::SeqCst));
    let timed_out = AtomicBool::new(false);
    let state = (Mutex::new(false), Condvar::new());

    struct TimeoutDoneGuard<'a> {
        state: &'a (Mutex<bool>, Condvar),
    }

    impl Drop for TimeoutDoneGuard<'_> {
        fn drop(&mut self) {
            let (lock, cvar) = self.state;
            let mut done = lock.lock().unwrap_or_else(|e| e.into_inner());
            *done = true;
            cvar.notify_all();
        }
    }

    let mut out = std::thread::scope(|s| {
        let watchdog = s.spawn(|| {
            let (lock, cvar) = &state;
            let deadline = Instant::now() + dur;
            let mut done = lock.lock().unwrap_or_else(|e| e.into_inner());
            while !*done {
                if interrupt_flag.load(Ordering::SeqCst) {
                    child_flag.store(true, Ordering::SeqCst);
                    break;
                }
                let now = Instant::now();
                if now >= deadline {
                    timed_out.store(true, Ordering::SeqCst);
                    child_flag.store(true, Ordering::SeqCst);
                    break;
                }
                let remaining = deadline - now;
                let step = remaining.min(Duration::from_millis(20));
                let (guard, _) = cvar
                    .wait_timeout(done, step)
                    .unwrap_or_else(|e| e.into_inner());
                done = guard;
            }
        });

        let res = {
            let _done_guard = TimeoutDoneGuard { state: &state };
            run_command_argv(
                session,
                scoped_env,
                cmd_argv,
                stdin,
                has_stdin_input,
                stdout_is_tty,
                allow_live_streaming,
                &child_flag,
            )
        };

        let _ = watchdog.join();
        res
    });

    if timed_out.load(Ordering::SeqCst) && !preserve_status {
        out.exit_code = 124;
    }
    out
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
            EvalOutput::simple(
                127,
                String::new(),
                format!("{cmd_name}: command not found (external callback unavailable)\n"),
            ),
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
        EvalOutput::simple(exit_code, stdout, stderr),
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

fn resolve_stream_dest(
    target: &RedirTarget,
    append: bool,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<StreamDest, String> {
    match target {
        RedirTarget::DevNull => Ok(StreamDest::DevNull),
        RedirTarget::File(word) => {
            let raw = expand_word_single(word, session, interrupt_flag)?;
            let resolved = session
                .sandbox
                .resolve_write_path(&session.cwd, &raw)
                .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
            Ok(StreamDest::File {
                path: resolved,
                append,
            })
        }
        RedirTarget::Fd(1) => Ok(StreamDest::CaptureOut),
        RedirTarget::Fd(_) => Ok(StreamDest::CaptureErr),
    }
}

fn resolve_redirections(
    redirections: &[Redirection],
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<(Option<String>, StreamDest, StreamDest), String> {
    let mut input_override: Option<String> = None;
    let mut stdout_dest = StreamDest::CaptureOut;
    let mut stderr_dest = StreamDest::CaptureErr;

    for redir in redirections {
        match redir.kind {
            RedirKind::Input => match &redir.target {
                RedirTarget::DevNull => input_override = Some(String::new()),
                RedirTarget::File(word) => {
                    let raw = expand_word_single(word, session, interrupt_flag)?;
                    let path = session
                        .sandbox
                        .resolve_path(&session.cwd, &raw)
                        .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                    let content = fs::read_to_string(&path)
                        .map_err(|e| format!("vibearbor-shell: {raw}: {e}\n"))?;
                    input_override = Some(content);
                }
                RedirTarget::Fd(_) => {}
            },
            RedirKind::OutputTrunc => {
                let dest = resolve_stream_dest(&redir.target, false, session, interrupt_flag)?;
                truncate_if_file(&dest)?;
                stdout_dest = dest;
            }
            RedirKind::OutputAppend => {
                stdout_dest = resolve_stream_dest(&redir.target, true, session, interrupt_flag)?;
            }
            RedirKind::ErrTrunc => {
                let dest = resolve_stream_dest(&redir.target, false, session, interrupt_flag)?;
                truncate_if_file(&dest)?;
                stderr_dest = dest;
            }
            RedirKind::ErrAppend => {
                stderr_dest = resolve_stream_dest(&redir.target, true, session, interrupt_flag)?;
            }
            RedirKind::BothTrunc => {
                let dest = resolve_stream_dest(&redir.target, false, session, interrupt_flag)?;
                truncate_if_file(&dest)?;
                stdout_dest = dest.clone();
                stderr_dest = dest;
            }
            RedirKind::BothAppend => {
                let dest = resolve_stream_dest(&redir.target, true, session, interrupt_flag)?;
                stdout_dest = dest.clone();
                stderr_dest = dest;
            }
            RedirKind::DupErrToOut => {
                stderr_dest = stdout_dest.clone();
            }
            RedirKind::DupOutToErr => {
                stdout_dest = stderr_dest.clone();
            }
            RedirKind::DupIdentity => {}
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
    let flow = output.flow;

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
                flow,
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
        flow,
    }
}

fn eval_command_subst(
    script: &str,
    session: &ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<(String, i32), String> {
    if session.subst_depth >= MAX_SUBST_DEPTH {
        return Err("vibearbor-shell: command substitution recursion limit exceeded\n".to_string());
    }
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err("Interrupted\n".to_string());
    }
    let lists = parse(script).map_err(|e| format!("vibearbor-shell: {e}\n"))?;
    let mut sub_session = session.clone();
    sub_session.pending_pager = None;
    sub_session.is_tty = false;
    sub_session.subst_depth = session.subst_depth + 1;
    sub_session.loop_depth = 0;
    sub_session.stdin_cursor = None;

    let out = eval_lists(&mut sub_session, &lists, "", false, true, false, interrupt_flag);
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err("Interrupted\n".to_string());
    }
    Ok((out.stdout.trim_end_matches('\n').to_string(), out.exit_code))
}

fn expand_arith_expr(
    expr: &str,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<String, String> {
    if !expr.contains('$') && !expr.contains('`') && !expr.contains('\\') {
        return Ok(expr.to_string());
    }
    let bytes = expr.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(expr.len());
    let mut i = 0;

    while i < len {
        match bytes[i] {
            b'\\' => {
                if i + 1 < len {
                    let next = bytes[i + 1];
                    if matches!(next, b'$' | b'`' | b'\\') {
                        out.push(next as char);
                        i += 2;
                        continue;
                    }
                    if next == b'\n' {
                        i += 2;
                        continue;
                    }
                }
                out.push('\\');
                i += 1;
            }
            b'`' => {
                let (script, next_i) = crate::parser::scan_backtick(expr, i, false)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                let (val, _) = eval_command_subst(&script, session, interrupt_flag)?;
                out.push_str(&val);
                i = next_i;
            }
            b'$' if i + 2 < len && bytes[i + 1] == b'(' && bytes[i + 2] == b'(' => {
                let (inner, next_i) = crate::parser::scan_arith(expr, i + 1, 0)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                let expanded_inner = expand_arith_expr(&inner, session, interrupt_flag)?;
                let val = crate::arith::eval_arith(&expanded_inner, &mut session.env)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                out.push_str(&val.to_string());
                i = next_i;
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'(' => {
                let (script, next_i) = crate::parser::scan_command_subst(expr, i + 1, 0)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                let (val, _) = eval_command_subst(&script, session, interrupt_flag)?;
                out.push_str(&val);
                i = next_i;
            }
            b'$' if i + 1 < len && bytes[i + 1] == b'{' => {
                let mut j = i + 2;
                let mut depth = 1usize;
                while j < len && depth > 0 {
                    match bytes[j] {
                        b'\\' => j = (j + 2).min(len),
                        b'{' => {
                            depth += 1;
                            j += 1;
                        }
                        b'}' => {
                            depth -= 1;
                            if depth == 0 {
                                break;
                            }
                            j += 1;
                        }
                        _ => j += 1,
                    }
                }
                if depth != 0 || j >= len {
                    return Err("vibearbor-shell: unterminated ${...} in arithmetic\n".to_string());
                }
                let braced = &expr[i + 2..j];
                out.push_str(&eval_braced_var(braced, &session.env, session.last_exit_code));
                i = j + 1;
            }
            b'$' if i + 1 < len
                && (matches!(bytes[i + 1], b'?' | b'$' | b'#' | b'@' | b'*' | b'-')
                    || bytes[i + 1].is_ascii_digit()) =>
            {
                let name = (bytes[i + 1] as char).to_string();
                out.push_str(&lookup_var(&name, &session.env, session.last_exit_code));
                i += 2;
            }
            _ => {
                let ch = expr[i..]
                    .chars()
                    .next()
                    .ok_or_else(|| "vibearbor-shell: invalid UTF-8 in arithmetic\n".to_string())?;
                out.push(ch);
                i += ch.len_utf8();
            }
        }
    }

    Ok(out)
}

fn expand_word_single(
    word: &Word,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<String, String> {
    let (val, _) = expand_word_single_with_status(word, session, interrupt_flag)?;
    Ok(val)
}

fn expand_word_single_with_status(
    word: &Word,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<(String, Option<i32>), String> {
    let mut out = String::new();
    let mut last_subst_code = None;
    for part in &word.parts {
        match part {
            WordPart::Literal { text, .. } => out.push_str(text),
            WordPart::Var { name, .. } => {
                out.push_str(&lookup_var(name, &session.env, session.last_exit_code))
            }
            WordPart::BracedVar { expr, .. } => {
                out.push_str(&eval_braced_var(expr, &session.env, session.last_exit_code))
            }
            WordPart::CommandSubst { script, .. } => {
                let (s, code) = eval_command_subst(script, session, interrupt_flag)?;
                out.push_str(&s);
                last_subst_code = Some(code);
            }
            WordPart::Arith { expr, .. } => {
                let expanded_expr = expand_arith_expr(expr, session, interrupt_flag)?;
                let val = crate::arith::eval_arith(&expanded_expr, &mut session.env)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?;
                out.push_str(&val.to_string());
            }
        }
    }

    if !word.quoted && word.tilde_prefix {
        if out == "~" {
            if let Some(home) = session.env.get("HOME") {
                return Ok((home.clone(), last_subst_code));
            }
        } else if let Some(rest) = out.strip_prefix("~/") {
            if let Some(home) = session.env.get("HOME") {
                return Ok((format!("{home}/{rest}"), last_subst_code));
            }
        }
    }

    Ok((out, last_subst_code))
}

pub fn expand_word_to_args(
    word: &Word,
    session: &mut ShellSession,
    interrupt_flag: &AtomicBool,
) -> Result<Vec<String>, String> {
    let mut stream: Vec<(char, bool, bool)> = Vec::new();
    for part in &word.parts {
        match part {
            WordPart::Literal { text, quoted } => {
                let glob_active = !*quoted;
                for ch in text.chars() {
                    stream.push((ch, glob_active, false));
                }
            }
            WordPart::Var { name, quoted } => {
                let val = lookup_var(name, &session.env, session.last_exit_code);
                let active = !*quoted;
                for ch in val.chars() {
                    stream.push((ch, active, active));
                }
            }
            WordPart::BracedVar { expr, quoted } => {
                let val = eval_braced_var(expr, &session.env, session.last_exit_code);
                let active = !*quoted;
                for ch in val.chars() {
                    stream.push((ch, active, active));
                }
            }
            WordPart::CommandSubst { script, quoted } => {
                let (val, _) = eval_command_subst(script, session, interrupt_flag)?;
                let active = !*quoted;
                for ch in val.chars() {
                    stream.push((ch, active, active));
                }
            }
            WordPart::Arith { expr, quoted } => {
                let expanded_expr = expand_arith_expr(expr, session, interrupt_flag)?;
                let val = crate::arith::eval_arith(&expanded_expr, &mut session.env)
                    .map_err(|e| format!("vibearbor-shell: {e}\n"))?
                    .to_string();
                let active = !*quoted;
                for ch in val.chars() {
                    stream.push((ch, active, active));
                }
            }
        }
    }

    // Apply tilde expansion when `~` or `~/...` is unquoted at start.
    if !word.quoted && word.tilde_prefix {
        let is_bare_tilde = stream.len() == 1 && stream[0] == ('~', true, false);
        let is_tilde_slash = stream.len() >= 2
            && stream[0] == ('~', true, false)
            && stream[1].0 == '/';
        if is_bare_tilde || is_tilde_slash {
            if let Some(home) = session.env.get("HOME") {
                let mut replaced: Vec<(char, bool, bool)> =
                    home.chars().map(|c| (c, false, false)).collect();
                replaced.extend_from_slice(&stream[1..]);
                stream = replaced;
            }
        }
    }

    // Word-split unquoted dynamic expansions on ASCII whitespace.
    let mut fields: Vec<Vec<(char, bool)>> = Vec::new();
    let mut current: Option<Vec<(char, bool)>> = None;
    for (ch, glob_active, splittable) in stream {
        if splittable && ch.is_ascii_whitespace() {
            if let Some(field) = current.take() {
                fields.push(field);
            }
        } else {
            current
                .get_or_insert_with(Vec::new)
                .push((ch, glob_active));
        }
    }
    if let Some(field) = current {
        fields.push(field);
    }

    if fields.is_empty() {
        if word.quoted {
            return Ok(vec![String::new()]);
        }
        return Ok(Vec::new());
    }

    let mut result = Vec::new();
    for field in fields {
        let mut expanded = expand_glob_field(&field, &session.cwd, &session.sandbox);
        result.append(&mut expanded);
    }
    Ok(result)
}

fn expand_glob_field(field: &[(char, bool)], cwd: &Path, sandbox: &SandboxPolicy) -> Vec<String> {
    let literal: String = field.iter().map(|&(c, _)| c).collect();
    let has_glob_meta = field
        .iter()
        .any(|&(ch, active)| active && matches!(ch, '*' | '?' | '['));
    if !has_glob_meta {
        return vec![literal];
    }

    let is_abs = field.first().is_some_and(|&(c, _)| c == '/');
    let trailing_slash = field.len() > 1 && field.last().is_some_and(|&(c, _)| c == '/');

    let mut segments: Vec<&[(char, bool)]> = Vec::new();
    let mut seg_start = 0;
    for (idx, &(ch, _)) in field.iter().enumerate() {
        if ch == '/' {
            if idx > seg_start {
                segments.push(&field[seg_start..idx]);
            }
            seg_start = idx + 1;
        }
    }
    if seg_start < field.len() {
        segments.push(&field[seg_start..]);
    }
    if segments.is_empty() {
        return vec![literal];
    }

    let (start_seg_idx, mut candidates): (usize, Vec<(PathBuf, String)>) = if is_abs {
        let prefix_len = segments
            .iter()
            .take_while(|seg| {
                !seg.iter()
                    .any(|&(ch, active)| active && matches!(ch, '*' | '?' | '['))
            })
            .count();
        let prefix_str = if prefix_len == 0 {
            "/".to_string()
        } else {
            let joined: Vec<String> = segments[..prefix_len]
                .iter()
                .map(|seg| seg.iter().map(|&(c, _)| c).collect())
                .collect();
            format!("/{}", joined.join("/"))
        };
        let Ok(resolved) = sandbox.resolve_path(cwd, &prefix_str) else {
            return vec![literal];
        };
        if !resolved.is_dir() || fs::symlink_metadata(&resolved).is_err() {
            return vec![literal];
        }
        (prefix_len, vec![(resolved, prefix_str)])
    } else {
        (0, vec![(cwd.to_path_buf(), String::new())])
    };

    for (offset, seg) in segments[start_seg_idx..].iter().enumerate() {
        let is_last = start_seg_idx + offset + 1 == segments.len();
        let seg_has_glob = seg
            .iter()
            .any(|&(ch, active)| active && matches!(ch, '*' | '?' | '['));
        let seg_str: String = seg.iter().map(|&(c, _)| c).collect();
        let allow_dotfile = seg.first().is_some_and(|&(c, _)| c == '.');
        let mut next_candidates: Vec<(PathBuf, String)> = Vec::new();

        for (cur_dir, cur_disp) in candidates {
            if !seg_has_glob {
                let Ok(resolved) = sandbox.resolve_path(&cur_dir, &seg_str) else {
                    continue;
                };
                if (!is_last || trailing_slash) && !resolved.is_dir() {
                    continue;
                }
                if fs::symlink_metadata(&resolved).is_err() {
                    continue;
                }
                let next_disp = join_glob_display(&cur_disp, &seg_str);
                next_candidates.push((resolved, next_disp));
                continue;
            }

            if !cur_dir.starts_with(&sandbox.root)
                || sandbox.is_protected_db_path(&cur_dir)
                || !cur_dir.is_dir()
            {
                continue;
            }
            let Ok(read_dir) = fs::read_dir(&cur_dir) else {
                continue;
            };
            for entry in read_dir.filter_map(Result::ok) {
                let name = entry.file_name().to_string_lossy().into_owned();
                if name.starts_with('.') && !allow_dotfile {
                    continue;
                }
                if !glob_match_masked(seg, &name) {
                    continue;
                }
                let entry_path = entry.path();
                if sandbox.is_protected_db_path(&entry_path) {
                    continue;
                }
                let Ok(resolved) = sandbox.resolve_path(&cur_dir, &name) else {
                    continue;
                };
                if (!is_last || trailing_slash) && !resolved.is_dir() {
                    continue;
                }
                let next_disp = join_glob_display(&cur_disp, &name);
                next_candidates.push((resolved, next_disp));
            }
        }

        candidates = next_candidates;
        if candidates.is_empty() {
            return vec![literal];
        }
    }

    let mut matches: Vec<String> = candidates
        .into_iter()
        .map(|(_, mut disp)| {
            if trailing_slash && !disp.ends_with('/') {
                disp.push('/');
            }
            disp
        })
        .collect();
    matches.sort();
    matches.dedup();

    if matches.is_empty() {
        vec![literal]
    } else {
        matches
    }
}

fn join_glob_display(prefix: &str, seg: &str) -> String {
    if prefix.is_empty() {
        seg.to_string()
    } else if prefix == "/" {
        format!("/{seg}")
    } else {
        format!("{}/{seg}", prefix.trim_end_matches('/'))
    }
}

fn glob_match_masked(pattern: &[(char, bool)], text: &str) -> bool {
    let t: Vec<char> = text.chars().collect();
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < pattern.len() && pattern[pi] == ('*', true) {
            pi += 1;
            star_pi = Some(pi);
            star_ti = ti;
            continue;
        }
        if pi < pattern.len() && pattern[pi] == ('?', true) {
            pi += 1;
            ti += 1;
            continue;
        }
        if pi < pattern.len() && pattern[pi] == ('[', true) {
            if let Some((matched, next_pi)) = match_masked_glob_class(&pattern[pi..], t[ti]) {
                if matched {
                    pi += next_pi;
                    ti += 1;
                    continue;
                }
            }
        }
        if pi < pattern.len() && pattern[pi].0 == t[ti] {
            pi += 1;
            ti += 1;
            continue;
        }
        if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp;
            continue;
        }
        return false;
    }

    while pi < pattern.len() && pattern[pi] == ('*', true) {
        pi += 1;
    }
    pi == pattern.len()
}

fn match_masked_glob_class(p: &[(char, bool)], ch: char) -> Option<(bool, usize)> {
    let mut i = 1;
    let mut negated = false;
    if i < p.len() && matches!(p[i].0, '!' | '^') {
        negated = true;
        i += 1;
    }
    let mut matched = false;
    let mut first = true;
    while i < p.len() {
        if p[i].0 == ']' && !first {
            return Some((if negated { !matched } else { matched }, i + 1));
        }
        first = false;
        let start = p[i].0;
        i += 1;
        if i + 1 < p.len() && p[i].0 == '-' && p[i + 1].0 != ']' {
            let end = p[i + 1].0;
            i += 2;
            if ch >= start && ch <= end {
                matched = true;
            }
        } else if ch == start {
            matched = true;
        }
    }
    None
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
    } else if let Some(name) = expr.strip_prefix('#') {
        lookup_var(name, env, last_exit_code)
            .chars()
            .count()
            .to_string()
    } else {
        lookup_var(expr, env, last_exit_code)
    }
}
