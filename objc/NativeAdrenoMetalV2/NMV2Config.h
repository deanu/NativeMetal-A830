// SPDX-License-Identifier: MIT
// NMV2Config.h — Single-point runtime configuration & kern.bootargs cache for NativeAdrenoMetalV2.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NMV2_PRIVATE __attribute__((visibility("hidden")))
#define NMV2_EXPORT  __attribute__((visibility("default")))

typedef struct NMV2RuntimeConfig {
    // --- Hot-path & Policy Flags (parsed once at startup) ---
    bool rt_policy_cache;        // NM_A830_RT_POLICY_CACHE / NM_A840_RT_POLICY_CACHE (default: true)
    bool gen8_fb_skip_first;     // NM_A830_FB_SKIP_FIRST / NM_A840_FB_SKIP_FIRST (default: true)
    bool zero_ddr_memless;       // NM_A830_ZERO_DDR_MEMLESS (default: true)
    bool desc_page_align;        // NATIVE_METAL_DESC_PAGE_ALIGN (default: false)
    bool disable_bindless_skip;  // NATIVE_METAL_DISABLE_BINDLESS_SKIP (default: false)
    bool disable_multi_draw;     // NATIVE_METAL_DISABLE_MULTI_DRAW (default: false)
    bool zero_full_desc_slice;   // NM_V2_ZERO_FULL_DESC_SLICE (default: false)

    // --- Disk Cache & Boot-Word / NMX Switches (single kern.bootargs sysctl) ---
    bool disk_cache_off_by_boot; // kern.bootargs: nm-disk-cache=0 (default: false)
    bool disable_disk_cache;     // NATIVE_METAL_DISABLE_DISK_CACHE=1 or nm-disk-cache=0 (default: false)
    bool bo_trim_enabled;        // NATIVE_METAL_DISABLE_BO_TRIM=1 / nm-bo-trim=0 (default: true)
    bool pool_reinit_enabled;    // NATIVE_METAL_DISABLE_POOL_REINIT=1 / nm-pool-reinit=0 (default: true)
    bool rb_drain_enabled;       // NATIVE_METAL_DISABLE_RB_DRAIN=1 / nm-rb-drain=0 (default: true)
    bool signal_fifo_enabled;    // NATIVE_METAL_DISABLE_SIGNAL_FIFO=1 / nm-signal-fifo=0 (default: true)
    bool seal_writes_enabled;    // NATIVE_METAL_DISABLE_SEAL_WRITES=1 / nm-seal-writes=0 (default: true)
    bool capsync_enabled;        // NATIVE_METAL_DISABLE_CAPSYNC=1 / NATIVE_METAL_DISABLE_CAPTURE_SYNC / nm-capsync=0 (default: true)
    uint32_t capsync_skip_fourcc;// NM_V2_CAPSYNC_SKIP_FOURCC / nm-capsync-skip=<hex> (default: 0)

    // --- Diagnostic / Logging Flags (eliminates uncached hot-path getenv) ---
    bool diag_trace;             // NATIVE_METAL_DIAG_TRACE (default: false)
    uint32_t diag_max_bytes;     // NATIVE_METAL_DIAG_MAX_KB (default: 65536, range 64..16384 KiB)
    const char *diag_log_path;   // NATIVE_METAL_DIAG_LOG (default: NULL)
    bool log_argenc;             // NM_V2_LOG_ARGENC (default: false)
    bool log_all_submits;        // NATIVE_METAL_LOG_ALL_SUBMITS (default: false)
    bool a830_trace;             // NM_A830_TRACE (default: false)
    bool air_cache_only;         // NATIVE_METAL_AIR_CACHE_ONLY (default: false)

    // --- Forensic Override Summary ---
    uint32_t override_count;     // Number of non-default env/bootargs overrides active
} NMV2RuntimeConfig;

// Process-wide read-only configuration global (populated at library load / nm_v2_config_init).
// Hot-path callers use nm_v2_cfg() for a single adrp+ldrb with zero dispatch_once overhead.
NMV2_PRIVATE extern NMV2RuntimeConfig g_nmv2Config;

// Initialize and return the process-wide read-only configuration singleton (thread-safe via dispatch_once).
NMV2_PRIVATE void nm_v2_config_init(void);
NMV2_PRIVATE const NMV2RuntimeConfig *nm_v2_config(void);

static inline const NMV2RuntimeConfig *nm_v2_cfg(void) {
    return &g_nmv2Config;
}

// Cached kern.bootargs helpers (issues sysctlbyname("kern.bootargs") at most once per process).
NMV2_PRIVATE bool nm_v2_bootargs_has_word(const char *word);
NMV2_PRIVATE bool nm_v2_bootargs_get_hex(const char *key_prefix, uint32_t *out_val);

// Helper matching nm_v2_nmx_switch_on(env, offWord) using the cached kern.bootargs buffer.
NMV2_PRIVATE bool nm_v2_config_nmx_switch_on(const char *env_name, const char *off_word);

// Emit a single concise summary line if any non-default override is active (safe to call once at device init).
NMV2_PRIVATE void nm_v2_config_log_overrides(void);

#ifdef __cplusplus
}
#endif
