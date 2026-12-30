#ifndef VIBEARBOR_BIOME_FFI_H
#define VIBEARBOR_BIOME_FFI_H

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

/**
 * Returns the static Biome native engine version string ("2.6.12-vibearbor-native").
 */
const char *_Nonnull vibearbor_biome_version(void);

/**
 * Checks, lints, and optionally fixes/formats a single source buffer in memory.
 *
 * Returns a heap-allocated JSON string:
 * {"formattedCode":"...","changed":false,"diagnostics":[...],"fixedCount":0,"error":null}
 * Caller must free the returned string with `vibearbor_biome_string_free`.
 */
char *_Nullable vibearbor_biome_check_file(
    const char *_Nonnull source_utf8,
    const char *_Nonnull file_path,
    const char *_Nullable config_json_or_path,
    uint8_t apply_fixes,
    uint8_t unsafe_fixes
);

/**
 * Formats a single source buffer in memory using Biome v2.6.12.
 *
 * Returns a heap-allocated JSON string:
 * {"formattedCode":"...","changed":false,"error":null}
 * Caller must free the returned string with `vibearbor_biome_string_free`.
 */
char *_Nullable vibearbor_biome_format_file(
    const char *_Nonnull source_utf8,
    const char *_Nonnull file_path,
    const char *_Nullable config_json_or_path
);

/**
 * Organizes imports in a single source buffer in memory using Biome's assist/source/organizeImports.
 *
 * Returns a heap-allocated JSON string:
 * {"formattedCode":"...","changed":false,"error":null}
 * Caller must free the returned string with `vibearbor_biome_string_free`.
 */
char *_Nullable vibearbor_biome_organize_imports(
    const char *_Nonnull source_utf8,
    const char *_Nonnull file_path,
    const char *_Nullable config_json_or_path
);

/**
 * Runs Biome check/lint/format/ci over a workspace directory confined strictly to `root_dir`.
 *
 * Returns a heap-allocated JSON string:
 * {"checkedFiles":0,"changedFiles":0,"errorCount":0,"warningCount":0,"diagnostics":[...],"changedPaths":[...],"error":null}
 * Caller must free the returned string with `vibearbor_biome_string_free`.
 */
char *_Nullable vibearbor_biome_check_project(
    const char *_Nonnull root_dir,
    const char *_Nonnull options_json
);

/**
 * Frees a heap-allocated string returned by any `vibearbor_biome_*` function.
 */
void vibearbor_biome_string_free(char *_Nullable ptr);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_BIOME_FFI_H */
