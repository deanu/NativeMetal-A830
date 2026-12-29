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
    bool rt_policy_cache;                // NM_A830_RT_POLICY_CACHE / NM_A840_RT_POLICY_CACHE (default: true)
    bool gen8_fb_skip_first;             // NM_A830_FB_SKIP_FIRST / NM_A840_FB_SKIP_FIRST (default: true)
    bool zero_ddr_memless;               // NM_A830_ZERO_DDR_MEMLESS (default: true)
    bool gmem_linear_load;               // NM_A830_GMEM_LINEAR_LOAD (default: true)
    bool binning_vs;                     // NM_A830_BINNING_VS (default: true)
    bool early_preamble;                 // NM_A830_EARLY_PREAMBLE (default: true)
    bool desc_page_align;                // NATIVE_METAL_DESC_PAGE_ALIGN (default: false)
    bool disable_bindless_skip;          // NATIVE_METAL_DISABLE_BINDLESS_SKIP (default: false)
    bool disable_multi_draw;             // NATIVE_METAL_DISABLE_MULTI_DRAW (default: false)
    bool zero_full_desc_slice;           // NM_V2_ZERO_FULL_DESC_SLICE (default: false)
    bool disable_sync_res_no_inv;        // NATIVE_METAL_DISABLE_SYNC_RES_NO_INV (default: false)
    bool enable_d32fs8_copy;             // NATIVE_METAL_ENABLE_D32FS8_COPY (default: true)
    bool enable_d32fs8_views;            // NATIVE_METAL_ENABLE_D32FS8_VIEWS (default: true)
    bool disable_ss6_indirect_consts;    // NATIVE_METAL_DISABLE_SS6_INDIRECT_CONSTS (default: false)
    bool disable_ubwc;                   // NATIVE_METAL_DISABLE_UBWC (nonzero, default: false)
    bool disable_ubwc_eq1;               // NATIVE_METAL_DISABLE_UBWC == '1' (default: false)
    bool disable_heap_tiled;             // NATIVE_METAL_DISABLE_HEAP_TILED (default: false)
    bool disable_heap_ubwc;              // NATIVE_METAL_DISABLE_HEAP_UBWC (default: false)
    bool disable_heap_storage_ubwc;      // NATIVE_METAL_DISABLE_HEAP_STORAGE_UBWC (default: false)
    bool disable_heap_cs_only_ubwc;      // NATIVE_METAL_DISABLE_HEAP_CS_ONLY_UBWC (default: false)
    bool disable_cs_tpg_spec;            // NATIVE_METAL_DISABLE_CS_TPG_SPEC (default: false)
    bool disable_sds;                    // NM_DISABLE_SDS (default: false)
    bool disable_pass_cache;             // NATIVE_METAL_DISABLE_PASS_CACHE (default: false)
    bool stage_cache_enabled;            // NM_A830_STAGE_CACHE (default: false)
    bool staging_pool_enabled;           // NM_A830_STAGING_POOL (default: true; =0 or NATIVE_METAL_DISABLE_STAGING_POOL=1 disables)
    bool gpu_times_enabled;              // NM_A830_GPU_TIMES (default: false)
    bool lock_iosurface;                 // NM_A830_LOCK_IOSURFACE (default: false)
    bool disable_cpu_tag;                // NM_V2_DISABLE_CPU_TAG (default: false)
    bool disable_managed_nocopy_cpu_tag; // NATIVE_METAL_DISABLE_MANAGED_NOCOPY_CPU_TAG (default: false)
    bool force_sysmem_env;               // NATIVE_METAL_FORCE_SYSMEM (default: false)
    bool force_publish;                  // NATIVE_ADRENO_METAL_FORCE_PUBLISH (default: false)
    bool air_service_env;                // NM_A830_AIR_SERVICE (default: false)
    bool air_service_prewarm;            // NM_A830_AIR_SERVICE_PREWARM (default: true; =0 disables)
    bool gcd_completion;                 // NM_V2_GCD_COMPLETION (default: false)
    bool disable_inline_commit;          // NM_V2_DISABLE_INLINE_COMMIT (default: false)
    bool gl_async_commit;                // NM_V2_GL_ASYNC_COMMIT (default: false)
    bool inline_commit_max_ops_set;      // NM_V2_INLINE_COMMIT_MAX_OPS != NULL
    uint32_t inline_commit_max_ops;      // NM_V2_INLINE_COMMIT_MAX_OPS (default: 1)
    bool present_cpu_sync;               // NATIVE_METAL_PRESENT_CPU_SYNC (default: false)
    bool scheduled_present_opt_in;       // NATIVE_METAL_SCHEDULED_PRESENT (default: false)
    bool post_complete_present;          // NATIVE_METAL_POST_COMPLETE_PRESENT (default: false)
    bool sync_submit;                    // NATIVE_METAL_SYNC_SUBMIT (default: false)
    uint32_t cs_max_per_cb;              // NATIVE_METAL_CS_MAX_PER_CB (default: 0)
    int8_t tier2_argbuf_env;             // NATIVE_METAL_TIER2_ARGBUF (-1 unset, 0 off, 1 on)
    int8_t memoryless_rt_env;            // NM_A830_MEMORYLESS_RT (-1 unset, 0 off, 1 on)
    bool disable_apple3;                 // NM_A830_DISABLE_APPLE3 (default: false)
    int8_t enable_metal3_env;            // NM_V2_ENABLE_METAL3_FAMILY (-1 unset, 0 off, 1 on)
    bool disable_metal3;                 // NM_V2_DISABLE_METAL3_FAMILY (default: false)

    // --- Tri-state Feature / Capability Flags (-1 unset, 0 off, 1 on) ---
    int8_t volatile_purge_env;           // NATIVE_METAL_ENABLE_VOLATILE_PURGE
    int8_t a840_d24s8_env;               // NM_A840_D24S8
    int8_t a840_astc_env;                // NM_A840_ASTC
    int8_t a840_etc2_env;                // NM_A840_ETC2
    int8_t a840_xr10_env;                // NM_A840_XR10
    int8_t a840_ubwc_depth_env;          // NM_A840_UBWC_DEPTH
    int8_t a840_ubwc_tex_env;            // NM_A840_UBWC_TEX
    int8_t a840_shared_ubwc_40_env;      // NM_A840_SHARED_UBWC
    int8_t a840_shared_ubwc_30_env;      // NM_A830_SHARED_UBWC
    int8_t a830_shared_rt_ubwc_env;      // NM_A830_SHARED_RT_UBWC (-1 unset, 0 off, 1 on)
    int8_t a840_msaa8_env;               // NM_A840_MSAA8
    int8_t a840_yuv_env;                 // NM_A840_YUV
    int8_t a840_workingset_env;          // NM_A840_WORKINGSET
    int8_t a840_border_env;              // NM_A840_BORDER
    int8_t realtime_executors_env;       // NM_V2_REALTIME_EXECUTORS
    int8_t iosurface_allow_ro_env;       // NATIVE_METAL_IOSURFACE_ALLOW_RO
    int8_t single_sample_env;            // NATIVE_METAL_SINGLE_SAMPLE

    // --- Numeric & Cache Path Overrides ---
    uint64_t fence_wait_timeout_ns;      // NATIVE_METAL_FENCE_WAIT_TIMEOUT_MS (0 if unset/invalid)
    uint64_t max_pvtmem_mib;             // NATIVE_METAL_MAX_PVTMEM_MIB (0 if unset/out-of-range 32..512)
    uint64_t working_set_mb;             // NATIVE_METAL_WORKING_SET_MB (0 if unset/out-of-range 128..12288)
    uint32_t compiler_workers;           // NATIVE_METAL_COMPILER_WORKERS (valid iff compiler_workers_set)
    bool compiler_workers_set;
    uint64_t air_compiler_idle_ns;       // NATIVE_METAL_AIR_COMPILER_IDLE_MS (default: 10s, 10ms..600s)
    uint32_t air_service_workers;        // NM_A830_AIR_SERVICE_WORKERS (default: 2, range 1..4)
    uint64_t air_service_timeout_ms;     // NM_A830_AIR_SERVICE_TIMEOUT_MS (default: 15000, range 1000..60000)
    double log_slow_submit_ms;           // NATIVE_METAL_LOG_SLOW_SUBMIT_MS (default: 0.0)
    bool disable_seed_cache;             // NATIVE_METAL_DISABLE_SEED_CACHE == '1' (default: false)
    const char *seed_cache_dir;          // NATIVE_METAL_SEED_CACHE_DIR (default: NULL)
    const char *seed_cache_pack;         // NATIVE_METAL_SEED_CACHE_PACK (default: NULL)
    const char *cache_dir;               // NATIVE_METAL_CACHE_DIR (default: NULL)
    const char *dump_cs_dir;             // NATIVE_METAL_DUMP_CS_DIR (default: NULL)
    const char *dump_stitch_dir;         // NATIVE_METAL_DUMP_STITCH_DIR (default: NULL)

    // --- Disk Cache & Boot-Word / NMX Switches (single kern.bootargs sysctl) ---
    bool disk_cache_off_by_boot;         // kern.bootargs: nm-disk-cache=0 (default: false)
    bool disable_disk_cache;             // NATIVE_METAL_DISABLE_DISK_CACHE=1 or nm-disk-cache=0 (default: false)
    bool bo_trim_enabled;                // NATIVE_METAL_DISABLE_BO_TRIM=1 / nm-bo-trim=0 (default: true)
    bool pool_reinit_enabled;            // NATIVE_METAL_DISABLE_POOL_REINIT=1 / nm-pool-reinit=0 (default: true)
    bool rb_drain_enabled;               // NATIVE_METAL_DISABLE_RB_DRAIN=1 / nm-rb-drain=0 (default: true)
    bool signal_fifo_enabled;            // NATIVE_METAL_DISABLE_SIGNAL_FIFO=1 / nm-signal-fifo=0 (default: true)
    bool seal_writes_enabled;            // NATIVE_METAL_DISABLE_SEAL_WRITES=1 / nm-seal-writes=0 (default: true)
    bool capsync_enabled;                // NATIVE_METAL_DISABLE_CAPSYNC=1 / NATIVE_METAL_DISABLE_CAPTURE_SYNC / nm-capsync=0 (default: true)
    uint32_t capsync_skip_fourcc;        // NM_V2_CAPSYNC_SKIP_FOURCC / nm-capsync-skip=<hex> (default: 0)
    bool capskip_enabled;                // NATIVE_METAL_DISABLE_CAPSKIP=1 / nm-capskip=0 (default: true)
    bool shcache_atomic_enabled;         // NM_A830_SHCACHE_ATOMIC=0 disables sandbox pre-probe & NMM3 atomic publish (default: true)

    // --- Diagnostic / Logging Flags (eliminates uncached hot-path getenv) ---
    bool diag_trace;                     // NATIVE_METAL_DIAG_TRACE (default: false)
    uint32_t diag_max_bytes;             // NATIVE_METAL_DIAG_MAX_KB (default: 65536, range 64..16384 KiB)
    const char *diag_log_path;           // NATIVE_METAL_DIAG_LOG (default: NULL)
    bool log_argenc;                     // NM_V2_LOG_ARGENC (default: false)
    bool log_all_submits;                // NATIVE_METAL_LOG_ALL_SUBMITS (default: false)
    bool a830_trace;                     // NM_A830_TRACE (nonzero, default: false)
    bool a830_trace_eq1;                 // NM_A830_TRACE == "1" (default: false)
    bool air_cache_only;                 // NATIVE_METAL_AIR_CACHE_ONLY == '1' (default: false)
    bool diag_sky;                       // NATIVE_METAL_DIAG_SKY (default: false)
    bool log_seed_cache;                 // NATIVE_METAL_LOG_SEED_CACHE (default: false)
    bool log_msaa_pass;                  // NM_V2_LOG_MSAA_PASS == "1" (default: false)
    bool log_fast_sync;                  // NATIVE_METAL_LOG_FAST_SYNC (default: false)
    bool log_cache;                      // NATIVE_METAL_LOG_CACHE (default: false)
    bool log_allocs;                     // NATIVE_METAL_LOG_ALLOCS (default: false)
    bool log_large_stack;                // NATIVE_METAL_LOG_LARGE_STACK (default: false)

    // --- Forensic Override Summary ---
    uint32_t override_count;             // Number of non-default env/bootargs overrides active
} NMV2RuntimeConfig;

// Process-wide read-only configuration global (populated at library load / nm_v2_config_init).
// Hot-path callers use nm_v2_cfg() for a single adrp+ldrb with zero dispatch_once overhead.
NMV2_PRIVATE extern NMV2RuntimeConfig g_nmv2Config;

// Initialize and return the process-wide read-only configuration singleton (thread-safe via dispatch_once).
NMV2_PRIVATE void nm_v2_config_init(void);
NMV2_PRIVATE const NMV2RuntimeConfig *nm_v2_config(void);

// Re-read all environment variables into g_nmv2Config (for host unit tests that mutate env mid-process).
NMV2_PRIVATE void nm_v2_config_reload_for_test(void);

static inline const NMV2RuntimeConfig *nm_v2_cfg(void) {
    return &g_nmv2Config;
}

// Dynamic-capable getters for the 5 switches mutated mid-process by NM_V2_HOST_TEST.
// In production builds these read directly from g_nmv2Config; under NM_V2_HOST_TEST they re-read getenv().
NMV2_PRIVATE int8_t nm_v2_config_realtime_executors_env(void);
NMV2_PRIVATE int8_t nm_v2_config_iosurface_allow_ro_env(void);
NMV2_PRIVATE int8_t nm_v2_config_single_sample_env(void);
NMV2_PRIVATE int8_t nm_v2_config_a840_msaa8_env(void);
NMV2_PRIVATE uint64_t nm_v2_config_air_compiler_idle_ns(void);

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
