// SPDX-License-Identifier: MIT
// NMV2Config.mm — Single-point runtime configuration & kern.bootargs cache for NativeAdrenoMetalV2.

#import "NMV2Config.h"

#include <dispatch/dispatch.h>
#include <os/log.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

namespace {

static char g_bootargs[2048] = {0};
static bool g_bootargs_ok = false;
static char g_override_summary[2048] = {0};

static void nm_v2_load_bootargs_once(void) {
    static dispatch_once_t sBootOnce;
    dispatch_once(&sBootOnce, ^{
        size_t len = sizeof(g_bootargs) - 1;
        if (sysctlbyname("kern.bootargs", g_bootargs, &len, nullptr, 0) == 0) {
            g_bootargs[(len < sizeof(g_bootargs)) ? len : (sizeof(g_bootargs) - 1)] = '\0';
            g_bootargs_ok = true;
        } else {
            g_bootargs[0] = '\0';
            g_bootargs_ok = false;
        }
    });
}

static bool nm_v2_env_is_one(const char *name) {
    const char *e = getenv(name);
    return (e != nullptr && e[0] == '1');
}

static bool nm_v2_env_is_exact_one(const char *name) {
    const char *e = getenv(name);
    return (e != nullptr && strcmp(e, "1") == 0);
}

static bool nm_v2_env_is_nonzero(const char *name) {
    const char *e = getenv(name);
    return (e != nullptr && e[0] != '\0' && e[0] != '0');
}

static bool nm_v2_env_is_present(const char *name) {
    return getenv(name) != nullptr;
}

static const char *nm_v2_env_nonempty(const char *name) {
    const char *e = getenv(name);
    return (e != nullptr && e[0] != '\0') ? e : nullptr;
}

static int8_t nm_v2_env_tristate_first_char(const char *name) {
    const char *e = getenv(name);
    if (!e || e[0] == '\0') return -1;
    return (e[0] != '0') ? 1 : 0;
}

static int8_t nm_v2_env_tristate_strcmp0(const char *name) {
    const char *e = getenv(name);
    if (!e || e[0] == '\0') return -1;
    return (strcmp(e, "0") != 0) ? 1 : 0;
}

static int8_t nm_v2_env_tristate_01(const char *name) {
    const char *e = getenv(name);
    if (!e) return -1;
    if (e[0] == '1') return 1;
    if (e[0] == '0') return 0;
    return -1;
}

static uint64_t nm_v2_parse_air_compiler_idle_ns(void) {
    const char *env = getenv("NATIVE_METAL_AIR_COMPILER_IDLE_MS");
    if (env && env[0] != '\0') {
        char *endp = nullptr;
        unsigned long long ms = strtoull(env, &endp, 10);
        if (endp && endp != env && ms >= 10ULL && ms <= 600000ULL) {
            return ms * 1000ULL * 1000ULL;
        }
    }
    return 10000ULL * 1000ULL * 1000ULL;
}

static void nm_v2_append_override(size_t &pos, uint32_t &count, const char *tag) {
    count++;
    if (pos >= sizeof(g_override_summary) - 1) return;
    int n = snprintf(g_override_summary + pos, sizeof(g_override_summary) - pos,
                     "%s%s", (pos > 0 ? " " : ""), tag);
    if (n > 0) {
        size_t adv = (size_t)n;
        pos = (pos + adv < sizeof(g_override_summary)) ? (pos + adv) : (sizeof(g_override_summary) - 1);
    }
}

static void nm_v2_config_populate(void) {
    nm_v2_load_bootargs_once();

    size_t pos = 0;
    uint32_t overrides = 0;
    g_override_summary[0] = '\0';
    NMV2RuntimeConfig c{};

    // --- Hot-path & Policy Flags ---
    {
        const char *e30 = getenv("NM_A830_RT_POLICY_CACHE");
        const char *e40 = getenv("NM_A840_RT_POLICY_CACHE");
        c.rt_policy_cache = !((e30 && e30[0] == '0') || (e40 && e40[0] == '0'));
        if (!c.rt_policy_cache) nm_v2_append_override(pos, overrides, "rt_policy_cache=0");
    }
    {
        const char *e30 = getenv("NM_A830_FB_SKIP_FIRST");
        const char *e40 = getenv("NM_A840_FB_SKIP_FIRST");
        c.gen8_fb_skip_first = !((e30 && e30[0] == '0') || (e40 && e40[0] == '0'));
        if (!c.gen8_fb_skip_first) nm_v2_append_override(pos, overrides, "fb_skip_first=0");
    }
    {
        const char *e = getenv("NM_A830_ZERO_DDR_MEMLESS");
        c.zero_ddr_memless = !(e && e[0] == '0' && e[1] == '\0');
        if (!c.zero_ddr_memless) nm_v2_append_override(pos, overrides, "zero_ddr_memless=0");
    }
    {
        const char *e = getenv("NM_A830_GMEM_LINEAR_LOAD");
        c.gmem_linear_load = !(e && e[0] == '0' && e[1] == '\0');
        if (!c.gmem_linear_load) nm_v2_append_override(pos, overrides, "gmem_linear_load=0");
    }
    {
        const char *e = getenv("NM_A830_BINNING_VS");
        c.binning_vs = !(e && e[0] == '0' && e[1] == '\0');
        if (!c.binning_vs) nm_v2_append_override(pos, overrides, "binning_vs=0");
    }
    {
        const char *e = getenv("NM_A830_EARLY_PREAMBLE");
        const char *d = getenv("NM_AIR_DISABLE_EARLY_PREAMBLE");
        c.early_preamble = !((e && e[0] == '0' && e[1] == '\0') ||
                             (d && d[0] != '\0' && d[0] != '0') ||
                             nm_v2_bootargs_has_word("nm-early-preamble=0"));
        if (!c.early_preamble) nm_v2_append_override(pos, overrides, "early_preamble=0");
    }

    c.desc_page_align = nm_v2_env_is_nonzero("NATIVE_METAL_DESC_PAGE_ALIGN");
    if (c.desc_page_align) nm_v2_append_override(pos, overrides, "desc_page_align=1");

    c.disable_bindless_skip = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_BINDLESS_SKIP");
    if (c.disable_bindless_skip) nm_v2_append_override(pos, overrides, "disable_bindless_skip=1");

    c.disable_multi_draw = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_MULTI_DRAW");
    if (c.disable_multi_draw) nm_v2_append_override(pos, overrides, "disable_multi_draw=1");

    c.zero_full_desc_slice = nm_v2_env_is_nonzero("NM_V2_ZERO_FULL_DESC_SLICE");
    if (c.zero_full_desc_slice) nm_v2_append_override(pos, overrides, "zero_full_desc_slice=1");

    c.disable_sync_res_no_inv = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_SYNC_RES_NO_INV");
    if (c.disable_sync_res_no_inv) nm_v2_append_override(pos, overrides, "disable_sync_res_no_inv=1");

    {
        const char *v = getenv("NATIVE_METAL_ENABLE_D32FS8_COPY");
        c.enable_d32fs8_copy = (!v || !v[0] || v[0] != '0');
        if (!c.enable_d32fs8_copy) nm_v2_append_override(pos, overrides, "d32fs8_copy=0");
    }
    {
        const char *v = getenv("NATIVE_METAL_ENABLE_D32FS8_VIEWS");
        c.enable_d32fs8_views = (!v || !v[0] || v[0] != '0');
        if (!c.enable_d32fs8_views) nm_v2_append_override(pos, overrides, "d32fs8_views=0");
    }

    c.disable_ss6_indirect_consts = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_SS6_INDIRECT_CONSTS");
    if (c.disable_ss6_indirect_consts) nm_v2_append_override(pos, overrides, "disable_ss6_indirect_consts=1");

    c.disable_ubwc = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_UBWC");
    c.disable_ubwc_eq1 = nm_v2_env_is_one("NATIVE_METAL_DISABLE_UBWC");
    if (c.disable_ubwc) nm_v2_append_override(pos, overrides, "disable_ubwc=1");

    c.disable_heap_tiled = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_HEAP_TILED");
    if (c.disable_heap_tiled) nm_v2_append_override(pos, overrides, "disable_heap_tiled=1");

    c.disable_heap_ubwc = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_HEAP_UBWC");
    if (c.disable_heap_ubwc) nm_v2_append_override(pos, overrides, "disable_heap_ubwc=1");

    c.disable_heap_storage_ubwc = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_HEAP_STORAGE_UBWC");
    if (c.disable_heap_storage_ubwc) nm_v2_append_override(pos, overrides, "disable_heap_storage_ubwc=1");

    c.disable_heap_cs_only_ubwc = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_HEAP_CS_ONLY_UBWC");
    if (c.disable_heap_cs_only_ubwc) nm_v2_append_override(pos, overrides, "disable_heap_cs_only_ubwc=1");

    c.disable_cs_tpg_spec = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_CS_TPG_SPEC");
    if (c.disable_cs_tpg_spec) nm_v2_append_override(pos, overrides, "disable_cs_tpg_spec=1");

    c.disable_sds = nm_v2_env_is_one("NM_DISABLE_SDS");
    if (c.disable_sds) nm_v2_append_override(pos, overrides, "disable_sds=1");

    c.disable_pass_cache = nm_v2_env_is_one("NATIVE_METAL_DISABLE_PASS_CACHE");
    if (c.disable_pass_cache) nm_v2_append_override(pos, overrides, "disable_pass_cache=1");

    c.stage_cache_enabled = nm_v2_env_is_exact_one("NM_A830_STAGE_CACHE");
    if (c.stage_cache_enabled) nm_v2_append_override(pos, overrides, "stage_cache=1");

    {
        const int8_t pool_env = nm_v2_env_tristate_first_char("NM_A830_STAGING_POOL");
        const bool legacy_off = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_STAGING_POOL");
        c.staging_pool_enabled = (pool_env >= 0) ? (pool_env != 0) : !legacy_off;
        if (!c.staging_pool_enabled) nm_v2_append_override(pos, overrides, "staging_pool=0");
    }

    c.gpu_times_enabled = nm_v2_env_is_exact_one("NM_A830_GPU_TIMES");
    if (c.gpu_times_enabled) nm_v2_append_override(pos, overrides, "gpu_times=1");

    c.lock_iosurface = nm_v2_env_is_one("NM_A830_LOCK_IOSURFACE");
    if (c.lock_iosurface) nm_v2_append_override(pos, overrides, "lock_iosurface=1");

    c.disable_cpu_tag = nm_v2_env_is_one("NM_V2_DISABLE_CPU_TAG");
    if (c.disable_cpu_tag) nm_v2_append_override(pos, overrides, "disable_cpu_tag=1");

    c.disable_managed_nocopy_cpu_tag = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_MANAGED_NOCOPY_CPU_TAG");
    if (c.disable_managed_nocopy_cpu_tag) nm_v2_append_override(pos, overrides, "disable_managed_nocopy_cpu_tag=1");

    c.force_sysmem_env = nm_v2_env_is_one("NATIVE_METAL_FORCE_SYSMEM");
    if (c.force_sysmem_env) nm_v2_append_override(pos, overrides, "force_sysmem=1");

    c.force_publish = nm_v2_env_is_one("NATIVE_ADRENO_METAL_FORCE_PUBLISH");
    if (c.force_publish) nm_v2_append_override(pos, overrides, "force_publish=1");

    c.air_service_env = nm_v2_env_is_exact_one("NM_A830_AIR_SERVICE");
    if (c.air_service_env) nm_v2_append_override(pos, overrides, "air_service=1");

    {
        const char *e = getenv("NM_A830_AIR_SERVICE_PREWARM");
        c.air_service_prewarm = !(e && e[0] == '0' && e[1] == '\0');
        if (!c.air_service_prewarm) nm_v2_append_override(pos, overrides, "air_service_prewarm=0");
    }

    c.gcd_completion = nm_v2_env_is_one("NM_V2_GCD_COMPLETION");
    if (c.gcd_completion) nm_v2_append_override(pos, overrides, "gcd_completion=1");

    c.disable_inline_commit = nm_v2_env_is_one("NM_V2_DISABLE_INLINE_COMMIT");
    if (c.disable_inline_commit) nm_v2_append_override(pos, overrides, "disable_inline_commit=1");

    c.gl_async_commit = nm_v2_env_is_one("NM_V2_GL_ASYNC_COMMIT");
    if (c.gl_async_commit) nm_v2_append_override(pos, overrides, "gl_async_commit=1");

    {
        const char *e = getenv("NM_V2_INLINE_COMMIT_MAX_OPS");
        c.inline_commit_max_ops_set = (e != nullptr);
        c.inline_commit_max_ops = (e && e[0] != '\0') ? (uint32_t)strtoul(e, nullptr, 10) : 1u;
        if (c.inline_commit_max_ops_set) nm_v2_append_override(pos, overrides, "inline_commit_max_ops=set");
    }

    c.present_cpu_sync = nm_v2_env_is_one("NATIVE_METAL_PRESENT_CPU_SYNC");
    if (c.present_cpu_sync) nm_v2_append_override(pos, overrides, "present_cpu_sync=1");

    c.scheduled_present_opt_in = nm_v2_env_is_one("NATIVE_METAL_SCHEDULED_PRESENT");
    if (c.scheduled_present_opt_in) nm_v2_append_override(pos, overrides, "scheduled_present=1");

    c.post_complete_present = nm_v2_env_is_one("NATIVE_METAL_POST_COMPLETE_PRESENT");
    if (c.post_complete_present) nm_v2_append_override(pos, overrides, "post_complete_present=1");

    c.sync_submit = nm_v2_env_is_nonzero("NATIVE_METAL_SYNC_SUBMIT");
    if (c.sync_submit) nm_v2_append_override(pos, overrides, "sync_submit=1");

    {
        const char *e = nm_v2_env_nonempty("NATIVE_METAL_CS_MAX_PER_CB");
        c.cs_max_per_cb = e ? (uint32_t)strtoul(e, nullptr, 10) : 0u;
        if (c.cs_max_per_cb > 0u) nm_v2_append_override(pos, overrides, "cs_max_per_cb!=0");
    }

    c.tier2_argbuf_env = nm_v2_env_tristate_first_char("NATIVE_METAL_TIER2_ARGBUF");
    if (c.tier2_argbuf_env >= 0) {
        nm_v2_append_override(pos, overrides, c.tier2_argbuf_env ? "tier2_argbuf=1" : "tier2_argbuf=0");
    }

    c.memoryless_rt_env = nm_v2_env_tristate_first_char("NM_A830_MEMORYLESS_RT");
    if (c.memoryless_rt_env >= 0) {
        nm_v2_append_override(pos, overrides, c.memoryless_rt_env ? "memoryless_rt=1" : "memoryless_rt=0");
    }

    c.disable_apple3 = nm_v2_env_is_nonzero("NM_A830_DISABLE_APPLE3");
    if (c.disable_apple3) nm_v2_append_override(pos, overrides, "disable_apple3=1");

    c.enable_metal3_env = nm_v2_env_tristate_first_char("NM_V2_ENABLE_METAL3_FAMILY");
    if (c.enable_metal3_env >= 0) {
        nm_v2_append_override(pos, overrides, c.enable_metal3_env ? "metal3=1" : "metal3=0");
    }

    c.disable_metal3 = nm_v2_env_is_nonzero("NM_V2_DISABLE_METAL3_FAMILY");
    if (c.disable_metal3) nm_v2_append_override(pos, overrides, "disable_metal3=1");

    // --- Tri-state Feature / Capability Flags ---
    c.volatile_purge_env = nm_v2_env_tristate_first_char("NATIVE_METAL_ENABLE_VOLATILE_PURGE");
    if (c.volatile_purge_env >= 0) nm_v2_append_override(pos, overrides, c.volatile_purge_env ? "volatile_purge=1" : "volatile_purge=0");

    c.a840_d24s8_env = nm_v2_env_tristate_first_char("NM_A840_D24S8");
    if (c.a840_d24s8_env >= 0) nm_v2_append_override(pos, overrides, c.a840_d24s8_env ? "a840_d24s8=1" : "a840_d24s8=0");

    c.a840_astc_env = nm_v2_env_tristate_first_char("NM_A840_ASTC");
    if (c.a840_astc_env >= 0) nm_v2_append_override(pos, overrides, c.a840_astc_env ? "a840_astc=1" : "a840_astc=0");

    c.a840_etc2_env = nm_v2_env_tristate_first_char("NM_A840_ETC2");
    if (c.a840_etc2_env >= 0) nm_v2_append_override(pos, overrides, c.a840_etc2_env ? "a840_etc2=1" : "a840_etc2=0");

    c.a840_xr10_env = nm_v2_env_tristate_first_char("NM_A840_XR10");
    if (c.a840_xr10_env >= 0) nm_v2_append_override(pos, overrides, c.a840_xr10_env ? "a840_xr10=1" : "a840_xr10=0");

    c.a840_ubwc_depth_env = nm_v2_env_tristate_first_char("NM_A840_UBWC_DEPTH");
    if (c.a840_ubwc_depth_env >= 0) nm_v2_append_override(pos, overrides, c.a840_ubwc_depth_env ? "a840_ubwc_depth=1" : "a840_ubwc_depth=0");

    c.a840_ubwc_tex_env = nm_v2_env_tristate_first_char("NM_A840_UBWC_TEX");
    if (c.a840_ubwc_tex_env >= 0) nm_v2_append_override(pos, overrides, c.a840_ubwc_tex_env ? "a840_ubwc_tex=1" : "a840_ubwc_tex=0");

    c.a840_shared_ubwc_40_env = nm_v2_env_tristate_first_char("NM_A840_SHARED_UBWC");
    if (c.a840_shared_ubwc_40_env >= 0) nm_v2_append_override(pos, overrides, c.a840_shared_ubwc_40_env ? "a840_shared_ubwc=1" : "a840_shared_ubwc=0");

    c.a840_shared_ubwc_30_env = nm_v2_env_tristate_first_char("NM_A830_SHARED_UBWC");
    if (c.a840_shared_ubwc_30_env >= 0) nm_v2_append_override(pos, overrides, c.a840_shared_ubwc_30_env ? "a830_shared_ubwc=1" : "a830_shared_ubwc=0");

    c.a830_shared_rt_ubwc_env = nm_v2_env_tristate_first_char("NM_A830_SHARED_RT_UBWC");
    if (c.a830_shared_rt_ubwc_env >= 0) nm_v2_append_override(pos, overrides, c.a830_shared_rt_ubwc_env ? "a830_shared_rt_ubwc=1" : "a830_shared_rt_ubwc=0");

    c.a840_msaa8_env = nm_v2_env_tristate_strcmp0("NM_A840_MSAA8");
    if (c.a840_msaa8_env >= 0) nm_v2_append_override(pos, overrides, c.a840_msaa8_env ? "a840_msaa8=1" : "a840_msaa8=0");

    c.a840_yuv_env = nm_v2_env_tristate_first_char("NM_A840_YUV");
    if (c.a840_yuv_env >= 0) nm_v2_append_override(pos, overrides, c.a840_yuv_env ? "a840_yuv=1" : "a840_yuv=0");

    c.a840_workingset_env = nm_v2_env_tristate_first_char("NM_A840_WORKINGSET");
    if (c.a840_workingset_env >= 0) nm_v2_append_override(pos, overrides, c.a840_workingset_env ? "a840_workingset=1" : "a840_workingset=0");

    c.a840_border_env = nm_v2_env_tristate_first_char("NM_A840_BORDER");
    if (c.a840_border_env >= 0) nm_v2_append_override(pos, overrides, c.a840_border_env ? "a840_border=1" : "a840_border=0");

    c.realtime_executors_env = nm_v2_env_tristate_01("NM_V2_REALTIME_EXECUTORS");
    if (c.realtime_executors_env >= 0) nm_v2_append_override(pos, overrides, c.realtime_executors_env ? "rt_exec=1" : "rt_exec=0");

    c.iosurface_allow_ro_env = nm_v2_env_tristate_first_char("NATIVE_METAL_IOSURFACE_ALLOW_RO");
    if (c.iosurface_allow_ro_env >= 0) nm_v2_append_override(pos, overrides, c.iosurface_allow_ro_env ? "iosurface_ro=1" : "iosurface_ro=0");

    c.single_sample_env = nm_v2_env_tristate_strcmp0("NATIVE_METAL_SINGLE_SAMPLE");
    if (c.single_sample_env >= 0) nm_v2_append_override(pos, overrides, c.single_sample_env ? "single_sample=1" : "single_sample=0");

    // --- Numeric & Cache Path Overrides ---
    {
        const char *env = nm_v2_env_nonempty("NATIVE_METAL_FENCE_WAIT_TIMEOUT_MS");
        if (env) {
            char *endp = nullptr;
            unsigned long long ms = strtoull(env, &endp, 10);
            if (endp && endp != env && ms > 0ULL) {
                if (ms < 1000ULL) ms = 1000ULL;
                if (ms > 120000ULL) ms = 120000ULL;
                c.fence_wait_timeout_ns = ms * 1000000ULL;
                nm_v2_append_override(pos, overrides, "fence_timeout_ms=set");
            }
        }
    }
    {
        const char *e = nm_v2_env_nonempty("NATIVE_METAL_MAX_PVTMEM_MIB");
        if (e) {
            const unsigned long long mib = strtoull(e, nullptr, 10);
            if (mib >= 32ULL && mib <= 512ULL) {
                c.max_pvtmem_mib = mib;
                nm_v2_append_override(pos, overrides, "max_pvtmem_mib=set");
            }
        }
    }
    {
        const char *e = nm_v2_env_nonempty("NATIVE_METAL_WORKING_SET_MB");
        if (e) {
            const unsigned long long mb = strtoull(e, nullptr, 10);
            if (mb >= 128ULL && mb <= 12288ULL) {
                c.working_set_mb = mb;
                nm_v2_append_override(pos, overrides, "working_set_mb=set");
            }
        }
    }
    {
        const char *env = nm_v2_env_nonempty("NATIVE_METAL_COMPILER_WORKERS");
        if (env) {
            char *end = nullptr;
            const unsigned long parsed = strtoul(env, &end, 10);
            if (end && end != env) {
                c.compiler_workers = (uint32_t)parsed;
                c.compiler_workers_set = true;
                nm_v2_append_override(pos, overrides, "compiler_workers=set");
            }
        }
    }
    c.air_compiler_idle_ns = nm_v2_parse_air_compiler_idle_ns();
    if (c.air_compiler_idle_ns != 10000ULL * 1000ULL * 1000ULL) {
        nm_v2_append_override(pos, overrides, "air_idle_ms=set");
    }
    c.air_service_workers = 2u;
    {
        const char *env = nm_v2_env_nonempty("NM_A830_AIR_SERVICE_WORKERS");
        if (env) {
            char *endp = nullptr;
            unsigned long w = strtoul(env, &endp, 10);
            if (endp && endp != env && w >= 1ul) {
                if (w > 4ul) w = 4ul;
                c.air_service_workers = (uint32_t)w;
                if (c.air_service_workers != 2u) {
                    nm_v2_append_override(pos, overrides, "air_service_workers=set");
                }
            }
        }
    }
    c.air_service_timeout_ms = 15000ULL;
    {
        const char *env = nm_v2_env_nonempty("NM_A830_AIR_SERVICE_TIMEOUT_MS");
        if (env) {
            char *endp = nullptr;
            unsigned long long ms = strtoull(env, &endp, 10);
            if (endp && endp != env && ms >= 1000ULL) {
                if (ms > 60000ULL) ms = 60000ULL;
                c.air_service_timeout_ms = ms;
                if (c.air_service_timeout_ms != 15000ULL) {
                    nm_v2_append_override(pos, overrides, "air_service_timeout_ms=set");
                }
            }
        }
    }
    {
        const char *e = nm_v2_env_nonempty("NATIVE_METAL_LOG_SLOW_SUBMIT_MS");
        c.log_slow_submit_ms = e ? strtod(e, nullptr) : 0.0;
        if (c.log_slow_submit_ms > 0.0) nm_v2_append_override(pos, overrides, "log_slow_submit_ms!=0");
    }

    c.disable_seed_cache = nm_v2_env_is_one("NATIVE_METAL_DISABLE_SEED_CACHE");
    if (c.disable_seed_cache) nm_v2_append_override(pos, overrides, "disable_seed_cache=1");

    c.seed_cache_dir = nm_v2_env_nonempty("NATIVE_METAL_SEED_CACHE_DIR");
    if (c.seed_cache_dir) nm_v2_append_override(pos, overrides, "seed_cache_dir=set");

    c.seed_cache_pack = nm_v2_env_nonempty("NATIVE_METAL_SEED_CACHE_PACK");
    if (c.seed_cache_pack) nm_v2_append_override(pos, overrides, "seed_cache_pack=set");

    c.cache_dir = nm_v2_env_nonempty("NATIVE_METAL_CACHE_DIR");
    if (c.cache_dir) nm_v2_append_override(pos, overrides, "cache_dir=set");

    c.dump_cs_dir = nm_v2_env_nonempty("NATIVE_METAL_DUMP_CS_DIR");
    if (c.dump_cs_dir) nm_v2_append_override(pos, overrides, "dump_cs_dir=set");

    c.dump_stitch_dir = nm_v2_env_nonempty("NATIVE_METAL_DUMP_STITCH_DIR");
    if (c.dump_stitch_dir) nm_v2_append_override(pos, overrides, "dump_stitch_dir=set");

    // --- Disk Cache & Boot-Word / NMX Switches ---
    c.disk_cache_off_by_boot = nm_v2_bootargs_has_word("nm-disk-cache=0");
    c.disable_disk_cache = nm_v2_env_is_one("NATIVE_METAL_DISABLE_DISK_CACHE") || c.disk_cache_off_by_boot;
    if (c.disable_disk_cache) nm_v2_append_override(pos, overrides, "disk_cache=0");

    c.bo_trim_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_BO_TRIM", "nm-bo-trim=0");
    if (!c.bo_trim_enabled) nm_v2_append_override(pos, overrides, "bo_trim=0");

    c.pool_reinit_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_POOL_REINIT", "nm-pool-reinit=0");
    if (!c.pool_reinit_enabled) nm_v2_append_override(pos, overrides, "pool_reinit=0");

    c.rb_drain_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_RB_DRAIN", "nm-rb-drain=0");
    if (!c.rb_drain_enabled) nm_v2_append_override(pos, overrides, "rb_drain=0");

    c.signal_fifo_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_SIGNAL_FIFO", "nm-signal-fifo=0");
    if (!c.signal_fifo_enabled) nm_v2_append_override(pos, overrides, "signal_fifo=0");

    c.seal_writes_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_SEAL_WRITES", "nm-seal-writes=0");
    if (!c.seal_writes_enabled) nm_v2_append_override(pos, overrides, "seal_writes=0");

    {
        const bool oldDis = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_CAPTURE_SYNC");
        c.capsync_enabled = !oldDis && nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_CAPSYNC", "nm-capsync=0");
        if (!c.capsync_enabled) nm_v2_append_override(pos, overrides, "capsync=0");
    }
    {
        const char *e = getenv("NM_V2_CAPSYNC_SKIP_FOURCC");
        uint32_t skip = 0;
        if (e && e[0] != '\0') {
            skip = (uint32_t)strtoul(e, nullptr, 16);
        } else {
            (void)nm_v2_bootargs_get_hex("nm-capsync-skip=", &skip);
        }
        c.capsync_skip_fourcc = skip;
        if (skip != 0u) nm_v2_append_override(pos, overrides, "capsync_skip_fourcc!=0");
    }
    c.capskip_enabled = nm_v2_config_nmx_switch_on("NATIVE_METAL_DISABLE_CAPSKIP", "nm-capskip=0");
    if (!c.capskip_enabled) nm_v2_append_override(pos, overrides, "capskip=0");
    c.shcache_atomic_enabled = (nm_v2_env_tristate_first_char("NM_A830_SHCACHE_ATOMIC") != 0);
    if (!c.shcache_atomic_enabled) nm_v2_append_override(pos, overrides, "shcache_atomic=0");

    // --- Diagnostic / Logging Flags ---
    c.diag_trace = nm_v2_env_is_nonzero("NATIVE_METAL_DIAG_TRACE");
    if (c.diag_trace) nm_v2_append_override(pos, overrides, "diag_trace=1");

    {
        uint32_t maxBytes = 65536u;
        const char *e = getenv("NATIVE_METAL_DIAG_MAX_KB");
        if (e && e[0] != '\0') {
            const unsigned long kb = strtoul(e, nullptr, 10);
            if (kb >= 64ul && kb <= 16384ul) {
                maxBytes = (uint32_t)(kb * 1024ul);
                if (maxBytes != 65536u) nm_v2_append_override(pos, overrides, "diag_max_kb!=64");
            }
        }
        c.diag_max_bytes = maxBytes;
    }
    c.diag_log_path = nm_v2_env_nonempty("NATIVE_METAL_DIAG_LOG");
    if (c.diag_log_path) nm_v2_append_override(pos, overrides, "diag_log=set");

    c.log_argenc = nm_v2_env_is_present("NM_V2_LOG_ARGENC");
    if (c.log_argenc) nm_v2_append_override(pos, overrides, "log_argenc=1");

    c.log_all_submits = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_ALL_SUBMITS");
    if (c.log_all_submits) nm_v2_append_override(pos, overrides, "log_all_submits=1");

    c.a830_trace = nm_v2_env_is_nonzero("NM_A830_TRACE");
    c.a830_trace_eq1 = nm_v2_env_is_exact_one("NM_A830_TRACE");
    if (c.a830_trace) nm_v2_append_override(pos, overrides, "a830_trace=1");

    c.air_cache_only = nm_v2_env_is_one("NATIVE_METAL_AIR_CACHE_ONLY");
    if (c.air_cache_only) nm_v2_append_override(pos, overrides, "air_cache_only=1");

    c.diag_sky = nm_v2_env_is_nonzero("NATIVE_METAL_DIAG_SKY");
    if (c.diag_sky) nm_v2_append_override(pos, overrides, "diag_sky=1");

    c.log_seed_cache = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_SEED_CACHE");
    if (c.log_seed_cache) nm_v2_append_override(pos, overrides, "log_seed_cache=1");

    c.log_msaa_pass = nm_v2_env_is_exact_one("NM_V2_LOG_MSAA_PASS");
    if (c.log_msaa_pass) nm_v2_append_override(pos, overrides, "log_msaa_pass=1");

    c.log_fast_sync = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_FAST_SYNC");
    if (c.log_fast_sync) nm_v2_append_override(pos, overrides, "log_fast_sync=1");

    c.log_cache = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_CACHE");
    if (c.log_cache) nm_v2_append_override(pos, overrides, "log_cache=1");

    c.log_allocs = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_ALLOCS");
    if (c.log_allocs) nm_v2_append_override(pos, overrides, "log_allocs=1");

    c.log_large_stack = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_LARGE_STACK");
    if (c.log_large_stack) nm_v2_append_override(pos, overrides, "log_large_stack=1");

    c.override_count = overrides;
    g_nmv2Config = c;
}

}  // namespace

NMV2_PRIVATE NMV2RuntimeConfig g_nmv2Config{};

__attribute__((constructor)) static void nm_v2_config_ctor(void) {
    nm_v2_config_init();
}

NMV2_PRIVATE bool nm_v2_bootargs_has_word(const char *word) {
    if (!word || word[0] == '\0') return false;
    nm_v2_load_bootargs_once();
    if (!g_bootargs_ok) return false;
    const size_t wordLen = strlen(word);
    for (const char *w = strstr(g_bootargs, word); w != nullptr; w = strstr(w + 1, word)) {
        const bool startsWord = (w == g_bootargs) || (w[-1] == ' ');
        const char after = w[wordLen];
        if (startsWord && (after == '\0' || after == ' ')) return true;
    }
    return false;
}

NMV2_PRIVATE bool nm_v2_bootargs_get_hex(const char *key_prefix, uint32_t *out_val) {
    if (!key_prefix || key_prefix[0] == '\0' || !out_val) return false;
    nm_v2_load_bootargs_once();
    if (!g_bootargs_ok) return false;
    const size_t keyLen = strlen(key_prefix);
    for (const char *w = strstr(g_bootargs, key_prefix); w != nullptr; w = strstr(w + 1, key_prefix)) {
        if (w == g_bootargs || w[-1] == ' ') {
            *out_val = (uint32_t)strtoul(w + keyLen, nullptr, 16);
            return true;
        }
    }
    return false;
}

NMV2_PRIVATE bool nm_v2_config_nmx_switch_on(const char *env_name, const char *off_word) {
    if (env_name && nm_v2_env_is_one(env_name)) return false;
    if (off_word && nm_v2_bootargs_has_word(off_word)) return false;
    return true;
}

NMV2_PRIVATE void nm_v2_config_init(void) {
    static dispatch_once_t sCfgOnce;
    dispatch_once(&sCfgOnce, ^{
        nm_v2_config_populate();
    });
}

NMV2_PRIVATE void nm_v2_config_reload_for_test(void) {
    nm_v2_config_populate();
}

NMV2_PRIVATE const NMV2RuntimeConfig *nm_v2_config(void) {
    nm_v2_config_init();
    return &g_nmv2Config;
}

NMV2_PRIVATE int8_t nm_v2_config_realtime_executors_env(void) {
#if defined(NM_V2_HOST_TEST)
    return nm_v2_env_tristate_01("NM_V2_REALTIME_EXECUTORS");
#else
    return g_nmv2Config.realtime_executors_env;
#endif
}

NMV2_PRIVATE int8_t nm_v2_config_iosurface_allow_ro_env(void) {
#if defined(NM_V2_HOST_TEST)
    return nm_v2_env_tristate_first_char("NATIVE_METAL_IOSURFACE_ALLOW_RO");
#else
    return g_nmv2Config.iosurface_allow_ro_env;
#endif
}

NMV2_PRIVATE int8_t nm_v2_config_single_sample_env(void) {
#if defined(NM_V2_HOST_TEST)
    return nm_v2_env_tristate_strcmp0("NATIVE_METAL_SINGLE_SAMPLE");
#else
    return g_nmv2Config.single_sample_env;
#endif
}

NMV2_PRIVATE int8_t nm_v2_config_a840_msaa8_env(void) {
#if defined(NM_V2_HOST_TEST)
    return nm_v2_env_tristate_strcmp0("NM_A840_MSAA8");
#else
    return g_nmv2Config.a840_msaa8_env;
#endif
}

NMV2_PRIVATE uint64_t nm_v2_config_air_compiler_idle_ns(void) {
#if defined(NM_V2_HOST_TEST)
    return nm_v2_parse_air_compiler_idle_ns();
#else
    return g_nmv2Config.air_compiler_idle_ns;
#endif
}

NMV2_PRIVATE void nm_v2_config_log_overrides(void) {
    static dispatch_once_t sLogOnce;
    dispatch_once(&sLogOnce, ^{
        const NMV2RuntimeConfig *c = nm_v2_config();
        if (c->override_count > 0u) {
            static os_log_t sLog = os_log_create("org.deanu.NativeAdrenoMetalV2", "config");
            os_log_info(sLog, "nmv2-config overrides(%u): %{public}s",
                        c->override_count, g_override_summary);
        }
    });
}
