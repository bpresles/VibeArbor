#ifndef VIBEARBOR_OMP_FFI_H
#define VIBEARBOR_OMP_FFI_H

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

typedef struct {
    int32_t exit_code;
    char *_Nullable stdout_utf8;
    char *_Nullable stderr_utf8;
} VibeArborOmpResult;

const char *_Nonnull vibearbor_omp_natives_version(void);
VibeArborOmpResult vibearbor_omp_hashline_read(
    const char *_Nonnull worktree_root,
    const char *_Nonnull relative_path,
    int32_t start_line,
    int32_t end_line
);
VibeArborOmpResult vibearbor_omp_hashline_apply(
    const char *_Nonnull worktree_root,
    const char *_Nonnull relative_path,
    const char *_Nonnull edits_json
);
VibeArborOmpResult vibearbor_omp_unified_diff(
    const char *_Nonnull old_path,
    const char *_Nonnull old_text,
    const char *_Nonnull new_path,
    const char *_Nonnull new_text
);
VibeArborOmpResult vibearbor_omp_workspace_search(
    const char *_Nonnull worktree_root,
    const char *_Nonnull query,
    uint8_t is_regex,
    int32_t max_results
);
void vibearbor_omp_result_free(VibeArborOmpResult result);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_OMP_FFI_H */
