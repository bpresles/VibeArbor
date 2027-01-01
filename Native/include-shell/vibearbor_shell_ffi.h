#ifndef VIBEARBOR_SHELL_FFI_H
#define VIBEARBOR_SHELL_FFI_H

#include <stdint.h>

#if !defined(__clang__)
#  ifndef _Nonnull
#    define _Nonnull
#  endif
#  ifndef _Nullable
#    define _Nullable
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VibeArborShellHandle VibeArborShellHandle;

typedef struct {
    int32_t exit_code;
    char *_Nullable stdout_utf8;
    char *_Nullable stderr_utf8;
    char *_Nullable cwd_utf8;
} VibeArborShellEvalResult;

typedef struct {
    int32_t exit_code;
    char *_Nullable stdout_utf8;
    char *_Nullable stderr_utf8;
    char *_Nullable cwd_utf8;
    char *_Nullable pager_json_utf8;
} VibeArborShellEvalResultEx;

/**
 * Callback invoked for delegated external commands (git, bun, node, etc.).
 * Any non-NULL strings written to `out_stdout_utf8` or `out_stderr_utf8`
 * MUST be allocated via `vibearbor_shell_alloc_string` so Rust owns both
 * allocation and deallocation cleanly.
 */
typedef int32_t (*VibeArborExternalCmdFn)(
    void *_Nullable context,
    int32_t argc,
    const char *_Nonnull const *_Nonnull argv,
    const char *_Nonnull cwd,
    const char *_Nullable stdin_utf8,
    char *_Nullable *_Nonnull out_stdout_utf8,
    char *_Nullable *_Nonnull out_stderr_utf8
);

const char *_Nonnull vibearbor_shell_version(void);
VibeArborShellHandle *_Nullable vibearbor_shell_create(
    const char *_Nonnull initial_cwd,
    const char *_Nullable env_json,
    VibeArborExternalCmdFn _Nullable ext_cb,
    void *_Nullable ext_ctx
);
void vibearbor_shell_destroy(VibeArborShellHandle *_Nullable handle);
VibeArborShellEvalResult vibearbor_shell_eval(
    VibeArborShellHandle *_Nullable handle,
    const char *_Nonnull command_line
);
VibeArborShellEvalResultEx vibearbor_shell_eval_ex(
    VibeArborShellHandle *_Nullable handle,
    const char *_Nonnull command_line,
    uint8_t is_tty,
    uint16_t term_cols,
    uint16_t term_rows
);
void vibearbor_shell_interrupt(VibeArborShellHandle *_Nullable handle);
uint8_t vibearbor_shell_external_allows_streaming(const VibeArborShellHandle *_Nullable handle);
uint8_t vibearbor_shell_external_stdout_is_tty(const VibeArborShellHandle *_Nullable handle);
uint8_t vibearbor_shell_external_no_color(const VibeArborShellHandle *_Nullable handle);
uint16_t vibearbor_shell_external_term_cols(const VibeArborShellHandle *_Nullable handle);
uint8_t vibearbor_shell_external_pager_policy(const VibeArborShellHandle *_Nullable handle);
void vibearbor_shell_external_request_pager(const VibeArborShellHandle *_Nullable handle);
void vibearbor_shell_eval_result_free(VibeArborShellEvalResult result);
void vibearbor_shell_eval_result_ex_free(VibeArborShellEvalResultEx result);
char *_Nullable vibearbor_shell_alloc_string(const char *_Nonnull s);
void vibearbor_shell_free_string(char *_Nullable s);

/**
 * Pure-Rust RTK (Rust Token Killer) output compressor for LLM consumption.
 * Returns a NUL-terminated JSON string:
 * `{"output":"...","rawChars":...,"compressedChars":...,"estimatedTokensSaved":...,"applied":true|false,"rule":"..."}`
 * Freed via `vibearbor_shell_free_string`.
 */
char *_Nullable vibearbor_shell_rtk_compress(
    const char *_Nullable command_utf8,
    const char *_Nullable output_utf8,
    uint32_t max_chars,
    uint8_t force_enable
);
uint8_t vibearbor_shell_rtk_is_enabled(void);
void vibearbor_shell_rtk_set_enabled(uint8_t enabled);
void vibearbor_shell_rtk_set_stats_path(const char *_Nullable path_utf8);
char *_Nullable vibearbor_shell_rtk_stats_json(void);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_SHELL_FFI_H */
