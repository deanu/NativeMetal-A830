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
static char g_override_summary[1024] = {0};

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

static bool nm_v2_env_is_nonzero(const char *name) {
    const char *e = getenv(name);
    return (e != nullptr && e[0] != '\0' && e[0] != '0');
}

static bool nm_v2_env_is_present(const char *name) {
    return getenv(name) != nullptr;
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
        nm_v2_load_bootargs_once();

        size_t pos = 0;
        uint32_t overrides = 0;
        NMV2RuntimeConfig c{};

        // Hot-path & Policy Flags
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
        c.desc_page_align = nm_v2_env_is_nonzero("NATIVE_METAL_DESC_PAGE_ALIGN");
        if (c.desc_page_align) nm_v2_append_override(pos, overrides, "desc_page_align=1");

        c.disable_bindless_skip = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_BINDLESS_SKIP");
        if (c.disable_bindless_skip) nm_v2_append_override(pos, overrides, "disable_bindless_skip=1");

        c.disable_multi_draw = nm_v2_env_is_nonzero("NATIVE_METAL_DISABLE_MULTI_DRAW");
        if (c.disable_multi_draw) nm_v2_append_override(pos, overrides, "disable_multi_draw=1");

        c.zero_full_desc_slice = nm_v2_env_is_nonzero("NM_V2_ZERO_FULL_DESC_SLICE");
        if (c.zero_full_desc_slice) nm_v2_append_override(pos, overrides, "zero_full_desc_slice=1");

        // Disk Cache & Boot-Word / NMX Switches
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

        // Diagnostic / Logging Flags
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
        {
            const char *p = getenv("NATIVE_METAL_DIAG_LOG");
            c.diag_log_path = (p && p[0] != '\0') ? p : nullptr;
            if (c.diag_log_path) nm_v2_append_override(pos, overrides, "diag_log=set");
        }

        // Note: NM_V2_LOG_ARGENC originally checked `if (getenv("NM_V2_LOG_ARGENC"))` (presence).
        c.log_argenc = nm_v2_env_is_present("NM_V2_LOG_ARGENC");
        if (c.log_argenc) nm_v2_append_override(pos, overrides, "log_argenc=1");

        c.log_all_submits = nm_v2_env_is_nonzero("NATIVE_METAL_LOG_ALL_SUBMITS");
        if (c.log_all_submits) nm_v2_append_override(pos, overrides, "log_all_submits=1");

        c.a830_trace = nm_v2_env_is_nonzero("NM_A830_TRACE");
        if (c.a830_trace) nm_v2_append_override(pos, overrides, "a830_trace=1");

        c.air_cache_only = nm_v2_env_is_one("NATIVE_METAL_AIR_CACHE_ONLY");
        if (c.air_cache_only) nm_v2_append_override(pos, overrides, "air_cache_only=1");

        c.override_count = overrides;
        g_nmv2Config = c;
    });
}

NMV2_PRIVATE const NMV2RuntimeConfig *nm_v2_config(void) {
    nm_v2_config_init();
    return &g_nmv2Config;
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
