#ifndef VIBEARBOR_FFI_H
#define VIBEARBOR_FFI_H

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
} VibeArborCommandResult;

const char *_Nonnull vibearbor_runtime_version(void);
int32_t vibearbor_runtime_start_http_server(
    uint16_t requested_port,
    const char *_Nonnull root_dir,
    uint8_t allow_lan,
    uint16_t *_Nullable out_bound_port
);
void vibearbor_runtime_stop_http_server(void);
VibeArborCommandResult vibearbor_runtime_exec(
    int32_t argc,
    const char *_Nonnull const *_Nonnull argv,
    const char *_Nullable cwd
);
void vibearbor_command_result_free(VibeArborCommandResult result);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_FFI_H */
