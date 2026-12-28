#ifndef VIBEARBOR_GIT_FFI_H
#define VIBEARBOR_GIT_FFI_H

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
} VibeArborGitResult;

const char *_Nonnull vibearbor_git_version(void);
VibeArborGitResult vibearbor_git_cli_exec(
    int32_t argc,
    const char *_Nonnull const *_Nonnull argv,
    const char *_Nonnull cwd,
    const char *_Nullable ssh_privkey_pem,
    const char *_Nullable ssh_pubkey,
    const char *_Nullable https_user,
    const char *_Nullable https_token
);
VibeArborGitResult vibearbor_git_status_json(const char *_Nonnull repo_path);
VibeArborGitResult vibearbor_git_diff_json(
    const char *_Nonnull repo_path,
    const char *_Nullable file_path
);
VibeArborGitResult vibearbor_git_worktree_list_json(const char *_Nonnull repo_path);
VibeArborGitResult vibearbor_git_worktree_add(
    const char *_Nonnull repo_path,
    const char *_Nonnull name,
    const char *_Nonnull worktree_path,
    const char *_Nonnull branch,
    uint8_t create_branch
);
VibeArborGitResult vibearbor_git_worktree_remove(
    const char *_Nonnull repo_path,
    const char *_Nonnull name,
    uint8_t force
);
void vibearbor_git_result_free(VibeArborGitResult result);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_GIT_FFI_H */
