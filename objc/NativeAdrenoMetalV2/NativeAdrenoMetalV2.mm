// SPDX-License-Identifier: MIT
// NativeAdrenoMetalV2.mm — Device, memory pools, sync/queue/encoders (Phase 2), and host test stubs.

#import "NMV2HotInline.h"
#include "nm_logic_op.h"
#include "nm_shcache_files.h"

// Shared NMV2_PRIVATE globals (declared extern in NMV2Internal.h)
NMV2_PRIVATE std::atomic<uint32_t> g_nmv2DescChipId{0u};
NMV2_PRIVATE NSString *const kNMV2ErrorDomain = @"org.blu-sharky.NativeAdrenoMetalV2";
NMV2_PRIVATE char kNMV2DeviceStateKey = 0;
NMV2_PRIVATE std::atomic<void *> sNMV2PrimaryDevicePtr{nullptr};
NMV2_PRIVATE std::atomic<void *> sNMV2PrimaryStatePtr{nullptr};
NMV2_PRIVATE std::atomic<uint32_t> sNMV2PrimaryChipId{0u};
NMV2_PRIVATE char kNMV2PresentQueueKey = 0;
NMV2_PRIVATE char kNMV2SubmitQueueKey = 0;
NMV2_PRIVATE char kNMV2CustomCompQueueKey = 0;
NMV2_PRIVATE thread_local const void *tNMV2ActiveSubmitQueue = nullptr;
NMV2_PRIVATE thread_local const void *tNMV2ActiveCallbackQueue = nullptr;
NMV2_PRIVATE thread_local const void *tNMV2ActiveScheduledCB = nullptr;
NMV2_PRIVATE thread_local const void *tNMV2ActiveCompletedCB = nullptr;
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2SignalFifoRouted{0ULL};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2SignalFifoDirect{0ULL};
NMV2_PRIVATE std::atomic<uint32_t> g_nmv2SignalFifoRt{0u};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2RbBarriers{0ULL};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2RbRtBarriers{0ULL};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2SealPasses{0ULL};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2SealUboWaits{0ULL};
NMV2_PRIVATE std::atomic<uint64_t> g_nmv2SealRsCommit{0ULL};
NMV2_PRIVATE Class g_nmv2ClsBuffer = nil;
NMV2_PRIVATE Class g_nmv2ClsTexture = nil;
NMV2_PRIVATE Class g_nmv2ClsSampler = nil;
NMV2_PRIVATE Class g_nmv2ClsDepthStencil = nil;
NMV2_PRIVATE Class g_nmv2ClsRenderPso = nil;

#if NM_V2_HAS_AIR_CACHE || NM_V2_HAS_AIR_COMPILER || defined(NM_V2_HOST_TEST)
NMV2_PRIVATE BOOL nm_v2_log_cache_enabled(void) {
    return nm_v2_cfg()->log_cache ? YES : NO;
}

static bool nm_v2_sandbox_create_refused(const char *path) {
    if (!path || path[0] == '\0' || !nm_v2_cfg()->shcache_atomic_enabled) return false;
    using SandboxCheckFn = int (*)(pid_t, const char *, int, ...);
    static SandboxCheckFn sFn = reinterpret_cast<SandboxCheckFn>(dlsym(RTLD_DEFAULT, "sandbox_check"));
    if (!sFn) return false;
    const pid_t pid = getpid();
    // SANDBOX_FILTER_PATH (1) | SANDBOX_CHECK_NO_REPORT (0x40000000)
    constexpr int kFilterNoReport = 1 | 0x40000000;
    return nm_shcache_create_refused(path, [pid](const char *p) {
        return sFn(pid, "file-write-create", kFilterNoReport, p) != 0;
    });
}

NMV2_PRIVATE BOOL nm_v2_probe_writable_dir(NSFileManager *fm, NSString *dir, const char *metalFilePrefix) {
    if (!dir || dir.length == 0) return NO;
    const char *utf8 = dir.fileSystemRepresentation;
    if (!utf8 || utf8[0] == '\0') return NO;
    const size_t len = strlen(utf8);
    if (len >= 960u) return NO;
    if (nm_v2_sandbox_create_refused(utf8)) return NO;

    BOOL isDir = NO;
    const BOOL exists = [fm fileExistsAtPath:dir isDirectory:&isDir];
    if (!exists) {
        // Pass attributes:nil so NSFileManager does not follow mkdir() with chmod(),
        // which Seatbelt profiles like Chromium gpu.sb deny (file-write-mode).
        NSError *mkErr = nil;
        if (![fm createDirectoryAtPath:dir
           withIntermediateDirectories:YES
                            attributes:nil
                                 error:&mkErr]) {
            return NO;
        }
    } else if (!isDir) {
        return NO;
    }

    // Verify real file creation + unlink instead of relying solely on access(W_OK|X_OK):
    // macOS Seatbelt sandboxes (e.g. Chromium gpu.sb allow-metal-shader-cache) restrict
    // filenames inside com.apple.metal/<subdir>/ to ^(libraries|functions)[0-9]*\.data(\.tmp)?$.
    char probePath[1024] = {0};
    int n = 0;
    if (metalFilePrefix && metalFilePrefix[0] != '\0') {
        n = snprintf(probePath, sizeof(probePath), "%s/%s%u%04u.data.tmp",
                     utf8, metalFilePrefix, (unsigned)getpid(), (unsigned)(arc4random() % 10000u));
    } else {
        n = snprintf(probePath, sizeof(probePath), "%s/.nm_probe.%d.%u",
                     utf8, (int)getpid(), (unsigned)arc4random());
    }
    if (n <= 0 || (size_t)n >= sizeof(probePath)) return NO;
    const int fd = open(probePath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    close(fd);
    (void)unlink(probePath);
    return YES;
}

NMV2_PRIVATE NSString *nm_v2_pick_writable_cache_dir(NSString *subName,
                                               const char *metalSandboxPrefix,
                                               BOOL allowTempItemsFallback,
                                               BOOL *outMetalSandboxNaming) {
    if (outMetalSandboxNaming) *outMetalSandboxNaming = NO;
    if (!subName || subName.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];

    char darwinCacheBuf[1024] = {0};
    const size_t dcLen = confstr(_CS_DARWIN_USER_CACHE_DIR, darwinCacheBuf, sizeof(darwinCacheBuf));
    NSString *darwinCache = nil;
    if (dcLen > 1 && dcLen <= sizeof(darwinCacheBuf) && darwinCacheBuf[0] != '\0') {
        darwinCache = [fm stringWithFileSystemRepresentation:darwinCacheBuf
                                                      length:strlen(darwinCacheBuf)];
    }

    NSString *bundleId = [NSBundle mainBundle].bundleIdentifier;
    if (bundleId.length > 0 &&
        ([bundleId containsString:@"/"] || [bundleId isEqualToString:@"."] || [bundleId isEqualToString:@".."])) {
        bundleId = nil;
    }

    auto tryDir = ^BOOL(NSString *dir, const char *probePrefix, BOOL isMetalNaming) {
        if (!dir || dir.length == 0) return NO;
        if (nm_v2_probe_writable_dir(fm, dir, probePrefix)) {
            if (outMetalSandboxNaming) *outMetalSandboxNaming = isMetalNaming;
            if (nm_v2_log_cache_enabled()) {
                fprintf(stderr, "[NM-V2 pid=%d] cache[%s] -> %s (metal_naming=%d)\n",
                        (int)getpid(), subName.UTF8String ?: "",
                        dir.fileSystemRepresentation ?: "", isMetalNaming ? 1 : 0);
            }
            return YES;
        }
        return NO;
    };

    // 1. Unsandboxed reboot-persistent DARWIN_USER_CACHE_DIR/<subName> first.
    if (darwinCache.length > 0) {
        NSString *topDir = [darwinCache stringByAppendingPathComponent:subName];
        if (tryDir(topDir, nullptr, NO)) return topDir;

        // 2. Sandbox-whitelisted Apple Metal shader cache subtree:
        //    <DARWIN_USER_CACHE_DIR>/<bundleId>/com.apple.metal/<subName>/{libraries,functions}<N>.data(.tmp)
        //    Explicitly granted by Chromium gpu.sb (allow-metal-shader-cache) and macOS app sandboxes.
        if (metalSandboxPrefix && metalSandboxPrefix[0] != '\0') {
            if (bundleId.length > 0) {
                NSString *bundleMetal = [[[darwinCache stringByAppendingPathComponent:bundleId]
                                          stringByAppendingPathComponent:@"com.apple.metal"]
                                         stringByAppendingPathComponent:subName];
                if (tryDir(bundleMetal, metalSandboxPrefix, YES)) return bundleMetal;
            }
            NSString *rootMetal = [[darwinCache stringByAppendingPathComponent:@"com.apple.metal"]
                                   stringByAppendingPathComponent:subName];
            if (tryDir(rootMetal, metalSandboxPrefix, YES)) return rootMetal;
        }
    }

    // 3. ~/Library/Caches fallback (also reboot-persistent for unsandboxed apps).
    NSString *userCaches =
        NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (userCaches.length > 0) {
        NSString *dir = [userCaches stringByAppendingPathComponent:subName];
        if (tryDir(dir, nullptr, NO)) return dir;
    }

    // 4. NSTemporaryDirectory() (and TemporaryItems for transient Clang module caches) + /var/tmp.
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length > 0) {
        NSString *dir = [tmp stringByAppendingPathComponent:subName];
        if (tryDir(dir, nullptr, NO)) return dir;
        if (allowTempItemsFallback) {
            NSString *tiDir = [[tmp stringByAppendingPathComponent:@"TemporaryItems"]
                               stringByAppendingPathComponent:subName];
            if (tryDir(tiDir, nullptr, NO)) return tiDir;
        }
    }
    NSString *varTmp = [NSString stringWithFormat:@"/var/tmp/%@-%u", subName, (unsigned)getuid()];
    if (tryDir(varTmp, nullptr, NO)) return varTmp;

    if (nm_v2_log_cache_enabled()) {
        fprintf(stderr, "[NM-V2 pid=%d] cache[%s] -> NONE (sandbox denied all candidates)\n",
                (int)getpid(), subName.UTF8String ?: "");
    }
    return nil;
}
#endif

#if NM_V2_HAS_AIR_CACHE || NM_V2_HAS_AIR_COMPILER || defined(NM_V2_HOST_TEST)
// iceland NOCACHE: the word nm-disk-cache=0 on the boot line turns every NativeMetal disk shader cache off in every
// process (the writable per-user / WindowServer air-v3 dir, the read-only system view, the bundle seed dir and seed
// pack), as NATIVE_METAL_DISABLE_DISK_CACHE=1 does for one process. Read once from kern.bootargs (a named sysctl;
// whole-word match, as nm_v2_bo_trim_enabled); a process that may not read it keeps the built-in answer (cache on).
// The in-memory caches are not touched.
NMV2_PRIVATE bool nm_v2_disk_cache_off_by_boot_word(void) {
    return nm_v2_config()->disk_cache_off_by_boot;
}

NMV2_PRIVATE bool nm_v2_disk_cache_disabled(void) {
    return nm_v2_config()->disable_disk_cache;
}
#endif  // the AIR caches and upstream's MSL library cache (nm_v2_msl_cache_dir) ask both helpers

#if NM_V2_HAS_AIR_CACHE
NMV2_PRIVATE const char *nm_v2_air_cache_dir(void) {
    static char sCacheDir[1024] = {0};
    static BOOL sCacheEnabled = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (nm_v2_disk_cache_disabled()) {
            return;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        const char *dirEnv = nm_v2_cfg()->cache_dir;
        const BOOL isExplicitEnv = (dirEnv && dirEnv[0] != '\0');
        if (isExplicitEnv) {
            NSString *dir = [NSString stringWithUTF8String:dirEnv];
            if (!dir || dir.length == 0) return;
            const char *utf8 = dir.fileSystemRepresentation;
            if (!utf8 || utf8[0] == '\0') return;
            const size_t len = strlen(utf8);
            if (len >= sizeof(sCacheDir)) return;

            BOOL isDir = NO;
            const BOOL exists = [fm fileExistsAtPath:dir isDirectory:&isDir];
            // #228.4: Accept existing read-only precompiled cache dirs (R_OK | X_OK) without
            // attempting createDirectoryAtPath:; nm_air_compile_cached() serves read-only hits cleanly.
            if (exists) {
                if (!isDir || access(utf8, R_OK | X_OK) != 0) return;
            } else {
                NSError *mkErr = nil;
                if (![fm createDirectoryAtPath:dir
                   withIntermediateDirectories:YES
                                    attributes:@{NSFilePosixPermissions: @0700}
                                         error:&mkErr]) {
                    return;
                }
                if (access(utf8, R_OK | X_OK) != 0) return;
            }
            memcpy(sCacheDir, utf8, len + 1u);
            sCacheEnabled = YES;
            return;
        }

        // _windowserver (uid 88) owns /private/var/tmp/NMAdrenoMetal.cache (mounted read-only
        // at /Library/GPUBundles/NMAdrenoMetal.cache by an XNU gpucache-system-shader-cache-view).
        // Renamed off NativeAdrenoMetal.cache so this bundle never reads another plugin's writer
        // directory through that view; until a kernel view with these names exists the system
        // cache is simply absent and the per-user .nmir3 cache + bundle seed are used.
        // Publish WindowServer's compiled IR3 shaders into air-v3 so every sandboxed client
        // (WebKit.GPU, Safari, Finder, iconservicesagent) gets instant cross-process cache hits.
        const uid_t euid = geteuid();
        if ((euid == 88u || euid == 0u) &&
            access("/private/var/tmp/NMAdrenoMetal.cache", W_OK | X_OK) == 0) {
            NSString *sysWrite = @"/private/var/tmp/NMAdrenoMetal.cache/air-v3";
            BOOL isD = NO;
            BOOL okSys = NO;
            if ([fm fileExistsAtPath:sysWrite isDirectory:&isD]) {
                okSys = isD && (access(sysWrite.fileSystemRepresentation, W_OK | X_OK) == 0);
            } else {
                NSError *mkErr = nil;
                okSys = [fm createDirectoryAtPath:sysWrite
                      withIntermediateDirectories:YES
                                       attributes:@{NSFilePosixPermissions: @0755}
                                            error:&mkErr] &&
                        (access(sysWrite.fileSystemRepresentation, W_OK | X_OK) == 0);
            }
            if (okSys) {
                const char *utf8 = sysWrite.fileSystemRepresentation;
                const size_t len = utf8 ? strlen(utf8) : 0u;
                if (len > 0 && len < sizeof(sCacheDir)) {
                    memcpy(sCacheDir, utf8, len + 1u);
                    sCacheEnabled = YES;
                    return;
                }
            }
        }

        // Prefer reboot-persistent per-user cache directories first (_CS_DARWIN_USER_CACHE_DIR,
        // sandbox-whitelisted com.apple.metalfe / com.apple.metal subtrees, then ~/Library/Caches)
        // so compiled .nmir3 shader caches survive reboots even inside strict sandboxes like
        // Chromium gpu.sb, falling back to NSTemporaryDirectory() and /var/tmp if needed.
        NSString *picked = nm_v2_pick_writable_cache_dir(@"NativeAdrenoMetalV2-air-cache",
                                                         "functions", NO, nullptr);
        if (picked.length > 0) {
            const char *utf8 = picked.fileSystemRepresentation;
            const size_t len = utf8 ? strlen(utf8) : 0u;
            if (len > 0 && len < sizeof(sCacheDir)) {
                memcpy(sCacheDir, utf8, len + 1u);
                sCacheEnabled = YES;
            }
        }
    });
    return sCacheEnabled ? sCacheDir : nullptr;
}

// Read-only kernel-mounted cross-process system AIR shader cache (/Library/GPUBundles/NMAdrenoMetal.cache/air-v3)
// populated by _windowserver and readable inside every graphics sandbox (including WebKit.GPU & Safari).
NMV2_PRIVATE const char *nm_v2_system_air_cache_dir(void) {
    static std::atomic<int> sState{0}; // 0=unchecked, 1=available, -1=disabled
    const int cur = sState.load(std::memory_order_acquire);
    if (cur == 1) return "/Library/GPUBundles/NMAdrenoMetal.cache/air-v3";
    if (cur == -1) return nullptr;
    if (nm_v2_disk_cache_disabled()) {
        sState.store(-1, std::memory_order_release);
        return nullptr;
    }
    static constexpr const char *kSysCachePath = "/Library/GPUBundles/NMAdrenoMetal.cache/air-v3";
    if (access(kSysCachePath, R_OK | X_OK) == 0) {
        sState.store(1, std::memory_order_release);
        return kSysCachePath;
    }
    return nullptr;
}
#endif
static void nm_v2_diag_logv_impl(BOOL writeStderr, const char *fmt, va_list ap) {
    static std::atomic<uint32_t> sBytesWritten{0};
    static std::atomic<bool> sFileDenied{false};
    const uint32_t kMaxDiagBytes = nm_v2_config()->diag_max_bytes;
    if (!fmt || sBytesWritten.load(std::memory_order_relaxed) >= kMaxDiagBytes) return;

    char msg[1024];
    const int n = vsnprintf(msg, sizeof(msg), fmt, ap);
    if (n <= 0) return;

    struct timespec tsNow{};
    (void)clock_gettime(CLOCK_REALTIME, &tsNow);
    const char *prog = getprogname();
    if (!prog) prog = "?";
    char line[1280];
    const int ln = snprintf(line, sizeof(line), "[NM-V2 pid=%d p=%s t=%lld.%03ld] %s\n",
                            (int)getpid(), prog, (long long)tsNow.tv_sec,
                            (long)(tsNow.tv_nsec / 1000000L), msg);
    if (ln <= 0) return;
    const size_t len = (size_t)ln < sizeof(line) ? (size_t)ln : (sizeof(line) - 1u);

    if (writeStderr) {
        fputs(line, stderr);
        fflush(stderr);
    }
    const uint32_t prev = sBytesWritten.fetch_add((uint32_t)len, std::memory_order_relaxed);
    if (prev >= kMaxDiagBytes || sFileDenied.load(std::memory_order_relaxed)) return;

    const char *logPath = nm_v2_config()->diag_log_path;
    if (!logPath || logPath[0] == '\0') {
        // Never write /private/var/tmp/NMAdrenoMetal.cache/runtime-stderr.log unconditionally:
        // sandboxed processes (Safari, Siri AI, mediaanalysisd, WallpaperAerialsExtension, iconservicesagent)
        // trigger repeated file-write-data / file-write-mode sandbox violations on every log line.
        return;
    }
    struct stat stBuf{};
    if (stat(logPath, &stBuf) == 0 && stBuf.st_size >= (off_t)(4u * kMaxDiagBytes)) {
        return;
    }
    FILE *fp = fopen(logPath, "a");
    if (fp) {
        (void)fwrite(line, 1, len, fp);
        fclose(fp);
    } else if (errno == EPERM || errno == EACCES || errno == EROFS) {
        sFileDenied.store(true, std::memory_order_relaxed);
    }
}

NMV2_PRIVATE void nm_v2_diag_logf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    nm_v2_diag_logv_impl(YES, fmt, ap);
    va_end(ap);
}

// Trace lines go to NATIVE_METAL_DIAG_LOG only (never stderr: trace volume would block a piped stderr).
NMV2_PRIVATE void nm_v2_tracef(const char *fmt, ...) {
    if (!nm_v2_diag_trace_enabled()) return;
    va_list ap;
    va_start(ap, fmt);
    nm_v2_diag_logv_impl(NO, fmt, ap);
    va_end(ap);
}

// --- Black-block diagnosis: in-plugin CPU sampling of shared IOSurface tile contents ---
// External IOSurfaceLookup() is per-process on this OS build, so the only place that can read
// the app's band tiles is inside the plugin (the process holds the IOSurfaceRef). We report, over
// the tile-local top 360 rows (where the observed black bands sit: local y 0..168/204/336) and
// the whole surface, the fraction of:
//   * opaque black pixels (alpha > 0 and max(R,G,B) < 12)
//   * transparent pixels (alpha == 0; RGB is usually 0 there, so an RGB-only "black" metric
//     conflates transparent pixels with real black pixels)
static void nm_v2_sample_region_bgra(const uint8_t *base, uint32_t width, uint32_t height,
                                     uint32_t bpr, uint32_t y0, uint32_t y1, uint32_t rows,
                                     uint32_t xStride, NMV2SampleStat *out) {
    out->opaqueBlack = -1.0; out->transparent = -1.0;
    if (!base || y1 <= y0 || width == 0 || (uint64_t)bpr < (uint64_t)width * 4ULL) return;
    uint64_t total = 0, ob = 0, tr = 0;
    for (uint32_t i = 0; i < rows; ++i) {
        uint32_t y = y0 + (uint32_t)((uint64_t)(y1 - y0) * (uint64_t)i / (uint64_t)rows);
        if (y >= y1) y = y1 - 1u;
        const uint8_t *p = base + (uint64_t)y * (uint64_t)bpr;
        for (uint32_t x = 0; x < width; x += xStride) {
            const uint8_t *q = p + (uint64_t)x * 4ULL;
            const uint8_t b = q[0], g = q[1], r = q[2], a = q[3];
            if (a == 0u) {
                ++tr;
            } else {
                const uint8_t mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
                if (mx < 12u) ++ob;
            }
            ++total;
        }
    }
    if (total) {
        out->opaqueBlack = (double)ob / (double)total;
        out->transparent = (double)tr / (double)total;
    }
}
NMV2_PRIVATE void nm_v2_trace_sample_surface(const char *tag, uint32_t iosurfaceId, IOSurfaceRef surf,
                                       uint32_t width, uint32_t height, uint32_t bpr,
                                       uint32_t fmt, const char *ctx) {
    if (!nm_v2_diag_trace_enabled() || !nm_v2_trace_sample_dims(width, height)) return;
    if (!surf || fmt != 80u) return;
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    if (!base) {
        nm_v2_tracef("TRC sample %s id=%u %ux%u base=null%s", tag, iosurfaceId, width, height,
                     ctx ? ctx : "");
        return;
    }
    NMV2SampleStat top = {-1.0, -1.0}, all = {-1.0, -1.0};
    const uint32_t topEnd = height < 360u ? height : 360u;
    nm_v2_sample_region_bgra(base, width, height, bpr, 0u, topEnd, 8u, 16u, &top);
    nm_v2_sample_region_bgra(base, width, height, bpr, 0u, height, 12u, 16u, &all);
    nm_v2_tracef("TRC sample %s id=%u %ux%u top_ob=%.2f top_tr=%.2f all_ob=%.2f all_tr=%.2f%s",
                 tag, iosurfaceId, width, height, top.opaqueBlack, top.transparent,
                 all.opaqueBlack, all.transparent, ctx ? ctx : "");
}

// Unified-log channel for driver refusals and errors. Unlike stderr and NATIVE_METAL_DIAG_LOG it is
// readable for sandboxed clients too (iconservicesagent, WebKit's GPU process, apps):
//   log show --predicate 'subsystem == "org.unixnu.nativemetal"'
NMV2_PRIVATE os_log_t nm_v2_os_log(void) {
    static os_log_t sLog = OS_LOG_DEFAULT;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        sLog = os_log_create("org.unixnu.nativemetal", "driver");
    });
    return sLog;
}

NMV2_PRIVATE void nm_v2_oslog_err(const char *fmt, ...) {
    static std::atomic<uint32_t> sOsLogCount{0};
    const uint32_t seq = sOsLogCount.fetch_add(1u, std::memory_order_relaxed);
    if (seq >= 96u || !fmt) return;
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    const int n = vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    // Driver messages carry formats, sizes, selectors and error text only, so they are public.
    os_log(nm_v2_os_log(), "nmv2-err #%u: %{public}s", seq, msg);
}

// iceland NMNEXT 0017: after a fence wait that failed or timed out, ask the kernel what happened to the GPU and say it
// once in the unified log (at most 32 lines a process). The poll runs the FFI's reset when a restart failed (the
// registry follows the new address-space generation, in-flight batches are abandoned), so the next command buffer
// starts clean instead of meeting a stale generation.
NMV2_PRIVATE void nm_v2_note_device_status(NmV2Device *dev, int32_t waitRc) {
    if (!dev || (waitRc != NM_V2_ERR_FAULT && waitRc != NM_V2_ERR_TIMEOUT)) return;
    static std::atomic<uint32_t> sLines{0};
    NmV2DeviceStatus st = {};
    const int32_t pollRc = nm_v2_device_poll_status(dev, &st);
    const char *what = (waitRc == NM_V2_ERR_FAULT || pollRc == NM_V2_ERR_FAULT) ? "fault"
                     : (pollRc != NM_V2_OK) ? "no-answer" : "timeout";
    if (sLines.fetch_add(1u, std::memory_order_relaxed) >= 32u) return;
    os_log(nm_v2_os_log(),
           "nmv2-lost %{public}s: wait rc %d, poll rc %d, faults %llu, suspends %llu, generation %llu, in flight %u",
           what, (int)waitRc, (int)pollRc, (unsigned long long)st.faults, (unsigned long long)st.suspends,
           (unsigned long long)st.address_space_generation, (unsigned)st.inflight_batches);
}

// Log each distinct (code, message) error once per process, so a refusal is visible even when the
// client swallows the NSError (RenderBox, IconRendering, WebKit). Remembers up to 256 messages.
NMV2_PRIVATE void nm_v2_note_error_once(const char *domain, NSInteger code, NSString *msg) {
    static os_unfair_lock sLock = OS_UNFAIR_LOCK_INIT;
    static uint64_t sSeen[256];
    static uint32_t sCount = 0;
    const char *text = msg ? msg.UTF8String : nullptr;
    if (!text) text = "(no message)";
    uint64_t h = 1469598103934665603ULL ^ (uint64_t)code; // FNV-1a over code + message
    for (const char *c = text; *c; ++c) h = (h ^ (uint8_t)*c) * 1099511628211ULL;
    BOOL fresh = NO;
    os_unfair_lock_lock(&sLock);
    BOOL seen = NO;
    for (uint32_t i = 0; i < sCount && !seen; ++i) seen = (sSeen[i] == h);
    if (!seen && sCount < 256u) {
        sSeen[sCount++] = h;
        fresh = YES;
    }
    os_unfair_lock_unlock(&sLock);
    if (fresh) nm_v2_oslog_err("%s error %ld: %s", domain, (long)code, text);
}

// Marks a Metal entry point the driver does not implement or only partly honours: the first call per
// process and call site is logged, so the unified log shows which missing features clients reach.
NMV2_PRIVATE const char *nm_v2_fetch_dev_err(NmV2Device *dev, char *buf, size_t bufLen) {
    if (!buf || bufLen == 0) return "";
    buf[0] = '\0';
    if (dev) {
        (void)nm_v2_device_copy_last_error(dev, buf, (uint32_t)bufLen);
    }
    return buf;
}

// Mesa tu_shader.cc:2867-2898 / freedreno_devices.py:1078-1087 exact Adreno 740 (0x43050a01)
// PVT_MEM sizing: 6 SP cores (num_ccu=6), 4096 fibers/SP (128 * 2 * 16).
@implementation NMV2BackendBox
- (instancetype)initWithAcceleratorPort:(io_service_t)port {
    self = [super init];
#ifdef NM_V2_HOST_TEST
    if (!self) return nil;
    if (port) IOObjectRetain(port);
#else
    if (!self || !port) return nil;
    IOObjectRetain(port);
#endif
    _acceleratorPort = port;
    _didModifyFastLock = OS_UNFAIR_LOCK_INIT;
    _liveShadowRootCount.store(0u, std::memory_order_relaxed);
    _hasFaultedDirectRanges.store(false, std::memory_order_relaxed);
    if (nm_v2_device_create((uint32_t)port, &_dev) != NM_V2_OK || !_dev) {
        if (_acceleratorPort) IOObjectRelease(_acceleratorPort);
        _acceleratorPort = 0;
        return nil;
    }
    // Dual-Ring GPU priority separation: pin compositor (WindowServer/backboardd) to Ring 0
    // (foreground=0 High, background=0) and normal client apps to Ring 1 (foreground=2 Normal,
    // background=3 Low) at device open so compositor flips can preempt app workloads.
    const char *prog = getprogname();
    const bool isCompositor =
        (prog && (strcmp(prog, "WindowServer") == 0 || strcmp(prog, "backboardd") == 0));
    (void)nm_v2_device_set_priority(_dev, isCompositor ? 0u : 2u, isCompositor ? 0u : 3u);
    return self;
}
- (void)_deferIoSurfaceReleaseUntilDeviceClose:(IOSurfaceRef)surf {
    if (!surf) return;
    NMV2_LOCK(self) {
        _deferredIoSurfaces.push_back(surf);
    }
}
- (void)dealloc {
    // Destroy kernel connection FIRST so UniXNU `releaseAll()` drains jobs, unmaps all BOs,
    // and calls `imported_->complete()` (unwiring pages) BEFORE releasing any deferred IOSurfaces!
    if (_dev) {
        nm_v2_device_destroy(_dev);
        _dev = nullptr;
    }
    for (IOSurfaceRef surf : _deferredIoSurfaces) {
        if (surf) CFRelease(surf);
    }
    _deferredIoSurfaces.clear();
    if (_acceleratorPort) {
        IOObjectRelease(_acceleratorPort);
        _acceleratorPort = 0;
    }
}
@end
NMV2_PRIVATE NSError *nm_make_error(NSInteger code, NSString *msg) {
    nm_v2_note_error_once("driver", code, msg);
    return [NSError errorWithDomain:kNMV2ErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"NativeAdrenoMetalV2 error"}];
}

// Check sibling `NativeAdrenoMetal.publish` marker beside the bundle (Link Contract §1.2).
static BOOL nm_check_publish_marker(void) {
    Dl_info info{};
    if (!dladdr((const void *)&nm_check_publish_marker, &info) || !info.dli_fname) {
        return YES;
    }
    NSString *exePath = [NSString stringWithUTF8String:info.dli_fname];
    // .../GPUBundles/NMAdrenoMetal.bundle/Contents/MacOS/NMAdrenoMetal
    NSString *bundleDir = [[[exePath stringByDeletingLastPathComponent]
        stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *gpuBundlesDir = [bundleDir stringByDeletingLastPathComponent];
    NSString *marker = [gpuBundlesDir stringByAppendingPathComponent:@"NativeAdrenoMetal.publish"];
    if (access(marker.fileSystemRepresentation, F_OK) == 0) {
        return YES;
    }
    // Also honor explicit env override for standalone CLI harness testing on macOS.
    return nm_v2_cfg()->force_publish ? YES : NO;
}

// Strict Phase 5 `import ro` allowlist: ONLY map imported IOSurface textures GPU read-only
// when caller explicitly declares read/view-only usage (never Unknown=0, RenderTarget,
@implementation NMV2IoSurfaceRoot
- (void)dealloc {
    uint32_t destroyStatus = NM_V2_DESTROY_FREED;
    if (_res.token_id != 0) {
        NmV2Device *dev = _backendBox ? _backendBox->_dev : nullptr;
        if (dev) {
            nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                      _res.token_kind, _res.token_flags, &destroyStatus);
        }
        _res.token_id = 0;
    }
    if (_iosurface) {
        if (destroyStatus == NM_V2_DESTROY_FREED || !_backendBox) {
            CFRelease(_iosurface);
        } else {
            [_backendBox _deferIoSurfaceReleaseUntilDeviceClose:_iosurface];
        }
        _iosurface = nullptr;
    }
}
@end
@implementation NMV2NoCopyImportRoot
- (uint32_t)_destroyBoAndRunDeferredDeallocatorsWithDev:(NmV2Device *)dev {
    uint32_t destroyStatus = NM_V2_DESTROY_FREED;
    NmV2Device *effDev = _backendBox ? _backendBox->_dev : dev;
    if (effDev && _res.token_id != 0) {
        const NmV2ResourceInfo r = _res;
        if (nm_v2_resource_is_gpu_dirty(effDev, r.token_id, r.token_generation,
                                        r.token_kind, r.token_flags) != 0) {
            if (nm_v2_device_wait_idle(effDev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK &&
                nm_v2_vm_range_is_mapped_rw((uint64_t)(uintptr_t)r.cpu_ptr, r.size_bytes)) {
                (void)nm_v2_resource_prepare_cpu_read(effDev, r.token_id, r.token_generation,
                                                      r.token_kind, r.token_flags);
            }
        }
        (void)nm_v2_resource_destroy_ex(effDev, r.token_id, r.token_generation,
                                        r.token_kind, r.token_flags, &destroyStatus);
        if (destroyStatus == NM_V2_DESTROY_PENDING) {
            if (nm_v2_device_wait_idle(effDev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK) {
                (void)nm_v2_resource_destroy_ex(effDev, r.token_id, r.token_generation,
                                                r.token_kind, r.token_flags, &destroyStatus);
            }
        } else if (destroyStatus == NM_V2_DESTROY_FAILED) {
            (void)nm_v2_resource_destroy_ex(effDev, r.token_id, r.token_generation,
                                            r.token_kind, r.token_flags, &destroyStatus);
        }
        _res.token_id = 0;
    }
    std::vector<NMV2DeferredNoCopyDealloc> toRun;
    BOOL anyViewFailed = NO;
    NMV2_LOCK_RAW(_deallocLock) {
        toRun.swap(_deferredDeallocs);
        anyViewFailed = _anyViewFailedDestroy;
    }
    if (!toRun.empty()) {
        if (destroyStatus != NM_V2_DESTROY_FREED || anyViewFailed) {
            nm_v2_diag_logf("FAULT: shared noCopy root BO_FREE status=%u viewFailed=%d; "
                            "skipping %zu host deallocator(s) to avoid DMA UAF",
                            destroyStatus, (int)anyViewFailed, toRun.size());
        } else {
            for (auto &d : toRun) {
                if (d.block) {
                    d.block(d.pointer, d.length);
                    d.block = nil;
                }
            }
        }
    }
    return destroyStatus;
}
- (void)dealloc {
    (void)[self _destroyBoAndRunDeferredDeallocatorsWithDev:nullptr];
}
@end
@implementation NMV2SmallBufferSlab
- (void)dealloc {
    if (_res.token_id != 0) {
        NmV2Device *dev = _backendBox ? _backendBox->_dev : nullptr;
        if (dev) {
            nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                                   _res.token_kind, _res.token_flags);
        }
        _res.token_id = 0;
    }
}
@end
@implementation NMV2ShaderBinarySlab
- (void)dealloc {
    if (_res.token_id != 0) {
        NmV2Device *dev = _backendBox ? _backendBox->_dev : nullptr;
        if (dev) {
            nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                                   _res.token_kind, _res.token_flags);
        }
        _res.token_id = 0;
    }
}
@end
@implementation NMV2StateSegmentSlab
- (void)dealloc {
    if (_res.token_id != 0) {
        NmV2Device *dev = _backendBox ? _backendBox->_dev : nullptr;
        if (dev) {
            nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                                   _res.token_kind, _res.token_flags);
        }
        _res.token_id = 0;
    }
}
@end
@implementation NMV2HostImportLeaseAnchor
@end
@implementation NMV2IoSurfaceShadowRoot
- (void)dealloc {
    uint32_t destroyStatus = NM_V2_DESTROY_FREED;
    if (_res.token_id != 0) {
        NmV2Device *dev = _backendBox ? _backendBox->_dev : nullptr;
        if (dev) {
            nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                      _res.token_kind, _res.token_flags, &destroyStatus);
        }
        _res.token_id = 0;
    }
    if (_iosurface) {
        if (destroyStatus == NM_V2_DESTROY_FREED || !_backendBox) {
            CFRelease(_iosurface);
        } else {
            [_backendBox _deferIoSurfaceReleaseUntilDeviceClose:_iosurface];
        }
        _iosurface = nullptr;
    }
}
@end
@implementation NMV2ShadowSyncEntry
@end
#if NM_V2_HAS_AIR_COMPILER
NMV2_PRIVATE NmAirStatus nm_v2_air_shader_clone(const NmAirCompiledShader *src,
                                          NmAirCompiledShader *dst) {
    if (!src || !dst) return NM_AIR_ERR_INVALID_ARGUMENT;
    if (src == dst) return NM_AIR_OK;
    std::memset(dst, 0, sizeof(*dst));
    auto dup_raw = [](const void *ptr, size_t elem_size, size_t count, bool &oom) -> void * {
        if (!ptr || count == 0) return nullptr;
        void *p = std::malloc(elem_size * count);
        if (!p) { oom = true; return nullptr; }
        std::memcpy(p, ptr, elem_size * count);
        return p;
    };
    auto dup_cstr = [](const char *s, size_t len, bool &oom) -> char * {
        if (!s) return nullptr;
        const size_t n = (len > 0) ? len : std::strlen(s);
        char *p = static_cast<char *>(std::malloc(n + 1));
        if (!p) { oom = true; return nullptr; }
        if (n > 0) std::memcpy(p, s, n);
        p[n] = '\0';
        return p;
    };
    bool oom = false;
    if (src->ir3_bytes && src->ir3_byte_count > 0) {
        dst->ir3_bytes = static_cast<uint8_t *>(dup_raw(src->ir3_bytes, 1, src->ir3_byte_count, oom));
        dst->ir3_byte_count = dst->ir3_bytes ? src->ir3_byte_count : 0;
    }
    if (src->binning_ir3_bytes && src->binning_ir3_byte_count > 0) {
        dst->binning_ir3_bytes = static_cast<uint8_t *>(dup_raw(src->binning_ir3_bytes, 1, src->binning_ir3_byte_count, oom));
        dst->binning_ir3_byte_count = dst->binning_ir3_bytes ? src->binning_ir3_byte_count : 0;
    }
    if (src->disasm_utf8) {
        dst->disasm_utf8 = dup_cstr(src->disasm_utf8, src->disasm_bytes, oom);
        dst->disasm_bytes = dst->disasm_utf8 ? src->disasm_bytes : 0;
    }
    if (src->nir_utf8) {
        dst->nir_utf8 = dup_cstr(src->nir_utf8, src->nir_bytes, oom);
        dst->nir_bytes = dst->nir_utf8 ? src->nir_bytes : 0;
    }
    if (src->error_detail_utf8) {
        dst->error_detail_utf8 = dup_cstr(src->error_detail_utf8, 0, oom);
    }
    dst->reflection = src->reflection;
    dst->reflection.bindings = static_cast<NmAirBinding *>(
        dup_raw(src->reflection.bindings, sizeof(NmAirBinding), src->reflection.binding_count, oom));
    dst->reflection.inputs = static_cast<NmAirIoSlot *>(
        dup_raw(src->reflection.inputs, sizeof(NmAirIoSlot), src->reflection.input_count, oom));
    dst->reflection.outputs = static_cast<NmAirIoSlot *>(
        dup_raw(src->reflection.outputs, sizeof(NmAirIoSlot), src->reflection.output_count, oom));
    dst->reflection.func_constants = static_cast<NmAirFuncConstInfo *>(
        dup_raw(src->reflection.func_constants, sizeof(NmAirFuncConstInfo), src->reflection.func_constant_count, oom));
    dst->reflection.ubo_ranges = static_cast<NmAirUboRange *>(
        dup_raw(src->reflection.ubo_ranges, sizeof(NmAirUboRange), src->reflection.ubo_range_count, oom));
    dst->reflection.inline_samplers = static_cast<NmAirInlineSamplerInfo *>(
        dup_raw(src->reflection.inline_samplers, sizeof(NmAirInlineSamplerInfo), src->reflection.inline_sampler_count, oom));
    dst->reflection.imm_words = static_cast<uint32_t *>(
        dup_raw(src->reflection.imm_words, sizeof(uint32_t), src->reflection.imm_word_count, oom));
    if (oom) {
        nm_air_shader_free(dst);
        return NM_AIR_ERR_OUT_OF_MEMORY;
    }
    return NM_AIR_OK;
}
#endif

NMV2_PRIVATE BOOL nm_v2_force_sysmem_decide(uint32_t chip_id, const char *prog) {
    if (nm_v2_cfg()->force_sysmem_env) return YES;
    if (chip_id != NM_ADRENO840_CHIP_ID) return NO;
    if (prog == nullptr || strcmp(prog, "WindowServer") != 0) return NO;
    return nm_v2_nmx_switch_on("NATIVE_METAL_DISABLE_A840_FORCE_SYSMEM", "nm-force-sysmem=0") ? YES : NO;
}
// Read once per process, after the device has set the chip (every caller holds a device). 1: this process's render
// passes are asked for in sysmem; logged at the nmv2-pass-emit cadence on the A840 as
//   nmv2-force-sysmem on=<0|1> (A840 WindowServer default; off: nm-force-sysmem=0)
NMV2_PRIVATE BOOL nm_v2_force_sysmem(void) {
    static BOOL sForceSysmem = NO;
    static dispatch_once_t sForceSysmemOnce;
    dispatch_once(&sForceSysmemOnce, ^{
        sForceSysmem = nm_v2_force_sysmem_decide(nm_v2_desc_chip(), getprogname());
    });
    return sForceSysmem;
}
// iceland A740ALIGN (patch 0043): the event signals of a split segment (-encodeSignalEvent: in the middle of a
// command buffer) go to the queue's completion executor (-_dispatchCompletion:), as upstream NativeMetal 6a24ac4
// (Jelly10086, "route mid-CB async event signals through _dispatchCompletion for FIFO ordering", MIT) does. Before,
// they went to the serial _completionQueue while command-buffer completions, handlers and presents went to
// -_dispatchCompletion:, which in WindowServer (nm_v2_use_realtime_executors) is the realtime executor: two
// executors, so a mid-CB signal and an earlier command buffer's completion work were not FIFO. Every chip.
// Built in and on; off for one process with NATIVE_METAL_DISABLE_SIGNAL_FIFO=1, for every process with the boot
// word nm-signal-fifo=0 (upstream f884d7e's dispatch_async). Counted and logged at the nmv2-pass-emit cadence as
//   nmv2-signal-fifo on=<0|1> routed=<n> direct=<n> rt=<0|1>
// (routed: sent through -_dispatchCompletion:, direct: to _completionQueue with the switch off, rt=1 once a routed
// signal went to the realtime executor).
NMV2_PRIVATE void nm_v2_seal_note(std::atomic<uint64_t> &counter) {
    counter.fetch_add(1ULL, std::memory_order_relaxed);
    static std::atomic<uint64_t> sEvents{0ULL};
    const uint64_t e = sEvents.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
    if (e == 1ULL || e == 8ULL || e == 64ULL || e == 512ULL || (e & 1023ULL) == 0ULL) {
        os_log(nm_v2_os_log(), "nmv2-seal-writes seals=%llu ubo_waits=%llu rs_commit=%llu",
               (unsigned long long)g_nmv2SealPasses.load(std::memory_order_relaxed),
               (unsigned long long)g_nmv2SealUboWaits.load(std::memory_order_relaxed),
               (unsigned long long)g_nmv2SealRsCommit.load(std::memory_order_relaxed));
    }
}
@implementation NMV2DeviceState
- (instancetype)initWithAcceleratorPort:(io_service_t)port {
    self = [super init];
    if (!self) return nil;
#ifndef NM_V2_HOST_TEST
    if (!port) return nil;
#endif
    _backendBox = [[NMV2BackendBox alloc] initWithAcceleratorPort:port];
    if (!_backendBox) return nil;
    _acceleratorPort = _backendBox->_acceleratorPort;
    _dev = _backendBox->_dev;
    const int gpuAbi = nm_v2_device_uses_gpu_abi_v16(_dev);
    if (gpuAbi < 0) return nil;
    _usesGpuAbiV16 = gpuAbi != 0;
    nm_v2_device_get_info(_dev, &_devInfo);
    _a830ColorLayouts = nm_v2_device_a830_color_layouts(_dev);
    g_nmv2DescChipId.store(_devInfo.chip_id, std::memory_order_relaxed);
    if (!port || IORegistryEntryGetRegistryEntryID(port, &_registryID) != KERN_SUCCESS) {
        _registryID = _devInfo.chip_id ? (uint64_t)_devInfo.chip_id : (uint64_t)NM_ADRENO740_CHIP_ID;
    }
    dispatch_queue_attr_t compAttr = dispatch_queue_attr_make_with_autorelease_frequency(
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0),
        DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
    _completionQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.completion", compAttr);
    _presentQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.present", compAttr);
    _useRealtimeExecutors = nm_v2_use_realtime_executors();
    if (_useRealtimeExecutors) {
        _rtCompletionExecutor = nm_v2_rt_sync::RealtimeExecutor::create(
            "org.blu-sharky.NativeAdrenoMetalV2.rt-completion", true, QOS_CLASS_USER_INTERACTIVE);
    } else {
        if (!nm_v2_cfg()->gcd_completion) {
            _rtCompletionExecutor = nm_v2_rt_sync::RealtimeExecutor::create(
                "org.blu-sharky.NativeAdrenoMetalV2.completion", false, QOS_CLASS_USER_INITIATED);
        }
    }
    _pendingDeferredPresents.store(0u, std::memory_order_relaxed);
    if (_presentQueue) {
        dispatch_queue_set_specific(_presentQueue, &kNMV2PresentQueueKey, (__bridge void *)self, nullptr);
    }
    _deferredReleaseQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.deferred-release",
                                                  DISPATCH_QUEUE_SERIAL);
    _ioSurfaceMaintQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.iosurface-maint",
                                                 DISPATCH_QUEUE_SERIAL);
    _ioSurfaceTimerLock = [[NSObject alloc] init];
    _pipelineCache = [[NSMutableDictionary alloc] init];
    _volatileResources = [NSHashTable weakObjectsHashTable];
    _lastMallocReliefNs.store(0ULL, std::memory_order_relaxed);
    _mallocReliefFirstRequestNs.store(0ULL, std::memory_order_relaxed);
    _mallocReliefDeadlineNs.store(0ULL, std::memory_order_relaxed);
    _mallocReliefPending.store(false, std::memory_order_relaxed);
#if NM_V2_HAS_AIR_COMPILER
    _airCompilerActiveCompiles = 0u;
    _airCompilerLastUseNs = 0ULL;
    _airCompilerTeardownPending = NO;
#endif
    _timedOutRetained = [[NSMutableArray alloc] init];
    _transientBoPool = [[NSMutableArray alloc] init];
    _transientBoPoolBytes = 0ULL;
    _transientBoPoolEpoch = 1ULL;
    _ioSurfaceRootCond = [[NSCondition alloc] init];
    _liveIoSurfaceRoots = [[NSMutableArray alloc] init];
    _liveNoCopyRoots = [[NSMutableArray alloc] init];
    _liveHostImportAnchors = [[NSMutableArray alloc] init];
    _hostImportPruneThreshold = 64u;
    _activeSmallBufSlabs = [[NSMutableArray alloc] init];
    _idleSmallBufSlabs = [[NSMutableArray alloc] init];
    _hasPendingSmallSlices.store(false, std::memory_order_relaxed);
    _curShaderSlab = nil;
    _curSdsSlab = nil;
    _smallBufEpoch = 1ULL;
    _smallBufEpochAtomic.store(1ULL, std::memory_order_relaxed);
    _smallBufClosing = NO;
    _idleOwnedBoBytes = 0ULL;
    _idleOwnedTexBoBytes = 0ULL;
    _ownedBoPoolEpoch = 1ULL;
    _ownedBoPoolClosing = NO;
    _hasPendingOwnedBos.store(false, std::memory_order_relaxed);
    _diagNoCopyRootHits.store(0ULL, std::memory_order_relaxed);
    _diagNoCopyRootMisses.store(0ULL, std::memory_order_relaxed);
    _diagSmallBufSlabAllocs.store(0ULL, std::memory_order_relaxed);
    _diagSmallBufSliceAllocs.store(0ULL, std::memory_order_relaxed);
    _diagSmallBufDeferredFrees.store(0ULL, std::memory_order_relaxed);
    _diagShaderSlabAllocs.store(0ULL, std::memory_order_relaxed);
    _diagShaderSliceAllocs.store(0ULL, std::memory_order_relaxed);
    _diagSdsCompiled.store(0ULL, std::memory_order_relaxed);
    _diagSdsDedupHits.store(0ULL, std::memory_order_relaxed);
    _hasPendingSharedTransientBos.store(false, std::memory_order_relaxed);
    _diagTransientPoolHits.store(0ULL, std::memory_order_relaxed);
    _diagTransientPoolMisses.store(0ULL, std::memory_order_relaxed);
    _diagOwnedPoolHits.store(0ULL, std::memory_order_relaxed);
    _diagOwnedPoolMisses.store(0ULL, std::memory_order_relaxed);
    _diagBoTrimEvents.store(0ULL, std::memory_order_relaxed);
    _diagBoTrimBytes.store(0ULL, std::memory_order_relaxed);
    _diagPoolReinitN.store(0ULL, std::memory_order_relaxed);
    _diagPoolReinitUbwc.store(0ULL, std::memory_order_relaxed);
    _diagPoolReinitBytes.store(0ULL, std::memory_order_relaxed);
    _diagPoolStaleN.store(0ULL, std::memory_order_relaxed);
    _diagPoolStaleBytes.store(0ULL, std::memory_order_relaxed);
    _idleIoSurfaceLru = [[NSMutableArray alloc] init];
    _idleIoSurfaceBytes = 0ULL;
    _pendingDestroyIoSurfaceRoots = [[NSMutableArray alloc] init];
    _idleAndEvictingIoSurfaceBytes = 0ULL;
    _ioSurfaceCacheEpoch = 1ULL;
    _ioSurfaceTimerArmedDeadlineNs = 0ULL;
    _ioSurfaceCacheClosing = NO;
    _ioSurfaceCacheFaulted = NO;
    _directCommitLock = [[NSLock alloc] init];
    _shadowCond = [[NSCondition alloc] init];
    _liveShadowRoots = [[NSMutableArray alloc] init];
    _liveShadowRootCount.store(0u, std::memory_order_relaxed);
    _nextShadowBoGen = 1ULL;
    _nextDirectLeaseId = 0ULL;
    _nextCommittedDirectWriteId = 0ULL;
    _nextCpuPrepHoldId = 0ULL;
    _shadowClosing = NO;
    _diagDirectIoSurfaceImports.store(0ULL, std::memory_order_relaxed);
    _diagShadowImportAttempts.store(0ULL, std::memory_order_relaxed);
    _diagShadowImportFails.store(0ULL, std::memory_order_relaxed);
    _diagShadowAllocCount.store(0ULL, std::memory_order_relaxed);
    _diagShadowHitCount.store(0ULL, std::memory_order_relaxed);
    _diagShadowAllocBytes.store(0ULL, std::memory_order_relaxed);
    _diagShadowUploadCount.store(0ULL, std::memory_order_relaxed);
    _diagShadowWritebackCount.store(0ULL, std::memory_order_relaxed);
    _diagInlineSubmitCount.store(0ULL, std::memory_order_relaxed);
    _diagQueuedSubmitCount.store(0ULL, std::memory_order_relaxed);
    _pendingAsyncSubmits.store(0u, std::memory_order_relaxed);
    _asyncSubmitCond = [[NSCondition alloc] init];
    _baseLimitsFilled.store(false, std::memory_order_relaxed);
    _tier2HeapsReady.store(false, std::memory_order_relaxed);
    if (_ioSurfaceMaintQueue) {
        _ioSurfaceSweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioSurfaceMaintQueue);
        if (_ioSurfaceSweepTimer) {
            __weak NMV2DeviceState *weakSelf = self;
            dispatch_source_set_event_handler(_ioSurfaceSweepTimer, ^{
                NMV2DeviceState *strongSelf = weakSelf;
                if (strongSelf) {
                    [strongSelf _sweepExpiredIoSurfaceRoots];
                }
            });
            dispatch_source_set_timer(_ioSurfaceSweepTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER,
                                      25ULL * 1000ULL * 1000ULL);
            // Resume immediately so dealloc can always safely dispatch_source_cancel without trapping.
            dispatch_resume(_ioSurfaceSweepTimer);
        }
        // Listen for both system memory pressure and per-process jetsam/inactive limit warnings
        // (libdispatch private PROC_LIMIT_WARN=0x10 | PROC_LIMIT_CRITICAL=0x20, matching Switch GpuMemoryRelease).
        static constexpr unsigned long kNMV2MemPressureSystem =
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL;
        static constexpr unsigned long kNMV2MemPressureProcLimit = 0x10UL | 0x20UL;
        _ioSurfaceMemPressureSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            kNMV2MemPressureSystem | kNMV2MemPressureProcLimit,
            _ioSurfaceMaintQueue);
        if (!_ioSurfaceMemPressureSource) {
            _ioSurfaceMemPressureSource = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                kNMV2MemPressureSystem,
                _ioSurfaceMaintQueue);
        }
        if (_ioSurfaceMemPressureSource) {
            __weak NMV2DeviceState *weakSelf = self;
            dispatch_source_set_event_handler(_ioSurfaceMemPressureSource, ^{
                NMV2DeviceState *strongSelf = weakSelf;
                if (strongSelf) {
                    [strongSelf _respondToMemoryPressure];
                }
            });
            dispatch_resume(_ioSurfaceMemPressureSource);
        }
    }
    // Lazy _airCompiler creation: processes hitting 100% shader cache reuse never pay NIR/LLVM setup.
    return self;
}

// The answer to a memory-pressure event (warning, critical or a process-limit warning; the maintenance queue's
// DISPATCH_SOURCE_TYPE_MEMORYPRESSURE source above, which libdispatch feeds from the kernel's memorystatus levels).
// Volatile resources are emptied, the idle BO pools give everything back (idle IOSurface mappings, transient BOs,
// idle small-buffer slabs, the owned buffer and texture pools, the back end's IB pool), the pipeline caches are
// dropped and malloc is asked for relief.
// iceland GBO: the BO pool part is counted (events, and the bytes of owned BOs that left the pools: transient,
// small-buffer slab, owned buffer / texture and IB pool; an IOSurface mapping owns no memory and is not counted)
// and reported as bo_trim_n= / bo_trim_b= in the nmv2-pass-emit line and in an nmv2-bo-trim line per event.
// NATIVE_METAL_DISABLE_BO_TRIM=1 (one process) or the boot word nm-bo-trim=0 (every process) leaves the pools
// alone on pressure (their idle timers still empty them).
// The idea of emptying the driver's BO cache on DISPATCH_SOURCE_TYPE_MEMORYPRESSURE is also Turnip's darwin back
// end's: UniXNU/UniXNU caffd5d and b624df5 (patches/mesa/turnip-darwin-kmd.patch, tu_knl_darwin.cc, SPDX MIT).
- (void)_respondToMemoryPressure {
    const bool boTrim = nm_v2_bo_trim_enabled();
    const uint64_t nowNs = nm_v2_uptime_ns();
    uint64_t trimmedBytes = 0ULL;
    (void)[self _purgeVolatileResourcesForce:YES atNs:nowNs];
    if (boTrim) {
        [self _purgeIdleIoSurfaceRootsForFault:NO bumpEpoch:NO preserveLivePublishers:YES];
        trimmedBytes += [self _purgeTransientBoPool];
        trimmedBytes += [self _purgeSmallBufferSlabsForFault:NO];
        trimmedBytes += [self _purgeOwnedBoPoolForFault:NO];
    }
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropPipelines = nil;
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropStitched = nil;
    NMV2_LOCK(self) {
        if (_pipelineCache.count > 64u) {
            dropPipelines = _pipelineCache;
            _pipelineCache = [[NSMutableDictionary alloc] init];
        }
        if (_stitchedLibCache.count > 0u) {
            dropStitched = _stitchedLibCache;
            _stitchedLibCache = [[NSMutableDictionary alloc] init];
        }
    }
    dropPipelines = nil;
    dropStitched = nil;
    if (boTrim && _dev) {
        uint64_t ibBytes = 0ULL;
        if (nm_v2_device_pooled_ib_bytes(_dev, &ibBytes) == NM_V2_OK) {
            trimmedBytes += ibBytes;
        }
        nm_v2_device_purge_pools(_dev);
    }
    if (boTrim) {
        const uint64_t events = _diagBoTrimEvents.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
        const uint64_t total = _diagBoTrimBytes.fetch_add(trimmedBytes, std::memory_order_relaxed) + trimmedBytes;
        os_log(nm_v2_os_log(), "nmv2-bo-trim n=%llu bytes=%llu total=%llu",
               (unsigned long long)events, (unsigned long long)trimmedBytes, (unsigned long long)total);
    }
    [self _scheduleDebouncedMallocRelief];
}

// iceland PRST (0037): one recycled texture BO handed out of the owned pool. Counted, and logged at a low rate (the
// 1st, 8th, 64th and 512th, then every 1024th) as
//   nmv2-pool-reinit on=1 n= ubwc= bytes=     re-initialised (zeroed / UBWC reset, lines cleaned), switch on;
//   nmv2-pool-reinit on=0 stale= stale_b=     render targets handed out unzeroed, NATIVE_METAL_DISABLE_POOL_REINIT=1
// and on the nmv2-pass-emit line as pool_ri= pool_ri_b= pool_stale=.
- (void)_notePoolTextureReuseBytes:(uint64_t)bytes ubwc:(BOOL)ubwc reinitialised:(BOOL)reinitialised {
    auto lowRate = [](uint64_t c) -> bool {
        return c == 1ULL || c == 8ULL || c == 64ULL || c == 512ULL || (c & 1023ULL) == 0ULL;
    };
    if (nm_v2_pool_reinit_enabled()) {
        if (!reinitialised) return;
        const uint64_t n = _diagPoolReinitN.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
        const uint64_t u = ubwc ? (_diagPoolReinitUbwc.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL)
                                : _diagPoolReinitUbwc.load(std::memory_order_relaxed);
        const uint64_t b = _diagPoolReinitBytes.fetch_add(bytes, std::memory_order_relaxed) + bytes;
        if (lowRate(n)) {
            os_log(nm_v2_os_log(), "nmv2-pool-reinit on=1 n=%llu ubwc=%llu bytes=%llu",
                   (unsigned long long)n, (unsigned long long)u, (unsigned long long)b);
        }
    } else if (!reinitialised) {
        const uint64_t s = _diagPoolStaleN.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
        const uint64_t b = _diagPoolStaleBytes.fetch_add(bytes, std::memory_order_relaxed) + bytes;
        if (lowRate(s)) {
            os_log(nm_v2_os_log(), "nmv2-pool-reinit on=0 stale=%llu stale_b=%llu",
                   (unsigned long long)s, (unsigned long long)b);
        }
    }
}

- (NMV2TransientBO *)_popTransientBOForKind:(uint16_t)kind alignedBytes:(uint64_t)alignedBytes {
    if (alignedBytes == 0ULL || alignedBytes > kNMV2TransientPoolMaxBoBytes) return nil;
    if (_hasPendingSharedTransientBos.load(std::memory_order_acquire)) {
        [self _reapPendingSharedTransientBos];
    }
    NMV2_LOCK(self) {
        for (NSInteger i = (NSInteger)_transientBoPool.count - 1; i >= 0; --i) {
            NMV2TransientBO *bo = _transientBoPool[(NSUInteger)i];
            if (bo && bo->_res.token_id != 0 && bo->_res.cpu_ptr &&
                bo->_res.token_kind == kind && bo->_res.size_bytes == alignedBytes) {
                [_transientBoPool removeObjectAtIndex:(NSUInteger)i];
                if (_transientBoPoolBytes >= bo->_res.size_bytes) {
                    _transientBoPoolBytes -= bo->_res.size_bytes;
                } else {
                    _transientBoPoolBytes = 0ULL;
                }
                bo->_checkedOut = YES;
                bo->_poolEpoch = _transientBoPoolEpoch;
                _diagTransientPoolHits.fetch_add(1ULL, std::memory_order_relaxed);
                return bo;
            }
        }
    }
    _diagTransientPoolMisses.fetch_add(1ULL, std::memory_order_relaxed);
    return nil;
}

- (void)_recycleTransientBO:(NMV2TransientBO *)bo {
    if (!bo || !bo->_poolEligible || bo->_res.token_id == 0 || !bo->_res.cpu_ptr ||
        bo->_res.size_bytes == 0ULL || bo->_res.size_bytes > kNMV2TransientPoolMaxBoBytes) {
        return;
    }
    uint64_t recycleDeadline = 0ULL;
    NMV2_LOCK(self) {
        if (!bo->_checkedOut) return;
        bo->_checkedOut = NO;
        // Never re-pool a BO checked out before a fault/purge epoch bump!
        if (bo->_poolEpoch != _transientBoPoolEpoch) return;
        if (_transientBoPool.count < kNMV2TransientPoolMaxCount &&
            _transientBoPoolBytes + bo->_res.size_bytes <= nm_v2_transient_pool_max_bytes()) {
            const uint64_t nowNs = nm_v2_uptime_ns();
            bo->_idleSinceNs = nowNs;
            [_transientBoPool addObject:bo];
            _transientBoPoolBytes += bo->_res.size_bytes;
            recycleDeadline = (nowNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                ? (nowNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
        }
    }
    if (recycleDeadline != 0ULL) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:recycleDeadline];
    }
}

- (NMV2TransientBO *)_allocSharedArenaSliceForDevice:(id<MTLDevice>)device
                                              isDesc:(BOOL)isDesc
                                          sliceBytes:(size_t)sliceBytes
                                           outOffset:(uint64_t *)outOffset {
    if (outOffset) *outOffset = 0ULL;
    if (!_dev || !device || sliceBytes == 0) return nil;
    const uint64_t chunkBytes = isDesc ? nm_v2_desc_arena_chunk_bytes() : nm_v2_data_arena_chunk_bytes();
    const uint16_t kind = isDesc ? NM_RES_DESCRIPTOR_POOL : NM_RES_BUFFER;
    if ((uint64_t)sliceBytes > chunkBytes) return nil;
    // Fast path: bump pointer inside current device-wide active chunk (~15 ns leaf lock).
    // R14-2: Sample `nm_v2_uptime_ns()` once per 16 slices (~30 us) on the hot bump path so
    // `clock_gettime_nsec_np`/`mach_timebase_info` does not burn CPU on every draw/dispatch.
    NMV2_LOCK_RAW(_sharedArenaLock) {
        NMV2TransientBO *cur = isDesc ? _sharedDescArenaChunk : _sharedDataArenaChunk;
        uint64_t &curOff = isDesc ? _sharedDescArenaOffset : _sharedDataArenaOffset;
        if (cur && cur->_res.cpu_ptr && curOff + (uint64_t)sliceBytes <= cur->_res.size_bytes) {
            if (outOffset) *outOffset = curOff;
            curOff += (uint64_t)sliceBytes;
            uint32_t &tick = isDesc ? _sharedDescAllocTick : _sharedDataAllocTick;
            uint64_t &lastNs = isDesc ? _sharedDescLastUseNs : _sharedDataLastUseNs;
            if (((tick++ & 15u) == 0u) || lastNs == 0ULL) {
                lastNs = nm_v2_uptime_ns();
            }
            return cur;
        }
    }
    const uint64_t nowNs = nm_v2_uptime_ns();

    // Slow path (once per 512 KiB / 1 MiB): pop from _transientBoPool or allocate strictly
    // OUTSIDE _sharedArenaLock so concurrent threads never stall behind BO_ALLOC.
    NMV2TransientBO *fresh = [self _popTransientBOForKind:kind alignedBytes:chunkBytes];
    if (!fresh) {
        NmV2ResourceInfo info{};
        if (nm_v2_resource_alloc(_dev, kind, chunkBytes, 4096, NM_FMT_NONE,
                                 (uint32_t)chunkBytes, 1, (uint32_t)chunkBytes, 0,
                                 &info) != NM_V2_OK ||
            info.token_id == 0 || !info.cpu_ptr) {
            return nil;
        }
        fresh = [[NMV2TransientBO alloc] init];
        fresh->_device = device;
        fresh->_backendBox = _backendBox;
        fresh->_res = info;
        fresh->_poolEligible = (info.size_bytes <= kNMV2TransientPoolMaxBoBytes);
        fresh->_checkedOut = fresh->_poolEligible;
        if (fresh->_poolEligible) {
            NMV2_LOCK(self) {
                fresh->_poolEpoch = _transientBoPoolEpoch;
            }
        }
    } else {
        fresh->_device = device;
    }
    fresh->_sharedArena = YES;
    fresh->_highWaterBytes = (size_t)fresh->_res.size_bytes;

    NMV2TransientBO *chosen = nil;
    __attribute__((objc_precise_lifetime)) NMV2TransientBO *replaced = nil;
    BOOL returnUnusedFresh = NO;
    NMV2_LOCK_RAW(_sharedArenaLock) {
        NMV2TransientBO *cur = isDesc ? _sharedDescArenaChunk : _sharedDataArenaChunk;
        uint64_t &curOff = isDesc ? _sharedDescArenaOffset : _sharedDataArenaOffset;
        if (cur && cur->_res.cpu_ptr && curOff + (uint64_t)sliceBytes <= cur->_res.size_bytes) {
            // Another thread already installed a fresh chunk while we allocated ours.
            if (outOffset) *outOffset = curOff;
            curOff += (uint64_t)sliceBytes;
            chosen = cur;
            returnUnusedFresh = YES;
        } else {
            replaced = cur;
            if (isDesc) {
                _sharedDescArenaChunk = fresh;
                _sharedDescArenaOffset = (uint64_t)sliceBytes;
                _sharedDescLastUseNs = nowNs;
            } else {
                _sharedDataArenaChunk = fresh;
                _sharedDataArenaOffset = (uint64_t)sliceBytes;
                _sharedDataLastUseNs = nowNs;
            }
            if (outOffset) *outOffset = 0ULL;
            chosen = fresh;
        }
    }
    if (returnUnusedFresh) {
        fresh->_sharedArena = NO;
        [self _recycleTransientBO:fresh];
    }
    // Release old active chunk reference strictly outside _sharedArenaLock (may trigger dealloc).
    replaced = nil;
    const uint64_t arenaDeadline = (nowNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
        ? (nowNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
    [self _scheduleIoSurfaceSweepForDeadlineNs:arenaDeadline];
    return chosen;
}

- (BOOL)_tryRecycleSharedTransientBoResource:(NmV2ResourceInfo)res epoch:(uint64_t)epoch {
    if (!_dev || res.token_id == 0 || !res.cpu_ptr ||
        res.size_bytes == 0ULL || res.size_bytes > kNMV2TransientPoolMaxBoBytes) {
        return NO;
    }
    // 0-trap status-page lease check strictly OUTSIDE locks!
    uint32_t reusable = 0u;
    const int32_t rc = nm_v2_resource_try_retire_for_reuse(
        _dev, res.token_id, res.token_generation, res.token_kind, res.token_flags, &reusable);
    if (rc != NM_V2_OK) {
        return NO;
    }
    if (reusable == 0u) {
        BOOL queued = NO;
        uint64_t retryDeadline = 0ULL;
        NMV2_LOCK(self) {
            if (epoch == _transientBoPoolEpoch &&
                _pendingSharedTransientBos.size() < kNMV2PendingSharedTransientMax) {
                _pendingSharedTransientBos.emplace_back(res, epoch);
                _hasPendingSharedTransientBos.store(true, std::memory_order_release);
                queued = YES;
                const uint64_t nowNs = nm_v2_uptime_ns();
                retryDeadline = (nowNs <= UINT64_MAX - 500ULL * 1000ULL * 1000ULL)
                    ? (nowNs + 500ULL * 1000ULL * 1000ULL) : UINT64_MAX;
            }
        }
        if (queued && retryDeadline != 0ULL) {
            [self _scheduleIoSurfaceSweepForDeadlineNs:retryDeadline];
        }
        return queued;
    }
    NMV2TransientBO *wrapper = [[NMV2TransientBO alloc] init];
    wrapper->_backendBox = _backendBox;
    wrapper->_res = res;
    wrapper->_poolEligible = YES;
    wrapper->_checkedOut = NO;
    wrapper->_sharedArena = NO;
    wrapper->_poolEpoch = epoch;
    wrapper->_highWaterBytes = (size_t)res.size_bytes;
    BOOL accepted = NO;
    uint64_t recycleDeadline = 0ULL;
    NMV2_LOCK(self) {
        if (epoch == _transientBoPoolEpoch &&
            _transientBoPool.count < kNMV2TransientPoolMaxCount &&
            _transientBoPoolBytes + res.size_bytes <= nm_v2_transient_pool_max_bytes()) {
            const uint64_t nowNs = nm_v2_uptime_ns();
            wrapper->_idleSinceNs = nowNs;
            [_transientBoPool addObject:wrapper];
            _transientBoPoolBytes += res.size_bytes;
            accepted = YES;
            recycleDeadline = (nowNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                ? (nowNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
        }
    }
    if (accepted && recycleDeadline != 0ULL) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:recycleDeadline];
    }
    if (!accepted) {
        // Clear wrapper token so wrapper dealloc doesn't double-destroy `res` (caller will destroy).
        wrapper->_res = NmV2ResourceInfo{};
    }
    return accepted;
}

- (void)_reapPendingSharedTransientBos {
    if (!_dev || !_hasPendingSharedTransientBos.load(std::memory_order_acquire)) return;
    std::vector<std::pair<NmV2ResourceInfo, uint64_t>> batch;
    NMV2_LOCK(self) {
        if (_pendingSharedTransientBos.empty()) {
            _hasPendingSharedTransientBos.store(false, std::memory_order_release);
            return;
        }
        batch.swap(_pendingSharedTransientBos);
        _hasPendingSharedTransientBos.store(false, std::memory_order_release);
    }
    std::vector<std::pair<NmV2ResourceInfo, uint64_t>> ready;
    std::vector<std::pair<NmV2ResourceInfo, uint64_t>> stillBusy;
    std::vector<NmV2ResourceInfo> toDestroy;
    const size_t nBatch = batch.size();
    std::vector<uint64_t> bIds(nBatch);
    std::vector<uint32_t> bGens(nBatch);
    std::vector<uint16_t> bKinds(nBatch);
    std::vector<uint16_t> bFlags(nBatch);
    std::vector<uint32_t> bReuse(nBatch, 0u);
    for (size_t i = 0; i < nBatch; ++i) {
        bIds[i] = batch[i].first.token_id;
        bGens[i] = batch[i].first.token_generation;
        bKinds[i] = batch[i].first.token_kind;
        bFlags[i] = batch[i].first.token_flags;
    }
    const int32_t brc = nm_v2_resources_try_retire_for_reuse_batch(
        _dev, bIds.data(), bGens.data(), bKinds.data(), bFlags.data(),
        (uint32_t)nBatch, bReuse.data());
    for (size_t i = 0; i < nBatch; ++i) {
        if (brc == NM_V2_OK && bReuse[i] == 1u) {
            ready.push_back(batch[i]);
        } else if (brc == NM_V2_OK && bReuse[i] == 0u) {
            stillBusy.push_back(batch[i]);
        } else {
            toDestroy.push_back(batch[i].first);
        }
    }
    const uint64_t nowNs = nm_v2_uptime_ns();
    uint64_t recycleDeadline = 0ULL;
    NMV2_LOCK(self) {
        for (const auto &it : ready) {
            if (it.second == _transientBoPoolEpoch &&
                _transientBoPool.count < kNMV2TransientPoolMaxCount &&
                _transientBoPoolBytes + it.first.size_bytes <= nm_v2_transient_pool_max_bytes()) {
                NMV2TransientBO *wrapper = [[NMV2TransientBO alloc] init];
                wrapper->_backendBox = _backendBox;
                wrapper->_res = it.first;
                wrapper->_poolEligible = YES;
                wrapper->_checkedOut = NO;
                wrapper->_sharedArena = NO;
                wrapper->_poolEpoch = it.second;
                wrapper->_highWaterBytes = (size_t)it.first.size_bytes;
                wrapper->_idleSinceNs = nowNs;
                [_transientBoPool addObject:wrapper];
                _transientBoPoolBytes += it.first.size_bytes;
                recycleDeadline = (nowNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                    ? (nowNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
            } else {
                toDestroy.push_back(it.first);
            }
        }
        for (const auto &it : stillBusy) {
            if (it.second == _transientBoPoolEpoch &&
                _pendingSharedTransientBos.size() < kNMV2PendingSharedTransientMax) {
                _pendingSharedTransientBos.push_back(it);
                const uint64_t retry500 = (nowNs <= UINT64_MAX - 500ULL * 1000ULL * 1000ULL)
                    ? (nowNs + 500ULL * 1000ULL * 1000ULL) : UINT64_MAX;
                if (recycleDeadline == 0ULL || retry500 < recycleDeadline) {
                    recycleDeadline = retry500;
                }
            } else {
                toDestroy.push_back(it.first);
            }
        }
        if (!_pendingSharedTransientBos.empty()) {
            _hasPendingSharedTransientBos.store(true, std::memory_order_release);
        }
    }
    for (const NmV2ResourceInfo &r : toDestroy) {
        if (r.token_id != 0) {
            nm_v2_resource_destroy(_dev, r.token_id, r.token_generation, r.token_kind, r.token_flags);
        }
    }
    if (recycleDeadline != 0ULL) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:recycleDeadline];
    }
}

- (uint64_t)_purgeTransientBoPool {
    uint64_t droppedBytes = 0ULL;
    __attribute__((objc_precise_lifetime)) NSArray<NMV2TransientBO *> *evicted = nil;
    __attribute__((objc_precise_lifetime)) NMV2TransientBO *dropDesc = nil;
    __attribute__((objc_precise_lifetime)) NMV2TransientBO *dropData = nil;
    std::vector<std::pair<NmV2ResourceInfo, uint64_t>> dropPending;
    NMV2_LOCK_RAW(_sharedArenaLock) {
        dropDesc = _sharedDescArenaChunk;
        _sharedDescArenaChunk = nil;
        _sharedDescArenaOffset = 0ULL;
        dropData = _sharedDataArenaChunk;
        _sharedDataArenaChunk = nil;
        _sharedDataArenaOffset = 0ULL;
    }
    NMV2_LOCK(self) {
        _transientBoPoolEpoch += 1ULL;
        if (_transientBoPool.count > 0) {
            evicted = [_transientBoPool copy];
            [_transientBoPool removeAllObjects];
        }
        droppedBytes += _transientBoPoolBytes;
        _transientBoPoolBytes = 0ULL;
        dropPending.swap(_pendingSharedTransientBos);
        _hasPendingSharedTransientBos.store(false, std::memory_order_release);
    }
    for (const auto &it : dropPending) {
        if (_dev && it.first.token_id != 0) {
            droppedBytes += it.first.size_bytes;
            nm_v2_resource_destroy(_dev, it.first.token_id, it.first.token_generation,
                                   it.first.token_kind, it.first.token_flags);
        }
    }
    // `objc_precise_lifetime` guarantees ARC releases strictly AFTER all locks.
    dropDesc = nil;
    dropData = nil;
    evicted = nil;
    return droppedBytes;
}

- (uint64_t)_trimExpiredTransientBosAtNs:(uint64_t)nowNs {
    if (_hasPendingSharedTransientBos.load(std::memory_order_acquire)) {
        [self _reapPendingSharedTransientBos];
    }
    uint64_t nextDeadline = UINT64_MAX;
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2TransientBO *> *evicted = nil;
    __attribute__((objc_precise_lifetime)) NMV2TransientBO *dropDesc = nil;
    __attribute__((objc_precise_lifetime)) NMV2TransientBO *dropData = nil;
    NMV2_LOCK_RAW(_sharedArenaLock) {
        if (_sharedDescArenaChunk) {
            if (nowNs >= _sharedDescLastUseNs && (nowNs - _sharedDescLastUseNs) >= kNMV2TransientPoolIdleTtlNs) {
                dropDesc = _sharedDescArenaChunk;
                _sharedDescArenaChunk = nil;
                _sharedDescArenaOffset = 0ULL;
            } else {
                const uint64_t d = (_sharedDescLastUseNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                    ? (_sharedDescLastUseNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
                if (d < nextDeadline) nextDeadline = d;
            }
        }
        if (_sharedDataArenaChunk) {
            if (nowNs >= _sharedDataLastUseNs && (nowNs - _sharedDataLastUseNs) >= kNMV2TransientPoolIdleTtlNs) {
                dropData = _sharedDataArenaChunk;
                _sharedDataArenaChunk = nil;
                _sharedDataArenaOffset = 0ULL;
            } else {
                const uint64_t d = (_sharedDataLastUseNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                    ? (_sharedDataLastUseNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
                if (d < nextDeadline) nextDeadline = d;
            }
        }
    }
    NMV2_LOCK(self) {
        for (NSInteger i = (NSInteger)_transientBoPool.count - 1; i >= 0; --i) {
            NMV2TransientBO *bo = _transientBoPool[(NSUInteger)i];
            if (!bo || (nowNs >= bo->_idleSinceNs && (nowNs - bo->_idleSinceNs) >= kNMV2TransientPoolIdleTtlNs)) {
                if (bo && _transientBoPoolBytes >= bo->_res.size_bytes) {
                    _transientBoPoolBytes -= bo->_res.size_bytes;
                } else if (bo) {
                    _transientBoPoolBytes = 0ULL;
                }
                [_transientBoPool removeObjectAtIndex:(NSUInteger)i];
                if (bo) {
                    if (!evicted) evicted = [[NSMutableArray alloc] init];
                    [evicted addObject:bo];
                }
            } else {
                const uint64_t d = (bo->_idleSinceNs <= UINT64_MAX - kNMV2TransientPoolIdleTtlNs)
                    ? (bo->_idleSinceNs + kNMV2TransientPoolIdleTtlNs) : UINT64_MAX;
                if (d < nextDeadline) nextDeadline = d;
            }
        }
    }
    dropDesc = nil;
    dropData = nil;
    evicted = nil;
    if (_dev && nowNs != UINT64_MAX) {
        uint64_t rustRetryMs = 0ULL;
        if (nm_v2_device_sweep_idle_pools(_dev, 3000ULL, &rustRetryMs) == NM_V2_OK && rustRetryMs > 0ULL) {
            const uint64_t deltaNs = (rustRetryMs <= UINT64_MAX / 1000000ULL)
                ? (rustRetryMs * 1000000ULL) : UINT64_MAX;
            const uint64_t rustDeadline = (nowNs <= UINT64_MAX - deltaNs)
                ? (nowNs + deltaNs) : UINT64_MAX;
            if (rustDeadline < nextDeadline) nextDeadline = rustDeadline;
        }
    }
    return nextDeadline;
}

- (NMV2TransientBO *)_ensurePvtMemBOForTotalBytes:(uint64_t)totalBytes perItem:(uint32_t)perItem perWave:(BOOL)perWave {
    if (totalBytes == 0ULL || perItem == 0u || !_dev) return nil;
    // Bucket PVT_MEM BOs by perItem size (512, 1024, 2048, 4096, 8192...) so overlapping
    // waves/SPs from consecutive draws or dispatches with different (perItem, perSp) NEVER
    // collide inside the same scratch BO (fixes Cyberpunk 2077 4-MRT / compute GPU hang!).
    uint32_t bucket = 0u;
    uint32_t sz = 512u;
    while (sz < perItem && bucket < 7u) {
        sz <<= 1u;
        ++bucket;
    }
    const uint64_t alignedBytes = (totalBytes + 4095ULL) & ~4095ULL;
    NMV2_LOCK(self) {
        NMV2TransientBO *existing = perWave ? _wavePvtMemBOs[bucket] : _fiberPvtMemBOs[bucket];
        if (existing && existing->_res.token_id != 0 && existing->_res.size_bytes >= alignedBytes) {
            return existing;
        }
        NmV2ResourceInfo info{};
        if (nm_v2_resource_alloc(_dev, NM_RES_BUFFER, alignedBytes, 4096, NM_FMT_NONE,
                                 (uint32_t)std::min<uint64_t>(alignedBytes, UINT32_MAX), 1u,
                                 (uint32_t)std::min<uint64_t>(alignedBytes, UINT32_MAX),
                                 0ULL, &info) != NM_V2_OK ||
            info.token_id == 0 || info.gpu_va == 0ULL) {
            nm_v2_diag_logf("PVT_MEM alloc failed bytes=%llu perItem=%u perWave=%d",
                            (unsigned long long)alignedBytes, perItem, (int)perWave);
            return nil;
        }
        NMV2TransientBO *bo = [[NMV2TransientBO alloc] init];
        bo->_backendBox = _backendBox;
        bo->_res = info;
        if (perWave) _wavePvtMemBOs[bucket] = bo;
        else _fiberPvtMemBOs[bucket] = bo;
        return bo;
    }
}

- (void)_scheduleIoSurfaceSweepForDeadlineNs:(uint64_t)deadlineNs {
    if (!_ioSurfaceTimerLock || deadlineNs == 0ULL) return;
    NMV2_LOCK_RAW(_ioSurfaceTimerUnfairLock) {
        if (!_ioSurfaceSweepTimer) return;
        if (_ioSurfaceTimerArmedDeadlineNs == 0ULL || deadlineNs < _ioSurfaceTimerArmedDeadlineNs) {
            _ioSurfaceTimerArmedDeadlineNs = deadlineNs;
            const uint64_t nowNs = nm_v2_uptime_ns();
            const uint64_t delayNs = (deadlineNs > nowNs) ? (deadlineNs - nowNs) : 1000000ULL;
            dispatch_source_set_timer(_ioSurfaceSweepTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs),
                                      DISPATCH_TIME_FOREVER,
                                      25ULL * 1000ULL * 1000ULL);
        }
    }
}

- (BOOL)_hasIdleOrPendingIoSurfaceRoots {
    [_ioSurfaceRootCond lock];
    const BOOL any = (_idleIoSurfaceLru.count > 0 ||
                      _pendingDestroyIoSurfaceRoots.count > 0 ||
                      _idleAndEvictingIoSurfaceBytes > 0ULL);
    [_ioSurfaceRootCond unlock];
    return any;
}

// Destroy roots already marked `_state == Destroying` & `_destroyInFlight == YES` strictly OUTSIDE
// `_ioSurfaceRootCond`. Only confirms removal, returns idle budget, and calls `CFRelease(iosurface)`
// AFTER kernel `BO_FREE` returns `NM_V2_DESTROY_FREED` (preventing stale SMMU aliases & int-233/234).
- (void)_destroyMarkedIoSurfaceRoots:(NSArray<NMV2IoSurfaceRoot *> *)roots {
    if (!roots || roots.count == 0) return;
    // Drain any queued async commits before releasing IOSurface BOs so `last_submitted_fence`
    // and registry leases reflect all in-flight command buffers before `nm_v2_resource_destroy_ex`.
    nm_v2_device_drain_pending_submits_for_purge(self);
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2IoSurfaceRoot *> *freedRoots = [[NSMutableArray alloc] init];
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2IoSurfaceRoot *> *pendingRoots = [[NSMutableArray alloc] init];
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2IoSurfaceRoot *> *failedRoots = [[NSMutableArray alloc] init];
    for (NMV2IoSurfaceRoot *r in roots) {
        if (!r) continue;
        NmV2Device *dev = r->_backendBox ? r->_backendBox->_dev : _dev;
        uint32_t destroyStatus = NM_V2_DESTROY_FREED;
        if (r->_res.token_id != 0 && dev) {
            (void)nm_v2_resource_destroy_ex(dev, r->_res.token_id, r->_res.token_generation,
                                            r->_res.token_kind, r->_res.token_flags,
                                            &destroyStatus);
        }
        if (destroyStatus == NM_V2_DESTROY_FREED) {
            [freedRoots addObject:r];
        } else if (destroyStatus == NM_V2_DESTROY_PENDING) {
            [pendingRoots addObject:r];
        } else {
            [failedRoots addObject:r];
        }
    }

    std::vector<IOSurfaceRef> surfsToRelease;
    surfsToRelease.reserve(freedRoots.count);
    BOOL needPendingRetryTimer = NO;
    [_ioSurfaceRootCond lock];
    for (NMV2IoSurfaceRoot *r in freedRoots) {
        r->_res.token_id = 0;
        r->_destroyInFlight = NO;
        if (r->_iosurface) {
            surfsToRelease.push_back(r->_iosurface);
            r->_iosurface = nullptr;
        }
        if (r->_chargedToIdleBudget) {
            if (_idleAndEvictingIoSurfaceBytes >= r->_totalPinBytes) {
                _idleAndEvictingIoSurfaceBytes -= r->_totalPinBytes;
            } else {
                _idleAndEvictingIoSurfaceBytes = 0ULL;
            }
            r->_chargedToIdleBudget = NO;
        }
        [_liveIoSurfaceRoots removeObjectIdenticalTo:r];
        [_pendingDestroyIoSurfaceRoots removeObjectIdenticalTo:r];
    }
    for (NMV2IoSurfaceRoot *r in pendingRoots) {
        r->_state = NMV2IoSurfaceRootStateDestroying;
        r->_destroyInFlight = NO;
        if ([_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:r] == NSNotFound) {
            [_pendingDestroyIoSurfaceRoots addObject:r];
        }
        needPendingRetryTimer = YES;
    }
    for (NMV2IoSurfaceRoot *r in failedRoots) {
        r->_state = NMV2IoSurfaceRootStateDestroyFailed;
        r->_destroyInFlight = NO;
        if ([_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:r] == NSNotFound) {
            [_pendingDestroyIoSurfaceRoots addObject:r];
        }
        needPendingRetryTimer = YES;
    }
    const BOOL closing = _ioSurfaceCacheClosing;
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];

    for (IOSurfaceRef surf : surfsToRelease) {
        if (surf) CFRelease(surf);
    }
    if (needPendingRetryTimer && !closing) {
        // P1 #5: Schedule bounded maintenance poll so a PENDING/FAILED root whose fence retired
        // concurrently can never stay stranded on an otherwise-idle device.
        const uint64_t nowNs = nm_v2_uptime_ns();
        const uint64_t retryDeadline = (nowNs <= UINT64_MAX - 100ULL * 1000ULL * 1000ULL)
            ? (nowNs + 100ULL * 1000ULL * 1000ULL)
            : UINT64_MAX;
        [self _scheduleIoSurfaceSweepForDeadlineNs:retryDeadline];
    }
    freedRoots = nil;
    pendingRoots = nil;
    failedRoots = nil;
}

- (void)_reapPendingDestroyIoSurfaceRoots {
    NSMutableArray<NMV2IoSurfaceRoot *> *toReap = nil;
    [_ioSurfaceRootCond lock];
    if (_pendingDestroyIoSurfaceRoots.count > 0) {
        for (NMV2IoSurfaceRoot *r in _pendingDestroyIoSurfaceRoots) {
            if (r && !r->_destroyInFlight) {
                r->_destroyInFlight = YES;
                if (!toReap) toReap = [[NSMutableArray alloc] init];
                [toReap addObject:r];
            }
        }
    }
    [_ioSurfaceRootCond unlock];
    if (toReap.count > 0) {
        [self _destroyMarkedIoSurfaceRoots:toReap];
    }
}

- (void)_sweepExpiredIoSurfaceRoots {
    if (_ioSurfaceTimerLock) {
        NMV2_LOCK_RAW(_ioSurfaceTimerUnfairLock) {
            _ioSurfaceTimerArmedDeadlineNs = 0ULL;
        }
    }
    NSMutableArray<NMV2IoSurfaceRoot *> *toDestroy = nil;
    const uint64_t nowNs = nm_v2_uptime_ns();
    [_ioSurfaceRootCond lock];
    if (_ioSurfaceCacheClosing) {
        [_ioSurfaceRootCond unlock];
        return;
    }
    for (NSInteger i = (NSInteger)_idleIoSurfaceLru.count - 1; i >= 0; --i) {
        NMV2IoSurfaceRoot *r = _idleIoSurfaceLru[(NSUInteger)i];
        const BOOL expired = (!r ||
                              (!nm_v2_root_is_live_companion_publisher(r) &&
                               ((nowNs >= r->_idleSinceNs && (nowNs - r->_idleSinceNs) >= nm_v2_iosurface_idle_ttl_ns()) ||
                                !nm_v2_root_has_external_owner(r, 0))));
        if (expired) {
            [_idleIoSurfaceLru removeObjectAtIndex:(NSUInteger)i];
            if (r) {
                if (_idleIoSurfaceBytes >= r->_totalPinBytes) _idleIoSurfaceBytes -= r->_totalPinBytes;
                else _idleIoSurfaceBytes = 0ULL;
                r->_state = NMV2IoSurfaceRootStateDestroying;
                r->_destroyInFlight = YES;
                _diagIoSurfaceEvictions += 1ULL;
                if (!toDestroy) toDestroy = [[NSMutableArray alloc] init];
                [toDestroy addObject:r];
            }
        }
    }
    for (NMV2IoSurfaceRoot *r in _pendingDestroyIoSurfaceRoots) {
        if (r && !r->_destroyInFlight) {
            r->_destroyInFlight = YES;
            if (!toDestroy) toDestroy = [[NSMutableArray alloc] init];
            [toDestroy addObject:r];
        }
    }
    [_ioSurfaceRootCond unlock];

    if (toDestroy.count > 0) {
        [self _destroyMarkedIoSurfaceRoots:toDestroy];
    }

    uint64_t nextDeadline = [self _trimExpiredOwnedTexBosAtNs:nowNs];
    const uint64_t transientDeadline = [self _trimExpiredTransientBosAtNs:nowNs];
    if (transientDeadline < nextDeadline) nextDeadline = transientDeadline;
    const uint64_t volDeadline = [self _purgeVolatileResourcesForce:NO atNs:nowNs];
    if (volDeadline < nextDeadline) nextDeadline = volDeadline;
    [_ioSurfaceRootCond lock];
    if (!_ioSurfaceCacheClosing) {
        const uint64_t ttl = nm_v2_iosurface_idle_ttl_ns();
        for (NMV2IoSurfaceRoot *r in _idleIoSurfaceLru) {
            if (!r) continue;
            uint64_t d = (r->_idleSinceNs <= UINT64_MAX - ttl)
                ? (r->_idleSinceNs + ttl)
                : UINT64_MAX;
            // Live externally-owned UBWC/XR10 publishers stay pinned past initial idle TTL until
            // external ownership drops; re-poll at ttl cadence instead of 0ms spin.
            if (d <= nowNs) {
                d = (nowNs <= UINT64_MAX - ttl) ? (nowNs + ttl) : UINT64_MAX;
            }
            if (d < nextDeadline) nextDeadline = d;
        }
        if (_pendingDestroyIoSurfaceRoots.count > 0) {
            const uint64_t curNs = nm_v2_uptime_ns();
            const uint64_t pendingRetry = (curNs <= UINT64_MAX - 200ULL * 1000ULL * 1000ULL)
                ? (curNs + 200ULL * 1000ULL * 1000ULL)
                : UINT64_MAX;
            if (pendingRetry < nextDeadline) nextDeadline = pendingRetry;
        }
    }
    [_ioSurfaceRootCond unlock];
    if (nextDeadline != UINT64_MAX) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:nextDeadline];
    }
}

- (BOOL)_purgeIdleIoSurfaceRootsForFault:(BOOL)faulted bumpEpoch:(BOOL)bumpEpoch {
    return [self _purgeIdleIoSurfaceRootsForFault:faulted bumpEpoch:bumpEpoch preserveLivePublishers:NO];
}

- (BOOL)_purgeIdleIoSurfaceRootsForFault:(BOOL)faulted
                               bumpEpoch:(BOOL)bumpEpoch
                  preserveLivePublishers:(BOOL)preserveLivePublishers {
    NSMutableArray<NMV2IoSurfaceRoot *> *toDestroy = nil;
    uint64_t nextSweepDeadline = UINT64_MAX;
    [_ioSurfaceRootCond lock];
    if (bumpEpoch) {
        _ioSurfaceCacheEpoch += 1ULL;
    }
    if (faulted) {
        _ioSurfaceCacheFaulted = YES;
    }
    if (_idleIoSurfaceLru.count > 0) {
        toDestroy = [[NSMutableArray alloc] initWithCapacity:_idleIoSurfaceLru.count];
        if (preserveLivePublishers && !faulted && !bumpEpoch && !_ioSurfaceCacheClosing) {
            uint64_t keptBytes = 0ULL;
            for (NSInteger i = (NSInteger)_idleIoSurfaceLru.count - 1; i >= 0; --i) {
                NMV2IoSurfaceRoot *r = _idleIoSurfaceLru[(NSUInteger)i];
                if (!r) {
                    [_idleIoSurfaceLru removeObjectAtIndex:(NSUInteger)i];
                    continue;
                }
                if (nm_v2_root_is_live_companion_publisher(r)) {
                    keptBytes += r->_totalPinBytes;
                    continue;
                }
                [_idleIoSurfaceLru removeObjectAtIndex:(NSUInteger)i];
                r->_state = NMV2IoSurfaceRootStateDestroying;
                r->_destroyInFlight = YES;
                _diagIoSurfaceEvictions += 1ULL;
                [toDestroy addObject:r];
            }
            _idleIoSurfaceBytes = keptBytes;
            if (_idleIoSurfaceLru.count > 0) {
                const uint64_t nowNs = nm_v2_uptime_ns();
                const uint64_t ttl = nm_v2_iosurface_idle_ttl_ns();
                nextSweepDeadline = (nowNs <= UINT64_MAX - ttl) ? (nowNs + ttl) : UINT64_MAX;
            }
        } else {
            for (NMV2IoSurfaceRoot *r in _idleIoSurfaceLru) {
                if (!r) continue;
                r->_state = NMV2IoSurfaceRootStateDestroying;
                r->_destroyInFlight = YES;
                _diagIoSurfaceEvictions += 1ULL;
                [toDestroy addObject:r];
            }
            [_idleIoSurfaceLru removeAllObjects];
            _idleIoSurfaceBytes = 0ULL;
        }
    }
    for (NMV2IoSurfaceRoot *r in _pendingDestroyIoSurfaceRoots) {
        if (r && !r->_destroyInFlight) {
            r->_destroyInFlight = YES;
            if (!toDestroy) toDestroy = [[NSMutableArray alloc] init];
            [toDestroy addObject:r];
        }
    }
    [_ioSurfaceRootCond unlock];
    if (nextSweepDeadline != UINT64_MAX) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:nextSweepDeadline];
    }
    if (toDestroy.count > 0) {
        [self _destroyMarkedIoSurfaceRoots:toDestroy];
        return YES;
    }
    return NO;
}

- (NMV2IoSurfaceRoot *)_beginNoCopyHostImportRangeBase:(uint64_t)base
                                                 bytes:(uint64_t)bytes
                                                 outRc:(int32_t *)outRc {
    if (outRc) *outRc = NM_V2_OK;
    if (base == 0ULL || bytes == 0ULL || bytes > UINT64_MAX - base) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        return nil;
    }
    const uint64_t reqEnd = base + bytes;
    uint64_t reqVmObjId = 0ULL;
    uint64_t reqVmObjOff = 0ULL;
    (void)nm_v2_query_vm_object_identity(base, bytes, &reqVmObjId, &reqVmObjOff);
    BOOL retriedFailedDestroy = NO;
    BOOL reapedPendingLease = NO;
    BOOL waitedIdleForPendingLease = NO;
    BOOL disabledAnyCpuTag = NO;

    [_ioSurfaceRootCond lock];
    for (;;) {
        if (_ioSurfaceCacheClosing) {
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = NM_V2_ERR_FAULT;
            return nil;
        }
        NSMutableArray<NMV2IoSurfaceRoot *> *toEvict = nil;
        BOOL mustWait = NO;
        BOOL hasDestroyFailed = NO;
        BOOL hasIdlePendingLease = NO;
        for (NMV2IoSurfaceRoot *r in _liveIoSurfaceRoots) {
            if (!r) continue;
            const uint64_t rEnd = r->_pageAlignedBase + r->_totalPinBytes;
            const BOOL vaOverlap = (r->_pageAlignedBase < reqEnd && base < rEnd);
            const BOOL vmObjOverlap = (reqVmObjId != 0ULL && r->_vmObjectId == reqVmObjId &&
                                       nm_v2_u64_ranges_overlap(r->_vmObjectOffset, r->_totalPinBytes,
                                                                reqVmObjOff, bytes));
            if (vmObjOverlap && !r->_isNoCopyReservation &&
                (r->_state == NMV2IoSurfaceRootStateActive || r->_state == NMV2IoSurfaceRootStateIdle)) {
                r->_cpuMappedDirectly.store(true, std::memory_order_release);
                disabledAnyCpuTag = YES;
            }
            if (!vaOverlap) continue;
            if (!r->_isNoCopyReservation &&
                (r->_state == NMV2IoSurfaceRootStateActive || r->_state == NMV2IoSurfaceRootStateIdle)) {
                r->_cpuMappedDirectly.store(true, std::memory_order_release);
                disabledAnyCpuTag = YES;
            }
            if (r->_state == NMV2IoSurfaceRootStateIdle) {
                [_idleIoSurfaceLru removeObjectIdenticalTo:r];
                if (_idleIoSurfaceBytes >= r->_totalPinBytes) _idleIoSurfaceBytes -= r->_totalPinBytes;
                else _idleIoSurfaceBytes = 0ULL;
                r->_state = NMV2IoSurfaceRootStateDestroying;
                r->_destroyInFlight = YES;
                _diagIoSurfaceEvictions += 1ULL;
                if (!toEvict) toEvict = [[NSMutableArray alloc] init];
                [toEvict addObject:r];
            } else if (r->_state == NMV2IoSurfaceRootStateDestroyFailed) {
                if (r->_destroyInFlight) {
                    mustWait = YES;
                } else {
                    hasDestroyFailed = YES;
                }
            } else if (r->_state == NMV2IoSurfaceRootStateImporting ||
                       r->_state == NMV2IoSurfaceRootStateDestroying) {
                mustWait = YES;
                if (r->_state == NMV2IoSurfaceRootStateDestroying && !r->_destroyInFlight &&
                    [_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:r] != NSNotFound) {
                    hasIdlePendingLease = YES;
                }
            }
        }
        if (toEvict.count > 0) {
            [_ioSurfaceRootCond unlock];
            [self _destroyMarkedIoSurfaceRoots:toEvict];
            [_ioSurfaceRootCond lock];
            continue;
        }
        if (mustWait) {
            if (hasIdlePendingLease) {
                if (!reapedPendingLease) {
                    reapedPendingLease = YES;
                    [_ioSurfaceRootCond unlock];
                    [self _reapPendingDestroyIoSurfaceRoots];
                    [_ioSurfaceRootCond lock];
                    continue;
                }
                if (!waitedIdleForPendingLease && _dev) {
                    waitedIdleForPendingLease = YES;
                    NmV2Device *dev = _dev;
                    [_ioSurfaceRootCond unlock];
                    (void)nm_v2_device_wait_idle(dev, 2000000000ULL);
                    [self _reapPendingDestroyIoSurfaceRoots];
                    [_ioSurfaceRootCond lock];
                    continue;
                }
                [_ioSurfaceRootCond unlock];
                if (outRc) *outRc = NM_V2_ERR_TIMEOUT;
                return nil;
            }
            [_ioSurfaceRootCond wait];
            continue;
        }
        if (hasDestroyFailed) {
            if (!retriedFailedDestroy) {
                retriedFailedDestroy = YES;
                [_ioSurfaceRootCond unlock];
                [self _reapPendingDestroyIoSurfaceRoots];
                [_ioSurfaceRootCond lock];
                continue;
            }
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = NM_V2_ERR_BACKEND;
            return nil;
        }
        NMV2IoSurfaceRoot *reservation = [[NMV2IoSurfaceRoot alloc] init];
        reservation->_pageAlignedBase = base;
        reservation->_totalPinBytes = bytes;
        reservation->_gpuAccessMask = 3u;
        reservation->_state = NMV2IoSurfaceRootStateImporting;
        reservation->_isNoCopyReservation = YES;
        [_liveIoSurfaceRoots addObject:reservation];
        [_ioSurfaceRootCond unlock];
        // Drain any concurrent `_commitBatchWithLiveSeeds:` that snapshotted seeds before
        // `_cpuMappedDirectly = true` (strict DAG: never nest `_directCommitLock` inside `_ioSurfaceRootCond`).
        if (disabledAnyCpuTag && _directCommitLock) {
            [_directCommitLock lock];
            [_directCommitLock unlock];
        }
        return reservation;
    }
}

- (void)_endNoCopyHostImportReservation:(NMV2IoSurfaceRoot *)reservation
                    failedRollbackInfo:(const NmV2ResourceInfo *)failedInfo {
    if (!reservation) return;
    if (failedInfo && failedInfo->token_id != 0) {
        BOOL closing = NO;
        [_ioSurfaceRootCond lock];
        reservation->_backendBox = _backendBox;
        reservation->_res = *failedInfo;
        reservation->_state = NMV2IoSurfaceRootStateDestroyFailed;
        reservation->_destroyInFlight = NO;
        if ([_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:reservation] == NSNotFound) {
            [_pendingDestroyIoSurfaceRoots addObject:reservation];
        }
        closing = _ioSurfaceCacheClosing;
        [_ioSurfaceRootCond broadcast];
        [_ioSurfaceRootCond unlock];
        if (!closing) {
            const uint64_t nowNs = nm_v2_uptime_ns();
            [self _scheduleIoSurfaceSweepForDeadlineNs:
                (nowNs <= UINT64_MAX - 100ULL * 1000ULL * 1000ULL)
                    ? (nowNs + 100ULL * 1000ULL * 1000ULL)
                    : UINT64_MAX];
        }
        return;
    }
    [_ioSurfaceRootCond lock];
    [_liveIoSurfaceRoots removeObjectIdenticalTo:reservation];
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];
}

- (void)_drainDemotedManagedNoCopyRoots:(NSArray<NMV2NoCopyImportRoot *> *)roots {
    if (roots.count == 0) return;
    // Strict lock DAG: called strictly OUTSIDE `_ioSurfaceRootCond`.
    if (_directCommitLock) {
        [_directCommitLock lock];
        [_directCommitLock unlock];
    }
    [_ioSurfaceRootCond lock];
    for (NMV2NoCopyImportRoot *r in roots) {
        if (r) r->_managedTagDraining = NO;
    }
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];
}

// nm03 P0-2: Acquire or reuse a 16 KiB-aligned, VM-object-verified `NMV2NoCopyImportRoot`.
// Strict lock DAG: never holds `_ioSurfaceRootCond` across FFI or ARC drops.
- (NMV2NoCopyImportRoot *)_acquireNoCopyRootForDevice:(id<MTLDevice>)device
                                             pageBase:(uint64_t)pageBase
                                             pinBytes:(uint64_t)pinBytes
                                               wantRo:(BOOL)wantRo
                                            isManaged:(BOOL)isManaged
                                                outRc:(int32_t *)outRc {
    if (outRc) *outRc = NM_V2_OK;
    if (!_dev || pageBase == 0ULL || pinBytes == 0ULL || pinBytes > UINT64_MAX - pageBase) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        return nil;
    }
    const uint64_t reqEnd = pageBase + pinBytes;
    std::vector<NMV2VmSubrange> reqSubranges;
    BOOL reqImmutableRo = NO;
    BOOL reqVerified = nm_v2_query_vm_range_identity(pageBase, pinBytes, &reqSubranges, &reqImmutableRo);
    // Keep noCopy host imports writable unless caller explicitly requested RO; auto-upgrading RO
    // pages triggers fail-closed GPU write rejections in WebKit/CoreAnimation shaders.
    BOOL effectiveWantRo = wantRo && (reqImmutableRo || nm_v2_iosurface_allow_ro_import());
    NMV2NoCopyImportRoot *pending = nil;

    [_ioSurfaceRootCond lock];
    for (;;) {
        if (_ioSurfaceCacheClosing) {
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = NM_V2_ERR_FAULT;
            return nil;
        }
        BOOL overlapsLiveRwRoot = NO;
        BOOL overlapsIoSurface = NO;
        BOOL overlapsAnyOtherNoCopy = NO;
        BOOL mustWait = NO;
        NSMutableArray<NMV2NoCopyImportRoot *> *drainingRoots = nil;
        auto demoteRoot = [&](NMV2NoCopyImportRoot *r) {
            if (r && r->_allViewsManaged) {
                r->_allViewsManaged = NO;
                if (_backendBox) os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
                r->_allViewsManagedAtomic.store(false, std::memory_order_release);
                if (_backendBox) os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
                r->_managedTagDraining = YES;
                if (!drainingRoots) drainingRoots = [[NSMutableArray alloc] init];
                [drainingRoots addObject:r];
            }
        };
        for (NMV2IoSurfaceRoot *ios in _liveIoSurfaceRoots) {
            if (!ios || ios->_isNoCopyReservation) continue;
            const uint64_t iEnd = ios->_pageAlignedBase + ios->_totalPinBytes;
            const BOOL vaOvl = (ios->_pageAlignedBase < reqEnd && pageBase < iEnd);
            const BOOL objOvl = reqVerified &&
                nm_v2_vm_subranges_overlap_ios_obj(reqSubranges, ios->_vmObjectId, ios->_vmObjectOffset, ios->_totalPinBytes);
            if (vaOvl || objOvl) {
                overlapsIoSurface = YES;
                break;
            }
        }
        if (reqVerified) {
            NMV2NoCopyImportRoot *matchedActive = nil;
            for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
                if (!r || !r->_vmVerified) continue;
                const uint64_t rEnd = r->_pageBase + r->_pinBytes;
                const BOOL vaOvl = (r->_pageBase < reqEnd && pageBase < rEnd);
                const BOOL objOvl = nm_v2_vm_subranges_overlap_vm_obj(reqSubranges, r->_vmSubranges);
                if (vaOvl || objOvl) {
                    if (r->_managedTagDraining) {
                        mustWait = YES;
                        break;
                    }
                    if (!r->_retiringForDealloc && vaOvl && r->_gpuAccessMask == 3u) overlapsLiveRwRoot = YES;
                }
                if (r->_retiringForDealloc) continue;
                if (!matchedActive &&
                    r->_pageBase <= pageBase && reqEnd <= rEnd &&
                    (effectiveWantRo || r->_gpuAccessMask == 3u) &&
                    nm_v2_vm_subranges_covered_by(reqSubranges, r->_vmSubranges)) {
                    if (r->_state == NMV2NoCopyRootStateActive) {
                        matchedActive = r;
                    } else if (r->_state == NMV2NoCopyRootStateImporting) {
                        mustWait = YES;
                        break;
                    }
                }
            }
            if (mustWait) {
                [_ioSurfaceRootCond wait];
                [_ioSurfaceRootCond unlock];
                reqSubranges.clear();
                reqImmutableRo = NO;
                reqVerified = nm_v2_query_vm_range_identity(pageBase, pinBytes, &reqSubranges, &reqImmutableRo);
                effectiveWantRo = wantRo && (reqImmutableRo || nm_v2_iosurface_allow_ro_import());
                [_ioSurfaceRootCond lock];
                continue;
            }
            if (matchedActive) {
                // Reusing an active enclosing root: if this new view is non-Managed, aliases an
                // IOSurface, or any unverified NoCopy root is live, demote and drain BEFORE returning!
                if (!isManaged || overlapsIoSurface || _liveUnverifiedNoCopyCount > 0u) {
                    demoteRoot(matchedActive);
                    for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
                        if (!r || r == matchedActive) continue;
                        const uint64_t rEnd = r->_pageBase + r->_pinBytes;
                        const BOOL vaOvl = (r->_pageBase < reqEnd && pageBase < rEnd);
                        const BOOL objOvl = r->_vmVerified && nm_v2_vm_subranges_overlap_vm_obj(reqSubranges, r->_vmSubranges);
                        if (vaOvl || objOvl) demoteRoot(r);
                    }
                }
                matchedActive->_refCount.fetch_add(1u, std::memory_order_relaxed);
                _diagNoCopyRootHits.fetch_add(1ULL, std::memory_order_relaxed);
                [_ioSurfaceRootCond unlock];
                [self _drainDemotedManagedNoCopyRoots:drainingRoots];
                return matchedActive;
            }
            // Creating a NEW distinct root: if it overlaps ANY existing live NoCopy root (even
            // another Managed root, by VA or vmObjectId), demote BOTH so partial-overlap Managed
            // roots can never skip dc cvac on a shared dirty page!
            for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
                if (!r) continue;
                const uint64_t rEnd = r->_pageBase + r->_pinBytes;
                const BOOL vaOvl = (r->_pageBase < reqEnd && pageBase < rEnd);
                const BOOL objOvl = r->_vmVerified && nm_v2_vm_subranges_overlap_vm_obj(reqSubranges, r->_vmSubranges);
                if (vaOvl || objOvl) {
                    overlapsAnyOtherNoCopy = YES;
                    demoteRoot(r);
                }
            }
        } else {
            // Unverified root cannot prove physical disjointness -> wait on any draining roots,
            // then conservatively demote ALL live Managed NoCopy roots and increment _liveUnverifiedNoCopyCount.
            for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
                if (r && r->_managedTagDraining) {
                    mustWait = YES;
                    break;
                }
            }
            if (mustWait) {
                [_ioSurfaceRootCond wait];
                [_ioSurfaceRootCond unlock];
                reqSubranges.clear();
                reqImmutableRo = NO;
                reqVerified = nm_v2_query_vm_range_identity(pageBase, pinBytes, &reqSubranges, &reqImmutableRo);
                effectiveWantRo = wantRo && (reqImmutableRo || nm_v2_iosurface_allow_ro_import());
                [_ioSurfaceRootCond lock];
                continue;
            }
            for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
                demoteRoot(r);
            }
        }
        if (effectiveWantRo && !reqImmutableRo && overlapsLiveRwRoot) {
            effectiveWantRo = NO;
        }
        pending = [[NMV2NoCopyImportRoot alloc] init];
        pending->_device = device;
        pending->_backendBox = _backendBox;
        pending->_pageBase = pageBase;
        pending->_pinBytes = pinBytes;
        pending->_gpuAccessMask = effectiveWantRo ? 1u : 3u;
        pending->_refCount.store(1u, std::memory_order_relaxed);
        pending->_state = NMV2NoCopyRootStateImporting;
        pending->_vmVerified = reqVerified;
        pending->_allViewsManaged =
            (reqVerified && isManaged && !overlapsIoSurface && !overlapsAnyOtherNoCopy && _liveUnverifiedNoCopyCount == 0u);
        pending->_allViewsManagedAtomic.store(pending->_allViewsManaged ? true : false, std::memory_order_release);
        pending->_everGpuWritten.store(false, std::memory_order_relaxed);
        if (reqVerified) {
            pending->_vmSubranges = reqSubranges;
            [_liveNoCopyRoots addObject:pending];
        } else {
            pending->_countedUnverified = YES;
            _liveUnverifiedNoCopyCount += 1u;
        }
        [_ioSurfaceRootCond unlock];
        [self _drainDemotedManagedNoCopyRoots:drainingRoots];
        break;
    }

    int32_t resRc = NM_V2_OK;
    NMV2IoSurfaceRoot *noCopyRes = [self _beginNoCopyHostImportRangeBase:pageBase
                                                                   bytes:pinBytes
                                                                   outRc:&resRc];
    if (!noCopyRes) {
        [_ioSurfaceRootCond lock];
        if (reqVerified) [_liveNoCopyRoots removeObjectIdenticalTo:pending];
        if (pending->_countedUnverified) {
            pending->_countedUnverified = NO;
            if (_liveUnverifiedNoCopyCount > 0u) _liveUnverifiedNoCopyCount -= 1u;
        }
        [_ioSurfaceRootCond broadcast];
        [_ioSurfaceRootCond unlock];
        if (outRc) *outRc = resRc;
        return nil;
    }

    const BOOL hadIdleBeforeNoCopy = [self _hasIdleOrPendingIoSurfaceRoots];
    uint32_t effGpuAccess = effectiveWantRo ? 1u : 3u;
    NmV2ResourceInfo rootInfo{};
    int32_t allocRc = nm_v2_resource_alloc_ex(_dev, NM_RES_BUFFER, pinBytes, 4096,
                                              NM_FMT_NONE, NM_LAYOUT_LINEAR,
                                              (uint32_t)pinBytes, 1, (uint32_t)pinBytes,
                                              pageBase, effGpuAccess, &effGpuAccess, &rootInfo);
    if (allocRc != NM_V2_OK && rootInfo.token_id == 0 &&
        (allocRc == NM_V2_ERR_BACKEND || allocRc == NM_V2_ERR_PLAN)) {
        const BOOL purged = [self _purgeIdleIoSurfaceRootsForFault:NO bumpEpoch:YES];
        if (purged || hadIdleBeforeNoCopy) {
            effGpuAccess = effectiveWantRo ? 1u : 3u;
            rootInfo = NmV2ResourceInfo{};
            allocRc = nm_v2_resource_alloc_ex(_dev, NM_RES_BUFFER, pinBytes, 4096,
                                              NM_FMT_NONE, NM_LAYOUT_LINEAR,
                                              (uint32_t)pinBytes, 1, (uint32_t)pinBytes,
                                              pageBase, effGpuAccess, &effGpuAccess, &rootInfo);
        }
    }
    [self _endNoCopyHostImportReservation:noCopyRes
                       failedRollbackInfo:(allocRc != NM_V2_OK && rootInfo.token_id != 0) ? &rootInfo : nullptr];

    void *const pageBasePtr = (void *)(uintptr_t)pageBase;
    if (allocRc == NM_V2_OK) {
        if (!rootInfo.cpu_ptr) {
            rootInfo.cpu_ptr = pageBasePtr;
        } else if (rootInfo.cpu_ptr != pageBasePtr) {
            nm_v2_resource_destroy(_dev, rootInfo.token_id, rootInfo.token_generation,
                                   rootInfo.token_kind, rootInfo.token_flags);
            rootInfo.token_id = 0;
            allocRc = NM_V2_ERR_BACKEND;
        }
    }

    if (allocRc != NM_V2_OK || rootInfo.token_id == 0) {
        [_ioSurfaceRootCond lock];
        if (reqVerified) [_liveNoCopyRoots removeObjectIdenticalTo:pending];
        if (pending->_countedUnverified) {
            pending->_countedUnverified = NO;
            if (_liveUnverifiedNoCopyCount > 0u) _liveUnverifiedNoCopyCount -= 1u;
        }
        [_ioSurfaceRootCond broadcast];
        [_ioSurfaceRootCond unlock];
        if (outRc) *outRc = (allocRc != NM_V2_OK) ? allocRc : NM_V2_ERR_BACKEND;
        return nil;
    }

    // nm03 P1-1 + #912 P1-6: Re-verify VM identity & immutable-RO protection strictly after kernel
    // BO_IMPORT before publishing `pending` as reusable Active. If an auto-upgraded RO import's
    // pages ceased to be immutable RO in-flight, destroy the RO BO and re-import as private RW!
    BOOL postVmMatches = NO;
    BOOL postImmutableRo = NO;
    if (reqVerified) {
        std::vector<NMV2VmSubrange> postSubranges;
        if (nm_v2_query_vm_range_identity(pageBase, pinBytes, &postSubranges, &postImmutableRo) &&
            nm_v2_vm_subranges_covered_by(reqSubranges, postSubranges) &&
            nm_v2_vm_subranges_covered_by(postSubranges, reqSubranges)) {
            postVmMatches = YES;
        }
    }
    if (effGpuAccess == 1u && !wantRo && !(postVmMatches && postImmutableRo)) {
        nm_v2_resource_destroy(_dev, rootInfo.token_id, rootInfo.token_generation,
                               rootInfo.token_kind, rootInfo.token_flags);
        rootInfo = NmV2ResourceInfo{};
        postVmMatches = NO;
        int32_t rwResRc = NM_V2_OK;
        NMV2IoSurfaceRoot *rwRes = [self _beginNoCopyHostImportRangeBase:pageBase
                                                                   bytes:pinBytes
                                                                   outRc:&rwResRc];
        int32_t rwAllocRc = rwResRc;
        if (rwRes) {
            effGpuAccess = 3u;
            rwAllocRc = nm_v2_resource_alloc_ex(_dev, NM_RES_BUFFER, pinBytes, 4096,
                                                NM_FMT_NONE, NM_LAYOUT_LINEAR,
                                                (uint32_t)pinBytes, 1, (uint32_t)pinBytes,
                                                pageBase, 3u, &effGpuAccess, &rootInfo);
            [self _endNoCopyHostImportReservation:rwRes
                               failedRollbackInfo:(rwAllocRc != NM_V2_OK && rootInfo.token_id != 0) ? &rootInfo : nullptr];
            if (rwAllocRc == NM_V2_OK) {
                if (!rootInfo.cpu_ptr) {
                    rootInfo.cpu_ptr = pageBasePtr;
                } else if (rootInfo.cpu_ptr != pageBasePtr) {
                    nm_v2_resource_destroy(_dev, rootInfo.token_id, rootInfo.token_generation,
                                           rootInfo.token_kind, rootInfo.token_flags);
                    rootInfo.token_id = 0;
                    rwAllocRc = NM_V2_ERR_BACKEND;
                }
            }
        }
        if (rwAllocRc != NM_V2_OK || rootInfo.token_id == 0) {
            [_ioSurfaceRootCond lock];
            if (reqVerified) [_liveNoCopyRoots removeObjectIdenticalTo:pending];
            if (pending->_countedUnverified) {
                pending->_countedUnverified = NO;
                if (_liveUnverifiedNoCopyCount > 0u) _liveUnverifiedNoCopyCount -= 1u;
            }
            [_ioSurfaceRootCond broadcast];
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = (rwAllocRc != NM_V2_OK) ? rwAllocRc : NM_V2_ERR_BACKEND;
            return nil;
        }
    }

    NSMutableArray<NMV2NoCopyImportRoot *> *postDraining = nil;
    BOOL needExtraDrain = NO;
    [_ioSurfaceRootCond lock];
    pending->_res = rootInfo;
    pending->_gpuAccessMask = effGpuAccess;
    pending->_state = NMV2NoCopyRootStateActive;
    if (reqVerified && !postVmMatches) {
        pending->_vmVerified = NO;
        pending->_allViewsManaged = NO;
        if (_backendBox) os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
        pending->_allViewsManagedAtomic.store(false, std::memory_order_release);
        if (_backendBox) os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
        pending->_vmSubranges.clear();
        [_liveNoCopyRoots removeObjectIdenticalTo:pending];
        if (!pending->_countedUnverified) {
            pending->_countedUnverified = YES;
            _liveUnverifiedNoCopyCount += 1u;
        }
        for (NMV2NoCopyImportRoot *r in _liveNoCopyRoots) {
            if (!r) continue;
            if (r->_allViewsManaged) {
                r->_allViewsManaged = NO;
                if (_backendBox) os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
                r->_allViewsManagedAtomic.store(false, std::memory_order_release);
                if (_backendBox) os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
                r->_managedTagDraining = YES;
                if (!postDraining) postDraining = [[NSMutableArray alloc] init];
                [postDraining addObject:r];
            } else if (r->_managedTagDraining) {
                needExtraDrain = YES;
            }
        }
    }
    _diagNoCopyRootMisses.fetch_add(1ULL, std::memory_order_relaxed);
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];
    if (postDraining.count > 0) {
        [self _drainDemotedManagedNoCopyRoots:postDraining];
    } else if (needExtraDrain && _directCommitLock) {
        [_directCommitLock lock];
        [_directCommitLock unlock];
    }
    return pending;
}

- (void)_releaseNoCopyRoot:(NMV2NoCopyImportRoot *)root
        hasDeferredDealloc:(BOOL)hasDeferredDealloc
          outDestroyStatus:(uint32_t *)outStatus {
    if (outStatus) *outStatus = NM_V2_DESTROY_FREED;
    if (!root) return;
    BOOL shouldDestroy = NO;
    [_ioSurfaceRootCond lock];
    if (hasDeferredDealloc) {
        // Prevent new siblings from extending this root's lifetime once a sibling's
        // host deallocator is waiting for the last existing sibling to release.
        root->_retiringForDealloc = YES;
    }
    const uint32_t prev = root->_refCount.fetch_sub(1u, std::memory_order_acq_rel);
    if (prev <= 1u) {
        shouldDestroy = YES;
        root->_state = NMV2NoCopyRootStateDestroying;
        [_liveNoCopyRoots removeObjectIdenticalTo:root];
        if (root->_countedUnverified) {
            root->_countedUnverified = NO;
            if (_liveUnverifiedNoCopyCount > 0u) _liveUnverifiedNoCopyCount -= 1u;
        }
        [_ioSurfaceRootCond broadcast];
    }
    [_ioSurfaceRootCond unlock];
    if (!shouldDestroy) {
        return;
    }
    const uint32_t destroyStatus = [root _destroyBoAndRunDeferredDeallocatorsWithDev:_dev];
    if (outStatus) *outStatus = destroyStatus;
}

- (void)_releaseNoCopyRoot:(NMV2NoCopyImportRoot *)root
          outDestroyStatus:(uint32_t *)outStatus {
    [self _releaseNoCopyRoot:root hasDeferredDealloc:NO outDestroyStatus:outStatus];
}

// nm03 P0-3: Coalescing free-list helper for 256 KiB owned small-buffer slabs.
static inline void nm_v2_slab_insert_coalesced(std::vector<std::pair<uint64_t, uint64_t>> &ranges,
                                               uint64_t offset,
                                               uint64_t size) {
    if (size == 0ULL) return;
    auto it = ranges.begin();
    while (it != ranges.end() && it->first < offset) {
        ++it;
    }
    it = ranges.insert(it, std::make_pair(offset, size));
    if (it != ranges.begin()) {
        auto prev = std::prev(it);
        if (prev->first + prev->second == it->first) {
            prev->second += it->second;
            it = ranges.erase(it);
            it = prev;
        }
    }
    auto next = std::next(it);
    if (next != ranges.end() && it->first + it->second == next->first) {
        it->second += next->second;
        ranges.erase(next);
    }
}

- (void)_returnSmallBufferSliceLocked:(NMV2SmallBufferSlab *)slab
                               offset:(uint64_t)offset
                                 size:(uint64_t)size
                              evicted:(NSMutableArray<NMV2SmallBufferSlab *> *__autoreleasing *)outEvicted {
    if (!slab) return;
    nm_v2_slab_insert_coalesced(slab->_freeRanges, offset, size);
    if (slab->_liveCount > 0u) {
        slab->_liveCount -= 1u;
    }
    if (slab->_liveCount == 0u) {
        [_activeSmallBufSlabs removeObjectIdenticalTo:slab];
        if (!_smallBufClosing && slab->_epoch == _smallBufEpoch &&
            _idleSmallBufSlabs.count < kNMV2SmallBufMaxIdleSlabs) {
            slab->_freeRanges.clear();
            slab->_freeRanges.emplace_back(0ULL, kNMV2SmallBufSlabBytes);
            slab->_highWater = kNMV2SmallBufSlabBytes; // Mark fully touched so reused slices always zero-init
            [_idleSmallBufSlabs addObject:slab];
        } else if (outEvicted) {
            if (!*outEvicted) *outEvicted = [[NSMutableArray alloc] init];
            [*outEvicted addObject:slab];
        }
    }
}

- (void)_reapPendingSmallBufSlices {
    if (!_hasPendingSmallSlices.load(std::memory_order_acquire) || !_dev) return;
    std::vector<NMV2PendingSmallSlice> batch;
    NMV2_LOCK_RAW(_smallBufLock) {
        if (_pendingSmallBufSlices.empty()) {
            _hasPendingSmallSlices.store(false, std::memory_order_release);
            return;
        }
        batch.swap(_pendingSmallBufSlices);
        _hasPendingSmallSlices.store(false, std::memory_order_release);
    }
    std::vector<NMV2PendingSmallSlice> freed;
    std::vector<NMV2PendingSmallSlice> stillPending;
    freed.reserve(batch.size());
    for (NMV2PendingSmallSlice &item : batch) {
        uint32_t stCode = NM_V2_DESTROY_FREED;
        if (item.res.token_id != 0) {
            (void)nm_v2_resource_destroy_ex(_dev, item.res.token_id, item.res.token_generation,
                                            item.res.token_kind, item.res.token_flags, &stCode);
        }
        if (stCode == NM_V2_DESTROY_FREED) {
            freed.push_back(std::move(item));
        } else {
            stillPending.push_back(std::move(item));
        }
    }
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2SmallBufferSlab *> *evicted = nil;
    NMV2_LOCK_RAW(_smallBufLock) {
        for (const NMV2PendingSmallSlice &f : freed) {
            [self _returnSmallBufferSliceLocked:f.slab offset:f.offset size:f.size evicted:&evicted];
        }
        if (!stillPending.empty()) {
            _pendingSmallBufSlices.insert(_pendingSmallBufSlices.end(),
                                          std::make_move_iterator(stillPending.begin()),
                                          std::make_move_iterator(stillPending.end()));
            _hasPendingSmallSlices.store(true, std::memory_order_release);
        }
    }
    evicted = nil;
}

- (NMV2SmallBufferSlab *)_allocSmallBufferSliceBytes:(uint64_t)alignedBytes
                                           outOffset:(uint64_t *)outOffset
                                            outFresh:(BOOL *)outFresh {
    if (outOffset) *outOffset = 0ULL;
    if (outFresh) *outFresh = NO;
    if (!_dev || alignedBytes == 0ULL || alignedBytes > kNMV2SmallBufMaxAllocBytes) return nil;
    if (_hasPendingSmallSlices.load(std::memory_order_acquire)) {
        [self _reapPendingSmallBufSlices];
    }
    uint64_t allocEpoch = 0ULL;
    NMV2_LOCK_RAW(_smallBufLock) {
        if (_smallBufClosing) return nil;
        allocEpoch = _smallBufEpoch;
        // Search active slabs MRU-first for cache locality.
        for (NSInteger si = (NSInteger)_activeSmallBufSlabs.count - 1; si >= 0; --si) {
            NMV2SmallBufferSlab *slab = _activeSmallBufSlabs[(NSUInteger)si];
            if (!slab || slab->_epoch != _smallBufEpoch) continue;
            for (auto it = slab->_freeRanges.begin(); it != slab->_freeRanges.end(); ++it) {
                if (it->second >= alignedBytes) {
                    const uint64_t off = it->first;
                    if (it->second == alignedBytes) {
                        slab->_freeRanges.erase(it);
                    } else {
                        it->first += alignedBytes;
                        it->second -= alignedBytes;
                    }
                    slab->_liveCount += 1u;
                    _diagSmallBufSliceAllocs.fetch_add(1ULL, std::memory_order_relaxed);
                    if (outOffset) *outOffset = off;
                    if (outFresh) *outFresh = NO;
                    return slab;
                }
            }
            if (slab->_highWater <= kNMV2SmallBufSlabBytes &&
                kNMV2SmallBufSlabBytes - slab->_highWater >= alignedBytes) {
                const uint64_t off = slab->_highWater;
                slab->_highWater += alignedBytes;
                slab->_liveCount += 1u;
                _diagSmallBufSliceAllocs.fetch_add(1ULL, std::memory_order_relaxed);
                if (outOffset) *outOffset = off;
                if (outFresh) *outFresh = YES;
                return slab;
            }
        }
        // Reuse an idle slab if available (must zero-init on newBufferWithLength:).
        while (_idleSmallBufSlabs.count > 0) {
            NMV2SmallBufferSlab *slab = _idleSmallBufSlabs.lastObject;
            [_idleSmallBufSlabs removeLastObject];
            if (!slab || slab->_epoch != _smallBufEpoch) continue;
            slab->_freeRanges.clear();
            if (alignedBytes < kNMV2SmallBufSlabBytes) {
                slab->_freeRanges.emplace_back(alignedBytes, kNMV2SmallBufSlabBytes - alignedBytes);
            }
            slab->_highWater = kNMV2SmallBufSlabBytes;
            slab->_liveCount = 1u;
            [_activeSmallBufSlabs addObject:slab];
            _diagSmallBufSliceAllocs.fetch_add(1ULL, std::memory_order_relaxed);
            if (outOffset) *outOffset = 0ULL;
            if (outFresh) *outFresh = NO;
            return slab;
        }
    }

    // Allocate a brand-new 256 KiB owned BO strictly OUTSIDE `_smallBufLock`.
    NmV2ResourceInfo boInfo{};
    int32_t slabRc = nm_v2_resource_alloc(_dev, NM_RES_BUFFER, kNMV2SmallBufSlabBytes, 4096, NM_FMT_NONE,
                                          (uint32_t)kNMV2SmallBufSlabBytes, 1u, (uint32_t)kNMV2SmallBufSlabBytes,
                                          0ULL, &boInfo);
    if (slabRc != NM_V2_OK || boInfo.token_id == 0 || !boInfo.cpu_ptr) {
        [self _reclaimGpuMemoryForAllocFailure];
        boInfo = NmV2ResourceInfo{};
        slabRc = nm_v2_resource_alloc(_dev, NM_RES_BUFFER, kNMV2SmallBufSlabBytes, 4096, NM_FMT_NONE,
                                      (uint32_t)kNMV2SmallBufSlabBytes, 1u, (uint32_t)kNMV2SmallBufSlabBytes,
                                      0ULL, &boInfo);
        if (slabRc != NM_V2_OK || boInfo.token_id == 0 || !boInfo.cpu_ptr) {
            return nil;
        }
    }
    NMV2SmallBufferSlab *fresh = [[NMV2SmallBufferSlab alloc] init];
    fresh->_backendBox = _backendBox;
    fresh->_res = boInfo;
    fresh->_epoch = allocEpoch;
    fresh->_highWater = alignedBytes;
    fresh->_liveCount = 1u;

    BOOL accepted = NO;
    NMV2_LOCK_RAW(_smallBufLock) {
        if (!_smallBufClosing && allocEpoch == _smallBufEpoch) {
            fresh->_epoch = allocEpoch;
            [_activeSmallBufSlabs addObject:fresh];
            _diagSmallBufSlabAllocs.fetch_add(1ULL, std::memory_order_relaxed);
            _diagSmallBufSliceAllocs.fetch_add(1ULL, std::memory_order_relaxed);
            accepted = YES;
        }
    }
    if (!accepted) {
        return nil; // ARC destroys `fresh` outside lock.
    }
    if (outOffset) *outOffset = 0ULL;
    if (outFresh) *outFresh = YES;
    return fresh;
}

- (void)_returnSmallBufferSliceToSlab:(NMV2SmallBufferSlab *)slab
                               offset:(uint64_t)offset
                                 size:(uint64_t)size {
    if (!slab) return;
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2SmallBufferSlab *> *evicted = nil;
    NMV2_LOCK_RAW(_smallBufLock) {
        [self _returnSmallBufferSliceLocked:slab offset:offset size:size evicted:&evicted];
    }
    evicted = nil;
}

- (void)_deferSmallBufferSliceRetireSlab:(NMV2SmallBufferSlab *)slab
                                     res:(const NmV2ResourceInfo &)res
                                  offset:(uint64_t)offset
                                    size:(uint64_t)size {
    if (!slab || res.token_id == 0) return;
    NMV2_LOCK_RAW(_smallBufLock) {
        _pendingSmallBufSlices.push_back(NMV2PendingSmallSlice{slab, res, offset, size});
        _hasPendingSmallSlices.store(true, std::memory_order_release);
    }
    _diagSmallBufDeferredFrees.fetch_add(1ULL, std::memory_order_relaxed);
}

- (uint64_t)_purgeSmallBufferSlabsForFault:(BOOL)faulted {
    uint64_t droppedBytes = 0ULL;
    __attribute__((objc_precise_lifetime)) NSArray<NMV2SmallBufferSlab *> *evicted = nil;
    __attribute__((objc_precise_lifetime)) NMV2ShaderBinarySlab *oldShaderSlab = nil;
    __attribute__((objc_precise_lifetime)) NMV2StateSegmentSlab *oldSdsSlab = nil;
    std::unordered_multimap<uint64_t, NMV2SdsCacheEntry> oldSdsDedup;
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> oldUpload, oldReadback;
    NMV2_LOCK_RAW(_smallBufLock) {
        ++_transferEpoch;
        oldUpload = _transferSlots[0].take(_transferSlots[0].size);
        oldReadback = _transferSlots[1].take(_transferSlots[1].size);
        if (faulted) {
            _smallBufEpoch += 1ULL;
            _smallBufEpochAtomic.store(_smallBufEpoch, std::memory_order_release);
            oldShaderSlab = _curShaderSlab;
            _curShaderSlab = nil;
            oldSdsSlab = _curSdsSlab;
            _curSdsSlab = nil;
            oldSdsDedup.swap(_sdsDedup);
        }
        if (_idleSmallBufSlabs.count > 0) {
            for (NMV2SmallBufferSlab *slab in _idleSmallBufSlabs) {
                if (slab && slab->_res.token_id != 0) {
                    droppedBytes += slab->_res.size_bytes;
                }
            }
            evicted = [_idleSmallBufSlabs copy];
            [_idleSmallBufSlabs removeAllObjects];
        }
    }
    oldUpload = nil;
    oldReadback = nil;
    oldSdsDedup.clear();
    oldSdsSlab = nil;
    evicted = nil;
    oldShaderSlab = nil;
    return droppedBytes;
}

- (void)_releaseIdleShaderAndSdsSlabs {
    // Drop device-side shader/SDS allocator tails & SDS dedup map without bumping _smallBufEpoch
    // so live caller-owned PSOs stay valid while unreferenced shader/SDS slab BOs free immediately.
    __attribute__((objc_precise_lifetime)) NMV2ShaderBinarySlab *oldShaderSlab = nil;
    __attribute__((objc_precise_lifetime)) NMV2StateSegmentSlab *oldSdsSlab = nil;
    std::unordered_multimap<uint64_t, NMV2SdsCacheEntry> oldSdsDedup;
    NMV2_LOCK_RAW(_smallBufLock) {
        oldShaderSlab = _curShaderSlab;
        _curShaderSlab = nil;
        oldSdsSlab = _curSdsSlab;
        _curSdsSlab = nil;
        oldSdsDedup.swap(_sdsDedup);
    }
    oldSdsDedup.clear();
    oldSdsSlab = nil;
    oldShaderSlab = nil;
}

- (BOOL)_allocShaderBinaryBytes:(uint64_t)codeBytes
                          bytes:(const void *)srcBytes
                        outSlab:(NMV2ShaderBinarySlab *__autoreleasing *)outSlab
                        outInfo:(NmV2ResourceInfo *)outInfo
                          outRc:(int32_t *)outRc {
    return [self _allocShaderBinaryBytes:codeBytes
                                   bytes:srcBytes
                                immBytes:0ULL
                                  immSrc:nullptr
                                 outSlab:outSlab
                                 outInfo:outInfo
                            outImmOffset:nullptr
                                   outRc:outRc];
}

- (BOOL)_allocShaderBinaryBytes:(uint64_t)codeBytes
                          bytes:(const void *)srcBytes
                       immBytes:(uint64_t)immBytes
                         immSrc:(const void *)immSrc
                        outSlab:(NMV2ShaderBinarySlab *__autoreleasing *)outSlab
                        outInfo:(NmV2ResourceInfo *)outInfo
                   outImmOffset:(uint64_t *)outImmOffset
                          outRc:(int32_t *)outRc {
    if (outSlab) *outSlab = nil;
    if (outInfo) *outInfo = NmV2ResourceInfo{};
    if (outImmOffset) *outImmOffset = 0ULL;
    if (outRc) *outRc = NM_V2_OK;
    if (!_dev || codeBytes == 0ULL || !srcBytes || !outInfo) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        return NO;
    }
    const bool hasImm = (immBytes > 0ULL && immSrc != nullptr);
    const uint64_t immOff = hasImm ? ((codeBytes + 63ULL) & ~63ULL) : 0ULL;
    const uint64_t immPadded = hasImm ? ((immBytes + 63ULL) & ~63ULL) : 0ULL;
    const uint64_t totalBytes = hasImm ? (immOff + immPadded) : codeBytes;

    auto populateBytes = [&](void *dst, uint64_t allocSize) {
        uint8_t *p = static_cast<uint8_t *>(dst);
        memcpy(p, srcBytes, (size_t)codeBytes);
        if (hasImm) {
            if (immOff > codeBytes) {
                memset(p + codeBytes, 0, (size_t)(immOff - codeBytes));
            }
            memcpy(p + immOff, immSrc, (size_t)immBytes);
            if (immPadded > immBytes) {
                memset(p + immOff + immBytes, 0, (size_t)(immPadded - immBytes));
            }
        }
        if (allocSize > totalBytes) {
            memset(p + totalBytes, 0, (size_t)(allocSize - totalBytes));
        }
    };

    if (totalBytes > kNMV2ShaderSlabMaxAllocBytes) {
        NmV2ResourceInfo info{};
        int32_t rc = nm_v2_resource_alloc(_dev, NM_RES_SHADER_BINARY, totalBytes, 4096, NM_FMT_NONE,
                                          (uint32_t)totalBytes, 1u, (uint32_t)totalBytes, 0ULL, &info);
        if (rc != NM_V2_OK || info.token_id == 0 || !info.cpu_ptr) {
            [self _reclaimGpuMemoryForAllocFailure];
            info = NmV2ResourceInfo{};
            rc = nm_v2_resource_alloc(_dev, NM_RES_SHADER_BINARY, totalBytes, 4096, NM_FMT_NONE,
                                      (uint32_t)totalBytes, 1u, (uint32_t)totalBytes, 0ULL, &info);
            if (rc != NM_V2_OK || info.token_id == 0 || !info.cpu_ptr) {
                if (outRc) *outRc = (rc != NM_V2_OK) ? rc : NM_V2_ERR_BACKEND;
                return NO;
            }
        }
        populateBytes(info.cpu_ptr, totalBytes);
        nm_v2_resource_mark_cpu_written(_dev, info.token_id, info.token_generation,
                                        info.token_kind, info.token_flags);
        if (outImmOffset) *outImmOffset = immOff;
        *outInfo = info;
        return YES;
    }

    // Reserve a 256 B zeroed mapped guard tail at the end of every shader slab so Adreno SP
    // instruction prefetch past the last shader in the slab can never cross into unmapped VA.
    const uint64_t usableShaderSlabBytes = kNMV2ShaderSlabBytes - kNMV2ShaderSlabAlign;
    const uint64_t allocBytes = (totalBytes + (kNMV2ShaderSlabAlign - 1ULL)) & ~(kNMV2ShaderSlabAlign - 1ULL);
    NMV2ShaderBinarySlab *chosen = nil;
    uint64_t sliceOff = 0ULL;
    for (int attempt = 0; attempt < 2; ++attempt) {
        uint64_t allocEpoch = 0ULL;
        NMV2_LOCK_RAW(_smallBufLock) {
            if (_smallBufClosing) {
                if (outRc) *outRc = NM_V2_ERR_FAULT;
                return NO;
            }
            allocEpoch = _smallBufEpoch;
            if (_curShaderSlab && _curShaderSlab->_epoch == _smallBufEpoch &&
                _curShaderSlab->_cursor <= usableShaderSlabBytes &&
                usableShaderSlabBytes - _curShaderSlab->_cursor >= allocBytes) {
                chosen = _curShaderSlab;
                sliceOff = chosen->_cursor;
                chosen->_cursor += allocBytes;
            }
        }
        if (chosen) break;

        NmV2ResourceInfo slabBo{};
        int32_t arc = nm_v2_resource_alloc(_dev, NM_RES_SHADER_BINARY, kNMV2ShaderSlabBytes, 4096,
                                           NM_FMT_NONE, (uint32_t)kNMV2ShaderSlabBytes, 1u,
                                           (uint32_t)kNMV2ShaderSlabBytes, 0ULL, &slabBo);
        if (arc != NM_V2_OK || slabBo.token_id == 0 || !slabBo.cpu_ptr) {
            [self _reclaimGpuMemoryForAllocFailure];
            slabBo = NmV2ResourceInfo{};
            arc = nm_v2_resource_alloc(_dev, NM_RES_SHADER_BINARY, kNMV2ShaderSlabBytes, 4096,
                                       NM_FMT_NONE, (uint32_t)kNMV2ShaderSlabBytes, 1u,
                                       (uint32_t)kNMV2ShaderSlabBytes, 0ULL, &slabBo);
            if (arc != NM_V2_OK || slabBo.token_id == 0 || !slabBo.cpu_ptr) {
                if (outRc) *outRc = (arc != NM_V2_OK) ? arc : NM_V2_ERR_BACKEND;
                return NO;
            }
        }
        NMV2ShaderBinarySlab *fresh = [[NMV2ShaderBinarySlab alloc] init];
        fresh->_backendBox = _backendBox;
        fresh->_res = slabBo;
        fresh->_cursor = allocBytes;

        __attribute__((objc_precise_lifetime)) NMV2ShaderBinarySlab *discard = nil;
        BOOL epochChanged = NO;
        BOOL closing = NO;
        NMV2_LOCK_RAW(_smallBufLock) {
            if (_smallBufClosing) {
                closing = YES;
                discard = fresh;
                fresh = nil;
            } else if (allocEpoch != _smallBufEpoch) {
                epochChanged = YES;
                discard = fresh;
                fresh = nil;
            } else if (_curShaderSlab && _curShaderSlab->_epoch == _smallBufEpoch &&
                       _curShaderSlab->_cursor <= usableShaderSlabBytes &&
                       usableShaderSlabBytes - _curShaderSlab->_cursor >= allocBytes) {
                chosen = _curShaderSlab;
                sliceOff = chosen->_cursor;
                chosen->_cursor += allocBytes;
                discard = fresh;
                fresh = nil;
            } else {
                fresh->_epoch = allocEpoch;
                discard = _curShaderSlab;
                _curShaderSlab = fresh;
                chosen = fresh;
                sliceOff = 0ULL;
                _diagShaderSlabAllocs.fetch_add(1ULL, std::memory_order_relaxed);
            }
        }
        discard = nil;
        if (closing) {
            if (outRc) *outRc = NM_V2_ERR_FAULT;
            return NO;
        }
        if (chosen) break;
        if (!epochChanged) break;
    }
    if (!chosen) {
        if (outRc) *outRc = NM_V2_ERR_FAULT;
        return NO;
    }

    NmV2ResourceInfo viewInfo{};
    const int32_t vrc = nm_v2_resource_create_view(
        _dev, chosen->_res.token_id, chosen->_res.token_generation,
        chosen->_res.token_kind, chosen->_res.token_flags,
        NM_RES_SHADER_BINARY, sliceOff, allocBytes,
        NM_FMT_NONE, (uint32_t)allocBytes, 1u, (uint32_t)allocBytes, &viewInfo);
    if (vrc != NM_V2_OK || viewInfo.token_id == 0 || !viewInfo.cpu_ptr) {
        if (vrc == NM_V2_OK && viewInfo.token_id != 0) {
            nm_v2_resource_destroy(_dev, viewInfo.token_id, viewInfo.token_generation,
                                   viewInfo.token_kind, viewInfo.token_flags);
        }
        if (outRc) *outRc = (vrc != NM_V2_OK) ? vrc : NM_V2_ERR_BACKEND;
        return NO;
    }
    populateBytes(viewInfo.cpu_ptr, allocBytes);
    nm_v2_resource_mark_cpu_written(_dev, viewInfo.token_id, viewInfo.token_generation,
                                    viewInfo.token_kind, viewInfo.token_flags);
    _diagShaderSliceAllocs.fetch_add(1ULL, std::memory_order_relaxed);
    if (outSlab) *outSlab = chosen;
    if (outImmOffset) *outImmOffset = immOff;
    *outInfo = viewInfo;
    return YES;
}

- (BOOL)_uploadPsoDrawStateWords:(const uint32_t *)words
                           count:(uint32_t)dwords
                         outSlab:(NMV2StateSegmentSlab *__autoreleasing *)outSlab
                           outVa:(uint64_t *)outVa {
    if (outSlab) *outSlab = nil;
    if (outVa) *outVa = 0ULL;
    if (!_dev || !words || dwords == 0u || !outSlab || !outVa) return NO;
    const uint64_t rawBytes = (uint64_t)dwords * sizeof(uint32_t);
    const uint64_t alignedBytes = (rawBytes + (kNMV2SdsAlign - 1ULL)) & ~(kNMV2SdsAlign - 1ULL);
    if (alignedBytes == 0ULL || alignedBytes > kNMV2SdsSlabBytes) return NO;
    const uint64_t hash = nm_v2_fnv1a_u32(words, dwords);

    NMV2StateSegmentSlab *chosen = nil;
    uint64_t sliceOff = 0ULL;
    for (int attempt = 0; attempt < 2; ++attempt) {
        uint64_t allocEpoch = 0ULL;
        NMV2_LOCK_RAW(_smallBufLock) {
            if (_smallBufClosing) return NO;
            allocEpoch = _smallBufEpoch;
            // FNV-1a + exact byte-equal dedup across cached immutable PSO draw states!
            auto range = _sdsDedup.equal_range(hash);
            for (auto it = range.first; it != range.second; ++it) {
                const NMV2SdsCacheEntry &e = it->second;
                if (e.slab && e.slab->_epoch == _smallBufEpoch && e.dwords == dwords &&
                    e.slab->_res.cpu_ptr && e.offset + rawBytes <= e.slab->_res.size_bytes &&
                    memcmp((const uint8_t *)e.slab->_res.cpu_ptr + e.offset, words, (size_t)rawBytes) == 0) {
                    _diagSdsDedupHits.fetch_add(1ULL, std::memory_order_relaxed);
                    *outSlab = e.slab;
                    *outVa = e.gpuVa;
                    return YES;
                }
            }
            if (_curSdsSlab && _curSdsSlab->_epoch == _smallBufEpoch &&
                _curSdsSlab->_cursor <= kNMV2SdsSlabBytes &&
                kNMV2SdsSlabBytes - _curSdsSlab->_cursor >= alignedBytes) {
                chosen = _curSdsSlab;
                sliceOff = chosen->_cursor;
                chosen->_cursor += alignedBytes;
                memcpy((uint8_t *)chosen->_res.cpu_ptr + sliceOff, words, (size_t)rawBytes);
                if (alignedBytes > rawBytes) {
                    memset((uint8_t *)chosen->_res.cpu_ptr + sliceOff + rawBytes, 0, (size_t)(alignedBytes - rawBytes));
                }
            }
        }
        if (chosen) {
            // #912 P0-2: Mark CPU-written + Release barrier strictly BEFORE publishing into `_sdsDedup`
            // so no concurrent thread can observe & submit a dedup hit before cache visibility finishes!
            nm_v2_resource_mark_cpu_written(_dev, chosen->_res.token_id, chosen->_res.token_generation,
                                            chosen->_res.token_kind, chosen->_res.token_flags);
            std::atomic_thread_fence(std::memory_order_release);
            const uint64_t va = chosen->_res.gpu_va + sliceOff;
            NMV2_LOCK_RAW(_smallBufLock) {
                if (!_smallBufClosing && allocEpoch == _smallBufEpoch &&
                    _sdsDedup.size() < kNMV2SdsMaxDedupEntries) {
                    _sdsDedup.emplace(hash, NMV2SdsCacheEntry{chosen, sliceOff, va, dwords});
                }
            }
            _diagSdsCompiled.fetch_add(1ULL, std::memory_order_relaxed);
            *outSlab = chosen;
            *outVa = va;
            return YES;
        }

        NmV2ResourceInfo slabBo{};
        const int32_t arc = nm_v2_resource_alloc(_dev, NM_RES_BUFFER, kNMV2SdsSlabBytes, 4096,
                                                 NM_FMT_NONE, (uint32_t)kNMV2SdsSlabBytes, 1u,
                                                 (uint32_t)kNMV2SdsSlabBytes, 0ULL, &slabBo);
        if (arc != NM_V2_OK || slabBo.token_id == 0 || !slabBo.cpu_ptr || (slabBo.gpu_va & 15ULL) != 0ULL) {
            if (arc == NM_V2_OK && slabBo.token_id != 0) {
                nm_v2_resource_destroy(_dev, slabBo.token_id, slabBo.token_generation,
                                       slabBo.token_kind, slabBo.token_flags);
            }
            return NO;
        }
        NMV2StateSegmentSlab *fresh = [[NMV2StateSegmentSlab alloc] init];
        fresh->_backendBox = _backendBox;
        fresh->_res = slabBo;
        fresh->_cursor = alignedBytes;
        memcpy(fresh->_res.cpu_ptr, words, (size_t)rawBytes);
        if (alignedBytes > rawBytes) {
            memset((uint8_t *)fresh->_res.cpu_ptr + rawBytes, 0, (size_t)(alignedBytes - rawBytes));
        }

        __attribute__((objc_precise_lifetime)) NMV2StateSegmentSlab *discard = nil;
        BOOL epochChanged = NO;
        BOOL closing = NO;
        NMV2_LOCK_RAW(_smallBufLock) {
            if (_smallBufClosing) {
                closing = YES;
                discard = fresh;
                fresh = nil;
            } else if (allocEpoch != _smallBufEpoch) {
                epochChanged = YES;
                discard = fresh;
                fresh = nil;
            } else {
                // Re-check dedup in case a concurrent thread published identical SDS while we allocated.
                auto range = _sdsDedup.equal_range(hash);
                for (auto it = range.first; it != range.second; ++it) {
                    const NMV2SdsCacheEntry &e = it->second;
                    if (e.slab && e.slab->_epoch == _smallBufEpoch && e.dwords == dwords &&
                        e.slab->_res.cpu_ptr && e.offset + rawBytes <= e.slab->_res.size_bytes &&
                        memcmp((const uint8_t *)e.slab->_res.cpu_ptr + e.offset, words, (size_t)rawBytes) == 0) {
                        discard = fresh;
                        fresh = nil;
                        _diagSdsDedupHits.fetch_add(1ULL, std::memory_order_relaxed);
                        *outSlab = e.slab;
                        *outVa = e.gpuVa;
                        break;
                    }
                }
                if (!*outSlab) {
                    if (_curSdsSlab && _curSdsSlab->_epoch == _smallBufEpoch &&
                        kNMV2SdsSlabBytes - _curSdsSlab->_cursor >= alignedBytes) {
                        chosen = _curSdsSlab;
                        sliceOff = chosen->_cursor;
                        chosen->_cursor += alignedBytes;
                        memcpy((uint8_t *)chosen->_res.cpu_ptr + sliceOff, words, (size_t)rawBytes);
                        if (alignedBytes > rawBytes) {
                            memset((uint8_t *)chosen->_res.cpu_ptr + sliceOff + rawBytes, 0, (size_t)(alignedBytes - rawBytes));
                        }
                        discard = fresh;
                        fresh = nil;
                    } else {
                        fresh->_epoch = allocEpoch;
                        discard = _curSdsSlab;
                        _curSdsSlab = fresh;
                        chosen = fresh;
                        sliceOff = 0ULL;
                    }
                }
            }
        }
        discard = nil;
        if (*outSlab) return YES;
        if (closing) return NO;
        if (chosen) {
            // #912 P0-2: Publish to `_sdsDedup` strictly AFTER `mark_cpu_written` + Release fence!
            nm_v2_resource_mark_cpu_written(_dev, chosen->_res.token_id, chosen->_res.token_generation,
                                            chosen->_res.token_kind, chosen->_res.token_flags);
            std::atomic_thread_fence(std::memory_order_release);
            const uint64_t va = chosen->_res.gpu_va + sliceOff;
            NMV2_LOCK_RAW(_smallBufLock) {
                if (!_smallBufClosing && allocEpoch == _smallBufEpoch &&
                    _sdsDedup.size() < kNMV2SdsMaxDedupEntries) {
                    _sdsDedup.emplace(hash, NMV2SdsCacheEntry{chosen, sliceOff, va, dwords});
                }
            }
            _diagSdsCompiled.fetch_add(1ULL, std::memory_order_relaxed);
            *outSlab = chosen;
            *outVa = va;
            return YES;
        }
        if (!epochChanged) break;
    }
    return NO;
}

- (uint64_t)_currentOwnedBoPoolEpoch {
    uint64_t ep = 0ULL;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        ep = _ownedBoPoolClosing ? 0ULL : _ownedBoPoolEpoch;
    }
    return ep;
}

- (void)_reapPendingOwnedBos {
    if (!_dev) return;
    std::vector<NMV2PooledOwnedBo> batch;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        if (_pendingOwnedBos.empty() && _pendingOwnedTexBos.empty()) {
            _hasPendingOwnedBos.store(false, std::memory_order_release);
            return;
        }
        batch.swap(_pendingOwnedBos);
        if (!_pendingOwnedTexBos.empty()) {
            batch.insert(batch.end(), _pendingOwnedTexBos.begin(), _pendingOwnedTexBos.end());
            _pendingOwnedTexBos.clear();
        }
        _hasPendingOwnedBos.store(false, std::memory_order_release);
    }
    std::vector<NMV2PooledOwnedBo> ready;
    std::vector<NMV2PooledOwnedBo> stillBusy;
    std::vector<NmV2ResourceInfo> toDestroy;
    ready.reserve(batch.size());
    const size_t nOwned = batch.size();
    std::vector<uint64_t> oIds(nOwned);
    std::vector<uint32_t> oGens(nOwned);
    std::vector<uint16_t> oKinds(nOwned);
    std::vector<uint16_t> oFlags(nOwned);
    std::vector<uint32_t> oReuse(nOwned, 0u);
    for (size_t i = 0; i < nOwned; ++i) {
        oIds[i] = batch[i].res.token_id;
        oGens[i] = batch[i].res.token_generation;
        oKinds[i] = batch[i].res.token_kind;
        oFlags[i] = batch[i].res.token_flags;
    }
    const int32_t obrc = nm_v2_resources_try_retire_for_reuse_batch(
        _dev, oIds.data(), oGens.data(), oKinds.data(), oFlags.data(),
        (uint32_t)nOwned, oReuse.data());
    for (size_t i = 0; i < nOwned; ++i) {
        if (obrc == NM_V2_OK && oReuse[i] == 1u) {
            ready.push_back(batch[i]);
        } else if (obrc == NM_V2_OK && oReuse[i] == 0u) {
            stillBusy.push_back(batch[i]);
        } else {
            toDestroy.push_back(batch[i].res);
        }
    }
    const uint64_t nowNs = nm_v2_uptime_ns();
    uint64_t scheduleTexDeadlineNs = 0ULL;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        for (NMV2PooledOwnedBo item : ready) {
            if (_ownedBoPoolClosing || item.epoch != _ownedBoPoolEpoch) {
                toDestroy.push_back(item.res);
                continue;
            }
            item.idleSinceNs = nowNs;
            if (item.kind == NM_RES_TEXTURE_2D) {
                if (!item.res.cpu_ptr || item.allocBytes > nm_v2_owned_tex_pool_max_single_bytes()) {
                    toDestroy.push_back(item.res);
                    continue;
                }
                while (!_idleOwnedTexBos.empty() &&
                       (_idleOwnedTexBos.size() >= kNMV2OwnedTexPoolMaxCount ||
                        _idleOwnedTexBoBytes + item.allocBytes > nm_v2_owned_tex_pool_max_bytes())) {
                    const NMV2PooledOwnedBo victim = _idleOwnedTexBos.front();
                    _idleOwnedTexBos.pop_front();
                    _idleOwnedTexBoBytes = (_idleOwnedTexBoBytes >= victim.allocBytes)
                        ? (_idleOwnedTexBoBytes - victim.allocBytes) : 0ULL;
                    toDestroy.push_back(victim.res);
                }
                if (_idleOwnedTexBos.size() < kNMV2OwnedTexPoolMaxCount &&
                    _idleOwnedTexBoBytes + item.allocBytes <= nm_v2_owned_tex_pool_max_bytes()) {
                    _idleOwnedTexBos.push_back(item);
                    _idleOwnedTexBoBytes += item.allocBytes;
                    scheduleTexDeadlineNs = (nowNs <= UINT64_MAX - kNMV2OwnedTexPoolIdleTtlNs)
                        ? (nowNs + kNMV2OwnedTexPoolIdleTtlNs) : UINT64_MAX;
                } else {
                    toDestroy.push_back(item.res);
                }
                continue;
            }
            const uint64_t maxBufBytes = nm_v2_owned_pool_max_bytes();
            while (!_idleOwnedBos.empty() &&
                   (_idleOwnedBos.size() >= kNMV2OwnedPoolMaxCount ||
                    _idleOwnedBoBytes + item.allocBytes > maxBufBytes)) {
                const NMV2PooledOwnedBo victim = _idleOwnedBos.front();
                _idleOwnedBos.pop_front();
                _idleOwnedBoBytes = (_idleOwnedBoBytes >= victim.allocBytes)
                    ? (_idleOwnedBoBytes - victim.allocBytes) : 0ULL;
                toDestroy.push_back(victim.res);
            }
            if (_idleOwnedBos.size() < kNMV2OwnedPoolMaxCount &&
                _idleOwnedBoBytes + item.allocBytes <= maxBufBytes) {
                _idleOwnedBos.push_back(item);
                _idleOwnedBoBytes += item.allocBytes;
                const uint64_t bufDeadline = (nowNs <= UINT64_MAX - kNMV2OwnedPoolIdleTtlNs)
                    ? (nowNs + kNMV2OwnedPoolIdleTtlNs) : UINT64_MAX;
                if (scheduleTexDeadlineNs == 0ULL || bufDeadline < scheduleTexDeadlineNs) {
                    scheduleTexDeadlineNs = bufDeadline;
                }
            } else {
                toDestroy.push_back(item.res);
            }
        }
        for (const NMV2PooledOwnedBo &item : stillBusy) {
            const BOOL isTexItem = (item.kind == NM_RES_TEXTURE_2D);
            auto &pendVec = isTexItem ? _pendingOwnedTexBos : _pendingOwnedBos;
            const size_t pendCap = isTexItem ? 64u : kNMV2OwnedPoolMaxPending;
            if (_ownedBoPoolClosing || item.epoch != _ownedBoPoolEpoch || pendVec.size() >= pendCap) {
                toDestroy.push_back(item.res);
            } else {
                pendVec.push_back(item);
                if (scheduleTexDeadlineNs == 0ULL) {
                    scheduleTexDeadlineNs = (nowNs <= UINT64_MAX - 500ULL * 1000ULL * 1000ULL)
                        ? (nowNs + 500ULL * 1000ULL * 1000ULL) : UINT64_MAX;
                }
            }
        }
        if (!_pendingOwnedBos.empty() || !_pendingOwnedTexBos.empty()) {
            _hasPendingOwnedBos.store(true, std::memory_order_release);
        }
    }
    for (const NmV2ResourceInfo &r : toDestroy) {
        if (r.token_id != 0) {
            nm_v2_resource_destroy(_dev, r.token_id, r.token_generation, r.token_kind, r.token_flags);
        }
    }
    if (scheduleTexDeadlineNs != 0ULL) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:scheduleTexDeadlineNs];
    }
}

- (uint64_t)_trimExpiredOwnedTexBosAtNs:(uint64_t)nowNs {
    if (!_dev) return UINT64_MAX;
    if (_hasPendingOwnedBos.load(std::memory_order_acquire)) {
        [self _reapPendingOwnedBos];
    }
    std::vector<NmV2ResourceInfo> toDestroy;
    uint64_t earliestDeadline = UINT64_MAX;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        if (_ownedBoPoolClosing) return UINT64_MAX;
        if (!_pendingOwnedTexBos.empty() || !_pendingOwnedBos.empty()) {
            const uint64_t retryD = (nowNs <= UINT64_MAX - 500ULL * 1000ULL * 1000ULL)
                ? (nowNs + 500ULL * 1000ULL * 1000ULL) : UINT64_MAX;
            if (retryD < earliestDeadline) earliestDeadline = retryD;
        }
        for (auto it = _idleOwnedTexBos.begin(); it != _idleOwnedTexBos.end(); ) {
            const NMV2PooledOwnedBo &e = *it;
            if (e.epoch != _ownedBoPoolEpoch ||
                (nowNs >= e.idleSinceNs && (nowNs - e.idleSinceNs) >= kNMV2OwnedTexPoolIdleTtlNs)) {
                _idleOwnedTexBoBytes = (_idleOwnedTexBoBytes >= e.allocBytes)
                    ? (_idleOwnedTexBoBytes - e.allocBytes) : 0ULL;
                toDestroy.push_back(e.res);
                it = _idleOwnedTexBos.erase(it);
            } else {
                const uint64_t d = (e.idleSinceNs <= UINT64_MAX - kNMV2OwnedTexPoolIdleTtlNs)
                    ? (e.idleSinceNs + kNMV2OwnedTexPoolIdleTtlNs) : UINT64_MAX;
                if (d < earliestDeadline) earliestDeadline = d;
                ++it;
            }
        }
        for (auto it = _idleOwnedBos.begin(); it != _idleOwnedBos.end(); ) {
            const NMV2PooledOwnedBo &e = *it;
            if (e.epoch != _ownedBoPoolEpoch ||
                (nowNs >= e.idleSinceNs && (nowNs - e.idleSinceNs) >= kNMV2OwnedPoolIdleTtlNs)) {
                _idleOwnedBoBytes = (_idleOwnedBoBytes >= e.allocBytes)
                    ? (_idleOwnedBoBytes - e.allocBytes) : 0ULL;
                toDestroy.push_back(e.res);
                it = _idleOwnedBos.erase(it);
            } else {
                const uint64_t d = (e.idleSinceNs <= UINT64_MAX - kNMV2OwnedPoolIdleTtlNs)
                    ? (e.idleSinceNs + kNMV2OwnedPoolIdleTtlNs) : UINT64_MAX;
                if (d < earliestDeadline) earliestDeadline = d;
                ++it;
            }
        }
    }
    for (const NmV2ResourceInfo &r : toDestroy) {
        if (r.token_id != 0) {
            nm_v2_resource_destroy(_dev, r.token_id, r.token_generation, r.token_kind, r.token_flags);
        }
    }
    return earliestDeadline;
}

- (BOOL)_popOwnedBoForKind:(uint16_t)kind
                allocBytes:(uint64_t)allocBytes
                    layout:(uint16_t)layout
               pixelFormat:(uint16_t)pixelFormat
                     width:(uint32_t)width
                    height:(uint32_t)height
               strideBytes:(uint32_t)strideBytes
               sampleCount:(uint32_t)sampleCount
                   outInfo:(NmV2ResourceInfo *)outInfo
                  outEpoch:(uint64_t *)outEpoch {
    if (outInfo) *outInfo = NmV2ResourceInfo{};
    if (outEpoch) *outEpoch = 0ULL;
    const uint64_t minBytes = (kind == NM_RES_TEXTURE_2D) ? kNMV2OwnedPoolTexMinBytes : kNMV2OwnedPoolMinBytes;
    const uint64_t maxSingle = (kind == NM_RES_TEXTURE_2D)
        ? nm_v2_owned_tex_pool_max_single_bytes() : kNMV2OwnedPoolMaxSingleBytes;
    if (!_dev || !outInfo || allocBytes < minBytes || allocBytes > maxSingle) {
        return NO;
    }
    if (_hasPendingOwnedBos.load(std::memory_order_acquire)) {
        [self _reapPendingOwnedBos];
    }
    BOOL found = NO;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        if (_ownedBoPoolClosing) return NO;
        auto &pool = (kind == NM_RES_TEXTURE_2D) ? _idleOwnedTexBos : _idleOwnedBos;
        uint64_t &poolBytes = (kind == NM_RES_TEXTURE_2D) ? _idleOwnedTexBoBytes : _idleOwnedBoBytes;
        for (auto it = pool.rbegin(); it != pool.rend(); ++it) {
            const NMV2PooledOwnedBo &e = *it;
            if (e.epoch != _ownedBoPoolEpoch || e.kind != kind || e.allocBytes != allocBytes ||
                e.layout != layout) {
                continue;
            }
            if (kind == NM_RES_TEXTURE_2D &&
                (!e.res.cpu_ptr || e.pixelFormat != pixelFormat || e.width != width ||
                 e.height != height || e.strideBytes != strideBytes || e.sampleCount != sampleCount)) {
                continue;
            }
            *outInfo = e.res;
            if (outEpoch) *outEpoch = e.epoch;
            poolBytes = (poolBytes >= e.allocBytes) ? (poolBytes - e.allocBytes) : 0ULL;
            pool.erase(std::next(it).base());
            found = YES;
            break;
        }
    }
    if (found) {
        _diagOwnedPoolHits.fetch_add(1ULL, std::memory_order_relaxed);
    } else {
        _diagOwnedPoolMisses.fetch_add(1ULL, std::memory_order_relaxed);
    }
    return found;
}

- (BOOL)_tryRecycleOwnedBo:(const NMV2PooledOwnedBo &)entry {
    const BOOL isTex = (entry.kind == NM_RES_TEXTURE_2D);
    const uint64_t minBytes = isTex ? kNMV2OwnedPoolTexMinBytes : kNMV2OwnedPoolMinBytes;
    const uint64_t maxSingle = isTex ? nm_v2_owned_tex_pool_max_single_bytes() : kNMV2OwnedPoolMaxSingleBytes;
    // Textures require a valid CPU mapping so reuse can strictly reset UBWC flags or zero-init pixels.
    if (!_dev || entry.res.token_id == 0 || entry.epoch == 0ULL ||
        (isTex && entry.res.cpu_ptr == nullptr) ||
        entry.allocBytes < minBytes || entry.allocBytes > maxSingle) {
        return NO;
    }
    // 0-trap status-page lease check strictly OUTSIDE `_ownedBoPoolLock`!
    uint32_t reusable = 0u;
    const int32_t rc = nm_v2_resource_try_retire_for_reuse(
        _dev, entry.res.token_id, entry.res.token_generation,
        entry.res.token_kind, entry.res.token_flags, &reusable);
    if (rc != NM_V2_OK) return NO;

    std::vector<NmV2ResourceInfo> evicted;
    BOOL accepted = NO;
    uint64_t scheduleTexDeadlineNs = 0ULL;
    const uint64_t nowNs = nm_v2_uptime_ns();
    NMV2PooledOwnedBo stamped = entry;
    stamped.idleSinceNs = nowNs;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        if (!_ownedBoPoolClosing && stamped.epoch == _ownedBoPoolEpoch) {
            if (reusable != 0u) {
                auto &pool = isTex ? _idleOwnedTexBos : _idleOwnedBos;
                uint64_t &poolBytes = isTex ? _idleOwnedTexBoBytes : _idleOwnedBoBytes;
                const size_t maxCnt = isTex ? kNMV2OwnedTexPoolMaxCount : kNMV2OwnedPoolMaxCount;
                const uint64_t maxBytes = isTex ? nm_v2_owned_tex_pool_max_bytes() : nm_v2_owned_pool_max_bytes();
                while (!pool.empty() &&
                       (pool.size() >= maxCnt ||
                        poolBytes + stamped.allocBytes > maxBytes)) {
                    const NMV2PooledOwnedBo victim = pool.front();
                    pool.pop_front();
                    poolBytes = (poolBytes >= victim.allocBytes)
                        ? (poolBytes - victim.allocBytes) : 0ULL;
                    evicted.push_back(victim.res);
                }
                if (pool.size() < maxCnt && poolBytes + stamped.allocBytes <= maxBytes) {
                    pool.push_back(stamped);
                    poolBytes += stamped.allocBytes;
                    accepted = YES;
                    const uint64_t ttlNs = isTex ? kNMV2OwnedTexPoolIdleTtlNs : kNMV2OwnedPoolIdleTtlNs;
                    scheduleTexDeadlineNs = (nowNs <= UINT64_MAX - ttlNs)
                        ? (nowNs + ttlNs) : UINT64_MAX;
                }
            } else {
                auto &pendVec = isTex ? _pendingOwnedTexBos : _pendingOwnedBos;
                const size_t pendCap = isTex ? 64u : kNMV2OwnedPoolMaxPending;
                if (pendVec.size() < pendCap) {
                    pendVec.push_back(stamped);
                    _hasPendingOwnedBos.store(true, std::memory_order_release);
                    accepted = YES;
                    scheduleTexDeadlineNs = (nowNs <= UINT64_MAX - 500ULL * 1000ULL * 1000ULL)
                        ? (nowNs + 500ULL * 1000ULL * 1000ULL) : UINT64_MAX;
                }
            }
        }
    }
    for (const NmV2ResourceInfo &r : evicted) {
        if (r.token_id != 0) {
            nm_v2_resource_destroy(_dev, r.token_id, r.token_generation, r.token_kind, r.token_flags);
        }
    }
    if (scheduleTexDeadlineNs != 0ULL) {
        [self _scheduleIoSurfaceSweepForDeadlineNs:scheduleTexDeadlineNs];
    }
    return accepted;
}

- (uint64_t)_purgeOwnedBoPoolForFault:(BOOL)faulted {
    uint64_t droppedBytes = 0ULL;
    std::deque<NMV2PooledOwnedBo> idleDrop;
    std::deque<NMV2PooledOwnedBo> idleTexDrop;
    std::vector<NMV2PooledOwnedBo> pendingDrop;
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        if (faulted) {
            _ownedBoPoolEpoch += 1ULL;
        }
        idleDrop.swap(_idleOwnedBos);
        idleTexDrop.swap(_idleOwnedTexBos);
        pendingDrop.swap(_pendingOwnedBos);
        if (!_pendingOwnedTexBos.empty()) {
            pendingDrop.insert(pendingDrop.end(), _pendingOwnedTexBos.begin(), _pendingOwnedTexBos.end());
            _pendingOwnedTexBos.clear();
        }
        _idleOwnedBoBytes = 0ULL;
        _idleOwnedTexBoBytes = 0ULL;
        _hasPendingOwnedBos.store(false, std::memory_order_release);
    }
    if (_dev) {
        for (const NMV2PooledOwnedBo &e : idleDrop) {
            if (e.res.token_id != 0) {
                nm_v2_resource_destroy(_dev, e.res.token_id, e.res.token_generation, e.res.token_kind, e.res.token_flags);
            }
        }
        for (const NMV2PooledOwnedBo &e : idleTexDrop) {
            if (e.res.token_id != 0) {
                nm_v2_resource_destroy(_dev, e.res.token_id, e.res.token_generation, e.res.token_kind, e.res.token_flags);
            }
        }
        for (const NMV2PooledOwnedBo &e : pendingDrop) {
            if (e.res.token_id != 0) {
                nm_v2_resource_destroy(_dev, e.res.token_id, e.res.token_generation, e.res.token_kind, e.res.token_flags);
            }
        }
    }
    for (const NMV2PooledOwnedBo &e : idleDrop) droppedBytes += e.allocBytes;
    for (const NMV2PooledOwnedBo &e : idleTexDrop) droppedBytes += e.allocBytes;
    for (const NMV2PooledOwnedBo &e : pendingDrop) droppedBytes += e.allocBytes;
    return droppedBytes;
}

- (void)_trackVolatileResource:(id)res {
    if (!res) return;
    NMV2_LOCK_RAW(_volatileResourcesLock) {
        if (!_volatileResources) {
            _volatileResources = [NSHashTable weakObjectsHashTable];
        }
        [_volatileResources addObject:res];
    }
    const uint64_t nowNs = nm_v2_uptime_ns();
    const uint64_t deadline = (nowNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
        ? (nowNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
    [self _scheduleIoSurfaceSweepForDeadlineNs:deadline];
}

- (void)_untrackVolatileResource:(id)res {
    if (!res) return;
    NMV2_LOCK_RAW(_volatileResourcesLock) {
        [_volatileResources removeObject:res];
    }
}

- (void)_untrackVolatileResource:(id)res expectedGen:(uint64_t)expectedGen {
    if (!res) return;
    SEL genSel = sel_registerName("_currentPurgeGen");
    NMV2_LOCK_RAW(_volatileResourcesLock) {
        if ([res respondsToSelector:genSel]) {
            const uint64_t curGen = ((uint64_t (*)(id, SEL))objc_msgSend)(res, genSel);
            if (curGen != expectedGen) {
                return;
            }
        }
        [_volatileResources removeObject:res];
    }
}

- (uint64_t)_purgeVolatileResourcesForce:(BOOL)force atNs:(uint64_t)nowNs {
    if (!nm_v2_volatile_backing_purge_enabled(_devInfo.chip_id)) return UINT64_MAX;
    NSArray *snapshot = nil;
    NMV2_LOCK_RAW(_volatileResourcesLock) {
        if (_volatileResources.count > 0) {
            snapshot = [_volatileResources allObjects];
        }
    }
    if (snapshot.count == 0) return UINT64_MAX;
    uint64_t earliestDeadline = UINT64_MAX;
    SEL purgeSel = sel_registerName("_tryPurgeVolatileAtNs:force:outNextDeadlineNs:outGen:");
    for (id res in snapshot) {
        if (!res || ![res respondsToSelector:purgeSel]) continue;
        uint64_t resNext = UINT64_MAX;
        uint64_t observedGen = 0ULL;
        const BOOL purgedOrDropped = ((BOOL (*)(id, SEL, uint64_t, BOOL, uint64_t *, uint64_t *))objc_msgSend)(
            res, purgeSel, nowNs, force, &resNext, &observedGen);
        if (purgedOrDropped) {
            [self _untrackVolatileResource:res expectedGen:observedGen];
        } else if (resNext < earliestDeadline) {
            earliestDeadline = resNext;
        }
    }
    return earliestDeadline;
}

- (id<MTLCommandQueue>)_internalUploadQueueForDevice:(id<MTLDevice>)device {
    if (!device) return nil;
    NMV2_LOCK(self) {
        if (_internalUploadQueue) return _internalUploadQueue;
    }
    id<MTLCommandQueue> created = [device newCommandQueueWithMaxCommandBufferCount:8];
    if (!created) return nil;
    NMV2_LOCK(self) {
        if (!_internalUploadQueue) {
            _internalUploadQueue = created;
        }
        return _internalUploadQueue;
    }
}

- (void)_armMallocReliefTimerWithDelayNs:(uint64_t)delayNs {
    constexpr uint64_t kReliefDebounceNs = 1500ULL * 1000ULL * 1000ULL;
    constexpr uint64_t kReliefMaxDeferNs = 8000ULL * 1000ULL * 1000ULL;
    const uint64_t clampedDelayNs = (delayNs > kReliefDebounceNs) ? kReliefDebounceNs : delayNs;
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __weak NMV2DeviceState *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)clampedDelayNs), q, ^{
        NMV2DeviceState *strongSelf = weakSelf;
        if (!strongSelf) return;
        const uint64_t curNs = nm_v2_uptime_ns();
        const uint64_t dlNs = strongSelf->_mallocReliefDeadlineNs.load(std::memory_order_acquire);
        const uint64_t firstNs = strongSelf->_mallocReliefFirstRequestNs.load(std::memory_order_acquire);
        const BOOL hitMaxDefer = (firstNs != 0ULL && curNs >= firstNs && (curNs - firstNs) >= kReliefMaxDeferNs);
        if (!hitMaxDefer && dlNs > curNs && (dlNs - curNs) > (100ULL * 1000ULL * 1000ULL)) {
            [strongSelf _armMallocReliefTimerWithDelayNs:(dlNs - curNs)];
            return;
        }
        strongSelf->_mallocReliefFirstRequestNs.store(0ULL, std::memory_order_release);
        strongSelf->_mallocReliefPending.store(false, std::memory_order_release);
        strongSelf->_lastMallocReliefNs.store(curNs, std::memory_order_relaxed);
        malloc_zone_pressure_relief(nullptr, 0);
        // If another compile bumped the deadline right after clearing pending, re-arm cleanly.
        if (strongSelf->_mallocReliefDeadlineNs.load(std::memory_order_acquire) > dlNs &&
            !strongSelf->_mallocReliefPending.exchange(true, std::memory_order_acq_rel)) {
            uint64_t zero = 0ULL;
            (void)strongSelf->_mallocReliefFirstRequestNs.compare_exchange_strong(
                zero, nm_v2_uptime_ns(), std::memory_order_acq_rel, std::memory_order_relaxed);
            [strongSelf _armMallocReliefTimerWithDelayNs:kReliefDebounceNs];
        }
    });
}

- (void)_scheduleDebouncedMallocRelief {
    constexpr uint64_t kReliefDebounceNs = 1500ULL * 1000ULL * 1000ULL;
    const uint64_t nowNs = nm_v2_uptime_ns();
    const uint64_t targetNs = (nowNs <= UINT64_MAX - kReliefDebounceNs) ? (nowNs + kReliefDebounceNs) : UINT64_MAX;
    // Monotonic CAS-max update so concurrent callers never move deadline backwards.
    uint64_t curDl = _mallocReliefDeadlineNs.load(std::memory_order_acquire);
    while (curDl < targetNs &&
           !_mallocReliefDeadlineNs.compare_exchange_weak(
               curDl, targetNs, std::memory_order_acq_rel, std::memory_order_acquire)) {
    }
    uint64_t zero = 0ULL;
    (void)_mallocReliefFirstRequestNs.compare_exchange_strong(
        zero, nowNs, std::memory_order_acq_rel, std::memory_order_relaxed);
    if (_mallocReliefPending.exchange(true, std::memory_order_acq_rel)) {
        return;
    }
    [self _armMallocReliefTimerWithDelayNs:kReliefDebounceNs];
}

#if NM_V2_HAS_AIR_COMPILER
static inline uint64_t nm_v2_air_compiler_idle_teardown_ns(void) {
    return nm_v2_config_air_compiler_idle_ns();
}

- (std::shared_ptr<NmAirCompiler>)_acquireAirCompiler {
#ifdef NM_AIR_SERVICE_ONLY
    return {};
#else
    std::shared_ptr<NmAirCompiler> comp;
    NMV2_AIR_COMPILER_LOCK(self) {
        if (!_airCompiler) {
            const uint32_t airChipId = _devInfo.chip_id ? _devInfo.chip_id : NM_AIR_CHIP_ADRENO_740;
            NmAirCompiler *raw = nullptr;
            if (nm_air_compiler_create(airChipId, &raw) == NM_AIR_OK && raw) {
                _airCompiler = std::shared_ptr<NmAirCompiler>(raw, nm_air_compiler_destroy);
            }
        }
        if (_airCompiler) {
            comp = _airCompiler;
            _airCompilerActiveCompiles += 1u;
            _airCompilerLastUseNs = nm_v2_uptime_ns();
        }
    }
    return comp;
#endif
}

- (void)_releaseAirCompiler:(std::shared_ptr<NmAirCompiler>)comp {
    if (!comp) return;
    BOOL needArmTeardown = NO;
    NMV2_AIR_COMPILER_LOCK(self) {
        _airCompilerLastUseNs = nm_v2_uptime_ns();
        if (_airCompilerActiveCompiles > 0u) {
            _airCompilerActiveCompiles -= 1u;
        }
        if (_airCompiler && !_airCompilerTeardownPending) {
            _airCompilerTeardownPending = YES;
            needArmTeardown = YES;
        }
    }
    comp.reset();
    if (needArmTeardown) {
        [self _armAirCompilerTeardownWithDelayNs:nm_v2_air_compiler_idle_teardown_ns()];
    }
}

- (void)_armAirCompilerTeardownWithDelayNs:(uint64_t)delayNs {
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __weak NMV2DeviceState *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs), q, ^{
        NMV2DeviceState *strongSelf = weakSelf;
        if (!strongSelf) return;
        const uint64_t idleNs = nm_v2_air_compiler_idle_teardown_ns();
        std::shared_ptr<NmAirCompiler> toDestroy;
        uint64_t rearmDelayNs = 0ULL;
        NMV2_AIR_COMPILER_LOCK(strongSelf) {
            const uint64_t curNs = nm_v2_uptime_ns();
            const uint64_t lastNs = strongSelf->_airCompilerLastUseNs;
            if (strongSelf->_airCompiler && strongSelf->_airCompilerActiveCompiles > 0u) {
                rearmDelayNs = idleNs;
            } else if (strongSelf->_airCompiler && lastNs != 0ULL && curNs >= lastNs && (curNs - lastNs) < idleNs) {
                rearmDelayNs = idleNs - (curNs - lastNs);
            } else {
                if (strongSelf->_airCompiler) {
                    toDestroy = std::move(strongSelf->_airCompiler);
                }
                strongSelf->_airCompilerTeardownPending = NO;
            }
        }
        if (rearmDelayNs > 0ULL) {
            [strongSelf _armAirCompilerTeardownWithDelayNs:rearmDelayNs];
            return;
        }
        if (toDestroy) {
            toDestroy.reset();
            malloc_zone_pressure_relief(nullptr, 0);
        }
    });
}
#endif

- (void)_reclaimGpuMemoryForAllocFailure {
    (void)[self _purgeVolatileResourcesForce:YES atNs:nm_v2_uptime_ns()];
    [self _reapPendingSmallBufSlices];
    [self _reapPendingOwnedBos];
    [self _purgeOwnedBoPoolForFault:NO];
    [self _purgeTransientBoPool];
    nmv2_staging_pool_drain_owner((__bridge const void *)self);
    [self _purgeSmallBufferSlabsForFault:NO];
    [self _purgeIdleIoSurfaceRootsForFault:NO bumpEpoch:NO];
    if (_dev) {
        nm_v2_device_purge_pools(_dev);
        (void)nm_v2_device_wait_idle(_dev, 2000000000ULL);
        [self _reapPendingSmallBufSlices];
        [self _purgeSmallBufferSlabsForFault:NO];
        [self _purgeOwnedBoPoolForFault:NO];
        nm_v2_device_purge_pools(_dev);
    }
}

- (NMV2IoSurfaceRoot *)_acquireIoSurfaceRootForDevice:(id<MTLDevice>)device
                                            iosurface:(IOSurfaceRef)iosurface
                                      pageAlignedBase:(uint64_t)pageAlignedBase
                                        totalPinBytes:(uint64_t)totalPinBytes
                                          iosurfaceId:(uint32_t)iosurfaceId
                                          pixelFormat:(uint16_t)fmt
                                                width:(uint32_t)width
                                               height:(uint32_t)height
                                          strideBytes:(uint32_t)bpr
                                      wantGpuReadOnly:(BOOL)wantGpuReadOnly
                                                outRc:(int32_t *)outRc {
    if (outRc) *outRc = NM_V2_OK;
    if (!_dev || !iosurface || pageAlignedBase == 0ULL || totalPinBytes == 0ULL ||
        totalPinBytes > UINT64_MAX - pageAlignedBase) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        return nil;
    }
    const uint64_t reqEnd = pageAlignedBase + totalPinBytes;
    // Query purgeability strictly OUTSIDE `_ioSurfaceRootCond`: volatile/empty surfaces never hit
    // or enter the idle LRU cache.
    BOOL surfaceNonVolatile = nm_v2_iosurface_is_non_volatile(iosurface);
    BOOL waitedSincePurgeCheck = NO;

    const BOOL policyWantRo = nm_v2_iosurface_allow_ro_import() && wantGpuReadOnly;
    BOOL effWantRo = policyWantRo;
    NMV2IoSurfaceRoot *pending = nil;
    uint64_t importEpoch = 0ULL;
    BOOL hadIdleBeforeImport = NO;
    BOOL retriedFailedDestroy = NO;
    BOOL reapedPendingLease = NO;
    BOOL waitedIdleForPendingLease = NO;

    [_ioSurfaceRootCond lock];
    for (;;) {
        if (_ioSurfaceCacheClosing) {
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = NM_V2_ERR_FAULT;
            return nil;
        }
        const uint64_t nowNs = nm_v2_uptime_ns();
        effWantRo = policyWantRo;
        // Pass 1: determine whether any overlapping Active entry forces RW before classifying Idle entries.
        if (effWantRo) {
            for (NMV2IoSurfaceRoot *r in _liveIoSurfaceRoots) {
                if (!r || r->_state != NMV2IoSurfaceRootStateActive) continue;
                const uint64_t rEnd = r->_pageAlignedBase + r->_totalPinBytes;
                const BOOL overlaps = (r->_pageAlignedBase < reqEnd && pageAlignedBase < rEnd) ||
                                      (iosurfaceId != 0u && r->_iosurfaceId == iosurfaceId);
                if (overlaps && ((r->_gpuAccessMask & 2u) != 0u)) {
                    effWantRo = NO;
                    break;
                }
            }
        }

        // Pass 2: full conflict/expiry scan before accepting any Active or Idle hit.
        NSMutableArray<NMV2IoSurfaceRoot *> *toEvict = nil;
        NSMutableArray<NMV2IoSurfaceRoot *> *toEvictAsync = nil;
        NMV2IoSurfaceRoot *activeHit = nil;
        NMV2IoSurfaceRoot *idleHit = nil;
        BOOL mustWait = NO;
        BOOL hasDestroyFailed = NO;
        BOOL hasIdlePendingLease = NO;

        for (NMV2IoSurfaceRoot *r in _liveIoSurfaceRoots) {
            if (!r) continue;
            const uint64_t rEnd = r->_pageAlignedBase + r->_totalPinBytes;
            const BOOL overlaps = (r->_pageAlignedBase < reqEnd && pageAlignedBase < rEnd) ||
                                  (iosurfaceId != 0u && r->_iosurfaceId == iosurfaceId);
            if (r->_state == NMV2IoSurfaceRootStateIdle) {
                const BOOL expired = (nowNs >= r->_idleSinceNs &&
                                      (nowNs - r->_idleSinceNs) >= nm_v2_iosurface_idle_ttl_ns()) ||
                                     (!overlaps && !nm_v2_iosurface_has_external_owner(r->_iosurface));
                if (expired) {
                    [_idleIoSurfaceLru removeObjectIdenticalTo:r];
                    if (_idleIoSurfaceBytes >= r->_totalPinBytes) _idleIoSurfaceBytes -= r->_totalPinBytes;
                    else _idleIoSurfaceBytes = 0ULL;
                    r->_state = NMV2IoSurfaceRootStateDestroying;
                    r->_destroyInFlight = YES;
                    _diagIoSurfaceEvictions += 1ULL;
                    if (!overlaps && _ioSurfaceMaintQueue) {
                        if (!toEvictAsync) toEvictAsync = [[NSMutableArray alloc] init];
                        [toEvictAsync addObject:r];
                    } else {
                        if (!toEvict) toEvict = [[NSMutableArray alloc] init];
                        [toEvict addObject:r];
                    }
                    continue;
                }
                if (!overlaps) continue;
                const BOOL rIsRw = ((r->_gpuAccessMask & 2u) != 0u);
                const BOOL accessMatches = wantGpuReadOnly ||
                    (rIsRw && r->_fmt == fmt && r->_width == width &&
                     r->_height == height && r->_strideBytes == bpr);
                const BOOL canHitIdle =
                    accessMatches && surfaceNonVolatile && !_ioSurfaceCacheFaulted &&
                    iosurfaceId != 0u && r->_iosurfaceId == iosurfaceId &&
                    r->_pageAlignedBase == pageAlignedBase &&
                    r->_totalPinBytes == totalPinBytes &&
                    r->_res.token_id != 0 &&
                    nm_v2_iosurface_coherency_cacheable(r->_res.coherency_mode) &&
                    r->_cacheEpoch == _ioSurfaceCacheEpoch;
                if (canHitIdle && !idleHit) {
                    idleHit = r;
                } else {
                    // Evict ANY conflicting idle entry (RO->RW, base/size mismatch, partial overlap,
                    // volatile surface, stale epoch, or duplicate) BEFORE returning or importing!
                    [_idleIoSurfaceLru removeObjectIdenticalTo:r];
                    if (_idleIoSurfaceBytes >= r->_totalPinBytes) _idleIoSurfaceBytes -= r->_totalPinBytes;
                    else _idleIoSurfaceBytes = 0ULL;
                    r->_state = NMV2IoSurfaceRootStateDestroying;
                    r->_destroyInFlight = YES;
                    _diagIoSurfaceEvictions += 1ULL;
                    if (!toEvict) toEvict = [[NSMutableArray alloc] init];
                    [toEvict addObject:r];
                }
                continue;
            }
            if (!overlaps) continue;
            if (r->_state == NMV2IoSurfaceRootStateDestroyFailed) {
                if (r->_destroyInFlight) {
                    mustWait = YES;
                } else {
                    hasDestroyFailed = YES;
                }
            } else if (r->_state == NMV2IoSurfaceRootStateImporting ||
                       r->_state == NMV2IoSurfaceRootStateDestroying) {
                mustWait = YES;
                if (r->_state == NMV2IoSurfaceRootStateDestroying && !r->_destroyInFlight &&
                    [_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:r] != NSNotFound) {
                    hasIdlePendingLease = YES;
                }
            } else if (r->_state == NMV2IoSurfaceRootStateActive && !activeHit &&
                       r->_res.token_id != 0 &&
                       r->_pageAlignedBase == pageAlignedBase &&
                       r->_totalPinBytes == totalPinBytes) {
                const BOOL rIsRw = ((r->_gpuAccessMask & 2u) != 0u);
                const BOOL canReuseActive = wantGpuReadOnly ||
                    (rIsRw && r->_fmt == fmt && r->_width == width &&
                     r->_height == height && r->_strideBytes == bpr);
                if (canReuseActive) {
                    activeHit = r;
                }
            }
        }

        if (toEvictAsync.count > 0 && _ioSurfaceMaintQueue) {
            NSArray<NMV2IoSurfaceRoot *> *asyncBatch = toEvictAsync;
            toEvictAsync = nil;
            dispatch_async(_ioSurfaceMaintQueue, ^{
                [self _destroyMarkedIoSurfaceRoots:asyncBatch];
            });
        }
        if (toEvict.count > 0) {
            waitedSincePurgeCheck = YES;
            [_ioSurfaceRootCond unlock];
            [self _destroyMarkedIoSurfaceRoots:toEvict];
            [_ioSurfaceRootCond lock];
            continue;
        }
        if (mustWait) {
            waitedSincePurgeCheck = YES;
            if (hasIdlePendingLease) {
                if (!reapedPendingLease) {
                    reapedPendingLease = YES;
                    [_ioSurfaceRootCond unlock];
                    [self _reapPendingDestroyIoSurfaceRoots];
                    [_ioSurfaceRootCond lock];
                    continue;
                }
                if (!waitedIdleForPendingLease && _dev) {
                    waitedIdleForPendingLease = YES;
                    NmV2Device *dev = _dev;
                    [_ioSurfaceRootCond unlock];
                    (void)nm_v2_device_wait_idle(dev, 2000000000ULL);
                    [self _reapPendingDestroyIoSurfaceRoots];
                    [_ioSurfaceRootCond lock];
                    continue;
                }
                [_ioSurfaceRootCond unlock];
                if (outRc) *outRc = NM_V2_ERR_TIMEOUT;
                return nil;
            }
            [_ioSurfaceRootCond wait];
            continue;
        }
        if (hasDestroyFailed) {
            if (!retriedFailedDestroy) {
                retriedFailedDestroy = YES;
                waitedSincePurgeCheck = YES;
                [_ioSurfaceRootCond unlock];
                [self _reapPendingDestroyIoSurfaceRoots];
                [_ioSurfaceRootCond lock];
                continue;
            }
            [_ioSurfaceRootCond unlock];
            if (outRc) *outRc = NM_V2_ERR_BACKEND;
            return nil;
        }
        if (activeHit) {
            activeHit->_refCount += 1u;
            _diagIoSurfaceActiveHits += 1ULL;
            if (nm_v2_diag_trace_enabled()) {
                nm_v2_tracef("TRC ios-acq active id=%u %ux%u bpr=%u fmt=%u ro=%d ref=%u",
                             iosurfaceId, width, height, bpr, (unsigned)fmt, effWantRo ? 1 : 0,
                             activeHit->_refCount);
            }
            nm_v2_trace_sample_surface("acq-active", iosurfaceId, iosurface, width, height, bpr, (unsigned)fmt, nullptr);
            [_ioSurfaceRootCond unlock];
            return activeHit;
        }
        if (idleHit) {
            // P2 #7: Refresh purgeability outside lock if we waited or evicted before accepting
            // an idle hit so a surface marked Volatile during our wait is never reused!
            if (waitedSincePurgeCheck) {
                waitedSincePurgeCheck = NO;
                [_ioSurfaceRootCond unlock];
                surfaceNonVolatile = nm_v2_iosurface_is_non_volatile(iosurface);
                [_ioSurfaceRootCond lock];
                continue;
            }
            [_idleIoSurfaceLru removeObjectIdenticalTo:idleHit];
            if (_idleIoSurfaceBytes >= idleHit->_totalPinBytes) _idleIoSurfaceBytes -= idleHit->_totalPinBytes;
            else _idleIoSurfaceBytes = 0ULL;
            if (idleHit->_chargedToIdleBudget) {
                if (_idleAndEvictingIoSurfaceBytes >= idleHit->_totalPinBytes) {
                    _idleAndEvictingIoSurfaceBytes -= idleHit->_totalPinBytes;
                } else {
                    _idleAndEvictingIoSurfaceBytes = 0ULL;
                }
                idleHit->_chargedToIdleBudget = NO;
            }
            const BOOL isNonCoherent = (idleHit->_res.coherency_mode != NM_COHERENCY_OWNED_COHERENT);
            const uint32_t curSeed = isNonCoherent ? IOSurfaceGetSeed(iosurface) : 0u;
            const BOOL needCpuSync = isNonCoherent && idleHit->_res.token_id != 0 &&
                (curSeed != idleHit->_lastSyncedSeed || curSeed == 0u ||
                 idleHit->_cpuMappedDirectly.load(std::memory_order_acquire));
            idleHit->_idleSinceNs = 0ULL;
            _diagIoSurfaceIdleHits += 1ULL;
            if (nm_v2_diag_trace_enabled()) {
                nm_v2_tracef("TRC ios-acq idle id=%u %ux%u bpr=%u fmt=%u ro=%d seed=%u sync=%d",
                             iosurfaceId, width, height, bpr, (unsigned)fmt, effWantRo ? 1 : 0,
                             curSeed, needCpuSync ? 1 : 0);
            }
            nm_v2_trace_sample_surface("acq-idle", iosurfaceId, iosurface, width, height, bpr, (unsigned)fmt, nullptr);
            if (!needCpuSync) {
                idleHit->_state = NMV2IoSurfaceRootStateActive;
                idleHit->_refCount = 1u;
                [_ioSurfaceRootCond unlock];
                return idleHit;
            }
            // Publish temporary Importing barrier while marking CPU-written strictly OUTSIDE lock
            // (preserving lock DAG and blocking concurrent activeHit until CacheOwnershipTracker updates).
            idleHit->_state = NMV2IoSurfaceRootStateImporting;
            idleHit->_refCount = 0u;
            const NmV2ResourceInfo hitRes = idleHit->_res;
            [_ioSurfaceRootCond unlock];
            const int32_t markRc = nm_v2_resource_mark_cpu_written(
                _dev, hitRes.token_id, hitRes.token_generation, hitRes.token_kind, hitRes.token_flags);
            [_ioSurfaceRootCond lock];
            if (markRc != NM_V2_OK || _ioSurfaceCacheClosing || _ioSurfaceCacheFaulted ||
                idleHit->_cacheEpoch != _ioSurfaceCacheEpoch) {
                const BOOL retryFresh =
                    (markRc == NM_V2_OK && !_ioSurfaceCacheClosing && !_ioSurfaceCacheFaulted);
                const int32_t failRc = (markRc != NM_V2_OK) ? markRc : NM_V2_ERR_FAULT;
                idleHit->_state = NMV2IoSurfaceRootStateDestroying;
                idleHit->_destroyInFlight = YES;
                _diagIoSurfaceEvictions += 1ULL;
                [_ioSurfaceRootCond broadcast];
                [_ioSurfaceRootCond unlock];
                [self _destroyMarkedIoSurfaceRoots:@[idleHit]];
                if (retryFresh) {
                    waitedSincePurgeCheck = YES;
                    [_ioSurfaceRootCond lock];
                    continue;
                }
                if (outRc) *outRc = failRc;
                return nil;
            }
            idleHit->_lastSyncedSeed = curSeed;
            idleHit->_state = NMV2IoSurfaceRootStateActive;
            idleHit->_refCount = 1u;
            [_ioSurfaceRootCond broadcast];
            [_ioSurfaceRootCond unlock];
            return idleHit;
        }

        // Cache miss: publish an `Importing` reservation BEFORE unlocking so concurrent requests
        // on overlapping VAs or the same IOSurfaceID wait cleanly instead of racing RO vs RW!
        // Retain IOSurface BEFORE unlocking (P1 #2) so even a failed rollback keeps it pinned.
        if (!effWantRo && iosurfaceId != 0u) {
            if (_rwSeenIoSurfaceIds.size() >= 4096u) {
                _rwSeenIoSurfaceIds.clear();
            }
            _rwSeenIoSurfaceIds.insert(iosurfaceId);
        }
        importEpoch = _ioSurfaceCacheEpoch;
        hadIdleBeforeImport = (_idleIoSurfaceLru.count > 0 ||
                               _pendingDestroyIoSurfaceRoots.count > 0 ||
                               _idleAndEvictingIoSurfaceBytes > 0ULL);
        uint64_t iosVmObjId = 0ULL, iosVmObjOff = 0ULL;
        (void)nm_v2_query_vm_object_identity(pageAlignedBase, totalPinBytes,
                                             &iosVmObjId, &iosVmObjOff);
        const uint64_t iosEnd = pageAlignedBase + totalPinBytes;
        BOOL waitDrainingNoCopy = NO;
        for (NMV2NoCopyImportRoot *nc in _liveNoCopyRoots) {
            if (!nc || !nc->_managedTagDraining) continue;
            const uint64_t ncEnd = nc->_pageBase + nc->_pinBytes;
            const BOOL vaOvl = (nc->_pageBase < iosEnd && pageAlignedBase < ncEnd);
            const BOOL objOvl = nc->_vmVerified &&
                nm_v2_vm_subranges_overlap_ios_obj(nc->_vmSubranges, iosVmObjId, iosVmObjOff, totalPinBytes);
            if (vaOvl || objOvl) {
                waitDrainingNoCopy = YES;
                break;
            }
        }
        if (waitDrainingNoCopy) {
            [_ioSurfaceRootCond wait];
            continue;
        }
        pending = [[NMV2IoSurfaceRoot alloc] init];
        pending->_device = device;
        pending->_backendBox = _backendBox;
        pending->_pageAlignedBase = pageAlignedBase;
        pending->_totalPinBytes = totalPinBytes;
        pending->_vmObjectId = iosVmObjId;
        pending->_vmObjectOffset = iosVmObjOff;
        pending->_iosurfaceId = iosurfaceId;
        pending->_fmt = fmt;
        pending->_width = width;
        pending->_height = height;
        pending->_strideBytes = bpr;
        pending->_gpuAccessMask = effWantRo ? 1u : 3u;
        pending->_cacheEpoch = importEpoch;
        pending->_state = NMV2IoSurfaceRootStateImporting;
        CFRetain(iosurface);
        pending->_iosurface = iosurface;
        [_liveIoSurfaceRoots addObject:pending];
        NSMutableArray<NMV2NoCopyImportRoot *> *iosDraining = nil;
        for (NMV2NoCopyImportRoot *nc in _liveNoCopyRoots) {
            if (!nc || !nc->_allViewsManaged) continue;
            const uint64_t ncEnd = nc->_pageBase + nc->_pinBytes;
            const BOOL vaOvl = (nc->_pageBase < iosEnd && pageAlignedBase < ncEnd);
            const BOOL objOvl = nc->_vmVerified &&
                nm_v2_vm_subranges_overlap_ios_obj(nc->_vmSubranges, iosVmObjId, iosVmObjOff, totalPinBytes);
            if (vaOvl || objOvl) {
                nc->_allViewsManaged = NO;
                if (_backendBox) os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
                nc->_allViewsManagedAtomic.store(false, std::memory_order_release);
                if (_backendBox) os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
                nc->_managedTagDraining = YES;
                if (!iosDraining) iosDraining = [[NSMutableArray alloc] init];
                [iosDraining addObject:nc];
            }
        }
        _diagIoSurfaceMisses += 1ULL;
        if (nm_v2_diag_trace_enabled()) {
            nm_v2_tracef("TRC ios-acq miss id=%u %ux%u bpr=%u fmt=%u ro=%d base=0x%llx bytes=%llu",
                         iosurfaceId, width, height, bpr, (unsigned)fmt, effWantRo ? 1 : 0,
                         (unsigned long long)pageAlignedBase, (unsigned long long)totalPinBytes);
        }
        [_ioSurfaceRootCond unlock];
        [self _drainDemotedManagedNoCopyRoots:iosDraining];
        goto nmv2_ios_root_unlocked;
    }
    [_ioSurfaceRootCond unlock];
nmv2_ios_root_unlocked:

    // Perform kernel BO_IMPORT + BO_MAP strictly OUTSIDE `_ioSurfaceRootCond` so deferred-retire
    // fence waits (`nm_v2_wait_fence`) can never invert lock ordering with `_releaseIoSurfaceRoot:`.
    NmV2ResourceInfo rootInfo{};
    uint32_t effGpuAccess = effWantRo ? 1u : 3u;
    int32_t rc = nm_v2_resource_alloc_iosurface_ex(
        _dev, NM_RES_EXTERNAL_IOSURFACE, totalPinBytes, 4096, fmt, NM_LAYOUT_LINEAR,
        width, height, bpr, pageAlignedBase, iosurfaceId, effGpuAccess, &effGpuAccess, &rootInfo);
    if (rc != NM_V2_OK && rootInfo.token_id == 0 &&
        (rc == NM_V2_ERR_BACKEND || rc == NM_V2_ERR_PLAN)) {
        // Recover ONCE from hidden physical-page aliases (different VA/ID) or BO/IOVA/resident
        // pressure by purging all idle RO roots (also retrying if another thread concurrently
        // drained idle roots during our failed import!).
        const BOOL purged = [self _purgeIdleIoSurfaceRootsForFault:NO bumpEpoch:YES];
        if (purged || hadIdleBeforeImport) {
            [_ioSurfaceRootCond lock];
            importEpoch = _ioSurfaceCacheEpoch;
            [_ioSurfaceRootCond unlock];
            effGpuAccess = effWantRo ? 1u : 3u;
            rootInfo = NmV2ResourceInfo{};
            rc = nm_v2_resource_alloc_iosurface_ex(
                _dev, NM_RES_EXTERNAL_IOSURFACE, totalPinBytes, 4096, fmt, NM_LAYOUT_LINEAR,
                width, height, bpr, pageAlignedBase, iosurfaceId, effGpuAccess, &effGpuAccess,
                &rootInfo);
        }
    }
    if (rc != NM_V2_OK) {
        if (rootInfo.token_id != 0) {
            // P1 #2: Kernel BO_IMPORT+BO_MAP succeeded, registry rejected, and rollback BO_FREE
            // ALSO failed! Keep `pending` as `DestroyFailed` with its retained `IOSurfaceRef` so
            // overlapping requests stay blocked and maintenance retries until BO_FREE succeeds!
            BOOL closing = NO;
            [_ioSurfaceRootCond lock];
            pending->_res = rootInfo;
            pending->_state = NMV2IoSurfaceRootStateDestroyFailed;
            pending->_destroyInFlight = NO;
            if ([_pendingDestroyIoSurfaceRoots indexOfObjectIdenticalTo:pending] == NSNotFound) {
                [_pendingDestroyIoSurfaceRoots addObject:pending];
            }
            closing = _ioSurfaceCacheClosing;
            [_ioSurfaceRootCond broadcast];
            [_ioSurfaceRootCond unlock];
            if (!closing) {
                const uint64_t nowNs = nm_v2_uptime_ns();
                [self _scheduleIoSurfaceSweepForDeadlineNs:
                    (nowNs <= UINT64_MAX - 100ULL * 1000ULL * 1000ULL)
                        ? (nowNs + 100ULL * 1000ULL * 1000ULL)
                        : UINT64_MAX];
            }
        } else {
            IOSurfaceRef surfToRelease = nullptr;
            [_ioSurfaceRootCond lock];
            surfToRelease = pending->_iosurface;
            pending->_iosurface = nullptr;
            [_liveIoSurfaceRoots removeObjectIdenticalTo:pending];
            [_ioSurfaceRootCond broadcast];
            [_ioSurfaceRootCond unlock];
            if (surfToRelease) CFRelease(surfToRelease);
        }
        if (outRc) *outRc = rc;
        nm_v2_tracef("TRC ios-import-fail id=%u rc=%d", iosurfaceId, rc);
        return nil;
    }

    // #510 P5-4: Newly imported non-coherent IOSurface roots start `CpuDirty` before publication
    // so any concurrent CPU write via a host alias that occurred before publication never skips clean!
    uint32_t initSyncedSeed = 0u;
    if (rootInfo.token_id != 0 && rootInfo.coherency_mode != NM_COHERENCY_OWNED_COHERENT) {
        const uint32_t snapSeed = IOSurfaceGetSeed(iosurface);
        if (nm_v2_resource_mark_cpu_written(_dev, rootInfo.token_id, rootInfo.token_generation,
                                            rootInfo.token_kind, rootInfo.token_flags) == NM_V2_OK) {
            initSyncedSeed = snapSeed;
        }
    }

    [_ioSurfaceRootCond lock];
    pending->_res = rootInfo;
    pending->_gpuAccessMask = effGpuAccess ? effGpuAccess : 3u;
    pending->_lastSyncedSeed = initSyncedSeed;
    pending->_cacheEpoch = importEpoch;
    pending->_refCount = 1u;
    pending->_state = NMV2IoSurfaceRootStateActive;
    if (nm_v2_diag_trace_enabled()) {
        nm_v2_tracef("TRC ios-import id=%u tok=%llu coh=%u gen=%u seed=%u base=0x%llx bytes=%llu",
                     iosurfaceId, (unsigned long long)rootInfo.token_id,
                     (unsigned)rootInfo.coherency_mode, rootInfo.token_generation, initSyncedSeed,
                     (unsigned long long)pageAlignedBase, (unsigned long long)totalPinBytes);
        nm_v2_trace_sample_surface("imp", iosurfaceId, iosurface, width, height, bpr, (unsigned)fmt, nullptr);
    }
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];
    return pending;
}

- (void)_releaseIoSurfaceRoot:(NMV2IoSurfaceRoot *)root {
    if (!root) return;
    // Fast pre-check outside lock: allow non-volatile externally-owned coherent RO+RW IOSurfaces.
    const NSUInteger maxIdleCount = nm_v2_iosurface_idle_max_count();
    const uint64_t maxIdleBytes = nm_v2_iosurface_idle_max_bytes();
    const uint64_t hardTotalCap = maxIdleBytes + nm_v2_iosurface_evicting_headroom_bytes();
    const BOOL cacheCandidate =
        (root->_res.token_id != 0) &&
        (root->_iosurface != nullptr) &&
        (root->_iosurfaceId != 0u) &&
        nm_v2_iosurface_coherency_cacheable(root->_res.coherency_mode) &&
        (root->_totalPinBytes <= kNMV2IoSurfaceIdleMaxSingleBytes) &&
        (root->_totalPinBytes <= maxIdleBytes);
    BOOL hasExtOwner = cacheCandidate ? nm_v2_root_has_external_owner(root, 0) : NO;
    BOOL surfaceNonVolatile = (cacheCandidate && hasExtOwner)
        ? nm_v2_iosurface_is_non_volatile(root->_iosurface) : NO;
    BOOL didEvictForBudget = NO;

    [_ioSurfaceRootCond lock];
    if (root->_state != NMV2IoSurfaceRootStateActive || root->_refCount == 0u) {
        [_ioSurfaceRootCond unlock];
        nm_v2_diag_logf("WARNING: unexpected _releaseIoSurfaceRoot state=%u refCount=%u id=%u",
                        (unsigned)root->_state, root->_refCount, root->_iosurfaceId);
        return;
    }
    for (;;) {
        if (root->_refCount > 1u) {
            root->_refCount -= 1u;
            [_ioSurfaceRootCond unlock];
            return;
        }
        const uint64_t nowNs = nm_v2_uptime_ns();
        BOOL rejectedOverlap = NO;
        BOOL eligibleForIdle =
            cacheCandidate && hasExtOwner && surfaceNonVolatile && (_ioSurfaceSweepTimer != nil) &&
            !_ioSurfaceCacheClosing && !_ioSurfaceCacheFaulted &&
            (root->_cacheEpoch == _ioSurfaceCacheEpoch);
        if (eligibleForIdle) {
            const uint64_t rootEnd = root->_pageAlignedBase + root->_totalPinBytes;
            for (NMV2IoSurfaceRoot *other in _liveIoSurfaceRoots) {
                if (!other || other == root) continue;
                const uint64_t oEnd = other->_pageAlignedBase + other->_totalPinBytes;
                const BOOL overlaps = (other->_pageAlignedBase < rootEnd && root->_pageAlignedBase < oEnd) ||
                                      (other->_iosurfaceId == root->_iosurfaceId);
                if (overlaps) {
                    eligibleForIdle = NO;
                    rejectedOverlap = YES;
                    break;
                }
            }
        }

        NSMutableArray<NMV2IoSurfaceRoot *> *asyncEvict = nil;
        if (eligibleForIdle && !didEvictForBudget) {
            NSMutableArray<NMV2IoSurfaceRoot *> *toEvict = nil;
            // 1. Sweep expired or unowned idle roots first (never expiring live companion publishers).
            for (NSInteger i = (NSInteger)_idleIoSurfaceLru.count - 1; i >= 0; --i) {
                NMV2IoSurfaceRoot *r = _idleIoSurfaceLru[(NSUInteger)i];
                const BOOL deadOrExpired =
                    (!r || (!nm_v2_root_is_live_companion_publisher(r) &&
                            ((nowNs >= r->_idleSinceNs && (nowNs - r->_idleSinceNs) >= nm_v2_iosurface_idle_ttl_ns()) ||
                             !nm_v2_root_has_external_owner(r, 0))));
                if (deadOrExpired) {
                    [_idleIoSurfaceLru removeObjectAtIndex:(NSUInteger)i];
                    if (r) {
                        if (_idleIoSurfaceBytes >= r->_totalPinBytes) _idleIoSurfaceBytes -= r->_totalPinBytes;
                        else _idleIoSurfaceBytes = 0ULL;
                        r->_state = NMV2IoSurfaceRootStateDestroying;
                        r->_destroyInFlight = YES;
                        _diagIoSurfaceEvictions += 1ULL;
                        if (!toEvict) toEvict = [[NSMutableArray alloc] init];
                        [toEvict addObject:r];
                    }
                }
            }
            // 2. Evict ONLY the minimum oldest LRU victims needed for count & live idle byte budget.
            // Prefer evicting non-publisher entries first so live externally-owned UBWC/XR10
            // companion publishers are never displaced by disposable idle IOSurfaces.
            const BOOL rootIsLivePublisher = nm_v2_root_is_live_companion_publisher(root);
            while (_idleIoSurfaceLru.count >= maxIdleCount ||
                   _idleIoSurfaceBytes > maxIdleBytes - root->_totalPinBytes) {
                if (_idleIoSurfaceLru.count == 0) break;
                NSUInteger victimIdx = NSNotFound;
                for (NSUInteger idx = 0; idx < _idleIoSurfaceLru.count; ++idx) {
                    NMV2IoSurfaceRoot *cand = _idleIoSurfaceLru[idx];
                    if (!nm_v2_root_is_live_companion_publisher(cand)) {
                        victimIdx = idx;
                        break;
                    }
                }
                if (victimIdx == NSNotFound) {
                    if (!rootIsLivePublisher) break;
                    victimIdx = 0;
                }
                NMV2IoSurfaceRoot *victim = _idleIoSurfaceLru[victimIdx];
                [_idleIoSurfaceLru removeObjectAtIndex:victimIdx];
                if (victim) {
                    if (_idleIoSurfaceBytes >= victim->_totalPinBytes) _idleIoSurfaceBytes -= victim->_totalPinBytes;
                    else _idleIoSurfaceBytes = 0ULL;
                    victim->_state = NMV2IoSurfaceRootStateDestroying;
                    victim->_destroyInFlight = YES;
                    _diagIoSurfaceEvictions += 1ULL;
                    if (!toEvict) toEvict = [[NSMutableArray alloc] init];
                    [toEvict addObject:victim];
                }
            }
            if (toEvict.count > 0) {
                // R5: Dispatch LRU evictions async on _ioSurfaceMaintQueue whenever total pinned+evicting
                // bytes stay within hard headroom, eliminating synchronous BO_FREE stalls on render threads.
                if (_ioSurfaceMaintQueue != nil &&
                    _idleAndEvictingIoSurfaceBytes <= hardTotalCap - root->_totalPinBytes) {
                    asyncEvict = toEvict;
                } else {
                    didEvictForBudget = YES;
                    [_ioSurfaceRootCond unlock];
                    [self _destroyMarkedIoSurfaceRoots:toEvict];
                    hasExtOwner = nm_v2_root_has_external_owner(root, 0);
                    surfaceNonVolatile = hasExtOwner ? nm_v2_iosurface_is_non_volatile(root->_iosurface) : NO;
                    [_ioSurfaceRootCond lock];
                    continue;
                }
            }
        }

        // Commit the 1 -> 0 transition while keeping total idle+evicting bytes strictly bounded.
        root->_refCount = 0u;
        const BOOL fitsBudget =
            eligibleForIdle &&
            (_idleIoSurfaceLru.count < maxIdleCount) &&
            (_idleIoSurfaceBytes <= maxIdleBytes - root->_totalPinBytes) &&
            (_idleAndEvictingIoSurfaceBytes <= hardTotalCap - root->_totalPinBytes);
        if (fitsBudget) {
            root->_state = NMV2IoSurfaceRootStateIdle;
            root->_idleSinceNs = nowNs;
            root->_chargedToIdleBudget = YES;
            if (nm_v2_diag_trace_enabled()) {
                nm_v2_tracef("TRC ios-rel idle id=%u ref=0 bytes=%llu lru=%lu",
                             root->_iosurfaceId, (unsigned long long)root->_totalPinBytes,
                             (unsigned long)_idleIoSurfaceLru.count);
            }
            nm_v2_trace_sample_surface("rel-idle", root->_iosurfaceId, root->_iosurface,
                                       root->_width, root->_height, root->_strideBytes,
                                       (unsigned)root->_fmt, nullptr);
            [_idleIoSurfaceLru addObject:root];
            _idleIoSurfaceBytes += root->_totalPinBytes;
            _idleAndEvictingIoSurfaceBytes += root->_totalPinBytes;
            if (_idleAndEvictingIoSurfaceBytes > _diagIoSurfacePeakIdleBytes) {
                _diagIoSurfacePeakIdleBytes = _idleAndEvictingIoSurfaceBytes;
            }
            const uint64_t deadlineNs = (nowNs <= UINT64_MAX - nm_v2_iosurface_idle_ttl_ns())
                ? (nowNs + nm_v2_iosurface_idle_ttl_ns())
                : UINT64_MAX;
            [_ioSurfaceRootCond unlock];
            if (asyncEvict.count > 0 && _ioSurfaceMaintQueue) {
                dispatch_async(_ioSurfaceMaintQueue, ^{
                    [self _destroyMarkedIoSurfaceRoots:asyncEvict];
                });
            }
            [self _scheduleIoSurfaceSweepForDeadlineNs:deadlineNs];
            return;
        }
        if (cacheCandidate && !_ioSurfaceCacheClosing && !_ioSurfaceCacheFaulted) {
            if (!hasExtOwner) {
                _diagIoSurfaceRejNoExt += 1ULL;
            } else if (!surfaceNonVolatile) {
                _diagIoSurfaceRejVolatile += 1ULL;
            } else if (rejectedOverlap) {
                _diagIoSurfaceRejOverlap += 1ULL;
            } else if (eligibleForIdle && !fitsBudget) {
                _diagIoSurfaceRejBudget += 1ULL;
            }
        }
        if (asyncEvict.count > 0 && _ioSurfaceMaintQueue) {
            dispatch_async(_ioSurfaceMaintQueue, ^{
                [self _destroyMarkedIoSurfaceRoots:asyncEvict];
            });
        }

        if (nm_v2_diag_trace_enabled()) {
            nm_v2_tracef("TRC ios-rel drop id=%u ref=0 bytes=%llu cand=%d ext=%d nonvol=%d overlap=%d eligible=%d state=%u",
                         root->_iosurfaceId, (unsigned long long)root->_totalPinBytes,
                         cacheCandidate ? 1 : 0, hasExtOwner ? 1 : 0, surfaceNonVolatile ? 1 : 0,
                         rejectedOverlap ? 1 : 0, eligibleForIdle ? 1 : 0, (unsigned)root->_state);
        }
        nm_v2_trace_sample_surface("rel-drop", root->_iosurfaceId, root->_iosurface,
                                   root->_width, root->_height, root->_strideBytes,
                                   (unsigned)root->_fmt, nullptr);
        root->_state = NMV2IoSurfaceRootStateDestroying;
        root->_destroyInFlight = YES;
        root->_chargedToIdleBudget = NO;
        [_ioSurfaceRootCond unlock];
        [self _destroyMarkedIoSurfaceRoots:@[root]];
        return;
    }
}

// ============================================================================
// #510: Shadow Backing Coordinator Implementation
// ============================================================================
- (NMV2DirectTokenLeases)_acquireLiveDirectLeasesOverlappingRanges:(const std::vector<NMV2PhysRange> &)ranges {
    NMV2DirectTokenLeases leases{};
    if (!_ioSurfaceRootCond || ranges.empty()) return leases;
    BOOL anyValidRange = NO;
    for (const NMV2PhysRange &rg : ranges) {
        if (rg.byteExtent > 0ULL) {
            anyValidRange = YES;
            break;
        }
    }
    if (!anyValidRange) return leases;
    [_ioSurfaceRootCond lock];
    for (NMV2IoSurfaceRoot *r in _liveIoSurfaceRoots) {
        if (!r || r->_isNoCopyReservation || r->_res.token_id == 0 ||
            r->_state != NMV2IoSurfaceRootStateActive) {
            continue;
        }
        NMV2PhysRange rRange{};
        rRange.iosurfaceId = r->_iosurfaceId;
        rRange.fallbackSurfPtr = (r->_iosurfaceId == 0u && r->_iosurface) ? (uint64_t)(uintptr_t)r->_iosurface : 0ULL;
        rRange.cpuBaseAddr = r->_pageAlignedBase;
        rRange.relOffset = 0ULL;
        rRange.byteExtent = r->_totalPinBytes;
        rRange.vmObjectId = r->_vmObjectId;
        rRange.vmObjectOffset = r->_vmObjectOffset;
        BOOL matched = NO;
        for (const NMV2PhysRange &rg : ranges) {
            if (nm_v2_phys_ranges_may_overlap(rg, rRange)) {
                matched = YES;
                break;
            }
        }
        if (matched) {
            r->_refCount += 1u;
            if (!leases.ioSurfaceRoots) leases.ioSurfaceRoots = [[NSMutableArray alloc] init];
            [leases.ioSurfaceRoots addObject:r];
        }
    }
    // #510 P1 #9 / P2 #16 / F6 / F8 / P5-3 / P5-6: Snapshot live `bytesNoCopy` host-import buffers.
    // An anchor's `_res` and `_physRange` are set before it is published and never change, so test the
    // range first and load the weak `_owner` only for anchors that may overlap. Unrelated buffers then
    // cost one range check: no objc_loadWeakRetained, no retain, and no strong ref that would have to be
    // dropped on `_deferredReleaseQueue` (so no user `deallocator` can run under `_ioSurfaceRootCond`).
    // Dead anchors that never overlap are pruned when new anchors are registered (`_hostImportPruneThreshold`).
    for (NSInteger i = (NSInteger)_liveHostImportAnchors.count - 1; i >= 0; --i) {
        NMV2HostImportLeaseAnchor *a = _liveHostImportAnchors[(NSUInteger)i];
        if (!a || a->_res.token_id == 0) continue;
        BOOL matched = NO;
        for (const NMV2PhysRange &rg : ranges) {
            if (nm_v2_phys_ranges_may_overlap(rg, a->_physRange)) {
                matched = YES;
                break;
            }
        }
        if (!matched) continue;
        id strongOwner = a->_owner;
        if (!strongOwner) {
            [_liveHostImportAnchors removeObjectAtIndex:(NSUInteger)i];
            continue;
        }
        // The lease keeps `strongOwner`; `_releaseLiveDirectLeases:` drops it on `_deferredReleaseQueue`.
        if (!leases.hostImportOwners) leases.hostImportOwners = [[NSMutableArray alloc] init];
        [leases.hostImportOwners addObject:strongOwner];
        leases.hostImportTokens.push_back(a->_res);
        leases.hostImportRanges.push_back(a->_physRange);
    }
    [_ioSurfaceRootCond unlock];
    return leases;
}

- (void)_releaseLiveDirectLeases:(NMV2DirectTokenLeases &)leases {
    for (NMV2IoSurfaceRoot *r in leases.ioSurfaceRoots) {
        if (r) [self _releaseIoSurfaceRoot:r];
    }
    leases.ioSurfaceRoots = nil;
    // #510 P5-6: Defer dropping strong `NMV2Buffer` owners onto `_deferredReleaseQueue` so user
    // `deallocator` blocks NEVER execute synchronously while holding an outer shadow reservation!
    if (leases.hostImportOwners.count > 0 && _deferredReleaseQueue) {
        NSArray *drop = leases.hostImportOwners;
        leases.hostImportOwners = nil;
        dispatch_async(_deferredReleaseQueue, ^{ (void)drop; });
    } else {
        leases.hostImportOwners = nil;
    }
    leases.hostImportTokens.clear();
    leases.hostImportRanges.clear();
}

- (void)_markDirectRootsCpuWrittenOverlappingRange:(const NMV2PhysRange &)range
                                       extraTokens:(const std::vector<NmV2ResourceInfo> &)extraTokens
                                       skipLeaseId:(uint64_t)skipLeaseId {
    if (!_dev) return;
    std::vector<NMV2PhysRange> rgs;
    if (range.byteExtent > 0ULL) rgs.push_back(range);
    if (rgs.empty() && extraTokens.empty()) return;
    // #510 P5-1 / P5-2: Transitioning a shared root BO to `CpuDirty` MUST run `prepare_cpu_read`
    // (`dc civac`: clean+invalidate) first under a CPU write scope (`isCpuWrite:YES`) so any prior
    // retired `GpuDirty` region on the same root BO is invalidated while preserving CPU writes!
    NMV2DirectRootCpuScope scope{};
    const int32_t rc = [self _beginDirectCpuCacheScopeForRanges:rgs
                                                    extraTokens:extraTokens
                                                    skipLeaseId:skipLeaseId
                                                     isCpuWrite:YES
                                               doPrepareCpuRead:YES
                                                       outScope:&scope
                                                    outHasAlias:nullptr];
    if (rc == NM_V2_OK) {
        [self _endDirectCpuCacheScope:scope writeRanges:rgs writeExtraTokens:extraTokens];
    }
}

- (void)_markDirectRootsCpuWrittenOverlappingRange:(const NMV2PhysRange &)range {
    [self _markDirectRootsCpuWrittenOverlappingRange:range extraTokens:{} skipLeaseId:0ULL];
}

- (BOOL)_hasFaultedDirectRangeOverlappingLocked:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL) return NO;
    for (const NMV2PhysRange &fr : _faultedDirectRanges) {
        if (nm_v2_phys_ranges_may_overlap(range, fr)) return YES;
    }
    return NO;
}

- (BOOL)_hasInFlightDirectAccessOverlappingLocked:(const NMV2PhysRange &)range
                                       writesOnly:(BOOL)writesOnly
                                 gpuSubmittedOnly:(BOOL)gpuSubmittedOnly
                                      skipLeaseId:(uint64_t)skipLeaseId {
    if (range.byteExtent == 0ULL) return NO;
    for (const NMV2InFlightDirectLease &lease : _inFlightDirectLeases) {
        if (skipLeaseId != 0ULL && lease.leaseId == skipLeaseId) continue;
        if (gpuSubmittedOnly && !lease.gpuSubmitted) continue;
        for (const NMV2PhysRange &wr : lease.writeRanges) {
            if (nm_v2_phys_ranges_may_overlap(range, wr)) return YES;
        }
        if (!writesOnly) {
            for (const NMV2PhysRange &rr : lease.readRanges) {
                if (nm_v2_phys_ranges_may_overlap(range, rr)) return YES;
            }
        }
    }
    return NO;
}

- (BOOL)_hasInFlightDirectAccessOverlappingLocked:(const NMV2PhysRange &)range
                                       writesOnly:(BOOL)writesOnly
                                      skipLeaseId:(uint64_t)skipLeaseId {
    return [self _hasInFlightDirectAccessOverlappingLocked:range
                                                writesOnly:writesOnly
                                          gpuSubmittedOnly:NO
                                               skipLeaseId:skipLeaseId];
}

- (BOOL)_hasCommittedDirectWriteOverlappingLocked:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL) return NO;
    for (const NMV2CommittedDirectWrite &cw : _committedDirectWrites) {
        for (const NMV2PhysRange &wr : cw.ranges) {
            if (nm_v2_phys_ranges_may_overlap(range, wr)) return YES;
        }
    }
    return NO;
}

- (BOOL)_hasActiveCpuPrepHoldOverlappingLocked:(const NMV2PhysRange &)range
                                    writesOnly:(BOOL)writesOnly {
    if (range.byteExtent == 0ULL) return NO;
    for (const NMV2CpuPrepHold &h : _activeCpuPrepHolds) {
        if (writesOnly && !h.isCpuWrite) continue;
        for (const NMV2PhysRange &hr : h.ranges) {
            if (nm_v2_phys_ranges_may_overlap(range, hr)) return YES;
        }
    }
    return NO;
}

- (BOOL)_hasLiveShadowRootOverlappingAnyDirectAccess:(const std::vector<NMV2DirectAccessRecord> &)accesses {
    if (accesses.empty() || _liveShadowRootCount.load(std::memory_order_acquire) == 0u || !_shadowCond) {
        return NO;
    }
    BOOL matched = NO;
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
        if (!r || r->_faulted || r->_state == NMV2IoSurfaceShadowRootStateDestroying) continue;
        for (const NMV2DirectAccessRecord &d : accesses) {
            if (nm_v2_phys_ranges_may_overlap(r->_physRange, d.range)) {
                matched = YES;
                break;
            }
        }
        if (matched) break;
    }
    [_shadowCond unlock];
    return matched;
}

- (BOOL)_isRangeFaultedForShadow:(const NMV2PhysRange &)range {
    if (!_shadowCond || range.byteExtent == 0ULL) return NO;
    [_shadowCond lock];
    const BOOL faulted = _shadowClosing || [self _hasFaultedDirectRangeOverlappingLocked:range];
    [_shadowCond unlock];
    return faulted;
}

// #510 P1 #7 / #8 / F2 / F3 / F10 / P5-1 / P5-2 / P5-4: Unified whole-root CPU cache scope!
// 1) Leases ALL live `NMV2IoSurfaceRoot` / `bytesNoCopy` aliases potentially overlapping `ranges`.
// 2) Waits for submitted GPU leases (`gpuSubmittedOnly:YES` -> strict DAG, zero deadlock):
//    - CPU reads (`isCpuWrite == NO`) wait on overlapping GPU writes (`writesOnly:YES`).
//    - CPU writes (`isCpuWrite == YES`) wait on BOTH overlapping GPU reads AND writes (`writesOnly:NO`).
// 3) Registers `NMV2CpuPrepHold{holdId, isCpuWrite, holdRanges}` in `_activeCpuPrepHolds` and KEEPS IT
//    HELD across `prepare_cpu_read` (mandatory whenever `doPrepareCpuRead || isCpuWrite` so `dc civac`
//    preserves CPU writes while never discarding un-invalidated `GpuDirty`!), CPU access, AND
//    `mark_cpu_written` (re-scanning live aliases before release to catch concurrently published roots!).
- (int32_t)_beginDirectCpuCacheScopeForRanges:(const std::vector<NMV2PhysRange> &)ranges
                                  extraTokens:(const std::vector<NmV2ResourceInfo> &)extraTokens
                                  skipLeaseId:(uint64_t)skipLeaseId
                                   isCpuWrite:(BOOL)isCpuWrite
                             doPrepareCpuRead:(BOOL)doPrepareCpuRead
                                     outScope:(NMV2DirectRootCpuScope *)outScope
                                  outHasAlias:(BOOL *)outHasAlias {
    if (outHasAlias) *outHasAlias = NO;
    if (outScope) {
        outScope->holdId = 0ULL;
        outScope->leases = NMV2DirectTokenLeases{};
    }
    if (!_dev) return NM_V2_OK;
    // #510 P5-1: Always run `prepare_cpu_read` (`dc civac`) before transitioning any root to `CpuDirty`!
    const BOOL effPrepare = doPrepareCpuRead || isCpuWrite;

    std::vector<NMV2PhysRange> validRanges;
    for (const NMV2PhysRange &rg : ranges) {
        if (rg.byteExtent > 0ULL) validRanges.push_back(rg);
    }

    NMV2DirectRootCpuScope localScope{};
    if (!validRanges.empty()) {
        localScope.leases = [self _acquireLiveDirectLeasesOverlappingRanges:validRanges];
        const BOOL hasAlias = (localScope.leases.ioSurfaceRoots.count > 0) ||
                              (!localScope.leases.hostImportTokens.empty());
        if (outHasAlias) *outHasAlias = hasAlias;

        std::vector<NMV2PhysRange> holdRanges = validRanges;
        for (NMV2IoSurfaceRoot *dr in localScope.leases.ioSurfaceRoots) {
            if (!dr) continue;
            NMV2PhysRange drRange{};
            drRange.iosurfaceId = dr->_iosurfaceId;
            drRange.fallbackSurfPtr = (dr->_iosurfaceId == 0u && dr->_iosurface) ? (uint64_t)(uintptr_t)dr->_iosurface : 0ULL;
            drRange.cpuBaseAddr = dr->_pageAlignedBase;
            drRange.relOffset = 0ULL;
            drRange.byteExtent = dr->_totalPinBytes;
            drRange.vmObjectId = dr->_vmObjectId;
            drRange.vmObjectOffset = dr->_vmObjectOffset;
            holdRanges.push_back(drRange);
        }
        for (const NMV2PhysRange &hr : localScope.leases.hostImportRanges) {
            holdRanges.push_back(hr);
        }

        if (_shadowCond) {
            [_shadowCond lock];
            for (;;) {
                BOOL faulted = _shadowClosing;
                BOOL busy = NO;
                if (!faulted) {
                    for (const NMV2PhysRange &hr : holdRanges) {
                        if ([self _hasFaultedDirectRangeOverlappingLocked:hr]) {
                            faulted = YES;
                            break;
                        }
                        if ([self _hasInFlightDirectAccessOverlappingLocked:hr
                                                                 writesOnly:(!isCpuWrite)
                                                           gpuSubmittedOnly:YES
                                                                skipLeaseId:skipLeaseId]) {
                            busy = YES;
                        }
                    }
                }
                if (faulted) {
                    [_shadowCond unlock];
                    [self _releaseLiveDirectLeases:localScope.leases];
                    return NM_V2_ERR_FAULT;
                }
                if (!busy) {
                    localScope.holdId = ++_nextCpuPrepHoldId;
                    _activeCpuPrepHolds.push_back(
                        NMV2CpuPrepHold{localScope.holdId, isCpuWrite, std::move(holdRanges)});
                    break;
                }
                [_shadowCond wait];
            }
            [_shadowCond unlock];
        }
    }

    int32_t rc = NM_V2_OK;
    if (effPrepare) {
        std::vector<std::pair<uint64_t, uint64_t>> seen;
        auto doPrep = [&](const NmV2ResourceInfo &tok) -> int32_t {
            if (tok.token_id == 0) return NM_V2_OK;
            for (const auto &p : seen) {
                if (p.first == tok.token_id && p.second == tok.token_generation) return NM_V2_OK;
            }
            seen.push_back({tok.token_id, tok.token_generation});
            return nm_v2_resource_prepare_cpu_read(
                _dev, tok.token_id, tok.token_generation, tok.token_kind, tok.token_flags);
        };
        for (const NmV2ResourceInfo &tok : extraTokens) {
            rc = doPrep(tok);
            if (rc != NM_V2_OK) break;
        }
        if (rc == NM_V2_OK) {
            for (NMV2IoSurfaceRoot *dr in localScope.leases.ioSurfaceRoots) {
                if (!dr) continue;
                rc = doPrep(dr->_res);
                if (rc != NM_V2_OK) break;
            }
        }
        if (rc == NM_V2_OK) {
            for (const NmV2ResourceInfo &tok : localScope.leases.hostImportTokens) {
                rc = doPrep(tok);
                if (rc != NM_V2_OK) break;
            }
        }
    }

    if (rc != NM_V2_OK) {
        [self _endDirectCpuCacheScope:localScope writeRanges:{} writeExtraTokens:{}];
        return rc;
    }
    if (outScope) {
        *outScope = std::move(localScope);
    } else {
        [self _endDirectCpuCacheScope:localScope writeRanges:{} writeExtraTokens:{}];
    }
    return NM_V2_OK;
}

- (void)_endDirectCpuCacheScope:(NMV2DirectRootCpuScope &)scope
                    writeRanges:(const std::vector<NMV2PhysRange> &)writeRanges
               writeExtraTokens:(const std::vector<NmV2ResourceInfo> &)writeExtraTokens {
    // #510 P5-4: Re-scan live direct/host aliases strictly BEFORE releasing `scope.holdId` so any
    // newly published `NMV2IoSurfaceRoot` or `bytesNoCopy` buffer created while this CPU write was
    // in progress ALSO receives `mark_cpu_written` before any GPU submit on it can proceed!
    NMV2DirectTokenLeases freshWriteLeases{};
    if (_dev && (!writeRanges.empty() || !writeExtraTokens.empty())) {
        if (!writeRanges.empty()) {
            freshWriteLeases = [self _acquireLiveDirectLeasesOverlappingRanges:writeRanges];
        }
        std::vector<std::pair<uint64_t, uint64_t>> seen;
        auto doMark = [&](const NmV2ResourceInfo &tok) {
            if (tok.token_id == 0) return;
            for (const auto &p : seen) {
                if (p.first == tok.token_id && p.second == tok.token_generation) return;
            }
            seen.push_back({tok.token_id, tok.token_generation});
            (void)nm_v2_resource_mark_cpu_written(
                _dev, tok.token_id, tok.token_generation, tok.token_kind, tok.token_flags);
        };
        auto markLeases = [&](const NMV2DirectTokenLeases &ls) {
            for (NMV2IoSurfaceRoot *dr in ls.ioSurfaceRoots) {
                if (!dr || dr->_res.token_id == 0) continue;
                NMV2PhysRange drRange{};
                drRange.iosurfaceId = dr->_iosurfaceId;
                drRange.fallbackSurfPtr = (dr->_iosurfaceId == 0u && dr->_iosurface) ? (uint64_t)(uintptr_t)dr->_iosurface : 0ULL;
                drRange.cpuBaseAddr = dr->_pageAlignedBase;
                drRange.relOffset = 0ULL;
                drRange.byteExtent = dr->_totalPinBytes;
                drRange.vmObjectId = dr->_vmObjectId;
                drRange.vmObjectOffset = dr->_vmObjectOffset;
                for (const NMV2PhysRange &wr : writeRanges) {
                    if (nm_v2_phys_ranges_may_overlap(wr, drRange)) {
                        doMark(dr->_res);
                        break;
                    }
                }
            }
            for (size_t i = 0; i < ls.hostImportTokens.size(); ++i) {
                const NmV2ResourceInfo &tok = ls.hostImportTokens[i];
                if (tok.token_id == 0) continue;
                const NMV2PhysRange &hr = ls.hostImportRanges[i];
                for (const NMV2PhysRange &wr : writeRanges) {
                    if (nm_v2_phys_ranges_may_overlap(wr, hr)) {
                        doMark(tok);
                        break;
                    }
                }
            }
        };
        for (const NmV2ResourceInfo &tok : writeExtraTokens) {
            doMark(tok);
        }
        if (!writeRanges.empty()) {
            markLeases(scope.leases);
            markLeases(freshWriteLeases);
        }
    }

    if (scope.holdId != 0ULL && _shadowCond) {
        [_shadowCond lock];
        for (size_t i = 0; i < _activeCpuPrepHolds.size(); ++i) {
            if (_activeCpuPrepHolds[i].holdId == scope.holdId) {
                _activeCpuPrepHolds.erase(_activeCpuPrepHolds.begin() + (ptrdiff_t)i);
                break;
            }
        }
        [_shadowCond broadcast];
        [_shadowCond unlock];
        scope.holdId = 0ULL;
    }
    [self _releaseLiveDirectLeases:freshWriteLeases];
    [self _releaseLiveDirectLeases:scope.leases];
}

- (NSArray<NMV2IoSurfaceShadowRoot *> *)_registerCommittedShadowWritesForExplicitRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)explicitRoots
                                                                          writeRanges:(const std::vector<NMV2PhysRange> &)writeRanges
                                                            outCommittedDirectWriteId:(uint64_t *)outCommittedDirectWriteId {
    if (outCommittedDirectWriteId) *outCommittedDirectWriteId = 0ULL;
    if (!_shadowCond || (explicitRoots.count == 0 && writeRanges.empty())) return nil;
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *registered = nil;
    auto addUnique = [&](NMV2IoSurfaceShadowRoot *r) {
        if (!r || r->_faulted || r->_state == NMV2IoSurfaceShadowRootStateDestroying) return;
        if (!registered) registered = [[NSMutableArray alloc] init];
        if ([registered indexOfObjectIdenticalTo:r] == NSNotFound) {
            r->_pendingCommittedWriteCount += 1u;
            [registered addObject:r];
        }
    };
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in explicitRoots) {
        addUnique(r);
    }
    if (!writeRanges.empty()) {
        // #510 P1 #6: Record committed direct write ranges globally so even a shadow root
        // imported AFTER this CB committed still sees `isComplete == NO` and waits in `waitUntilComplete`!
        const uint64_t cwId = ++_nextCommittedDirectWriteId;
        _committedDirectWrites.push_back(NMV2CommittedDirectWrite{cwId, writeRanges});
        if (outCommittedDirectWriteId) *outCommittedDirectWriteId = cwId;
        for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
            if (!r || r->_faulted || r->_state != NMV2IoSurfaceShadowRootStateActive) continue;
            for (const NMV2PhysRange &wr : writeRanges) {
                if (nm_v2_phys_ranges_may_overlap(r->_physRange, wr)) {
                    addUnique(r);
                    break;
                }
            }
        }
    }
    [_shadowCond unlock];
    return registered;
}

- (void)_finishCommittedShadowWrites:(NSArray<NMV2IoSurfaceShadowRoot *> *)roots
              committedDirectWriteId:(uint64_t)committedDirectWriteId {
    if (!_shadowCond || (roots.count == 0 && committedDirectWriteId == 0ULL)) return;
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2IoSurfaceShadowRoot *> *toReap = nil;
    [_shadowCond lock];
    if (committedDirectWriteId != 0ULL) {
        for (size_t i = 0; i < _committedDirectWrites.size(); ++i) {
            if (_committedDirectWrites[i].commitWriteId == committedDirectWriteId) {
                _committedDirectWrites.erase(_committedDirectWrites.begin() + (ptrdiff_t)i);
                break;
            }
        }
    }
    for (NMV2IoSurfaceShadowRoot *r in roots) {
        if (!r) continue;
        if (r->_pendingCommittedWriteCount > 0u) {
            r->_pendingCommittedWriteCount -= 1u;
        }
        if (!r->_faulted && r->_refCount == 0u && !r->_reserved &&
            !r->_pendingWriteback && r->_pendingCommittedWriteCount == 0u &&
            r->_state != NMV2IoSurfaceShadowRootStateDestroying) {
            r->_state = NMV2IoSurfaceShadowRootStateDestroying;
            [_liveShadowRoots removeObjectIdenticalTo:r];
            if (!toReap) toReap = [[NSMutableArray alloc] init];
            [toReap addObject:r];
        }
    }
    { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
    [_shadowCond broadcast];
    [_shadowCond unlock];
    toReap = nil;
}

- (NMV2IoSurfaceShadowRoot *)_acquireShadowRootForDevice:(id<MTLDevice>)device
                                               iosurface:(IOSurfaceRef)iosurface
                                               physRange:(const NMV2PhysRange &)physRange
                                                   plane:(NSUInteger)plane
                                                   slice:(NSUInteger)slice
                                                 origBpr:(size_t)origBpr
                                             planeHeight:(size_t)planeHeight
                                        lastRowCopyBytes:(size_t)lastRowCopyBytes
                                             xr10Planes:(const NMV2XR10Planes &)xr10Planes
                                                   outRc:(int32_t *)outRc {
    if (outRc) *outRc = NM_V2_OK;
    if (!_dev || !iosurface || origBpr == 0 || planeHeight == 0 ||
        lastRowCopyBytes == 0 || lastRowCopyBytes > origBpr ||
        physRange.byteExtent == 0ULL) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }
    if ((uint64_t)origBpr > (UINT32_MAX - 63u)) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }
    const uint64_t shadowBpr64 = ((uint64_t)origBpr + 63ULL) & ~63ULL;
    if (shadowBpr64 == 0ULL || shadowBpr64 > UINT32_MAX ||
        (uint64_t)planeHeight > (UINT64_MAX - 4095ULL) / shadowBpr64) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }
    const uint32_t shadowBpr = (uint32_t)shadowBpr64;
    const uint64_t shadowViewBytes = shadowBpr64 * (uint64_t)planeHeight;
    const uint64_t shadowAllocBytes = (shadowViewBytes + 4095ULL) & ~4095ULL;
    const uint64_t maxBo = _devInfo.max_bo_bytes ? _devInfo.max_bo_bytes : (512ULL * 1024ULL * 1024ULL);
    if (shadowAllocBytes == 0ULL || shadowAllocBytes > maxBo) {
        if (outRc) *outRc = NM_V2_ERR_INVALID_ARG;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }

    NMV2IoSurfaceShadowRoot *placeholder = nil;
    [_shadowCond lock];
    for (;;) {
        if (_shadowClosing || [self _hasFaultedDirectRangeOverlappingLocked:physRange]) {
            [_shadowCond unlock];
            if (outRc) *outRc = NM_V2_ERR_FAULT;
            _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            return nil;
        }
        BOOL waitCreating = NO;
        BOOL geometryConflict = NO;
        NMV2IoSurfaceShadowRoot *matched = nil;
        for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
            if (!r || r->_faulted || r->_state == NMV2IoSurfaceShadowRootStateDestroying) continue;
            if (!nm_v2_phys_ranges_overlap(r->_physRange, physRange)) continue;
            if (r->_state == NMV2IoSurfaceShadowRootStateCreating) {
                waitCreating = YES;
                break;
            }
            const BOOL sameSurface =
                (physRange.iosurfaceId != 0u && r->_physRange.iosurfaceId == physRange.iosurfaceId) ||
                (physRange.iosurfaceId == 0u && r->_physRange.iosurfaceId == 0u &&
                 physRange.fallbackSurfPtr != 0ULL &&
                 r->_physRange.fallbackSurfPtr == physRange.fallbackSurfPtr);
            if (sameSurface &&
                r->_physRange.relOffset == physRange.relOffset &&
                r->_physRange.byteExtent == physRange.byteExtent &&
                r->_origBpr == origBpr &&
                r->_planeHeight == planeHeight &&
                r->_lastRowCopyBytes == lastRowCopyBytes && r->_xr10Planes == xr10Planes) {
                matched = r;
                break;
            }
            geometryConflict = YES;
            break;
        }
        if (waitCreating) {
            [_shadowCond wait];
            continue;
        }
        if (matched) {
            matched->_refCount += 1u;
            [_shadowCond unlock];
            _diagShadowHitCount.fetch_add(1ULL, std::memory_order_relaxed);
            return matched;
        }
        if (geometryConflict) {
            [_shadowCond unlock];
            if (outRc) *outRc = NM_V2_ERR_UNSUPPORTED;
            _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            return nil;
        }
        placeholder = [[NMV2IoSurfaceShadowRoot alloc] init];
        placeholder->_device = device;
        placeholder->_backendBox = _backendBox;
        CFRetain(iosurface);
        placeholder->_iosurface = iosurface;
        placeholder->_physRange = physRange;
        placeholder->_plane = plane;
        placeholder->_slice = slice;
        placeholder->_origBpr = origBpr;
        placeholder->_xr10Planes = xr10Planes;
        placeholder->_planeHeight = planeHeight;
        placeholder->_lastRowCopyBytes = lastRowCopyBytes;
        placeholder->_shadowBpr = shadowBpr;
        placeholder->_shadowViewBytes = shadowViewBytes;
        placeholder->_shadowAllocBytes = shadowAllocBytes;
        placeholder->_state = NMV2IoSurfaceShadowRootStateCreating;
        placeholder->_refCount = 0u;
        placeholder->_boGeneration = _nextShadowBoGen++;
        [_liveShadowRoots addObject:placeholder];
        { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
        [_shadowCond unlock];
        break;
    }

    // Allocate owned RW shadow GPU BO strictly OUTSIDE `_shadowCond`.
    NmV2ResourceInfo boInfo{};
    uint32_t actualAccess = 3u;
    const int32_t arc = nm_v2_resource_alloc_ex(
        _dev, NM_RES_BUFFER, shadowAllocBytes, 4096, NM_FMT_NONE, NM_LAYOUT_LINEAR,
        (uint32_t)std::min<uint64_t>(shadowAllocBytes, UINT32_MAX), 1u,
        shadowBpr, 0ULL, 3u, &actualAccess, &boInfo);
    if (arc != NM_V2_OK || boInfo.token_id == 0 || boInfo.gpu_va == 0ULL || !boInfo.cpu_ptr) {
        if (boInfo.token_id != 0) {
            nm_v2_resource_destroy(_dev, boInfo.token_id, boInfo.token_generation,
                                   boInfo.token_kind, boInfo.token_flags);
        }
        IOSurfaceRef surfToRelease = nullptr;
        [_shadowCond lock];
        surfToRelease = placeholder->_iosurface;
        placeholder->_iosurface = nullptr;
        placeholder->_state = NMV2IoSurfaceShadowRootStateDestroying;
        [_liveShadowRoots removeObjectIdenticalTo:placeholder];
        { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
        [_shadowCond broadcast];
        [_shadowCond unlock];
        if (surfToRelease) CFRelease(surfToRelease);
        if (outRc) *outRc = (arc != NM_V2_OK) ? arc : NM_V2_ERR_BACKEND;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }

    // Zero-fill entire shadow BO so padding bytes `[rowCopyBytes, shadowBpr)` never expose stale RAM.
    memset(boInfo.cpu_ptr, 0, (size_t)shadowAllocBytes);

    BOOL closingOrFaultRace = NO;
    [_shadowCond lock];
    if (_shadowClosing || [self _hasFaultedDirectRangeOverlappingLocked:physRange]) {
        closingOrFaultRace = YES;
        placeholder->_state = NMV2IoSurfaceShadowRootStateDestroying;
        [_liveShadowRoots removeObjectIdenticalTo:placeholder];
        { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
    } else {
        placeholder->_res = boInfo;
        placeholder->_refCount = 1u;
        placeholder->_state = NMV2IoSurfaceShadowRootStateActive;
        placeholder->_shadowHasValidData = NO;
    }
    [_shadowCond broadcast];
    [_shadowCond unlock];

    if (closingOrFaultRace) {
        uint32_t ds = NM_V2_DESTROY_FREED;
        (void)nm_v2_resource_destroy_ex(_dev, boInfo.token_id, boInfo.token_generation,
                                        boInfo.token_kind, boInfo.token_flags, &ds);
        IOSurfaceRef s = placeholder->_iosurface;
        placeholder->_iosurface = nullptr;
        if (s) {
            if (ds == NM_V2_DESTROY_FREED || !_backendBox) CFRelease(s);
            else [_backendBox _deferIoSurfaceReleaseUntilDeviceClose:s];
        }
        if (outRc) *outRc = NM_V2_ERR_FAULT;
        _diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }

    _diagShadowAllocCount.fetch_add(1ULL, std::memory_order_relaxed);
    _diagShadowAllocBytes.fetch_add(shadowAllocBytes, std::memory_order_relaxed);
    return placeholder;
}

- (void)_releaseShadowRoot:(NMV2IoSurfaceShadowRoot *)root {
    if (!root || !_shadowCond) return;
    __attribute__((objc_precise_lifetime)) NMV2IoSurfaceShadowRoot *toDestroy = nil;
    [_shadowCond lock];
    if (root->_refCount > 0u) {
        root->_refCount -= 1u;
    }
    if (root->_refCount == 0u && !root->_reserved && !root->_pendingWriteback &&
        root->_pendingCommittedWriteCount == 0u && !root->_faulted &&
        root->_state != NMV2IoSurfaceShadowRootStateDestroying) {
        root->_state = NMV2IoSurfaceShadowRootStateDestroying;
        [_liveShadowRoots removeObjectIdenticalTo:root];
        { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
        toDestroy = root;
        [_shadowCond broadcast];
    }
    [_shadowCond unlock];
    // ARC drops `toDestroy` strictly outside `_shadowCond`.
    toDestroy = nil;
}

- (NSArray<NMV2IoSurfaceShadowRoot *> *)_findLiveShadowRootsOverlappingRange:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL || _liveShadowRootCount.load(std::memory_order_acquire) == 0u || !_shadowCond) {
        return nil;
    }
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *found = nil;
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
        if (!r || r->_faulted || r->_state != NMV2IoSurfaceShadowRootStateActive) continue;
        if (nm_v2_phys_ranges_may_overlap(r->_physRange, range)) {
            if (!found) found = [[NSMutableArray alloc] init];
            [found addObject:r];
        }
    }
    [_shadowCond unlock];
    return found;
}

- (void)_invalidateShadowRootsOverlappingRange:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL || _liveShadowRootCount.load(std::memory_order_acquire) == 0u || !_shadowCond) {
        return;
    }
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
        if (!r || r->_faulted) continue;
        if (nm_v2_phys_ranges_may_overlap(r->_physRange, range)) {
            r->_shadowHasValidData = NO;
        }
    }
    [_shadowCond unlock];
}

- (BOOL)_hasPendingShadowWritebackOverlappingRange:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL || !_shadowCond) {
        return NO;
    }
    BOOL pending = NO;
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
        if (!r || r->_faulted) continue;
        if ((r->_pendingWriteback || r->_pendingCommittedWriteCount > 0u) &&
            nm_v2_phys_ranges_may_overlap(r->_physRange, range)) {
            pending = YES;
            break;
        }
    }
    if (!pending &&
        ([self _hasCommittedDirectWriteOverlappingLocked:range] ||
         [self _hasInFlightDirectAccessOverlappingLocked:range writesOnly:YES skipLeaseId:0ULL])) {
        pending = YES;
    }
    [_shadowCond unlock];
    return pending;
}

- (void)_waitForShadowRootWriteback:(NMV2IoSurfaceShadowRoot *)root {
    if (!root || !_shadowCond) return;
    [_shadowCond lock];
    while (!root->_faulted && !_shadowClosing &&
           (root->_pendingWriteback || root->_pendingCommittedWriteCount > 0u ||
            [self _hasCommittedDirectWriteOverlappingLocked:root->_physRange] ||
            [self _hasInFlightDirectAccessOverlappingLocked:root->_physRange writesOnly:YES skipLeaseId:0ULL])) {
        [_shadowCond wait];
    }
    [_shadowCond unlock];
}

- (void)_waitForPendingShadowWritebacksOverlappingRange:(const NMV2PhysRange &)range {
    if (range.byteExtent == 0ULL || !_shadowCond) {
        return;
    }
    [_shadowCond lock];
    for (;;) {
        if (_shadowClosing) break;
        BOOL anyPending = NO;
        for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
            if (r && !r->_faulted &&
                (r->_pendingWriteback || r->_pendingCommittedWriteCount > 0u) &&
                nm_v2_phys_ranges_may_overlap(r->_physRange, range)) {
                anyPending = YES;
                break;
            }
        }
        if (!anyPending &&
            ([self _hasCommittedDirectWriteOverlappingLocked:range] ||
             [self _hasInFlightDirectAccessOverlappingLocked:range writesOnly:YES skipLeaseId:0ULL])) {
            anyPending = YES;
        }
        if (!anyPending) break;
        [_shadowCond wait];
    }
    [_shadowCond unlock];
}

- (void)_waitForAllPendingShadowWritebacks {
    if (_liveShadowRootCount.load(std::memory_order_acquire) == 0u || !_shadowCond) return;
    [_shadowCond lock];
    for (;;) {
        if (_shadowClosing) break;
        BOOL anyPending = NO;
        for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
            if (r && !r->_faulted && (r->_pendingWriteback || r->_pendingCommittedWriteCount > 0u)) {
                anyPending = YES;
                break;
            }
        }
        if (!anyPending) break;
        [_shadowCond wait];
    }
    [_shadowCond unlock];
}

- (void)_markShadowRootsFaulted:(NSArray<NMV2IoSurfaceShadowRoot *> *)roots {
    if (!roots || roots.count == 0 || !_shadowCond) return;
    [_shadowCond lock];
    for (NMV2IoSurfaceShadowRoot *r in roots) {
        if (!r) continue;
        r->_faulted = YES;
        r->_state = NMV2IoSurfaceShadowRootStateFaulted;
        r->_shadowHasValidData = NO;
        r->_pendingWriteback = NO;
        r->_reserved = NO;
        [_liveShadowRoots removeObjectIdenticalTo:r];
    }
    { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
    [_shadowCond broadcast];
    [_shadowCond unlock];

    // Quarantine unretired shadow roots until backend close so live GPU DMA can never UAF!
    NMV2_LOCK(self) {
        [_timedOutRetained addObjectsFromArray:roots];
    }
}

- (BOOL)_acquireSingleShadowReservation:(NMV2IoSurfaceShadowRoot *)root outFaulted:(BOOL *)outFaulted {
    if (outFaulted) *outFaulted = NO;
    if (!root || !_shadowCond) return NO;
    [_shadowCond lock];
    for (;;) {
        if (root->_faulted || root->_state != NMV2IoSurfaceShadowRootStateActive ||
            _shadowClosing || [self _hasFaultedDirectRangeOverlappingLocked:root->_physRange]) {
            [_shadowCond unlock];
            if (outFaulted) *outFaulted = YES;
            return NO;
        }
        if (!root->_reserved && !root->_pendingWriteback &&
            ![self _hasInFlightDirectAccessOverlappingLocked:root->_physRange writesOnly:NO skipLeaseId:0ULL]) {
            root->_reserved = YES;
            [_shadowCond unlock];
            return YES;
        }
        [_shadowCond wait];
    }
}

- (void)_releaseSingleShadowReservation:(NMV2IoSurfaceShadowRoot *)root {
    if (!root || !_shadowCond) return;
    __attribute__((objc_precise_lifetime)) NMV2IoSurfaceShadowRoot *toDestroy = nil;
    [_shadowCond lock];
    root->_reserved = NO;
    if (!root->_faulted && root->_refCount == 0u && !root->_pendingWriteback &&
        root->_pendingCommittedWriteCount == 0u &&
        root->_state != NMV2IoSurfaceShadowRootStateDestroying) {
        root->_state = NMV2IoSurfaceShadowRootStateDestroying;
        [_liveShadowRoots removeObjectIdenticalTo:root];
        { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
        toDestroy = root;
    }
    [_shadowCond broadcast];
    [_shadowCond unlock];
    toDestroy = nil;
}

- (BOOL)_acquireShadowReservationsForEntries:(NSArray<NMV2ShadowSyncEntry *> *)entries
                              directAccesses:(const std::vector<NMV2DirectAccessRecord> &)directAccesses
                            outMergedEntries:(NSArray<NMV2ShadowSyncEntry *> *__autoreleasing *)outMergedEntries
                            outDirectLeaseId:(uint64_t *)outDirectLeaseId
                                  outFaulted:(BOOL *)outFaulted {
    if (outMergedEntries) *outMergedEntries = nil;
    if (outDirectLeaseId) *outDirectLeaseId = 0ULL;
    if (outFaulted) *outFaulted = NO;
    if ((!entries || entries.count == 0) && directAccesses.empty()) return YES;
    if (!_shadowCond) return NO;

    [_shadowCond lock];
    for (;;) {
        if (_shadowClosing) {
            [_shadowCond unlock];
            if (outFaulted) *outFaulted = YES;
            return NO;
        }
        // Validate explicit shadow entries against fault / destruction / quarantined direct ranges.
        for (NMV2ShadowSyncEntry *e in entries) {
            NMV2IoSurfaceShadowRoot *r = e ? e->_root : nil;
            if (!r) continue;
            if (r->_faulted || r->_state != NMV2IoSurfaceShadowRootStateActive ||
                [self _hasFaultedDirectRangeOverlappingLocked:r->_physRange]) {
                [_shadowCond unlock];
                if (outFaulted) *outFaulted = YES;
                return NO;
            }
        }
        // #510 P1 #12: Always reject ANY direct access overlapping a quarantined faulted direct
        // physical range — even when no Active shadow root currently exists on that range!
        for (const NMV2DirectAccessRecord &d : directAccesses) {
            if ([self _hasFaultedDirectRangeOverlappingLocked:d.range]) {
                [_shadowCond unlock];
                if (outFaulted) *outFaulted = YES;
                return NO;
            }
        }
        // #510 P1 #4/#5: Dynamically resolve direct accesses against the CURRENT `_liveShadowRoots`
        // table under `_shadowCond`, waiting for any overlapping root in `Creating` state.
        BOOL waitCreating = NO;
        if (!directAccesses.empty() && _liveShadowRoots.count > 0) {
            for (const NMV2DirectAccessRecord &d : directAccesses) {
                for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
                    if (!r || r->_state != NMV2IoSurfaceShadowRootStateCreating) continue;
                    if (nm_v2_phys_ranges_may_overlap(r->_physRange, d.range)) {
                        waitCreating = YES;
                        break;
                    }
                }
                if (waitCreating) break;
            }
        }
        if (waitCreating) {
            [_shadowCond wait];
            continue;
        }

        NSMutableArray<NMV2ShadowSyncEntry *> *merged = nil;
        auto findOrAddEntry = [&](NMV2IoSurfaceShadowRoot *r, uint32_t flags) -> NMV2ShadowSyncEntry * {
            if (!merged) merged = [[NSMutableArray alloc] init];
            for (NMV2ShadowSyncEntry *ex in merged) {
                if (ex->_root == r) {
                    ex->_accessFlags |= flags;
                    return ex;
                }
            }
            NMV2ShadowSyncEntry *ne = [[NMV2ShadowSyncEntry alloc] init];
            ne->_root = r;
            ne->_accessFlags = flags;
            [merged addObject:ne];
            return ne;
        };

        for (NMV2ShadowSyncEntry *e in entries) {
            if (!e || !e->_root) continue;
            NMV2ShadowSyncEntry *me = findOrAddEntry(e->_root, e->_accessFlags);
            for (const NmV2ResourceInfo &tok : e->_directTokens) {
                if (tok.token_id == 0) continue;
                BOOL dup = NO;
                for (const NmV2ResourceInfo &et : me->_directTokens) {
                    if (et.token_id == tok.token_id && et.token_generation == tok.token_generation) {
                        dup = YES;
                        break;
                    }
                }
                if (!dup) me->_directTokens.push_back(tok);
            }
        }

        BOOL dynamicFault = NO;
        if (!directAccesses.empty() && _liveShadowRoots.count > 0) {
            for (const NMV2DirectAccessRecord &d : directAccesses) {
                const uint32_t dFlag = d.isWrite ? kNMV2ShadowAccessDirectWrite : kNMV2ShadowAccessDirectRead;
                for (NMV2IoSurfaceShadowRoot *r in _liveShadowRoots) {
                    if (!r || r->_faulted || r->_state != NMV2IoSurfaceShadowRootStateActive) continue;
                    if (!nm_v2_phys_ranges_may_overlap(r->_physRange, d.range)) continue;
                    if ([self _hasFaultedDirectRangeOverlappingLocked:r->_physRange]) {
                        dynamicFault = YES;
                        break;
                    }
                    NMV2ShadowSyncEntry *me = findOrAddEntry(r, dFlag);
                    if (d.token.token_id != 0) {
                        BOOL dup = NO;
                        for (const NmV2ResourceInfo &et : me->_directTokens) {
                            if (et.token_id == d.token.token_id && et.token_generation == d.token.token_generation) {
                                dup = YES;
                                break;
                            }
                        }
                        if (!dup) me->_directTokens.push_back(d.token);
                    }
                }
                if (dynamicFault) break;
            }
        }
        if (dynamicFault) {
            [_shadowCond unlock];
            if (outFaulted) *outFaulted = YES;
            return NO;
        }

        if (merged.count > 1) {
            [merged sortUsingComparator:^NSComparisonResult(NMV2ShadowSyncEntry *a, NMV2ShadowSyncEntry *b) {
                if (a->_root->_boGeneration < b->_root->_boGeneration) return NSOrderedAscending;
                if (a->_root->_boGeneration > b->_root->_boGeneration) return NSOrderedDescending;
                return NSOrderedSame;
            }];
        }

        BOOL anyBusy = NO;
        for (NMV2ShadowSyncEntry *e in merged) {
            if (e->_root->_reserved ||
                [self _hasInFlightDirectAccessOverlappingLocked:e->_root->_physRange
                                                     writesOnly:NO
                                               gpuSubmittedOnly:NO
                                                    skipLeaseId:0ULL]) {
                anyBusy = YES;
                break;
            }
        }
        if (anyBusy) {
            [_shadowCond wait];
            continue;
        }

        // Atomically claim ALL reservations and register direct-access lease under the SAME lock!
        for (NMV2ShadowSyncEntry *e in merged) {
            e->_root->_reserved = YES;
            if ((e->_accessFlags & (kNMV2ShadowAccessShadowWrite | kNMV2ShadowAccessDirectWrite)) != 0u) {
                e->_root->_pendingWriteback = YES;
            }
        }
        uint64_t leaseId = 0ULL;
        if (!directAccesses.empty()) {
            NMV2InFlightDirectLease lease{};
            if (!_directLeasePool.empty()) {
                lease = std::move(_directLeasePool.back());
                _directLeasePool.pop_back();
                lease.readRanges.clear();
                lease.writeRanges.clear();
            }
            lease.leaseId = 0ULL;
            lease.gpuSubmitted = NO;
            for (const NMV2DirectAccessRecord &d : directAccesses) {
                if (d.range.byteExtent == 0ULL) continue;
                if (d.isWrite) lease.writeRanges.push_back(d.range);
                else lease.readRanges.push_back(d.range);
            }
            if (!lease.writeRanges.empty() || !lease.readRanges.empty()) {
                leaseId = ++_nextDirectLeaseId;
                lease.leaseId = leaseId;
                _inFlightDirectLeases.push_back(std::move(lease));
            } else if (_directLeasePool.size() < 16u &&
                       lease.readRanges.capacity() <= 256u &&
                       lease.writeRanges.capacity() <= 256u) {
                _directLeasePool.push_back(std::move(lease));
            }
        }
        [_shadowCond unlock];
        if (outMergedEntries) *outMergedEntries = (merged.count > 0 ? merged : nil);
        if (outDirectLeaseId) *outDirectLeaseId = leaseId;
        return YES;
    }
}

- (int32_t)_commitBatchWithLiveSeeds:(NmV2CommandBatch *)batch
                            outFence:(uint64_t *)outFence {
    if (!_dev || !batch) return NM_V2_ERR_BACKEND;
    // iceland NMPERF (0042): the CPU time of a commit, from here to the return of the commit call (import seeds,
    // the plan, the PM4 emit and the kernel submit; not the GPU's work), per process: commits, mean, longest, and
    // how many took 2 ms or more and 8 ms or more. Logged with the nmv2-pass-emit cadence as
    //   nmv2-commit-time on=1 commits=<n> mean_us=<us> max_us=<us> over2ms=<n> over8ms=<n>
    // NATIVE_METAL_DISABLE_COMMIT_TIME=1 (one process) or the boot word nm-commit-time=0 (every process) turn the
    // two clock reads off; the line then says on=0 once with zeros.
    static const bool sCommitTimeOn = nm_v2_nmx_switch_on("NATIVE_METAL_DISABLE_COMMIT_TIME", "nm-commit-time=0");
    static std::atomic<uint64_t> sCommitTimeN{0ULL}, sCommitTimeSumNs{0ULL}, sCommitTimeMaxNs{0ULL};
    static std::atomic<uint64_t> sCommitTimeOver2{0ULL}, sCommitTimeOver8{0ULL};
    const uint64_t commitT0Ns = sCommitTimeOn ? nm_v2_uptime_ns() : 0ULL;
    auto recordCommitTime = [commitT0Ns]() {
        if (!sCommitTimeOn) return;
        const uint64_t t1 = nm_v2_uptime_ns();
        const uint64_t dt = (t1 > commitT0Ns) ? (t1 - commitT0Ns) : 0ULL;
        sCommitTimeN.fetch_add(1ULL, std::memory_order_relaxed);
        sCommitTimeSumNs.fetch_add(dt, std::memory_order_relaxed);
        uint64_t cur = sCommitTimeMaxNs.load(std::memory_order_relaxed);
        while (dt > cur && !sCommitTimeMaxNs.compare_exchange_weak(cur, dt, std::memory_order_relaxed)) {
        }
        if (dt >= 2000000ULL) sCommitTimeOver2.fetch_add(1ULL, std::memory_order_relaxed);
        if (dt >= 8000000ULL) sCommitTimeOver8.fetch_add(1ULL, std::memory_order_relaxed);
    };
    _cpuDirtyEpoch.fetch_add(1ULL, std::memory_order_acq_rel);
    const BOOL cpuTagDisabled = nm_v2_cfg()->disable_cpu_tag ? YES : NO;
    static std::atomic<uint32_t> sPassEmitLogSubmits{0u};
    auto logPassEmitPeriodic = [self]() {
        // iceland FBF (patch 0038): the Adreno 840 framebuffer-fetch drain (the method of lenzhang/
        // UniXNU-xiaomipad8pro's Turnip patch 0007, MIT; see emitter.cpp a840_fb_fetch_drain_mode). Once per process
        // at the 1st, 8th, 64th, 512th, then every 1024th event, an event being a drained draw in mode 2 and a sysmem
        // draw whose pipeline reads its attachments otherwise (so mode 0 says what it leaves undrained):
        //   nmv2-fbfetch-drain mode=<0|1|2> draws=<drained draws> passes=<sysmem reading passes> fetch_draws=<n> spm=<0|1>
        if (nm_chip_is_gen8(self->_devInfo.chip_id) != 0) {
            NmPm4A840FbFetchDrainStats fd{};
            nm_pm4_a8xx_get_a840_fb_fetch_drain(&fd);
            const uint64_t ev = (fd.mode == 2u) ? fd.drained_draws : fd.fetch_draws;
            static std::atomic<uint64_t> sFbdLastEvent{0ULL};
            uint64_t prev = sFbdLastEvent.load(std::memory_order_relaxed);
            if (ev < prev) {
                sFbdLastEvent.store(ev, std::memory_order_relaxed);
            } else if (ev > prev && sFbdLastEvent.compare_exchange_strong(prev, ev, std::memory_order_relaxed)) {
                auto crossed = [prev, ev](uint64_t mark) -> bool { return prev < mark && ev >= mark; };
                if (crossed(1ULL) || crossed(8ULL) || crossed(64ULL) || crossed(512ULL) || (ev >> 10) > (prev >> 10)) {
                    os_log(nm_v2_os_log(), "nmv2-fbfetch-drain mode=%u draws=%llu passes=%llu fetch_draws=%llu spm=%u",
                           fd.mode, (unsigned long long)fd.drained_draws, (unsigned long long)fd.passes,
                           (unsigned long long)fd.fetch_draws, fd.spm_overlap);
                }
            }
        }
        const uint32_t n = sPassEmitLogSubmits.fetch_add(1u, std::memory_order_relaxed) + 1u;
        if (n == 16u || n == 64u || (n & 255u) == 0u) {
            NmPm4PassEmitStats ps{};
            NmPm4FbGuardStats fb{};
            // M3b: the counters live in the emitter instance that served this chip (gen8 -> A8XX).
            const bool statsGen8 = nm_chip_is_gen8(self->_devInfo.chip_id) != 0;
            if (statsGen8) {
                nm_pm4_a8xx_get_pass_emit_stats(&ps);
                nm_pm4_a8xx_get_fb_guard_stats(&fb);
            } else {
                nm_pm4_a740_get_pass_emit_stats(&ps);
                nm_pm4_a740_get_fb_guard_stats(&fb);
            }
            const uint64_t msaaGmem = statsGen8 ? nm_pm4_a8xx_get_msaa_gmem_emitted() : nm_pm4_a740_get_msaa_gmem_emitted();
            const uint64_t a840Small = statsGen8 ? nm_pm4_a8xx_get_a840_small_sysmem() : 0ULL;
            const uint64_t a840Fsync = statsGen8 ? nm_pm4_a8xx_get_a840_fast_sync_barriers() : 0ULL;
            const uint64_t a840Ubwc = statsGen8 ? nm_pm4_a8xx_get_a840_ubwc_passes() : 0ULL;
            const uint64_t a840Comp = statsGen8 ? nm_pm4_a8xx_get_a840_compositor_sysmem() : 0ULL;
            const uint64_t a840Lrz = statsGen8 ? nm_pm4_a8xx_get_a840_lrz_passes() : 0ULL;
            NmPm4A840FbFetchDrainStats a840Fbd{};
            if (statsGen8) nm_pm4_a8xx_get_a840_fb_fetch_drain(&a840Fbd);
            const uint64_t boTrimN = self->_diagBoTrimEvents.load(std::memory_order_relaxed);
            const uint64_t boTrimB = self->_diagBoTrimBytes.load(std::memory_order_relaxed);
            const uint64_t poolRi = self->_diagPoolReinitN.load(std::memory_order_relaxed);
            const uint64_t poolRiB = self->_diagPoolReinitBytes.load(std::memory_order_relaxed);
            const uint64_t poolStale = self->_diagPoolStaleN.load(std::memory_order_relaxed);
            const uint64_t poolH = self->_diagOwnedPoolHits.load(std::memory_order_relaxed);
            const uint64_t poolM = self->_diagOwnedPoolMisses.load(std::memory_order_relaxed);
            const uint64_t stageA = self->_diagStagingBoAllocs.load(std::memory_order_relaxed);
            const uint64_t transH = self->_diagTransientPoolHits.load(std::memory_order_relaxed);
            const uint64_t transM = self->_diagTransientPoolMisses.load(std::memory_order_relaxed);
            const uint64_t slabA = self->_diagSmallBufSlabAllocs.load(std::memory_order_relaxed);
            const uint64_t ncH = self->_diagNoCopyRootHits.load(std::memory_order_relaxed);
            const uint64_t ncM = self->_diagNoCopyRootMisses.load(std::memory_order_relaxed);
            uint64_t iosH = 0ULL, iosAH = 0ULL, iosM = 0ULL, iosE = 0ULL;
            uint64_t rNoExt = 0ULL, rVol = 0ULL, rOvl = 0ULL, rBud = 0ULL;
            if (self->_ioSurfaceRootCond) {
                [self->_ioSurfaceRootCond lock];
                iosH = self->_diagIoSurfaceIdleHits;
                iosAH = self->_diagIoSurfaceActiveHits;
                iosM = self->_diagIoSurfaceMisses;
                iosE = self->_diagIoSurfaceEvictions;
                rNoExt = self->_diagIoSurfaceRejNoExt;
                rVol = self->_diagIoSurfaceRejVolatile;
                rOvl = self->_diagIoSurfaceRejOverlap;
                rBud = self->_diagIoSurfaceRejBudget;
                [self->_ioSurfaceRootCond unlock];
            }
            os_log(nm_v2_os_log(),
                   "nmv2-pass-emit submits=%u gmem=%llu sysmem=%llu a740_demote=%llu msaa_gmem=%llu "
                   "fb_gmem=%llu fb_sysmem=%llu pool_h=%llu pool_m=%llu stage_a=%llu "
                   "ios_h=%llu ios_ah=%llu ios_m=%llu ios_e=%llu ios_rej=%llu/%llu/%llu/%llu nc_h=%llu nc_m=%llu th=%llu tm=%llu sa=%llu "
                   "a840_small=%llu a840_fsync=%llu a840_ubwc=%llu a840_comp=%llu a840_lrz=%llu bo_trim_n=%llu bo_trim_b=%llu "
                   "pool_ri=%llu pool_ri_b=%llu pool_stale=%llu fbd=%llu",
                   n,
                   (unsigned long long)ps.gmem_emitted,
                   (unsigned long long)ps.sysmem_emitted,
                   (unsigned long long)ps.a740_high_tile_demoted,
                   (unsigned long long)msaaGmem,
                   (unsigned long long)fb.gmem_kept,
                   (unsigned long long)fb.sysmem_demoted,
                   (unsigned long long)poolH,
                   (unsigned long long)poolM,
                   (unsigned long long)stageA,
                   (unsigned long long)iosH,
                   (unsigned long long)iosAH,
                   (unsigned long long)iosM,
                   (unsigned long long)iosE,
                   (unsigned long long)rNoExt,
                   (unsigned long long)rVol,
                   (unsigned long long)rOvl,
                   (unsigned long long)rBud,
                   (unsigned long long)ncH,
                   (unsigned long long)ncM,
                   (unsigned long long)transH,
                   (unsigned long long)transM,
                   (unsigned long long)slabA,
                   (unsigned long long)a840Small,
                   (unsigned long long)a840Fsync,
                   (unsigned long long)a840Ubwc,
                   (unsigned long long)a840Comp,
                   (unsigned long long)a840Lrz,
                   (unsigned long long)boTrimN,
                   (unsigned long long)boTrimB,
                   (unsigned long long)poolRi,
                   (unsigned long long)poolRiB,
                   (unsigned long long)poolStale,
                   (unsigned long long)a840Fbd.drained_draws);
            // iceland NMPERF (0041): the Adreno 840 sysmem-first rule (emitter.cpp a840_sysmem_first_mode), on its
            // own line at the nmv2-pass-emit cadence so the rules anchored at that line's end stay valid:
            //   nmv2-sysmem-first mode=<0|1|2> passes=<taken by the rule> scissor_gmem=<scissored, kept GMEM>
            //                     gmem=<all GMEM passes> sysmem=<all sysmem passes> submits=<n>
            if (statsGen8) {
                NmPm4A840SysmemFirstStats sf{};
                nm_pm4_a8xx_get_a840_sysmem_first(&sf);
                os_log(nm_v2_os_log(), "nmv2-sysmem-first mode=%u passes=%llu scissor_gmem=%llu gmem=%llu sysmem=%llu submits=%u",
                       sf.mode, (unsigned long long)sf.passes, (unsigned long long)sf.scissor_gmem,
                       (unsigned long long)ps.gmem_emitted, (unsigned long long)ps.sysmem_emitted, n);
            }
            // iceland NMPERF (0042): the commit CPU time (see recordCommitTime above).
            const uint64_t ctN = sCommitTimeN.load(std::memory_order_relaxed);
            os_log(nm_v2_os_log(), "nmv2-commit-time on=%u commits=%llu mean_us=%llu max_us=%llu over2ms=%llu over8ms=%llu",
                   sCommitTimeOn ? 1u : 0u, (unsigned long long)ctN,
                   (unsigned long long)(ctN ? (sCommitTimeSumNs.load(std::memory_order_relaxed) / ctN / 1000ULL) : 0ULL),
                   (unsigned long long)(sCommitTimeMaxNs.load(std::memory_order_relaxed) / 1000ULL),
                   (unsigned long long)sCommitTimeOver2.load(std::memory_order_relaxed),
                   (unsigned long long)sCommitTimeOver8.load(std::memory_order_relaxed));
            // iceland A740ALIGN (0043): mid-CB event signals routed through the completion executor.
            os_log(nm_v2_os_log(), "nmv2-signal-fifo on=%u routed=%llu direct=%llu rt=%u",
                   nm_v2_signal_fifo_enabled() ? 1u : 0u,
                   (unsigned long long)g_nmv2SignalFifoRouted.load(std::memory_order_relaxed),
                   (unsigned long long)g_nmv2SignalFifoDirect.load(std::memory_order_relaxed),
                   g_nmv2SignalFifoRt.load(std::memory_order_relaxed));
            // iceland I76S (0045): whether this process's render passes are asked for in sysmem (A840 only).
            if (self->_devInfo.chip_id == NM_ADRENO840_CHIP_ID) {
                os_log(nm_v2_os_log(), "nmv2-force-sysmem on=%u (A840 WindowServer default; off: nm-force-sysmem=0)",
                       nm_v2_force_sysmem() ? 1u : 0u);
                // iceland I76S (0046): FastSync barriers on the A840 (ib_writer.cpp a840_fast_sync_enabled).
                os_log(nm_v2_os_log(), "nmv2-fast-sync on=%d barriers=%llu (A840; off: nm-fast-sync=0)",
                       nm_pm4_a8xx_a840_fast_sync_enabled(), (unsigned long long)a840Fsync);
            }
        }
    };
    if (!_ioSurfaceRootCond || !_liveIoSurfaceRoots || cpuTagDisabled) {
        const int32_t crc = nm_v2_batch_commit(_dev, batch, outFence);
        if (crc == NM_V2_OK) {
            recordCommitTime();
            logPassEmitPeriodic();
            const uint64_t nowNs = nm_v2_uptime_ns();
            const uint64_t deadlineNs = (nowNs <= UINT64_MAX - 3000ULL * 1000ULL * 1000ULL)
                ? (nowNs + 3000ULL * 1000ULL * 1000ULL) : UINT64_MAX;
            [self _scheduleIoSurfaceSweepForDeadlineNs:deadlineNs];
        }
        return crc;
    }
    NmV2ImportSeed stackSeeds[128];
    uint32_t stackCount = 0u;
    std::vector<NmV2ImportSeed> heapSeeds;
    [_ioSurfaceRootCond lock];
    for (NMV2IoSurfaceRoot *r in _liveIoSurfaceRoots) {
        if (!r || r->_isNoCopyReservation || !r->_iosurface || r->_res.token_id == 0ULL) continue;
        if (r->_state != NMV2IoSurfaceRootStateActive && r->_state != NMV2IoSurfaceRootStateIdle) {
            continue;
        }
        if (r->_cpuMappedDirectly.load(std::memory_order_acquire)) {
            continue;
        }
        NmV2ImportSeed entry{};
        entry.token_id = r->_res.token_id;
        entry.seed = IOSurfaceGetSeed(r->_iosurface);
        entry.reserved = 0u;
        if (heapSeeds.empty() && stackCount < 128u) {
            stackSeeds[stackCount++] = entry;
        } else {
            if (heapSeeds.empty()) {
                heapSeeds.reserve((size_t)stackCount + 16u);
                heapSeeds.insert(heapSeeds.end(), stackSeeds, stackSeeds + stackCount);
            }
            heapSeeds.push_back(entry);
        }
    }
    const bool sDisableManagedNoCopyTag = nm_v2_cfg()->disable_managed_nocopy_cpu_tag;
    if (!sDisableManagedNoCopyTag && _liveNoCopyRoots) {
        for (NMV2NoCopyImportRoot *nc in _liveNoCopyRoots) {
            if (!nc || !nc->_allViewsManaged || nc->_retiringForDealloc ||
                nc->_state != NMV2NoCopyRootStateActive || nc->_res.token_id == 0ULL) {
                continue;
            }
            NmV2ImportSeed entry{};
            entry.token_id = nc->_res.token_id;
            entry.seed = 1u;
            entry.reserved = 1u; /* NM_V2_IMPORT_SEED_FLAG_MANAGED_NOCOPY */
            if (heapSeeds.empty() && stackCount < 128u) {
                stackSeeds[stackCount++] = entry;
            } else {
                if (heapSeeds.empty()) {
                    heapSeeds.reserve((size_t)stackCount + 16u);
                    heapSeeds.insert(heapSeeds.end(), stackSeeds, stackSeeds + stackCount);
                }
                heapSeeds.push_back(entry);
            }
        }
    }
    [_ioSurfaceRootCond unlock];
    const NmV2ImportSeed *ptr = !heapSeeds.empty() ? heapSeeds.data() : (stackCount > 0u ? stackSeeds : nullptr);
    const uint32_t count = !heapSeeds.empty() ? (uint32_t)heapSeeds.size() : stackCount;
    const int32_t crc = nm_v2_batch_commit_with_seeds(_dev, batch, ptr, count, outFence);
    if (crc == NM_V2_OK) {
        recordCommitTime();
        logPassEmitPeriodic();
        const uint64_t nowNs = nm_v2_uptime_ns();
        const uint64_t deadlineNs = (nowNs <= UINT64_MAX - 3000ULL * 1000ULL * 1000ULL)
            ? (nowNs + 3000ULL * 1000ULL * 1000ULL) : UINT64_MAX;
        [self _scheduleIoSurfaceSweepForDeadlineNs:deadlineNs];
    }
    return crc;
}

- (void)_maybeTrimOnKernelPressure {
    if (!_dev) return;
    if ((_pressureCheckCounter.fetch_add(1ULL, std::memory_order_relaxed) & 127ULL) != 127ULL) {
        return;
    }
    uint32_t underPressure = 0u;
    if (nm_v2_device_trim_on_pressure(_dev, &underPressure) == NM_V2_OK && underPressure != 0u) {
        [self _purgeTransientBoPool];
        [self _purgeSmallBufferSlabsForFault:NO];
        [self _purgeOwnedBoPoolForFault:NO];
        if (_ioSurfaceMaintQueue) {
            __weak NMV2DeviceState *weakSelf = self;
            dispatch_async(_ioSurfaceMaintQueue, ^{
                NMV2DeviceState *strongSelf = weakSelf;
                if (strongSelf) {
                    [strongSelf _purgeIdleIoSurfaceRootsForFault:NO bumpEpoch:NO preserveLivePublishers:YES];
                }
            });
        }
    }
}

// #510 P1 #8 / F5 / P5-2 / P5-5 (strict lock order: `_directCommitLock` -> `_shadowCond`):
// Atomically verifies `_shadowClosing` + `_faultedDirectRanges` (BOTH read & write ranges),
// waits for conflicting `_activeCpuPrepHolds` (write vs any CPU hold; read vs CPU write hold!)
// strictly WITHOUT holding `_directCommitLock`, marks `gpuSubmitted = YES`, and executes
// `nm_v2_batch_commit_with_seeds` while holding `_directCommitLock` so no concurrent `!fenceRetired`
// timeout can quarantine an overlapping range in the window before kernel submit!
- (int32_t)_commitBatchWithDirectLease:(uint64_t)leaseId
                                 batch:(NmV2CommandBatch *)batch
                              outFence:(uint64_t *)outFence
                            outFaulted:(BOOL *)outFaulted {
    if (outFence) *outFence = 0ULL;
    if (outFaulted) *outFaulted = NO;
    if (!_dev || !batch) return NM_V2_ERR_BACKEND;
    if (leaseId == 0ULL || !_shadowCond || !_directCommitLock) {
        if (_directCommitLock) [_directCommitLock lock];
        const int32_t crc = [self _commitBatchWithLiveSeeds:batch outFence:outFence];
        if (_directCommitLock) [_directCommitLock unlock];
        [self _maybeTrimOnKernelPressure];
        return crc;
    }
    for (;;) {
        [_directCommitLock lock];
        [_shadowCond lock];
        if (_shadowClosing) {
            [_shadowCond unlock];
            [_directCommitLock unlock];
            if (outFaulted) *outFaulted = YES;
            return NM_V2_ERR_FAULT;
        }
        NMV2InFlightDirectLease *mine = nullptr;
        for (NMV2InFlightDirectLease &entry : _inFlightDirectLeases) {
            if (entry.leaseId == leaseId) {
                mine = &entry;
                break;
            }
        }
        if (mine) {
            BOOL faulted = NO;
            for (const NMV2PhysRange &wr : mine->writeRanges) {
                if ([self _hasFaultedDirectRangeOverlappingLocked:wr]) {
                    faulted = YES;
                    break;
                }
            }
            if (!faulted) {
                for (const NMV2PhysRange &rr : mine->readRanges) {
                    if ([self _hasFaultedDirectRangeOverlappingLocked:rr]) {
                        faulted = YES;
                        break;
                    }
                }
            }
            if (faulted) {
                [_shadowCond unlock];
                [_directCommitLock unlock];
                if (outFaulted) *outFaulted = YES;
                return NM_V2_ERR_FAULT;
            }
            BOOL blocked = NO;
            if (!_activeCpuPrepHolds.empty()) {
                for (const NMV2PhysRange &wr : mine->writeRanges) {
                    if ([self _hasActiveCpuPrepHoldOverlappingLocked:wr writesOnly:NO]) {
                        blocked = YES;
                        break;
                    }
                }
                if (!blocked) {
                    for (const NMV2PhysRange &rr : mine->readRanges) {
                        if ([self _hasActiveCpuPrepHoldOverlappingLocked:rr writesOnly:YES]) {
                            blocked = YES;
                            break;
                        }
                    }
                }
            }
            if (blocked) {
                [_shadowCond unlock];
                [_directCommitLock unlock];
                [_shadowCond lock];
                if (!_shadowClosing && !_activeCpuPrepHolds.empty()) {
                    BOOL stillBlocked = NO;
                    for (const NMV2InFlightDirectLease &entry : _inFlightDirectLeases) {
                        if (entry.leaseId != leaseId) continue;
                        for (const NMV2PhysRange &wr : entry.writeRanges) {
                            if ([self _hasActiveCpuPrepHoldOverlappingLocked:wr writesOnly:NO]) {
                                stillBlocked = YES;
                                break;
                            }
                        }
                        if (!stillBlocked) {
                            for (const NMV2PhysRange &rr : entry.readRanges) {
                                if ([self _hasActiveCpuPrepHoldOverlappingLocked:rr writesOnly:YES]) {
                                    stillBlocked = YES;
                                    break;
                                }
                            }
                        }
                        break;
                    }
                    if (stillBlocked) {
                        [_shadowCond wait];
                    }
                }
                [_shadowCond unlock];
                continue;
            }
            mine->gpuSubmitted = YES;
        }
        [_shadowCond unlock];
        const int32_t crc = [self _commitBatchWithLiveSeeds:batch outFence:outFence];
        [_directCommitLock unlock];
        [self _maybeTrimOnKernelPressure];
        return crc;
    }
}

- (void)_endInFlightDirectLease:(uint64_t)leaseId fenceRetired:(BOOL)fenceRetired {
    if (leaseId == 0ULL || !_shadowCond) return;
    // #510 P5-5: Only acquire `_directCommitLock` on the rare `!fenceRetired` hang/fault path so
    // quarantine publication is strictly serialized against `_commitBatchWithDirectLease:`!
    if (!fenceRetired && _directCommitLock) {
        [_directCommitLock lock];
    }
    [_shadowCond lock];
    for (size_t i = 0; i < _inFlightDirectLeases.size(); ++i) {
        if (_inFlightDirectLeases[i].leaseId == leaseId) {
            if (!fenceRetired) {
                if (nm_v2_is_window_server_proc() || _usesGpuAbiV16) {
                    // WindowServer never tears down its MTLDevice and reuses its display scanout
                    // IOSurfaces on every frame; on Sm8750Gpu v0.16.0 (_usesGpuAbiV16), kernel GPU
                    // recovery always executes a full GBIF halt + GMU force-off + ring reset, so no
                    // stale DMA from the killed ring can survive recovery. Skip permanent range
                    // quarantine so apps (WorkBuddy/Electron, WindowServer) recover cleanly on the
                    // next frame instead of getting permanently bricked until restart.
                    nm_v2_oslog_err("direct lease %llu ended without fence retire; skipping permanent range quarantine (ws=%d v16=%d)",
                                    (unsigned long long)leaseId, nm_v2_is_window_server_proc() ? 1 : 0,
                                    _usesGpuAbiV16 ? 1 : 0);
                } else {
                    // #510 P1 #12: Unretired direct GPU access -> permanently quarantine physical
                    // ranges against future shadow imports/uploads/writebacks until device teardown!
                    const BOOL hadRanges = !_inFlightDirectLeases[i].writeRanges.empty() ||
                                           !_inFlightDirectLeases[i].readRanges.empty();
                    for (const NMV2PhysRange &wr : _inFlightDirectLeases[i].writeRanges) {
                        _faultedDirectRanges.push_back(wr);
                    }
                    for (const NMV2PhysRange &rr : _inFlightDirectLeases[i].readRanges) {
                        _faultedDirectRanges.push_back(rr);
                    }
                    if (hadRanges && _backendBox) {
                        os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
                        _backendBox->_hasFaultedDirectRanges.store(true, std::memory_order_release);
                        os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
                    }
                }
            }
            if (fenceRetired && _directLeasePool.size() < 16u &&
                _inFlightDirectLeases[i].readRanges.capacity() <= 256u &&
                _inFlightDirectLeases[i].writeRanges.capacity() <= 256u) {
                NMV2InFlightDirectLease recycled = std::move(_inFlightDirectLeases[i]);
                recycled.leaseId = 0ULL;
                recycled.gpuSubmitted = NO;
                recycled.readRanges.clear();
                recycled.writeRanges.clear();
                _directLeasePool.push_back(std::move(recycled));
            }
            _inFlightDirectLeases.erase(_inFlightDirectLeases.begin() + (ptrdiff_t)i);
            break;
        }
    }
    [_shadowCond broadcast];
    [_shadowCond unlock];
    if (!fenceRetired && _directCommitLock) {
        [_directCommitLock unlock];
    }
}

- (void)_retireOrDeferDirectLease:(uint64_t)leaseId
                         waitCode:(int32_t)wrc
                     fenceRetired:(BOOL)fenceRetired
                            fence:(uint64_t)fenceValue {
    if (leaseId == 0ULL) return;
    if (fenceRetired) {
        [self _endInFlightDirectLease:leaseId fenceRetired:YES];
        return;
    }
    // Bare timeout without confirmed device fault/reset: keep the lease active in
    // `_inFlightDirectLeases` (blocking conflicting shadow uploads) and drain asynchronously
    // rather than permanently poisoning the IOSurface range for the lifetime of WindowServer.
    if (wrc == NM_V2_ERR_TIMEOUT && fenceValue != 0ULL && _dev) {
        NMV2BackendBox *box = _backendBox;
        __weak NMV2DeviceState *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NMV2DeviceState *strongSelf = weakSelf;
            NmV2Device *d = box ? box->_dev : nullptr;
            int32_t reapRc = NM_V2_ERR_FAULT;
            if (d) {
                reapRc = nm_v2_wait_fence(d, fenceValue, nm_v2_fence_wait_timeout_ns());
            }
            if (strongSelf) {
                [strongSelf _endInFlightDirectLease:leaseId fenceRetired:(reapRc == NM_V2_OK)];
            }
        });
        return;
    }
    [self _endInFlightDirectLease:leaseId fenceRetired:NO];
}

- (void)_releaseShadowReservationsForEntries:(NSArray<NMV2ShadowSyncEntry *> *)entries {
    if (!entries || entries.count == 0 || !_shadowCond) return;
    __attribute__((objc_precise_lifetime)) NSMutableArray<NMV2IoSurfaceShadowRoot *> *toReap = nil;
    [_shadowCond lock];
    for (NMV2ShadowSyncEntry *e in entries) {
        NMV2IoSurfaceShadowRoot *r = e ? e->_root : nil;
        if (!r) continue;
        r->_pendingWriteback = NO;
        r->_reserved = NO;
        if (!r->_faulted && r->_refCount == 0u && r->_pendingCommittedWriteCount == 0u &&
            r->_state != NMV2IoSurfaceShadowRootStateDestroying) {
            r->_state = NMV2IoSurfaceShadowRootStateDestroying;
            [_liveShadowRoots removeObjectIdenticalTo:r];
            if (!toReap) toReap = [[NSMutableArray alloc] init];
            [toReap addObject:r];
        }
    }
    { const uint32_t _nmShadowCnt = (uint32_t)_liveShadowRoots.count; _liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); if (_backendBox) { os_unfair_lock_lock(&_backendBox->_didModifyFastLock); _backendBox->_liveShadowRootCount.store(_nmShadowCnt, std::memory_order_release); os_unfair_lock_unlock(&_backendBox->_didModifyFastLock); } }
    [_shadowCond broadcast];
    [_shadowCond unlock];
    toReap = nil;
}

- (BOOL)_prepareShadowEntriesForSubmit:(NSArray<NMV2ShadowSyncEntry *> *)entries
                     selfDirectLeaseId:(uint64_t)selfDirectLeaseId
                              outError:(NSError **)outErr {
    if (!entries || entries.count == 0) return YES;
    if (!_dev) {
        if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable during shadow prepare");
        return NO;
    }

    for (NMV2ShadowSyncEntry *e in entries) {
        NMV2IoSurfaceShadowRoot *r = e ? e->_root : nil;
        if (!r) continue;
        if ((e->_accessFlags & (kNMV2ShadowAccessShadowRead | kNMV2ShadowAccessShadowWrite)) != 0u) {
            // #510 P1 #4/#7/#8/#9/#12 + F2/F3: Hold whole-root CPU cache scope across BOTH
            // `prepare_cpu_read` AND IOSurface read -> shadow upload copy!
            BOOL hasLeasedAlias = NO;
            NMV2DirectRootCpuScope upScope{};
            const int32_t prepRc = [self _beginDirectCpuCacheScopeForRanges:{r->_physRange}
                                                                extraTokens:{}
                                                                skipLeaseId:selfDirectLeaseId
                                                                 isCpuWrite:NO
                                                           doPrepareCpuRead:YES
                                                                   outScope:&upScope
                                                                outHasAlias:&hasLeasedAlias];
            if (prepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on overlapping direct IOSurface/noCopy alias");
                return NO;
            }
            const BOOL hasDirectAlias =
                hasLeasedAlias ||
                ((e->_accessFlags & (kNMV2ShadowAccessDirectRead | kNMV2ShadowAccessDirectWrite)) != 0u);

            uint32_t curSeed = 0u;
            if (!r->_iosurface || IOSurfaceLock(r->_iosurface, kIOSurfaceLockReadOnly, &curSeed) != kIOReturnSuccess) {
                [self _endDirectCpuCacheScope:upScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock(RO) failed during shadow upload");
                return NO;
            }
            BOOL needsUpload = NO;
            [_shadowCond lock];
            needsUpload = !r->_shadowHasValidData || (curSeed != r->_lastSyncedSeed) || hasDirectAlias;
            [_shadowCond unlock];
            BOOL copyOk = YES;
            if (needsUpload) {
                void *surfBase = IOSurfaceGetBaseAddress(r->_iosurface);
                const size_t allocSize = IOSurfaceGetAllocSize(r->_iosurface);
                if (!surfBase || !r->_res.cpu_ptr ||
                    r->_physRange.relOffset > (uint64_t)allocSize ||
                    r->_physRange.byteExtent > (uint64_t)allocSize - r->_physRange.relOffset) {
                    copyOk = NO;
                } else {
                    if (r->_xr10Planes.format) {
                        copyOk = r->_xr10Planes.fits(allocSize, r->_planeHeight);
                        if (copyOk) nm_v2_transfer_xr10(r->_xr10Planes, (uint8_t *)surfBase,
                            (uint8_t *)r->_res.cpu_ptr, r->_shadowBpr, r->_planeHeight, false);
                    } else {
                        const uint8_t *srcBase = (const uint8_t *)surfBase + r->_physRange.relOffset;
                        uint8_t *dstBase = (uint8_t *)r->_res.cpu_ptr;
                        for (size_t y = 0; y < r->_planeHeight; ++y) {
                            const size_t rowCopy = (y + 1u < r->_planeHeight) ? r->_origBpr : r->_lastRowCopyBytes;
                            uint8_t *dstRow = dstBase + y * (size_t)r->_shadowBpr;
                            memcpy(dstRow, srcBase + y * r->_origBpr, rowCopy);
                            if ((size_t)r->_shadowBpr > rowCopy) {
                                memset(dstRow + rowCopy, 0, (size_t)r->_shadowBpr - rowCopy);
                            }
                        }
                    }
                }
            }
            const IOReturn unlockRc = IOSurfaceUnlock(r->_iosurface, kIOSurfaceLockReadOnly, nullptr);
            [self _endDirectCpuCacheScope:upScope writeRanges:{} writeExtraTokens:{}];
            if (!copyOk || unlockRc != kIOReturnSuccess) {
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"shadow upload copy or IOSurfaceUnlock failed");
                return NO;
            }
            if (needsUpload) {
                const int32_t mrc = nm_v2_resource_mark_cpu_written(
                    _dev, r->_res.token_id, r->_res.token_generation, r->_res.token_kind, r->_res.token_flags);
                if (mrc != NM_V2_OK) {
                    [_shadowCond lock];
                    r->_shadowHasValidData = NO;
                    [_shadowCond unlock];
                    if (outErr) *outErr = nm_make_error(mrc, @"mark_cpu_written failed after shadow upload");
                    return NO;
                }
                [_shadowCond lock];
                r->_lastSyncedSeed = curSeed;
                r->_shadowHasValidData = YES;
                [_shadowCond unlock];
                _diagShadowUploadCount.fetch_add(1ULL, std::memory_order_relaxed);
            }
        }
        if ((e->_accessFlags & (kNMV2ShadowAccessDirectRead | kNMV2ShadowAccessDirectWrite)) != 0u &&
            !e->_directTokens.empty()) {
            BOOL needClean = NO;
            [_shadowCond lock];
            needClean = r->_directNeedsCpuClean;
            if (needClean) r->_directNeedsCpuClean = NO;
            [_shadowCond unlock];
            if (needClean) {
                // #510 F3 / P5-1 / P5-2: Hold whole-root CPU WRITE scope (`isCpuWrite:YES`, `doPrepareCpuRead:YES`)
                // when marking aliased direct tokens CpuDirty so prior retired `GpuDirty` regions are invalidated
                // via `dc civac` and concurrent GPU reads/writes on another plane of the same root BO cannot race!
                NMV2DirectRootCpuScope cleanScope{};
                const int32_t crc = [self _beginDirectCpuCacheScopeForRanges:{r->_physRange}
                                                                 extraTokens:e->_directTokens
                                                                 skipLeaseId:selfDirectLeaseId
                                                                  isCpuWrite:YES
                                                            doPrepareCpuRead:YES
                                                                    outScope:&cleanScope
                                                                 outHasAlias:nullptr];
                if (crc != NM_V2_OK) {
                    if (outErr) *outErr = nm_make_error(crc, @"whole-root cache scope failed for aliased direct token clean");
                    return NO;
                }
                [self _endDirectCpuCacheScope:cleanScope
                                  writeRanges:{r->_physRange}
                             writeExtraTokens:e->_directTokens];
            }
        }
    }
    return YES;
}

- (BOOL)_finalizeShadowEntriesAfterRetire:(NSArray<NMV2ShadowSyncEntry *> *)entries
                                 commitOk:(BOOL)commitOk
                             fenceRetired:(BOOL)fenceRetired
                                 outError:(NSError **)outErr {
    if (!entries || entries.count == 0) return YES;
    if (!fenceRetired) {
        // P0 #2 / P1 #12: Unretired GPU fence -> permanently fault & quarantine ALL shadow BOs
        // touched by this batch (direct-access ranges are separately quarantined by `_endInFlightDirectLease:`)!
        NSMutableArray<NMV2IoSurfaceShadowRoot *> *faultedRoots = [[NSMutableArray alloc] initWithCapacity:entries.count];
        for (NMV2ShadowSyncEntry *e in entries) {
            if (e && e->_root) [faultedRoots addObject:e->_root];
        }
        [self _markShadowRootsFaulted:faultedRoots];
        if (outErr) *outErr = nm_make_error(NM_V2_ERR_TIMEOUT, @"unretired GPU fence faulted shadow IOSurface BO");
        return NO;
    }
    if (!commitOk) {
        // Failed commit (even if retired): NEVER publish partial/failed GPU results to IOSurface!
        [_shadowCond lock];
        for (NMV2ShadowSyncEntry *e in entries) {
            if (e && e->_root &&
                ((e->_accessFlags & (kNMV2ShadowAccessShadowWrite | kNMV2ShadowAccessDirectWrite)) != 0u)) {
                e->_root->_shadowHasValidData = NO;
            }
        }
        [_shadowCond unlock];
        [self _releaseShadowReservationsForEntries:entries];
        return YES;
    }

    NSError *firstErr = nil;
    for (NMV2ShadowSyncEntry *e in entries) {
        NMV2IoSurfaceShadowRoot *r = e ? e->_root : nil;
        if (!r) continue;
        if ((e->_accessFlags & kNMV2ShadowAccessDirectWrite) != 0u) {
            // #510 F2: Route direct-write retirement `prepare_cpu_read` through the whole-root CPU
            // cache scope so we NEVER clear `GpuDirty` while another plane of the same BO is writing!
            if (_dev) {
                NMV2DirectRootCpuScope dwScope{};
                const int32_t drc = [self _beginDirectCpuCacheScopeForRanges:{r->_physRange}
                                                                 extraTokens:e->_directTokens
                                                                 skipLeaseId:0ULL
                                                                  isCpuWrite:NO
                                                            doPrepareCpuRead:YES
                                                                    outScope:&dwScope
                                                                 outHasAlias:nullptr];
                if (drc == NM_V2_OK) {
                    [self _endDirectCpuCacheScope:dwScope writeRanges:{} writeExtraTokens:{}];
                } else if (!firstErr) {
                    firstErr = nm_make_error(drc, @"prepare_cpu_read failed after direct IOSurface write");
                }
            }
            [_shadowCond lock];
            r->_shadowHasValidData = NO;
            [_shadowCond unlock];
        }
        if ((e->_accessFlags & kNMV2ShadowAccessShadowWrite) != 0u) {
            // Wait for any pre-existing async direct readers/writers on this physical range
            // (submitted before this shadow root existed) to retire before publishing to IOSurface!
            BOOL rangeFaulted = NO;
            [_shadowCond lock];
            for (;;) {
                if (_shadowClosing || r->_faulted || [self _hasFaultedDirectRangeOverlappingLocked:r->_physRange]) {
                    rangeFaulted = YES;
                    break;
                }
                if (![self _hasInFlightDirectAccessOverlappingLocked:r->_physRange
                                                          writesOnly:NO
                                                         skipLeaseId:0ULL]) {
                    break;
                }
                [_shadowCond wait];
            }
            [_shadowCond unlock];
            if (rangeFaulted) {
                if (!firstErr) firstErr = nm_make_error(NM_V2_ERR_FAULT, @"overlapping direct range faulted before shadow writeback");
                continue;
            }
            if (!_dev || !r->_iosurface || !r->_res.cpu_ptr) {
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (!firstErr) firstErr = nm_make_error(NM_V2_ERR_BACKEND, @"shadow writeback backing unavailable");
                continue;
            }
            const int32_t prc = nm_v2_resource_prepare_cpu_read(
                _dev, r->_res.token_id, r->_res.token_generation, r->_res.token_kind, r->_res.token_flags);
            if (prc != NM_V2_OK) {
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (!firstErr) firstErr = nm_make_error(prc, @"prepare_cpu_read failed during shadow writeback");
                continue;
            }
            // #510 F2/F3: Hold whole-root CPU cache scope across prepare_cpu_read of direct aliases,
            // IOSurface writeback copy, AND `mark_cpu_written` so concurrent GPU writes on another
            // plane of the same root BO can never race `GpuDirty`/`CpuDirty` transitions!
            NMV2DirectRootCpuScope wbScope{};
            const int32_t wbScopeRc = [self _beginDirectCpuCacheScopeForRanges:{r->_physRange}
                                                                   extraTokens:{}
                                                                   skipLeaseId:0ULL
                                                                    isCpuWrite:YES
                                                              doPrepareCpuRead:YES
                                                                      outScope:&wbScope
                                                                   outHasAlias:nullptr];
            if (wbScopeRc != NM_V2_OK) {
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (!firstErr) firstErr = nm_make_error(wbScopeRc, @"whole-root cache scope failed during shadow writeback");
                continue;
            }
            if (IOSurfaceLock(r->_iosurface, 0, nullptr) != kIOReturnSuccess) {
                [self _endDirectCpuCacheScope:wbScope writeRanges:{} writeExtraTokens:{}];
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (!firstErr) firstErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock(RW) failed during shadow writeback");
                continue;
            }
            void *surfBase = IOSurfaceGetBaseAddress(r->_iosurface);
            const size_t allocSize = IOSurfaceGetAllocSize(r->_iosurface);
            BOOL wbCopyOk = NO;
            if (surfBase && r->_physRange.relOffset <= (uint64_t)allocSize &&
                r->_physRange.byteExtent <= (uint64_t)allocSize - r->_physRange.relOffset) {
                if (r->_xr10Planes.format) {
                    wbCopyOk = r->_xr10Planes.fits(allocSize, r->_planeHeight);
                    if (wbCopyOk) nm_v2_transfer_xr10(r->_xr10Planes, (uint8_t *)surfBase,
                        (uint8_t *)r->_res.cpu_ptr, r->_shadowBpr, r->_planeHeight, true);
                } else {
                    const uint8_t *srcBase = (const uint8_t *)r->_res.cpu_ptr;
                    uint8_t *dstBase = (uint8_t *)surfBase + r->_physRange.relOffset;
                    for (size_t y = 0; y < r->_planeHeight; ++y) {
                        const size_t rowCopy = (y + 1u < r->_planeHeight) ? r->_origBpr : r->_lastRowCopyBytes;
                        memcpy(dstBase + y * r->_origBpr, srcBase + y * (size_t)r->_shadowBpr, rowCopy);
                    }
                    wbCopyOk = YES;
                }
            }
            uint32_t seedAfter = 0u;
            const IOReturn unlockRc = IOSurfaceUnlock(r->_iosurface, 0, &seedAfter);
            if (!wbCopyOk || unlockRc != kIOReturnSuccess) {
                [self _endDirectCpuCacheScope:wbScope writeRanges:{} writeExtraTokens:{}];
                [_shadowCond lock];
                r->_shadowHasValidData = NO;
                [_shadowCond unlock];
                if (!firstErr) firstErr = nm_make_error(NM_V2_ERR_BACKEND, @"shadow writeback copy or IOSurfaceUnlock failed");
                continue;
            }
            [_shadowCond lock];
            r->_lastSyncedSeed = seedAfter;
            r->_shadowHasValidData = YES;
            r->_directNeedsCpuClean = YES;
            [_shadowCond unlock];
            _diagShadowWritebackCount.fetch_add(1ULL, std::memory_order_relaxed);
            [self _endDirectCpuCacheScope:wbScope writeRanges:{r->_physRange} writeExtraTokens:{}];
        }
    }

    // Always release ALL reservations BEFORE signaling events, presenting drawables, or calling handlers!
    [self _releaseShadowReservationsForEntries:entries];
    if (firstErr) {
        if (outErr) *outErr = firstErr;
        return NO;
    }
    return YES;
}

- (void)_dispatchCompletion:(dispatch_block_t)block {
    if (_rtCompletionExecutor) {
        _rtCompletionExecutor->enqueue(block);
    } else {
        dispatch_async(_completionQueue, block);
    }
}
- (BOOL)_ensureTier2HeapsLocked {
    static constexpr uint32_t kTier2MaxTexSlots = 65536u;
    static constexpr uint32_t kTier2MaxSmpSlots = 4096u;
    if (!_dev) return NO;
    if (_tier2TexHeap.token_id == 0) {
        const uint64_t texBytes = (uint64_t)kTier2MaxTexSlots * 64ULL;
        if (nm_v2_resource_alloc(_dev, NM_RES_DESCRIPTOR_POOL, texBytes, 4096, NM_FMT_NONE,
                                 (uint32_t)texBytes, 1, (uint32_t)texBytes, 0, &_tier2TexHeap) != NM_V2_OK ||
            !_tier2TexHeap.cpu_ptr) {
            return NO;
        }
        // Fill all texture slots (especially reserved slot 0) with a valid chip-appropriate null
        // texture descriptor so nil/unbound Tier-2 slots never expose FMT6_NONE (0) to TPL1.
        uint32_t nullTex[16]{};
        (void)nm_v2_pack_null_texture_descriptor(nullTex);
        uint8_t *texBase = (uint8_t *)_tier2TexHeap.cpu_ptr;
        for (uint32_t s = 0u; s < kTier2MaxTexSlots; ++s) {
            memcpy(texBase + (uint64_t)s * 64ULL, nullTex, 64u);
        }
        _tier2TexNextSlot = 1u;
        nm_v2_resource_mark_cpu_written(_dev, _tier2TexHeap.token_id, _tier2TexHeap.token_generation,
                                        _tier2TexHeap.token_kind, _tier2TexHeap.token_flags);
    }
    if (_tier2SmpHeap.token_id == 0) {
        const uint64_t smpBytes = (uint64_t)kTier2MaxSmpSlots * 64ULL;
        if (nm_v2_resource_alloc(_dev, NM_RES_DESCRIPTOR_POOL, smpBytes, 4096, NM_FMT_NONE,
                                 (uint32_t)smpBytes, 1, (uint32_t)smpBytes, 0, &_tier2SmpHeap) != NM_V2_OK ||
            !_tier2SmpHeap.cpu_ptr) {
            return NO;
        }
        // Fill all sampler slots (especially reserved slot 0) with a valid default sampler descriptor.
        uint32_t nullSmp[16]{};
        const NmA740SamplerDescParams nullSmpParams{};
        (void)nm_v2_pack_sampler_descriptor(&nullSmpParams, nullSmp);
        uint8_t *smpBase = (uint8_t *)_tier2SmpHeap.cpu_ptr;
        for (uint32_t s = 0u; s < kTier2MaxSmpSlots; ++s) {
            memcpy(smpBase + (uint64_t)s * 64ULL, nullSmp, 64u);
        }
        _tier2SmpNextSlot = 1u;
        nm_v2_resource_mark_cpu_written(_dev, _tier2SmpHeap.token_id, _tier2SmpHeap.token_generation,
                                        _tier2SmpHeap.token_kind, _tier2SmpHeap.token_flags);
    }
    _tier2HeapsReady.store(true, std::memory_order_release);
    return YES;
}
- (void)_drainRetiredTier2SlotsLocked {
    if (!_dev) return;
    if (_tier2TexRetireQueue.empty() && _tier2SmpRetireQueue.empty()) return;
    uint64_t submitted = 0ULL, completed = 0ULL;
    if (nm_v2_device_fence_state(_dev, &submitted, &completed) != NM_V2_OK) return;
    BOOL texZeroed = NO;
    uint32_t nullTex[16]{};
    if (!_tier2TexRetireQueue.empty()) {
        (void)nm_v2_pack_null_texture_descriptor(nullTex);
    }
    while (!_tier2TexRetireQueue.empty() && _tier2TexRetireQueue.front().first <= completed) {
        const uint32_t s = _tier2TexRetireQueue.front().second;
        _tier2TexRetireQueue.pop_front();
        if (_tier2TexHeap.token_id != 0 && _tier2TexHeap.cpu_ptr && s > 0u && s < 65536u) {
            memcpy((uint8_t *)_tier2TexHeap.cpu_ptr + (uint64_t)s * 64ULL, nullTex, 64u);
            texZeroed = YES;
            _tier2TexFreeSlots.push_back(s);
        }
    }
    if (texZeroed) {
        nm_v2_resource_mark_cpu_written(_dev, _tier2TexHeap.token_id, _tier2TexHeap.token_generation,
                                        _tier2TexHeap.token_kind, _tier2TexHeap.token_flags);
    }
    BOOL smpZeroed = NO;
    uint32_t nullSmp[16]{};
    if (!_tier2SmpRetireQueue.empty()) {
        const NmA740SamplerDescParams nullSmpParams{};
        (void)nm_v2_pack_sampler_descriptor(&nullSmpParams, nullSmp);
    }
    while (!_tier2SmpRetireQueue.empty() && _tier2SmpRetireQueue.front().first <= completed) {
        const uint32_t s = _tier2SmpRetireQueue.front().second;
        _tier2SmpRetireQueue.pop_front();
        if (_tier2SmpHeap.token_id != 0 && _tier2SmpHeap.cpu_ptr && s > 0u && s < 4096u) {
            memcpy((uint8_t *)_tier2SmpHeap.cpu_ptr + (uint64_t)s * 64ULL, nullSmp, 64u);
            smpZeroed = YES;
            _tier2SmpFreeSlots.push_back(s);
        }
    }
    if (smpZeroed) {
        nm_v2_resource_mark_cpu_written(_dev, _tier2SmpHeap.token_id, _tier2SmpHeap.token_generation,
                                        _tier2SmpHeap.token_kind, _tier2SmpHeap.token_flags);
    }
}
- (uint32_t)_allocTier2TexSlotWithDwords:(const uint32_t[16])dwords {
    static constexpr uint32_t kTier2MaxTexSlots = 65536u;
    if (!dwords) return 0u;
    uint32_t slot = 0u;
    NMV2_LOCK_RAW(_tier2HeapLock) {
        if (![self _ensureTier2HeapsLocked]) return 0u;
        if (_tier2TexFreeSlots.empty() && !_tier2TexRetireQueue.empty()) {
            [self _drainRetiredTier2SlotsLocked];
        }
        if (!_tier2TexFreeSlots.empty()) {
            slot = _tier2TexFreeSlots.back();
            _tier2TexFreeSlots.pop_back();
        } else if (_tier2TexNextSlot < kTier2MaxTexSlots) {
            slot = _tier2TexNextSlot++;
        } else {
            return 0u;
        }
        memcpy((uint8_t *)_tier2TexHeap.cpu_ptr + (uint64_t)slot * 64ULL, dwords, 64u);
        nm_v2_resource_mark_cpu_written(_dev, _tier2TexHeap.token_id, _tier2TexHeap.token_generation,
                                        _tier2TexHeap.token_kind, _tier2TexHeap.token_flags);
    }
    return slot;
}
- (void)_freeTier2TexSlot:(uint32_t)slot {
    if (slot == 0u || slot >= 65536u) return;
    uint64_t submitted = 0ULL, completed = 0ULL;
    const BOOL hasFence = (_dev && nm_v2_device_fence_state(_dev, &submitted, &completed) == NM_V2_OK);
    NMV2_LOCK_RAW(_tier2HeapLock) {
        if (_tier2TexHeap.token_id != 0 && _tier2TexHeap.cpu_ptr) {
            if (hasFence && submitted > completed) {
                _tier2TexRetireQueue.push_back({submitted, slot});
            } else {
                uint32_t nullTex[16]{};
                (void)nm_v2_pack_null_texture_descriptor(nullTex);
                memcpy((uint8_t *)_tier2TexHeap.cpu_ptr + (uint64_t)slot * 64ULL, nullTex, 64u);
                nm_v2_resource_mark_cpu_written(_dev, _tier2TexHeap.token_id, _tier2TexHeap.token_generation,
                                                _tier2TexHeap.token_kind, _tier2TexHeap.token_flags);
                _tier2TexFreeSlots.push_back(slot);
            }
        }
    }
}
- (uint32_t)_allocTier2SmpSlotWithDwords:(const uint32_t[16])dwords {
    static constexpr uint32_t kTier2MaxSmpSlots = 4096u;
    if (!dwords) return 0u;
    uint32_t slot = 0u;
    NMV2_LOCK_RAW(_tier2HeapLock) {
        if (![self _ensureTier2HeapsLocked]) return 0u;
        if (_tier2SmpFreeSlots.empty() && !_tier2SmpRetireQueue.empty()) {
            [self _drainRetiredTier2SlotsLocked];
        }
        if (!_tier2SmpFreeSlots.empty()) {
            slot = _tier2SmpFreeSlots.back();
            _tier2SmpFreeSlots.pop_back();
        } else if (_tier2SmpNextSlot < kTier2MaxSmpSlots) {
            slot = _tier2SmpNextSlot++;
        } else {
            return 0u;
        }
        memcpy((uint8_t *)_tier2SmpHeap.cpu_ptr + (uint64_t)slot * 64ULL, dwords, 64u);
        nm_v2_resource_mark_cpu_written(_dev, _tier2SmpHeap.token_id, _tier2SmpHeap.token_generation,
                                        _tier2SmpHeap.token_kind, _tier2SmpHeap.token_flags);
    }
    return slot;
}
- (void)_freeTier2SmpSlot:(uint32_t)slot {
    if (slot == 0u || slot >= 4096u) return;
    uint64_t submitted = 0ULL, completed = 0ULL;
    const BOOL hasFence = (_dev && nm_v2_device_fence_state(_dev, &submitted, &completed) == NM_V2_OK);
    NMV2_LOCK_RAW(_tier2HeapLock) {
        if (_tier2SmpHeap.token_id != 0 && _tier2SmpHeap.cpu_ptr) {
            if (hasFence && submitted > completed) {
                _tier2SmpRetireQueue.push_back({submitted, slot});
            } else {
                uint32_t nullSmp[16]{};
                const NmA740SamplerDescParams nullSmpParams{};
                (void)nm_v2_pack_sampler_descriptor(&nullSmpParams, nullSmp);
                memcpy((uint8_t *)_tier2SmpHeap.cpu_ptr + (uint64_t)slot * 64ULL, nullSmp, 64u);
                nm_v2_resource_mark_cpu_written(_dev, _tier2SmpHeap.token_id, _tier2SmpHeap.token_generation,
                                                _tier2SmpHeap.token_kind, _tier2SmpHeap.token_flags);
                _tier2SmpFreeSlots.push_back(slot);
            }
        }
    }
}
// iceland NMF3 (NM_A840_BORDER): hand out one custom border-colour slot (index >= 0 maps to
// TPL1 table entry 6 + slot). The table BO is device-lifetime (owned by the Rust device; the
// emitter points TPL1_GFX/CS_BORDER_COLOR_BASE at it on gen8). Slots are never freed.
- (BOOL)_borderAllocSlotWithRGBA:(const float[4])rgba outSlot:(uint32_t *)outSlot {
    if (!rgba || !outSlot || !_dev) return NO;
    BOOL ok = NO;
    NMV2_LOCK_RAW(_tier2HeapLock) {
        if (!_borderTableReady) {
            NmV2ResourceInfo info{};
            if (nm_v2_device_border_table(_dev, &info) != NM_V2_OK || !info.cpu_ptr || info.gpu_va == 0ULL ||
                info.size_bytes < (6u + 256u) * 128u) {
                return NO;
            }
            // Builtin entries 0..5 (Turnip TU_BORDER_COLOR_BUILTIN order): float transparent
            // black, int transparent black, float opaque black, int opaque black, float opaque
            // white, int opaque white. Filled with the float packer; the int variants differ
            // only in the ui16/si16 fields and are dormant (the packer never selects 0..5).
            static const float kBuiltins[6][4] = {
                {0.0f, 0.0f, 0.0f, 0.0f}, {0.0f, 0.0f, 0.0f, 0.0f}, {0.0f, 0.0f, 0.0f, 1.0f},
                {0.0f, 0.0f, 0.0f, 1.0f}, {1.0f, 1.0f, 1.0f, 1.0f}, {1.0f, 1.0f, 1.0f, 1.0f},
            };
            for (uint32_t i = 0; i < 6u; ++i) {
                uint32_t entry[32];
                if (nm_a8xx_pack_border_color_entry(kBuiltins[i], entry) == NM_EMIT_OK) {
                    memcpy((uint8_t *)info.cpu_ptr + (size_t)i * 128u, entry, 128u);
                }
            }
            nm_v2_resource_mark_cpu_written(_dev, info.token_id, info.token_generation, info.token_kind,
                                            info.token_flags);
            _borderTableInfo = info;
            _borderTableReady = YES;
            _borderColors.clear();
        }
        NmBorderColor key{};
        memcpy(key.bits, rgba, sizeof(key.bits));
        bool fresh = false;
        const int slot = nm_border_place(_borderColors, key, &fresh);
        if (slot < 0) return NO;
        if (fresh) {
            uint32_t entry[32];
            if (nm_a8xx_pack_border_color_entry(rgba, entry) != NM_EMIT_OK) {
                _borderColors.pop_back();
                return NO;
            }
            memcpy((uint8_t *)_borderTableInfo.cpu_ptr + (size_t)(6u + (uint32_t)slot) * 128u, entry, 128u);
            nm_v2_resource_mark_cpu_written(_dev, _borderTableInfo.token_id, _borderTableInfo.token_generation,
                                            _borderTableInfo.token_kind, _borderTableInfo.token_flags);
        }
        *outSlot = (uint32_t)slot;
        ok = YES;
    }
    return ok;
}
- (BOOL)_getTier2HeapTokensTex:(NmV2ResourceInfo *)outTex smp:(NmV2ResourceInfo *)outSmp {
    if (!_tier2HeapsReady.load(std::memory_order_acquire)) {
        return NO;
    }
    if (outTex) *outTex = _tier2TexHeap;
    if (outSmp) *outSmp = _tier2SmpHeap;
    return YES;
}

- (void)dealloc {
    if ((__bridge void *)self == sNMV2PrimaryStatePtr.load(std::memory_order_relaxed)) {
        sNMV2PrimaryDevicePtr.store(nullptr, std::memory_order_release);
    }
    if (_rtCompletionExecutor) {
        _rtCompletionExecutor->stop();
        _rtCompletionExecutor.reset();
    }
    if (_dev) {
        if (_tier2TexHeap.token_id != 0) {
            nm_v2_resource_destroy(_dev, _tier2TexHeap.token_id, _tier2TexHeap.token_generation,
                                   _tier2TexHeap.token_kind, _tier2TexHeap.token_flags);
            _tier2TexHeap = NmV2ResourceInfo{};
        }
        if (_tier2SmpHeap.token_id != 0) {
            nm_v2_resource_destroy(_dev, _tier2SmpHeap.token_id, _tier2SmpHeap.token_generation,
                                   _tier2SmpHeap.token_kind, _tier2SmpHeap.token_flags);
            _tier2SmpHeap = NmV2ResourceInfo{};
        }
    }
#if NM_V2_HAS_AIR_COMPILER
    _airCompiler.reset();
#endif
    for (int i = 0; i < 8; ++i) {
        _wavePvtMemBOs[i] = nil;
        _fiberPvtMemBOs[i] = nil;
    }
    [self _purgeTransientBoPool];
    _transientBoPool = nil;
    nmv2_staging_pool_drain_owner((__bridge const void *)self);

    // nm03 P0-3: Drain small-buffer & shader-binary slabs strictly OUTSIDE `_smallBufLock`,
    // destroying any pending view tokens BEFORE releasing slab parent BOs.
    std::vector<NMV2PendingSmallSlice> pendingSmall;
    __attribute__((objc_precise_lifetime)) NSArray<NMV2SmallBufferSlab *> *droppedActiveSlabs = nil;
    __attribute__((objc_precise_lifetime)) NSArray<NMV2SmallBufferSlab *> *droppedIdleSlabs = nil;
    __attribute__((objc_precise_lifetime)) NMV2ShaderBinarySlab *droppedShaderSlab = nil;
    __attribute__((objc_precise_lifetime)) NMV2StateSegmentSlab *droppedSdsSlab = nil;
    std::unordered_multimap<uint64_t, NMV2SdsCacheEntry> droppedSdsDedup;
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> oldUpload, oldReadback;
    NMV2_LOCK_RAW(_smallBufLock) {
        ++_transferEpoch;
        oldUpload = _transferSlots[0].take(_transferSlots[0].size);
        oldReadback = _transferSlots[1].take(_transferSlots[1].size);
        _smallBufClosing = YES;
        _smallBufEpoch += 1ULL;
        _smallBufEpochAtomic.store(_smallBufEpoch, std::memory_order_release);
        pendingSmall.swap(_pendingSmallBufSlices);
        _hasPendingSmallSlices.store(false, std::memory_order_release);
        droppedActiveSlabs = [_activeSmallBufSlabs copy];
        [_activeSmallBufSlabs removeAllObjects];
        droppedIdleSlabs = [_idleSmallBufSlabs copy];
        [_idleSmallBufSlabs removeAllObjects];
        droppedShaderSlab = _curShaderSlab;
        _curShaderSlab = nil;
        droppedSdsSlab = _curSdsSlab;
        _curSdsSlab = nil;
        droppedSdsDedup.swap(_sdsDedup);
    }
    oldUpload = nil;
    oldReadback = nil;
    if (_dev) {
        for (const NMV2PendingSmallSlice &item : pendingSmall) {
            if (item.res.token_id != 0) {
                uint32_t stCode = NM_V2_DESTROY_FREED;
                (void)nm_v2_resource_destroy_ex(_dev, item.res.token_id, item.res.token_generation,
                                                item.res.token_kind, item.res.token_flags, &stCode);
            }
        }
    }
    pendingSmall.clear();
    droppedSdsDedup.clear();
    droppedSdsSlab = nil;
    droppedActiveSlabs = nil;
    droppedIdleSlabs = nil;
    droppedShaderSlab = nil;
    _activeSmallBufSlabs = nil;
    _idleSmallBufSlabs = nil;

    // nm04a Pillar 3: Drain bounded 64K..2M owned BO pool strictly OUTSIDE `_ownedBoPoolLock`.
    NMV2_LOCK_RAW(_ownedBoPoolLock) {
        _ownedBoPoolClosing = YES;
    }
    [self _purgeOwnedBoPoolForFault:YES];

    if (_ioSurfaceTimerLock) {
        NMV2_LOCK_RAW(_ioSurfaceTimerUnfairLock) {
            if (_ioSurfaceSweepTimer) {
                dispatch_source_cancel(_ioSurfaceSweepTimer);
                _ioSurfaceSweepTimer = nil;
            }
            if (_ioSurfaceMemPressureSource) {
                dispatch_source_cancel(_ioSurfaceMemPressureSource);
                _ioSurfaceMemPressureSource = nil;
            }
            _ioSurfaceTimerArmedDeadlineNs = 0ULL;
        }
    }
    NSMutableArray<NMV2IoSurfaceRoot *> *toDestroy = nil;
    __attribute__((objc_precise_lifetime)) NSArray<NMV2IoSurfaceRoot *> *remainingLive = nil;
    __attribute__((objc_precise_lifetime)) NSArray *droppedTimedOut = nil;
    [_ioSurfaceRootCond lock];
    _ioSurfaceCacheClosing = YES;
    _ioSurfaceCacheEpoch += 1ULL;
    if (_idleIoSurfaceLru.count > 0) {
        toDestroy = [[NSMutableArray alloc] initWithCapacity:_idleIoSurfaceLru.count];
        for (NMV2IoSurfaceRoot *r in _idleIoSurfaceLru) {
            if (!r) continue;
            r->_state = NMV2IoSurfaceRootStateDestroying;
            r->_destroyInFlight = YES;
            [toDestroy addObject:r];
        }
        [_idleIoSurfaceLru removeAllObjects];
        _idleIoSurfaceBytes = 0ULL;
    }
    for (NMV2IoSurfaceRoot *r in _pendingDestroyIoSurfaceRoots) {
        if (r && !r->_destroyInFlight) {
            r->_destroyInFlight = YES;
            if (!toDestroy) toDestroy = [[NSMutableArray alloc] init];
            [toDestroy addObject:r];
        }
    }
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];

    // Destroy idle & pending roots strictly OUTSIDE `_ioSurfaceRootCond` so ARC/FFI never runs under lock!
    if (toDestroy.count > 0) {
        [self _destroyMarkedIoSurfaceRoots:toDestroy];
    }

    [_ioSurfaceRootCond lock];
    remainingLive = [_liveIoSurfaceRoots copy];
    [_liveIoSurfaceRoots removeAllObjects];
    [_liveNoCopyRoots removeAllObjects];
    [_liveHostImportAnchors removeAllObjects];
    [_idleIoSurfaceLru removeAllObjects];
        _idleIoSurfaceBytes = 0ULL;
    [_pendingDestroyIoSurfaceRoots removeAllObjects];
    _idleAndEvictingIoSurfaceBytes = 0ULL;
    _rwSeenIoSurfaceIds.clear();
    [_ioSurfaceRootCond broadcast];
    [_ioSurfaceRootCond unlock];

    __attribute__((objc_precise_lifetime)) NSArray<NMV2IoSurfaceShadowRoot *> *remainingShadow = nil;
    if (_shadowCond) {
        [_shadowCond lock];
        _shadowClosing = YES;
        remainingShadow = [_liveShadowRoots copy];
        [_liveShadowRoots removeAllObjects];
        _inFlightDirectLeases.clear();
        _directLeasePool.clear();
        _committedDirectWrites.clear();
        _activeCpuPrepHolds.clear();
        _faultedDirectRanges.clear();
        _liveShadowRootCount.store(0u, std::memory_order_release);
        if (_backendBox) {
            os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
            _backendBox->_liveShadowRootCount.store(0u, std::memory_order_release);
            os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
        }
        [_shadowCond broadcast];
        [_shadowCond unlock];
    }

    // Drop `_timedOutRetained`, `remainingLive`, and `remainingShadow` strictly OUTSIDE locks: any still-leased
    // root/buffer whose `nm_v2_resource_destroy_ex` returns PENDING/FAILED automatically hands its
    // back-pointer-FREE `IOSurfaceRef` / host deallocator to `_backendBox`, avoiding any retain cycle
    // while guaranteeing unwire before release when `_backendBox` closes the kernel connection!
    droppedTimedOut = _timedOutRetained;
    _timedOutRetained = nil;
    remainingLive = nil;
    remainingShadow = nil;
    droppedTimedOut = nil;

    _liveShadowRoots = nil;
    _shadowCond = nil;
    _liveIoSurfaceRoots = nil;
    _liveNoCopyRoots = nil;
    _liveHostImportAnchors = nil;
    _idleIoSurfaceLru = nil;
    _pendingDestroyIoSurfaceRoots = nil;
    _ioSurfaceRootCond = nil;
    _ioSurfaceMaintQueue = nil;
    _ioSurfaceTimerLock = nil;
    _pipelineCache = nil;
    if (!_usesGpuAbiV16) {
        NMV2UnfairGuard glGuard(&_glSurfaceLock);
        if (_glSurfaceConnect) {
            IOServiceClose(_glSurfaceConnect);
            _glSurfaceConnect = 0;
        }
    }
    // `_backendBox` owns `_dev` and back-pointer-free deferred IOSurface/deallocator releases.
    _dev = nullptr;
    _acceleratorPort = 0;
}
@end
@implementation NMV2TransientBO
- (void)dealloc {
    if (_sharedArena && _poolEligible && _res.token_id != 0) {
        id<MTLDevice> devObj = _device;
        NMV2DeviceState *st = devObj ? nm_v2_state(devObj) : nil;
        if (st && [st _tryRecycleSharedTransientBoResource:_res epoch:_poolEpoch]) {
            _res = NmV2ResourceInfo{};
            return;
        }
    }
    if (_ownedPoolAllocBytes > 0ULL && _ownedPoolEpoch != 0ULL && _res.token_id != 0) {
        id<MTLDevice> devObj = _device;
        NMV2DeviceState *st = devObj ? nm_v2_state(devObj) : nil;
        if (st) {
            NMV2PooledOwnedBo pooled{};
            pooled.res = _res;
            pooled.allocBytes = _ownedPoolAllocBytes;
            pooled.epoch = _ownedPoolEpoch;
            pooled.kind = NM_RES_BUFFER;
            pooled.layout = NM_LAYOUT_LINEAR;
            pooled.pixelFormat = NM_FMT_NONE;
            pooled.sampleCount = 1u;
            if ([st _tryRecycleOwnedBo:pooled]) {
                _res = NmV2ResourceInfo{};
                return;
            }
        }
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        if (NMV2DeviceState *drainSt = nm_v2_state(_device)) {
            nm_v2_device_drain_pending_submits_for_purge(drainSt);
        }
        nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                               _res.token_kind, _res.token_flags);
    }
}
@end
NMV2_PRIVATE dispatch_queue_t nm_v2_async_compile_queue(void) {
    qos_class_t qos = qos_class_self();
    if (qos == QOS_CLASS_UNSPECIFIED || qos == QOS_CLASS_USER_INTERACTIVE) {
        qos = QOS_CLASS_USER_INITIATED;
    }
    return dispatch_get_global_queue(qos, 0);
}

// Dispatch asynchronous shader/PSO compile work onto the global concurrent GCD queue at caller QoS
// (capped at USER_INITIATED), matching Apple Metal's async completionHandler scheduling (PR #96).
NMV2_PRIVATE void nm_v2_dispatch_async_compile(dispatch_block_t block) {
    if (!block) return;
    dispatch_async(nm_v2_async_compile_queue(), [block copy]);
}

static uint64_t nm_v2_iogpu_zero_stub(id, SEL) { return 0; }
static float nm_v2_iogpu_float_zero_stub(id, SEL) { return 0.0f; }
static double nm_v2_iogpu_double_zero_stub(id, SEL) { return 0.0; }

// Type encoding of `selector` when a protocol `cls` (or a superclass) conforms to, or one it
// inherits, declares it as a REQUIRED instance method; nullptr otherwise. Optional selectors stay
// unanswered so callers that probe them with respondsToSelector: keep their fallback paths.
static const char *nm_v2_protocol_method_encoding_in(Protocol *proto, SEL selector, unsigned depth) {
    if (!proto || depth > 8u) return nullptr;
    struct objc_method_description md = protocol_getMethodDescription(proto, selector, YES, YES);
    if (md.name && md.types && md.types[0] != '\0') return md.types;
    unsigned count = 0;
    Protocol *__unsafe_unretained *parents = protocol_copyProtocolList(proto, &count);
    const char *found = nullptr;
    for (unsigned i = 0; parents && i < count && !found; ++i) {
        found = nm_v2_protocol_method_encoding_in(parents[i], selector, depth + 1u);
    }
    free(parents);
    return found;
}

static const char *nm_v2_protocol_method_encoding(Class cls, SEL selector) {
    for (Class cur = cls; cur != Nil; cur = class_getSuperclass(cur)) {
        unsigned count = 0;
        Protocol *__unsafe_unretained *protos = class_copyProtocolList(cur, &count);
        const char *found = nullptr;
        for (unsigned i = 0; protos && i < count && !found; ++i) {
            found = nm_v2_protocol_method_encoding_in(protos[i], selector, 0u);
        }
        free(protos);
        if (found) return found;
    }
    return nullptr;
}

NMV2_PRIVATE BOOL nm_v2_resolve_ref_instance_method(Class cls, SEL selector, const char *refClassName) {
    if (!cls || !selector) return NO;
    const char *sname = sel_getName(selector);
    if (!sname || sname[0] == '\0') return NO;
    if (strcmp(sname, "targetDeviceInfo") == 0 ||
        strcmp(sname, "dealloc") == 0 ||
        strncmp(sname, "init", 4) == 0 ||
        strncmp(sname, "alloc", 5) == 0 ||
        strncmp(sname, "new", 3) == 0) {
        return NO;
    }
    Class ref = refClassName ? objc_getClass(refClassName) : Nil;
    Method m = ref ? class_getInstanceMethod(ref, selector) : nullptr;
    const char *enc = m ? method_getTypeEncoding(m) : nullptr;
    // A newer macOS can add required protocol selectors that the reference class leaves to
    // subclasses too (a client calling one raises NSInvalidArgumentException). Fall back to the
    // conformed protocol's encoding, but only stub scalar/void returns there: never objects or
    // pointers.
    const BOOL fromProtocol = (!enc || enc[0] == '\0');
    if (fromProtocol) {
        enc = nm_v2_protocol_method_encoding(cls, selector);
        if (!enc || enc[0] == '\0') return NO;
    }
    const char *ret = enc;
    while (*ret == 'r' || *ret == 'n' || *ret == 'N' || *ret == 'o' ||
           *ret == 'O' || *ret == 'R' || *ret == 'V' || *ret == 'A') {
        ++ret;
    }
    IMP stub = nullptr;
    switch (*ret) {
        case 'v':
        case 'c':
        case 'i':
        case 's':
        case 'l':
        case 'q':
        case 'C':
        case 'I':
        case 'S':
        case 'L':
        case 'Q':
        case 'B':
            stub = (IMP)nm_v2_iogpu_zero_stub;
            break;
        case '@':
        case '#':
        case ':':
        case '^':
        case '*':
            if (fromProtocol) {
                nm_v2_oslog_err("SPI-DECLINED object/pointer return -[%s %s] (ref=protocol enc=%s)",
                                class_getName(cls), sname, enc);
                fprintf(stderr,
                        "[NativeAdrenoMetalV2] protocol resolver declined object/pointer -[%s %s] (enc=%s)\n",
                        class_getName(cls), sname, enc);
                return NO;
            }
            stub = (IMP)nm_v2_iogpu_zero_stub;
            break;
        case 'f':
            stub = (IMP)nm_v2_iogpu_float_zero_stub;
            break;
        case 'd':
            stub = (IMP)nm_v2_iogpu_double_zero_stub;
            break;
        default:
            nm_v2_oslog_err("SPI-DECLINED non-scalar return -[%s %s] (ref=%s enc=%s)", class_getName(cls), sname,
                            fromProtocol ? "protocol" : refClassName, enc);
            fprintf(stderr,
                    "[NativeAdrenoMetalV2] SPI resolver declined non-scalar -[%s %s] (ref=%s enc=%s)\n",
                    class_getName(cls), sname, fromProtocol ? "protocol" : refClassName, enc);
            return NO;
    }
    const BOOL added = class_addMethod(cls, selector, stub, enc);
    if (added) {
        const char *src = fromProtocol ? "protocol" : refClassName;
        nm_v2_oslog_err("SPI-STUB -[%s %s] (ref=%s enc=%s)", class_getName(cls), sname, src, enc);
        fprintf(stderr,
                "[NativeAdrenoMetalV2] SPI fallback stub installed: -[%s %s] (ref=%s enc=%s)\n",
                class_getName(cls), sname, src, enc);
    }
    return added;
}
NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_transient_bo_ex(id<MTLDevice> device, uint16_t kind,
                                                    const void *initBytes, size_t byteLen,
                                                    size_t allocBytes, BOOL poolable) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st || !st->_dev || allocBytes == 0 || allocBytes > (size_t)(UINT32_MAX - 65535u)) return nil;
    uint64_t alignedBytes = ((uint64_t)allocBytes + 4095ULL) & ~4095ULL;
    if (poolable && alignedBytes > 16384ULL && alignedBytes <= kNMV2TransientPoolMaxBoBytes) {
        const uint64_t bucketed = (alignedBytes + 65535ULL) & ~65535ULL;
        if (bucketed <= kNMV2TransientPoolMaxBoBytes) alignedBytes = bucketed;
    }
    NMV2TransientBO *bo = nil;
    if (poolable && alignedBytes <= kNMV2TransientPoolMaxBoBytes) {
        bo = [st _popTransientBOForKind:kind alignedBytes:alignedBytes];
    }
    if (!bo) {
        NmV2ResourceInfo info{};
        const uint64_t reqBytes = (poolable && alignedBytes <= kNMV2TransientPoolMaxBoBytes)
            ? alignedBytes : (uint64_t)allocBytes;
        if (nm_v2_resource_alloc(st->_dev, kind, reqBytes, 4096, NM_FMT_NONE,
                                 (uint32_t)reqBytes, 1, (uint32_t)reqBytes, 0,
                                 &info) != NM_V2_OK ||
            info.token_id == 0 || !info.cpu_ptr) {
            return nil;
        }
        bo = [[NMV2TransientBO alloc] init];
        bo->_device = device;
        bo->_backendBox = st->_backendBox;
        bo->_res = info;
        bo->_poolEligible = (poolable && info.size_bytes <= kNMV2TransientPoolMaxBoBytes);
        bo->_checkedOut = bo->_poolEligible;
        bo->_highWaterBytes = 0;
        if (bo->_poolEligible) {
            NMV2_LOCK(st) {
                bo->_poolEpoch = st->_transientBoPoolEpoch;
            }
        }
    } else {
        bo->_device = device;
    }
    const size_t boCap = (size_t)bo->_res.size_bytes;
    const size_t clampedAlloc = (allocBytes < boCap) ? allocBytes : boCap;
    const size_t prevHighWater = bo->_highWaterBytes;
    const size_t zeroEnd = (prevHighWater > clampedAlloc)
        ? ((prevHighWater < boCap) ? prevHighWater : boCap)
        : clampedAlloc;
    if (initBytes && byteLen > 0) {
        const size_t n = (byteLen < clampedAlloc) ? byteLen : clampedAlloc;
        memcpy(bo->_res.cpu_ptr, initBytes, n);
        if (n < zeroEnd) {
            memset((uint8_t *)bo->_res.cpu_ptr + n, 0, zeroEnd - n);
        }
        nm_v2_resource_mark_cpu_written(st->_dev, bo->_res.token_id, bo->_res.token_generation,
                                        bo->_res.token_kind, bo->_res.token_flags);
    } else {
        if (zeroEnd > 0) {
            memset(bo->_res.cpu_ptr, 0, zeroEnd);
        }
        if (prevHighWater > 0) {
            nm_v2_resource_mark_cpu_written(st->_dev, bo->_res.token_id, bo->_res.token_generation,
                                            bo->_res.token_kind, bo->_res.token_flags);
        }
    }
    bo->_highWaterBytes = clampedAlloc;
    return bo;
}

NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_transient_bo(id<MTLDevice> device, uint16_t kind,
                                                 const void *initBytes, size_t byteLen,
                                                 size_t allocBytes) {
    return nm_v2_alloc_transient_bo_ex(device, kind, initBytes, byteLen, allocBytes, YES);
}

// R7 Fix 2: Pooled standalone NM_RES_BUFFER staging BO allocator backed by the device
// bounded owned buffer pool (16 KiB / 64 KiB buckets up to 16 MiB, 64 MiB client cap, 1.5s TTL,
// 0-trap GPU-fence / _pendingOwnedBos retirement in NMV2TransientBO dealloc). Eliminates kernel
// BoAlloc/BoMap/BoUnmap SMMU churn on staging blits & UBO copies, and skips redundant memset(0)
// when `zeroInit == NO` (caller overwrites via GPU blit or immediate CPU pack before read).
NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_pooled_staging_bo(id<MTLDevice> device,
                                                      const void *initBytes, size_t byteLen,
                                                      size_t allocBytes, BOOL zeroInit) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st || !st->_dev || allocBytes == 0) return nil;
    const uint64_t reqBytes = (uint64_t)allocBytes;
    const BOOL poolEligible = (reqBytes <= kNMV2OwnedPoolMaxSingleBytes);
    const uint64_t targetBytes = poolEligible
        ? ((reqBytes <= kNMV2OwnedPoolMinBytes)
               ? kNMV2OwnedPoolMinBytes
               : ((reqBytes + (kNMV2OwnedPoolBufBucketAlign - 1ULL)) &
                  ~(kNMV2OwnedPoolBufBucketAlign - 1ULL)))
        : ((reqBytes + 4095ULL) & ~4095ULL);
    NmV2ResourceInfo info{};
    uint64_t poolEpoch = 0ULL;
    BOOL fromPool = poolEligible && [st _popOwnedBoForKind:NM_RES_BUFFER
                                                allocBytes:targetBytes
                                                    layout:NM_LAYOUT_LINEAR
                                               pixelFormat:NM_FMT_NONE
                                                     width:0u
                                                    height:0u
                                               strideBytes:0u
                                               sampleCount:1u
                                                   outInfo:&info
                                                  outEpoch:&poolEpoch];
    if (fromPool && !info.cpu_ptr) {
        nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                               info.token_kind, info.token_flags);
        info = NmV2ResourceInfo{};
        poolEpoch = 0ULL;
        fromPool = NO;
    }
    if (!fromPool) {
        auto tryAllocStaging = [&](NmV2ResourceInfo *outInfo) -> BOOL {
            *outInfo = NmV2ResourceInfo{};
            const int32_t arc = nm_v2_resource_alloc(st->_dev, NM_RES_BUFFER, targetBytes, 4096, NM_FMT_NONE,
                                                     (uint32_t)targetBytes, 1, (uint32_t)targetBytes, 0, outInfo);
            if (arc == NM_V2_OK && outInfo->token_id != 0 && outInfo->cpu_ptr != nullptr) {
                return YES;
            }
            if (outInfo->token_id != 0) {
                nm_v2_resource_destroy(st->_dev, outInfo->token_id, outInfo->token_generation,
                                       outInfo->token_kind, outInfo->token_flags);
                *outInfo = NmV2ResourceInfo{};
            }
            return NO;
        };
        poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
        if (!tryAllocStaging(&info)) {
            [st _reclaimGpuMemoryForAllocFailure];
            poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
            if (!tryAllocStaging(&info)) {
                return nil;
            }
        }
        st->_diagStagingBoAllocs.fetch_add(1ULL, std::memory_order_relaxed);
    }
    NMV2TransientBO *bo = [[NMV2TransientBO alloc] init];
    bo->_device = device;
    bo->_backendBox = st->_backendBox;
    bo->_res = info;
    if (poolEligible && poolEpoch != 0ULL) {
        bo->_ownedPoolEpoch = poolEpoch;
        bo->_ownedPoolAllocBytes = targetBytes;
    }
    const size_t boCap = (size_t)bo->_res.size_bytes;
    const size_t clampedAlloc = (allocBytes < boCap) ? allocBytes : boCap;
    if (initBytes && byteLen > 0) {
        const size_t n = (byteLen < clampedAlloc) ? byteLen : clampedAlloc;
        memcpy(bo->_res.cpu_ptr, initBytes, n);
        if (n < clampedAlloc) {
            memset((uint8_t *)bo->_res.cpu_ptr + n, 0, clampedAlloc - n);
        }
        nm_v2_resource_mark_cpu_written(st->_dev, bo->_res.token_id, bo->_res.token_generation,
                                        bo->_res.token_kind, bo->_res.token_flags);
    } else if (zeroInit && fromPool && clampedAlloc > 0) {
        memset(bo->_res.cpu_ptr, 0, clampedAlloc);
        nm_v2_resource_mark_cpu_written(st->_dev, bo->_res.token_id, bo->_res.token_generation,
                                        bo->_res.token_kind, bo->_res.token_flags);
    }
    bo->_highWaterBytes = clampedAlloc;
    return bo;
}
NMV2_PRIVATE BOOL nm_v2_cb_has_write_to_buffer(NMV2DeviceState *st,
                                         NMV2CommandBuffer *cb,
                                         NMV2Buffer *buf,
                                         uint64_t subOffset = 0ULL,
                                         uint64_t subLen = 0ULL) {
    if (!st || !st->_dev || !cb || !buf || buf->_res.token_id == 0ULL) return NO;
    const uint64_t bufRootTok = nm_v2_buffer_root_token(buf);
    const uint32_t bufSurfId = buf->_iosurface ? IOSurfaceGetID(buf->_iosurface) : 0u;
    NMV2PhysRange checkRange{};
    const BOOL hasSubRange = (buf->_physRange.byteExtent > 0ULL) &&
        ((subLen > 0ULL)
            ? nm_v2_buffer_sub_phys_range(buf, subOffset, subLen, &checkRange)
            : ((checkRange = buf->_physRange), YES));
    // Hold `@synchronized(cb)` across both `_batch` and `_segments` so concurrent
    // `_sealCurrentBatchSegment` / `_executeCommitOnSubmitQueue` can never destroy a raw
    // `NmV2CommandBatch *` while we inspect it!
    // #510 F11 / P5-9: When checking a specific byte subrange of a `_physRange`-tracked buffer
    // (`hasSubRange && subLen > 0`), compare exact recorded physical write ranges instead of
    // short-circuiting on whole-root `nm_v2_batch_has_write_to`!
    const BOOL exactSubRangeMode = (hasSubRange && subLen > 0ULL);
    NMV2_LOCK(cb) {
        if (cb->_committingTailBatch) {
            return YES;
        }
        if (!exactSubRangeMode && cb->_batch &&
            nm_v2_batch_has_write_to(st->_dev, cb->_batch, buf->_res.token_id) != 0) {
            return YES;
        }
        if (hasSubRange) {
            for (NMV2ShadowSyncEntry *e in cb->_curBatchShadowSyncs) {
                if (e && e->_root &&
                    ((e->_accessFlags & (kNMV2ShadowAccessShadowWrite | kNMV2ShadowAccessDirectWrite)) != 0u) &&
                    nm_v2_phys_ranges_may_overlap(e->_root->_physRange, checkRange)) {
                    return YES;
                }
            }
            for (const NMV2DirectAccessRecord &d : cb->_curBatchDirectAccesses) {
                if (d.isWrite && nm_v2_phys_ranges_may_overlap(d.range, checkRange)) {
                    return YES;
                }
            }
        }
        for (NMV2CmdSegment *seg in cb->_segments) {
            if (seg->_kind == kNMV2SegCpuBlit) {
                if (hasSubRange && seg->_cpuWritePhysRange.byteExtent > 0ULL) {
                    if (nm_v2_phys_ranges_may_overlap(seg->_cpuWritePhysRange, checkRange)) {
                        return YES;
                    }
                } else if (seg->_cpuWriteRootToken == 0ULL ||
                           seg->_cpuWriteRootToken == bufRootTok ||
                           seg->_cpuWriteRootToken == buf->_res.token_id ||
                           (bufSurfId != 0u && seg->_cpuWriteIosurfaceId == bufSurfId)) {
                    return YES;
                }
            } else if (seg->_kind == kNMV2SegGpuBatch) {
                if (!exactSubRangeMode && seg->_batch &&
                    nm_v2_batch_has_write_to(st->_dev, seg->_batch, buf->_res.token_id) != 0) {
                    return YES;
                }
                if (hasSubRange) {
                    for (NMV2ShadowSyncEntry *e in seg->_shadowSyncs) {
                        if (e && e->_root &&
                            ((e->_accessFlags & (kNMV2ShadowAccessShadowWrite | kNMV2ShadowAccessDirectWrite)) != 0u) &&
                            nm_v2_phys_ranges_may_overlap(e->_root->_physRange, checkRange)) {
                            return YES;
                        }
                    }
                    for (const NMV2DirectAccessRecord &d : seg->_directAccesses) {
                        if (d.isWrite && nm_v2_phys_ranges_may_overlap(d.range, checkRange)) {
                            return YES;
                        }
                    }
                }
            }
        }
    }
    return NO;
}

NMV2_PRIVATE BOOL nm_v2_cb_has_write_to_buffer_in_current_batch(NMV2DeviceState *st,
                                                          NMV2CommandBuffer *cb,
                                                          NMV2Buffer *buf,
                                                          uint64_t subOffset = 0ULL,
                                                          uint64_t subLen = 0ULL) {
    if (!st || !st->_dev || !cb || !buf || buf->_res.token_id == 0ULL) return NO;
    // #510 F11 / P5-9: When a buffer spans multiple regions of an IOSurface, test only the exact UBO
    // `[subOffset, subOffset + subLen)` sub-range against shadow/direct writes in the current batch!
    NMV2PhysRange checkRange{};
    const BOOL hasSubRange = (buf->_physRange.byteExtent > 0ULL) &&
        ((subLen > 0ULL)
            ? nm_v2_buffer_sub_phys_range(buf, subOffset, subLen, &checkRange)
            : ((checkRange = buf->_physRange), YES));
    const BOOL exactSubRangeMode = (hasSubRange && subLen > 0ULL);
    NMV2_LOCK(cb) {
        if (cb->_committingTailBatch) return YES;
        if (!exactSubRangeMode && cb->_batch &&
            nm_v2_batch_has_write_to(st->_dev, cb->_batch, buf->_res.token_id) != 0) {
            return YES;
        }
        if (hasSubRange) {
            for (NMV2ShadowSyncEntry *e in cb->_curBatchShadowSyncs) {
                if (e && e->_root &&
                    ((e->_accessFlags & (kNMV2ShadowAccessShadowWrite | kNMV2ShadowAccessDirectWrite)) != 0u) &&
                    nm_v2_phys_ranges_may_overlap(e->_root->_physRange, checkRange)) {
                    return YES;
                }
            }
            for (const NMV2DirectAccessRecord &d : cb->_curBatchDirectAccesses) {
                if (d.isWrite && nm_v2_phys_ranges_may_overlap(d.range, checkRange)) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

NMV2_PRIVATE BOOL nm_v2_cb_has_unsatisfied_event_wait(NMV2CommandBuffer *cb) {
    if (!cb || !cb->_hasEventWaits) return NO;
    NSArray<NMV2PendingEventOp *> *waits = nil;
    NSArray<NMV2CmdSegment *> *segs = nil;
    NMV2_LOCK(cb) {
        if (cb->_pendingEventWaits.count > 0) waits = [cb->_pendingEventWaits copy];
        if (cb->_segments.count > 0) segs = [cb->_segments copy];
    }
    for (NMV2PendingEventOp *w in waits) {
        if (w && w->_event && ![w->_event _waitForValue:w->_value timeoutSeconds:0.0]) {
            return YES;
        }
    }
    for (NMV2CmdSegment *seg in segs) {
        if (seg && seg->_kind == kNMV2SegWaitEvent && seg->_waitEvent &&
            ![seg->_waitEvent _waitForValue:seg->_waitValue timeoutSeconds:0.0]) {
            return YES;
        }
    }
    return NO;
}

// D2-P0.2 / #354 #1: Metal allows 4B/8B-aligned constant buffer offsets (e.g. QuartzCore/AppKit
// sub-allocated uniform rings), while Adreno 740 bindless UBO descriptors require 16B alignment.
// When `(va & 15) != 0` and the buffer is CPU-mapped, stage into a 16B-aligned CB data arena slice!
NMV2_PRIVATE NmEmitStatus nm_v2_pack_ubo_or_stage(id<MTLDevice> device,
                                            NMV2CommandBuffer *cmdBuf,
                                            NMV2Buffer *buf,
                                            uint64_t offset,
                                            uint64_t sz,
                                            uint32_t *outSlotDwords,
                                            NmV2ResourceInfo *outBoundRes,
                                            uint64_t *outBoundOffset,
                                            BOOL inRenderPass) {
    const uint64_t va = buf->_res.gpu_va + offset;
    if ((va & 15ULL) == 0ULL) {
        *outBoundRes = buf->_res;
        if (outBoundOffset) *outBoundOffset = offset;
        return nm_v2_pack_ubo_descriptor(va, sz, outSlotDwords);
    }
    if (!cmdBuf || offset > buf->_length || sz > (uint64_t)(buf->_length - offset)) {
        return NM_EMIT_ERR_INVALID_ALIGNMENT;
    }
    const BOOL isPrivateNoCpuPtr = (buf->_res.cpu_ptr == nullptr);
    // Bound single UBO staging size to A740 max UBO (64 KiB * 16 = 1 MiB, or cap at 256 KiB).
    const size_t copyBytes = (size_t)std::min<uint64_t>(sz, 262144ULL);
    const size_t allocBytes = (copyBytes + 63u) & ~((size_t)63u);
    NMV2DeviceState *st = nm_v2_state(device);
    const BOOL writtenInCurrentBatch =
        nm_v2_cb_has_write_to_buffer_in_current_batch(st, cmdBuf, buf, offset, (uint64_t)copyBytes);
    const BOOL writtenInSameCB =
        writtenInCurrentBatch || nm_v2_cb_has_write_to_buffer(st, cmdBuf, buf, offset, (uint64_t)copyBytes);
    BOOL needsDeferredStage = isPrivateNoCpuPtr;
    // #510 F9: Any IOSurface or `bytesNoCopy` host-import buffer (`_physRange.byteExtent > 0`) can
    // alias another live import token with `GpuDirty` state; route unaligned UBOs through submit-time
    // alias-aware staging (Path 1 GPU blit or Path 2 `NMV2DeferredUboCopy`) instead of encode-time read!
    if (cmdBuf && buf->_physRange.byteExtent > 0ULL) {
        needsDeferredStage = YES;
    }
    // #510 P1 #8 + Pass 3 P1 #5: Only defer staging when at least one encoded cross-queue / CPU
    // event wait is still UNSATISFIED (never fail render-pass draws on already-signaled events!).
    if (!needsDeferredStage && cmdBuf && nm_v2_cb_has_unsatisfied_event_wait(cmdBuf)) {
        needsDeferredStage = YES;
    }
    if (!writtenInSameCB && !needsDeferredStage && st && st->_dev && buf->_res.token_id != 0 && cmdBuf && cmdBuf->_queue) {
        // Collect strictly EARLIER CBs in exact Metal queue order:
        //   _currentExecutingCB -> _readyToSubmit (stopping at cmdBuf) -> _enqueuedOrder (stopping at cmdBuf).
        // This never falsely includes CBs enqueued AFTER `cmdBuf` (even if committed early!).
        NMV2CommandQueue *q = cmdBuf->_queue;
        NSMutableArray<NMV2CommandBuffer *> *candidates = nil;
        [q->_queueCond lock];
        if (q->_currentExecutingCB || q->_readyToSubmit.count > 0 || q->_enqueuedOrder.count > 0) {
            candidates = [[NSMutableArray alloc] init];
            BOOL reachedSelf = NO;
            if (q->_currentExecutingCB) {
                if (q->_currentExecutingCB == cmdBuf) {
                    reachedSelf = YES;
                } else {
                    [candidates addObject:q->_currentExecutingCB];
                }
            }
            if (!reachedSelf) {
                for (NMV2CommandBuffer *other in q->_readyToSubmit) {
                    if (!other) continue;
                    if (other == cmdBuf) { reachedSelf = YES; break; }
                    [candidates addObject:other];
                }
            }
            if (!reachedSelf) {
                for (NMV2CommandBuffer *other in q->_enqueuedOrder) {
                    if (!other) continue;
                    if (other == cmdBuf) break;
                    [candidates addObject:other];
                }
            }
        }
        [q->_queueCond unlock];

        NSMutableArray<NMV2CommandBuffer *> *writers = nil;
        for (NMV2CommandBuffer *other in candidates) {
            if (nm_v2_cb_has_write_to_buffer(st, other, buf, offset, (uint64_t)copyBytes)) {
                if (!writers) writers = [[NSMutableArray alloc] init];
                [writers addObject:other];
            }
        }
        if (writers.count > 0) {
            const BOOL onActiveSubmit = (tNMV2ActiveSubmitQueue == (__bridge const void *)q);
            const BOOL onSubmitQ = [q _isOnSubmitQueue];
            for (;;) {
                NMV2CommandBuffer *takeOverTarget = nil;
                BOOL allDone = YES;
                [q->_queueCond lock];
                BOOL canWait = !onActiveSubmit && !onSubmitQ && (q->_pendingEventWaitSubmitCount == 0u);
                for (NMV2CommandBuffer *w in writers) {
                    const BOOL stillPending = (q->_currentExecutingCB == w) ||
                                              [q->_readyToSubmit containsObject:w] ||
                                              [q->_enqueuedOrder containsObject:w];
                    if (stillPending) {
                        allDone = NO;
                        if (!w->_committedFlag || !w->_queuedForSubmit) {
                            canWait = NO;
                        } else if (onSubmitQ && !onActiveSubmit && q->_pendingEventWaitSubmitCount == 0u &&
                                   [q->_readyToSubmit containsObject:w]) {
                            takeOverTarget = w;
                        }
                    }
                }
                if (allDone) {
                    [q->_queueCond unlock];
                    break;
                }
                if (takeOverTarget) {
                    // Caller on `commitQueue` (`_submitQueue`) can safely take over ready non-wait
                    // predecessor writers inline rather than failing valid UBO staging!
                    [q->_queueCond unlock];
                    [q _takeOverReadyOnSubmitQueueUpTo:takeOverTarget];
                    continue;
                }
                if (!canWait) {
                    [q->_queueCond unlock];
                    needsDeferredStage = YES;
                    break;
                }
                q->_queueCondWaiters += 1u;
                [q->_queueCond wait];
                q->_queueCondWaiters -= 1u;
                [q->_queueCond unlock];
            }
        }
        // #510 P1 #4: NEVER block the encode thread on cross-queue `_shadowCond` waits (another
        // queue's writer could be behind an uncommitted predecessor on this thread)! Defer to
        // GPU blit or submit-time `NMV2DeferredUboCopy` instead!
        if (!needsDeferredStage && buf->_physRange.byteExtent > 0ULL) {
            NMV2PhysRange uboRange{};
            if (nm_v2_buffer_sub_phys_range(buf, offset, (uint64_t)copyBytes, &uboRange) &&
                [st _hasPendingShadowWritebackOverlappingRange:uboRange]) {
                needsDeferredStage = YES;
            }
        }
    }
    if (writtenInSameCB || needsDeferredStage) {
        // Path 1: Dword-aligned GPU buffer blit (CP_MEMCPY).
        // - Outside a render pass: emit directly at the tail of the current batch.
        // - Inside an active render pass when `buf` was written in this same batch OR is a
        //   Private buffer (no CPU mapping): insert `BlitCopyBuffer` strictly BEFORE the active
        //   `BeginPass` so 3D/GMEM pass state and pre-pass producer ordering remain intact.
        const BOOL usePrePassGpuBlit = inRenderPass && (writtenInCurrentBatch || isPrivateNoCpuPtr);
        if ((!inRenderPass || usePrePassGpuBlit) && cmdBuf && cmdBuf->_batch &&
            (offset & 3ULL) == 0ULL && (copyBytes & 3u) == 0u) {
            std::vector<NMV2CmdPhysAccess> uboAcc;
            nm_v2_append_buffer_subrange_access(uboAcc, buf, offset, (uint64_t)copyBytes, NO);
            if (![cmdBuf _recordCommandAccesses:uboAcc allowSplit:NO outDidSplit:nullptr]) {
                return NM_EMIT_ERR_INVALID_ARGUMENT;
            }
            NMV2TransientBO *gpuStage = nm_v2_alloc_pooled_staging_bo(
                device, nullptr, 0, allocBytes, NO);
            if (!gpuStage || gpuStage->_res.gpu_va == 0ULL) {
                return NM_EMIT_ERR_INVALID_ARGUMENT;
            }
            const int32_t brc = usePrePassGpuBlit
                ? nm_v2_batch_blit_copy_buffer_before_active_pass(
                      cmdBuf->_batch,
                      buf->_res.token_id, buf->_res.token_generation,
                      buf->_res.token_kind, buf->_res.token_flags, offset,
                      gpuStage->_res.token_id, gpuStage->_res.token_generation,
                      gpuStage->_res.token_kind, gpuStage->_res.token_flags, 0ULL,
                      (uint64_t)copyBytes)
                : nm_v2_batch_blit_copy_buffer(
                      cmdBuf->_batch,
                      buf->_res.token_id, buf->_res.token_generation,
                      buf->_res.token_kind, buf->_res.token_flags, offset,
                      gpuStage->_res.token_id, gpuStage->_res.token_generation,
                      gpuStage->_res.token_kind, gpuStage->_res.token_flags, 0ULL,
                      (uint64_t)copyBytes);
            if (brc != NM_V2_OK) {
                return NM_EMIT_ERR_INVALID_ARGUMENT;
            }
            NMV2_LOCK(cmdBuf) {
                [cmdBuf->_retainedObjects addObject:gpuStage];
            }
            cmdBuf->_hasGpuCommands = YES;
            *outBoundRes = gpuStage->_res;
            if (outBoundOffset) *outBoundOffset = 0ULL;
            return nm_v2_pack_ubo_descriptor(gpuStage->_res.gpu_va, (uint64_t)copyBytes, outSlotDwords);
        }
        // Path 2 (#510 P1 #4/#5/#8): Inside a render pass (or sub-dword alignment) when `buf` was NOT
        // written in the CURRENT unsealed batch -> allocate a standalone staging BO and defer the CPU
        // copy until submit time strictly AFTER event waits, prior segments, and shadow sync!
        if (!writtenInCurrentBatch && cmdBuf && cmdBuf->_batch && buf->_res.cpu_ptr) {
            std::vector<NMV2CmdPhysAccess> uboAcc;
            nm_v2_append_buffer_subrange_access(uboAcc, buf, offset, (uint64_t)copyBytes, NO);
            if (![cmdBuf _recordCommandAccesses:uboAcc allowSplit:NO outDidSplit:nullptr]) {
                return NM_EMIT_ERR_INVALID_ARGUMENT;
            }
            NMV2TransientBO *deferredStage = nm_v2_alloc_pooled_staging_bo(
                device, nullptr, 0, allocBytes, YES);
            if (!deferredStage || !deferredStage->_res.cpu_ptr || deferredStage->_res.gpu_va == 0ULL) {
                return NM_EMIT_ERR_INVALID_ARGUMENT;
            }
            NMV2DeferredUboCopy *dc = [[NMV2DeferredUboCopy alloc] init];
            dc->_srcBuf = buf;
            dc->_srcOff = offset;
            dc->_dstBo = deferredStage;
            dc->_copyBytes = copyBytes;
            NMV2_LOCK(cmdBuf) {
                if (!cmdBuf->_curBatchDeferredUboCopies) {
                    cmdBuf->_curBatchDeferredUboCopies = [[NSMutableArray alloc] init];
                }
                [cmdBuf->_curBatchDeferredUboCopies addObject:dc];
                [cmdBuf->_retainedObjects addObject:deferredStage];
                [cmdBuf->_retainedObjects addObject:buf];
            }
            *outBoundRes = deferredStage->_res;
            if (outBoundOffset) *outBoundOffset = 0ULL;
            return nm_v2_pack_ubo_descriptor(deferredStage->_res.gpu_va, (uint64_t)copyBytes, outSlotDwords);
        }
        // Inside an open render pass where `buf` was written in THIS SAME batch, we cannot safely
        // CPU-read bytes not yet executed by GPU.
        return NM_EMIT_ERR_INVALID_ALIGNMENT;
    }
    // #510 P5-11: All aliasable (`_physRange.byteExtent > 0`) buffers already took the deferred
    // path above (`cmdBuf != nil`), so this fast path only runs for non-aliasable Metal uniform buffers!
    // Metal makes CPU writes to a shared buffer that happen before -commit visible to the GPU, and UI
    // batchers fill vertex/uniform data after encoding the draw. So only reserve the staging slice here
    // and copy the bytes at -commit (`-_runCommitTimeUboCopies`, which also waits out GPU-dirty sources).
    static std::atomic<uint32_t> sUnalignedUboLogs{0};
    if (sUnalignedUboLogs.fetch_add(1u, std::memory_order_relaxed) < 4u) {
        nm_v2_diag_logf("unaligned constant buffer staged at commit: offset=%llu bound=%llu copy=%zu%s",
                        (unsigned long long)offset, (unsigned long long)sz, copyBytes,
                        (uint64_t)copyBytes < sz ? " (truncated to 256 KiB)" : "");
    }
    uint64_t stageOff = 0ULL;
    NMV2TransientBO *staged = [cmdBuf _allocDataArenaSlice:nullptr
                                                   byteLen:0
                                                allocBytes:allocBytes
                                                 outOffset:&stageOff];
    if (!staged || staged->_res.gpu_va == 0ULL || !staged->_res.cpu_ptr) {
        return NM_EMIT_ERR_INVALID_ARGUMENT;
    }
    NMV2DeferredUboCopy *commitCopy = [[NMV2DeferredUboCopy alloc] init];
    commitCopy->_srcBuf = buf;
    commitCopy->_srcOff = offset;
    commitCopy->_dstBo = staged;
    commitCopy->_dstOff = stageOff;
    commitCopy->_copyBytes = copyBytes;
    NMV2_LOCK(cmdBuf) {
        if (!cmdBuf->_commitTimeUboCopies) {
            cmdBuf->_commitTimeUboCopies = [[NSMutableArray alloc] init];
        }
        [cmdBuf->_commitTimeUboCopies addObject:commitCopy];
        [cmdBuf->_retainedObjects addObject:buf];
    }
    *outBoundRes = staged->_res;
    if (outBoundOffset) *outBoundOffset = stageOff;
    return nm_v2_pack_ubo_descriptor(staged->_res.gpu_va + stageOff, (uint64_t)copyBytes, outSlotDwords);
}

// Collect resolved NMV2Function linked entries + SHA-256 hashes + missing count (Contract 7).
// Walks functions, binaryFunctions, privateFunctions, then groups in sorted key order (NSDictionary
// order is arbitrary), then every function of each preloaded library (NMV2DynamicLibrary or
// NMV2Library) in name order. A function reached twice -- the same object, or the same bitcode function
// under the same symbol and constants -- counts once, so the hashes that key pipeline caches do not

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

// ============================================================================
// Dynamic _MTLDevice Subclass Methods (WindowServer / CoreAnimation / MPS SPIs)
// ============================================================================
static BOOL nm_v2_resolve_iogpu_instance_method(id cls, SEL, SEL selector) {
    return nm_v2_resolve_ref_instance_method((Class)cls, selector, "IOGPUMetalDevice");
}

static Class nm_v2_metal_device_class(void);
NMV2_PRIVATE Class nm_v2_device_superclass(void) {
    Class devCls = nm_v2_metal_device_class();
    return devCls ? class_getSuperclass(devCls) : Nil;
}

// iceland NMUP7 (0051): on gen8 (A830 / A840) every device answer upstream bd92010 changed keeps its f884d7e
// value; other chips keep upstream's. bd92010 answers YES / Tier 2 / more for: argument buffers (Tier 2, 2048
// samplers), shader barycentric coordinates, MTLGPUFamilyMetal3 (by default), extended XR10 and YUV formats,
// and a 5.5 GiB working set on >9 GiB devices. None is backed on the A840: air-to-nir has no lowering for the
// barycentric-coordinate fragment input; the Tier-2 argument-buffer path (NM_AIR_FLAG_TIER2_ARGBUF, tier-2
// texture / sampler heaps on bindless sets 2 and 3) was opt-in (NATIVE_METAL_TIER2_ARGBUF=1) and has not run on
// the A840, and argumentBuffersSupport also picks that compile flag; Metal 3 implies both and mesh shaders
// (supportsMeshShaders is NO); the XR10 formats have a size entry but no hardware format
// (nm_v2_map_mtl_pixel_format); no YUV format was added; the working-set figure is upstream's for its 16 GB
// OPD2404. The per-process switches stay: NATIVE_METAL_TIER2_ARGBUF=1, NM_V2_ENABLE_METAL3_FAMILY=1,
// NATIVE_METAL_WORKING_SET_MB.
static inline BOOL nm_v2_device_is_gen8(id device) {
    NMV2DeviceState *st = nm_v2_state(device);
    return (st && nm_chip_is_gen8(st->_devInfo.chip_id) != 0) ? YES : NO;
}
// f884d7e had no method of its own for some getters; the device class's superclass answered them.
static BOOL nm_v2_device_superclass_bool(id device, SEL sel) {
    Class superCls = nm_v2_device_superclass();
    if (!superCls || ![superCls instancesRespondToSelector:sel]) return NO;
    struct objc_super sup = { device, superCls };
    return ((BOOL (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, sel);
}

@implementation NMV2DeviceMethods

- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == sel_registerName("targetDeviceInfo")) return NO;
    Class superCls = nm_v2_device_superclass();
    struct objc_super sup = { self, superCls };
    return ((BOOL (*)(struct objc_super *, SEL, SEL))objc_msgSendSuper)(
        &sup, @selector(respondsToSelector:), selector);
}

- (io_service_t)acceleratorPort {
    NMV2DeviceState *st = nm_v2_state(self);
    return st ? st->_acceleratorPort : 0;
}
- (void)_setAcceleratorService:(id)service {
    NMV2DeviceState *st = nm_v2_state(self);
    if (st) st->_acceleratorService = service;
}
- (void)_setDeviceWrapper:(id)wrapper {
    NMV2DeviceState *st = nm_v2_state(self);
    if (st) st->_deviceWrapper = wrapper;
}
- (id)_deviceWrapper {
    NMV2DeviceState *st = nm_v2_state(self);
    id w = st ? st->_deviceWrapper : nil;
    return w ? w : self;
}

- (NSString *)name {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_chip_identity(st ? st->_devInfo.chip_id : 0u).name;
}
- (uint64_t)registryID {
    NMV2DeviceState *st = nm_v2_state(self);
    return st ? st->_registryID : (uint64_t)NM_ADRENO740_CHIP_ID;
}
- (BOOL)isBuiltIn { return YES; }
- (BOOL)isSystemDefaultDevice { return YES; }
- (BOOL)isLowPower { return NO; }
- (BOOL)isHeadless { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
// Depth24Stencil8 (MTLPixelFormatDepth24Unorm_Stencil8): gen8 only, NM_A840_D24S8. The A840's
// Turnip props carry has_z24uint_s8uint (a7xx_base, freedreno_devices.py:809 inherited at :1596-1604),
// so the tu_image.cc:405-426 sampling caveat does not apply: stencil-aspect sampling through
// FMT6_Z24_UINT_S8_UINT (NM_FMT_X24S8_UINT views) is UBWC-compatible and MSAA is allowed. The format
// itself stays on the packed TILED_6_3 plane in this batch (no UBWC depth for D24S8).
- (BOOL)isDepth24Stencil8PixelFormatSupported {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_d24s8_enabled(st ? st->_devInfo.chip_id : 0u);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)textureType
                             pixelFormat:(MTLPixelFormat)pixelFormat
                             sampleCount:(NSUInteger)sampleCount {
    (void)textureType; (void)pixelFormat; (void)sampleCount;
    return MTLSizeMake(0, 0, 0);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)textureType
                             pixelFormat:(MTLPixelFormat)pixelFormat
                             sampleCount:(NSUInteger)sampleCount
                          sparsePageSize:(MTLSparsePageSize)sparsePageSize {
    (void)textureType; (void)pixelFormat; (void)sampleCount; (void)sparsePageSize;
    return MTLSizeMake(0, 0, 0);
}
- (BOOL)supportPriorityBand { return NO; }
- (BOOL)supportsBackgroundAppRole { return NO; }
- (BOOL)isSlotted { return NO; }
- (BOOL)supportsResourceDetachBacking { return NO; }
- (BOOL)supportsVertexAmplification { return NO; }
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count { return count == 1; }
- (uint64_t)maxTransferRate { return 0; }
- (uint64_t)location { return 0; }
- (uint64_t)locationNumber { return 0; }
- (uint64_t)peerGroupID { return 0; }
- (uint32_t)peerIndex { return 0; }
- (uint32_t)peerCount { return 1; }
- (uint64_t)dedicatedMemorySize { return 0; }
- (uint32_t)hwResourcePoolCount { return 0; }
- (uint64_t)cmdBufArgsSize { return 48; }
// Report MTLFeatureProfileMac2 (10002) + vendor metadata so Apple's _MTLDevice
// MTLCompilerService XPC compiles live MSL -> AIR bitcode cleanly without m2v (#197).
- (uint64_t)featureProfile { return 10002; }
- (NSString *)productName {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_chip_identity(st ? st->_devInfo.chip_id : 0u).productName;
}
- (NSString *)vendorName { return @"Qualcomm (NVIDIA-compat)"; }
- (id)newGLDrawable {
    return [[NMV2GLDrawable alloc] initWithDevice:self];
}
- (int)getSurfaceMode:(uint64_t *)mode width:(uint32_t *)width height:(uint32_t *)height forId:(uint32_t)sid {
    NMV2DeviceState *st = nm_v2_state(self);
    if (st && st->_usesGpuAbiV16) return nm_v2_gl_window(st, sid, mode, width, height);
    io_connect_t conn = nm_v2_device_gl_connect(st);
    if (!conn) return (int)kIOReturnNotReady;
    const uint64_t inSid = (uint64_t)sid;
    uint64_t out[4] = {};
    uint32_t outCnt = 4u;
    const kern_return_t kr = IOConnectCallScalarMethod(conn, kNMV2GlSelBrokerQuery, &inSid, 1u, out, &outCnt);
    if (kr != KERN_SUCCESS) return (int)kr;
    if (outCnt < 4u || out[0] == 0ULL) return (int)kIOReturnNotFound;
    if (width) *width = (uint32_t)out[1];
    if (height) *height = (uint32_t)out[2];
    if (mode) *mode = out[3];
    return 0;
}
- (void)setCommandDataCorruptModeSPI:(NSUInteger)mode { (void)mode; }
- (void)setQosLevel:(NSUInteger)level { (void)level; }
- (NSString *)familyName {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_chip_identity(st ? st->_devInfo.chip_id : 0u).familyName;
}
- (BOOL)supportsFeatureSet:(NSUInteger)featureSet {
    // Match Apple / Turnip feature-set mapping: iOS_GPUFamily1_v1 (0) .. iOS_GPUFamily5_v1 (16)
    // delegate to supportsFamily:Apple1..5 so QuartzCore / CoreImage feature-set probes stay
    // consistent with supportsFamily:MTLGPUFamilyApple1..3 on Gen8.
    static const uint8_t kIosFamilies[17] = {1,2, 1,2,3, 1,2,3, 1,2,3,4, 1,2,3,4,5};
    if (featureSet < sizeof(kIosFamilies)) {
        return [self supportsFamily:(MTLGPUFamily)(MTLGPUFamilyApple1 + kIosFamilies[featureSet] - 1)];
    }
    switch (featureSet) {
        case 10000: case 10001: case 10003: case 10004: case 10005:
            return [self supportsFamily:MTLGPUFamilyMac2];
        case 10002:
            return [self readWriteTextureSupport] >= MTLReadWriteTextureTier2;
        default:
            return NO;
    }
}
- (BOOL)deviceSupportsFeatureSet:(NSUInteger)featureSet {
    return [self supportsFeatureSet:featureSet];
}
- (BOOL)deviceOrFeatureProfileSupportsFeatureSet:(NSUInteger)featureSet {
    return [self supportsFeatureSet:featureSet];
}
- (BOOL)supportsSampleCount:(NSUInteger)sampleCount {
    return [self supportsTextureSampleCount:sampleCount];
}
- (BOOL)supportsPrimitiveType:(MTLPrimitiveType)primitiveType {
    return (primitiveType <= MTLPrimitiveTypeTriangleStrip);
}
- (BOOL)supportsCounterSampling:(MTLCounterSamplingPoint)samplingPoint {
    (void)samplingPoint;
    return NO;
}
- (BOOL)supportsRasterizationRateMapWithLayerCount:(NSUInteger)layerCount {
    (void)layerCount;
    return NO;
}
- (void)getDefaultSamplePositions:(MTLSamplePosition *)positions count:(NSUInteger)count {
    if (!positions || count == 0) return;
    if (count == 1) {
        positions[0] = MTLSamplePositionMake(0.5f, 0.5f);
    } else if (count == 2) {
        positions[0] = MTLSamplePositionMake(0.75f, 0.75f);
        positions[1] = MTLSamplePositionMake(0.25f, 0.25f);
    } else if (count == 4) {
        positions[0] = MTLSamplePositionMake(0.375f, 0.125f);
        positions[1] = MTLSamplePositionMake(0.875f, 0.375f);
        positions[2] = MTLSamplePositionMake(0.125f, 0.625f);
        positions[3] = MTLSamplePositionMake(0.625f, 0.875f);
    } else {
        for (NSUInteger i = 0; i < count; ++i) {
            positions[i] = MTLSamplePositionMake(0.5f, 0.5f);
        }
    }
}
- (void)sampleTimestamps:(MTLTimestamp *)cpuTimestamp gpuTimestamp:(MTLTimestamp *)gpuTimestamp {
    const uint64_t ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (cpuTimestamp) *cpuTimestamp = (MTLTimestamp)ns;
    if (gpuTimestamp) *gpuTimestamp = (MTLTimestamp)ns;
}
// CRITICAL non-zero linear/IOSurface alignment SPIs: SkyLight/QuartzCore/CoreImage divide by
// iosurfaceReadOnlyTextureAlignmentBytes (0 causes SIGFPE crash).
// nm03 P0-1: macOS IconRendering / CoreImage allocate small IOSurfaces aligned to 16B
// (matching upstream AdrenoMetal@e0d8c3c). Keep ONLY the two IOSurface texture alignment
// SPIs at 16 (backed by transparent 64B-pitched shadow BOs strictly when bpr/offset
// fails Adreno 740 64B alignment, keeping 100% zero-copy direct import for all 64B-aligned
// WindowServer/CoreAnimation surfaces and keeping all non-IOSurface linear SPIs at 64B).
- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes { return 16; }
- (NSUInteger)iosurfaceTextureAlignmentBytes { return 16; }
- (NSUInteger)linearTextureAlignmentBytes { return 64; }
- (NSUInteger)deviceLinearTextureAlignmentBytes { return 64; }
- (NSUInteger)deviceLinearReadOnlyTextureAlignmentBytes { return 64; }
- (NSUInteger)linearTextureArrayAlignmentBytes { return 64; }
- (NSUInteger)linearTextureArrayAlignmentSlice { return 64; }
- (NSUInteger)minBufferNoCopyAlignmentBytes { return 4096; }
- (NSUInteger)minConstantBufferAlignmentBytes { return 64; }
- (NSUInteger)minLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format {
    return [self minimumLinearTextureAlignmentForPixelFormat:format];
}
- (NSUInteger)minLinearTextureBaseAddressAlignmentForDescriptor:(MTLTextureDescriptor *)desc {
    (void)desc;
    return 64;
}
- (NSUInteger)minLinearTexturePitchAlignmentForDescriptor:(MTLTextureDescriptor *)desc
                                         mustMatchExactly:(NSUInteger *)mustMatchExactly {
    (void)desc;
    if (mustMatchExactly) *mustMatchExactly = 0;
    return 64;
}
// Explicit A740 hardware limits & honest capabilities (Contract 7).
- (NSUInteger)maxColorAttachments { return 8; }
- (NSUInteger)maxFramebufferStorageBits { return 512; }
- (NSUInteger)maxVertexBuffers { return kNMV2MaxComputeBufferSlots; }
- (NSUInteger)maxFragmentBuffers { return kNMV2MaxComputeBufferSlots; }
- (NSUInteger)maxComputeBuffers { return kNMV2MaxComputeBufferSlots; }
- (NSUInteger)maxVertexTextures { return kNMV2MaxTextureSlots; }
- (NSUInteger)maxFragmentTextures { return kNMV2MaxTextureSlots; }
- (NSUInteger)maxComputeTextures { return kNMV2MaxTextureSlots; }
- (NSUInteger)maxVertexSamplers { return kNMV2MaxSamplerSlots; }
- (NSUInteger)maxFragmentSamplers { return kNMV2MaxSamplerSlots; }
- (NSUInteger)maxComputeSamplers { return kNMV2MaxSamplerSlots; }
- (NSUInteger)maxVertexInlineDataSize { return 4096; }
- (NSUInteger)maxFragmentInlineDataSize { return 4096; }
- (NSUInteger)maxComputeInlineDataSize { return 4096; }
- (NSUInteger)maxVertexAttributes { return kNMV2MaxVertexAttrs; }
- (NSUInteger)maxInterpolants { return 32; }
- (NSUInteger)maxInterpolatedComponents { return 128; }
- (NSUInteger)maxViewportCount { return kNMV2MaxViewports; }
- (NSUInteger)maxTextureWidth1D { return 16384; }
- (NSUInteger)maxTextureWidth2D { return 16384; }
- (NSUInteger)maxTextureHeight2D { return 16384; }
- (NSUInteger)maxTextureDimensionCube { return 16384; }
- (NSUInteger)maxTextureWidth3D { return 2048; }
- (NSUInteger)maxTextureHeight3D { return 2048; }
- (NSUInteger)maxTextureDepth3D { return 2048; }
- (NSUInteger)maxTextureLayers { return 2048; }
- (NSUInteger)maxTextureBufferWidth { return 65536; }
- (NSUInteger)maxTotalComputeThreadsPerThreadgroup { return 1024; }
- (NSUInteger)maxComputeThreadgroupMemory { return 32768; }
- (NSUInteger)maxComputeThreadgroupMemoryAlignmentBytes { return 16; }
- (NSUInteger)maxConstantBufferArguments { return kNMV2MaxComputeBufferSlots; }
- (NSUInteger)maxFunctionConstantIndices { return 65536; }
- (NSUInteger)maxVertexAmplificationCount { return 1; }
- (NSUInteger)maxVertexAmplificationFactor { return 1; }
- (NSUInteger)maxTessellationFactor { return kNMV2MaxTessellationFactor; }
- (NSUInteger)maxCustomSamplePositions { return 0; }
- (float)maxLineWidth { return NM_GL_MAX_LINE_WIDTH; }
- (float)maxPointSize { return 511.0f; }
- (NSUInteger)commandQueueLimit { return 64; }
- (NSUInteger)currentCommandQueueCount { return 1; }
- (NSInteger)defaultTextureWriteRoundingMode { return 0; }
- (NSUInteger)bufferRobustnessSupport { return 0; }
- (NSUInteger)sparseTexturesSupport { return 0; }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier2; }
- (MTLArgumentBuffersTier)argumentBuffersSupport {
    const int8_t e = nm_v2_cfg()->tier2_argbuf_env;
    if (e >= 0) {
        return e ? MTLArgumentBuffersTier2 : MTLArgumentBuffersTier1;
    }
    return (nm_v2_device_chip_id(self) == NM_ADRENO840_CHIP_ID) ? MTLArgumentBuffersTier1 : MTLArgumentBuffersTier2;
}
- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)areBarycentricCoordsSupported { return nm_v2_device_is_gen8(self) ? NO : YES; }
- (BOOL)supportsShaderBarycentricCoordinates { return nm_v2_device_is_gen8(self) ? NO : YES; }
- (BOOL)supportsPullModelInterpolation { return NO; }
- (BOOL)supportsDynamicLibraries { return NO; }
- (BOOL)supportsRenderDynamicLibraries { return NO; }
- (BOOL)supportsRaytracing { return NO; }
- (BOOL)supportsRaytracingFromRender { return NO; }
- (BOOL)supportsFunctionPointers { return NO; }
- (BOOL)supportsFunctionPointersFromRender { return NO; }
- (BOOL)supportsPrimitiveMotionBlur { return NO; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (BOOL)isFloat32FilteringSupported { return YES; }
- (BOOL)supports32BitMSAA { return YES; }
- (BOOL)isMsaa32bSupported { return YES; }
- (BOOL)supportsQueryTextureLOD { return YES; }
- (BOOL)supportsBCTextureCompression { return YES; }
- (BOOL)isBCTextureCompressionSupported { return YES; }
// ASTC LDR/sRGB/HDR (all 14 block sizes): gen8 only, NM_A840_ASTC. Turnip exposes ASTC HDR on
// the A840 (has_astc_hdr from a7xx_base, freedreno_devices.py:791, inherited :1596-1604; formats
// fd6_format_table.c:331-374). ETC2/EAC has no device answer selector; its flip is the creation
// gate (NM_A840_ETC2) only.
- (BOOL)supportsASTCTextureCompression {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_astc_enabled(st ? st->_devInfo.chip_id : 0u);
}
- (BOOL)isASTCPixelFormatsSupported {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_astc_enabled(st ? st->_devInfo.chip_id : 0u);
}
- (BOOL)supportsMeshShaders { return NO; }
- (BOOL)supportsTileShaders { return NO; }
- (BOOL)supportsImageBlocks { return NO; }
// Framebuffer fetch ([[color(0..7)]] -> bindless slots 192..199 + pass_has_self_feedback SYSMEM
// demotion + FLUSH_PER_OVERLAP_AND_OVERWRITE + CCU/UCHE coherency barrier) is wired in NativeAdrenoMetalV2.
// macOS 27.3 QuartzCore and RenderBox rely on both supportsProgrammableBlending and isFramebufferReadSupported
// returning YES for continuous-corner masks and generic fallback blending.
- (BOOL)supportsProgrammableBlending { return YES; }
- (BOOL)isFramebufferReadSupported { return YES; }
// Contract 7 honest reporting (Stage B Run #7): Adreno 740 Sysmem fallback requires DDR backing,
// so we do not claim zero-DDR Apple-TBDR memoryless render targets (matches Mac2 GPUs &
// isMemorylessRender == NO, prevents SkyLight MetalContext::StartComposite AddMemorylessTarget
// from allocating 50 MiB RGBA16F MRT1 targets per composite and shrinking GMEM tile area 3x).
// Explicit MTLStorageModeMemoryless textures remain fully supported if requested directly.
- (BOOL)supportsMemorylessRenderTargets {
    // Gen8: enable by default for non-WindowServer processes (backed by zero-DDR virtual memoryless
    // tokens + A830 HW VSC binning) so QuartzCore CA::CG::fill_path takes GPU CA::OGL::PathFiller
    // instead of CPU CA::OGL::Shape::fill_sc_path. Override: NM_A830_MEMORYLESS_RT=0/1.
    if (nm_v2_device_is_gen8(self)) {
        static const BOOL sEnableMemless = []() {
            const int8_t e = nm_v2_cfg()->memoryless_rt_env;
            if (e >= 0) {
                return e ? YES : NO;
            }
            const char *prog = getprogname();
            return (prog && strcmp(prog, "WindowServer") == 0) ? NO : YES;
        }();
        return sEnableMemless;
    }
    return NO;
}
- (BOOL)supportsPlacementHeaps { return YES; }
- (BOOL)isPlacementHeapSupported { return YES; }
- (BOOL)supportsResourceHeaps { return YES; }
- (BOOL)supportsSharedStorageHeapResources { return YES; }
- (BOOL)supportsSharedStorageTextures { return YES; }
- (BOOL)supportsRenderToLinearTextures { return YES; }
- (BOOL)supportsBufferlessClientStorageTexture { return NO; }
- (BOOL)supportsLinearTextureFromSharedBuffer { return YES; }
- (BOOL)supportsLinearTexture2DArray { return YES; }
- (BOOL)supports2DLinearTexArraySPI { return YES; }
- (BOOL)supportsTextureSwizzle { return YES; }
- (BOOL)supportsSRGBwrites { return YES; }
- (BOOL)supportsBGR10A2 { return YES; }
// BGR10_XR{,_sRGB} are mapped on gen8 (NM_A840_XR10, Mesa fd6_format_table.c:211), but
// BGRA10_XR{,_sRGB} have no Turnip fd6 hw format (64-bit 10-bit), so the extended-XR10 answer
// stays the superclass answer on gen8 rather than claiming both.
- (BOOL)supportsExtendedXR10Formats {
    if (nm_v2_device_is_gen8(self)) {
        // Match Turnip (NativeBridgeMetalFrontend.mm:7439): hide XR10 from WindowServer alone
        // (8-bit BGRX scanout), but advertise YES to apps (e.g. WeatherUI CLKUIMetalQuadView)
        // when Apple3 + NM_A840_XR10 are enabled so CAMetalLayer accepts BGR10_XR.
        const char *prog = getprogname();
        if (prog && strcmp(prog, "WindowServer") == 0) return NO;
        NMV2DeviceState *st = nm_v2_state(self);
        if (nm_v2_a840_xr10_enabled(st ? st->_devInfo.chip_id : 0u) &&
            [self supportsFamily:MTLGPUFamilyApple3]) {
            return YES;
        }
        return nm_v2_device_superclass_bool(self, _cmd);
    }
    return YES;
}
// iceland NMF3 (NM_A840_YUV): the biplanar path is live on every chip (IOSurface fourccs
// '420v'/'420f' -> NM_FMT_YCBCR_420V/420F, 'x420'/'xf20' -> NM_FMT_YCBCR_P010 with R16/RG16
// plane views; newTextureWithDescriptor:iosurface:plane:). On gen8 with the switch on the
// extended answer follows exactly that mapped set (the 10-bit formats ride the P010 planes);
// =0 (and A7XX) keep the answers at 24f03b2. Owned (non-IOSurface) multi-plane allocation
// stays unsupported and fail-closed, as at HEAD.
- (BOOL)supportsExtendedYUVFormats {
    if (!nm_v2_device_is_gen8(self)) return YES;
    NMV2DeviceState *st = nm_v2_state(self);
    if (nm_v2_a840_yuv_enabled(st ? st->_devInfo.chip_id : 0u)) return YES;
    return nm_v2_device_superclass_bool(self, _cmd);
}
- (BOOL)supportsNonUniformThreadgroupSize { return YES; }
- (BOOL)supportsBaseVertexInstanceDrawing { return YES; }
- (BOOL)supportsIndirectDrawAndDispatch { return YES; }
- (BOOL)supportsDepthClipMode { return YES; }
- (BOOL)supportsSamplerCompareFunction { return YES; }
- (BOOL)supportsBlackOrWhiteSamplerBorderColors { return YES; }
- (BOOL)supportsReadWriteBufferArguments { return YES; }
- (BOOL)supportsReadWriteTextureArguments { return YES; }
- (BOOL)supportsReadWriteTextureArgumentsTier2 { return YES; }
- (BOOL)supportsFragmentBufferWrites { return YES; }
- (BOOL)supportsRenderMemoryBarrier { return YES; }
- (BOOL)supportsComputeMemoryBarrier { return YES; }
- (BOOL)supportsConcurrentComputeDispatch { return YES; }
- (BOOL)supportsCombinedMSAAStoreAndResolveAction { return YES; }
- (BOOL)supportsViewportAndScissorArray { return YES; }
- (BOOL)supportsArrayOfTextures { return YES; }
- (BOOL)supportsArrayOfSamplers { return YES; }
- (BOOL)supportsArgumentBuffers { return nm_v2_device_is_gen8(self) ? NO : YES; }
- (BOOL)supportsArgumentBuffersTier2 { return nm_v2_device_is_gen8(self) ? NO : YES; }
- (BOOL)supportsNativeHardwareFP16 { return YES; }
- (BOOL)supportsSIMDGroup { return YES; }
- (BOOL)supportsSIMDShufflesAndBroadcast { return YES; }
- (BOOL)supportsSIMDReduction { return YES; }
- (BOOL)supportsQuadGroup { return YES; }
- (BOOL)supportsQuadShufflesAndBroadcast { return YES; }
- (BOOL)supportsQuadReduction { return YES; }
- (BOOL)supportsInt64 { return YES; }
// iceland NMF3 (NM_A840_YUV): YES on gen8 with the switch on (the 420F/420V/P010 biplanar
// IOSurface path above); NO everywhere else, as at HEAD.
- (BOOL)supportsYCBCRFormats {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_yuv_enabled(st ? st->_devInfo.chip_id : 0u);
}
- (BOOL)supportsBufferWithIOSurface { return YES; }
- (BOOL)supportsBinaryArchives { return NO; }
- (BOOL)supportsPipelineLibraries { return NO; }
- (BOOL)supportsLargeFramebufferConfigs { return YES; }
- (BOOL)isLargeMRTSupported { return YES; }
- (BOOL)supportsRenderPassWithoutRenderTarget { return NO; }
- (BOOL)supportsLayeredRendering { return YES; }
- (BOOL)supportsFragmentOnlyEncoders { return NO; }
- (BOOL)supportsDepthBoundsTesting { return NO; }
- (BOOL)supportsSparseTextures { return NO; }
- (BOOL)supportsSparseHeaps { return NO; }
- (BOOL)supportsPlacementSparse { return NO; }
- (BOOL)supportsRasterOrderGroups { return NO; }
- (BOOL)areProgrammableSamplePositionsSupported { return NO; }
- (BOOL)supportsVariableRateRasterization { return NO; }
- (BOOL)areWritableHeapsEnabled { return NO; }
- (BOOL)areGPUAssertionsEnabled { return NO; }
- (BOOL)metalAssertionsEnabled { return NO; }
- (BOOL)requiresBFloat16Emulation { return YES; }
- (BOOL)requiresMeshShaderEmulation { return NO; }
- (BOOL)requiresRaytracingEmulation { return NO; }
- (BOOL)supportsMTL4CommandQueue { return NO; }
- (BOOL)supportsMTL4CommandAllocator { return NO; }
- (BOOL)supportsMTL4Compiler { return NO; }
- (BOOL)supportsMTL4ComputeCommandEncoder { return NO; }
- (BOOL)supportsMTL4RenderCommandEncoder { return NO; }
- (BOOL)supportsMTL4Counters { return NO; }
- (BOOL)supportsTensors { return NO; }
- (BOOL)supportsDynamicAttributeStride { return YES; }
- (BOOL)supportsSharedTextureHandles { return YES; }
- (BOOL)supportsPrimitiveRestartOverride { return YES; }
- (BOOL)supportsMirrorClampToEdgeSamplerMode { return YES; }
- (BOOL)supports32bpcMSAATextures { return YES; }
- (BOOL)supportsTexture2DMultisampleArray { return NO; }
// iceland NMF3 (NM_A840_BORDER): custom RGBA border colours on gen8 (TPL1 table slot through
// the sampler descriptor; see newSamplerStateWithDescriptor:). NO elsewhere, as at HEAD.
- (BOOL)supportsCustomBorderColor {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_border_enabled(st ? st->_devInfo.chip_id : 0u);
}
// Half-border clamp stays NO on every chip: the pinned a6xx_tex_clamp enum (REPEAT /
// CLAMP_TO_EDGE / MIRROR_REPEAT / CLAMP_TO_BORDER / MIRROR_CLAMP) has no half-border value and
// Turnip's tu6_tex_wrap maps none, so the descriptor path does not carry it distinctly.
- (BOOL)supportsSamplerAddressModeClampToHalfBorder { return NO; }
- (BOOL)supportsForceSeamsOnCubemaps { return NO; }
- (BOOL)supportsUnalignedVertexFetch { return YES; }
- (void)unloadShaderCaches {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st) return;
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropPipelines = nil;
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropStitched = nil;
    NMV2_LOCK(st) {
        if (st->_pipelineCache.count > 0u) {
            dropPipelines = st->_pipelineCache;
            st->_pipelineCache = [[NSMutableDictionary alloc] init];
        }
        if (st->_stitchedLibCache.count > 0u) {
            dropStitched = st->_stitchedLibCache;
            st->_stitchedLibCache = [[NSMutableDictionary alloc] init];
        }
    }
    dropPipelines = nil;
    dropStitched = nil;
    [st _releaseIdleShaderAndSdsSlabs];
    [st _trimExpiredOwnedTexBosAtNs:UINT64_MAX];
    [st _trimExpiredTransientBosAtNs:UINT64_MAX];
    if (st->_dev) {
        nm_v2_device_purge_pools(st->_dev);
    }
    [st _scheduleDebouncedMallocRelief];
}
- (void)kickCleanupQueue {}
- (void)updateGPUSelectionProperties {}
- (void)updateResourcePoolPurgeability {}
- (void)periodicUpdateResourcePoolPurgeability {}
- (void)cancelPeriodicUpdateResourcePoolPurgeability {}

- (NSUInteger)gpuCoreCount {
    NMV2DeviceState *st = nm_v2_state(self);
    return (st && st->_devInfo.gpu_core_count) ? st->_devInfo.gpu_core_count : 8;
}
- (uint64_t)recommendedMaxWorkingSetSize {
    static uint64_t sCapBytes = 0;
    static dispatch_once_t sCapOnce;
    dispatch_once(&sCapOnce, ^{
        const uint64_t phys = NSProcessInfo.processInfo.physicalMemory;
        const char *prog = getprogname();
        const BOOL isWs = (prog && strcmp(prog, "WindowServer") == 0);
        uint64_t defCap = 0ULL;
        if (isWs) {
            defCap = phys / 32ULL; // ~240-440 MiB (keeps CA/WindowServer working set lean)
            const uint64_t wsCap = 512ULL * 1024ULL * 1024ULL;
            if (defCap > wsCap) defCap = wsCap;
            if (defCap < 128ULL * 1024ULL * 1024ULL) defCap = 128ULL * 1024ULL * 1024ULL;
        } else if (phys <= 9ULL * 1024ULL * 1024ULL * 1024ULL) {
            defCap = phys / 4ULL;
            const uint64_t appCap = 1536ULL * 1024ULL * 1024ULL;
            if (defCap > appCap) defCap = appCap;
        } else if (nm_v2_device_is_gen8(self)) {
            // iceland NMUP7 (0051): gen8 kept f884d7e's answer, phys / 4 up to 2 GiB.
            // iceland NMF3 (NM_A840_WORKINGSET): raise toward phys / 2, capped at the kernel's
            // 4 GiB per-connection VA window ([4 GB, 8 GB) in AGXAccelerator.cpp) instead of
            // upstream's 5.5 GiB: a per-process recommendation past the window would over-promise
            // VA the connection cannot map. =0 restores the 0051 answer. The WindowServer lean
            // cap above is unchanged on every chip.
            NMV2DeviceState *st = nm_v2_state(self);
            if (nm_v2_a840_workingset_enabled(st ? st->_devInfo.chip_id : 0u)) {
                defCap = phys / 2ULL;
                const uint64_t appCap = 4096ULL * 1024ULL * 1024ULL;
                if (defCap > appCap) defCap = appCap;
            } else {
                defCap = phys / 4ULL;
                const uint64_t appCap = 2048ULL * 1024ULL * 1024ULL;
                if (defCap > appCap) defCap = appCap;
            }
        } else {
            // OPD2404 / 16 GB tablet: match verified 5.5 GiB safe wired VRAM ceiling so AAA titles
            // (e.g. CP2077) do not thrash texture streaming or evict active assets prematurely.
            defCap = phys / 2ULL;
            const uint64_t hardCap = 5632ULL * 1024ULL * 1024ULL;
            if (defCap > hardCap) defCap = hardCap;
        }
        const uint64_t mb = nm_v2_cfg()->working_set_mb;
        if (mb >= 128ULL && mb <= 12288ULL) defCap = mb * 1024ULL * 1024ULL;
        sCapBytes = defCap;
    });
    return sCapBytes;
}
- (uint64_t)sharedMemorySize {
    return [self recommendedMaxWorkingSetSize];
}
- (NSUInteger)currentAllocatedSize {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev) return 0;
    NmV2MemoryStats ms{};
    if (nm_v2_device_memory_stats(st->_dev, &ms) != NM_V2_OK) return 0;
    uint64_t pooledBytes = 0ULL;
    NMV2_LOCK_RAW(st->_ownedBoPoolLock) {
        pooledBytes += st->_idleOwnedBoBytes + st->_idleOwnedTexBoBytes;
        for (const NMV2PooledOwnedBo &e : st->_pendingOwnedBos) pooledBytes += e.allocBytes;
        for (const NMV2PooledOwnedBo &e : st->_pendingOwnedTexBos) pooledBytes += e.allocBytes;
    }
    const uint64_t live = (ms.allocated_bytes > pooledBytes) ? (ms.allocated_bytes - pooledBytes) : 0ULL;
    return (NSUInteger)live;
}
- (NSDictionary<NSString *, NSNumber *> *)nmTelemetrySnapshot {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev) return @{};
    NmV2TelemetrySnapshot snap{};
    if (nm_v2_device_get_telemetry(st->_dev, &snap) != NM_V2_OK) return @{};
    return @{
        @"gmem_pass_count": @(snap.gmem_pass_count),
        @"sysmem_pass_count": @(snap.sysmem_pass_count),
        @"ubwc_alloc_count": @(snap.ubwc_alloc_count),
        @"linear_alloc_count": @(snap.linear_alloc_count),
        @"tiled_alloc_count": @(snap.tiled_alloc_count),
        @"ubwc_pass_count": @(snap.ubwc_pass_count),
        @"cache_clean_calls": @(snap.cache_clean_calls),
        @"cache_clean_bytes": @(snap.cache_clean_bytes),
        @"cache_invalidate_calls": @(snap.cache_invalidate_calls),
        @"cache_invalidate_bytes": @(snap.cache_invalidate_bytes),
        @"submit_count": @(snap.submit_count),
        @"completed_count": @(snap.completed_count),
        @"last_submit_ns": @(snap.last_submit_ns),
        @"last_complete_ns": @(snap.last_complete_ns),
        @"allocated_bytes": @(snap.allocated_bytes),
        @"resident_bytes": @(snap.resident_bytes),
        @"inflight_bytes": @(snap.inflight_bytes),
        @"gmem_fused_pass_count": @(snap.gmem_fused_pass_count),
        @"active_resources": @(snap.active_resources),
        @"inflight_batches": @(snap.inflight_batches),
        @"elided_empty": @(snap.elided_empty),
        @"direct_import_count": @(st->_diagDirectIoSurfaceImports.load(std::memory_order_relaxed)),
        @"shadow_import_attempt_count": @(st->_diagShadowImportAttempts.load(std::memory_order_relaxed)),
        @"shadow_import_fail_count": @(st->_diagShadowImportFails.load(std::memory_order_relaxed)),
        @"shadow_alloc_count": @(st->_diagShadowAllocCount.load(std::memory_order_relaxed)),
        @"shadow_hit_count": @(st->_diagShadowHitCount.load(std::memory_order_relaxed)),
        @"shadow_alloc_bytes": @(st->_diagShadowAllocBytes.load(std::memory_order_relaxed)),
        @"shadow_upload_count": @(st->_diagShadowUploadCount.load(std::memory_order_relaxed)),
        @"shadow_writeback_count": @(st->_diagShadowWritebackCount.load(std::memory_order_relaxed)),
        @"inline_submit_count": @(st->_diagInlineSubmitCount.load(std::memory_order_relaxed)),
        @"queued_submit_count": @(st->_diagQueuedSubmitCount.load(std::memory_order_relaxed)),
        @"nocopy_root_hits": @(st->_diagNoCopyRootHits.load(std::memory_order_relaxed)),
        @"nocopy_root_misses": @(st->_diagNoCopyRootMisses.load(std::memory_order_relaxed)),
        @"small_buf_slab_allocs": @(st->_diagSmallBufSlabAllocs.load(std::memory_order_relaxed)),
        @"small_buf_slice_allocs": @(st->_diagSmallBufSliceAllocs.load(std::memory_order_relaxed)),
        @"small_buf_deferred_frees": @(st->_diagSmallBufDeferredFrees.load(std::memory_order_relaxed)),
        @"shader_slab_allocs": @(st->_diagShaderSlabAllocs.load(std::memory_order_relaxed)),
        @"shader_slice_allocs": @(st->_diagShaderSliceAllocs.load(std::memory_order_relaxed)),
    };
}
- (void)nmResetTelemetry {
    NMV2DeviceState *st = nm_v2_state(self);
    if (st && st->_dev) {
        nm_v2_device_reset_telemetry(st->_dev);
    }
    if (st) {
        st->_diagDirectIoSurfaceImports.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowImportAttempts.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowImportFails.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowAllocCount.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowHitCount.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowAllocBytes.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowUploadCount.store(0ULL, std::memory_order_relaxed);
        st->_diagShadowWritebackCount.store(0ULL, std::memory_order_relaxed);
        st->_diagInlineSubmitCount.store(0ULL, std::memory_order_relaxed);
        st->_diagQueuedSubmitCount.store(0ULL, std::memory_order_relaxed);
        st->_diagNoCopyRootHits.store(0ULL, std::memory_order_relaxed);
        st->_diagNoCopyRootMisses.store(0ULL, std::memory_order_relaxed);
        st->_diagSmallBufSlabAllocs.store(0ULL, std::memory_order_relaxed);
        st->_diagSmallBufSliceAllocs.store(0ULL, std::memory_order_relaxed);
        st->_diagSmallBufDeferredFrees.store(0ULL, std::memory_order_relaxed);
        st->_diagShaderSlabAllocs.store(0ULL, std::memory_order_relaxed);
        st->_diagShaderSliceAllocs.store(0ULL, std::memory_order_relaxed);
    }
}
- (NSUInteger)maxBufferLength {
    NMV2DeviceState *st = nm_v2_state(self);
    return (st && st->_devInfo.max_bo_bytes)
        ? (NSUInteger)st->_devInfo.max_bo_bytes
        : (512u * 1024u * 1024u);
}
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }
- (NSUInteger)maxThreadgroupMemoryLength { return 32768; }
- (BOOL)supportsFamily:(MTLGPUFamily)gpuFamily {
    switch (gpuFamily) {
        case MTLGPUFamilyApple1:
        case MTLGPUFamilyApple2:
        case MTLGPUFamilyApple3: {
            // Match Turnip's TARGET_FAMILIES on A830 (Apple1/2/3 — pre-imageblock/tile-shader,
            // which are Apple4+): Core Image requires Apple2 (CIMetalDeviceIsSupported) and
            // QuartzCore requires Apple3 to avoid 128-draw flushes and CPU software path fallback
            // (CA::OGL::Shape::FillRenderer::render_lines). Opt-out: NM_A830_DISABLE_APPLE3=1.
            if (nm_v2_device_is_gen8(self)) {
                return nm_v2_cfg()->disable_apple3 ? NO : YES;
            }
            return NO;
        }
        case MTLGPUFamilyCommon1:
        case MTLGPUFamilyCommon2:
        case MTLGPUFamilyCommon3:
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        case MTLGPUFamilyMac1:
#pragma clang diagnostic pop
        case MTLGPUFamilyMac2:
            return YES;
        case MTLGPUFamilyMetal3: {
            if (nm_v2_device_is_gen8(self)) {
                // iceland NMUP7 (0051): gen8 keeps f884d7e's answer, NO unless NM_V2_ENABLE_METAL3_FAMILY=1.
                return (nm_v2_cfg()->enable_metal3_env > 0) ? YES : NO;
            }
            // OPD2404 / Adreno 750 verified baseline advertises Metal3 by default; allow opt-out via
            // NM_V2_ENABLE_METAL3_FAMILY=0 or NM_V2_DISABLE_METAL3_FAMILY=1 for debugging.
            const NMV2RuntimeConfig *m3Cfg = nm_v2_cfg();
            if (m3Cfg->disable_metal3) return NO;
            if (m3Cfg->enable_metal3_env == 0) return NO;
            return YES;
        }
        default:
            // Honest capability reporting: do NOT claim unsupported Apple imageblock tile families.
            return NO;
    }
}

- (BOOL)supportsTextureSampleCount:(NSUInteger)sampleCount {
    // iceland NMF2 (NM_A840_MSAA8): device-level answer for 8 on gen8 with the switch on;
    // the <=64bpp format gate is enforced at texture creation (Mesa tu_formats.cc:654-657).
    return sampleCount == 1 || sampleCount == 2 || sampleCount == 4 ||
           (sampleCount == 8 && nm_v2_a840_msaa8_enabled(nm_v2_device_chip_id(self)));
}

- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format {
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)format);
    return (NSUInteger)nm_v2_required_linear_bytes_per_row(fmt, 1);
}
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format {
    return [self minimumLinearTextureAlignmentForPixelFormat:format];
}
- (NSUInteger)requiredLinearTextureBytesPerRowForDescriptor:(MTLTextureDescriptor *)desc {
    if (!desc) return 256;
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    const uint32_t samples = (uint32_t)nm_v2_effective_sample_count(desc.sampleCount, nm_v2_device_chip_id(self));
    return (NSUInteger)nm_v2_required_linear_bytes_per_row_msaa(fmt, (uint32_t)desc.width, samples);
}
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)descriptor
                isHeapOrBufferBacked:(BOOL)isHeapOrBufferBacked {
    if (!descriptor) return nil;
    return [[NMV2LinearTextureLayout alloc] initWithDescriptor:descriptor
                                          isHeapOrBufferBacked:isHeapOrBufferBacked];
}

- (id<MTLBuffer>)_newOwnedBufferWithLength:(NSUInteger)length
                              initialBytes:(const void *)pointer
                                   options:(MTLResourceOptions)options {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || length == 0) return nil;

    const BOOL wantWriteCombined =
        ((options & MTLResourceCPUCacheModeMask) == MTLResourceCPUCacheModeWriteCombined);
    const BOOL wantNoCpu =
        (!pointer && (options & MTLResourceStorageModeMask) == MTLResourceStorageModePrivate);
    const BOOL useCachedPools = (!wantWriteCombined && !wantNoCpu);

    // nm03 P0-3: Sub-allocate owned small buffers (<= 64 KiB) from 256 KiB slabs (256B aligned)
    // to eliminate BO_ALLOC kernel churn, 16 KiB page bloat, and IOConnectMapMemory64 explosion.
    if (useCachedPools && (uint64_t)length <= kNMV2SmallBufMaxAllocBytes) {
        const uint64_t allocBytes =
            ((uint64_t)length + (kNMV2SmallBufAlign - 1ULL)) & ~(kNMV2SmallBufAlign - 1ULL);
        uint64_t sliceOff = 0ULL;
        BOOL isFresh = NO;
        NMV2SmallBufferSlab *slab = [st _allocSmallBufferSliceBytes:allocBytes
                                                          outOffset:&sliceOff
                                                           outFresh:&isFresh];
        if (slab && slab->_res.token_id != 0) {
            NmV2ResourceInfo viewInfo{};
            const int32_t vrc = nm_v2_resource_create_view(
                st->_dev, slab->_res.token_id, slab->_res.token_generation,
                slab->_res.token_kind, slab->_res.token_flags,
                NM_RES_BUFFER, sliceOff, allocBytes,
                NM_FMT_NONE, (uint32_t)allocBytes, 1u, (uint32_t)allocBytes, &viewInfo);
            if (vrc == NM_V2_OK && viewInfo.token_id != 0 && viewInfo.cpu_ptr) {
                if (pointer) {
                    memcpy(viewInfo.cpu_ptr, pointer, length);
                    nm_v2_resource_mark_cpu_written(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                                    viewInfo.token_kind, viewInfo.token_flags);
                } else if (!isFresh) {
                    // Metal API contract: newBufferWithLength: MUST return zero-initialized bytes,
                    // and non-coherent owned BOs must be marked CPU-written so GPU observes zeros.
                    memset(viewInfo.cpu_ptr, 0, length);
                    nm_v2_resource_mark_cpu_written(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                                    viewInfo.token_kind, viewInfo.token_flags);
                }
                NMV2Buffer *buf = [[NMV2Buffer alloc] init];
                buf->_device = (id<MTLDevice>)self;
                buf->_backendBox = st->_backendBox;
                buf->_res = viewInfo;
                buf->_smallSlab = slab;
                buf->_smallSliceOffset = sliceOff;
                buf->_smallSliceAllocSize = allocBytes;
                buf->_length = length;
                buf->_options = options;
                return buf;
            }
            if (vrc == NM_V2_OK && viewInfo.token_id != 0) {
                nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                       viewInfo.token_kind, viewInfo.token_flags);
            }
            [st _returnSmallBufferSliceToSlab:slab offset:sliceOff size:allocBytes];
        }
    }

    // nm04a Pillar 3 + v76: Bounded 1B..4 MiB standalone owned buffer BO pool (16 KiB XNU-page
    // bucket for <=16 KiB, 64 KiB buckets for 16 KiB..4 MiB, 0-trap reuse gate, strict zero-init
    // + mark_cpu_written on reuse). Eliminates <=64 KiB kernel BO_ALLOC lock stalls with zero aliasing.
    if (useCachedPools && (uint64_t)length <= kNMV2OwnedPoolMaxSingleBytes) {
        const uint64_t bucketBytes =
            ((uint64_t)length <= kNMV2OwnedPoolMinBytes)
                ? kNMV2OwnedPoolMinBytes
                : (((uint64_t)length + (kNMV2OwnedPoolBufBucketAlign - 1ULL)) &
                   ~(kNMV2OwnedPoolBufBucketAlign - 1ULL));
        NmV2ResourceInfo info{};
        uint64_t poolEpoch = 0ULL;
        BOOL fromPool = [st _popOwnedBoForKind:NM_RES_BUFFER
                                    allocBytes:bucketBytes
                                        layout:NM_LAYOUT_LINEAR
                                   pixelFormat:NM_FMT_NONE
                                         width:0u
                                        height:0u
                                   strideBytes:0u
                                   sampleCount:1u
                                       outInfo:&info
                                      outEpoch:&poolEpoch];
        if (!fromPool) {
            poolEpoch = [st _currentOwnedBoPoolEpoch];
            int32_t allocRc = nm_v2_resource_alloc(st->_dev, NM_RES_BUFFER, bucketBytes, 4096, NM_FMT_NONE,
                                                   (uint32_t)bucketBytes, 1, (uint32_t)bucketBytes, 0, &info);
            if (allocRc != NM_V2_OK) {
                [st _reclaimGpuMemoryForAllocFailure];
                poolEpoch = [st _currentOwnedBoPoolEpoch];
                info = NmV2ResourceInfo{};
                allocRc = nm_v2_resource_alloc(st->_dev, NM_RES_BUFFER, bucketBytes, 4096, NM_FMT_NONE,
                                               (uint32_t)bucketBytes, 1, (uint32_t)bucketBytes, 0, &info);
                if (allocRc != NM_V2_OK) {
                    char errBuf[256];
                    NmV2MemoryStats ms{};
                    (void)nm_v2_device_memory_stats(st->_dev, &ms);
                    nm_v2_oslog_err("newBuffer -> nil (pooled rc=%d len=%lu bucket=%llu active=%u alloc_mb=%llu detail=%s)",
                                    allocRc, (unsigned long)length, (unsigned long long)bucketBytes,
                                    ms.active_resources, (unsigned long long)(ms.allocated_bytes >> 20),
                                    nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf)));
                    return nil;
                }
            }
        }
        if (info.cpu_ptr) {
            if (pointer) {
                memcpy(info.cpu_ptr, pointer, length);
                nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags);
            } else if (fromPool) {
                memset(info.cpu_ptr, 0, length);
                nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags);
            }
        }
        NMV2Buffer *buf = [[NMV2Buffer alloc] init];
        buf->_device = (id<MTLDevice>)self;
        buf->_backendBox = st->_backendBox;
        buf->_res = info;
        buf->_length = length;
        buf->_options = options;
        buf->_ownedPoolEpoch = poolEpoch;
        buf->_ownedPoolBucketBytes = bucketBytes;
        return buf;
    }

    NmV2ResourceInfo info{};
    const uint32_t dim32 = (uint32_t)std::min<uint64_t>((uint64_t)length, UINT32_MAX);
    int32_t allocRc = nm_v2_resource_alloc_opts(
        st->_dev, NM_RES_BUFFER, (uint64_t)length, 4096, NM_FMT_NONE, NM_LAYOUT_LINEAR,
        dim32, 1, dim32, 3u, wantWriteCombined ? 1u : 0u, wantNoCpu ? 1u : 0u, &info);
    if (allocRc != NM_V2_OK) {
        [st _reclaimGpuMemoryForAllocFailure];
        info = NmV2ResourceInfo{};
        allocRc = nm_v2_resource_alloc_opts(
            st->_dev, NM_RES_BUFFER, (uint64_t)length, 4096, NM_FMT_NONE, NM_LAYOUT_LINEAR,
            dim32, 1, dim32, 3u, wantWriteCombined ? 1u : 0u, wantNoCpu ? 1u : 0u, &info);
        if (allocRc != NM_V2_OK) {
            char errBuf[256];
            NmV2MemoryStats ms{};
            (void)nm_v2_device_memory_stats(st->_dev, &ms);
            nm_v2_oslog_err("newBuffer -> nil (large rc=%d len=%lu active=%u alloc_mb=%llu detail=%s)",
                            allocRc, (unsigned long)length, ms.active_resources,
                            (unsigned long long)(ms.allocated_bytes >> 20),
                            nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf)));
            return nil;
        }
    }
    if (pointer && info.cpu_ptr) {
        memcpy(info.cpu_ptr, pointer, length);
        nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                        info.token_kind, info.token_flags);
    }
    NMV2Buffer *buf = [[NMV2Buffer alloc] init];
    buf->_device = (id<MTLDevice>)self;
    buf->_backendBox = st->_backendBox;
    buf->_res = info;
    buf->_length = length;
    buf->_options = options;
    return buf;
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return [self _newOwnedBufferWithLength:length initialBytes:nullptr options:options];
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer
                             length:(NSUInteger)length
                            options:(MTLResourceOptions)options {
    return [self _newOwnedBufferWithLength:length initialBytes:pointer options:options];
}

- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer
                                   length:(NSUInteger)length
                                  options:(MTLResourceOptions)options
                              deallocator:(void (^)(void *pointer, NSUInteger length))deallocator {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !pointer || length == 0) {
        nm_v2_oslog_err("newBufferNoCopy -> nil (null_or_zero ptr=%p len=%lu)", pointer, (unsigned long)length);
        return nil;
    }
    // nm03 P0-2: Align host import pins to Darwin `vm_page_size` (16 KiB on ARM64) so kernel
    // `IOMemoryDescriptor::withAddressRange(..., kIOMemoryPersistent)` succeeds (`plain -> 0`),
    // and deduplicate exact/enclosing same-VM-object mappings via refcounted `NMV2NoCopyImportRoot`
    // so sibling sub-page allocations share ONE kernel BO handle instead of exhausting SubmitManifest!
    const uint64_t pageSz = nm_v2_import_page_size();
    const uint64_t pageMask = pageSz - 1ULL;
    const uintptr_t addr = (uintptr_t)pointer;
    const uint64_t pageBase = ((uint64_t)addr) & ~pageMask;
    const uint64_t headSlack = (uint64_t)addr - pageBase;
    if ((uint64_t)length > UINT32_MAX - headSlack - pageMask) {
        return nil;
    }
    const uint64_t pinBytes = (headSlack + (uint64_t)length + pageMask) & ~pageMask;
    if (pinBytes < (uint64_t)length || pinBytes == 0ULL || pinBytes > UINT64_MAX - pageBase) {
        return nil;
    }
    const BOOL wantRo = ((options & (1UL << 24)) != 0);
    const BOOL isManaged = ((options & MTLResourceStorageModeMask) == MTLResourceStorageModeManaged);
    int32_t rootRc = NM_V2_OK;
    NMV2NoCopyImportRoot *root = [st _acquireNoCopyRootForDevice:(id<MTLDevice>)self
                                                        pageBase:pageBase
                                                        pinBytes:pinBytes
                                                          wantRo:wantRo
                                                       isManaged:isManaged
                                                           outRc:&rootRc];
    if (!root || root->_res.token_id == 0) {
        char errBuf[256];
        const char *detail = nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf));
        nm_v2_oslog_err("newBufferNoCopy -> nil (root rc=%d addr=0x%llx len=%lu detail=%s)",
                        rootRc, (unsigned long long)addr, (unsigned long)length, detail);
        // Metal API contract: returning nil MUST NEVER invoke or retain the caller's deallocator.
        return nil;
    }
    const uint64_t viewOff = (uint64_t)addr - root->_pageBase;
    NmV2ResourceInfo viewInfo{};
    const int32_t vrc = nm_v2_resource_create_view(
        st->_dev, root->_res.token_id, root->_res.token_generation,
        root->_res.token_kind, root->_res.token_flags,
        NM_RES_BUFFER, viewOff, (uint64_t)length,
        NM_FMT_NONE, (uint32_t)length, 1, (uint32_t)length, &viewInfo);
    if (vrc != NM_V2_OK || viewInfo.token_id == 0) {
        char errBuf[256];
        const char *detail = nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf));
        nm_v2_oslog_err("newBufferNoCopy -> nil (view rc=%d addr=0x%llx off=%llu len=%lu detail=%s)",
                        vrc, (unsigned long long)addr, (unsigned long long)viewOff,
                        (unsigned long)length, detail);
        uint32_t dropStatus = NM_V2_DESTROY_FREED;
        [st _releaseNoCopyRoot:root outDestroyStatus:&dropStatus];
        return nil;
    }
    if (!viewInfo.cpu_ptr) {
        viewInfo.cpu_ptr = pointer;
    } else if (viewInfo.cpu_ptr != pointer) {
        nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                               viewInfo.token_kind, viewInfo.token_flags);
        uint32_t dropStatus = NM_V2_DESTROY_FREED;
        [st _releaseNoCopyRoot:root outDestroyStatus:&dropStatus];
        return nil;
    }
    if (nm_v2_resource_mark_cpu_written_range(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                              viewInfo.token_kind, viewInfo.token_flags,
                                              0ULL, (uint64_t)length) != NM_V2_OK) {
        nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                               viewInfo.token_kind, viewInfo.token_flags);
        uint32_t dropStatus = NM_V2_DESTROY_FREED;
        [st _releaseNoCopyRoot:root outDestroyStatus:&dropStatus];
        return nil;
    }
    NMV2Buffer *buf = [[NMV2Buffer alloc] init];
    buf->_device = (id<MTLDevice>)self;
    buf->_backendBox = st->_backendBox;
    buf->_res = viewInfo;
    buf->_noCopyRoot = root;
    buf->_length = length;
    buf->_options = options;
    buf->_deallocator = [deallocator copy];
    buf->_noCopyPtr = pointer;
    buf->_noCopyLen = length;
    buf->_isHostImport = YES;
    // Preserve caller-requested RO semantics even when sharing an enclosing RW root (#125 §1.3).
    buf->_isGpuRo = wantRo || (root->_gpuAccessMask == 1u);
    buf->_physRange = nm_v2_make_phys_range(0u, 0ULL, (uint64_t)(uintptr_t)pointer, 0ULL, (uint64_t)length);
    if (st->_ioSurfaceRootCond && st->_liveHostImportAnchors) {
        NMV2HostImportLeaseAnchor *anchor = [[NMV2HostImportLeaseAnchor alloc] init];
        anchor->_owner = buf;
        anchor->_res = root->_res;
        anchor->_physRange = buf->_physRange;
        __attribute__((objc_precise_lifetime)) NSMutableArray *keepAliveUntilUnlock = nil;
        [st->_ioSurfaceRootCond lock];
        // #510 P2 #15: Amortized O(1) compaction of dead weak anchors so long-running processes
        // creating/destroying `bytesNoCopy` buffers without shadow activity never grow unboundedly.
        if (st->_liveHostImportAnchors.count >= st->_hostImportPruneThreshold) {
            for (NSInteger i = (NSInteger)st->_liveHostImportAnchors.count - 1; i >= 0; --i) {
                NMV2HostImportLeaseAnchor *old = st->_liveHostImportAnchors[(NSUInteger)i];
                id strongOwner = old ? old->_owner : nil;
                if (!strongOwner) {
                    [st->_liveHostImportAnchors removeObjectAtIndex:(NSUInteger)i];
                } else {
                    if (!keepAliveUntilUnlock) keepAliveUntilUnlock = [[NSMutableArray alloc] init];
                    [keepAliveUntilUnlock addObject:strongOwner];
                }
            }
            st->_hostImportPruneThreshold = std::max<NSUInteger>(64u, st->_liveHostImportAnchors.count * 2u);
        }
        [st->_liveHostImportAnchors addObject:anchor];
        [st->_ioSurfaceRootCond unlock];
        if (keepAliveUntilUnlock.count > 0 && st->_deferredReleaseQueue) {
            NSArray *drop = keepAliveUntilUnlock;
            keepAliveUntilUnlock = nil;
            dispatch_async(st->_deferredReleaseQueue, ^{ (void)drop; });
        } else {
            keepAliveUntilUnlock = nil;
        }
    }
    [st _invalidateShadowRootsOverlappingRange:buf->_physRange];
    return buf;
}

- (id<MTLBuffer>)newBufferWithDescriptor:(id)descriptor {
    if (!descriptor) return nil;
    NSUInteger length = 0;
    MTLResourceOptions options = MTLResourceStorageModeShared;
    void *contents = nullptr;
    BOOL noCopy = NO;
    void (^deallocator)(void *, NSUInteger) = nil;
    if ([descriptor respondsToSelector:@selector(length)]) {
        length = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, @selector(length));
    }
    if ([descriptor respondsToSelector:@selector(resourceOptions)]) {
        options = ((MTLResourceOptions (*)(id, SEL))objc_msgSend)(descriptor, @selector(resourceOptions));
    }
    if ([descriptor respondsToSelector:@selector(contents)]) {
        contents = ((void *(*)(id, SEL))objc_msgSend)(descriptor, @selector(contents));
    }
    if ([descriptor respondsToSelector:@selector(noCopy)]) {
        noCopy = ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, @selector(noCopy));
    }
    if ([descriptor respondsToSelector:@selector(deallocator)]) {
        deallocator = ((void (^(*)(id, SEL))(void *, NSUInteger))objc_msgSend)(descriptor, @selector(deallocator));
    }
    if (length == 0) return nil;
    if (contents) {
        if (noCopy) {
            return [self newBufferWithBytesNoCopy:contents length:length options:options deallocator:deallocator];
        }
        return [self newBufferWithBytes:contents length:length options:options];
    }
    return [self newBufferWithLength:length options:options];
}

- (id<MTLBuffer>)newBufferWithIOSurface:(IOSurfaceRef)iosurface {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !iosurface) return nil;
    if (IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
        return nil;
    }
    void *surfBase = IOSurfaceGetBaseAddress(iosurface);
    const size_t allocSize = IOSurfaceGetAllocSize(iosurface);
    IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);
    if (!surfBase || allocSize == 0) return nil;

    const uint64_t pageSz = nm_v2_import_page_size();
    const uint64_t pageMask = pageSz - 1ULL;
    const uintptr_t surfAddr = (uintptr_t)surfBase;
    const uint64_t pageAlignedBase = ((uint64_t)surfAddr) & ~pageMask;
    const uint64_t headSlack = (uint64_t)surfAddr - pageAlignedBase;
    if ((uint64_t)allocSize > UINT64_MAX - headSlack - pageMask) return nil;
    const uint64_t totalPinBytes = (headSlack + (uint64_t)allocSize + pageMask) & ~pageMask;
    if (totalPinBytes == 0ULL || totalPinBytes > UINT64_MAX - pageAlignedBase) return nil;

    const uint32_t surfId = IOSurfaceGetID(iosurface);
    int32_t rootRc = NM_V2_OK;
    NMV2IoSurfaceRoot *root = [st _acquireIoSurfaceRootForDevice:(id<MTLDevice>)self
                                                       iosurface:iosurface
                                                 pageAlignedBase:pageAlignedBase
                                                   totalPinBytes:totalPinBytes
                                                     iosurfaceId:surfId
                                                     pixelFormat:NM_FMT_NONE
                                                           width:(uint32_t)allocSize
                                                          height:1u
                                                     strideBytes:(uint32_t)allocSize
                                                 wantGpuReadOnly:NO
                                                           outRc:&rootRc];
    if (!root) {
        return nil;
    }
    if (st->_ioSurfaceRootCond) {
        [st->_ioSurfaceRootCond lock];
        root->_cpuMappedDirectly.store(true, std::memory_order_release);
        [st->_ioSurfaceRootCond unlock];
    } else {
        root->_cpuMappedDirectly.store(true, std::memory_order_release);
    }
    // Serialize against any in-progress `_commitBatchWithLiveSeeds:` that snapshotted seeds before
    // this IOSurface was exposed via `MTLBuffer.contents` (strict DAG: outside `_ioSurfaceRootCond`).
    if (st->_directCommitLock) {
        [st->_directCommitLock lock];
        [st->_directCommitLock unlock];
    }
    NmV2ResourceInfo activeInfo{};
    if (nm_v2_resource_create_view(st->_dev, root->_res.token_id, root->_res.token_generation,
                                   root->_res.token_kind, root->_res.token_flags,
                                   NM_RES_EXTERNAL_IOSURFACE, headSlack, (uint64_t)allocSize,
                                   NM_FMT_NONE, (uint32_t)allocSize, 1, (uint32_t)allocSize,
                                   &activeInfo) != NM_V2_OK) {
        [st _releaseIoSurfaceRoot:root];
        return nil;
    }
    NMV2Buffer *buf = [[NMV2Buffer alloc] init];
    buf->_device = (id<MTLDevice>)self;
    buf->_backendBox = st->_backendBox;
    buf->_res = activeInfo;
    buf->_iosurfaceRoot = root;
    CFRetain(iosurface);
    buf->_iosurface = iosurface;
    buf->_length = (NSUInteger)allocSize;
    buf->_options = MTLResourceStorageModeShared;
    buf->_physRange = nm_v2_make_phys_range(
        surfId,
        (surfId == 0u) ? (uint64_t)(uintptr_t)iosurface : 0ULL,
        (uint64_t)surfAddr,
        0ULL,
        (uint64_t)allocSize);
    [st _invalidateShadowRootsOverlappingRange:buf->_physRange];
    return buf;
}

static void nm_v2_log_nil_tex(const char *method, const char *reason,
                              MTLTextureDescriptor *desc, uint16_t nmFmt, int32_t rc,
                              NmV2Device *dev = nullptr) {
    char errBuf[384];
    const char *detail = nm_v2_fetch_dev_err(dev, errBuf, sizeof(errBuf));
    nm_v2_oslog_err("%s -> nil (%s rc=%d mtlFmt=%lu nmFmt=%u type=%lu %lux%lu mips=%lu arr=%lu samp=%lu storage=%lu usage=0x%lx%s%s)",
                    method, reason, rc,
                    (unsigned long)(desc ? desc.pixelFormat : 0),
                    (unsigned)nmFmt,
                    (unsigned long)(desc ? desc.textureType : 0),
                    (unsigned long)(desc ? desc.width : 0),
                    (unsigned long)(desc ? desc.height : 0),
                    (unsigned long)(desc ? desc.mipmapLevelCount : 0),
                    (unsigned long)(desc ? desc.arrayLength : 0),
                    (unsigned long)(desc ? desc.sampleCount : 0),
                    (unsigned long)(desc ? desc.storageMode : 0),
                    (unsigned long)(desc ? desc.usage : 0),
                    detail[0] ? " detail=" : "",
                    detail);
    nm_v2_diag_logf("%s -> nil (%s rc=%d mtlFmt=%lu nmFmt=%u type=%lu %lux%lu mips=%lu arr=%lu samp=%lu storage=%lu usage=0x%lx%s%s)",
                    method, reason, rc,
                    (unsigned long)(desc ? desc.pixelFormat : 0),
                    (unsigned)nmFmt,
                    (unsigned long)(desc ? desc.textureType : 0),
                    (unsigned long)(desc ? desc.width : 0),
                    (unsigned long)(desc ? desc.height : 0),
                    (unsigned long)(desc ? desc.mipmapLevelCount : 0),
                    (unsigned long)(desc ? desc.arrayLength : 0),
                    (unsigned long)(desc ? desc.sampleCount : 0),
                    (unsigned long)(desc ? desc.storageMode : 0),
                    (unsigned long)(desc ? desc.usage : 0),
                    detail[0] ? " detail=" : "",
                    detail);
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !desc || desc.width == 0 || desc.height == 0) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:", "invalid_dev_or_desc", desc, 0, 0);
        return nil;
    }
    const NSUInteger reqSampleCount = desc.sampleCount ? desc.sampleCount : 1;
    if (reqSampleCount != 1 && reqSampleCount != 2 && reqSampleCount != 4 && reqSampleCount != 8) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:", "unsupported_sample_count", desc, 0, 0);
        return nil;
    }
    const NSUInteger sampleCount = nm_v2_effective_sample_count(reqSampleCount, nm_v2_device_chip_id(self));

    // Phase 3 Layer 3: Automatically enable Adreno 740 UBWC 4.0 lossless bandwidth compression
    // for owned GPU-only MTLStorageModePrivate single-mip 1x 2D textures (width >= 16).
    // CPU-accessible Shared/Managed, MSAA, IOSurface, scanout, and buffer-aliased textures stay Linear.
    // Diagnostic override: NATIVE_METAL_DISABLE_UBWC=1.
    const BOOL sDisableUbwc = nm_v2_cfg()->disable_ubwc_eq1 ? YES : NO;

    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    // iceland NMF2 (NM_A840_MSAA8): format-dependent 8x gate (<=64bpp, gen8 + switch).
    if (fmt == NM_FMT_NONE || !nm_v2_a840_format_allowed(nm_v2_device_chip_id(self), fmt) ||
        !nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(self), fmt, reqSampleCount)) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:", "unmapped_fmt", desc, fmt, 0);
        return nil;
    }
    const NSUInteger mips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    const BOOL is3D = (desc.textureType == MTLTextureType3D);
    if (is3D && mips > 1) {
        NmV2LinearMipLayout mipLayout{};
        if (sampleCount > 1 || !nm_v2_compute_3d_linear_mip_layout(desc, fmt, mips, &mipLayout)) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "3d_mips_unsupported", desc, fmt, 0);
            return nil;
        }
        NmV2ResourceInfo info{};
        const int32_t arc = nm_v2_resource_alloc(st->_dev, NM_RES_TEXTURE_2D, mipLayout.total_bo_bytes, 4096, fmt,
                                                 (uint32_t)desc.width, (uint32_t)desc.height, mipLayout.level_pitch[0],
                                                 0, &info);
        if (arc != NM_V2_OK) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "3d_mips_alloc_err", desc, fmt, arc, st->_dev);
            return nil;
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = info;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = mipLayout.level_pitch[0];
        tex->_bytesPerImage = (NSUInteger)mipLayout.layer_size_bytes;
        tex->_layerSizeBytes = mipLayout.layer_size_bytes;
        tex->_mipLayout = mipLayout;
        tex->_hasMipLayout = YES;
        tex->_bufferOffset = 0;
        tex->_nmPixelFormat = fmt;
        tex->_layout = NM_LAYOUT_LINEAR;
        tex->_hwSampleCount = (uint32_t)sampleCount;
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        return tex;
    }
    const NSUInteger layers = is3D ? (desc.depth ? desc.depth : 1) : nm_v2_total_slices_for_desc(desc);
    const BOOL isDepthStencil = nm_v2_is_depth_stencil_format(fmt);
    const BOOL is2dOrMsaa =
        (desc.textureType == MTLTextureType2D || desc.textureType == MTLTextureType2DMultisample);

    // Phase 3 Layer 3 + #228.2 + Layer 8A:
    // - Depth/Stencil NEVER uses NM_LAYOUT_LINEAR on Adreno 740 HW (Mesa fd6_layout.c:158,163;
    //   tu_cmd_buffer.cc:798): allocate D32F/D16 (1x/2x/4x MSAA, width >= 16) as UBWC 4.0 when
    //   eligible, otherwise ALWAYS allocate Depth/Stencil as NM_LAYOUT_TILED_6_3.
    // - Color Private/Memoryless 1x 2D textures (width >= 16, mips == 1, layers == 1) use UBWC 4.0
    //   when format supports UBWC unless NATIVE_METAL_DISABLE_UBWC=1.
    NmA740Ubwc4Layout ubwc{};
    // NM_A840_UBWC_DEPTH / NM_A840_UBWC_TEX lift the A840 colour-target-only restriction
    // (nm_v2_chip_ubwc_color_targets_only) for depth D16/D32F (never D32F+S8, which is not in
    // nm_v2_is_depth_ubwc_format) and for sampled Private colour textures, mirroring the A740
    // path (Mesa tu_image.cc:391-398 depth UBWC unless broken_ds_ubwc_quirk, an A690-only prop).
    const BOOL ubwcDepthOk = !nm_v2_chip_ubwc_color_targets_only(st->_devInfo.chip_id) ||
                             nm_v2_a840_ubwc_depth_enabled(st->_devInfo.chip_id);
    const BOOL ubwcTexOk = !nm_v2_chip_ubwc_color_targets_only(st->_devInfo.chip_id) ||
                           nm_v2_a840_ubwc_tex_enabled(st->_devInfo.chip_id);
    // A830 uses board-programmed UBWC mode 5 (same Mesa fdl6 flag/pixel layout as
    // A7XX/A840, and inherits a7xx_gen3 supports_uav_ubwc). When Rust's a830_color_policy
    // enables UBWC, let A830 Private/Memoryless owned textures use the same ubwcEligible
    // path as A840 (including ShaderWrite blur targets and BGR10A2/RGBA16F/etc.), while
    // external scanout IOSurfaces never enter this owned allocation path and stay linear.
    const uint32_t tiledChip = st->_devInfo.chip_id;
    const bool isA830Chip = (tiledChip == NM_ADRENO830_CHIP_ID || tiledChip == NM_ADRENO830_CHIP_ID_KGSL);
    const bool a830UbwcEnabled = isA830Chip && (st->_a830ColorLayouts & NM_V2_A830_UBWC_COLOR) != 0;
    const bool a830ColorFmtOk =
        desc.pixelFormat == MTLPixelFormatRGBA8Unorm ||
        desc.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
        desc.pixelFormat == MTLPixelFormatBGRA8Unorm ||
        desc.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
        desc.pixelFormat == MTLPixelFormatRGBA16Float;
    const bool largeA830Color =
        isA830Chip &&
        desc.textureType == MTLTextureType2D && layers == 1 && mips == 1 && sampleCount == 1 &&
        desc.storageMode == MTLStorageModePrivate && a830ColorFmtOk &&
        (desc.usage & MTLTextureUsageRenderTarget) != 0 &&
        (desc.usage & MTLTextureUsageShaderWrite) == 0 &&
        desc.allowGPUOptimizedContents &&
        desc.width >= 64 && desc.height >= 64;
    const bool a830UbwcColor = a830UbwcEnabled && !isDepthStencil;
    const BOOL isSharedRtUbwc =
        nm_v2_a840_shared_ubwc_enabled(st->_devInfo.chip_id) &&
        desc.storageMode == MTLStorageModeShared &&
        (desc.usage & MTLTextureUsagePixelFormatView) == 0 &&
        // Honour CPU-oriented owned colour textures. Imported surfaces and
        // heap layouts have separate contracts and must keep their physical layout.
        (!isA830Chip || isDepthStencil || desc.allowGPUOptimizedContents) &&
        (((desc.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) != 0) || isDepthStencil);
    const BOOL ubwcEligible =
        !sDisableUbwc &&
        (nm_v2_chip_uses_ubwc4(st->_devInfo.chip_id) || a830UbwcEnabled) &&
        is2dOrMsaa &&
        mips == 1 && layers == 1 &&
        desc.storageMode != MTLStorageModeMemoryless &&
        desc.width >= NM_A740_UBWC_MIN_WIDTH &&
        ((isDepthStencil && nm_v2_is_depth_ubwc_format(fmt) &&
          ubwcDepthOk &&
          (desc.storageMode == MTLStorageModePrivate || isSharedRtUbwc)) ||
         (!isDepthStencil && sampleCount == 1 &&
          (ubwcTexOk ||
           (desc.usage & MTLTextureUsageRenderTarget) != 0) &&
          (desc.storageMode == MTLStorageModePrivate || isSharedRtUbwc)));
    if (ubwcEligible &&
        nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                     (uint32_t)sampleCount, 1, 1, &ubwc) == NM_EMIT_OK) {
        NmV2ResourceInfo info{};
        uint64_t poolEpoch = 0ULL;
        const BOOL poolEligible =
            (ubwc.total_bo_bytes >= kNMV2OwnedPoolTexMinBytes && ubwc.total_bo_bytes <= nm_v2_owned_tex_pool_max_single_bytes());
        BOOL gotBo = NO;
        if (poolEligible &&
            [st _popOwnedBoForKind:NM_RES_TEXTURE_2D
                        allocBytes:ubwc.total_bo_bytes
                            layout:NM_LAYOUT_UBWC_4
                       pixelFormat:fmt
                             width:(uint32_t)desc.width
                            height:(uint32_t)desc.height
                       strideBytes:ubwc.pixel_pitch
                       sampleCount:(uint32_t)sampleCount
                           outInfo:&info
                          outEpoch:&poolEpoch]) {
            // Zero backing pixels before resetting UBWC 4.0 flag plane to 0xFF so recycled
            // textures start clean transparent black with zero ghosting trails.
            if (info.cpu_ptr) {
                const uint64_t zeroBytes = (info.size_bytes != 0ULL && info.size_bytes < ubwc.total_bo_bytes)
                    ? info.size_bytes
                    : ubwc.total_bo_bytes;
                memset(info.cpu_ptr, 0, (size_t)zeroBytes);
            }
            // #910 invariant: Re-init UBWC 4.0 flag plane to 0xFF before reusing a pooled UBWC BO!
            if (nm_v2_resource_reset_ubwc_flags(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags,
                                                (uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                                (uint32_t)sampleCount, ubwc.pixel_pitch) == NM_V2_OK) {
                gotBo = YES;
                // iceland PRST (0037): the back end wrote the flag plane (0xFF) and zeroed the pixel area through the
                // CPU, and cleans those lines only when the kernel says owned memory is not coherent; clean them here
                // whatever it says (ddfac71 cleans the whole re-initialised range).
                if (nm_v2_pool_reinit_enabled() && info.cpu_ptr) {
                    const uint64_t riBytes = (info.size_bytes != 0ULL && info.size_bytes < ubwc.total_bo_bytes)
                        ? info.size_bytes
                        : ubwc.total_bo_bytes;
                    if (info.coherency_mode != NM_COHERENCY_OWNED_COHERENT) {
                        nm_v2_pool_reinit_clean_lines(info.cpu_ptr, riBytes);
                    }
                    [st _notePoolTextureReuseBytes:riBytes ubwc:YES reinitialised:YES];
                }
            } else {
                nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                                       info.token_kind, info.token_flags);
                info = NmV2ResourceInfo{};
                poolEpoch = 0ULL;
            }
        }
        if (!gotBo) {
            poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
            if (nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, ubwc.total_bo_bytes, 4096,
                                                 fmt, NM_LAYOUT_UBWC_4,
                                                 (uint32_t)desc.width, (uint32_t)desc.height,
                                                 ubwc.pixel_pitch, 0, &info) == NM_V2_OK) {
                gotBo = YES;
            } else {
                [st _reclaimGpuMemoryForAllocFailure];
                poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
                info = NmV2ResourceInfo{};
                if (nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, ubwc.total_bo_bytes, 4096,
                                                     fmt, NM_LAYOUT_UBWC_4,
                                                     (uint32_t)desc.width, (uint32_t)desc.height,
                                                     ubwc.pixel_pitch, 0, &info) == NM_V2_OK) {
                    gotBo = YES;
                }
            }
        }
        if (gotBo) {
            if (sampleCount > 1) {
                const int32_t scRc = nm_v2_resource_set_sample_count(st->_dev, info.token_id, (uint32_t)sampleCount);
                if (scRc != NM_V2_OK) {
                    nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                                           info.token_kind, info.token_flags);
                    nm_v2_log_nil_tex("newTextureWithDescriptor:", "ubwc_sample_count_err", desc, fmt, scRc, st->_dev);
                    return nil;
                }
            }
            NMV2Texture *tex = [[NMV2Texture alloc] init];
            tex->_device = (id<MTLDevice>)self;
            tex->_backendBox = st->_backendBox;
            tex->_res = info;
            tex->_desc = [desc copy];
            tex->_bytesPerRow = ubwc.pixel_pitch;
            tex->_bytesPerImage = (NSUInteger)ubwc.total_bo_bytes;
            tex->_bufferOffset = 0;
            tex->_nmPixelFormat = fmt;
            tex->_layout = NM_LAYOUT_UBWC_4;
            tex->_hwSampleCount = (uint32_t)sampleCount;
            if (poolEligible && poolEpoch != 0ULL) {
                tex->_ownedPoolEpoch = poolEpoch;
                tex->_ownedPoolAllocBytes = ubwc.total_bo_bytes;
            }
            if (a830UbwcColor) {
                if (nm_v2_cfg()->a830_trace_eq1) {
                    fprintf(stderr, "[A830-R8] ubwc_color %ux%u pitch=%u flags=%u pixel_offset=%llu\n",
                            (unsigned)desc.width, (unsigned)desc.height, ubwc.pixel_pitch,
                            ubwc.flag_pitch, (unsigned long long)ubwc.pixel_offset);
                }
            }
            nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
            return tex;
        }
    }

    const bool memorylessTiled =
        (desc.storageMode == MTLStorageModeMemoryless) && is2dOrMsaa && mips == 1 && layers == 1;
    const bool tiledColor = (largeA830Color && (st->_a830ColorLayouts & NM_V2_A830_TILED_COLOR)) ||
                            memorylessTiled;

    if (isDepthStencil && mips > 1 && !is3D && sampleCount == 1) {
        NmV2LinearMipLayout mipLayout{};
        if (!nm_v2_compute_tiled63_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                              (uint32_t)mips, (uint32_t)layers, &mipLayout)) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "tiled63_depth_mip_layout_err", desc, fmt, 0);
            return nil;
        }
        NmV2ResourceInfo info{};
        int32_t arc = nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, mipLayout.total_bo_bytes, 4096,
                                                       fmt, NM_LAYOUT_TILED_6_3,
                                                       (uint32_t)desc.width, (uint32_t)desc.height,
                                                       mipLayout.level_pitch[0], 0, &info);
        if (arc != NM_V2_OK) {
            [st _reclaimGpuMemoryForAllocFailure];
            info = NmV2ResourceInfo{};
            arc = nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, mipLayout.total_bo_bytes, 4096,
                                                   fmt, NM_LAYOUT_TILED_6_3,
                                                   (uint32_t)desc.width, (uint32_t)desc.height,
                                                   mipLayout.level_pitch[0], 0, &info);
            if (arc != NM_V2_OK) {
                nm_v2_log_nil_tex("newTextureWithDescriptor:", "depth_mip_alloc_err", desc, fmt, arc, st->_dev);
                return nil;
            }
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = info;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = mipLayout.level_pitch[0];
        tex->_bytesPerImage = (NSUInteger)mipLayout.layer_size_bytes;
        tex->_layerSizeBytes = mipLayout.layer_size_bytes;
        tex->_mipLayout = mipLayout;
        tex->_hasMipLayout = YES;
        tex->_bufferOffset = 0;
        tex->_nmPixelFormat = fmt;
        tex->_layout = NM_LAYOUT_TILED_6_3;
        tex->_hwSampleCount = 1u;
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        return tex;
    }

    if (isDepthStencil || tiledColor) {
        if (mips > 1 || is3D) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "tiled63_depth_mips_unsupported", desc, fmt, 0);
            return nil;
        }
        NmA740Tiled63Layout tiled{};
        const NmEmitStatus tst = nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                                                (uint32_t)sampleCount, (uint32_t)layers, &tiled);
        if (tst != NM_EMIT_OK) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "tiled63_layout_err", desc, fmt, (int32_t)tst);
            return nil;
        }
        NmV2ResourceInfo info{};
        uint64_t poolEpoch = 0ULL;
        const BOOL useZeroDdrMemoryless = (nm_v2_config()->zero_ddr_memless ? YES : NO) && memorylessTiled;
        const BOOL poolEligible = (!useZeroDdrMemoryless && layers == 1 &&
            tiled.total_bo_bytes >= kNMV2OwnedPoolTexMinBytes && tiled.total_bo_bytes <= nm_v2_owned_tex_pool_max_single_bytes());
        BOOL gotBo = NO;
        if (useZeroDdrMemoryless) {
            const int32_t arc = nm_v2_resource_alloc_memoryless(
                st->_dev, NM_RES_TEXTURE_2D, fmt, NM_LAYOUT_TILED_6_3,
                (uint32_t)desc.width, (uint32_t)desc.height, tiled.pixel_pitch, &info);
            if (arc != NM_V2_OK) {
                nm_v2_log_nil_tex("newTextureWithDescriptor:", "memoryless_alloc_err", desc, fmt, arc, st->_dev);
                return nil;
            }
            gotBo = YES;
        } else {
            gotBo = poolEligible && [st _popOwnedBoForKind:NM_RES_TEXTURE_2D
                                                allocBytes:tiled.total_bo_bytes
                                                    layout:NM_LAYOUT_TILED_6_3
                                               pixelFormat:fmt
                                                     width:(uint32_t)desc.width
                                                    height:(uint32_t)desc.height
                                               strideBytes:tiled.pixel_pitch
                                               sampleCount:(uint32_t)sampleCount
                                                   outInfo:&info
                                                  outEpoch:&poolEpoch];
        }
        if (!useZeroDdrMemoryless && gotBo && !info.cpu_ptr) {
            nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                                   info.token_kind, info.token_flags);
            info = NmV2ResourceInfo{};
            poolEpoch = 0ULL;
            gotBo = NO;
        }
        if (!gotBo) {
            poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
            int32_t arc = nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, tiled.total_bo_bytes, 4096,
                                                           fmt, NM_LAYOUT_TILED_6_3,
                                                           (uint32_t)desc.width, (uint32_t)desc.height,
                                                           tiled.pixel_pitch, 0, &info);
            if (arc != NM_V2_OK) {
                [st _reclaimGpuMemoryForAllocFailure];
                poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
                info = NmV2ResourceInfo{};
                arc = nm_v2_resource_alloc_with_layout(st->_dev, NM_RES_TEXTURE_2D, tiled.total_bo_bytes, 4096,
                                                       fmt, NM_LAYOUT_TILED_6_3,
                                                       (uint32_t)desc.width, (uint32_t)desc.height,
                                                       tiled.pixel_pitch, 0, &info);
                if (arc != NM_V2_OK) {
                    nm_v2_log_nil_tex("newTextureWithDescriptor:", tiledColor ? "color_alloc_err" : "depth_alloc_err", desc, fmt, arc, st->_dev);
                    return nil;
                }
            }
        } else if (info.cpu_ptr) {
            // R7 Fix 2: Private/Memoryless render targets are cleared or discarded by their render pass
            // and cannot be CPU-mapped; skip redundant memset(0) + dc cvac on pool hit (keep zeroing
            // for Shared or non-RT textures so partial uploads / CPU reads never see stale bytes).
            // iceland PRST (0037): not so for a depth / stencil target either (a pass that loads it, or draws under a
            // scissor, reads what is there): with the pool re-init on (built in) every recycled BO is zeroed and its
            // lines cleaned, as ddfac71 does; NATIVE_METAL_DISABLE_POOL_REINIT=1 restores the skip above.
            const BOOL poolReinit = nm_v2_pool_reinit_enabled();
            // Memoryless render targets are transient per-pass attachments (LoadActionLoad is illegal
            // in Metal and CPU access is impossible), so they NEVER need CPU memset(0) + dc cvac on
            // pool reuse — skipping this avoids 15ms/frame churn in QuartzCore PathFiller.
            const BOOL skipPoolZero =
                (desc.storageMode == MTLStorageModeMemoryless) ||
                (!poolReinit &&
                 (desc.storageMode == MTLStorageModePrivate) &&
                 ((desc.usage & MTLTextureUsageRenderTarget) != 0));
            const uint64_t zeroBytes = (info.size_bytes != 0ULL && info.size_bytes < tiled.total_bo_bytes)
                ? info.size_bytes
                : tiled.total_bo_bytes;
            if (!skipPoolZero) {
                memset(info.cpu_ptr, 0, (size_t)zeroBytes);
                if (poolReinit && info.coherency_mode != NM_COHERENCY_OWNED_COHERENT) {
                    nm_v2_pool_reinit_clean_lines(info.cpu_ptr, zeroBytes);
                }
                nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags);
            }
            [st _notePoolTextureReuseBytes:zeroBytes ubwc:NO reinitialised:!skipPoolZero];
        }
        if (sampleCount > 1) {
            const int32_t scRc = nm_v2_resource_set_sample_count(st->_dev, info.token_id, (uint32_t)sampleCount);
            if (scRc != NM_V2_OK) {
                nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                                       info.token_kind, info.token_flags);
                nm_v2_log_nil_tex("newTextureWithDescriptor:", "tiled63_sample_count_err", desc, fmt, scRc, st->_dev);
                return nil;
            }
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = info;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = tiled.pixel_pitch;
        tex->_bytesPerImage = (NSUInteger)tiled.layer_size;
        tex->_layerSizeBytes = tiled.layer_size;
        tex->_bufferOffset = 0;
        tex->_nmPixelFormat = fmt;
        tex->_layout = NM_LAYOUT_TILED_6_3;
        if (tiledColor) {
            if (nm_v2_cfg()->a830_trace_eq1) {
                fprintf(stderr, "[A830-TEX] tiled63 width=%u height=%u pitch=%u\n",
                        (uint32_t)desc.width, (uint32_t)desc.height, tiled.pixel_pitch);
            }
        }
        tex->_hwSampleCount = (uint32_t)sampleCount;
        if (poolEligible && poolEpoch != 0ULL) {
            tex->_ownedPoolEpoch = poolEpoch;
            tex->_ownedPoolAllocBytes = tiled.total_bo_bytes;
        }
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        return tex;
    }

    // Phase 3 Layer 6: Multi-mip and/or multi-slice (2DArray / Cube) Linear color texture layout.
    if (sampleCount == 1 && !is3D && (mips > 1 || layers > 1)) {
        NmV2LinearMipLayout mipLayout{};
        const int32_t mrc = nm_v2_compute_linear_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                                            (uint32_t)mips, (uint32_t)layers, &mipLayout);
        if (mrc != NM_V2_OK) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:", "linear_mip_layout_err", desc, fmt, mrc);
            return nil;
        }
        NmV2ResourceInfo info{};
        int32_t arc = nm_v2_resource_alloc(st->_dev, NM_RES_TEXTURE_2D, mipLayout.total_bo_bytes, 4096, fmt,
                                           (uint32_t)desc.width, (uint32_t)desc.height, mipLayout.level_pitch[0],
                                           0, &info);
        if (arc != NM_V2_OK) {
            [st _reclaimGpuMemoryForAllocFailure];
            info = NmV2ResourceInfo{};
            arc = nm_v2_resource_alloc(st->_dev, NM_RES_TEXTURE_2D, mipLayout.total_bo_bytes, 4096, fmt,
                                       (uint32_t)desc.width, (uint32_t)desc.height, mipLayout.level_pitch[0],
                                       0, &info);
            if (arc != NM_V2_OK) {
                nm_v2_log_nil_tex("newTextureWithDescriptor:", "linear_mip_alloc_err", desc, fmt, arc, st->_dev);
                return nil;
            }
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = info;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = mipLayout.level_pitch[0];
        tex->_bytesPerImage = (NSUInteger)mipLayout.layer_size_bytes;
        tex->_layerSizeBytes = mipLayout.layer_size_bytes;
        tex->_mipLayout = mipLayout;
        tex->_hasMipLayout = YES;
        tex->_bufferOffset = 0;
        tex->_nmPixelFormat = fmt;
        tex->_layout = NM_LAYOUT_LINEAR;
        tex->_hwSampleCount = (uint32_t)sampleCount;
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        return tex;
    }

    if (sampleCount > 1 && mips > 1) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:", "msaa_mips_unsupported", desc, fmt, 0);
        return nil;
    }

    const BOOL isBc = (nm_v2_is_bc_format(fmt) != 0u);
    const uint32_t alignedW = isBc ? (uint32_t)desc.width : (((uint32_t)desc.width + 15u) & ~15u);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t rawRows = ((uint32_t)desc.height + bh - 1u) / bh;
    const uint32_t alignedRows = isBc ? ((rawRows + 3u) & ~3u) : (uint32_t)nm_v2_linear_alloc_height(desc, sampleCount);
    const NSUInteger minBpr = [self requiredLinearTextureBytesPerRowForDescriptor:desc];
    const NSUInteger gmemBpr =
        (NSUInteger)nm_v2_required_linear_bytes_per_row_msaa(fmt, alignedW, (uint32_t)sampleCount);
    const NSUInteger bpr = (gmemBpr > minBpr) ? gmemBpr : minBpr;
    if (bpr == 0 || alignedRows == 0 || (uint64_t)alignedRows > (UINT64_MAX / (uint64_t)bpr)) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:", "linear_alloc_overflow", desc, fmt, 0);
        return nil;
    }
    const uint64_t rawSlice = (uint64_t)bpr * (uint64_t)alignedRows;
    const uint64_t bpi = (layers > 1) ? ((rawSlice + 4095ULL) & ~4095ULL) : rawSlice;
    return [self newLinearTextureWithDescriptor:desc offset:0 bytesPerRow:bpr bytesPerImage:(NSUInteger)bpi];
}

- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                          offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bytesPerRow
                                   bytesPerImage:(NSUInteger)bytesPerImage {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !desc || desc.width == 0 || desc.height == 0) return nil;
    // Phase 3 Layer 5: allow 1x/2x/4x MSAA (8x on gen8 per NM_A840_MSAA8); Contract 7 rejects
    // unsupported sample counts (e.g. 3).
    const NSUInteger reqSampleCount = desc.sampleCount ? desc.sampleCount : 1;
    const NSUInteger sampleCount = nm_v2_effective_sample_count(reqSampleCount, nm_v2_device_chip_id(self));
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    if (fmt == NM_FMT_NONE || !nm_v2_a840_format_allowed(nm_v2_device_chip_id(self), fmt) ||
        !nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(self), fmt, reqSampleCount) ||
        (nm_v2_is_bc_format(fmt) != 0u && sampleCount > 1)) {
        nm_v2_log_nil_tex("newLinearTextureWithDescriptor:", "unmapped_fmt", desc, fmt, 0);
        return nil;
    }
    const NSUInteger bpr = bytesPerRow ? bytesPerRow : [self requiredLinearTextureBytesPerRowForDescriptor:desc];
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint64_t allocH = (bh > 1u)
        ? (((uint64_t)desc.height + (uint64_t)bh - 1ULL) / (uint64_t)bh)
        : nm_v2_linear_alloc_height(desc, sampleCount);
    if (bpr == 0 || allocH == 0 || allocH > (UINT64_MAX / (uint64_t)bpr)) {
        nm_v2_log_nil_tex("newLinearTextureWithDescriptor:", "zero_bpr_or_unmapped_fmt", desc, fmt, 0);
        return nil;
    }
    const BOOL is3D = (desc.textureType == MTLTextureType3D);
    const NSUInteger zOrLayers = is3D ? (desc.depth ? desc.depth : 1) : nm_v2_total_slices_for_desc(desc);
    const uint64_t paddedSliceBytes = (uint64_t)bpr * allocH;
    const uint64_t defaultSliceStride = (zOrLayers > 1)
        ? ((paddedSliceBytes + 4095ULL) & ~4095ULL)
        : paddedSliceBytes;
    const uint64_t sliceStride = (bytesPerImage >= paddedSliceBytes)
        ? (uint64_t)bytesPerImage
        : defaultSliceStride;
    if (sliceStride == 0 || zOrLayers > (NSUInteger)(UINT64_MAX / sliceStride)) {
        nm_v2_log_nil_tex("newLinearTextureWithDescriptor:", "slice_stride_overflow", desc, fmt, 0);
        return nil;
    }
    // D1-P0.3: Allocate ALL Z-slices for 3D textures and ALL layers for MSAA arrays!
    const uint64_t totalBytes = sliceStride * (uint64_t)zOrLayers;
    const NSUInteger mips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    // Sub-allocate small single-slice/single-mip 2D linear textures (<= 64 KiB: glyphs, UI labels,
    // icons, masks) from 256 KiB slabs via zero-BO views so arbitrary (w, h) dimensions eliminate
    // per-texture kernel BO_ALLOC / BO_MAP / BO_FREE lock churn and SMMU TLB shootdowns.
    if (!is3D && zOrLayers == 1 && mips == 1 && offset == 0 && sampleCount == 1 &&
        totalBytes > 0ULL && totalBytes <= kNMV2SmallBufMaxAllocBytes) {
        const uint64_t allocBytes =
            (totalBytes + (kNMV2SmallBufAlign - 1ULL)) & ~(kNMV2SmallBufAlign - 1ULL);
        uint64_t sliceOff = 0ULL;
        BOOL isFresh = NO;
        NMV2SmallBufferSlab *slab = [st _allocSmallBufferSliceBytes:allocBytes
                                                          outOffset:&sliceOff
                                                           outFresh:&isFresh];
        if (slab && slab->_res.token_id != 0) {
            NmV2ResourceInfo viewInfo{};
            const int32_t vrc = nm_v2_resource_create_view_with_layout(
                st->_dev, slab->_res.token_id, slab->_res.token_generation,
                slab->_res.token_kind, slab->_res.token_flags,
                NM_RES_TEXTURE_2D, NM_LAYOUT_LINEAR, sliceOff, totalBytes,
                fmt, (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr, &viewInfo);
            if (vrc == NM_V2_OK && viewInfo.token_id != 0 && viewInfo.cpu_ptr) {
                if (!isFresh) {
                    memset(viewInfo.cpu_ptr, 0, (size_t)totalBytes);
                    nm_v2_resource_mark_cpu_written(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                                    viewInfo.token_kind, viewInfo.token_flags);
                }
                NMV2Texture *tex = [[NMV2Texture alloc] init];
                tex->_device = (id<MTLDevice>)self;
                tex->_backendBox = st->_backendBox;
                tex->_res = viewInfo;
                tex->_smallSlab = slab;
                tex->_smallSliceOffset = sliceOff;
                tex->_smallSliceAllocSize = allocBytes;
                tex->_desc = [desc copy];
                tex->_bytesPerRow = bpr;
                tex->_bytesPerImage = (NSUInteger)sliceStride;
                tex->_layerSizeBytes = 0u;
                tex->_bufferOffset = 0;
                tex->_nmPixelFormat = fmt;
                nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
                return tex;
            }
            if (vrc == NM_V2_OK && viewInfo.token_id != 0) {
                nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                       viewInfo.token_kind, viewInfo.token_flags);
            }
            [st _returnSmallBufferSliceToSlab:slab offset:sliceOff size:allocBytes];
        }
    }
    const BOOL poolEligible = (!is3D && zOrLayers == 1 && mips == 1 && offset == 0 &&
        totalBytes >= kNMV2OwnedPoolTexMinBytes && totalBytes <= nm_v2_owned_tex_pool_max_single_bytes());
    NmV2ResourceInfo info{};
    uint64_t poolEpoch = 0ULL;
    BOOL gotBo = poolEligible && [st _popOwnedBoForKind:NM_RES_TEXTURE_2D
                                             allocBytes:totalBytes
                                                 layout:NM_LAYOUT_LINEAR
                                            pixelFormat:fmt
                                                  width:(uint32_t)desc.width
                                                 height:(uint32_t)desc.height
                                            strideBytes:(uint32_t)bpr
                                            sampleCount:(uint32_t)sampleCount
                                                outInfo:&info
                                               outEpoch:&poolEpoch];
    if (gotBo && !info.cpu_ptr) {
        nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                               info.token_kind, info.token_flags);
        info = NmV2ResourceInfo{};
        poolEpoch = 0ULL;
        gotBo = NO;
    }
    if (!gotBo) {
        poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
        int32_t arc = nm_v2_resource_alloc(st->_dev, NM_RES_TEXTURE_2D, totalBytes, 4096, fmt,
                                           (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr,
                                           0, &info);
        if (arc != NM_V2_OK) {
            [st _reclaimGpuMemoryForAllocFailure];
            poolEpoch = poolEligible ? [st _currentOwnedBoPoolEpoch] : 0ULL;
            info = NmV2ResourceInfo{};
            arc = nm_v2_resource_alloc(st->_dev, NM_RES_TEXTURE_2D, totalBytes, 4096, fmt,
                                       (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr,
                                       0, &info);
            if (arc != NM_V2_OK) {
                nm_v2_log_nil_tex("newLinearTextureWithDescriptor:", "resource_alloc_err", desc, fmt, arc, st->_dev);
                return nil;
            }
        }
    } else if (info.cpu_ptr) {
        // R7 Fix 2: Skip redundant memset(0) + dc cvac on pool hit for Private/Memoryless render targets
        // (keep zeroing for Shared and non-RT textures so partial uploads / CPU reads never see stale bytes).
        // iceland PRST (0037): WindowServer's backings and layers are such targets, and a pass that loads them, a
        // partial repaint or a scissored draw shows the previous owner's pixels (windows / menus that were there).
        // With the pool re-init on (built in) every recycled BO is zeroed and its lines cleaned, as ddfac71 does;
        // NATIVE_METAL_DISABLE_POOL_REINIT=1 restores the skip above.
        const BOOL poolReinit = nm_v2_pool_reinit_enabled();
        const BOOL skipPoolZero =
            (desc.storageMode == MTLStorageModeMemoryless) ||
            (!poolReinit &&
             (desc.storageMode == MTLStorageModePrivate) &&
             ((desc.usage & MTLTextureUsageRenderTarget) != 0));
        const uint64_t zeroBytes = (info.size_bytes != 0ULL && info.size_bytes < totalBytes)
            ? info.size_bytes
            : totalBytes;
        if (!skipPoolZero) {
            memset(info.cpu_ptr, 0, (size_t)zeroBytes);
            if (poolReinit && info.coherency_mode != NM_COHERENCY_OWNED_COHERENT) {
                nm_v2_pool_reinit_clean_lines(info.cpu_ptr, zeroBytes);
            }
            nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                            info.token_kind, info.token_flags);
        }
        [st _notePoolTextureReuseBytes:zeroBytes ubwc:NO reinitialised:!skipPoolZero];
    }
    if (sampleCount > 1) {
        const int32_t scRc = nm_v2_resource_set_sample_count(st->_dev, info.token_id, (uint32_t)sampleCount);
        if (scRc != NM_V2_OK) {
            nm_v2_resource_destroy(st->_dev, info.token_id, info.token_generation,
                                   info.token_kind, info.token_flags);
            nm_v2_log_nil_tex("newLinearTextureWithDescriptor:", "sample_count_err", desc, fmt, scRc, st->_dev);
            return nil;
        }
    }
    NMV2Texture *tex = [[NMV2Texture alloc] init];
    tex->_device = (id<MTLDevice>)self;
    tex->_backendBox = st->_backendBox;
    tex->_res = info;
    tex->_desc = [desc copy];
    tex->_bytesPerRow = bpr;
    tex->_bytesPerImage = (NSUInteger)sliceStride;
    tex->_layerSizeBytes = (zOrLayers > 1 && sliceStride <= UINT32_MAX) ? (uint32_t)sliceStride : 0u;
    tex->_bufferOffset = offset;
    tex->_nmPixelFormat = fmt;
    tex->_hwSampleCount = (uint32_t)sampleCount;
    if (poolEligible && poolEpoch != 0ULL) {
        tex->_ownedPoolEpoch = poolEpoch;
        tex->_ownedPoolAllocBytes = totalBytes;
    }
    nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
    return tex;
}

static inline BOOL nm_v2_validate_iosurface_plane_rows(size_t pBpr,
                                                       size_t pH,
                                                       uint64_t pAccessible,
                                                       NSUInteger reqW,
                                                       NSUInteger reqH,
                                                       uint32_t elemBpp,
                                                       BOOL requireFullPlaneHeight,
                                                       size_t *outLastRowBytes) {
    if (pBpr == 0 || pH == 0 || elemBpp == 0 || reqH == 0 || reqW == 0) return NO;
    if (reqH > pH || reqW > (NSUInteger)(UINT64_MAX / elemBpp)) return NO;
    const uint64_t minRowBytes = (uint64_t)reqW * (uint64_t)elemBpp;
    if (minRowBytes > (uint64_t)pBpr) return NO;
    const uint64_t reqPrefix = (reqH > 1u) ? ((uint64_t)(reqH - 1u) * (uint64_t)pBpr) : 0ULL;
    if (reqPrefix >= pAccessible || minRowBytes > pAccessible - reqPrefix) return NO;
    if (requireFullPlaneHeight) {
        const uint64_t fullPrefix = (pH > 1u) ? ((uint64_t)(pH - 1u) * (uint64_t)pBpr) : 0ULL;
        if (fullPrefix >= pAccessible) return NO;
        const uint64_t tailAvail = pAccessible - fullPrefix;
        const size_t lastRow = (tailAvail >= (uint64_t)pBpr) ? pBpr : (size_t)tailAvail;
        if (lastRow == 0) return NO;
        if (reqH == pH && minRowBytes > (uint64_t)lastRow) return NO;
        if (outLastRowBytes) *outLastRowBytes = lastRow;
    } else if (outLastRowBytes) {
        *outLastRowBytes = pBpr;
    }
    return YES;
}

// Shareable textures. _MTLDevice's -newSharedTextureWithDescriptor: asks the driver for the IOSurface creation
// properties, adds the kMetalTexture* description and this device's registry ID, creates the surface and imports
// it with -newTextureWithDescriptor:iosurface:plane:; its -newSharedTextureWithHandle: reads that description back.
// Describe a linear surface the import below accepts: 2D, one level, one slice, one sample, an uncompressed
// format. Anything else returns nil, and so does -newSharedTextureWithDescriptor:.
// The caller adds its own keys to the returned dictionary, so it must be mutable.
- (NSMutableDictionary *)copyIOSurfaceSharedTextureProperties:(MTLTextureDescriptor *)desc {
    if (!desc || desc.width == 0 || desc.height == 0 || desc.textureType != MTLTextureType2D ||
        desc.mipmapLevelCount > 1 || desc.sampleCount > 1 || desc.arrayLength > 1 || desc.depth > 1) {
        return nil;
    }
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    if (fmt == NM_FMT_NONE || nm_v2_is_bc_format(fmt) != 0u) {
        return nil;
    }
    const uint32_t bpp = nm_v2_bytes_per_pixel(fmt);
    const NSUInteger bpr = [self requiredLinearTextureBytesPerRowForDescriptor:desc];
    const uint64_t rows = nm_v2_linear_alloc_height(desc, 1);
    if (bpp == 0u || bpr == 0 || rows == 0 || bpr < (NSUInteger)bpp * desc.width ||
        rows > (uint64_t)UINT32_MAX / (uint64_t)bpr) {
        return nil;
    }
    NSMutableDictionary *properties = [@{
        (id)kIOSurfaceWidth: @(desc.width),
        (id)kIOSurfaceHeight: @(desc.height),
        (id)kIOSurfaceBytesPerElement: @(bpp),
        (id)kIOSurfaceBytesPerRow: @(bpr),
        (id)kIOSurfaceAllocSize: @((uint64_t)bpr * rows),
    } mutableCopy];
    if (nm_v2_is_xr10_format(fmt))
        properties[(id)kIOSurfacePixelFormat] = @(bpp == 8 ? 'w40a' : 'w30r');
    return properties;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                 iosurface:(IOSurfaceRef)iosurface
                                     plane:(NSUInteger)plane {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !desc || !iosurface || desc.width == 0 || desc.height == 0) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "invalid_args", desc, 0, 0);
        return nil;
    }
    if (desc.sampleCount > 1) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "msaa_iosurface_unsupported", desc, 0, 0);
        return nil;
    }

    const size_t planeCount = IOSurfaceGetPlaneCount(iosurface);
    if ((planeCount == 0 && plane != 0) || (planeCount > 0 && plane >= planeCount)) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "plane_oob", desc, 0, (int32_t)plane);
        return nil;
    }


    const NSUInteger rawFormat = desc.pixelFormat;
    if ((rawFormat == 550 || rawFormat == 551) ||
        ((rawFormat == 552 || rawFormat == 553) && IOSurfaceGetPixelFormat(iosurface) == 'w40a') ||
        ((rawFormat == 554 || rawFormat == 555) && IOSurfaceGetPixelFormat(iosurface) == 'w30r')) {
        const bool split = rawFormat < 552;
        const OSType code = split ? 'b3a8' : rawFormat <= 553 ? 'w40a' : 'w30r';
        if (plane != 0 || (split ? planeCount != 2 : planeCount > 1) ||
            desc.textureType != MTLTextureType2D || desc.sampleCount > 1 ||
            desc.mipmapLevelCount > 1 || desc.arrayLength > 1 ||
            desc.width > 4096 || desc.height > 4096 ||
            IOSurfaceGetPixelFormat(iosurface) != code ||
            IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "xr10a8_descriptor", desc, 0, -1);
            return nil;
        }
        const uintptr_t base = (uintptr_t)IOSurfaceGetBaseAddress(iosurface);
        const size_t alloc = IOSurfaceGetAllocSize(iosurface);
        const size_t width = desc.width, height = desc.height;
        NMV2XR10Planes planes{width, rawFormat, 0, 0, IOSurfaceGetBytesPerRow(iosurface), 0};
        if (split || planeCount) {
            const uintptr_t rgb = (uintptr_t)IOSurfaceGetBaseAddressOfPlane(iosurface, 0);
            planes.rgbOffset = rgb >= base ? rgb - base : SIZE_MAX;
            planes.rgbPitch = IOSurfaceGetBytesPerRowOfPlane(iosurface, 0);
        }
        if (split) {
            const uintptr_t alpha = (uintptr_t)IOSurfaceGetBaseAddressOfPlane(iosurface, 1);
            planes.alphaOffset = alpha >= base ? alpha - base : SIZE_MAX;
            planes.alphaPitch = IOSurfaceGetBytesPerRowOfPlane(iosurface, 1);
            if (!planes.rgbPitch || !planes.alphaPitch) {
                planes.rgbPitch = (width * 4 + 63) & ~(size_t)63;
                planes.alphaPitch = (width + 63) & ~(size_t)63;
                planes.rgbOffset = 0;
                planes.alphaOffset = planes.rgbPitch * height;
            }
        }
        const bool valid = base && IOSurfaceGetWidth(iosurface) == width &&
            IOSurfaceGetHeight(iosurface) == height && planes.fits(alloc, height);
        IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);
        if (!valid) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "xr10a8_geometry", desc, 0, -1);
            return nil;
        }
        const size_t first = split ? std::min(planes.rgbOffset, planes.alphaOffset) : planes.rgbOffset;
        const size_t end = !split ? alloc : std::max(planes.rgbOffset + (height - 1) * planes.rgbPitch + width * 4,
                                    planes.alphaOffset + (height - 1) * planes.alphaPitch + width);
        const uint32_t sid = IOSurfaceGetID(iosurface);
        const NMV2PhysRange range = nm_v2_make_phys_range(sid, sid ? 0 : (uintptr_t)iosurface,
            base + first, first, end - first);
        int32_t rc = NM_V2_OK;
        NMV2IoSurfaceShadowRoot *root = [st _acquireShadowRootForDevice:(id<MTLDevice>)self
            iosurface:iosurface physRange:range plane:0 slice:0 origBpr:width * 8
            planeHeight:height lastRowCopyBytes:width * 8 xr10Planes:planes outRc:&rc];
        if (!root) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "xr10a8_shadow", desc, 0, rc);
            return nil;
        }
        const uint16_t fmt = NM_FMT_RGBA16_FLOAT;
        NmV2ResourceInfo view{};
        rc = nm_v2_resource_create_view(st->_dev, root->_res.token_id, root->_res.token_generation,
            root->_res.token_kind, root->_res.token_flags, NM_RES_TEXTURE_2D, 0, root->_shadowViewBytes,
            fmt, (uint32_t)width, (uint32_t)height, root->_shadowBpr, &view);
        if (rc != NM_V2_OK || !view.token_id || !view.gpu_va) {
            if (view.token_id) nm_v2_resource_destroy(st->_dev, view.token_id, view.token_generation,
                                                       view.token_kind, view.token_flags);
            [st _releaseShadowRoot:root];
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "xr10a8_view", desc, fmt, rc);
            return nil;
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = view;
        tex->_iosurface = (IOSurfaceRef)CFRetain(iosurface);
        tex->_hasIosurfaceBacking = YES;
        tex->_iosurfaceShadowRoot = root;
        tex->_ownsShadowRootRef = YES;
        tex->_physRange = range;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = root->_shadowBpr;
        tex->_bytesPerImage = root->_shadowViewBytes;
        tex->_nmPixelFormat = fmt;
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        if (planes.format >= 554) {
            // BGR10_XR / BGR10_XR_sRGB have no alpha channel; force sampled/read alpha to 1.0
            // even while backed by an RGBA16Float linear shadow.
            for (unsigned c = 0; c < 4; ++c) {
                if (tex->_swizzle[c] == NM_A740_SWIZ_ALPHA) {
                    tex->_swizzle[c] = NM_A740_SWIZ_ONE;
                }
            }
        }
        return tex;
    }
    if (id<MTLTexture> converted = nm_v2_converted_ycbcr_texture((id<MTLDevice>)self, desc, iosurface, plane)) {
        return converted;
    }

    const OSType surfFourCC = IOSurfaceGetPixelFormat(iosurface);
    uint16_t ycbcrFmt = NM_FMT_NONE;
    if (planeCount == 2 && plane == 0) {
        if (surfFourCC == 0x34323076u /* '420v' */) ycbcrFmt = NM_FMT_YCBCR_420V;
        else if (surfFourCC == 0x34323066u /* '420f' */) ycbcrFmt = NM_FMT_YCBCR_420F;
        else if (surfFourCC == 0x78343230u /* 'x420' */ ||
                 surfFourCC == 0x78663230u /* 'xf20' */) ycbcrFmt = NM_FMT_YCBCR_P010;
    }
    const uint64_t rawMtlFmt = (uint64_t)desc.pixelFormat;
    // Detect explicit bi-planar YCbCr request (invalid/Apple private YCbCr 500..505) vs explicit
    // single-plane R8/RG8 views (which AVFoundation/CoreAnimation also use on '420v' IOSurfaces).
    const BOOL bindBiPlanarYCbCr =
        (ycbcrFmt != NM_FMT_NONE) &&
        (rawMtlFmt == (uint64_t)MTLPixelFormatInvalid || (rawMtlFmt >= 500u && rawMtlFmt <= 505u));

    // Query IOSurface geometry & base address locklessly first (matching TurnipMetal: avoids
    // 50%+ CA::CG::Queue stalls inside IOSurfaceClientLock IOKit traps on WebKit.GPU). Only
    // fall back to IOSurfaceLock(kIOSurfaceLockReadOnly) if base addresses are not yet mapped
    // or NM_A830_LOCK_IOSURFACE=1 is set.
    const BOOL sForceLockIoSurface = nm_v2_cfg()->lock_iosurface ? YES : NO;
    BOOL lockedIoSurface = NO;
    void *surfBase = sForceLockIoSurface ? nullptr : IOSurfaceGetBaseAddress(iosurface);
    void *planeBase = sForceLockIoSurface ? nullptr
        : ((planeCount > 0) ? IOSurfaceGetBaseAddressOfPlane(iosurface, plane) : surfBase);
    if (!surfBase || !planeBase) {
        const IOReturn lockRc = IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, nullptr);
        if (lockRc != kIOReturnSuccess) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_lock_err", desc, 0, (int32_t)lockRc);
            return nil;
        }
        lockedIoSurface = YES;
        surfBase = IOSurfaceGetBaseAddress(iosurface);
        planeBase = (planeCount > 0) ? IOSurfaceGetBaseAddressOfPlane(iosurface, plane) : surfBase;
    }
    size_t bpr = (planeCount > 0)
        ? IOSurfaceGetBytesPerRowOfPlane(iosurface, plane)
        : IOSurfaceGetBytesPerRow(iosurface);
    size_t planeWidth = (planeCount > 0)
        ? IOSurfaceGetWidthOfPlane(iosurface, plane)
        : IOSurfaceGetWidth(iosurface);
    size_t planeHeight = (planeCount > 0)
        ? IOSurfaceGetHeightOfPlane(iosurface, plane)
        : IOSurfaceGetHeight(iosurface);
    const uint32_t planeCompressionType = (planeCount > 0)
        ? IOSurfaceGetCompressionTypeOfPlane(iosurface, plane)
        : 0u;
    const size_t planeBpe = (planeCount > 0)
        ? IOSurfaceGetBytesPerElementOfPlane(iosurface, plane)
        : IOSurfaceGetBytesPerElement(iosurface);
    const size_t planeElemW = (planeCount > 0)
        ? IOSurfaceGetElementWidthOfPlane(iosurface, plane)
        : IOSurfaceGetElementWidth(iosurface);
    const size_t planeElemH = (planeCount > 0)
        ? IOSurfaceGetElementHeightOfPlane(iosurface, plane)
        : IOSurfaceGetElementHeight(iosurface);
    void *plane1Base = bindBiPlanarYCbCr ? IOSurfaceGetBaseAddressOfPlane(iosurface, 1) : nullptr;
    size_t plane1Bpr = bindBiPlanarYCbCr ? IOSurfaceGetBytesPerRowOfPlane(iosurface, 1) : 0;
    size_t plane1Height = bindBiPlanarYCbCr ? IOSurfaceGetHeightOfPlane(iosurface, 1) : 0;
    const size_t allocSize = IOSurfaceGetAllocSize(iosurface);
    // 'b3a8' (RGB10A8_2P_XR10) reports bpr==0 per plane on macOS 27; compute linear 64B-aligned plane layout.
    if (bpr == 0 && surfBase && surfFourCC == 0x62336138u /* 'b3a8' */ && planeCount == 2 && plane < 2) {
        const size_t sw = IOSurfaceGetWidth(iosurface);
        const size_t sh = IOSurfaceGetHeight(iosurface);
        const size_t row0 = (sw * 4u + 63u) & ~(size_t)63u;
        const size_t row1 = (sw + 63u) & ~(size_t)63u;
        if (sw > 0 && sh > 0 && row0 * sh + row1 * sh <= allocSize) {
            planeBase = (uint8_t *)surfBase + ((plane == 0) ? 0u : (row0 * sh));
            bpr = (plane == 0) ? row0 : row1;
            planeHeight = sh;
        }
    }
    uint64_t nextPlaneRel = (uint64_t)allocSize;
    uint64_t p1NextPlaneRel = (uint64_t)allocSize;
    if (surfBase && planeBase && planeCount > 1) {
        const uintptr_t sAddr = (uintptr_t)surfBase;
        const uintptr_t p0Addr = (uintptr_t)planeBase;
        const uintptr_t p1Addr = (uintptr_t)plane1Base;
        for (size_t pi = 0; pi < planeCount; ++pi) {
            void *otherBase = IOSurfaceGetBaseAddressOfPlane(iosurface, pi);
            if (!otherBase) continue;
            const uintptr_t oAddr = (uintptr_t)otherBase;
            if (oAddr < sAddr) continue;
            const uint64_t oRel = (uint64_t)(oAddr - sAddr);
            if (pi != plane && oAddr > p0Addr && oRel < nextPlaneRel) {
                nextPlaneRel = oRel;
            }
            if (bindBiPlanarYCbCr && plane1Base && pi != 1 && oAddr > p1Addr && oRel < p1NextPlaneRel) {
                p1NextPlaneRel = oRel;
            }
        }
    }
    if (lockedIoSurface) {
        IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);
    }

    if (!surfBase || !planeBase || allocSize == 0 || planeHeight == 0) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_empty_geom", desc, 0, 0);
        return nil;
    }
    const uintptr_t surfAddr = (uintptr_t)surfBase;
    const uintptr_t planeAddr = (uintptr_t)planeBase;
    if (planeAddr < surfAddr) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "plane_before_surf", desc, 0, 0);
        return nil;
    }
    const uint64_t planeRelToSurf = (uint64_t)(planeAddr - surfAddr);
    if (planeRelToSurf >= (uint64_t)allocSize || planeRelToSurf >= nextPlaneRel) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "plane_past_alloc", desc, 0, 0);
        return nil;
    }
    if ((uint64_t)bpr > UINT64_MAX / (uint64_t)planeHeight) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "plane_geom_overflow", desc, 0, 0);
        return nil;
    }

    const uint64_t pageSz = nm_v2_import_page_size();
    const uint64_t pageMask = pageSz - 1ULL;
    const uint64_t pageAlignedBase = ((uint64_t)surfAddr) & ~pageMask;
    const uint64_t headSlack = (uint64_t)surfAddr - pageAlignedBase;
    if ((uint64_t)allocSize > UINT64_MAX - headSlack - pageMask) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "pin_size_overflow", desc, 0, 0);
        return nil;
    }
    const uint64_t totalPinBytes = (headSlack + (uint64_t)allocSize + pageMask) & ~pageMask;
    if (totalPinBytes == 0ULL || totalPinBytes > UINT64_MAX - pageAlignedBase) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "pin_range_overflow", desc, 0, 0);
        return nil;
    }
    const uint64_t planeOffsetFromPage = (uint64_t)planeAddr - pageAlignedBase;
    const uint64_t planeRegionLimit = nextPlaneRel - planeRelToSurf;
    const uint16_t fmt = bindBiPlanarYCbCr ? ycbcrFmt : nm_v2_map_mtl_pixel_format(rawMtlFmt);

    // M2-2: Match onepluspad-2pro-macos `SurfacePixels.h` UBWC 5.0 scanout contract:
    // A single-plane 4 B/px compressed IOSurface (e.g. WindowServer '&BGA' Agx/Universal
    // scanout) with width >= 64, 4 KiB-aligned plane offset, and enough room for
    // flags + macrotiles is scanned out directly by Sm8750Dpu as UBWC 5.0 (NM_LAYOUT_UBWC_4).
    BOOL isCompressedUbwc = NO;
    NmA740Ubwc4Layout ubwcLayout{};
    if (planeCompressionType && planeCount == 1 && !bindBiPlanarYCbCr) {
        const size_t elemPixels = std::max<size_t>(1, planeElemW * planeElemH);
        if (planeBpe % elemPixels == 0 && planeBpe / elemPixels == 4) {
            const auto view = scanoutView(planeWidth, planeHeight, planeRelToSurf, planeRegionLimit,
                                          planeOffsetFromPage, desc.width, desc.height, fmt, ubwcLayout);
            if (view == ScanoutView::Incompatible) {
                nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "ubwc_view_mismatch", desc, fmt, -1);
                return nil;
            }
            isCompressedUbwc = view == ScanoutView::Ubwc;
            if (isCompressedUbwc) bpr = ubwcLayout.pixel_pitch;
        }
    }
    // A compressed plane gets its pitch from the layout, not the linear row hint.
    if (!bpr) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_empty_geom", desc, 0, 0);
        return nil;
    }
    if (!isCompressedUbwc && planeCompressionType != 0u && planeCompressionType != 2u /* Agx */) {
        const size_t elemPixels = (planeElemW * planeElemH) ? (planeElemW * planeElemH) : 1u;
        const size_t bpp = (planeBpe % elemPixels == 0u) ? (planeBpe / elemPixels) : 0u;
        if (bpp > 0u && planeWidth > 0u) {
            bpr = (planeWidth * bpp + 63u) & ~(size_t)63u;
        }
    }

    const uint64_t rawPlaneBytes = isCompressedUbwc
        ? ubwcLayout.total_bo_bytes
        : ((uint64_t)bpr * (uint64_t)planeHeight);
    const uint64_t planeBytes = (rawPlaneBytes <= planeRegionLimit) ? rawPlaneBytes : planeRegionLimit;
    if (planeBytes == 0) {
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "zero_plane_bytes", desc, 0, 0);
        return nil;
    }

    const uint32_t surfId = IOSurfaceGetID(iosurface);
    const uint64_t fallbackPtr = (surfId == 0u) ? (uint64_t)(uintptr_t)iosurface : 0ULL;
    const NMV2PhysRange p0PhysRange =
        nm_v2_make_phys_range(surfId, fallbackPtr, (uint64_t)planeAddr, planeRelToSurf, planeBytes);

    // Validate bi-planar plane 1 geometry upfront so per-plane direct/shadow decision is exact (#510).
    uint64_t p1Rel = 0ULL;
    uint64_t p1OffPage = 0ULL;
    uint64_t p1Bytes = 0ULL;
    uint32_t uvW = 0u;
    uint32_t uvH = 0u;
    uint16_t plane1Fmt = NM_FMT_NONE;
    NMV2PhysRange p1PhysRange{};
    if (bindBiPlanarYCbCr) {
        if (!plane1Base || plane1Bpr == 0 || plane1Height == 0 ||
            (uintptr_t)plane1Base < surfAddr ||
            (uint64_t)plane1Bpr > UINT64_MAX / (uint64_t)plane1Height) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "ycbcr_plane1_geom_err", desc, fmt, -1);
            return nil;
        }
        p1Rel = (uint64_t)((uintptr_t)plane1Base - surfAddr);
        if (p1Rel >= (uint64_t)allocSize || p1Rel >= p1NextPlaneRel) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "ycbcr_plane1_oob", desc, fmt, -1);
            return nil;
        }
        p1OffPage = (uint64_t)((uintptr_t)plane1Base) - pageAlignedBase;
        const uint64_t p1Limit = p1NextPlaneRel - p1Rel;
        const uint64_t p1Raw = (uint64_t)plane1Bpr * (uint64_t)plane1Height;
        p1Bytes = (p1Raw <= p1Limit) ? p1Raw : p1Limit;
        if (p1Bytes == 0ULL) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "ycbcr_plane1_zero", desc, fmt, -1);
            return nil;
        }
        uvW = (uint32_t)((desc.width + 1u) / 2u);
        uvH = (uint32_t)plane1Height;
        plane1Fmt = (ycbcrFmt == NM_FMT_YCBCR_P010) ? NM_FMT_RG16_UNORM : NM_FMT_RG8_UNORM;
        p1PhysRange = nm_v2_make_phys_range(surfId, fallbackPtr, (uint64_t)(uintptr_t)plane1Base, p1Rel, p1Bytes);
    }

    const BOOL p0NeedsShadow = isCompressedUbwc ? NO : nm_v2_plane_needs_shadow((uint64_t)bpr, planeOffsetFromPage);
    const BOOL p1NeedsShadow = bindBiPlanarYCbCr && nm_v2_plane_needs_shadow((uint64_t)plane1Bpr, p1OffPage);

    // #510 P1 #10 / #11 / F4 / P5-10: Unconditionally validate subresource layout (single 2D level
    // of `MTLTextureType2D` only — rejecting 1D, 1DArray, 2DArray even with arrayLength=1, multi-mip,
    // multi-slice, cube, and 3D/depth>1 on BOTH direct AND shadow paths!) and plane 0 / plane 1 row
    // bounds BEFORE taking EITHER the all-direct fast path OR shadow path!
    const NSUInteger reqMips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    const NSUInteger reqSlices = nm_v2_total_slices_for_desc(desc);
    if (fmt == NM_FMT_NONE || desc.width > UINT32_MAX || desc.height > UINT32_MAX ||
        desc.textureType != MTLTextureType2D ||
        reqMips > 1 || reqSlices > 1 || desc.depth > 1) {
        if (p0NeedsShadow || p1NeedsShadow) {
            st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);
            st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        }
        nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_unsupported_fmt_or_dims", desc, fmt, -1);
        return nil;
    }
    size_t p0LastRowBytes = bpr;
    {
        const uint32_t p0Bpp = bindBiPlanarYCbCr
            ? ((ycbcrFmt == NM_FMT_YCBCR_P010) ? 2u : 1u)
            : nm_v2_bytes_per_pixel(fmt);
        if (!nm_v2_validate_iosurface_plane_rows(bpr, planeHeight, planeBytes, desc.width, desc.height,
                                                 p0Bpp, p0NeedsShadow, &p0LastRowBytes)) {
            if (p0NeedsShadow || p1NeedsShadow) {
                st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);
                st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            }
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_p0_bounds_err", desc, fmt, -1);
            return nil;
        }
    }
    size_t p1LastRowBytes = plane1Bpr;
    uint32_t effUvH = uvH;
    if (bindBiPlanarYCbCr) {
        const uint32_t p1Bpp = (ycbcrFmt == NM_FMT_YCBCR_P010) ? 4u : 2u;
        const NSUInteger reqUvH = (desc.height + 1u) / 2u;
        if (!nm_v2_validate_iosurface_plane_rows(plane1Bpr, plane1Height, p1Bytes, (NSUInteger)uvW, reqUvH,
                                                 p1Bpp, p1NeedsShadow, &p1LastRowBytes)) {
            if (p0NeedsShadow || p1NeedsShadow) {
                st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);
                st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            }
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_p1_bounds_err", desc, fmt, -1);
            return nil;
        }
        effUvH = (uint32_t)reqUvH;
    }

    // ========================================================================
    // FAST PATH: 100% Zero-Copy Direct Import (completely untouched when all
    // required planes satisfy A740 64B pitch & base alignment — WindowServer!)
    // ========================================================================
    if (!p0NeedsShadow && !p1NeedsShadow) {
        const BOOL wantRo = nm_v2_is_strict_ro_texture_usage(desc.usage);
        int32_t rootRc = NM_V2_OK;
        NMV2IoSurfaceRoot *root = [st _acquireIoSurfaceRootForDevice:(id<MTLDevice>)self
                                                           iosurface:iosurface
                                                     pageAlignedBase:pageAlignedBase
                                                       totalPinBytes:totalPinBytes
                                                         iosurfaceId:surfId
                                                         pixelFormat:fmt
                                                               width:(uint32_t)desc.width
                                                              height:(uint32_t)desc.height
                                                         strideBytes:(uint32_t)bpr
                                                     wantGpuReadOnly:wantRo
                                                               outRc:&rootRc];
        if (!root) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_alloc_err", desc, fmt, rootRc, st->_dev);
            return nil;
        }

        uint64_t viewBytes = planeBytes;
        if (!isCompressedUbwc && planeCount <= 1 && !bindBiPlanarYCbCr && planeHeight <= (size_t)(UINT64_MAX - 3u)) {
            const uint64_t alignedH = ((uint64_t)planeHeight + 3ULL) & ~3ULL;
            if (bpr > 0 && alignedH <= UINT64_MAX / (uint64_t)bpr) {
                const uint64_t gmemPaddedBytes = (uint64_t)bpr * alignedH;
                if (gmemPaddedBytes > planeBytes &&
                    gmemPaddedBytes <= planeRegionLimit &&
                    planeOffsetFromPage <= root->_res.size_bytes &&
                    gmemPaddedBytes <= root->_res.size_bytes - planeOffsetFromPage) {
                    viewBytes = gmemPaddedBytes;
                }
            }
        }
        const uint16_t viewLayout = isCompressedUbwc ? NM_LAYOUT_UBWC_4 : NM_LAYOUT_LINEAR;
        NmV2ResourceInfo activeInfo{};
        const int32_t viewRc = nm_v2_resource_create_view_with_layout(
            st->_dev, root->_res.token_id, root->_res.token_generation,
            root->_res.token_kind, root->_res.token_flags,
            NM_RES_EXTERNAL_IOSURFACE, viewLayout, planeOffsetFromPage, viewBytes,
            fmt, (uint32_t)desc.width, (uint32_t)desc.height,
            (uint32_t)bpr, &activeInfo);
        if (viewRc != NM_V2_OK) {
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "iosurface_view_err", desc, fmt, viewRc, st->_dev);
            [st _releaseIoSurfaceRoot:root];
            return nil;
        }

        NmV2ResourceInfo plane1Info{};
        if (bindBiPlanarYCbCr) {
            if (nm_v2_resource_create_view(st->_dev, root->_res.token_id, root->_res.token_generation,
                                           root->_res.token_kind, root->_res.token_flags,
                                           NM_RES_EXTERNAL_IOSURFACE, p1OffPage, p1Bytes,
                                           plane1Fmt, uvW, effUvH, (uint32_t)plane1Bpr,
                                           &plane1Info) != NM_V2_OK ||
                plane1Info.token_id == 0 || plane1Info.gpu_va == 0ULL) {
                nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "ycbcr_plane1_err", desc, fmt, -1);
                nm_v2_resource_destroy(st->_dev, activeInfo.token_id, activeInfo.token_generation,
                                       activeInfo.token_kind, activeInfo.token_flags);
                [st _releaseIoSurfaceRoot:root];
                return nil;
            }
        }

        st->_diagDirectIoSurfaceImports.fetch_add(1ULL, std::memory_order_relaxed);
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = activeInfo;
        tex->_iosurfaceRoot = root;
        tex->_physRange = p0PhysRange;
        tex->_plane1PhysRange = p1PhysRange;
        tex->_plane1Res = plane1Info;
        tex->_desc = [desc copy];
        CFRetain(iosurface);
        tex->_iosurface = iosurface;
        tex->_hasIosurfaceBacking = YES;
        tex->_iosurfacePlane = plane;
        tex->_bytesPerRow = bpr;
        tex->_plane1BytesPerRow = plane1Bpr;
        tex->_bytesPerImage = (NSUInteger)planeBytes;
        tex->_bufferOffset = (NSUInteger)planeOffsetFromPage;
        tex->_nmPixelFormat = fmt;
        tex->_layout = viewLayout;
        tex->_gpuReadOnly = ((root->_gpuAccessMask & 2u) == 0u);
        if (!nm_v2_is_window_server_proc() && !tex->_gpuReadOnly &&
            (isCompressedUbwc || nm_v2_is_xr10_format(fmt))) {
            root->_isUbwcOrXr10Publisher = YES;
        }
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        if (nm_v2_diag_trace_enabled()) {
            nm_v2_tracef("TRC tex-ios tex=%p ios=%u %ux%u bpr=%lu fmt=%u root=%p ro=%d shadow=0",
                         (__bridge void *)tex, surfId, (unsigned)desc.width, (unsigned)desc.height,
                         (unsigned long)bpr, (unsigned)fmt, (__bridge void *)root,
                         tex->_gpuReadOnly ? 1 : 0);
        }
        return tex;
    }

    // ========================================================================
    // #510 SHADOW PATH: Per-plane 64B-pitched GPU shadow backing strictly for
    // planes that fail A740 64B pitch or offset alignment (e.g. CoreImage 32B).
    // ========================================================================
    st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);

    NMV2IoSurfaceRoot *directRoot = nil;
    NMV2IoSurfaceShadowRoot *p0ShadowRoot = nil;
    NMV2IoSurfaceShadowRoot *p1ShadowRoot = nil;
    NmV2ResourceInfo activeInfo{};
    NmV2ResourceInfo plane1Info{};
    NSUInteger activeGpuBpr = bpr;
    NSUInteger activePlane1GpuBpr = plane1Bpr;
    NSUInteger activeViewBytes = (NSUInteger)planeBytes;
    NSUInteger activeBufOffset = (NSUInteger)planeOffsetFromPage;
    BOOL activeGpuRo = NO;

    auto cleanupPartial = [&]() {
        if (plane1Info.token_id != 0) {
            nm_v2_resource_destroy(st->_dev, plane1Info.token_id, plane1Info.token_generation,
                                   plane1Info.token_kind, plane1Info.token_flags);
            plane1Info = NmV2ResourceInfo{};
        }
        if (activeInfo.token_id != 0) {
            nm_v2_resource_destroy(st->_dev, activeInfo.token_id, activeInfo.token_generation,
                                   activeInfo.token_kind, activeInfo.token_flags);
            activeInfo = NmV2ResourceInfo{};
        }
        if (p1ShadowRoot) { [st _releaseShadowRoot:p1ShadowRoot]; p1ShadowRoot = nil; }
        if (p0ShadowRoot) { [st _releaseShadowRoot:p0ShadowRoot]; p0ShadowRoot = nil; }
        if (directRoot) { [st _releaseIoSurfaceRoot:directRoot]; directRoot = nil; }
    };

    // Acquire direct root ONLY if at least one plane is direct (bi-planar mixed alignment).
    const BOOL needDirectRoot = (!p0NeedsShadow) || (bindBiPlanarYCbCr && !p1NeedsShadow);
    if (needDirectRoot) {
        const BOOL wantRo = nm_v2_is_strict_ro_texture_usage(desc.usage);
        int32_t dRc = NM_V2_OK;
        directRoot = [st _acquireIoSurfaceRootForDevice:(id<MTLDevice>)self
                                              iosurface:iosurface
                                        pageAlignedBase:pageAlignedBase
                                          totalPinBytes:totalPinBytes
                                            iosurfaceId:surfId
                                            pixelFormat:fmt
                                                  width:(uint32_t)desc.width
                                                 height:(uint32_t)desc.height
                                            strideBytes:(uint32_t)(p0NeedsShadow ? plane1Bpr : bpr)
                                        wantGpuReadOnly:wantRo
                                                  outRc:&dRc];
        if (!directRoot) {
            st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_mixed_direct_err", desc, fmt, dRc, st->_dev);
            return nil;
        }
    }

    // Build plane 0 (shadow OR direct).
    if (p0NeedsShadow) {
        int32_t srRc = NM_V2_OK;
        p0ShadowRoot = [st _acquireShadowRootForDevice:(id<MTLDevice>)self
                                             iosurface:iosurface
                                             physRange:p0PhysRange
                                                 plane:plane
                                                 slice:0
                                               origBpr:bpr
                                           planeHeight:planeHeight
                                      lastRowCopyBytes:p0LastRowBytes
                                             xr10Planes:NMV2XR10Planes{}
                                                 outRc:&srRc];
        if (!p0ShadowRoot) {
            cleanupPartial();
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p0_root_err", desc, fmt, srRc, st->_dev);
            return nil;
        }
        // Pass exact `shadowViewBytes` (shadowBpr * planeHeight, NOT page-rounded alloc size!) so
        // GMEM 16x4 row/height padding checks remain strictly honest!
        const int32_t vrc = nm_v2_resource_create_view(
            st->_dev, p0ShadowRoot->_res.token_id, p0ShadowRoot->_res.token_generation,
            p0ShadowRoot->_res.token_kind, p0ShadowRoot->_res.token_flags,
            NM_RES_TEXTURE_2D, 0ULL, p0ShadowRoot->_shadowViewBytes,
            fmt, (uint32_t)desc.width, (uint32_t)desc.height,
            p0ShadowRoot->_shadowBpr, &activeInfo);
        if (vrc != NM_V2_OK || activeInfo.token_id == 0 || activeInfo.gpu_va == 0ULL) {
            cleanupPartial();
            st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p0_view_err", desc, fmt, vrc, st->_dev);
            return nil;
        }
        activeGpuBpr = (NSUInteger)p0ShadowRoot->_shadowBpr;
        activeViewBytes = (NSUInteger)p0ShadowRoot->_shadowViewBytes;
        activeBufOffset = 0;
        activeGpuRo = NO;
    } else {
        const int32_t vrc = nm_v2_resource_create_view(
            st->_dev, directRoot->_res.token_id, directRoot->_res.token_generation,
            directRoot->_res.token_kind, directRoot->_res.token_flags,
            NM_RES_EXTERNAL_IOSURFACE, planeOffsetFromPage, planeBytes,
            fmt, (uint32_t)desc.width, (uint32_t)desc.height,
            (uint32_t)bpr, &activeInfo);
        if (vrc != NM_V2_OK || activeInfo.token_id == 0 || activeInfo.gpu_va == 0ULL) {
            cleanupPartial();
            st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
            nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p0_direct_view_err", desc, fmt, vrc, st->_dev);
            return nil;
        }
        activeGpuRo = ((directRoot->_gpuAccessMask & 2u) == 0u);
    }

    // Build plane 1 for bi-planar YCbCr (shadow OR direct independently!).
    if (bindBiPlanarYCbCr) {
        if (p1NeedsShadow) {
            int32_t sr1Rc = NM_V2_OK;
            p1ShadowRoot = [st _acquireShadowRootForDevice:(id<MTLDevice>)self
                                                 iosurface:iosurface
                                                 physRange:p1PhysRange
                                                     plane:1
                                                     slice:0
                                                   origBpr:plane1Bpr
                                               planeHeight:plane1Height
                                          lastRowCopyBytes:p1LastRowBytes
                                             xr10Planes:NMV2XR10Planes{}
                                                     outRc:&sr1Rc];
            if (!p1ShadowRoot) {
                cleanupPartial();
                nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p1_root_err", desc, fmt, sr1Rc, st->_dev);
                return nil;
            }
            const int32_t v1rc = nm_v2_resource_create_view(
                st->_dev, p1ShadowRoot->_res.token_id, p1ShadowRoot->_res.token_generation,
                p1ShadowRoot->_res.token_kind, p1ShadowRoot->_res.token_flags,
                NM_RES_TEXTURE_2D, 0ULL, p1ShadowRoot->_shadowViewBytes,
                plane1Fmt, uvW, effUvH, p1ShadowRoot->_shadowBpr, &plane1Info);
            if (v1rc != NM_V2_OK || plane1Info.token_id == 0 || plane1Info.gpu_va == 0ULL) {
                cleanupPartial();
                st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
                nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p1_view_err", desc, fmt, v1rc, st->_dev);
                return nil;
            }
            activePlane1GpuBpr = (NSUInteger)p1ShadowRoot->_shadowBpr;
        } else {
            const int32_t v1rc = nm_v2_resource_create_view(
                st->_dev, directRoot->_res.token_id, directRoot->_res.token_generation,
                directRoot->_res.token_kind, directRoot->_res.token_flags,
                NM_RES_EXTERNAL_IOSURFACE, p1OffPage, p1Bytes,
                plane1Fmt, uvW, effUvH, (uint32_t)plane1Bpr, &plane1Info);
            if (v1rc != NM_V2_OK || plane1Info.token_id == 0 || plane1Info.gpu_va == 0ULL) {
                cleanupPartial();
                st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
                nm_v2_log_nil_tex("newTextureWithDescriptor:iosurface:plane:", "shadow_p1_direct_view_err", desc, fmt, v1rc, st->_dev);
                return nil;
            }
        }
    }

    NMV2Texture *tex = [[NMV2Texture alloc] init];
    tex->_device = (id<MTLDevice>)self;
    tex->_backendBox = st->_backendBox;
    tex->_res = activeInfo;
    tex->_iosurfaceRoot = directRoot;
    tex->_iosurfaceShadowRoot = p0ShadowRoot;
    tex->_plane1ShadowRoot = p1ShadowRoot;
    tex->_ownsShadowRootRef = (p0ShadowRoot != nil || p1ShadowRoot != nil);
    tex->_physRange = p0PhysRange;
    tex->_plane1PhysRange = p1PhysRange;
    tex->_plane1Res = plane1Info;
    tex->_desc = [desc copy];
    CFRetain(iosurface);
    tex->_iosurface = iosurface;
    tex->_hasIosurfaceBacking = YES;
    tex->_iosurfacePlane = plane;
    tex->_bytesPerRow = activeGpuBpr;
    tex->_plane1BytesPerRow = activePlane1GpuBpr;
    tex->_bytesPerImage = activeViewBytes;
    tex->_bufferOffset = activeBufOffset;
    tex->_nmPixelFormat = fmt;
    tex->_gpuReadOnly = activeGpuRo;
    nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
    return tex;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                 iosurface:(IOSurfaceRef)iosurface
                                     plane:(NSUInteger)plane
                                     slice:(NSUInteger)slice {
    if (slice == 0) {
        return [self newTextureWithDescriptor:desc iosurface:iosurface plane:plane];
    }
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !desc || !iosurface || desc.width == 0 || desc.height == 0 || desc.sampleCount > 1) {
        return nil;
    }
    const size_t planeCount = IOSurfaceGetPlaneCount(iosurface);
    if ((planeCount == 0 && plane != 0) || (planeCount > 0 && plane >= planeCount)) return nil;
    if (IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) return nil;
    void *surfBase = IOSurfaceGetBaseAddress(iosurface);
    void *planeBase = (planeCount > 0) ? IOSurfaceGetBaseAddressOfPlane(iosurface, plane) : surfBase;
    const size_t bpr = (planeCount > 0) ? IOSurfaceGetBytesPerRowOfPlane(iosurface, plane)
                                        : IOSurfaceGetBytesPerRow(iosurface);
    const size_t planeHeight = (planeCount > 0) ? IOSurfaceGetHeightOfPlane(iosurface, plane)
                                                : IOSurfaceGetHeight(iosurface);
    const size_t allocSize = IOSurfaceGetAllocSize(iosurface);
    uint64_t nextPlaneRel = (uint64_t)allocSize;
    if (surfBase && planeBase && planeCount > 1) {
        const uintptr_t sAddr = (uintptr_t)surfBase;
        const uintptr_t pAddr = (uintptr_t)planeBase;
        for (size_t pi = 0; pi < planeCount; ++pi) {
            if (pi == plane) continue;
            void *ob = IOSurfaceGetBaseAddressOfPlane(iosurface, pi);
            if (!ob || (uintptr_t)ob < sAddr || (uintptr_t)ob <= pAddr) continue;
            const uint64_t oRel = (uint64_t)((uintptr_t)ob - sAddr);
            if (oRel < nextPlaneRel) nextPlaneRel = oRel;
        }
    }
    IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);
    if (!surfBase || !planeBase || allocSize == 0 || bpr == 0 || planeHeight == 0) return nil;

    const uintptr_t surfAddr = (uintptr_t)surfBase;
    const uintptr_t planeAddr = (uintptr_t)planeBase;
    if (planeAddr < surfAddr) return nil;
    const uint64_t planeRel = (uint64_t)(planeAddr - surfAddr);
    if (planeRel >= (uint64_t)allocSize || planeRel >= nextPlaneRel) return nil;
    // #510 P0 #3 / P2 #15: Never let a multi-plane surface bleed `plane:0 slice:1` into another plane,
    // while allowing a valid final row that omits trailing padding beyond `width * bpp`!
    if ((uint64_t)bpr > UINT64_MAX / (uint64_t)planeHeight) return nil;
    const uint64_t sliceStride = (uint64_t)bpr * (uint64_t)planeHeight;
    const uint64_t planeRegionLimit = nextPlaneRel - planeRel;
    if (sliceStride == 0 || (uint64_t)slice > (planeRegionLimit / sliceStride)) return nil;
    const uint64_t sliceOff = (uint64_t)slice * sliceStride;
    if (sliceOff >= planeRegionLimit) return nil;
    const uint64_t sliceAccessible = std::min<uint64_t>(sliceStride, planeRegionLimit - sliceOff);
    const uint64_t relBase = planeRel + sliceOff;

    const uint64_t pageSz = nm_v2_import_page_size();
    const uint64_t pageMask = pageSz - 1ULL;
    const uint64_t pageAlignedBase = ((uint64_t)surfAddr) & ~pageMask;
    const uint64_t headSlack = (uint64_t)surfAddr - pageAlignedBase;
    if ((uint64_t)allocSize > UINT64_MAX - headSlack - pageMask) return nil;
    const uint64_t totalPinBytes = (headSlack + (uint64_t)allocSize + pageMask) & ~pageMask;
    if (totalPinBytes == 0ULL || totalPinBytes > UINT64_MAX - pageAlignedBase) return nil;
    const uint64_t sliceOffsetFromPage = headSlack + relBase;
    const BOOL sliceNeedsShadow = nm_v2_plane_needs_shadow((uint64_t)bpr, sliceOffsetFromPage);
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    const uint32_t bpp = nm_v2_bytes_per_pixel(fmt);
    const NSUInteger reqMips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    const NSUInteger reqSlices = nm_v2_total_slices_for_desc(desc);
    size_t sliceLastRowBytes = bpr;
    if (fmt == NM_FMT_NONE || bpp == 0 || desc.width > UINT32_MAX || desc.height > UINT32_MAX ||
        desc.textureType != MTLTextureType2D ||
        reqMips > 1 || reqSlices > 1 || desc.depth > 1 ||
        !nm_v2_validate_iosurface_plane_rows(bpr, planeHeight, sliceAccessible, desc.width, desc.height,
                                             bpp, sliceNeedsShadow, &sliceLastRowBytes)) {
        if (sliceNeedsShadow) {
            st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);
            st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        }
        return nil;
    }
    const uint32_t surfId = IOSurfaceGetID(iosurface);
    const uint64_t fallbackPtr = (surfId == 0u) ? (uint64_t)(uintptr_t)iosurface : 0ULL;
    const NMV2PhysRange slicePhysRange =
        nm_v2_make_phys_range(surfId, fallbackPtr, (uint64_t)surfAddr + relBase, relBase, sliceAccessible);

    if (!sliceNeedsShadow) {
        const BOOL wantRo = nm_v2_is_strict_ro_texture_usage(desc.usage);
        int32_t rootRc = NM_V2_OK;
        NMV2IoSurfaceRoot *root = [st _acquireIoSurfaceRootForDevice:(id<MTLDevice>)self
                                                           iosurface:iosurface
                                                     pageAlignedBase:pageAlignedBase
                                                       totalPinBytes:totalPinBytes
                                                         iosurfaceId:surfId
                                                         pixelFormat:fmt
                                                               width:(uint32_t)desc.width
                                                              height:(uint32_t)desc.height
                                                         strideBytes:(uint32_t)bpr
                                                     wantGpuReadOnly:wantRo
                                                               outRc:&rootRc];
        if (!root) {
            return nil;
        }
        NmV2ResourceInfo activeInfo{};
        if (nm_v2_resource_create_view(st->_dev, root->_res.token_id, root->_res.token_generation,
                                       root->_res.token_kind, root->_res.token_flags,
                                       NM_RES_EXTERNAL_IOSURFACE, sliceOffsetFromPage, sliceAccessible,
                                       fmt, (uint32_t)desc.width, (uint32_t)desc.height,
                                       (uint32_t)bpr, &activeInfo) != NM_V2_OK) {
            [st _releaseIoSurfaceRoot:root];
            return nil;
        }
        st->_diagDirectIoSurfaceImports.fetch_add(1ULL, std::memory_order_relaxed);
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = (id<MTLDevice>)self;
        tex->_backendBox = st->_backendBox;
        tex->_res = activeInfo;
        tex->_iosurfaceRoot = root;
        tex->_physRange = slicePhysRange;
        tex->_desc = [desc copy];
        CFRetain(iosurface);
        tex->_iosurface = iosurface;
        tex->_hasIosurfaceBacking = YES;
        tex->_iosurfacePlane = plane;
        tex->_bytesPerRow = bpr;
        tex->_bytesPerImage = (NSUInteger)sliceAccessible;
        tex->_bufferOffset = (NSUInteger)sliceOffsetFromPage;
        tex->_nmPixelFormat = fmt;
        tex->_gpuReadOnly = ((root->_gpuAccessMask & 2u) == 0u);
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        return tex;
    }

    // #510: Non-64B-aligned non-zero slice -> 64B-pitched GPU shadow root keyed by physical range!
    st->_diagShadowImportAttempts.fetch_add(1ULL, std::memory_order_relaxed);
    int32_t srRc = NM_V2_OK;
    NMV2IoSurfaceShadowRoot *sr = [st _acquireShadowRootForDevice:(id<MTLDevice>)self
                                                        iosurface:iosurface
                                                        physRange:slicePhysRange
                                                            plane:plane
                                                            slice:slice
                                                          origBpr:bpr
                                                      planeHeight:planeHeight
                                                 lastRowCopyBytes:sliceLastRowBytes
                                             xr10Planes:NMV2XR10Planes{}
                                                            outRc:&srRc];
    if (!sr) return nil;
    NmV2ResourceInfo activeInfo{};
    if (nm_v2_resource_create_view(st->_dev, sr->_res.token_id, sr->_res.token_generation,
                                   sr->_res.token_kind, sr->_res.token_flags,
                                   NM_RES_TEXTURE_2D, 0ULL, sr->_shadowViewBytes,
                                   fmt, (uint32_t)desc.width, (uint32_t)desc.height,
                                   sr->_shadowBpr, &activeInfo) != NM_V2_OK ||
        activeInfo.token_id == 0 || activeInfo.gpu_va == 0ULL) {
        [st _releaseShadowRoot:sr];
        st->_diagShadowImportFails.fetch_add(1ULL, std::memory_order_relaxed);
        return nil;
    }
    NMV2Texture *tex = [[NMV2Texture alloc] init];
    tex->_device = (id<MTLDevice>)self;
    tex->_backendBox = st->_backendBox;
    tex->_res = activeInfo;
    tex->_iosurfaceShadowRoot = sr;
    tex->_ownsShadowRootRef = YES;
    tex->_physRange = slicePhysRange;
    tex->_desc = [desc copy];
    CFRetain(iosurface);
    tex->_iosurface = iosurface;
    tex->_hasIosurfaceBacking = YES;
    tex->_iosurfacePlane = plane;
    tex->_bytesPerRow = (NSUInteger)sr->_shadowBpr;
    tex->_bytesPerImage = (NSUInteger)sr->_shadowViewBytes;
    tex->_bufferOffset = 0;
    tex->_nmPixelFormat = fmt;
    tex->_gpuReadOnly = NO;
    nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
    if (nm_v2_diag_trace_enabled()) {
        nm_v2_tracef("TRC tex-ios tex=%p ios=%u %ux%u bpr=%lu fmt=%u shadow=1 sr=%p",
                     (__bridge void *)tex, IOSurfaceGetID(iosurface), (unsigned)desc.width,
                     (unsigned)desc.height, (unsigned long)sr->_shadowBpr, (unsigned)fmt,
                     (__bridge void *)sr);
    }
    return tex;
}

- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes
                                     length:(NSUInteger)length
                                 descriptor:(MTLTextureDescriptor *)desc
                                deallocator:(void (^)(void *pointer, NSUInteger length))deallocator {
    if (!bytes || length == 0 || !desc || desc.width == 0 || desc.height == 0 || desc.sampleCount > 1) {
        nm_v2_oslog_err("newTexNoCopy -> nil (invalid_args bytes=%p len=%lu fmt=%lu %lux%lu)",
                        bytes, (unsigned long)length,
                        (unsigned long)(desc ? desc.pixelFormat : 0),
                        (unsigned long)(desc ? desc.width : 0),
                        (unsigned long)(desc ? desc.height : 0));
        return nil;
    }
    const BOOL wantRo =
        ((desc.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) == 0);
    const MTLResourceOptions opts =
        MTLResourceStorageModeShared | (wantRo ? (MTLResourceOptions)(1UL << 24) : 0);
    id<MTLBuffer> buf = [self newBufferWithBytesNoCopy:bytes
                                                length:length
                                               options:opts
                                           deallocator:deallocator];
    if (!buf) return nil;
    const NSUInteger bpr = [self requiredLinearTextureBytesPerRowForDescriptor:desc];
    return [buf newTextureWithDescriptor:desc offset:0 bytesPerRow:bpr];
}

- (id<MTLTexture>)newTiledTextureWithBytesNoCopy:(void *)bytes
                                          length:(NSUInteger)length
                                     deallocator:(void (^)(void *pointer, NSUInteger length))deallocator
                                      descriptor:(MTLTextureDescriptor *)desc
                                          offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bytesPerRow {
    if (!bytes || length == 0 || !desc || desc.width == 0 || desc.height == 0 || desc.sampleCount > 1) {
        nm_v2_oslog_err("newTiledTexNoCopy -> nil (invalid_args bytes=%p len=%lu fmt=%lu %lux%lu off=%lu bpr=%lu)",
                        bytes, (unsigned long)length,
                        (unsigned long)(desc ? desc.pixelFormat : 0),
                        (unsigned long)(desc ? desc.width : 0),
                        (unsigned long)(desc ? desc.height : 0),
                        (unsigned long)offset, (unsigned long)bytesPerRow);
        return nil;
    }
    const BOOL wantRo =
        ((desc.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) == 0);
    const MTLResourceOptions opts =
        MTLResourceStorageModeShared | (wantRo ? (MTLResourceOptions)(1UL << 24) : 0);
    id<MTLBuffer> buf = [self newBufferWithBytesNoCopy:bytes
                                                length:length
                                               options:opts
                                           deallocator:deallocator];
    if (!buf) return nil;
    return [(NMV2Buffer *)buf newLinearTextureWithDescriptor:desc
                                                      offset:offset
                                                 bytesPerRow:bytesPerRow
                                               bytesPerImage:0];
}

- (id<MTLTexture>)newTiledTextureWithBytesNoCopy:(void *)bytes
                                          length:(NSUInteger)length
                                      descriptor:(MTLTextureDescriptor *)desc
                                          offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bytesPerRow {
    return [self newTiledTextureWithBytesNoCopy:bytes
                                         length:length
                                    deallocator:nil
                                     descriptor:desc
                                         offset:offset
                                    bytesPerRow:bytesPerRow];
}

- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length
                                            options:(MTLResourceOptions)options {
    (void)options;
    const NSUInteger sz = (length + 63u) & ~((NSUInteger)63u);
    return MTLSizeAndAlign{ sz ? sz : 64u, 256u };
}

- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)desc {
    if (!desc || desc.width == 0 || desc.height == 0) {
        return MTLSizeAndAlign{ 0, 256u };
    }
    const NSUInteger reqSampleCount = desc.sampleCount ? desc.sampleCount : 1;
    if (reqSampleCount != 1 && reqSampleCount != 2 && reqSampleCount != 4 && reqSampleCount != 8) {
        return MTLSizeAndAlign{ 0, 4096u };
    }
    const NSUInteger sampleCount = nm_v2_effective_sample_count(reqSampleCount, nm_v2_device_chip_id(self));
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    if (fmt == NM_FMT_NONE ||
        !nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(self), fmt, reqSampleCount))
        return MTLSizeAndAlign{ 0, 4096u };
    const NSUInteger mips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    const BOOL is3D = (desc.textureType == MTLTextureType3D);
    if (is3D && mips > 1) {
        NmV2LinearMipLayout ml3d{};
        if (sampleCount == 1 && !nm_v2_is_depth_stencil_format(fmt) &&
            nm_v2_compute_3d_linear_mip_layout(desc, fmt, mips, &ml3d)) {
            return MTLSizeAndAlign{ (NSUInteger)ml3d.total_bo_bytes, 4096u };
        }
        return MTLSizeAndAlign{ 0, 4096u };
    }
    const NSUInteger slices = is3D ? (desc.depth ? desc.depth : 1) : nm_v2_total_slices_for_desc(desc);
    const BOOL isDepthStencil = nm_v2_is_depth_stencil_format(fmt);
    if (isDepthStencil) {
        if (is3D || (mips > 1 && sampleCount > 1)) {
            return MTLSizeAndAlign{ 0, 4096u };
        }
        if (mips > 1) {
            NmV2LinearMipLayout ml{};
            if (nm_v2_compute_tiled63_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                                 (uint32_t)mips, (uint32_t)slices, &ml)) {
                return MTLSizeAndAlign{ (NSUInteger)ml.total_bo_bytes, 4096u };
            }
            return MTLSizeAndAlign{ 0, 4096u };
        }
        if (slices == 1 && nm_v2_heap_depth_wants_ubwc(fmt, nm_v2_device_chip_id(self))) {
            NmA740Ubwc4Layout ubwc{};
            if (nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                             (uint32_t)sampleCount, 1u, 1u, &ubwc) == NM_EMIT_OK) {
                return MTLSizeAndAlign{ (NSUInteger)ubwc.total_bo_bytes, 4096u };
            }
        }
        NmA740Tiled63Layout tiled{};
        if (nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                           (uint32_t)sampleCount, (uint32_t)slices, &tiled) == NM_EMIT_OK) {
            return MTLSizeAndAlign{ (NSUInteger)tiled.total_bo_bytes, 4096u };
        }
        return MTLSizeAndAlign{ 0, 4096u };
    }
    const uint16_t heapColorLayout = nm_v2_heap_color_layout_for_desc(
        desc, fmt, sampleCount, mips, is3D, slices, nm_v2_device_chip_id(self),
        nm_v2_a830_color_layouts_for(self));
    if (heapColorLayout == NM_LAYOUT_UBWC_4) {
        NmA740Ubwc4Layout ubwc{};
        if (nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                         1u, 1u, 1u, &ubwc) == NM_EMIT_OK) {
            return MTLSizeAndAlign{ (NSUInteger)ubwc.total_bo_bytes, 4096u };
        }
    } else if (heapColorLayout == NM_LAYOUT_TILED_6_3) {
        NmA740Tiled63Layout tiled{};
        if (nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                           1u, 1u, &tiled) == NM_EMIT_OK) {
            return MTLSizeAndAlign{ (NSUInteger)tiled.total_bo_bytes, 4096u };
        }
    }
    if (sampleCount == 1 && !is3D && (mips > 1 || slices > 1)) {
        NmV2LinearMipLayout ml{};
        if (nm_v2_compute_linear_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                            (uint32_t)mips, (uint32_t)slices, &ml) == NM_V2_OK) {
            return MTLSizeAndAlign{ (NSUInteger)ml.total_bo_bytes, 4096u };
        }
        return MTLSizeAndAlign{ 0, 4096u };
    }
    const BOOL isBc = (nm_v2_is_bc_format(fmt) != 0u);
    const uint32_t alignedW = isBc ? (uint32_t)desc.width : (((uint32_t)desc.width + 15u) & ~15u);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t rawRows = ((uint32_t)desc.height + bh - 1u) / bh;
    const uint32_t alignedRows = isBc ? ((rawRows + 3u) & ~3u) : (uint32_t)nm_v2_linear_alloc_height(desc, sampleCount);
    const uint32_t pitch =
        nm_v2_required_linear_bytes_per_row_msaa(fmt, alignedW, (uint32_t)sampleCount);
    if (pitch == 0 || alignedRows == 0 || (uint64_t)alignedRows > (UINT64_MAX / (uint64_t)pitch)) return MTLSizeAndAlign{ 0, 256u };
    const uint64_t rawSlice = (uint64_t)pitch * (uint64_t)alignedRows;
    if (slices > 1) {
        const uint64_t sliceStride = (rawSlice + 4095ULL) & ~4095ULL;
        const uint64_t total = sliceStride * (uint64_t)slices;
        return MTLSizeAndAlign{ (NSUInteger)total, 4096u };
    }
    const uint64_t total = (rawSlice + 255ULL) & ~255ULL;
    return MTLSizeAndAlign{ (NSUInteger)total, 256u };
}

- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev || !descriptor || descriptor.size == 0) return nil;
    const bool sLogAllocs = nm_v2_cfg()->log_allocs;
    const uint64_t alignedSize = ((uint64_t)descriptor.size + 4095ULL) & ~4095ULL;
    if (sLogAllocs) {
        nm_v2_diag_logf("PRE-HEAP size=%llu MiB", (unsigned long long)(alignedSize >> 20));
    }
    NmV2ResourceInfo info{};
    int32_t heapRc = nm_v2_resource_alloc(st->_dev, NM_RES_HEAP, alignedSize, 4096, NM_FMT_NONE,
                                          (uint32_t)alignedSize, 1, (uint32_t)alignedSize,
                                          0, &info);
    if (heapRc != NM_V2_OK) {
        [st _reclaimGpuMemoryForAllocFailure];
        info = NmV2ResourceInfo{};
        heapRc = nm_v2_resource_alloc(st->_dev, NM_RES_HEAP, alignedSize, 4096, NM_FMT_NONE,
                                      (uint32_t)alignedSize, 1, (uint32_t)alignedSize,
                                      0, &info);
        if (heapRc != NM_V2_OK) {
            char errBuf[256];
            NmV2MemoryStats ms{};
            (void)nm_v2_device_memory_stats(st->_dev, &ms);
            nm_v2_oslog_err("newHeap -> nil (rc=%d size=%llu active=%u alloc_mb=%llu detail=%s)",
                            heapRc, (unsigned long long)alignedSize, ms.active_resources,
                            (unsigned long long)(ms.allocated_bytes >> 20),
                            nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf)));
            return nil;
        }
    }
    NMV2Heap *heap = [[NMV2Heap alloc] init];
    heap->_device = (id<MTLDevice>)self;
    heap->_backendBox = st->_backendBox;
    heap->_res = info;
    heap->_desc = [descriptor copy];
    heap->_freeRanges.push_back({0ULL, info.size_bytes});
    heap->_usedBytes = 0ULL;
    return heap;
}

- (nullable id<MTLResidencySet>)newResidencySetWithDescriptor:(MTLResidencySetDescriptor *)desc
                                                        error:(NSError * _Nullable * _Nullable)error {
    if (error) *error = nil;
    if (!desc) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"MTLResidencySetDescriptor is nil");
        return nil;
    }
    NMV2ResidencySet *rs = [[NMV2ResidencySet alloc] init];
    if (!rs) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate NMV2ResidencySet");
        return nil;
    }
    rs->_device = (id<MTLDevice>)self;
    if (desc.label) rs->_label = [desc.label copy];
    if (desc.initialCapacity > 0) {
        rs->_pending = [[NSMutableOrderedSet alloc] initWithCapacity:desc.initialCapacity];
    }
    if (!rs->_pending) rs->_pending = [[NSMutableOrderedSet alloc] init];
    rs->_committed = @[];
    return rs;
}

- (id<MTLCommandQueue>)newCommandQueue {
    return [self newCommandQueueWithMaxCommandBufferCount:64];
}

- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)maxCount {
    if (maxCount > (NSUInteger)LONG_MAX) return nil;
    NMV2DeviceState *st = nm_v2_state(self);
    NMV2CommandQueue *q = [[NMV2CommandQueue alloc] init];
    if (!q) return nil;
    q->_device = (id<MTLDevice>)self;
    q->_backendBox = st ? st->_backendBox : nil;
    dispatch_queue_attr_t qAttr = dispatch_queue_attr_make_with_autorelease_frequency(
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0),
        DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
    q->_submitQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.submit", qAttr);
    q->_callbackQueue = dispatch_queue_create("org.blu-sharky.NativeAdrenoMetalV2.callback", qAttr);
    if (!q->_submitQueue || !q->_callbackQueue) {
        return nil;
    }
    dispatch_queue_set_specific(q->_submitQueue, &kNMV2SubmitQueueKey, (__bridge void *)q, nullptr);
    if (st && st->_useRealtimeExecutors) {
        q->_rtSubmitExecutor = nm_v2_rt_sync::RealtimeExecutor::create("org.blu-sharky.NativeAdrenoMetalV2.rt-submit");
        q->_rtCallbackExecutor = nm_v2_rt_sync::RealtimeExecutor::create("org.blu-sharky.NativeAdrenoMetalV2.rt-callback");
    }
    q->_maxCommandBufferCount = maxCount ?: 64;
    q->_availableBuffers = dispatch_semaphore_create((long)q->_maxCommandBufferCount);
    if (!q->_availableBuffers) return nil;
    if (st && st->_useRealtimeExecutors) {
        q->_gpuPriority = 0; // WindowServer compositor stays on High (Ring 0)
        q->_bgPriority = 0;
    } else {
        q->_gpuPriority = 2; // Normal client apps default to Ring 1
        q->_bgPriority = 3;
    }
    return q;
}


- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(id)descriptor {
    NSUInteger maxCount = 64;
    if (descriptor && [descriptor respondsToSelector:@selector(maxCommandBufferCount)]) {
        const NSUInteger mc = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, @selector(maxCommandBufferCount));
        if (mc > 0) maxCount = mc;
    }
    id<MTLCommandQueue> q = [self newCommandQueueWithMaxCommandBufferCount:maxCount];
    if ([q isKindOfClass:[NMV2CommandQueue class]] && descriptor) {
        NMV2CommandQueue *nq = (NMV2CommandQueue *)q;
        SEL glQSel = sel_registerName("isOpenGLQueue");
        if ([descriptor respondsToSelector:glQSel]) {
            nq->_isOpenGLQueue = ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, glQSel);
        }
        SEL glModeSel = sel_registerName("openGLModeEnabled");
        if ([descriptor respondsToSelector:glModeSel]) {
            nq->_openGLModeEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, glModeSel);
        }
    }
    return q;
}

- (id)newResourceGroupFromResources:(const id<MTLResource> __nonnull [__nonnull])resources
                              count:(NSUInteger)count {
    NMV2ResourceGroup *rg = [[NMV2ResourceGroup alloc] init];
    NSMutableArray *held = [[NSMutableArray alloc] initWithCapacity:count];
    if (resources) {
        for (NSUInteger i = 0; i < count; ++i) {
            if (resources[i]) [held addObject:resources[i]];
        }
    }
    rg->_resources = [held copy];
    return rg;
}

- (id)newPipelineLibraryWithFilePath:(NSString *)filepath error:(NSError **)error {
    // RenderBox/CoreAnimation look up precompiled Apple-GPU `.pipelinelib` binaries here.
    // Returning nil + NSError cleanly triggers RenderBox's AIR metallib compilation path!
    if (error) {
        *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                               [NSString stringWithFormat:@"precompiled Apple pipeline library unsupported (%@)",
                                                          filepath ?: @""]);
    }
    return nil;
}

static NSData *nm_v2_extract_air_mtlb_data(const uint8_t *bytes, size_t len, NSData *backingData) {
    if (!bytes || len < 4u) return nil;
    // Strip unused precompiled Apple AGX Mach-O slices from universal FAT32 metallib archives
    // (e.g. QuartzCore/default.metallib is 179.7 MiB total, of which only 2.66 MiB is AIR MTLB),
    // saving ~177 MiB of private dirty RAM per GUI process.
    if (len >= 8u) {
        const uint32_t magicBe = ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
                                 ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
        if (magicBe == 0xcafebabeu) {
            const uint32_t nfat = ((uint32_t)bytes[4] << 24) | ((uint32_t)bytes[5] << 16) |
                                  ((uint32_t)bytes[6] << 8) | (uint32_t)bytes[7];
            if (nfat > 0u && nfat <= 64u && 8u + (size_t)nfat * 20u <= len) {
                bool found = false;
                uint64_t bestVer = 0ULL;
                size_t bestOff = 0u;
                size_t bestSz = 0u;
                for (uint32_t i = 0; i < nfat; ++i) {
                    const uint8_t *arch = bytes + 8u + (size_t)i * 20u;
                    const uint32_t off = ((uint32_t)arch[8] << 24) | ((uint32_t)arch[9] << 16) |
                                         ((uint32_t)arch[10] << 8) | (uint32_t)arch[11];
                    const uint32_t sz = ((uint32_t)arch[12] << 24) | ((uint32_t)arch[13] << 16) |
                                        ((uint32_t)arch[14] << 8) | (uint32_t)arch[15];
                    if (sz < 88u || (size_t)off > len || (size_t)sz > len - (size_t)off) continue;
                    const uint8_t *s = bytes + off;
                    const uint32_t smagic = (uint32_t)s[0] | ((uint32_t)s[1] << 8) |
                                            ((uint32_t)s[2] << 16) | ((uint32_t)s[3] << 24);
                    if (smagic != 0x424c544du) continue; // "MTLB"
                    const uint16_t vmaj = (uint16_t)s[6] | ((uint16_t)s[7] << 8);
                    const uint16_t vmin = (uint16_t)s[8] | ((uint16_t)s[9] << 8);
                    const uint16_t omaj = (uint16_t)s[12] | ((uint16_t)s[13] << 8);
                    const uint16_t omin = (uint16_t)s[14] | ((uint16_t)s[15] << 8);
                    const uint64_t ver = ((uint64_t)vmaj << 48) | ((uint64_t)vmin << 32) |
                                         ((uint64_t)omaj << 16) | (uint64_t)omin;
                    if (!found || ver > bestVer) {
                        found = true;
                        bestVer = ver;
                        bestOff = off;
                        bestSz = sz;
                    }
                }
                if (found && bestSz < len) {
                    return [NSData dataWithBytes:(bytes + bestOff) length:bestSz];
                }
            }
        }
    }
    if (backingData && ![backingData isKindOfClass:[NSMutableData class]]) {
        return backingData;
    }
    return [NSData dataWithBytes:bytes length:len];
}

- (id<MTLLibrary>)_newLibraryFromMetallibNSData:(NSData *)data error:(NSError **)error {
    if (!data || data.length < 4) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"empty or invalid metallib data");
        return nil;
    }
#if NM_V2_HAS_AIR_COMPILER
    NSData *compactData = nm_v2_extract_air_mtlb_data((const uint8_t *)data.bytes, data.length, data);
    if (!compactData || compactData.length < 4) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"empty or invalid metallib slice");
        return nil;
    }
    NmAirFunctionDesc *funcs = nullptr;
    uint32_t count = 0;
    const NmAirStatus st = nm_air_metallib_list_functions(
        (const uint8_t *)compactData.bytes, compactData.length, 0, &funcs, &count);
    if (st != NM_AIR_OK || !funcs || count == 0) {
        if (funcs) nm_air_metallib_free_functions(funcs);
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   [NSString stringWithFormat:@"nm_air_metallib_list_functions failed (status=%d)", (int)st]);
        }
        return nil;
    }
    NMV2Library *lib = [[NMV2Library alloc] init];
    lib->_device = (id<MTLDevice>)self;
    lib->_metallibData = compactData;
    lib->_functions = [[NSMutableDictionary alloc] initWithCapacity:count];
    lib->_externFunctionNames = [[NSMutableArray alloc] init];
    for (uint32_t i = 0; i < count; ++i) {
        NSString *fnName = [NSString stringWithUTF8String:funcs[i].name];
        if (!fnName || fnName.length == 0) continue;
        NMV2Function *fn = [[NMV2Function alloc] init];
        fn->_device = (id<MTLDevice>)self;
        fn->_name = fnName;
        fn->_metallibData = lib->_metallibData;
        switch (funcs[i].stage) {
            case NM_AIR_STAGE_VERTEX:   fn->_functionType = MTLFunctionTypeVertex; break;
            case NM_AIR_STAGE_FRAGMENT: fn->_functionType = MTLFunctionTypeFragment; break;
            case NM_AIR_STAGE_COMPUTE:  fn->_functionType = MTLFunctionTypeKernel; break;
            case NM_AIR_STAGE_EXTERN:
                fn->_functionType = MTLFunctionTypeVisible;
                [lib->_externFunctionNames addObject:fnName];
                break;
            default:                    fn->_functionType = MTLFunctionTypeVisible; break;
        }
        memcpy(fn->_bitCodeHash, funcs[i].sha256, 32);
        lib->_functions[fnName] = fn;
    }
    nm_air_metallib_free_functions(funcs);
    if (lib->_functions.count == 0) {
        if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"metallib contained zero valid functions");
        return nil;
    }
    return lib;
#else
    if (error) {
        *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                               @"AIR metallib loading requires cpp/air-to-nir compiler linked");
    }
    return nil;
#endif
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
    if (!data) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"dispatch_data_t is nil");
        return nil;
    }
    const void *mappedPtr = nullptr;
    size_t mappedSize = 0u;
    dispatch_data_t mapped = dispatch_data_create_map(data, &mappedPtr, &mappedSize);
    if (mapped && mappedPtr && mappedSize >= 4u) {
        NSData *compact = nm_v2_extract_air_mtlb_data((const uint8_t *)mappedPtr, mappedSize, nil);
        mapped = nil;
        return [self _newLibraryFromMetallibNSData:compact error:error];
    }
    NSMutableData *buf = [[NSMutableData alloc] initWithCapacity:dispatch_data_get_size(data)];
    dispatch_data_apply(data, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
        (void)region; (void)offset;
        if (buffer && size > 0) [buf appendBytes:buffer length:size];
        return true;
    });
    return [self _newLibraryFromMetallibNSData:buf error:error];
}

static NSData *nm_v2_mmap_read_file(const char *path) {
    if (!path || path[0] == '\0') return nil;
    const int fd = open(path, O_RDONLY);
    if (fd < 0) return nil;
    struct stat st{};
    constexpr uint64_t kMaxMetallibBytes = 256ULL * 1024ULL * 1024ULL;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
        (uint64_t)st.st_size > kMaxMetallibBytes) {
        close(fd);
        return nil;
    }
    const size_t sz = (size_t)st.st_size;
    struct statfs sfs{};
    const bool roMount = (fstatfs(fd, &sfs) == 0 && (sfs.f_flags & MNT_RDONLY) != 0u);
    if (roMount) {
        void *mapped = mmap(nullptr, sz, PROT_READ, MAP_PRIVATE, fd, 0);
        close(fd);
        if (mapped == MAP_FAILED || !mapped) return nil;
        return [[NSData alloc] initWithBytesNoCopy:mapped length:sz deallocator:^(void *bytes, NSUInteger length) {
            if (bytes && length > 0) (void)munmap(bytes, length);
        }];
    }
    NSMutableData *buf = [[NSMutableData alloc] initWithLength:sz];
    if (!buf) {
        close(fd);
        return nil;
    }
    uint8_t *dst = (uint8_t *)buf.mutableBytes;
    size_t got = 0;
    while (got < sz) {
        const ssize_t n = read(fd, dst + got, sz - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return nil;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    if (got != sz) return nil;
    return buf;
}

- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error {
    if (!url) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"metallib URL is nil");
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
    if (!data && url.isFileURL && url.path.length > 0) {
        data = nm_v2_mmap_read_file(url.path.UTF8String);
        if (data && error) *error = nil;
    }
    if (!data) return nil;
    return [self _newLibraryFromMetallibNSData:data error:error];
}

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)filepath error:(NSError **)error {
    if (!filepath || filepath.length == 0) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"metallib filepath is empty");
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:filepath options:NSDataReadingMappedIfSafe error:error];
    if (!data) {
        data = nm_v2_mmap_read_file(filepath.UTF8String);
        if (data && error) *error = nil;
    }
    if (!data) return nil;
    return [self _newLibraryFromMetallibNSData:data error:error];
}

- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error {
    NSURL *url = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!url) {
        if (error) {
            *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"default.metallib not found in bundle");
        }
        return nil;
    }
    return [self newLibraryWithURL:url error:error];
}

- (id<MTLLibrary>)newDefaultLibrary {
    // Contract 7 strict honesty: load real default.metallib if present; NEVER fabricate dummy functions.
    return [self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:nil];
}

#if NM_V2_HAS_AIR_COMPILER
typedef void (^NMV2CodeGenReply)(int32_t status, const void *reply, size_t length, const char *message);

// Persistent 16 MiB-stack worker for Apple's Metal front end (MTLCompiler DAG stitching &
// source compilation), adapted from ios-on-switch-lmao compiler_large_stack.h:
// reuses one persistent pthread across compiles (eliminating per-call 16 MiB pthread_create/join),
// floors live compiles at QOS_CLASS_UTILITY so background priority cannot stall holding the front end,
// and priority-orders waiters with pthread_override_qos_class_start_np active boost.
static inline qos_class_t nm_v2_floor_live_qos(qos_class_t qos) {
    if (qos == QOS_CLASS_UNSPECIFIED) return QOS_CLASS_USER_INTERACTIVE;
    return qos < QOS_CLASS_UTILITY ? QOS_CLASS_UTILITY : qos;
}

static constexpr uint32_t kNMV2MaxCompilerWorkers = 8u;
static constexpr uint32_t kNMV2DefaultCompilerWorkers = 4u;

class NMV2LargeStackPool {
public:
    static constexpr size_t kStackBytes = 16u << 20;

    explicit NMV2LargeStackPool(uint32_t maxWorkers)
        : maxWorkers_(std::max(1u, std::min(maxWorkers, kNMV2MaxCompilerWorkers))) {}

    uint32_t maxWorkers() const { return maxWorkers_; }

    bool run(void (^body)(uint32_t slotIdx), qos_class_t callerQos = qos_class_self()) {
        std::unique_lock<std::mutex> g(lock_);
        qos_class_t reqQos = nm_v2_floor_live_qos(callerQos);

        int slotIdx = acquireSlotLocked(g, reqQos);
        if (slotIdx < 0) return false;

        Slot &slot = slots_[slotIdx];
        const qos_class_t launchQos = std::max(reqQos, maxWaitingQosLocked());
        slot.busy = true;
        slot.activeTaskRunning = true;
        slot.block = body;
        slot.activeQos = launchQos;
        slot.done = false;
        ++activeCount_;
        if (activeCount_ > peakActive_) peakActive_ = activeCount_;

        slot.wake.notify_one();
        if (!waiting_.empty() && (findIdleStartedLocked() >= 0 || findUnstartedLocked() >= 0)) {
            slotFree_.notify_all();
        }
        slot.finished.wait(g, [&] { return slot.done; });

        const uint64_t doneJobs = ++jobs_;
        const uint64_t boosts = qosBoosts_;
        const uint64_t waitHits = contendedWaits_;
        const uint32_t startedNow = startedCount_;
        const uint32_t peakNow = peakActive_;
        if (activeCount_ > 0) --activeCount_;
        slot.busy = false;
        g.unlock();
        slotFree_.notify_all();

        const bool sLogAll = nm_v2_cfg()->log_large_stack;
        if (sLogAll || doneJobs == 1 || (doneJobs % 16) == 0) {
            fprintf(stderr, "[NM-V2 pid=%d] LargeStackPool jobs=%llu workers=%u/%u peak=%u contended=%llu qos_boosts=%llu\n",
                    (int)getpid(), (unsigned long long)doneJobs,
                    (unsigned)startedNow, (unsigned)maxWorkers_, (unsigned)peakNow,
                    (unsigned long long)waitHits, (unsigned long long)boosts);
        }
        return true;
    }

private:
    struct Waiting {
        uint64_t seq = 0;
        qos_class_t qos = QOS_CLASS_UTILITY;
    };

    struct Slot {
        NMV2LargeStackPool *pool = nullptr;
        uint32_t index = 0;
        pthread_t thread{};
        bool started = false;
        bool failed = false;
        bool busy = false;
        bool activeTaskRunning = false;
        bool done = false;
        void (^block)(uint32_t) = nullptr;
        qos_class_t activeQos = QOS_CLASS_UTILITY;
        std::vector<pthread_override_t> activeOverrides;
        std::condition_variable wake;
        std::condition_variable finished;
    };

    int findIdleStartedLocked() const {
        for (uint32_t i = 0; i < maxWorkers_; ++i) {
            if (slots_[i].started && !slots_[i].busy) return (int)i;
        }
        return -1;
    }

    int findUnstartedLocked() const {
        for (uint32_t i = 0; i < maxWorkers_; ++i) {
            if (!slots_[i].started && !slots_[i].failed && !slots_[i].busy) return (int)i;
        }
        return -1;
    }

    bool startSlotLocked(uint32_t idx) {
        Slot &slot = slots_[idx];
        slot.pool = this;
        slot.index = idx;
        pthread_attr_t attr;
        if (pthread_attr_init(&attr) != 0) {
            slot.failed = true;
            return false;
        }
        const bool ok = (pthread_attr_setstacksize(&attr, kStackBytes) == 0) &&
                        (pthread_create(&slot.thread, &attr, &NMV2LargeStackPool::entry, &slot) == 0);
        pthread_attr_destroy(&attr);
        if (ok) {
            slot.started = true;
            ++startedCount_;
            return true;
        }
        slot.failed = true;
        return false;
    }

    int tryClaimOrStartSlotLocked() {
        int idx = findIdleStartedLocked();
        if (idx >= 0) return idx;
        while ((idx = findUnstartedLocked()) >= 0) {
            if (startSlotLocked((uint32_t)idx)) return idx;
        }
        return -1;
    }

    int acquireSlotLocked(std::unique_lock<std::mutex> &g, qos_class_t &reqQos) {
        if (waiting_.empty()) {
            int idx = tryClaimOrStartSlotLocked();
            if (idx >= 0) return idx;
        }
        if (startedCount_ == 0 && findUnstartedLocked() < 0) return -1;

        const uint64_t seq = nextSeq_++;
        waiting_.push_back({seq, reqQos});
        boostActiveLocked(reqQos);

        int claimed = -1;
        slotFree_.wait(g, [&] {
            if (!isNextWaiterLocked(seq)) return false;
            claimed = tryClaimOrStartSlotLocked();
            return claimed >= 0 || (startedCount_ == 0 && findUnstartedLocked() < 0);
        });
        for (auto it = waiting_.begin(); it != waiting_.end(); ++it) {
            if (it->seq == seq) {
                if (it->qos > reqQos) reqQos = it->qos;
                waiting_.erase(it);
                break;
            }
        }
        if (claimed < 0) {
            slotFree_.notify_all();
        }
        return claimed;
    }

    qos_class_t maxWaitingQosLocked() const {
        qos_class_t best = QOS_CLASS_UTILITY;
        for (const Waiting &w : waiting_) {
            if (w.qos > best) best = w.qos;
        }
        return best;
    }

    bool isNextWaiterLocked(uint64_t seq) const {
        const Waiting *best = nullptr;
        for (const Waiting &w : waiting_) {
            if (!best || w.qos > best->qos || (w.qos == best->qos && w.seq < best->seq)) {
                best = &w;
            }
        }
        return best && best->seq == seq;
    }

    void boostActiveLocked(qos_class_t target) {
        ++contendedWaits_;
        for (uint32_t i = 0; i < maxWorkers_; ++i) {
            Slot &slot = slots_[i];
            if (!slot.started || !slot.activeTaskRunning || target <= slot.activeQos) continue;
            slot.activeQos = target;
            if (pthread_override_t tok = pthread_override_qos_class_start_np(slot.thread, target, 0)) {
                slot.activeOverrides.push_back(tok);
                ++qosBoosts_;
            }
        }
    }

    static void *entry(void *arg) {
        Slot *slot = static_cast<Slot *>(arg);
        slot->pool->loop(*slot);
        return nullptr;
    }

    void loop(Slot &slot) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        std::unique_lock<std::mutex> g(lock_);
        for (;;) {
            slot.wake.wait(g, [&] { return slot.block != nullptr; });
            void (^work)(uint32_t) = slot.block;
            const qos_class_t qos = slot.activeQos;
            const uint32_t idx = slot.index;
            slot.block = nullptr;
            g.unlock();

            pthread_set_qos_class_self_np(qos, 0);
            @autoreleasepool {
                work(idx);
            }

            std::vector<pthread_override_t> toEnd;
            g.lock();
            slot.activeTaskRunning = false;
            toEnd.swap(slot.activeOverrides);
            g.unlock();

            for (pthread_override_t tok : toEnd) {
                if (tok) pthread_override_qos_class_end_np(tok);
            }
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

            g.lock();
            slot.done = true;
            slot.finished.notify_one();
        }
    }

    uint32_t maxWorkers_ = kNMV2DefaultCompilerWorkers;
    uint32_t startedCount_ = 0;
    uint32_t activeCount_ = 0;
    uint32_t peakActive_ = 0;
    std::mutex lock_;
    std::condition_variable slotFree_;
    Slot slots_[kNMV2MaxCompilerWorkers];
    std::vector<Waiting> waiting_;
    uint64_t nextSeq_ = 1;
    uint64_t jobs_ = 0;
    uint64_t contendedWaits_ = 0;
    uint64_t qosBoosts_ = 0;
};

static uint32_t nm_v2_compiler_worker_count(void) {
    static uint32_t sCount = kNMV2DefaultCompilerWorkers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const NMV2RuntimeConfig *cwCfg = nm_v2_cfg();
        if (cwCfg->compiler_workers_set) {
            const uint32_t parsed = cwCfg->compiler_workers;
            if (parsed < 1u) sCount = 1u;
            else if (parsed > kNMV2MaxCompilerWorkers) sCount = kNMV2MaxCompilerWorkers;
            else sCount = parsed;
        }
    });
    return sCount;
}

static void nm_v2_on_large_stack(void (^body)(uint32_t slotIdx)) {
    static NMV2LargeStackPool *sPool = nullptr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sPool = new NMV2LargeStackPool(nm_v2_compiler_worker_count());
    });
    if (!sPool || !sPool->run(body)) {
        static std::mutex sFallbackLock;
        std::lock_guard<std::mutex> guard(sFallbackLock);
        @autoreleasepool {
            body(0u);
        }
    }
}

// Extract a single function's wrapped AIR bitcode slice from an MTLB container for MTLCompiler DAG stitching (request 14).
static NSData *nm_v2_extract_function_bitcode(NSData *metallib, NSString *funcName) {
    if (!metallib || !funcName || metallib.length < 88) return nil;
    const uint8_t *file = (const uint8_t *)metallib.bytes;
    const size_t length = metallib.length;
    const char *wanted = funcName.UTF8String;
    if (!file || !wanted || memcmp(file, "MTLB", 4) != 0) return nil;
    uint64_t listAt = 0, bitcodeAt = 0, bitcodeSize = 0;
    memcpy(&listAt, file + 24, 8);
    memcpy(&bitcodeAt, file + 72, 8);
    memcpy(&bitcodeSize, file + 80, 8);
    if (listAt > length - 4 || bitcodeAt > length || bitcodeSize > length - bitcodeAt) return nil;
    uint32_t count = 0;
    memcpy(&count, file + listAt, 4);
    size_t at = (size_t)listAt + 4;
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t size = 0;
        if (at > length - 4) return nil;
        memcpy(&size, file + at, 4);
        if (size < 8 || size > length - at) return nil;
        const size_t end = at + size;
        std::string name;
        uint64_t bytes = 0, offset = 0;
        bool sized = false, placed = false;
        for (size_t t = at + 4; t + 4 <= end && memcmp(file + t, "ENDT", 4) != 0;) {
            if (t + 6 > end) return nil;
            uint16_t n = 0;
            memcpy(&n, file + t + 4, 2);
            const uint8_t *v = file + t + 6;
            if (n > end - (t + 6)) return nil;
            if (memcmp(file + t, "NAME", 4) == 0) name.assign((const char *)v, strnlen((const char *)v, n));
            else if (memcmp(file + t, "MDSZ", 4) == 0 && n >= 8) { memcpy(&bytes, v, 8); sized = true; }
            else if (memcmp(file + t, "OFFT", 4) == 0 && n >= 24) { memcpy(&offset, v + 16, 8); placed = true; }
            t += 6 + n;
        }
        if (name == wanted) {
            if (!sized || !placed || offset > bitcodeSize || bytes > bitcodeSize - offset) return nil;
            return [NSData dataWithBytes:file + bitcodeAt + offset length:(NSUInteger)bytes];
        }
        at = end;
    }
    return nil;
}

// Invoke Apple's MTLCompiler.framework codegen service (e.g. request 13 MSL->MTLB, request 14 DAG stitching).
// Each NMV2LargeStackPool worker slot owns its own lazily created MTLCodeGenService handle so multi-threaded
// shader compilers (e.g. Chromium Skia Graphite / Dawn worker pools) compile cold shaders in parallel.
static NSData *nm_v2_mtlcompiler_codegen(uint32_t reqType,
                                         const std::vector<uint8_t> &request,
                                         NSString **outWarnings,
                                         NSString **outFailure) {
    static void *(*sCreateFn)(const char *) = nullptr;
    static void (*sBuild)(void *, void *, uint32_t, const void *, size_t, NMV2CodeGenReply) = nullptr;
    static std::atomic<void *> sServices[kNMV2MaxCompilerWorkers];
    static std::mutex sSvcInitLock;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        for (uint32_t i = 0; i < kNMV2MaxCompilerWorkers; ++i) {
            sServices[i].store(nullptr, std::memory_order_relaxed);
        }
        static const char kFramework[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework";
        std::string path = std::string(kFramework) + "/MTLCompiler";
        void *library = dlopen(path.c_str(), RTLD_NOW);
        if (!library) {
            static const char kPrefix[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework/Versions/";
            for (uint32_t i = 0, n = _dyld_image_count(); i < n && !library; ++i) {
                const char *imgName = _dyld_get_image_name(i);
                const char *slash = imgName ? strrchr(imgName, '/') : nullptr;
                if (!imgName || !strstr(imgName, "/Metal.framework/") || !slash || strcmp(slash, "/Metal") != 0) continue;
                unsigned long size = 0;
                const char *strings = (const char *)getsectiondata(
                    (const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__cstring", &size);
                for (unsigned long at = 0; strings && at + sizeof(kPrefix) < size;) {
                    const char *text = strings + at;
                    const size_t len = strnlen(text, size - at);
                    if (strncmp(text, kPrefix, sizeof(kPrefix) - 1) == 0 &&
                        len > sizeof(kPrefix) && strcmp(text + len - 12, "/MTLCompiler") == 0) {
                        path.assign(text, len);
                        library = dlopen(path.c_str(), RTLD_NOW);
                        break;
                    }
                    at += len + 1;
                }
            }
        }
        if (!library && access((std::string(kFramework) + "/Versions/Current/MTLCompiler").c_str(), R_OK) == 0) {
            path = std::string(kFramework) + "/Versions/Current/MTLCompiler";
            library = dlopen(path.c_str(), RTLD_NOW);
        }
        if (!library) {
            unsigned long highest = 0;
            NSArray<NSString *> *entries = [[NSFileManager defaultManager]
                contentsOfDirectoryAtPath:[@(kFramework) stringByAppendingString:@"/Versions"] error:nil];
            for (NSString *entry in entries) {
                const unsigned long ver = strtoul(entry.UTF8String, nullptr, 10);
                if (ver > highest && [entry isEqualToString:[NSString stringWithFormat:@"%lu", ver]]) {
                    highest = ver;
                }
            }
            if (highest > 0) {
                path = std::string(kFramework) + "/Versions/" + std::to_string(highest) + "/MTLCompiler";
                library = dlopen(path.c_str(), RTLD_NOW);
            }
        }
        sCreateFn = library ? (void *(*)(const char *))dlsym(library, "MTLCodeGenServiceCreate") : nullptr;
        sBuild = library ? (void (*)(void *, void *, uint32_t, const void *, size_t, NMV2CodeGenReply))dlsym(library, "MTLCodeGenServiceBuildRequest") : nullptr;
        void *svc0 = (sCreateFn && sBuild) ? sCreateFn("native-metal-v2") : nullptr;
        sServices[0].store(svc0, std::memory_order_release);
        nm_v2_diag_logf("MTLCompiler init path=%s service0=%p build=%p workers=%u",
                        path.c_str(), svc0, (void *)sBuild, nm_v2_compiler_worker_count());
    });
    if (!sServices[0].load(std::memory_order_acquire) || !sBuild) {
        if (outFailure) *outFailure = @"MTLCompiler.framework codegen service unavailable";
        return nil;
    }
    __block NSData *metallib = nil;
    __block NSString *warned = nil;
    __block NSString *message = nil;
    __block bool called = false;
    nm_v2_on_large_stack(^(uint32_t slotIdx) {
        const uint32_t safeSlot = (slotIdx < kNMV2MaxCompilerWorkers) ? slotIdx : 0u;
        void *slotService = sServices[safeSlot].load(std::memory_order_acquire);
        if (!slotService) {
            std::lock_guard<std::mutex> initGuard(sSvcInitLock);
            slotService = sServices[safeSlot].load(std::memory_order_relaxed);
            if (!slotService && sCreateFn) {
                slotService = sCreateFn("native-metal-v2");
                if (slotService) {
                    sServices[safeSlot].store(slotService, std::memory_order_release);
                    nm_v2_diag_logf("MTLCompiler lazy slot=%u service=%p", safeSlot, slotService);
                }
            }
        }
        if (!slotService) {
            message = @"MTLCompiler slot codegen service unavailable";
            return;
        }
        sBuild(slotService, nullptr, reqType, request.data(), request.size(),
               ^(int32_t status, const void *reply, size_t length, const char *why) {
            called = true;
            uint32_t header = 0, warning = 0;
            if (reply && length >= 16) {
                memcpy(&header, (const uint8_t *)reply + 8, 4);
                memcpy(&warning, (const uint8_t *)reply + 12, 4);
            }
            if (status != 0 || !reply || length < 16 || (uint64_t)header + (uint64_t)warning > length) {
                message = (why && *why)
                    ? [NSString stringWithUTF8String:why]
                    : [NSString stringWithFormat:@"MTLCompiler failed (status=%d)", status];
                return;
            }
            if (warning > 0) {
                warned = [[NSString alloc] initWithBytes:(const uint8_t *)reply + header
                                                  length:warning
                                                encoding:NSUTF8StringEncoding];
            }
            metallib = [NSData dataWithBytes:(const uint8_t *)reply + header + warning
                                      length:length - header - warning];
        });
    });
    if (!called && !message) message = @"MTLCompiler did not answer";
    if (outWarnings) *outWarnings = warned;
    if (outFailure) *outFailure = message;
    return message ? nil : metallib;
}
#endif

#if NM_V2_HAS_AIR_COMPILER || defined(NM_V2_HOST_TEST)
static NSString *nm_v2_msl_quote_arg(NSString *text) {
    if (!text) return @"";
    if ([text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@" \t\"\'"]].location == NSNotFound) {
        return text;
    }
    NSString *escaped = [[text stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                         stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    return [NSString stringWithFormat:@"\"%@\"", escaped];
}

static NSString *nm_v2_msl_cache_dir(BOOL *outMetalSandboxNaming) {
    static NSString *sDir = nil;
    static BOOL sMetalNaming = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (nm_v2_disk_cache_disabled()) {  // NATIVE_METAL_DISABLE_DISK_CACHE=1 or the boot word nm-disk-cache=0
            return;
        }
        BOOL metalNaming = NO;
        sDir = [nm_v2_pick_writable_cache_dir(@"NativeAdrenoMetalV2-msl-cache",
                                              "libraries", NO, &metalNaming) copy];
        sMetalNaming = metalNaming;
    });
    if (outMetalSandboxNaming) *outMetalSandboxNaming = sMetalNaming;
    return sDir;
}

static NSString *nm_v2_msl_modules_cache_dir(void) {
    static NSString *sDir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sDir = [nm_v2_pick_writable_cache_dir(@"NativeAdrenoMetalV2-msl-modules",
                                              nullptr, YES, nullptr) copy];
    });
    return sDir;
}

static NSString *nm_v2_msl_compile_args(MTLCompileOptions *options, NSString **outCacheKeyArgs) {
    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:@"--driver-mode=metal", @"-x", @"metal", nil];
    const NSUInteger version = (options && options.languageVersion)
        ? (NSUInteger)options.languageVersion
        : (NSUInteger)MTLLanguageVersion3_1;
    const unsigned major = (unsigned)(version >> 16);
    const unsigned minor = (unsigned)(version & 0xffffu);
    [args addObject:[NSString stringWithFormat:(major >= 3u ? @"-std=metal%u.%u" : @"-std=macos-metal%u.%u"), major, minor]];

    const SEL modeSel = sel_registerName("mathMode");
    const SEL fnSel = sel_registerName("mathFloatingPointFunctions");
    NSString *modeName = nil;
    NSString *fnName = nil;
    if (options && [options respondsToSelector:modeSel] && [options respondsToSelector:fnSel]) {
        switch (((NSInteger (*)(id, SEL))objc_msgSend)(options, modeSel)) {
            case 0 /* MTLMathModeSafe */: modeName = @"safe"; break;
            case 1 /* MTLMathModeRelaxed */: modeName = @"relaxed"; break;
            case 2 /* MTLMathModeFast */: modeName = @"fast"; break;
            default: break;
        }
        switch (((NSInteger (*)(id, SEL))objc_msgSend)(options, fnSel)) {
            case 0 /* MTLMathFloatingPointFunctionsFast */: fnName = @"fast"; break;
            case 1 /* MTLMathFloatingPointFunctionsPrecise */: fnName = @"precise"; break;
            default: break;
        }
    }
    if (modeName && fnName) {
        [args addObject:[@"-fmetal-math-mode=" stringByAppendingString:modeName]];
        [args addObject:[@"-fmetal-math-fp32-functions=" stringByAppendingString:fnName]];
    } else {
        const SEL fastSel = sel_registerName("fastMathEnabled");
        const BOOL fast = (options && [options respondsToSelector:fastSel])
            ? ((BOOL (*)(id, SEL))objc_msgSend)(options, fastSel)
            : YES;
        [args addObject:(fast ? @"-ffast-math" : @"-fno-fast-math")];
    }
    if (options && options.preserveInvariance) {
        [args addObject:@"-fpreserve-invariance"];
    }
    if (options && options.optimizationLevel == MTLLibraryOptimizationLevelSize) {
        [args addObject:@"-Os"];
    }
    NSDictionary<NSString *, NSObject *> *macros = options ? options.preprocessorMacros : nil;
    if (macros.count > 0) {
        NSArray<NSString *> *sortedKeys = [[macros allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *name in sortedKeys) {
            NSObject *val = macros[name];
            if (!name || !val) continue;
            [args addObject:nm_v2_msl_quote_arg([NSString stringWithFormat:@"-D%@=%@", name, val])];
        }
    }
    if (outCacheKeyArgs) {
        *outCacheKeyArgs = [args componentsJoinedByString:@" "];
    }
    NSString *modCacheDir = nm_v2_msl_modules_cache_dir();
    if (modCacheDir.length > 0) {
        [args addObject:nm_v2_msl_quote_arg([@"-fmodules-cache-path=" stringByAppendingString:modCacheDir])];
    }
    return [args componentsJoinedByString:@" "];
}
#endif

#if NM_V2_HAS_AIR_COMPILER || defined(NM_V2_HOST_TEST)
static const std::string &nm_v2_kern_osversion(void) {
    static std::string sVer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char buf[128]{};
        size_t len = sizeof(buf) - 1u;
        if (sysctlbyname("kern.osversion", buf, &len, nullptr, 0) == 0 && len > 0u) {
            buf[len] = '\0';
            sVer.assign(buf);
        } else {
            sVer = "unknown";
        }
    });
    return sVer;
}

static BOOL nm_v2_msl_options_supported_inprocess(MTLCompileOptions *options) {
    if (!options) return YES;
    if (options.libraryType != MTLLibraryTypeExecutable) return NO;
    if (options.installName.length > 0) return NO;
    if (options.libraries.count > 0) return NO;
    if (options.optimizationLevel != MTLLibraryOptimizationLevelDefault &&
        options.optimizationLevel != MTLLibraryOptimizationLevelSize) {
        return NO;
    }
    if ([options respondsToSelector:@selector(maxTotalThreadsPerThreadgroup)] &&
        options.maxTotalThreadsPerThreadgroup != 0) {
        return NO;
    }
    // OpenCL (and other non-MSL sourceLanguage values or SPI extra compiler flags)
    // must bypass our in-process `-x metal` compiler and fall back to _MTLDevice XPC.
    SEL selSrcLang = NSSelectorFromString(@"sourceLanguage");
    if (selSrcLang && [options respondsToSelector:selSrcLang]) {
        const uint8_t srcLang = ((uint8_t (*)(id, SEL))objc_msgSend)(options, selSrcLang);
        if (srcLang != 0u) return NO;
    }
    SEL selExtraArgs = NSSelectorFromString(@"additionalCompilerArguments");
    if (selExtraArgs && [options respondsToSelector:selExtraArgs]) {
        id extra = ((id (*)(id, SEL))objc_msgSend)(options, selExtraArgs);
        if ([extra isKindOfClass:[NSString class]] && ((NSString *)extra).length > 0) {
            return NO;
        }
    }
    return YES;
}

static NSString *nm_v2_msl_cache_path_and_digest(NSString *cacheKeyArgs,
                                                 NSData *sourceUtf8,
                                                 uint8_t outDigest[CC_SHA256_DIGEST_LENGTH],
                                                 BOOL *outMetalSandboxNaming) {
    BOOL metalNaming = NO;
    NSString *cacheDir = nm_v2_msl_cache_dir(&metalNaming);
    if (outMetalSandboxNaming) *outMetalSandboxNaming = metalNaming;
    if (!cacheDir || cacheDir.length == 0 || !sourceUtf8) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    static const char kTag[] = "nm-v2-msl-v2\0";
    CC_SHA256_Update(&ctx, kTag, (CC_LONG)sizeof(kTag));
    const std::string &osVer = nm_v2_kern_osversion();
    CC_SHA256_Update(&ctx, osVer.c_str(), (CC_LONG)(osVer.size() + 1u));
    if (cacheKeyArgs) {
        const char *a = cacheKeyArgs.UTF8String;
        if (a) CC_SHA256_Update(&ctx, a, (CC_LONG)(strlen(a) + 1));
    }
    CC_SHA256_Update(&ctx, sourceUtf8.bytes, (CC_LONG)sourceUtf8.length);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    if (outDigest) {
        memcpy(outDigest, digest, CC_SHA256_DIGEST_LENGTH);
    }
    if (metalNaming) {
        // Match Chromium / macOS Seatbelt allow-metal-shader-cache regex:
        //   ^<dir>/com\.apple\.metal/[^/]+/libraries[0-9]*\.data(\.tmp)?$
        uint64_t prefix = 0;
        for (int i = 0; i < 8; ++i) {
            prefix |= ((uint64_t)digest[i]) << (i * 8);
        }
        return [cacheDir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"libraries%llu.data", (unsigned long long)prefix]];
    }
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    static const char kHex[] = "0123456789abcdef";
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
        hex[i * 2] = kHex[digest[i] >> 4];
        hex[i * 2 + 1] = kHex[digest[i] & 0xF];
    }
    hex[CC_SHA256_DIGEST_LENGTH * 2] = '\0';
    return [cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.mtlb", hex]];
}

static NSString *nm_v2_msl_cache_path(NSString *cacheKeyArgs, NSData *sourceUtf8) {
    return nm_v2_msl_cache_path_and_digest(cacheKeyArgs, sourceUtf8, nullptr, nullptr);
}
#endif

- (id<MTLLibrary>)_nmV2WrapAppleLibrary:(id)mtlLib sourceName:(const char *)srcName error:(NSError **)error {
    if (!mtlLib) return nil;
    if ([mtlLib isKindOfClass:[NMV2Library class]]) return (id<MTLLibrary>)mtlLib;
    NSData *mtlbData = nil;
    SEL selContents = NSSelectorFromString(@"libraryDataContents");
    if ([mtlLib respondsToSelector:selContents]) {
        mtlbData = ((id (*)(id, SEL))objc_msgSend)(mtlLib, selContents);
    }
    if (![mtlbData isKindOfClass:[NSData class]] || mtlbData.length < 4) {
        SEL selBitcode = NSSelectorFromString(@"bitcodeData");
        if ([mtlLib respondsToSelector:selBitcode]) {
            mtlbData = ((id (*)(id, SEL))objc_msgSend)(mtlLib, selBitcode);
        }
    }
    if (![mtlbData isKindOfClass:[NSData class]] || mtlbData.length < 4) {
        nm_v2_oslog_err("%s: Apple library %s lacks extractable MTLB bytes",
                        srcName ?: "wrapAppleLibrary", class_getName(object_getClass(mtlLib)));
        nm_v2_diag_logf("%s: Apple library %s lacks extractable MTLB bytes",
                        srcName ?: "wrapAppleLibrary", class_getName(object_getClass(mtlLib)));
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"MTLCompilerService returned library without extractable MTLB bytes");
        }
        return nil;
    }
    id<MTLLibrary> wrapped = [self _newLibraryFromMetallibNSData:mtlbData error:error];
    if ([wrapped isKindOfClass:[NMV2Library class]]) {
        ((NMV2Library *)wrapped)->_appleLibrary = mtlLib;
    }
    return wrapped;
}

- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source
                               options:(MTLCompileOptions *)options
                                 error:(NSError **)error {
    if (!source || source.length == 0) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"MSL source string is empty");
        return nil;
    }
#if NM_V2_HAS_AIR_COMPILER
    // In-process MTLCompiler.framework request 13 (works inside Chromium gpu.sb / strict sandboxes
    // where MTLCompilerService XPC is denied!), gated to modeled executable options and backed by
    // a sandbox-aware persistent SHA-256 AIR MTLB cache (validated before publish, evicted on corruption).
    NSData *srcUtf8 = nm_v2_msl_options_supported_inprocess(options)
        ? [source dataUsingEncoding:NSUTF8StringEncoding]
        : nil;
    if (srcUtf8 && srcUtf8.length > 0) {
        NSString *cacheKeyArgs = nil;
        NSString *compileArgs = nm_v2_msl_compile_args(options, &cacheKeyArgs);
        uint8_t cacheDigest[CC_SHA256_DIGEST_LENGTH] = {0};
        BOOL metalNaming = NO;
        NSString *cachePath = nm_v2_msl_cache_path_and_digest(cacheKeyArgs, srcUtf8, cacheDigest, &metalNaming);
        if (cachePath.length > 0) {
            // Read non-mmapped from writable cache dir to avoid SIGBUS on concurrent replacement.
            NSData *cached = [NSData dataWithContentsOfFile:cachePath options:0 error:nil];
            if (cached) {
                NSData *cachedMtlb = nil;
                if (metalNaming) {
                    auto sha256Fn = [](const void *data, size_t len, uint8_t *out32) {
                        CC_SHA256(data, (CC_LONG)len, out32);
                    };
                    if (nm_msl_entry_ok(cached.bytes, cached.length, cacheDigest, sha256Fn)) {
                        cachedMtlb = [cached subdataWithRange:NSMakeRange(kNmMslEntryHead, cached.length - kNmMslEntryHead)];
                    } else {
                        // Legacy envelope: "NMML" (4B) + full SHA-256 key digest (32B) + raw MTLB payload.
                        constexpr NSUInteger kHdr = 4u + CC_SHA256_DIGEST_LENGTH;
                        const uint8_t *cb = (const uint8_t *)cached.bytes;
                        if (cached.length >= kHdr + 4u &&
                            memcmp(cb, "NMML", 4) == 0 &&
                            memcmp(cb + 4, cacheDigest, CC_SHA256_DIGEST_LENGTH) == 0 &&
                            memcmp(cb + kHdr, "MTLB", 4) == 0) {
                            cachedMtlb = [cached subdataWithRange:NSMakeRange(kHdr, cached.length - kHdr)];
                        }
                    }
                } else if (cached.length >= 4u && memcmp(cached.bytes, "MTLB", 4) == 0) {
                    cachedMtlb = cached;
                }
                NSError *cacheErr = nil;
                id<MTLLibrary> cachedLib = cachedMtlb
                    ? [self _newLibraryFromMetallibNSData:cachedMtlb error:&cacheErr]
                    : nil;
                if (cachedLib) {
                    if ([cachedLib isKindOfClass:[NMV2Library class]]) {
                        nm_v2_library_adopt_compile_options((NMV2Library *)cachedLib, options);
                    }
                    static std::atomic<uint64_t> sMslHits{0};
                    const uint64_t hits = sMslHits.fetch_add(1u, std::memory_order_relaxed) + 1u;
                    if (nm_v2_log_cache_enabled() && (hits == 1u || (hits % 16u) == 0u)) {
                        fprintf(stderr, "[NM-V2 pid=%d] msl_cache hits=%llu\n",
                                (int)getpid(), (unsigned long long)hits);
                    }
                    return cachedLib;
                }
                // Evict corrupt/truncated/mismatched cache entry and fall through to cold compile once.
                (void)unlink(cachePath.fileSystemRepresentation);
            }
        }
        static std::atomic<uint64_t> sMslMisses{0};
        const uint64_t misses = sMslMisses.fetch_add(1u, std::memory_order_relaxed) + 1u;
        if (nm_v2_log_cache_enabled() && (misses == 1u || (misses % 16u) == 0u)) {
            fprintf(stderr, "[NM-V2 pid=%d] msl_cache misses=%llu\n",
                    (int)getpid(), (unsigned long long)misses);
        }
        NSString *warnings = nil;
        NSString *failure = nil;
        const char *optStr = compileArgs.UTF8String ?: "";
        const uint64_t sourceBytes = ((uint64_t)srcUtf8.length + 1ULL + 3ULL) & ~3ULL;
        const uint64_t optionBytes = (uint64_t)strlen(optStr) + 1ULL;
        std::vector<uint8_t> req((size_t)(16ULL + sourceBytes + optionBytes), 0u);
        memcpy(req.data(), &sourceBytes, 8);
        memcpy(req.data() + 8, &optionBytes, 8);
        memcpy(req.data() + 16, srcUtf8.bytes, srcUtf8.length);
        memcpy(req.data() + 16 + sourceBytes, optStr, (size_t)optionBytes);
        // If Clang's module cache dir exists but has not yet built its initial metal_stdlib PCM
        // (e.g. first compile after reboot), serialize ONLY the first request-13 compile so
        // parallel workers do not collide on LLVM LockFileManager polling for monolithic_metal.pcm.
        static std::atomic<bool> sPcmReady{false};
        static std::mutex sPcmInitLock;
        NSData *metallib = nil;
        if (!sPcmReady.load(std::memory_order_acquire)) {
            NSString *modDir = nm_v2_msl_modules_cache_dir();
            if (modDir.length == 0) {
                sPcmReady.store(true, std::memory_order_release);
                metallib = nm_v2_mtlcompiler_codegen(13u, req, &warnings, &failure);
            } else {
                NSString *tsPath = [modDir stringByAppendingPathComponent:@"modules.timestamp"];
                if (access(tsPath.fileSystemRepresentation, R_OK) == 0) {
                    sPcmReady.store(true, std::memory_order_release);
                    metallib = nm_v2_mtlcompiler_codegen(13u, req, &warnings, &failure);
                } else {
                    std::unique_lock<std::mutex> pcmGuard(sPcmInitLock);
                    if (sPcmReady.load(std::memory_order_acquire)) {
                        pcmGuard.unlock();
                        metallib = nm_v2_mtlcompiler_codegen(13u, req, &warnings, &failure);
                    } else {
                        metallib = nm_v2_mtlcompiler_codegen(13u, req, &warnings, &failure);
                        sPcmReady.store(true, std::memory_order_release);
                    }
                }
            }
        } else {
            metallib = nm_v2_mtlcompiler_codegen(13u, req, &warnings, &failure);
        }
        if (metallib && metallib.length >= 4u) {
            id<MTLLibrary> lib = [self _newLibraryFromMetallibNSData:metallib error:error];
            if (lib) {
                if ([lib isKindOfClass:[NMV2Library class]]) {
                    nm_v2_library_adopt_compile_options((NMV2Library *)lib, options);
                }
                if (warnings.length > 0) {
                    nm_v2_diag_logf("newLibraryWithSource warnings (in-process MTLCompiler): %.240s",
                                    warnings.UTF8String ?: "");
                }
                // Publish to disk cache strictly AFTER _newLibraryFromMetallibNSData: validates.
                if (memcmp(metallib.bytes, "MTLB", 4) == 0 && cachePath.length > 0) {
                    const char *finalFs = cachePath.fileSystemRepresentation;
                    if (metalNaming) {
                        NSString *tmpPath = [cachePath stringByAppendingString:@".tmp"];
                        const char *tmpFs = tmpPath.fileSystemRepresentation;
                        if (nm_v2_cfg()->shcache_atomic_enabled) {
                            uint8_t hdr[kNmMslEntryHead];
                            auto sha256Fn = [](const void *data, size_t len, uint8_t *out32) {
                                CC_SHA256(data, (CC_LONG)len, out32);
                            };
                            nm_msl_entry_head(hdr, cacheDigest, metallib.bytes, metallib.length, sha256Fn);
                            if (!nm_shcache_publish(tmpFs, finalFs, hdr, sizeof(hdr), metallib.bytes, metallib.length)) {
                                if (nm_v2_log_cache_enabled()) {
                                    fprintf(stderr, "[NM-V2 pid=%d] msl_cache write failed (metal_naming) path=%s errno=%d\n",
                                            (int)getpid(), finalFs ?: "", errno);
                                }
                            }
                        } else {
                            int fd = open(tmpFs, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
                            if (fd < 0 && errno == EEXIST) {
                                struct stat stTmp{};
                                if (stat(tmpFs, &stTmp) == 0 && (time(nullptr) - stTmp.st_mtime) > 30) {
                                    (void)unlink(tmpFs);
                                    fd = open(tmpFs, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
                                }
                            }
                            if (fd >= 0) {
                                uint8_t hdr[4 + CC_SHA256_DIGEST_LENGTH];
                                memcpy(hdr, "NMML", 4);
                                memcpy(hdr + 4, cacheDigest, CC_SHA256_DIGEST_LENGTH);
                                auto writeAll = [](int wfd, const uint8_t *p, size_t n) -> bool {
                                    size_t off = 0;
                                    while (off < n) {
                                        ssize_t r = write(wfd, p + off, n - off);
                                        if (r < 0) {
                                            if (errno == EINTR) continue;
                                            return false;
                                        }
                                        off += (size_t)r;
                                    }
                                    return true;
                                };
                                const bool ok = writeAll(fd, hdr, sizeof(hdr)) &&
                                                writeAll(fd, (const uint8_t *)metallib.bytes, metallib.length);
                                const bool closed = (close(fd) == 0);
                                if (!ok || !closed || rename(tmpFs, finalFs) != 0) {
                                    (void)unlink(tmpFs);
                                    if (nm_v2_log_cache_enabled()) {
                                        fprintf(stderr, "[NM-V2 pid=%d] msl_cache write failed (metal_naming) path=%s errno=%d\n",
                                                (int)getpid(), finalFs ?: "", errno);
                                    }
                                }
                            }
                        }
                    } else {
                        NSString *tmpFile = [NSString stringWithFormat:@"%@.tmp.%d.%u",
                                             cachePath, (int)getpid(), arc4random()];
                        if (nm_v2_cfg()->shcache_atomic_enabled) {
                            if (!nm_shcache_publish(tmpFile.fileSystemRepresentation, finalFs,
                                                    nullptr, 0u, metallib.bytes, metallib.length)) {
                                if (nm_v2_log_cache_enabled()) {
                                    fprintf(stderr, "[NM-V2 pid=%d] msl_cache write failed path=%s errno=%d\n",
                                            (int)getpid(), finalFs ?: "", errno);
                                }
                            }
                        } else if ([metallib writeToFile:tmpFile atomically:NO]) {
                            if (rename(tmpFile.fileSystemRepresentation, finalFs) != 0) {
                                unlink(tmpFile.fileSystemRepresentation);
                            }
                        } else if (nm_v2_log_cache_enabled()) {
                            fprintf(stderr, "[NM-V2 pid=%d] msl_cache write failed path=%s\n",
                                    (int)getpid(), finalFs ?: "");
                        }
                    }
                }
                return lib;
            }
            return nil;
        }
        const BOOL serviceUnavailable =
            (failure && [failure containsString:@"codegen service unavailable"]);
        if (!serviceUnavailable) {
            nm_v2_oslog_err("newLibraryWithSource failed (in-process MTLCompiler): %.240s",
                            failure.UTF8String ?: "unknown");
            if (error) {
                *error = [NSError errorWithDomain:MTLLibraryErrorDomain
                                             code:MTLLibraryErrorCompileFailure
                                         userInfo:@{NSLocalizedDescriptionKey: (failure ?: @"MSL compilation failed")}];
            }
            return nil;
        }
    }
    // Fallback to _MTLDevice XPC only if MTLCompiler.framework could not be loaded in-process.
    Class superCls = nm_v2_device_superclass();
    if (!superCls || !class_respondsToSelector(superCls, @selector(newLibraryWithSource:options:error:))) {
        nm_v2_oslog_err("newLibraryWithSource failed: _MTLDevice online MSL compiler unavailable");
        if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"_MTLDevice online MSL compiler unavailable");
        return nil;
    }
    struct objc_super sup = { self, superCls };
    id mtlLib = CFBridgingRelease(
        ((void *(*)(struct objc_super *, SEL, NSString *, MTLCompileOptions *, NSError **))objc_msgSendSuper)(
            &sup, @selector(newLibraryWithSource:options:error:), source, options, error));
    if (!mtlLib) {
        nm_v2_oslog_err("newLibraryWithSource failed (super XPC): %.240s",
                        (error && *error) ? ((*error).localizedDescription.UTF8String ?: "nil") : "nil");
        return nil;
    }
    id<MTLLibrary> lib = [self _nmV2WrapAppleLibrary:mtlLib sourceName:"newLibraryWithSource:" error:error];
    if ([lib isKindOfClass:[NMV2Library class]]) {
        nm_v2_library_adopt_compile_options((NMV2Library *)lib, options);
    }
    return lib;
#else
    (void)options;
    if (error) {
        *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                               @"Online MSL->AIR->NIR->IR3 compilation requires cpp/air-to-nir linked");
    }
    return nil;
#endif
}

- (id<MTLFunction>)_nmV2WrapAppleFunction:(id)appleFn
                             functionType:(MTLFunctionType)fnType
                               sourceName:(const char *)srcName {
    if (!appleFn) return nil;
    if ([appleFn isKindOfClass:[NMV2Function class]]) return (id<MTLFunction>)appleFn;
    NSData *bcData = nil;
    SEL selBitcode = NSSelectorFromString(@"bitcodeData");
    if ([appleFn respondsToSelector:selBitcode]) {
        bcData = ((id (*)(id, SEL))objc_msgSend)(appleFn, selBitcode);
    }
    if (![bcData isKindOfClass:[NSData class]] || bcData.length < 4) {
        SEL selLibData = NSSelectorFromString(@"libraryData");
        if ([appleFn respondsToSelector:selLibData]) {
            id libData = ((id (*)(id, SEL))objc_msgSend)(appleFn, selLibData);
            SEL selContents = NSSelectorFromString(@"libraryDataContents");
            if (libData && [libData respondsToSelector:selContents]) {
                bcData = ((id (*)(id, SEL))objc_msgSend)(libData, selContents);
            }
            if ((![bcData isKindOfClass:[NSData class]] || bcData.length < 4) &&
                libData && [libData respondsToSelector:selBitcode]) {
                bcData = ((id (*)(id, SEL))objc_msgSend)(libData, selBitcode);
            }
        }
    }
    if (![bcData isKindOfClass:[NSData class]] || bcData.length < 4) {
        SEL selPre = NSSelectorFromString(@"precompiledOutput");
        if ([appleFn respondsToSelector:selPre]) {
            bcData = ((id (*)(id, SEL))objc_msgSend)(appleFn, selPre);
        }
    }
    if (![bcData isKindOfClass:[NSData class]] || bcData.length < 4) {
        nm_v2_oslog_err("%s: Apple function %s lacks extractable AIR bitcode",
                        srcName ?: "wrapAppleFunction", class_getName(object_getClass(appleFn)));
        return nil;
    }
    NSString *fnName = nil;
    if ([appleFn respondsToSelector:@selector(name)]) {
        fnName = ((id (*)(id, SEL))objc_msgSend)(appleFn, @selector(name));
    }
    MTLFunctionType effType = fnType;
    if (effType == 0 && [appleFn respondsToSelector:@selector(functionType)]) {
        effType = ((MTLFunctionType (*)(id, SEL))objc_msgSend)(appleFn, @selector(functionType));
    }
    NSData *contigData = nm_v2_extract_contiguous_data(bcData);
    if (!contigData || contigData.length < 4u || contigData.length > kNMV2MaxAirBitcodeBytes) return nil;
    uint8_t bcType = 0u;
    SEL selBcType = NSSelectorFromString(@"bitcodeType");
    if ([appleFn respondsToSelector:selBcType]) {
        bcType = ((uint8_t (*)(id, SEL))objc_msgSend)(appleFn, selBcType);
    }
    if (bcType == 0u && srcName) {
        if (strstr(srcName, "GLESIR") != nullptr) bcType = 3u;
        else if (strstr(srcName, "GLCoreIR") != nullptr || strstr(srcName, "GLIR") != nullptr) bcType = 1u;
    }
    NSData *plugData = nil;
    SEL selPlug = NSSelectorFromString(@"pluginData");
    if ([appleFn respondsToSelector:selPlug]) {
        plugData = nm_v2_extract_contiguous_data(((id (*)(id, SEL))objc_msgSend)(appleFn, selPlug));
    }
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = (id<MTLDevice>)self;
    fn->_name = (fnName.length > 0) ? [fnName copy] : @"__main";
    fn->_functionType = effType;
    fn->_appleFunction = appleFn;
    const uint8_t *rawBytes = (const uint8_t *)contigData.bytes;
    const size_t rawLen = contigData.length;
    if (nm_v2_is_mtlb_or_fat(rawBytes, rawLen)) {
        fn->_metallibData = contigData;
    } else if (nm_v2_is_raw_llvm_bitcode(rawBytes, rawLen)) {
        NSData *wrapped = nm_v2_wrap_air_bitcode_as_mtlb(rawBytes, rawLen, fn->_name, effType);
        if (!wrapped) {
            nm_v2_oslog_err("%s: failed to wrap raw AIR bitcode as MTLB for fn=%s (len=%zu)",
                            srcName ?: "wrapAppleFunction", fn->_name.UTF8String ?: "?", rawLen);
            return nil;
        }
        fn->_metallibData = wrapped;
    } else {
        fn->_glirData = contigData;
        fn->_glirPluginData = plugData;
        fn->_glirBitcodeType = bcType ? bcType : 1u;
        fn->_glirCompiled = NO;
        if (plugData != nil && ![fn _ensureGlirCompiled:nil]) {
            return nil;
        }
    }
    if (fn->_metallibData.length > 0u && fn->_metallibData.length <= kNMV2MaxAirBitcodeBytes) {
        CC_SHA256(fn->_metallibData.bytes, (CC_LONG)fn->_metallibData.length, fn->_bitCodeHash);
    }
    return fn;
}

- (id<MTLFunction>)newFunctionWithGLCoreIR:(void *)ir inputsDescription:(id)inputsDesc functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLCoreIR:inputsDescription:functionType:);
    if (!superCls || !class_respondsToSelector(superCls, sel)) return nil;
    struct objc_super sup = { self, superCls };
    id appleFn = CFBridgingRelease(
        ((void *(*)(struct objc_super *, SEL, void *, id, MTLFunctionType))objc_msgSendSuper)(
            &sup, sel, ir, inputsDesc, fnType));
    return [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLCoreIR:inputsDescription:"];
}
- (id<MTLFunction>)newFunctionWithGLCoreIR:(void *)ir functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLCoreIR:functionType:);
    if (!superCls || !class_respondsToSelector(superCls, sel)) return nil;
    struct objc_super sup = { self, superCls };
    id appleFn = CFBridgingRelease(
        ((void *(*)(struct objc_super *, SEL, void *, MTLFunctionType))objc_msgSendSuper)(
            &sup, sel, ir, fnType));
    return [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLCoreIR:"];
}
- (id<MTLFunction>)newFunctionWithGLIR:(void *)ir inputsDescription:(id)inputsDesc functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLIR:inputsDescription:functionType:);
    if (!superCls || !class_respondsToSelector(superCls, sel)) return nil;
    struct objc_super sup = { self, superCls };
    id appleFn = CFBridgingRelease(
        ((void *(*)(struct objc_super *, SEL, void *, id, MTLFunctionType))objc_msgSendSuper)(
            &sup, sel, ir, inputsDesc, fnType));
    return [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLIR:inputsDescription:"];
}
- (id<MTLFunction>)newFunctionWithGLIR:(void *)ir functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLIR:functionType:);
    if (!superCls || !class_respondsToSelector(superCls, sel)) return nil;
    struct objc_super sup = { self, superCls };
    id appleFn = CFBridgingRelease(
        ((void *(*)(struct objc_super *, SEL, void *, MTLFunctionType))objc_msgSendSuper)(
            &sup, sel, ir, fnType));
    return [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLIR:"];
}
- (id<MTLFunction>)_nmV2NewFunctionWithRawGLESIR:(const void *)ir
                                    functionType:(MTLFunctionType)fnType {
    if (!ir) return nil;
    uint32_t payloadLen = 0u;
    memcpy(&payloadLen, ir, sizeof(payloadLen));
    if (payloadLen < 8u || payloadLen > kNMV2MaxAirBitcodeBytes) {
        nm_v2_oslog_err("newFunctionWithGLESIR fallback: invalid raw GLIR length=%u", payloadLen);
        return nil;
    }
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = (id<MTLDevice>)self;
    fn->_name = @"#main";
    fn->_functionType = fnType;
    fn->_glirData = [NSData dataWithBytes:(const uint8_t *)ir + sizeof(payloadLen) length:payloadLen];
    fn->_glirBitcodeType = 3u;
    fn->_glirCompiled = NO;
    if (![fn _ensureGlirCompiled:nil]) {
        return nil;
    }
    return fn;
}
- (id<MTLFunction>)newFunctionWithGLESIR:(void *)ir inputsDescription:(id)inputsDesc functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLESIR:inputsDescription:functionType:);
    if (superCls && class_respondsToSelector(superCls, sel)) {
        struct objc_super sup = { self, superCls };
        id appleFn = CFBridgingRelease(
            ((void *(*)(struct objc_super *, SEL, void *, id, MTLFunctionType))objc_msgSendSuper)(
                &sup, sel, ir, inputsDesc, fnType));
        id<MTLFunction> wrapped = [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLESIR:inputsDescription:"];
        if (wrapped) return wrapped;
    }
    return [self _nmV2NewFunctionWithRawGLESIR:ir functionType:fnType];
}
- (id<MTLFunction>)newFunctionWithGLESIR:(void *)ir functionType:(MTLFunctionType)fnType {
    Class superCls = nm_v2_device_superclass();
    SEL sel = @selector(newFunctionWithGLESIR:functionType:);
    if (superCls && class_respondsToSelector(superCls, sel)) {
        struct objc_super sup = { self, superCls };
        id appleFn = CFBridgingRelease(
            ((void *(*)(struct objc_super *, SEL, void *, MTLFunctionType))objc_msgSendSuper)(
                &sup, sel, ir, fnType));
        id<MTLFunction> wrapped = [self _nmV2WrapAppleFunction:appleFn functionType:fnType sourceName:"newFunctionWithGLESIR:"];
        if (wrapped) return wrapped;
    }
    return [self _nmV2NewFunctionWithRawGLESIR:ir functionType:fnType];
}

- (void)newLibraryWithSource:(NSString *)source
                     options:(MTLCompileOptions *)options
           completionHandler:(MTLNewLibraryCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLLibrary> lib = [self newLibraryWithSource:source options:options error:&err];
        if (completionHandler) completionHandler(lib, err);
    });
}

- (void)newLibraryWithData:(dispatch_data_t)data
         completionHandler:(MTLNewLibraryCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLLibrary> lib = [self newLibraryWithData:data error:&err];
        if (completionHandler) completionHandler(lib, err);
    });
}

#if NM_V2_HAS_AIR_COMPILER
static NMV2StitchGraphData *nm_v2_flatten_stitch_graph(MTLFunctionStitchingGraph *graph,
                                                       NSArray<NMV2Function *> *functions,
                                                       uint8_t outHash32[32],
                                                       NSError **error) {
    if (!graph || ![graph isKindOfClass:[MTLFunctionStitchingGraph class]]) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"invalid MTLFunctionStitchingGraph");
        return nil;
    }
    NSString *fnName = graph.functionName;
    if (!fnName || fnName.length == 0 || !fnName.UTF8String) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"MTLFunctionStitchingGraph missing functionName");
        return nil;
    }
    MTLFunctionStitchingFunctionNode *rootNode = graph.outputNode;
    if (!rootNode && graph.nodes.count > 0) {
        rootNode = graph.nodes.lastObject;
    }
    if (!rootNode) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"MTLFunctionStitchingGraph has no outputNode");
        return nil;
    }

    struct StitchFlattener {
        std::vector<NMV2FlatStitchNode> nodes;
        std::unordered_map<const void *, uint32_t> visited;
        std::unordered_map<const void *, uint8_t> state;
        NSString *errMsg = nil;

        int32_t visit(MTLFunctionStitchingFunctionNode *node) {
            if (!node || ![node isKindOfClass:[MTLFunctionStitchingFunctionNode class]]) {
                errMsg = @"MTLFunctionStitchingGraph contains nil or invalid function node";
                return -1;
            }
            const void *key = (__bridge const void *)node;
            auto sit = state.find(key);
            if (sit != state.end()) {
                if (sit->second == 1u) {
                    errMsg = @"MTLFunctionStitchingGraph contains a cycle";
                    return -1;
                }
                return (int32_t)visited[key];
            }
            NSString *callee = node.name;
            if (!callee || callee.length == 0 || !callee.UTF8String) {
                errMsg = @"MTLFunctionStitchingFunctionNode missing callee name";
                return -1;
            }
            state[key] = 1u;
            for (MTLFunctionStitchingFunctionNode *dep in (node.controlDependencies ?: @[])) {
                if (visit(dep) < 0) return -1;
            }
            NMV2FlatStitchNode flat;
            flat.calleeName = callee.UTF8String;
            NSArray<id<MTLFunctionStitchingNode>> *args = node.arguments ?: @[];
            flat.args.reserve(args.count);
            for (id arg in args) {
                if ([arg isKindOfClass:[MTLFunctionStitchingInputNode class]]) {
                    MTLFunctionStitchingInputNode *inNode = (MTLFunctionStitchingInputNode *)arg;
                    flat.args.push_back(NMV2FlatStitchArg{1u, (uint32_t)inNode.argumentIndex});
                } else if ([arg isKindOfClass:[MTLFunctionStitchingFunctionNode class]]) {
                    const int32_t childIdx = visit((MTLFunctionStitchingFunctionNode *)arg);
                    if (childIdx < 0) return -1;
                    flat.args.push_back(NMV2FlatStitchArg{0u, (uint32_t)childIdx});
                } else {
                    errMsg = @"MTLFunctionStitchingFunctionNode argument has unsupported node type";
                    return -1;
                }
            }
            const uint32_t myIdx = (uint32_t)nodes.size();
            nodes.push_back(std::move(flat));
            visited[key] = myIdx;
            state[key] = 2u;
            return (int32_t)myIdx;
        }
    };

    StitchFlattener fl;
    const int32_t outIdx = fl.visit(rootNode);
    if (outIdx < 0 || fl.nodes.empty()) {
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                           fl.errMsg ?: @"failed to flatten MTLFunctionStitchingGraph");
        }
        return nil;
    }

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    static const char kTag[] = "NM-STITCH-V1";
    CC_SHA256_Update(&ctx, kTag, (CC_LONG)sizeof(kTag));
    const char *symUtf8 = fnName.UTF8String;
    CC_SHA256_Update(&ctx, symUtf8, (CC_LONG)strlen(symUtf8) + 1u);
    const uint32_t uOutIdx = (uint32_t)outIdx;
    const uint32_t uNodeCnt = (uint32_t)fl.nodes.size();
    CC_SHA256_Update(&ctx, &uOutIdx, sizeof(uOutIdx));
    CC_SHA256_Update(&ctx, &uNodeCnt, sizeof(uNodeCnt));
    for (const auto &sn : fl.nodes) {
        CC_SHA256_Update(&ctx, sn.calleeName.c_str(), (CC_LONG)sn.calleeName.size() + 1u);
        const uint32_t ac = (uint32_t)sn.args.size();
        CC_SHA256_Update(&ctx, &ac, sizeof(ac));
        if (ac > 0) {
            CC_SHA256_Update(&ctx, sn.args.data(), (CC_LONG)(ac * sizeof(NMV2FlatStitchArg)));
        }
    }
    const uint32_t fCnt = (uint32_t)functions.count;
    CC_SHA256_Update(&ctx, &fCnt, sizeof(fCnt));
    for (NMV2Function *cf in functions) {
        NSString *csym = (cf->_specializedName && cf->_specializedName.length > 0) ? cf->_specializedName : cf->_name;
        const char *cs = (csym && csym.UTF8String) ? csym.UTF8String : "";
        const char *cn = (cf->_name && cf->_name.UTF8String) ? cf->_name.UTF8String : "";
        CC_SHA256_Update(&ctx, cs, (CC_LONG)strlen(cs) + 1u);
        CC_SHA256_Update(&ctx, cn, (CC_LONG)strlen(cn) + 1u);
        CC_SHA256_Update(&ctx, cf->_bitCodeHash, 32);
        CC_SHA256_Update(&ctx, cf->_fcHash, 32);
    }
    CC_SHA256_Final(outHash32, &ctx);

    NMV2StitchGraphData *gd = [[NMV2StitchGraphData alloc] init];
    gd->_symbolName = [fnName copy];
    gd->_nodes = std::move(fl.nodes);
    gd->_outputNodeIndex = uOutIdx;
    gd->_functions = [functions copy];
    return gd;
}
#endif

#if NM_V2_HAS_AIR_COMPILER
- (NSData *)_nmV2BitcodeForStitchedFunction:(NMV2Function *)cf
                             localAppleLibs:(NSMutableDictionary<NSValue *, id> *)localAppleLibs
                                      error:(NSError **)error {
    if (!cf || !cf->_metallibData || cf->_metallibData.length == 0 || !cf->_name || cf->_name.length == 0) {
        if (error) {
            *error = nm_make_library_error(
                MTLLibraryErrorCompileFailure,
                [NSString stringWithFormat:@"stitched function '%@' lacks extractable AIR bitcode",
                 cf ? (cf->_name ?: @"") : @""]);
        }
        return nil;
    }
    NMV2_LOCK(cf) {
        if (cf->_specializedBitcodeData && cf->_specializedBitcodeData.length > 0) {
            return cf->_specializedBitcodeData;
        }
    }

    [cf _ensureFunctionConstantMetadata];
    const BOOL hasConstVals = (cf->_constantValuesSnapshot != nil);
    const BOOL hasRenamed = (cf->_specializedName && cf->_specializedName.length > 0 &&
                             ![cf->_specializedName isEqualToString:cf->_name]);
    const BOOL hasDeclaredFC = (cf->_functionConstantsDictionary.count > 0 ||
                                cf->_declaredFunctionConstantIndices.count > 0);
    if (hasConstVals || hasRenamed || hasDeclaredFC) {
        id appleLib = nil;
        NMV2Library *parentLib = cf->_parentLibrary;
        if (parentLib) {
            NMV2_LOCK_RAW(parentLib->_appleLibLock) {
                appleLib = parentLib->_appleLibrary;
            }
        }
        NSValue *mtlbKey = [NSValue valueWithPointer:(__bridge const void *)cf->_metallibData];
        if (!appleLib && localAppleLibs) {
            appleLib = localAppleLibs[mtlbKey];
        }
        if (!appleLib) {
            Class superCls = nm_v2_device_superclass();
            SEL selNewData = @selector(newLibraryWithData:error:);
            if (superCls && class_respondsToSelector(superCls, selNewData)) {
                NSData *retainedMtlb = cf->_metallibData;
                dispatch_data_t dd = dispatch_data_create(
                    retainedMtlb.bytes, retainedMtlb.length,
                    dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                    ^{ (void)retainedMtlb; });
                NSError *libErr = nil;
                struct objc_super sup = { self, superCls };
                appleLib = CFBridgingRelease(
                    ((void *(*)(struct objc_super *, SEL, dispatch_data_t, NSError **))objc_msgSendSuper)(
                        &sup, selNewData, dd, &libErr));
                if (!appleLib) {
                    nm_v2_diag_logf("MTLCompiler stitch specialize: [super newLibraryWithData:] failed fn=%s err=%s",
                                    cf->_name.UTF8String ?: "",
                                    libErr ? (libErr.localizedDescription.UTF8String ?: "unknown") : "nil");
                } else {
                    if (parentLib) {
                        NMV2_LOCK_RAW(parentLib->_appleLibLock) {
                            if (!parentLib->_appleLibrary) {
                                parentLib->_appleLibrary = appleLib;
                            } else {
                                appleLib = parentLib->_appleLibrary;
                            }
                        }
                    }
                    if (localAppleLibs) {
                        localAppleLibs[mtlbKey] = appleLib;
                    }
                }
            }
        }
        if (appleLib) {
            MTLFunctionDescriptor *fdesc = [MTLFunctionDescriptor functionDescriptor];
            fdesc.name = cf->_name;
            fdesc.constantValues = cf->_constantValuesSnapshot ?: [[MTLFunctionConstantValues alloc] init];
            if (cf->_specializedName && cf->_specializedName.length > 0) {
                fdesc.specializedName = cf->_specializedName;
            }
            fdesc.options = cf->_options;
            NSError *specErr = nil;
            id appleFn = [appleLib newFunctionWithDescriptor:fdesc error:&specErr];
            if (appleFn) {
                NSData *specBc = nil;
                SEL selBc = NSSelectorFromString(@"bitcodeData");
                if ([appleFn respondsToSelector:selBc]) {
                    specBc = ((id (*)(id, SEL))objc_msgSend)(appleFn, selBc);
                }
                if (![specBc isKindOfClass:[NSData class]] || specBc.length == 0) {
                    SEL selBcInt = NSSelectorFromString(@"bitcodeDataInternal");
                    if ([appleFn respondsToSelector:selBcInt]) {
                        specBc = ((id (*)(id, SEL))objc_msgSend)(appleFn, selBcInt);
                    }
                }
                if ([specBc isKindOfClass:[NSData class]] && specBc.length > 0) {
                    NSData *copied = [specBc copy];
                    NMV2_LOCK(cf) {
                        cf->_specializedBitcodeData = copied;
                    }
                    return copied;
                }
                nm_v2_diag_logf("MTLCompiler stitch specialize: empty bitcodeData fn=%s spec=%s",
                                cf->_name.UTF8String ?: "",
                                cf->_specializedName ? cf->_specializedName.UTF8String : "");
            } else {
                nm_v2_diag_logf("MTLCompiler stitch specialize: newFunctionWithDescriptor failed fn=%s spec=%s err=%s",
                                cf->_name.UTF8String ?: "",
                                cf->_specializedName ? cf->_specializedName.UTF8String : "",
                                specErr ? (specErr.localizedDescription.UTF8String ?: "unknown") : "nil");
            }
        }
        if (hasConstVals || hasRenamed) {
            if (error) {
                *error = nm_make_library_error(
                    MTLLibraryErrorCompileFailure,
                    [NSString stringWithFormat:@"stitched function '%@' specialization failed",
                     cf->_specializedName ?: (cf->_name ?: @"")]);
            }
            return nil;
        }
    }

    NSData *bitcode = nm_v2_extract_function_bitcode(cf->_metallibData, cf->_name);
    if (!bitcode || bitcode.length == 0) {
        if (error) {
            *error = nm_make_library_error(
                MTLLibraryErrorCompileFailure,
                [NSString stringWithFormat:@"stitched function '%@' lacks extractable AIR bitcode", cf->_name ?: @""]);
        }
        return nil;
    }
    return bitcode;
}

- (id<MTLLibrary>)_nmV2StitchWithMTLCompilerDag:(NSString *)dag
                                      functions:(NSArray<NMV2Function *> *)functions
                                          error:(NSError **)error {
    if (!dag || dag.length == 0 || !dag.UTF8String || !functions || functions.count == 0) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"stitch DAG or functions empty");
        return nil;
    }
    std::vector<uint8_t> request;
    auto pushWord = [&](uint32_t v) {
        const uint8_t *b = (const uint8_t *)&v;
        request.insert(request.end(), b, b + 4);
    };
    const char *dagText = dag.UTF8String;
    pushWord(0x64616720u /* 'dag ' */);
    request.insert(request.end(), dagText, dagText + strlen(dagText) + 1);
    pushWord(0x6e756d66u /* 'numf' */);
    pushWord((uint32_t)functions.count);
    NSMutableDictionary<NSValue *, id> *localAppleLibs = [[NSMutableDictionary alloc] init];
    for (NMV2Function *cf in functions) {
        NSData *bitcode = [self _nmV2BitcodeForStitchedFunction:cf
                                                 localAppleLibs:localAppleLibs
                                                          error:error];
        if (!bitcode || bitcode.length == 0) {
            return nil;
        }
        pushWord(0x62697463u /* 'bitc' */);
        pushWord((uint32_t)bitcode.length);
        const uint8_t *b = (const uint8_t *)bitcode.bytes;
        request.insert(request.end(), b, b + bitcode.length);
    }
    // macOS 27 MTLCompilerObject::stitchFunctionDag trailing slots: 'nums', 'ptfm', 'arid'.
    pushWord(0x6e756d73u /* 'nums' */); pushWord(0u);
    pushWord(0x7074666du /* 'ptfm' */); pushWord(0u);
    pushWord(0x61726964u /* 'arid' */); pushWord(0u);

    // In-process stitched library cache keyed on exact request bytes (DAG + all callee AIR bitcodes).
    // Prevents CoreImage per-frame MTLCompiler XPC re-stitch storms (e.g. Photo Booth ~95 req/s).
    NMV2DeviceState *stitchSt = nm_v2_state(self);
    NSString *stitchCacheKey = nil;
    if (stitchSt && !request.empty()) {
        uint8_t digest[CC_SHA256_DIGEST_LENGTH]{};
        CC_SHA256(request.data(), (CC_LONG)request.size(), digest);
        char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
        for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
            snprintf(hex + i * 2, 3, "%02x", digest[i]);
        }
        stitchCacheKey = [NSString stringWithUTF8String:hex];
        NMV2_LOCK(stitchSt) {
            id<MTLLibrary> cached = stitchSt->_stitchedLibCache[stitchCacheKey];
            if (cached) {
                return cached;
            }
        }
    }

    NSString *warnings = nil, *failure = nil;
    NSData *metallib = nm_v2_mtlcompiler_codegen(14u, request, &warnings, &failure);
    if (!metallib || metallib.length < 4) {
        nm_v2_oslog_err("MTLCompiler stitch (req 14) failed fns=%lu err=%s",
                        (unsigned long)functions.count,
                        failure.UTF8String ?: "unknown");
        nm_v2_diag_logf("MTLCompiler stitch (req 14) failed fns=%lu err=%s",
                        (unsigned long)functions.count,
                        failure.UTF8String ?: "unknown");
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                           failure ?: @"MTLCompiler stitch failed");
        }
        return nil;
    }
    if (const char *dumpStitchDir = nm_v2_cfg()->dump_stitch_dir;
        dumpStitchDir && dumpStitchDir[0]) {
        static std::atomic<uint32_t> sStitchDumpSeq{0};
        uint32_t seq = sStitchDumpSeq.fetch_add(1u, std::memory_order_relaxed);
        NSString *p = [NSString stringWithFormat:@"%s/stitch_%03u.metallib", dumpStitchDir, seq];
        [metallib writeToFile:p atomically:NO];
    }
    id<MTLLibrary> lib = [self _newLibraryFromMetallibNSData:metallib error:error];
    if (lib && stitchSt && stitchCacheKey) {
        NMV2_LOCK(stitchSt) {
            if (!stitchSt->_stitchedLibCache) {
                stitchSt->_stitchedLibCache = [[NSMutableDictionary alloc] init];
            }
            if (stitchSt->_stitchedLibCache.count >= 64u) {
                [stitchSt->_stitchedLibCache removeAllObjects];
            }
            stitchSt->_stitchedLibCache[stitchCacheKey] = lib;
        }
    }
    nm_v2_diag_logf("MTLCompiler stitch (req 14) ok fns=%lu mtlb=%lu -> lib=%p",
                    (unsigned long)functions.count, (unsigned long)metallib.length, (__bridge void *)lib);
    return lib;
}
#endif

- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                             error:(NSError **)error {
    if (!descriptor || ![descriptor isKindOfClass:[MTLStitchedLibraryDescriptor class]]) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"MTLStitchedLibraryDescriptor is nil or invalid");
        return nil;
    }
#if NM_V2_HAS_AIR_COMPILER
    NSArray<MTLFunctionStitchingGraph *> *graphs = descriptor.functionGraphs;
    if (!graphs || graphs.count == 0) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"MTLStitchedLibraryDescriptor has no functionGraphs");
        return nil;
    }
    NSArray<id<MTLFunction>> *rawFuncs = descriptor.functions ?: @[];
    NSMutableArray<NMV2Function *> *resolvedFuncs = [[NSMutableArray alloc] initWithCapacity:rawFuncs.count];
    BOOL allHaveMetallib = (rawFuncs.count > 0);
    for (id item in rawFuncs) {
        if (![item isKindOfClass:[NMV2Function class]]) {
            nm_v2_diag_logf("newLibraryWithStitchedDescriptor: foreign function class=%s",
                            item ? class_getName(object_getClass(item)) : "nil");
            if (error) {
                *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                               @"MTLStitchedLibraryDescriptor contains non-NativeAdrenoMetalV2 function");
            }
            return nil;
        }
        NMV2Function *cf = (NMV2Function *)item;
        const BOOL hasBitcode = (cf->_metallibData && cf->_metallibData.length > 0);
        const BOOL hasStitch = (cf->_isStitched && cf->_stitchData != nil && !cf->_stitchData->_nodes.empty());
        if ((!hasBitcode && !hasStitch) || !cf->_name || cf->_name.length == 0) {
            if (error) {
                *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                               @"MTLStitchedLibraryDescriptor function lacks AIR metallib bitcode or stitch graph");
            }
            return nil;
        }
        if (!hasBitcode) allHaveMetallib = NO;
        [resolvedFuncs addObject:cf];
    }

    // Prefer Apple's MTLCompiler request 14 via _MTLDevice's newDagStringWithGraphs: when all
    // callee functions carry raw AIR MTLB bitcode (required for CoreImage metallibV2 DAGs with
    // builtin/buffer nodes and attributes, and emits a standard standalone AIR MTLB for air-to-nir).
    SEL selDag = NSSelectorFromString(@"newDagStringWithGraphs:");
    if (allHaveMetallib && [self respondsToSelector:selDag]) {
        NSString *dag = CFBridgingRelease(
            ((void *(*)(id, SEL, id))objc_msgSend)(self, selDag, graphs));
        if ([dag isKindOfClass:[NSString class]] && dag.length > 0) {
            NSError *compilerErr = nil;
            id<MTLLibrary> stitchedLib = [self _nmV2StitchWithMTLCompilerDag:dag
                                                                   functions:resolvedFuncs
                                                                       error:&compilerErr];
            if (stitchedLib) {
                return stitchedLib;
            }
            nm_v2_diag_logf("newLibraryWithStitchedDescriptor: MTLCompiler fallback err=%s",
                            compilerErr.localizedDescription.UTF8String ?: "unknown");
        }
    }

    NMV2Library *lib = [[NMV2Library alloc] init];
    lib->_device = (id<MTLDevice>)self;
    lib->_functions = [[NSMutableDictionary alloc] initWithCapacity:graphs.count];
    for (MTLFunctionStitchingGraph *g in graphs) {
        uint8_t hash32[32]{};
        NMV2StitchGraphData *gd = nm_v2_flatten_stitch_graph(g, resolvedFuncs, hash32, error);
        if (!gd) {
            nm_v2_diag_logf("newLibraryWithStitchedDescriptor: flatten failed fn=%s err=%s",
                            g.functionName.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            return nil;
        }
        NMV2Function *fn = [[NMV2Function alloc] init];
        fn->_device = (id<MTLDevice>)self;
        fn->_name = [gd->_symbolName copy];
        fn->_functionType = MTLFunctionTypeVisible;
        fn->_isStitched = YES;
        fn->_stitchData = gd;
        memcpy(fn->_bitCodeHash, hash32, 32);
        lib->_functions[fn->_name] = fn;
    }
    return lib;
#else
    if (error) {
        *error = nm_make_library_error(MTLLibraryErrorUnsupported,
                                       @"MTLStitchedLibraryDescriptor requires cpp/air-to-nir linked");
    }
    return nil;
#endif
}

- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                          destinationBinaryArchive:(id)binaryArchive
                                             error:(NSError **)error {
    (void)binaryArchive;
    return [self newLibraryWithStitchedDescriptor:descriptor error:error];
}

- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                destinationBinaryArchive:(id)binaryArchive
                       completionHandler:(MTLNewLibraryCompletionHandler)completionHandler {
    (void)binaryArchive;
    [self newLibraryWithStitchedDescriptor:descriptor completionHandler:completionHandler];
}

- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                       completionHandler:(MTLNewLibraryCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLLibrary> lib = [self newLibraryWithStitchedDescriptor:descriptor error:&err];
        if (completionHandler) completionHandler(lib, err);
    });
}

- (id<MTLLibrary>)newLibraryWithStitchedDescriptorSPI:(MTLStitchedLibraryDescriptor *)descriptor
                                                error:(NSError **)error {
    return [self newLibraryWithStitchedDescriptor:descriptor error:error];
}

- (id<MTLLibrary>)newLibraryWithDAG:(NSString *)dag
                          functions:(NSArray *)functions
                              error:(NSError **)error {
#if NM_V2_HAS_AIR_COMPILER
    NSMutableArray<NMV2Function *> *resolved = [[NSMutableArray alloc] initWithCapacity:functions.count];
    for (id item in (functions ?: @[])) {
        if (![item isKindOfClass:[NMV2Function class]]) {
            nm_v2_diag_logf("newLibraryWithDAG: foreign function class=%s",
                            item ? class_getName(object_getClass(item)) : "nil");
            if (error) *error = nm_make_library_error(MTLLibraryErrorCompileFailure, @"foreign function in newLibraryWithDAG");
            return nil;
        }
        [resolved addObject:(NMV2Function *)item];
    }
    return [self _nmV2StitchWithMTLCompilerDag:dag functions:resolved error:error];
#else
    (void)dag; (void)functions;
    if (error) *error = nm_make_library_error(MTLLibraryErrorUnsupported, @"newLibraryWithDAG requires air-to-nir");
    return nil;
#endif
}

// Core Image's filter-function linking SPIs (SkyLight, IconRendering and CoreImage call them). _MTLDevice
// implements them with its private library builder, which reads Apple _MTLFunction internals
// (-bitCodeOffset, -libraryData) and raises on this driver's NMV2Function, so link here instead: MTLCompiler's
// request 5 takes the functions' AIR and the filter-function infos and returns an AIR library holding
// `ciKernelMain`. Request layout (as MTLCompiler's front end reads it, documented in ios-on-switch's
// ImageFilterLink.h):
//   0x00 u32 function count, 0x04 u32 offset of the infos, 0x08 u32 module count, 0x0c u32 offset of the module
//   table, 0x10 u32 0; 0x14 each function's name, NUL-terminated, the names padded to 8 bytes as a whole;
//   the infos: per function u32 early-out, u32 module index, u32 argument count, then per argument u32 type and
//   two u32 operands; the module table, 8-aligned: per module u32 offset and u32 size; then each module's bytes,
//   each 8-aligned. Functions that share one AIR module share its entry.
struct NMV2ImageFilterArgumentSPI {
    uint64_t type;
    uint64_t operands[2];
};
struct NMV2ImageFilterFunctionInfoSPI {
    bool earlyOut;
    uint64_t argumentCount;
    const NMV2ImageFilterArgumentSPI *arguments;
};
static_assert(sizeof(NMV2ImageFilterArgumentSPI) == 24 && sizeof(NMV2ImageFilterFunctionInfoSPI) == 24,
              "MTLImageFilterFunctionInfoSPI layout");

- (id<MTLLibrary>)newLibraryWithCIFilters:(NSArray *)imageFilterFunctions
                  imageFilterFunctionInfo:(const void *)functionInfo
                                    error:(NSError **)error {
    nm_v2_diag_logf("newLibraryWithCIFilters called count=%lu",
                    (unsigned long)(imageFilterFunctions ? imageFilterFunctions.count : 0));
    const auto *infos = static_cast<const NMV2ImageFilterFunctionInfoSPI *>(functionInfo);
    if (imageFilterFunctions.count == 0 || !infos) {
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                           @"image filter linking needs functions and their infos");
        }
        return nil;
    }
    for (id item in imageFilterFunctions) {
        if (![item isKindOfClass:[NMV2Function class]]) {
            nm_v2_diag_logf("newLibraryWithCIFilters: foreign function class=%s",
                            item ? class_getName(object_getClass(item)) : "nil");
            if (error) {
                *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                               @"image filter linking received a function from another device");
            }
            return nil;
        }
    }
#if NM_V2_HAS_AIR_COMPILER
    struct Linked {
        std::string name;
        uint32_t module;
        const NMV2ImageFilterFunctionInfoSPI *info;
    };
    std::vector<Linked> linked;
    linked.reserve(imageFilterFunctions.count);
    std::vector<NSData *> modules;
    size_t namesBytes = 0, infoBytes = 0;
    for (NSUInteger i = 0; i < imageFilterFunctions.count; ++i) {
        NMV2Function *fn = (NMV2Function *)imageFilterFunctions[i];
        const NMV2ImageFilterFunctionInfoSPI &info = infos[i];
        NSData *bitcode = nm_v2_extract_function_bitcode(fn->_metallibData, fn->_name);
        const char *name = fn->_name.UTF8String;
        if (!bitcode || bitcode.length == 0 || !name || name[0] == '\0') {
            if (error) {
                *error = nm_make_library_error(
                    MTLLibraryErrorCompileFailure,
                    [NSString stringWithFormat:@"image filter function '%@' lacks extractable AIR bitcode",
                                               fn->_name ?: @""]);
            }
            return nil;
        }
        if (info.argumentCount > 4096u || (info.argumentCount > 0 && !info.arguments)) {
            if (error) {
                *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                               @"image filter function info has an invalid argument array");
            }
            return nil;
        }
        uint32_t module = 0;
        while (module < modules.size() && ![modules[module] isEqualToData:bitcode]) ++module;
        if (module == modules.size()) modules.push_back(bitcode);
        linked.push_back(Linked{std::string(name), module, &info});
        namesBytes += linked.back().name.size() + 1u;
        infoBytes += 12u + 12u * (size_t)info.argumentCount;
    }

    auto align8 = [](size_t n) -> size_t { return (n + 7u) & ~(size_t)7u; };
    const size_t infoAt = 0x14u + align8(namesBytes);
    const size_t tableAt = align8(infoAt + infoBytes);
    size_t total = tableAt + 8u * modules.size();
    for (NSData *m : modules) total += align8(m.length);
    if (total > UINT32_MAX) {
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                           @"image filter functions do not fit one link request");
        }
        return nil;
    }
    std::vector<uint8_t> request(total, 0u);
    auto putU32 = [&](size_t at, uint32_t v) { memcpy(request.data() + at, &v, 4); };
    putU32(0x00u, (uint32_t)linked.size());
    putU32(0x04u, (uint32_t)infoAt);
    putU32(0x08u, (uint32_t)modules.size());
    putU32(0x0cu, (uint32_t)tableAt);
    size_t at = 0x14u;
    for (const Linked &l : linked) {
        memcpy(request.data() + at, l.name.c_str(), l.name.size() + 1u);
        at += l.name.size() + 1u;
    }
    at = infoAt;
    for (const Linked &l : linked) {
        putU32(at, l.info->earlyOut ? 1u : 0u);
        putU32(at + 4u, l.module);
        putU32(at + 8u, (uint32_t)l.info->argumentCount);
        at += 12u;
        for (uint64_t a = 0; a < l.info->argumentCount; ++a) {
            putU32(at, (uint32_t)l.info->arguments[a].type);
            putU32(at + 4u, (uint32_t)l.info->arguments[a].operands[0]);
            putU32(at + 8u, (uint32_t)l.info->arguments[a].operands[1]);
            at += 12u;
        }
    }
    size_t moduleAt = tableAt + 8u * modules.size();
    for (size_t m = 0; m < modules.size(); ++m) {
        putU32(tableAt + 8u * m, (uint32_t)moduleAt);
        putU32(tableAt + 8u * m + 4u, (uint32_t)modules[m].length);
        memcpy(request.data() + moduleAt, modules[m].bytes, modules[m].length);
        moduleAt += align8(modules[m].length);
    }

    NSString *warnings = nil, *failure = nil;
    NSData *metallib = nm_v2_mtlcompiler_codegen(5u, request, &warnings, &failure);
    if (!metallib || metallib.length < 4) {
        nm_v2_oslog_err("MTLCompiler image filter link (req 5) failed fns=%lu err=%s",
                        (unsigned long)linked.size(), failure.UTF8String ?: "unknown");
        nm_v2_diag_logf("MTLCompiler image filter link (req 5) failed fns=%lu err=%s",
                        (unsigned long)linked.size(), failure.UTF8String ?: "unknown");
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorCompileFailure,
                                           failure ?: @"MTLCompiler image filter link failed");
        }
        return nil;
    }
    return [self _newLibraryFromMetallibNSData:metallib error:error];
#else
    if (error) {
        *error = nm_make_library_error(MTLLibraryErrorUnsupported, @"image filter linking requires air-to-nir");
    }
    return nil;
#endif
}

- (id<MTLLibrary>)newLibraryWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                imageFilterFunctionInfo:(const void *)functionInfo
                                                  error:(NSError **)error {
    return [self newLibraryWithCIFilters:imageFilterFunctions imageFilterFunctionInfo:functionInfo error:error];
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                                          imageFilterFunctionInfo:(const void *)functionInfo
                                                                            error:(NSError **)error {
    id<MTLLibrary> lib = [self newLibraryWithImageFilterFunctionsSPI:imageFilterFunctions
                                             imageFilterFunctionInfo:functionInfo
                                                               error:error];
    if (!lib) return nil;
    id<MTLFunction> kernel = [lib newFunctionWithName:@"ciKernelMain"];
    if (!kernel) {
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorFunctionNotFound,
                                           @"linked image filter library has no ciKernelMain");
        }
        return nil;
    }
    return [self newComputePipelineStateWithFunction:kernel error:error];
}

- (id<MTLLibrary>)newLibraryWithDescriptor:(id)descriptor error:(NSError **)error {
    if (!descriptor) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"library descriptor is nil");
        return nil;
    }
    if ([descriptor isKindOfClass:[MTLStitchedLibraryDescriptor class]]) {
        return [self newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor error:error];
    }
    SEL sSource = NSSelectorFromString(@"source");
    if ([descriptor respondsToSelector:sSource]) {
        NSString *src = ((id (*)(id, SEL))objc_msgSend)(descriptor, sSource);
        if ([src isKindOfClass:[NSString class]] && src.length > 0) {
            MTLCompileOptions *opts = nil;
            SEL sOpts = NSSelectorFromString(@"compileOptions");
            if ([descriptor respondsToSelector:sOpts]) {
                opts = ((id (*)(id, SEL))objc_msgSend)(descriptor, sOpts);
            } else if ([descriptor respondsToSelector:@selector(options)]) {
                opts = ((id (*)(id, SEL))objc_msgSend)(descriptor, @selector(options));
            }
            return [self newLibraryWithSource:src options:opts error:error];
        }
    }
    SEL sData = NSSelectorFromString(@"data");
    if ([descriptor respondsToSelector:sData]) {
        id d = ((id (*)(id, SEL))objc_msgSend)(descriptor, sData);
        if ([d isKindOfClass:[NSData class]]) {
            return [self _newLibraryFromMetallibNSData:(NSData *)d error:error];
        }
        if (d) {
            return [self newLibraryWithData:(dispatch_data_t)d error:error];
        }
    }
    SEL sUrl = NSSelectorFromString(@"URL");
    if ([descriptor respondsToSelector:sUrl]) {
        NSURL *u = ((id (*)(id, SEL))objc_msgSend)(descriptor, sUrl);
        if ([u isKindOfClass:[NSURL class]]) {
            return [self newLibraryWithURL:u error:error];
        }
    }
    SEL sPath = NSSelectorFromString(@"filePath");
    if ([descriptor respondsToSelector:sPath]) {
        NSString *fp = ((id (*)(id, SEL))objc_msgSend)(descriptor, sPath);
        if ([fp isKindOfClass:[NSString class]] && fp.length > 0) {
            return [self newLibraryWithFile:fp error:error];
        }
    }
    if (error) {
        *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unsupported MTLLibraryDescriptor variant");
    }
    return nil;
}

- (id<MTLLibrary>)newLibraryWithDescriptorSPI:(id)descriptor error:(NSError **)error {
    return [self newLibraryWithDescriptor:descriptor error:error];
}

- (void)newLibraryWithDescriptor:(id)descriptor
               completionHandler:(MTLNewLibraryCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLLibrary> lib = [self newLibraryWithDescriptor:descriptor error:&err];
        if (completionHandler) completionHandler(lib, err);
    });
}

static const char *nm_v2_compiler_rev_str(void) {
#if NM_V2_HAS_AIR_COMPILER
    const char *rev = nm_air_compiler_revision();
    return rev ? rev : "air-to-nir-v2";
#else
    return "nm-v2-no-air";
#endif
}

#if NM_V2_HAS_AIR_COMPILER
static NMV2Function *nm_v2_clone_function_for_compile(NMV2Function *src) {
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = src->_device;
    fn->_parentLibrary = src->_parentLibrary;
    fn->_name = [src->_name copy];
    fn->_specializedName = [src->_specializedName copy];
    fn->_functionType = src->_functionType;
    fn->_options = src->_options;
    fn->_metallibData = src->_metallibData;
    fn->_dependentLibraries = src->_dependentLibraries;
    fn->_isStitched = src->_isStitched;
    fn->_stitchData = src->_stitchData;
    fn->_constantValuesSnapshot = src->_constantValuesSnapshot;
    fn->_usesBufferVaTable = src->_usesBufferVaTable;
    NMV2_LOCK(src) {
        fn->_appleFunction = src->_appleFunction;
        fn->_glirData = src->_glirData;
        fn->_glirPluginData = src->_glirPluginData;
        fn->_pluginReturnData = src->_pluginReturnData;
        fn->_glirBitcodeType = src->_glirBitcodeType;
        fn->_glirCompiled = src->_glirCompiled;
        fn->_specializedBitcodeData = src->_specializedBitcodeData;
    }
    [fn _copyFunctionConstantMetadataFrom:src];
    memcpy(fn->_bitCodeHash, src->_bitCodeHash, 32);
    memcpy(fn->_fcHash, src->_fcHash, 32);
    return fn;
}
#endif

static NMV2Function *nm_v2_make_empty_depth_only_fs(id<MTLDevice> device) {
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = device;
    fn->_name = @"__nm_empty_depth_only_fs";
    fn->_functionType = MTLFunctionTypeFragment;
    // Exact A740 IR3 cat0 OPC_END (6 << 55 => hi word 0x03000000) + nops, 128B (1 instrlen block).
    uint32_t stub[32]{};
    stub[1] = 0x03000000u;
    fn->_ir3Bytecode = [NSData dataWithBytes:stub length:sizeof(stub)];
    fn->_instrlenBlocks = 1u;
    // Mesa freedreno_devices.py:822 (a7xx_gen2 A740 fs_must_have_non_zero_constlen_quirk, #240.3):
    // FS CONSTLEN must be >= 4 vec4s on Adreno 740.
    fn->_constlenVec4s = 4u;
    fn->_fullRegs = 0u;
    fn->_halfRegs = 0u;
    fn->_branchstack = 0u;
    fn->_psOutputRegid = 0xFCu;
    for (int i = 0; i < 8; ++i) {
        fn->_fsMrtRegid[i] = 0xFCu;
    }
    fn->_fsDepthRegid = 0xFCu;
    fn->_fsSmaskOutRegid = 0xFCu;
    fn->_fsStencilrefRegid = 0xFCu;
    fn->_usesDescSet1 = YES;
    fn->_hasBindingReflection = YES;
    const char *tag = "nm-a740-empty-depth-only-fs-v1";
    CC_SHA256(tag, (CC_LONG)strlen(tag), fn->_bitCodeHash);
    return fn;
}

- (id<MTLComputePipelineState>)_newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                    linkedFunctions:(MTLLinkedFunctions *)linkedFunctions
                                                 preloadedLibraries:(NSArray *)preloadedLibraries
                                                              label:(NSString *)label
                                                              error:(NSError **)error {
    return [self _newComputePipelineStateWithFunction:computeFunction
                                      linkedFunctions:linkedFunctions
                                   preloadedLibraries:preloadedLibraries
                                                label:label
                                    localSizeOverride:nullptr
                                             specOpts:nullptr
                                                error:error];
}

- (id<MTLComputePipelineState>)_newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                    linkedFunctions:(MTLLinkedFunctions *)linkedFunctions
                                                 preloadedLibraries:(NSArray *)preloadedLibraries
                                                              label:(NSString *)label
                                                  localSizeOverride:(const uint32_t *)localSizeOverride
                                                           specOpts:(const NmV2AirSpecOpts *)specOpts
                                                              error:(NSError **)error {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable");
        return nil;
    }
    if (![computeFunction isKindOfClass:[NMV2Function class]]) {
        nm_v2_diag_logf("newComputePipelineState -> nil (foreign fn class=%s)",
                        computeFunction ? class_getName(object_getClass(computeFunction)) : "nil");
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid compute function");
        return nil;
    }
    const BOOL hasLocalOverride =
        (localSizeOverride != nullptr) &&
        (localSizeOverride[0] != 0u || localSizeOverride[1] != 0u || localSizeOverride[2] != 0u);
    NMV2Function *fn = (NMV2Function *)computeFunction;
    NSData *earlyKey = nil;
#if NM_V2_HAS_AIR_COMPILER
    // All specializations, including archive checks, still take the full path.
    if (!specOpts && !hasLocalOverride && !linkedFunctions && !preloadedLibraries.count &&
        !label && fn->_stageSerial) {
        earlyKey = [NSData dataWithBytes:&fn->_stageSerial length:sizeof(fn->_stageSerial)];
        NMV2_LOCK(st) {
            if (id hit = st->_pipelineCache[earlyKey]) return hit;
        }
    }
#endif
    std::vector<uint8_t> linkedHashes;
    uint32_t missingLinked = 0;
    NSArray<NMV2Function *> *resolvedLinked = nm_v2_collect_linked_functions(
        linkedFunctions, &linkedHashes, &missingLinked, nm_v2_effective_preloaded_libraries(preloadedLibraries, fn));

#if NM_V2_HAS_AIR_COMPILER
    BOOL hasAirSource = NO;
    NMV2_LOCK(fn) {
        hasAirSource =
            (fn->_metallibData && fn->_metallibData.length > 0) ||
            (fn->_glirData && fn->_glirData.length > 0) ||
            (fn->_isStitched && fn->_stitchData != nil && !fn->_stitchData->_nodes.empty());
    }
    if (!hasAirSource && specOpts && specOpts->failOnBinaryArchiveMiss) {
        if (error) *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
            code:MTLBinaryArchiveErrorCompilationFailure userInfo:nil];
        return nil;
    }
    const BOOL hasSpecOpts = (specOpts != nullptr) &&
        (specOpts->cubicSamplerMask != 0u ||
         specOpts->bgr10XrTextureMask || specOpts->bgra10XrTextureMask || specOpts->xrSrgbTextureMask ||
         specOpts->bgr10XrRenderMask != 0u ||
         specOpts->csRequiredThreads != 0u ||
         specOpts->stageInput != nullptr ||
         specOpts->binaryArchives.count > 0 ||
         specOpts->failOnBinaryArchiveMiss ||
         specOpts->storeToArchive != nil);
    const BOOL needsCloneCompile =
        hasAirSource && (hasLocalOverride || hasSpecOpts || (resolvedLinked.count > 0 && missingLinked == 0));
    if (needsCloneCompile) {
        NMV2Function *specFn = nm_v2_clone_function_for_compile(fn);
        if (!nm_v2_compile_air_function_ex(st, specFn, nil, linkedFunctions, NO, NO, nullptr, error, 1u,
                                           hasLocalOverride ? localSizeOverride : nullptr,
                                           preloadedLibraries, 0u, specOpts)) {
            nm_v2_diag_logf("newComputePipelineState -> nil (spec/linked compile failed fn=%s err=%s)",
                            fn->_name.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            return nil;
        }
        fn = specFn;
    } else if (hasAirSource) {
        // P0-2: Always route through @synchronized(fn) inside nm_v2_compile_air_function (fast-path
        // returns immediately if already compiled) to avoid unsynchronized reads of _ir3Bytecode/ivars.
        if (!nm_v2_compile_air_function(st, fn, nil, linkedFunctions, error, preloadedLibraries)) {
            nm_v2_diag_logf("newComputePipelineState -> nil (compile failed fn=%s err=%s)",
                            fn->_name.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            return nil;
        }
    }
#else
    (void)hasLocalOverride;
    if (resolvedLinked.count > 0) {
        missingLinked += (uint32_t)resolvedLinked.count;
    }
#endif
    // Contract 7 strict honesty: NEVER succeed with token_id == 0 / missing IR3 bytecode (#179.4).
    if (!fn->_ir3Bytecode || fn->_ir3Bytecode.length == 0) {
        nm_v2_diag_logf("newComputePipelineState -> nil (no ir3 bytecode fn=%s)",
                        fn->_name.UTF8String ?: "");
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"compute function has no compiled A740 IR3 bytecode");
        }
        return nil;
    }

    // 10-dimensional PipelineCacheKey (Contract 7 rejects unresolved linked functions).
    uint8_t layoutHash[32]{};
    {
        const uint32_t layoutWords[4] = {
            (uint32_t)fn->_constsUboIdx, fn->_constantDataOffset, fn->_constantDataSize,
            fn->_inlineSamplerCount,
        };
        CC_SHA256(layoutWords, (CC_LONG)sizeof(layoutWords), layoutHash);
    }
    uint8_t specHash[32]{};
    {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        const uint32_t specWords[20] = {
            fn->_constlenVec4s, fn->_fullRegs, fn->_halfRegs, fn->_branchstack,
            fn->_sharedSizeBytes, fn->_shaderFlags,
            fn->_pvtmemSizeBytes, fn->_pvtmemPerWave ? 1u : 0u,
            fn->_csLocalIdRegid, fn->_csWgidConstid, fn->_csWgsizeConstid,
            fn->_csNumWorkgroupsConstid, fn->_csMaxWaves, fn->_csHasBarrier ? 1u : 0u,
            fn->_immConstOffsetVec4,
            fn->_uboSlotMask, fn->_rwBufSlotMask, fn->_subgroupSize,
            (fn->_usesArgbufSlots ? 1u : 0u) | (fn->_usesBufferVaTable ? 2u : 0u) | (fn->_usesCsMipViews ? 4u : 0u),
            fn->_hasBindingReflection ? 1u : 0u,
        };
        CC_SHA256_Update(&ctx, specWords, (CC_LONG)sizeof(specWords));
        const uint64_t rwTexMasks[2] = { fn->_rwTexSlotMaskLo, fn->_rwTexSlotMaskHi };
        CC_SHA256_Update(&ctx, rwTexMasks, (CC_LONG)sizeof(rwTexMasks));
        const uint32_t tgCnt = std::min(fn->_dynTgSlotCount, kNMV2MaxComputeBufferSlots);
        CC_SHA256_Update(&ctx, &tgCnt, (CC_LONG)sizeof(tgCnt));
        if (tgCnt > 0u) {
            CC_SHA256_Update(&ctx, fn->_dynTgSlots, (CC_LONG)(tgCnt * sizeof(uint32_t)));
        }
        const uint32_t isCnt = std::min(fn->_inlineSamplerCount, kNMV2MaxInlineSamplers);
        CC_SHA256_Update(&ctx, &isCnt, (CC_LONG)sizeof(isCnt));
        if (isCnt > 0u) {
            CC_SHA256_Update(&ctx, fn->_inlineSamplers, (CC_LONG)(isCnt * sizeof(NMV2InlineSamplerSlot)));
        }
        const uint32_t immLen = (uint32_t)fn->_immWordsData.length;
        CC_SHA256_Update(&ctx, &immLen, (CC_LONG)sizeof(immLen));
        if (immLen > 0u && fn->_immWordsData.bytes) {
            CC_SHA256_Update(&ctx, fn->_immWordsData.bytes, (CC_LONG)immLen);
        }
        const uint32_t specExtra[6] = {
            fn->_csMaxTotalThreads,
            specOpts ? specOpts->cubicSamplerMask : 0u,
            specOpts ? (uint32_t)(specOpts->bgr10XrTextureMask & 0xFFFFFFFFULL) : 0u,
            specOpts ? (uint32_t)(specOpts->bgr10XrTextureMask >> 32) : 0u,
            specOpts ? specOpts->csRequiredThreads : 0u,
            (specOpts && specOpts->stageInput) ? (0x80000000u | specOpts->stageInput->region_buffer) : 0u,
        };
        CC_SHA256_Update(&ctx, specExtra, (CC_LONG)sizeof(specExtra));
        const uint64_t xrExtra[] = {specOpts ? specOpts->bgra10XrTextureMask : 0,
                                    specOpts ? specOpts->xrSrgbTextureMask : 0};
        CC_SHA256_Update(&ctx, xrExtra, sizeof(xrExtra));
#if NM_V2_HAS_AIR_COMPILER
        if (specOpts && specOpts->stageInput)
            CC_SHA256_Update(&ctx, specOpts->stageInput, sizeof(*specOpts->stageInput));
#endif
        CC_SHA256_Final(specHash, &ctx);
    }
    uint8_t cacheDigest[16]{};
    const uint64_t featureBits =
        (uint64_t)(st->_devInfo.chip_id ? st->_devInfo.chip_id : NM_ADRENO740_CHIP_ID) |
        (1ULL << 32); // Dynamic A740/A750 chip_id + bindless desc_set=0
    const uint32_t linkedHashCount = (uint32_t)(linkedHashes.size() / 32u);
    const int32_t krc = nm_v2_pipeline_cache_key_digest_ex(
        nm_v2_compiler_rev_str(), 2u, fn->_bitCodeHash, fn->_fcHash,
        nullptr, 0u, 1u,
        linkedHashCount ? linkedHashes.data() : nullptr, linkedHashCount,
        layoutHash, specHash, featureBits, missingLinked, cacheDigest);
    if (krc != NM_V2_OK) {
        if (error) {
            *error = nm_make_error(krc, @"compute pipeline cache key rejected (missing linked functions or invalid key)");
        }
        return nil;
    }
    id cacheKey = earlyKey ?: (id)[NSString stringWithFormat:@"cs:%@", nm_v2_hex16(cacheDigest)];
    NMV2_LOCK(st) {
        id cached = st->_pipelineCache[cacheKey];
        if ([cached isKindOfClass:[NMV2ComputePipelineState class]]) {
            return (id<MTLComputePipelineState>)cached;
        }
    }

    // C2-P0.6: Ensure device-level A740 PVT_MEM scratch BO BEFORE publishing compute PSO.
    NMV2TransientBO *pvtBO = nil;
    uint32_t pvtPerItem = 0u, pvtPerSp = 0u;
    if (fn->_pvtmemSizeBytes > 0u) {
        uint64_t pvtTotalBo = 0ULL;
        if (!nm_v2_compute_a740_pvtmem_layout(fn->_pvtmemSizeBytes, fn->_pvtmemPerWave, &pvtPerItem, &pvtPerSp, &pvtTotalBo)) {
            if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"compute shader pvtmem size exceeds Adreno 740 limit");
            return nil;
        }
        pvtBO = [st _ensurePvtMemBOForTotalBytes:pvtTotalBo perItem:pvtPerItem perWave:fn->_pvtmemPerWave];
        if (!pvtBO) {
            if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate Adreno 740 compute PVT_MEM scratch BO");
            return nil;
        }
    }

    const uint64_t codeBytes = (uint64_t)fn->_ir3Bytecode.length;
    const uint64_t csImmBytes = (uint64_t)fn->_immWordsData.length;
    NMV2ShaderBinarySlab *shaderSlab = nil;
    NmV2ResourceInfo shaderInfo{};
    uint64_t csImmOffset = 0ULL;
    int32_t csAllocRc = NM_V2_OK;
    if (![st _allocShaderBinaryBytes:codeBytes
                               bytes:fn->_ir3Bytecode.bytes
                            immBytes:csImmBytes
                              immSrc:fn->_immWordsData.bytes
                             outSlab:&shaderSlab
                             outInfo:&shaderInfo
                        outImmOffset:&csImmOffset
                               outRc:&csAllocRc]) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate shader binary BO");
        return nil;
    }

    BOOL isAirCompiled = NO;
#if NM_V2_HAS_AIR_COMPILER
    isAirCompiled = fn->_hasAirCompiled;
#endif
    NMV2ComputePipelineState *pso = [[NMV2ComputePipelineState alloc] init];
    pso->_device = (id<MTLDevice>)self;
    pso->_backendBox = st->_backendBox;
    pso->_function = fn;
    pso->_linkedFunctions = [resolvedLinked copy];
    pso->_shaderRes = shaderInfo;
    pso->_shaderSlab = shaderSlab;
    pso->_pvtmemBO = pvtBO;
    pso->_pvtmemSizePerItem = pvtPerItem;
    pso->_pvtmemTotalSize = pvtPerSp;
    pso->_pvtmemPerWave = fn->_pvtmemPerWave;
    pso->_hasAirCompiled = isAirCompiled;
    pso->_constlenVec4s = fn->_constlenVec4s;
    pso->_instrlenBlocks = fn->_instrlenBlocks ? fn->_instrlenBlocks : (uint32_t)((codeBytes + 127u) / 128u);
    pso->_fullRegs = fn->_fullRegs;
    pso->_halfRegs = fn->_halfRegs;
    pso->_branchstack = fn->_branchstack;
    pso->_sharedSizeBytes = fn->_sharedSizeBytes;
    // D1-P0.2: Trust reflected NM_AIR_REFL_DOUBLE_THREADSIZE exclusively when compiled via air-to-nir
    // (on A740 a7xx_gen2, full_regs > 12 MUST stay THREAD64 — never override to THREAD128!).
    pso->_threadsizeMode = isAirCompiled
        ? ((fn->_shaderFlags & (1u << 1)) ? 1u : 0u)
        : ((fn->_shaderFlags & (1u << 1)) ? 1u : (fn->_fullRegs <= 12u ? 1u : 0u));
    // Match NM_CS_REFLECT_* bits in ib_writer.hpp: EARLY_PREAMBLE(0), BINDLESS_{TEX,SAMP,UAV,UBO}(1..4), ROUND_ROBIN(8).
    pso->_reflectFlags = ((fn->_shaderFlags & 1u) ? (1u << 0) : 0u) |
                         (1u << 1) | (1u << 2) | (1u << 3) | (1u << 4) |
                         ((fn->_shaderFlags & (1u << 3)) ? (1u << 8) : 0u);
    pso->_localIdRegid = fn->_csLocalIdRegid;
    pso->_wgidConstid = fn->_csWgidConstid;
    pso->_wgsizeConstid = fn->_csWgsizeConstid;
    pso->_wgoffsetConstid = fn->_csNumWorkgroupsConstid;
    pso->_maxWaves = fn->_csMaxWaves;
    pso->_maxTotalThreads = fn->_csMaxTotalThreads;
    pso->_hasBarrier = fn->_csHasBarrier;
    pso->_constsUboIdx = fn->_constsUboIdx;
    pso->_constantDataOffset = fn->_constantDataOffset;
    pso->_constantDataSize = fn->_constantDataSize;
    pso->_immWords = fn->_immWordsData;
    pso->_immConstOffsetVec4 = fn->_immConstOffsetVec4;
    pso->_immWordsOffset = csImmOffset;
    {
        const uint32_t rawVec4s = (uint32_t)((csImmBytes + 15ULL) / 16ULL);
        const uint32_t alignedVec4s = (rawVec4s + 3u) & ~3u;
        const uint32_t maxCl = (pso->_constlenVec4s < 512u) ? pso->_constlenVec4s : 512u;
        pso->_immWordsVec4s =
            (alignedVec4s > 0u &&
             (pso->_immConstOffsetVec4 & 3u) == 0u &&
             pso->_immConstOffsetVec4 + alignedVec4s <= maxCl)
                ? alignedVec4s
                : 0u;
    }
    pso->_uboSlotMask = fn->_uboSlotMask;
    pso->_rwBufSlotMask = fn->_rwBufSlotMask;
    pso->_rwTexSlotMaskLo = fn->_rwTexSlotMaskLo;
    pso->_rwTexSlotMaskHi = fn->_rwTexSlotMaskHi;
    pso->_subgroupSize = fn->_subgroupSize;
    pso->_usesArgbufSlots = fn->_usesArgbufSlots;
    pso->_usesBufferVaTable = fn->_usesBufferVaTable;
    pso->_usesCsMipViews = fn->_usesCsMipViews;
    pso->_maxBindlessSlot = fn->_maxReflectedBindlessSlot;
    if (pso->_usesCsMipViews && pso->_maxBindlessSlot < 247u) {
        pso->_maxBindlessSlot = 247u;
    }
    memcpy(pso->_reflectedSlotMask, fn->_reflectedSlotMask, sizeof(pso->_reflectedSlotMask));
    pso->_hasReflectedSlotMask = fn->_hasReflectedSlotMask;
    pso->_usedBufSlotMask =
        (fn->_hasBindingReflection && !fn->_usesArgbufSlots && !fn->_usesBufferVaTable)
            ? fn->_usedBufSlotMask : 0xFFFFFFFFu;
    pso->_dynTgSlotCount = (fn->_dynTgSlotCount <= kNMV2MaxComputeBufferSlots)
        ? fn->_dynTgSlotCount : kNMV2MaxComputeBufferSlots;
    for (uint32_t i = 0; i < pso->_dynTgSlotCount; ++i) {
        pso->_dynTgSlots[i] = fn->_dynTgSlots[i];
    }
    pso->_hasBindingReflection = fn->_hasBindingReflection;
    pso->_inlineSamplerCount =
        (fn->_inlineSamplerCount <= kNMV2MaxInlineSamplers) ? fn->_inlineSamplerCount : kNMV2MaxInlineSamplers;
    for (uint32_t i = 0; i < pso->_inlineSamplerCount; ++i) {
        pso->_inlineSamplers[i] = fn->_inlineSamplers[i];
    }
    pso->_label = [label copy];
    pso->_linkedFunctionsDescriptor = linkedFunctions ? [linkedFunctions copy] : nil;
    pso->_preloadedLibraries = preloadedLibraries.count > 0 ? [preloadedLibraries copy] : nil;
    pso->_isTpgSpecialized = hasLocalOverride;
    pso->_csRequiredThreads = specOpts ? specOpts->csRequiredThreads : 0u;
#if NM_V2_HAS_AIR_COMPILER
    if (specOpts && specOpts->stageInput) {
        pso->_hasStageIn = YES;
        pso->_stageInRegionBufSlot = specOpts->stageInput->region_buffer;
        pso->_stageInLayout = *specOpts->stageInput;
    }
#endif
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropPipelines = nil;
    NMV2_LOCK(st) {
        if (st->_pipelineCache.count >= nm_v2_pipeline_cache_max_entries()) {
            dropPipelines = st->_pipelineCache;
            st->_pipelineCache = [[NSMutableDictionary alloc] init];
        }
        st->_pipelineCache[cacheKey] = pso;
    }
    dropPipelines = nil;
    return pso;
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                             error:(NSError **)error {
    return [self _newComputePipelineStateWithFunction:computeFunction
                                      linkedFunctions:nil
                                   preloadedLibraries:nil
                                                label:nil
                                                error:error];
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                           options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
                                                             error:(NSError **)error {
    (void)options;
    if (reflection) *reflection = nil;
    if (options & MTLPipelineOptionFailOnBinaryArchiveMiss) {
        // The function-only API supplies no archives.
        if (error) *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
            code:MTLBinaryArchiveErrorCompilationFailure userInfo:nil];
        return nil;
    }
    id<MTLComputePipelineState> pso = [self newComputePipelineStateWithFunction:computeFunction error:error];
    if (pso && reflection) *reflection = ((NMV2ComputePipelineState *)pso).reflection;
    return pso;
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                          completionHandler:(MTLNewComputePipelineStateCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLComputePipelineState> pso = [self newComputePipelineStateWithFunction:computeFunction error:&err];
        if (completionHandler) completionHandler(pso, err);
    });
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                    options:(MTLPipelineOption)options
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        MTLComputePipelineReflection *refl = nil;
        id<MTLComputePipelineState> pso = [self newComputePipelineStateWithFunction:computeFunction
                                                                            options:options
                                                                         reflection:&refl
                                                                              error:&err];
        if (completionHandler) completionHandler(pso, refl, err);
    });
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                                               error:(NSError **)error {
    return [self newComputePipelineStateWithDescriptor:descriptor
                                               options:MTLPipelineOptionNone
                                            reflection:nil
                                                 error:error];
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                                             options:(MTLPipelineOption)options
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
                                                               error:(NSError **)error {
    (void)options;
    if (reflection) *reflection = nil;
    if (!descriptor) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"compute pipeline descriptor is nil");
        return nil;
    }
    NmV2AirSpecOpts descOpts{};
    BOOL useDescOpts = NO;
    if (descriptor.maxTotalThreadsPerThreadgroup > 0) {
        descOpts.csRequiredThreads = (uint32_t)descriptor.maxTotalThreadsPerThreadgroup;
        useDescOpts = YES;
    }
    if (descriptor.binaryArchives.count > 0) {
        descOpts.binaryArchives = descriptor.binaryArchives;
        useDescOpts = YES;
    }
    if ((options & MTLPipelineOptionFailOnBinaryArchiveMiss) != 0) {
        descOpts.failOnBinaryArchiveMiss = YES;
        useDescOpts = YES;
    }
#if NM_V2_HAS_AIR_COMPILER
    NmAirStageInput stageInput{};
    if (descriptor.stageInputDescriptor) {
        MTLStageInputOutputDescriptor *sid = descriptor.stageInputDescriptor;
        uint32_t usedBufMask = 0u;
        BOOL anyStageAttr = NO;
        for (NSUInteger a = 0; a < 31; ++a) {
            MTLAttributeDescriptor *ad = sid.attributes[a];
            if (!ad || ad.format == MTLAttributeFormatInvalid) continue;
            uint32_t fmt = 0u;
            if (ad.format == MTLAttributeFormatUShort2Normalized) {
                fmt = NM_STAGE_USHORT2_UNORM;
            } else if (ad.format == MTLAttributeFormatUChar) {
                fmt = NM_STAGE_UCHAR;
            } else {
                if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unsupported compute stage_in attribute format");
                return nil;
            }
            const NSUInteger bi = ad.bufferIndex;
            if (bi >= 31) {
                if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"compute stage_in bufferIndex out of range");
                return nil;
            }
            MTLBufferLayoutDescriptor *bl = sid.layouts[bi];
            const uint32_t axis = (bl && bl.stepFunction == MTLStepFunctionThreadPositionInGridY) ? 1u : 0u;
            stageInput.attributes[a].format = fmt;
            stageInput.attributes[a].buffer_index = (uint32_t)bi;
            stageInput.attributes[a].offset = (uint32_t)ad.offset;
            stageInput.attributes[a].stride = bl ? (uint32_t)bl.stride : 0u;
            stageInput.attributes[a].axis = axis;
            usedBufMask |= (1u << (uint32_t)bi);
            anyStageAttr = YES;
        }
        if (anyStageAttr) {
            uint32_t freeSlot = 30u;
            while (freeSlot > 0u && (usedBufMask & (1u << freeSlot)) != 0u) {
                --freeSlot;
            }
            stageInput.region_buffer = freeSlot;
            descOpts.stageInput = &stageInput;
            useDescOpts = YES;
        }
    }
#endif
    id<MTLComputePipelineState> pso = [self _newComputePipelineStateWithFunction:descriptor.computeFunction
                                                                 linkedFunctions:descriptor.linkedFunctions
                                                              preloadedLibraries:descriptor.preloadedLibraries
                                                                           label:descriptor.label
                                                               localSizeOverride:nullptr
                                                                        specOpts:(useDescOpts ? &descOpts : nullptr)
                                                                           error:error];
    if (pso && reflection) *reflection = ((NMV2ComputePipelineState *)pso).reflection;
    return pso;
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                            completionHandler:(MTLNewComputePipelineStateCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLComputePipelineState> pso = [self newComputePipelineStateWithDescriptor:descriptor error:&err];
        if (completionHandler) completionHandler(pso, err);
    });
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                      options:(MTLPipelineOption)options
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        MTLComputePipelineReflection *refl = nil;
        id<MTLComputePipelineState> pso = [self newComputePipelineStateWithDescriptor:descriptor
                                                                              options:options
                                                                           reflection:&refl
                                                                                error:&err];
        if (completionHandler) completionHandler(pso, refl, err);
    });
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                             error:(NSError **)error {
    return [self _newRenderPipelineStateWithDescriptor:descriptor
                                               xrInputs:NMV2XRMasks{}
                                               options:MTLPipelineOptionNone
                                        storeToArchive:nil
                                                 error:error];
}

- (id<MTLRenderPipelineState>)_newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                            xrInputs:(NMV2XRMasks)inputs
                                                            options:(MTLPipelineOption)options
                                                     storeToArchive:(NMV2BinaryArchive *)storeToArchive
                                                              error:(NSError **)error {
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st || !st->_dev) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable");
        return nil;
    }
    if (!descriptor) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"render pipeline descriptor is nil");
        return nil;
    }
    if (![descriptor.vertexFunction isKindOfClass:[NMV2Function class]]) {
        nm_v2_diag_logf("newRenderPipelineState -> nil (foreign vs class=%s)",
                        descriptor.vertexFunction ? class_getName(object_getClass(descriptor.vertexFunction)) : "nil");
        if (error) {
            *error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                   @"render pipeline requires valid NativeAdrenoMetalV2 vertex function");
        }
        return nil;
    }

    NMV2Function *vsFn = (NMV2Function *)descriptor.vertexFunction;
    NMV2Function *fsFn = nil;
    BOOL synthesizedEmptyDepthFs = NO;
    if (!descriptor.fragmentFunction) {
        // Metal allows fragmentFunction == nil even when colorAttachments have valid pixelFormats
        // (e.g., RenderBox / IconRendering stencil-mask-only passes with colorAttachments[0] bound
        // and writeMask == None, or depth/stencil-only prepasses). Color writes and blending are
        // disabled below whenever synthesizedEmptyDepthFs == YES.
        fsFn = nm_v2_make_empty_depth_only_fs((id<MTLDevice>)self);
        synthesizedEmptyDepthFs = YES;
    } else if (![descriptor.fragmentFunction isKindOfClass:[NMV2Function class]]) {
        nm_v2_diag_logf("newRenderPipelineState -> nil (foreign fs class=%s vs=%s)",
                        descriptor.fragmentFunction ? class_getName(object_getClass(descriptor.fragmentFunction)) : "nil",
                        vsFn->_name.UTF8String ?: "");
        if (error) {
            *error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                   @"render pipeline requires valid NativeAdrenoMetalV2 fragment function");
        }
        return nil;
    } else {
        fsFn = (NMV2Function *)descriptor.fragmentFunction;
    }

    NSData *earlyKey = nil;
#if NM_V2_HAS_AIR_COMPILER
    // Use the existing bounded per-device dictionary and its eviction lock. An
    // archive lookup/store must run even if a matching ordinary PSO is resident.
    if (!storeToArchive && !descriptor.binaryArchives.count && options == MTLPipelineOptionNone &&
        !synthesizedEmptyDepthFs && vsFn->_stageSerial && fsFn->_stageSerial &&
        !descriptor.label && !descriptor.vertexLinkedFunctions && !descriptor.fragmentLinkedFunctions &&
        !descriptor.vertexPreloadedLibraries.count && !descriptor.fragmentPreloadedLibraries.count &&
        descriptor.tessellationPartitionMode == MTLTessellationPartitionModePow2 &&
        descriptor.tessellationControlPointIndexType == MTLTessellationControlPointIndexTypeNone &&
        descriptor.tessellationOutputWindingOrder == MTLWindingClockwise &&
        !descriptor.isTessellationFactorScaleEnabled &&
        !(vsFn->_hasAirCompiled && vsFn->_airCompiled.reflection.is_post_tess_vertex)) {
        auto enabled = [&](const char *name) {
            SEL sel = sel_registerName(name);
            return [descriptor respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, sel);
        };
        if (!enabled("isLogicOperationEnabled") && !enabled("openGLModeEnabled")) {
            NMV2RenderKey k{};
            k.vs = vsFn->_stageSerial;
            k.fs = fsFn->_stageSerial;
            k.packed = inputs.packed;
            k.words = inputs.words;
            k.srgb = inputs.srgb;
            k.samples = descriptor.rasterSampleCount;
            k.depth = descriptor.depthAttachmentPixelFormat;
            k.stencil = descriptor.stencilAttachmentPixelFormat;
            k.topology = descriptor.inputPrimitiveTopology;
            k.coverage = descriptor.isAlphaToCoverageEnabled;
            k.alphaOne = descriptor.isAlphaToOneEnabled;
            k.raster = descriptor.isRasterizationEnabled;
            for (unsigned i = 0; i < 8; ++i) {
                auto c = descriptor.colorAttachments[i];
                k.colors[i] = {c.pixelFormat, c.writeMask, (uint64_t)c.isBlendingEnabled,
                    c.sourceRGBBlendFactor, c.destinationRGBBlendFactor, c.rgbBlendOperation,
                    c.sourceAlphaBlendFactor, c.destinationAlphaBlendFactor, c.alphaBlendOperation};
            }
            if (auto vd = descriptor.vertexDescriptor) {
                k.hasVertexDescriptor = 1;
                for (unsigned i = 0; i < 31; ++i) {
                    auto a = vd.attributes[i];
                    auto l = vd.layouts[i];
                    k.vertex[i] = {a.format, a.offset, a.bufferIndex, l.stride, l.stepFunction, l.stepRate};
                }
            }
            earlyKey = [NSData dataWithBytes:&k length:k.size()];
            NMV2_LOCK(st) {
                if (id hit = st->_pipelineCache[earlyKey]) return hit;
            }
        }
    }
#endif
    std::vector<uint8_t> linkedHashes;
    uint32_t vsMissingLinked = 0, fsMissingLinked = 0;
    NSArray *vsPreloaded = descriptor.vertexPreloadedLibraries;
    NSArray *fsPreloaded = descriptor.fragmentPreloadedLibraries;
    NSArray<NMV2Function *> *vsResolvedLinked =
        nm_v2_collect_linked_functions(descriptor.vertexLinkedFunctions, &linkedHashes, &vsMissingLinked,
                                       nm_v2_effective_preloaded_libraries(vsPreloaded, vsFn));
    NSArray<NMV2Function *> *fsResolvedLinked =
        nm_v2_collect_linked_functions(descriptor.fragmentLinkedFunctions, &linkedHashes, &fsMissingLinked,
                                       nm_v2_effective_preloaded_libraries(fsPreloaded, fsFn));
    uint32_t missingLinked = vsMissingLinked + fsMissingLinked;

#if NM_V2_HAS_AIR_COMPILER
    auto fnHasAirSource = [](NMV2Function *fn) -> BOOL {
        if (!fn) return NO;
        BOOL has = NO;
        NMV2_LOCK(fn) {
            has = (fn->_metallibData && fn->_metallibData.length > 0) ||
                  (fn->_glirData && fn->_glirData.length > 0) ||
                  (fn->_isStitched && fn->_stitchData != nil && !fn->_stitchData->_nodes.empty());
        }
        return has;
    };
    const BOOL vsHasAirSource = fnHasAirSource(vsFn);
    if ((options & MTLPipelineOptionFailOnBinaryArchiveMiss) &&
        (!vsHasAirSource || (!synthesizedEmptyDepthFs && !fnHasAirSource(fsFn)))) {
        if (error) *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
            code:MTLBinaryArchiveErrorCompilationFailure userInfo:nil];
        return nil;
    }
    const BOOL hasRenderArchiveOpts =
        (descriptor.binaryArchives.count > 0 ||
         (options & MTLPipelineOptionFailOnBinaryArchiveMiss) != 0 ||
         storeToArchive != nil);
    NmV2AirSpecOpts vsArchOpts{};
    vsArchOpts.binaryArchives = descriptor.binaryArchives;
    vsArchOpts.failOnBinaryArchiveMiss = ((options & MTLPipelineOptionFailOnBinaryArchiveMiss) != 0);
    vsArchOpts.storeToArchive = storeToArchive;
    NmAirStageInput tessStageInput{};
    BOOL hasTessStageInput = NO;
    if (MTLVertexDescriptor *tvd = descriptor.vertexDescriptor) {
        for (NSUInteger a = 0; a < 31; ++a) {
            MTLVertexAttributeDescriptor *ad = tvd.attributes[a];
            if (!ad || ad.format == MTLVertexFormatInvalid || ad.bufferIndex >= 31) continue;
            MTLVertexBufferLayoutDescriptor *ld = tvd.layouts[ad.bufferIndex];
            if (!ld) continue;
            uint32_t sf = 0u;
            if (ld.stepFunction == MTLVertexStepFunctionPerPatch) sf = 3u;
            else if (ld.stepFunction == MTLVertexStepFunctionPerPatchControlPoint) sf = 4u;
            else continue;
            uint32_t fmt = 0u;
            if (ad.format == MTLVertexFormatFloat) fmt = NM_STAGE_FLOAT;
            else if (ad.format == MTLVertexFormatFloat2) fmt = NM_STAGE_FLOAT2;
            else if (ad.format == MTLVertexFormatFloat3) fmt = NM_STAGE_FLOAT3;
            else if (ad.format == MTLVertexFormatFloat4) fmt = NM_STAGE_FLOAT4;
            if (fmt != 0u) {
                tessStageInput.attributes[a].format = fmt;
                tessStageInput.attributes[a].buffer_index = (uint32_t)ad.bufferIndex;
                tessStageInput.attributes[a].offset = (uint32_t)ad.offset;
                tessStageInput.attributes[a].stride = (uint32_t)ld.stride;
                tessStageInput.attributes[a].axis = 0u;
                tessStageInput.attributes[a].step_function = sf;
                hasTessStageInput = YES;
            }
        }
    }
    if (hasTessStageInput) {
        vsArchOpts.stageInput = &tessStageInput;
    }
    const NmV2AirSpecOpts *vsArchPtr = (hasRenderArchiveOpts || hasTessStageInput) ? &vsArchOpts : nullptr;
    if (((vsResolvedLinked.count > 0 && vsMissingLinked == 0) || hasRenderArchiveOpts || hasTessStageInput) && vsHasAirSource) {
        NMV2Function *linkedVs = nm_v2_clone_function_for_compile(vsFn);
        if (!nm_v2_compile_air_function_ex(st, linkedVs, nil, descriptor.vertexLinkedFunctions,
                                           NO, NO, nullptr, error, 1u, nullptr, vsPreloaded, 0u, vsArchPtr)) {
            nm_v2_diag_logf("newRenderPipelineState -> nil (vs linked compile failed vs=%s err=%s)",
                            vsFn->_name.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            return nil;
        }
        vsFn = linkedVs;
    } else if (vsHasAirSource) {
        // P0-2: Always synchronize via nm_v2_compile_air_function fast-path on shared MTLFunctions.
        if (!nm_v2_compile_air_function(st, vsFn, nil, descriptor.vertexLinkedFunctions, error, vsPreloaded)) {
            nm_v2_oslog_err("newRenderPSO -> nil (vs compile failed vs=%s err=%s)",
                            vsFn->_name.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            nm_v2_diag_logf("newRenderPipelineState -> nil (vs compile failed vs=%s err=%s)",
                            vsFn->_name.UTF8String ?: "",
                            (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
            return nil;
        }
    }
    NMV2XRMasks outputs{};
    for (unsigned i = 0; i < 8; ++i)
        outputs.add(nm_v2_map_mtl_pixel_format(descriptor.colorAttachments[i].pixelFormat), i);
    NmV2AirSpecOpts fsSpecOpts = vsArchOpts;
    fsSpecOpts.bgr10XrRenderMask = (uint32_t)outputs.packed;
    fsSpecOpts.bgra10XrRenderMask = (uint32_t)outputs.words;
    fsSpecOpts.xrSrgbRenderMask = (uint32_t)outputs.srgb;
    fsSpecOpts.bgr10XrTextureMask = inputs.packed;
    fsSpecOpts.bgra10XrTextureMask = inputs.words;
    fsSpecOpts.xrSrgbTextureMask = inputs.srgb;
    const bool specialized = outputs.packed || outputs.words || inputs.packed || inputs.words || hasRenderArchiveOpts;
    uint32_t fsCompileSamples = 1u;
    if (!synthesizedEmptyDepthFs) {
        const BOOL fsHasAirSource = fnHasAirSource(fsFn);
        const uint32_t pipelineSamples = (uint32_t)nm_v2_effective_sample_count(descriptor.rasterSampleCount, nm_v2_device_chip_id(self));
        const NmV2AirSpecOpts *fsSpecPtr = specialized ? &fsSpecOpts : nullptr;
        const BOOL needSampleClone = pipelineSamples > 1 || specialized;
        if (((fsResolvedLinked.count > 0 && fsMissingLinked == 0) || needSampleClone) && fsHasAirSource) {
            fsCompileSamples = pipelineSamples;
            NMV2Function *specializedFs = nm_v2_clone_function_for_compile(fsFn);
            if (!nm_v2_compile_air_function_ex(st, specializedFs, nil, descriptor.fragmentLinkedFunctions,
                                               NO, YES, nullptr, error, pipelineSamples, nullptr, fsPreloaded,
                                               0u, fsSpecPtr)) {
                nm_v2_diag_logf("newRenderPipelineState -> nil (fs linked/msaa compile failed fs=%s samp=%u err=%s)",
                                fsFn->_name.UTF8String ?: "", pipelineSamples,
                                (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
                return nil;
            }
            fsFn = specializedFs;
        } else if (fsHasAirSource) {
            if (!nm_v2_compile_air_function_ex(st, fsFn, nil, descriptor.fragmentLinkedFunctions,
                                               NO, YES, nullptr, error, 1u, nullptr, fsPreloaded)) {
                nm_v2_oslog_err("newRenderPSO -> nil (fs compile failed fs=%s err=%s)",
                                fsFn->_name.UTF8String ?: "",
                                (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
                nm_v2_diag_logf("newRenderPipelineState -> nil (fs compile failed fs=%s err=%s)",
                                fsFn->_name.UTF8String ?: "",
                                (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
                return nil;
            }
        }
    }
    // iceland 0014: VS and FS share one const file (Mesa max_const_pipeline = 512 vec4s), but each stage is
    // compiled alone and ir3 lets UBO push + preamble fill up to 512 vec4s in either. CoreAnimation's
    // one fragment shader alone reaches 508..512, so nm_air_link_vs_fs() returned -13 for every WindowServer
    // pipeline. Turnip trims with ir3_trim_constlen() and rebuilds the trimmed stage with key.safe_constlen
    // (tu_pipeline.cc / tu_shader.cc); do the same here, before the pipeline cache key is hashed.
    if (vsFn->_hasAirCompiled && (fsFn->_hasAirCompiled || synthesizedEmptyDepthFs)) {
        NmAirReflection noFsRefl{};
        noFsRefl.stage = NM_AIR_STAGE_FRAGMENT;
        const NmAirReflection *fsTrimRefl = fsFn->_hasAirCompiled ? &fsFn->_airCompiled.reflection : &noFsRefl;
        const uint32_t vsCl0 = vsFn->_airCompiled.reflection.constlen_vec4s;
        const uint32_t fsCl0 = fsTrimRefl->constlen_vec4s;
        const uint32_t trim = nm_air_link_trim_constlen(&vsFn->_airCompiled.reflection, fsTrimRefl);
        if ((trim & NM_AIR_TRIM_VS) != 0u && vsHasAirSource) {
            NMV2Function *safeVs = nm_v2_clone_function_for_compile(vsFn);
            if (!nm_v2_compile_air_function_ex(st, safeVs, nil, descriptor.vertexLinkedFunctions, NO, NO, nullptr,
                                               error, 1u, nullptr, vsPreloaded, NM_AIR_FLAG_SAFE_CONSTLEN, vsArchPtr)) {
                nm_v2_diag_logf("newRenderPipelineState -> nil (vs safe-constlen compile failed vs=%s err=%s)",
                                vsFn->_name.UTF8String ?: "",
                                (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
                return nil;
            }
            vsFn = safeVs;
        }
        if ((trim & NM_AIR_TRIM_FS) != 0u && !synthesizedEmptyDepthFs && fnHasAirSource(fsFn)) {
            NMV2Function *safeFs = nm_v2_clone_function_for_compile(fsFn);
            if (!nm_v2_compile_air_function_ex(st, safeFs, nil, descriptor.fragmentLinkedFunctions, NO, YES, nullptr,
                                               error, fsCompileSamples, nullptr, fsPreloaded,
                                               NM_AIR_FLAG_SAFE_CONSTLEN,
                                               specialized ? &fsSpecOpts : nullptr)) {
                nm_v2_diag_logf("newRenderPipelineState -> nil (fs safe-constlen compile failed fs=%s err=%s)",
                                fsFn->_name.UTF8String ?: "",
                                (error && *error) ? (*error).localizedDescription.UTF8String : "unknown");
                return nil;
            }
            fsFn = safeFs;
        }
        if (trim != 0u) {
            static std::atomic<uint32_t> sConstlenTrimLogs{0};
            if (sConstlenTrimLogs.fetch_add(1u, std::memory_order_relaxed) < 16u) {
                os_log(nm_v2_os_log(), "nmv2-constlen-trim vs=%{public}s %u->%u fs=%{public}s %u->%u trim=0x%x",
                       vsFn->_name.UTF8String ?: "", vsCl0, vsFn->_airCompiled.reflection.constlen_vec4s,
                       fsFn->_name.UTF8String ?: "", fsCl0,
                       fsFn->_hasAirCompiled ? fsFn->_airCompiled.reflection.constlen_vec4s : 0u, trim);
            }
        }
    }
#else
    (void)synthesizedEmptyDepthFs;
    if (vsResolvedLinked.count > 0) missingLinked += (uint32_t)vsResolvedLinked.count;
    if (fsResolvedLinked.count > 0) missingLinked += (uint32_t)fsResolvedLinked.count;
#endif
    // Contract 7 strict honesty: NEVER succeed without compiled A740 IR3 bytecode for BOTH stages.
    if (!vsFn->_ir3Bytecode || vsFn->_ir3Bytecode.length == 0 ||
        !fsFn->_ir3Bytecode || fsFn->_ir3Bytecode.length == 0) {
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"render pipeline vertex or fragment function lacks compiled A740 IR3 bytecode");
        }
        return nil;
    }

    // Parse optional MTLVertexDescriptor before allocating shader BOs so errors fail cleanly.
    uint32_t bindingSlotMap[kNMV2MaxVertexBindings]{};
    uint32_t bindingStrides[kNMV2MaxVertexBindings]{};
    uint32_t bindingDynamicStrideMask = 0u;
    uint32_t bindingPerInstance[kNMV2MaxVertexBindings]{};
    uint64_t bindingBaseOffsets[kNMV2MaxVertexBindings]{};
    uint32_t bindingCount = 0;
    NmV2VertexAttrDesc parsedAttrs[kNMV2MaxVertexAttrs]{};
    uint32_t attrCount = 0;

    const BOOL vsIsPostTess = (vsFn->_hasAirCompiled && vsFn->_airCompiled.reflection.is_post_tess_vertex != 0);
    MTLVertexDescriptor *vdesc = vsIsPostTess ? nil : descriptor.vertexDescriptor;
    if (vdesc) {
        NMV2VertexSlotLayout slotLayouts[kNMV2MaxComputeBufferSlots]{};
        NMV2VertexAttrInput rawAttrs[kNMV2MaxVertexAttrs]{};
        uint32_t rawAttrCount = 0u;

        for (NSUInteger a = 0; a < 31; ++a) {
            MTLVertexAttributeDescriptor *ad = vdesc.attributes[a];
            if (!ad || ad.format == MTLVertexFormatInvalid) continue;
            // #203.6 / #206.1: resolve real IR3 VS input regid from reflection.inputs[] BEFORE
            // allocating VFD binding slots. When air-to-nir compiled the VS and attribute `a`
            // is absent from vr.inputs[] (dead/stripped by IR3), skip it completely instead of
            // falling back to a*4 (which collides with VERTEX_ID in r0.x).
            uint32_t attrDstRegid = (uint32_t)(a * 4u);
            BOOL attrIsFloat = NO;
#if NM_V2_HAS_AIR_COMPILER
            if (vsFn->_hasAirCompiled) {
                const NmAirReflection &vr = vsFn->_airCompiled.reflection;
                BOOL foundAttr = NO;
                for (uint32_t k = 0; k < vr.input_count && vr.inputs != nullptr; ++k) {
                    if (!vr.inputs[k].sysval && vr.inputs[k].location == (uint32_t)a) {
                        const uint32_t cmask = vr.inputs[k].compmask & 0xFu;
                        attrIsFloat = (vr.inputs[k].interp_mode != 0u);
                        attrDstRegid = (vr.inputs[k].regid & 0xFFu) | (cmask << 8u) |
                                       (attrIsFloat ? 0x1000u : 0u);
                        foundAttr = YES;
                        break;
                    }
                }
                if (!foundAttr) {
                    continue;
                }
            }
#endif
            if (rawAttrCount >= kNMV2MaxVertexAttrs) {
                if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"Layer 2 supports at most 32 active vertex attributes");
                return nil;
            }
            const uint32_t vfmt = nm_v2_map_vertex_format(ad.format);
            if (vfmt == NM_VTX_FMT_NONE) {
                if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unsupported MTLVertexFormat");
                return nil;
            }
            const NSUInteger bufIdx = ad.bufferIndex;
            if (bufIdx >= kNMV2MaxComputeBufferSlots) {
                if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"vertex attribute bufferIndex out of range");
                return nil;
            }
            if (!slotLayouts[bufIdx].valid) {
                MTLVertexBufferLayoutDescriptor *ld = vdesc.layouts[bufIdx];
                if (ld) {
                    // Support PerVertex, PerInstance (stepRate >= 1), and Constant (stride=0, stepRate==0).
                    if ((ld.stepFunction != MTLVertexStepFunctionPerVertex &&
                         ld.stepFunction != MTLVertexStepFunctionPerInstance &&
                         ld.stepFunction != MTLVertexStepFunctionConstant) ||
                        (ld.stepFunction == MTLVertexStepFunctionConstant && ld.stepRate != 0) ||
                        (ld.stepFunction == MTLVertexStepFunctionPerInstance &&
                         (ld.stepRate == 0 || ld.stepRate > UINT32_MAX))) {
                        if (error) {
                            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                   @"unsupported MTLVertexStepFunction or stepRate");
                        }
                        return nil;
                    }
                }
                // MTLBufferLayoutStrideDynamic: the stride comes from the encoder's attributeStride: at draw time.
                const BOOL dynamicStride = ld && ld.stepFunction != MTLVertexStepFunctionConstant &&
                                           ld.stride == kNMV2BufferLayoutStrideDynamic;
                slotLayouts[bufIdx].stride =
                    (ld && ld.stepFunction != MTLVertexStepFunctionConstant && !dynamicStride) ? (uint32_t)ld.stride : 0u;
                slotLayouts[bufIdx].dynamic_stride = dynamicStride ? true : false;
                slotLayouts[bufIdx].per_instance =
                    (ld && ld.stepFunction == MTLVertexStepFunctionPerInstance) ? (uint32_t)ld.stepRate : 0u;
                slotLayouts[bufIdx].valid = true;
                if (dynamicStride) {
                    static std::atomic<uint32_t> sDynStrideLogs{0};
                    if (sDynStrideLogs.fetch_add(1u, std::memory_order_relaxed) < 4u) {
                        nm_v2_diag_logf("render pipeline uses MTLBufferLayoutStrideDynamic (buffer index %lu)",
                                        (unsigned long)bufIdx);
                    }
                }
            }
            rawAttrs[rawAttrCount].buffer_slot = (uint32_t)bufIdx;
            rawAttrs[rawAttrCount].offset = (uint64_t)ad.offset;
            rawAttrs[rawAttrCount].vertex_format = vfmt;
            rawAttrs[rawAttrCount].dst_regid = attrDstRegid;
            rawAttrCount += 1u;
        }

        NMV2PackedVfdLayout packedVfd{};
        if (!nm_v2_pack_vfd_vertex_bindings(rawAttrs, rawAttrCount, slotLayouts,
                                            kNMV2MaxComputeBufferSlots, kNMV2MaxVertexBindings,
                                            &packedVfd)) {
            if (error) {
                *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"vertex attributes exceed 32 VFD vertex buffer bindings");
            }
            return nil;
        }
        bindingCount = packedVfd.binding_count;
        bindingDynamicStrideMask = packedVfd.binding_dynamic_stride_mask;
        for (uint32_t b = 0u; b < bindingCount; ++b) {
            bindingSlotMap[b] = packedVfd.binding_slot_map[b];
            bindingStrides[b] = packedVfd.binding_strides[b];
            bindingPerInstance[b] = packedVfd.binding_per_instance[b];
            bindingBaseOffsets[b] = packedVfd.binding_base_offsets[b];
        }
        attrCount = packedVfd.attr_count;
        for (uint32_t i = 0u; i < attrCount; ++i) {
            parsedAttrs[i].buffer_index = packedVfd.attr_binding[i];
            parsedAttrs[i].offset = packedVfd.attr_offset[i];
            parsedAttrs[i].vertex_format = packedVfd.attr_format[i];
            parsedAttrs[i].dst_regid = packedVfd.attr_dst_regid[i];
        }
    }

    // Phase 3 Layer 7 + #237.2: Extract Multi-MRT (0..8) formats, blend states, write masks, and FS output regids.
    NmV2RenderPipelineMrtExt mrtExt{};
    mrtExt.fs_depth_regid = fsFn->_fsDepthRegid;
    mrtExt.fs_smask_regid = fsFn->_fsSmaskOutRegid;
    for (int i = 0; i < 8; ++i) {
        mrtExt.mrts[i].ps_output_regid = 0xFCu;
        mrtExt.mrts[i].color_write_mask = 0xFu;
        mrtExt.mrts[i].src_rgb_factor = NM_BLEND_ONE;
        mrtExt.mrts[i].dst_rgb_factor = NM_BLEND_ZERO;
        mrtExt.mrts[i].rgb_blend_op = NM_BLEND_OP_ADD;
        mrtExt.mrts[i].src_alpha_factor = NM_BLEND_ONE;
        mrtExt.mrts[i].dst_alpha_factor = NM_BLEND_ZERO;
        mrtExt.mrts[i].alpha_blend_op = NM_BLEND_OP_ADD;
    }
    uint32_t mrtCount = 0u;
    for (NSUInteger i = 0; i < 8; ++i) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = descriptor.colorAttachments[i];
        if (!ca || ca.pixelFormat == MTLPixelFormatInvalid) continue;
        const uint16_t mapped = nm_v2_map_mtl_pixel_format((uint64_t)ca.pixelFormat);
        if (mapped == NM_FMT_NONE) {
            nm_v2_oslog_err("newRenderPSO -> nil (unsupported color[%lu] mtlFmt=%lu vs=%s fs=%s)",
                            (unsigned long)i, (unsigned long)ca.pixelFormat,
                            vsFn->_name.UTF8String ?: "", fsFn->_name.UTF8String ?: "");
            nm_v2_diag_logf("newRenderPipelineState -> nil (unsupported colorAttachments[%lu] mtlFmt=%lu vs=%s fs=%s)",
                            (unsigned long)i, (unsigned long)ca.pixelFormat,
                            vsFn->_name.UTF8String ?: "", fsFn->_name.UTF8String ?: "");
            if (error) {
                *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       [NSString stringWithFormat:@"unsupported colorAttachments[%lu] pixelFormat %lu",
                                                                  (unsigned long)i, (unsigned long)ca.pixelFormat]);
            }
            return nil;
        }
        NmV2RenderPipelineMrtState &ms = mrtExt.mrts[i];
        ms.pixel_format = mapped;
        ms.color_write_mask = synthesizedEmptyDepthFs ? 0u : (uint8_t)nm_v2_map_color_write_mask(ca.writeMask);
        ms.blend_enable = (!synthesizedEmptyDepthFs && ca.isBlendingEnabled) ? 1u : 0u;
        ms.src_rgb_factor = (uint8_t)nm_v2_map_blend_factor(ca.sourceRGBBlendFactor);
        ms.dst_rgb_factor = (uint8_t)nm_v2_map_blend_factor(ca.destinationRGBBlendFactor);
        ms.rgb_blend_op = (uint8_t)nm_v2_map_blend_op(ca.rgbBlendOperation);
        ms.src_alpha_factor = (uint8_t)nm_v2_map_blend_factor(ca.sourceAlphaBlendFactor);
        ms.dst_alpha_factor = (uint8_t)nm_v2_map_blend_factor(ca.destinationAlphaBlendFactor);
        ms.alpha_blend_op = (uint8_t)nm_v2_map_blend_op(ca.alphaBlendOperation);
        uint32_t regid = fsFn->_fsMrtRegid[i];
        if (i == 0 && regid == 0xFCu && fsFn->_psOutputRegid != 0xFCu) {
            regid = fsFn->_psOutputRegid;
        }
        ms.ps_output_regid = (regid != 0xFCu) ? (uint8_t)(regid & 0xFFu) : 0xFCu;
        const BOOL isHalf = ((fsFn->_fsMrtHalfMask & (1u << i)) != 0u) ||
                            (regid != 0xFCu && (regid & 0x100u) != 0u) ||
                            (i == 0 && (fsFn->_shaderFlags & (1u << 2)) != 0u);
        ms.ps_output_half = isHalf ? 1u : 0u;
        mrtCount = (uint32_t)(i + 1u);
    }
    mrtExt.mrt_count = mrtCount;
    if (mrtCount == 1u && (fsFn->_fsLinkFlags & NM_LINK_FLAG_DUAL_SRC_BLEND) != 0u &&
        fsFn->_fsMrtRegid[1] != 0xFCu) {
        const uint32_t reg1 = fsFn->_fsMrtRegid[1];
        mrtExt.mrts[1].ps_output_regid = (uint8_t)(reg1 & 0xFFu);
        mrtExt.mrts[1].ps_output_half =
            (((fsFn->_fsMrtHalfMask & (1u << 1)) != 0u) || ((reg1 & 0x100u) != 0u)) ? 1u : 0u;
    }

    // #237.2: NEVER fabricate a phantom BGRA8 MRT0 when mrtCount == 0 (depth-only pipeline)!
    const uint16_t mrt0Fmt = (mrtCount > 0u) ? mrtExt.mrts[0].pixel_format : NM_FMT_NONE;
    const uint32_t colorWriteMask = (mrtCount > 0u) ? mrtExt.mrts[0].color_write_mask : 0u;
    const uint32_t blendEnable = (mrtCount > 0u) ? mrtExt.mrts[0].blend_enable : 0u;
    const uint32_t srcRgb = mrtExt.mrts[0].src_rgb_factor;
    const uint32_t dstRgb = mrtExt.mrts[0].dst_rgb_factor;
    const uint32_t rgbOp = mrtExt.mrts[0].rgb_blend_op;
    const uint32_t srcAlpha = mrtExt.mrts[0].src_alpha_factor;
    const uint32_t dstAlpha = mrtExt.mrts[0].dst_alpha_factor;
    const uint32_t alphaOp = mrtExt.mrts[0].alpha_blend_op;

    // 10-dimensional PipelineCacheKey (Contract 7 rejects unresolved linked functions).
    uint8_t combinedShaderHash[32]{};
    {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        CC_SHA256_Update(&ctx, vsFn->_bitCodeHash, 32);
        CC_SHA256_Update(&ctx, fsFn->_bitCodeHash, 32);
        CC_SHA256_Final(combinedShaderHash, &ctx);
    }
    uint8_t combinedFcHash[32]{};
    {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        CC_SHA256_Update(&ctx, vsFn->_fcHash, 32);
        CC_SHA256_Update(&ctx, fsFn->_fcHash, 32);
        CC_SHA256_Final(combinedFcHash, &ctx);
    }
    uint8_t layoutHash[32]{};
    {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        CC_SHA256_Update(&ctx, &bindingCount, sizeof(bindingCount));
        CC_SHA256_Update(&ctx, bindingSlotMap, sizeof(bindingSlotMap));
        CC_SHA256_Update(&ctx, bindingStrides, sizeof(bindingStrides));
        CC_SHA256_Update(&ctx, bindingPerInstance, sizeof(bindingPerInstance));
        CC_SHA256_Update(&ctx, &attrCount, sizeof(attrCount));
        CC_SHA256_Update(&ctx, parsedAttrs, sizeof(parsedAttrs));
        // Only hashed when set, so the layout hash (and every cached pipeline key) of static layouts is unchanged.
        if (bindingDynamicStrideMask != 0u) {
            CC_SHA256_Update(&ctx, &bindingDynamicStrideMask, sizeof(bindingDynamicStrideMask));
        }
        CC_SHA256_Final(layoutHash, &ctx);
    }
    uint8_t specHash[32]{};
    {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        const uint32_t topo = (uint32_t)descriptor.inputPrimitiveTopology;
        const uint32_t rastBits =
            (descriptor.isAlphaToCoverageEnabled ? (1u << 0) : 0u) |
            (descriptor.isAlphaToOneEnabled ? (1u << 1) : 0u) |
            (!descriptor.isRasterizationEnabled ? (1u << 2) : 0u) |
            (vsFn->_pvtmemPerWave ? (1u << 3) : 0u) |
            (fsFn->_pvtmemPerWave ? (1u << 4) : 0u) |
            (vsFn->_vsWritesPsize ? (1u << 5) : 0u);
        const uint32_t extraWords[6] = {
            topo, rastBits, vsFn->_pvtmemSizeBytes, fsFn->_pvtmemSizeBytes,
            vsFn->_vsDriverParamOffsetVec4, vsFn->_vsDriverParamDwords,
        };
        CC_SHA256_Update(&ctx, extraWords, sizeof(extraWords));
        CC_SHA256_Update(&ctx, &mrtExt, sizeof(mrtExt));
        CC_SHA256_Update(&ctx, &inputs, sizeof(inputs));
        for (unsigned i = 0; i < 8; ++i) {
            const NSUInteger fmt = descriptor.colorAttachments[i].pixelFormat;
            CC_SHA256_Update(&ctx, &fmt, sizeof(fmt));
        }
        // Stage B Run #9: include non-bytecode shader state (inline samplers, FS hardware prefetch,
        // immediate constant pools, VPC linkage/sysvals, and binding reflection masks) so two PSOs
        // with identical IR3 bytecode bytes but distinct prefetch/sampler/constant metadata NEVER collide!
        const uint32_t vsIsCnt = std::min(vsFn->_inlineSamplerCount, kNMV2MaxInlineSamplers);
        const uint32_t fsIsCnt = std::min(fsFn->_inlineSamplerCount, kNMV2MaxInlineSamplers);
        CC_SHA256_Update(&ctx, &vsIsCnt, (CC_LONG)sizeof(vsIsCnt));
        if (vsIsCnt > 0u) {
            CC_SHA256_Update(&ctx, vsFn->_inlineSamplers, (CC_LONG)(vsIsCnt * sizeof(NMV2InlineSamplerSlot)));
        }
        CC_SHA256_Update(&ctx, &fsIsCnt, (CC_LONG)sizeof(fsIsCnt));
        if (fsIsCnt > 0u) {
            CC_SHA256_Update(&ctx, fsFn->_inlineSamplers, (CC_LONG)(fsIsCnt * sizeof(NMV2InlineSamplerSlot)));
        }
        CC_SHA256_Update(&ctx, &fsFn->_fsPrefetch, (CC_LONG)sizeof(fsFn->_fsPrefetch));
        const uint32_t linkMetaWords[35] = {
            vsFn->_vpcStride, vsFn->_posLoc, vsFn->_psizeLoc, vsFn->_numNonposVar,
            vsFn->_vsOutCount, vsFn->_vfdVertexRegid, vsFn->_vfdInstanceRegid,
            vsFn->_immConstOffsetVec4, vsFn->_uboSlotMask, vsFn->_rwBufSlotMask,
            (vsFn->_usesArgbufSlots ? 1u : 0u) | (vsFn->_usesBufferVaTable ? 2u : 0u),
            vsFn->_hasBindingReflection ? 1u : 0u,
            (uint32_t)vsFn->_constsUboIdx, vsFn->_constantDataOffset, vsFn->_constantDataSize,
            fsFn->_fsLinkFlags, fsFn->_fsFragcoordCompmask, fsFn->_fsFaceRegid,
            fsFn->_fsSampleIdRegid, fsFn->_fsSampleMaskInRegid, fsFn->_fsCoordXyRegid,
            fsFn->_fsCoordZwRegid, fsFn->_fsDepthRegid, fsFn->_fsSmaskOutRegid,
            fsFn->_fsStencilrefRegid, fsFn->_immConstOffsetVec4, fsFn->_fbFetchMask,
            fsFn->_uboSlotMask, fsFn->_rwBufSlotMask,
            (fsFn->_usesArgbufSlots ? 1u : 0u) | (fsFn->_usesBufferVaTable ? 2u : 0u),
            fsFn->_hasBindingReflection ? 1u : 0u,
            (uint32_t)fsFn->_constsUboIdx, fsFn->_constantDataOffset, fsFn->_constantDataSize,
            fsFn->_fsOutputConstMask,
        };
        CC_SHA256_Update(&ctx, linkMetaWords, (CC_LONG)sizeof(linkMetaWords));
        const uint64_t gfxRwTexMasks[4] = {
            vsFn->_rwTexSlotMaskLo, vsFn->_rwTexSlotMaskHi,
            fsFn->_rwTexSlotMaskLo, fsFn->_rwTexSlotMaskHi,
        };
        CC_SHA256_Update(&ctx, gfxRwTexMasks, (CC_LONG)sizeof(gfxRwTexMasks));
        CC_SHA256_Update(&ctx, vsFn->_vsOutReg, (CC_LONG)sizeof(vsFn->_vsOutReg));
        CC_SHA256_Update(&ctx, vsFn->_vsVpcDst, (CC_LONG)sizeof(vsFn->_vsVpcDst));
        CC_SHA256_Update(&ctx, fsFn->_fsIjRegid, (CC_LONG)sizeof(fsFn->_fsIjRegid));
#if NM_V2_HAS_AIR_COMPILER
        if (vsFn->_hasAirCompiled) {
            const uint32_t voCnt = vsFn->_airCompiled.reflection.output_count;
            CC_SHA256_Update(&ctx, &voCnt, (CC_LONG)sizeof(voCnt));
            if (voCnt > 0u && vsFn->_airCompiled.reflection.outputs) {
                CC_SHA256_Update(&ctx, vsFn->_airCompiled.reflection.outputs,
                                 (CC_LONG)(voCnt * sizeof(NmAirIoSlot)));
            }
        }
        if (fsFn->_hasAirCompiled) {
            const uint32_t fiCnt = fsFn->_airCompiled.reflection.input_count;
            CC_SHA256_Update(&ctx, &fiCnt, (CC_LONG)sizeof(fiCnt));
            if (fiCnt > 0u && fsFn->_airCompiled.reflection.inputs) {
                CC_SHA256_Update(&ctx, fsFn->_airCompiled.reflection.inputs,
                                 (CC_LONG)(fiCnt * sizeof(NmAirIoSlot)));
            }
        }
#endif
        const uint32_t vsImmLen = (uint32_t)vsFn->_immWordsData.length;
        const uint32_t fsImmLen = (uint32_t)fsFn->_immWordsData.length;
        CC_SHA256_Update(&ctx, &vsImmLen, (CC_LONG)sizeof(vsImmLen));
        if (vsImmLen > 0u && vsFn->_immWordsData.bytes) {
            CC_SHA256_Update(&ctx, vsFn->_immWordsData.bytes, (CC_LONG)vsImmLen);
        }
        CC_SHA256_Update(&ctx, &fsImmLen, (CC_LONG)sizeof(fsImmLen));
        if (fsImmLen > 0u && fsFn->_immWordsData.bytes) {
            CC_SHA256_Update(&ctx, fsFn->_immWordsData.bytes, (CC_LONG)fsImmLen);
        }
        CC_SHA256_Final(specHash, &ctx);
    }
    uint16_t attFmts[10]{};
    for (int i = 0; i < 8; ++i) attFmts[i] = mrtExt.mrts[i].pixel_format;
    attFmts[8] = nm_v2_map_mtl_pixel_format((uint64_t)descriptor.depthAttachmentPixelFormat);
    attFmts[9] = nm_v2_map_mtl_pixel_format((uint64_t)descriptor.stencilAttachmentPixelFormat);
    const uint32_t reqSampleCount = descriptor.rasterSampleCount ? (uint32_t)descriptor.rasterSampleCount : 1u;
    // iceland NMF2 (NM_A840_MSAA8): 8 requires gen8 + switch and every present attachment
    // format at <=64bpp (Mesa tu_formats.cc:654-657).
    BOOL sampleCountOk = (reqSampleCount == 1u || reqSampleCount == 2u || reqSampleCount == 4u);
    if (reqSampleCount == 8u && nm_v2_a840_msaa8_enabled(nm_v2_device_chip_id(self))) {
        sampleCountOk = YES;
        for (int i = 0; i < 10; ++i) {
            if (attFmts[i] == NM_FMT_NONE) continue;
            const uint32_t fbpp = nm_v2_bytes_per_pixel(attFmts[i]);
            if (fbpp == 0u || fbpp > 8u) sampleCountOk = NO;
        }
    }
    if (!sampleCountOk) {
        nm_v2_diag_logf("newRenderPipelineState -> nil (unsupported sampleCount=%u vs=%s fs=%s)",
                        reqSampleCount, vsFn->_name.UTF8String ?: "", fsFn->_name.UTF8String ?: "");
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"MSAA rasterSampleCount only supports 1, 2, or 4 on Adreno 740");
        }
        return nil;
    }
    const uint32_t sampleCount = (uint32_t)nm_v2_effective_sample_count(reqSampleCount, nm_v2_device_chip_id(self));
    BOOL logicOpEnabled = NO;
    uint32_t logicOpCode = kNmLogicOpCopy; // Default COPY if logicOperation getter is unavailable
    {
        SEL enSel = sel_registerName("isLogicOperationEnabled");
        SEL opSel = sel_registerName("logicOperation");
        if ([descriptor respondsToSelector:enSel] && ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, enSel)) {
            logicOpEnabled = YES;
            if ([descriptor respondsToSelector:opSel]) {
                const NSUInteger rawOp = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, opSel);
                logicOpCode = nm_logic_op_of_metal((uint64_t)rawOp);
            }
        }
    }
    BOOL openGLModeEnabled = NO;
    {
        SEL glModeSel = sel_registerName("openGLModeEnabled");
        if ([descriptor respondsToSelector:glModeSel]) {
            openGLModeEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(descriptor, glModeSel);
        }
    }
    uint8_t cacheDigest[16]{};
    const uint64_t featureBits =
        (uint64_t)(st->_devInfo.chip_id ? st->_devInfo.chip_id : NM_ADRENO740_CHIP_ID) |
        (1ULL << 32) | (fsFn->_usesDescSet1 ? (1ULL << 33) : 0ULL) |
        (logicOpEnabled ? ((1ULL << 34) | ((uint64_t)(logicOpCode & 0xFu) << 35)) : 0ULL) |
        (openGLModeEnabled ? (1ULL << 39) : 0ULL);
    const uint32_t linkedHashCount = (uint32_t)(linkedHashes.size() / 32u);
    const int32_t krc = nm_v2_pipeline_cache_key_digest_ex(
        nm_v2_compiler_rev_str(), 2u, combinedShaderHash, combinedFcHash,
        attFmts, 10u, sampleCount,
        linkedHashCount ? linkedHashes.data() : nullptr, linkedHashCount,
        layoutHash, specHash, featureBits, missingLinked, cacheDigest);
    if (krc != NM_V2_OK) {
        if (error) {
            *error = nm_make_error(krc, @"render pipeline cache key rejected (missing linked functions or invalid key)");
        }
        return nil;
    }
    static const char kHexDigits[] = "0123456789abcdef";
    char keyBuf[35];
    keyBuf[0] = 'g'; keyBuf[1] = 'r'; keyBuf[2] = ':';
    for (size_t i = 0; i < 16u; ++i) {
        keyBuf[3u + i * 2u] = kHexDigits[(cacheDigest[i] >> 4u) & 0xFu];
        keyBuf[4u + i * 2u] = kHexDigits[cacheDigest[i] & 0xFu];
    }
    id cacheKey = earlyKey ?: (id)[[NSString alloc] initWithBytes:keyBuf length:sizeof(keyBuf) encoding:NSASCIIStringEncoding];
    NMV2_LOCK(st) {
        id cached = st->_pipelineCache[cacheKey];
        if ([cached isKindOfClass:[NMV2RenderPipelineState class]]) {
            return (id<MTLRenderPipelineState>)cached;
        }
    }

    const uint64_t vsBytes = (uint64_t)vsFn->_ir3Bytecode.length;
    const uint64_t vsImmBytes = (uint64_t)vsFn->_immWordsData.length;
    NMV2ShaderBinarySlab *vsShaderSlab = nil;
    NmV2ResourceInfo vsInfo{};
    uint64_t vsImmOffset = 0ULL;
    int32_t vsAllocRc = NM_V2_OK;
    if (![st _allocShaderBinaryBytes:vsBytes
                               bytes:vsFn->_ir3Bytecode.bytes
                            immBytes:vsImmBytes
                              immSrc:vsFn->_immWordsData.bytes
                             outSlab:&vsShaderSlab
                             outInfo:&vsInfo
                        outImmOffset:&vsImmOffset
                               outRc:&vsAllocRc]) {
        char devErr[256]{};
        nm_v2_fetch_dev_err(st->_dev, devErr, sizeof(devErr));
        nm_v2_oslog_err("newRenderPSO: failed to allocate vertex shader BO (rc=%d bytes=%llu err=%s)",
                        vsAllocRc, (unsigned long long)vsBytes, devErr);
        if (error) {
            *error = nm_make_error(NM_V2_ERR_BACKEND,
                                   [NSString stringWithFormat:@"failed to allocate vertex shader BO (rc=%d %s)",
                                                              vsAllocRc, devErr]);
        }
        return nil;
    }

    const uint64_t fsBytes = (uint64_t)fsFn->_ir3Bytecode.length;
    const uint64_t fsImmBytes = (uint64_t)fsFn->_immWordsData.length;
    NMV2ShaderBinarySlab *fsShaderSlab = nil;
    NmV2ResourceInfo fsInfo{};
    uint64_t fsImmOffset = 0ULL;
    int32_t fsAllocRc = NM_V2_OK;
    if (![st _allocShaderBinaryBytes:fsBytes
                               bytes:fsFn->_ir3Bytecode.bytes
                            immBytes:fsImmBytes
                              immSrc:fsFn->_immWordsData.bytes
                             outSlab:&fsShaderSlab
                             outInfo:&fsInfo
                        outImmOffset:&fsImmOffset
                               outRc:&fsAllocRc]) {
        char devErr[256]{};
        nm_v2_fetch_dev_err(st->_dev, devErr, sizeof(devErr));
        nm_v2_oslog_err("newRenderPSO: failed to allocate fragment shader BO (rc=%d bytes=%llu err=%s)",
                        fsAllocRc, (unsigned long long)fsBytes, devErr);
        nm_v2_resource_destroy(st->_dev, vsInfo.token_id, vsInfo.token_generation,
                               vsInfo.token_kind, vsInfo.token_flags);
        if (error) {
            *error = nm_make_error(NM_V2_ERR_BACKEND,
                                   [NSString stringWithFormat:@"failed to allocate fragment shader BO (rc=%d %s)",
                                                              fsAllocRc, devErr]);
        }
        return nil;
    }

    NmV2RenderPipelineDesc tpl{};
    tpl.vs_token_id = vsInfo.token_id;
    tpl.vs_token_generation = vsInfo.token_generation;
    tpl.vs_token_kind = vsInfo.token_kind;
    tpl.vs_token_flags = vsInfo.token_flags;
    tpl.vs_constlen_vec4s = vsFn->_constlenVec4s;
    tpl.vs_instrlen = vsFn->_instrlenBlocks ? vsFn->_instrlenBlocks : (uint32_t)((vsBytes + 127u) / 128u);
    tpl.vs_full_regs = vsFn->_fullRegs;
    tpl.vs_half_regs = vsFn->_halfRegs;
    tpl.vs_branchstack = vsFn->_branchstack;
    tpl.vs_flags = vsFn->_shaderFlags;

    tpl.fs_token_id = fsInfo.token_id;
    tpl.fs_token_generation = fsInfo.token_generation;
    tpl.fs_token_kind = fsInfo.token_kind;
    tpl.fs_token_flags = fsInfo.token_flags;
    tpl.fs_constlen_vec4s = fsFn->_constlenVec4s;
    tpl.fs_instrlen = fsFn->_instrlenBlocks ? fsFn->_instrlenBlocks : (uint32_t)((fsBytes + 127u) / 128u);
    tpl.fs_full_regs = fsFn->_fullRegs;
    tpl.fs_half_regs = fsFn->_halfRegs;
    tpl.fs_branchstack = fsFn->_branchstack;
    tpl.fs_flags = fsFn->_shaderFlags | ((fsFn->_fbFetchMask & 0xFFu) << 8u);

    BOOL linkedFromAir = NO;
    NmV2RenderPipelineLinkageExt linkExt{};
    linkExt.layer_loc = 255u;
    linkExt.viewport_loc = 255u;
    linkExt.primid_loc = 255u;
    linkExt.viewid_loc = 255u;
    linkExt.fs_face_regid = 0xFCu;
    linkExt.fs_sample_id_regid = 0xFCu;
    linkExt.fs_sample_mask_in_regid = 0xFCu;
    linkExt.fs_coord_xy_regid = 0xFCu;
    linkExt.fs_coord_zw_regid = 0xFCu;
    linkExt.fs_stencilref_regid = 0xFCu;
    for (int i = 0; i < 7; ++i) linkExt.fs_ij_regid[i] = 0xFCu;

    NmV2RenderPipelineExt2 ext2{};
    ext2.clip_dist_03_loc = 255u;
    ext2.clip_dist_47_loc = 255u;
    ext2.vs_driver_param_offset_vec4 = vsFn->_vsDriverParamOffsetVec4;
    ext2.vs_driver_param_dwords = vsFn->_vsDriverParamDwords;
    if (vsFn->_vsWritesPsize) ext2.ext2_flags |= NM_V2_RP_EXT2_HAS_PSIZE;
    if (descriptor.isAlphaToCoverageEnabled) ext2.ext2_flags |= NM_V2_RP_EXT2_ALPHA_TO_COVERAGE;
    if (descriptor.isAlphaToOneEnabled) ext2.ext2_flags |= NM_V2_RP_EXT2_ALPHA_TO_ONE;
    if (!descriptor.isRasterizationEnabled) ext2.ext2_flags |= NM_V2_RP_EXT2_RASTER_DISCARD;
    ext2.reserved0 = fsFn->_fsOutputConstMask;

    // A-P0.2 / B2-P0.3: Ensure VS & FS device-level PVT_MEM scratch BOs when shaders spill.
    NMV2TransientBO *vsPvtBO = nil;
    NMV2TransientBO *fsPvtBO = nil;
    if (vsFn->_pvtmemSizeBytes > 0u) {
        uint32_t perItem = 0u, perSp = 0u;
        uint64_t totalBo = 0ULL;
        if (!nm_v2_compute_a740_pvtmem_layout(vsFn->_pvtmemSizeBytes, vsFn->_pvtmemPerWave, &perItem, &perSp, &totalBo) ||
            !(vsPvtBO = [st _ensurePvtMemBOForTotalBytes:totalBo perItem:perItem perWave:vsFn->_pvtmemPerWave])) {
            nm_v2_resource_destroy(st->_dev, vsInfo.token_id, vsInfo.token_generation, vsInfo.token_kind, vsInfo.token_flags);
            nm_v2_resource_destroy(st->_dev, fsInfo.token_id, fsInfo.token_generation, fsInfo.token_kind, fsInfo.token_flags);
            if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate VS PVT_MEM scratch BO");
            return nil;
        }
        ext2.vs_pvtmem_va = vsPvtBO->_res.gpu_va;
        ext2.vs_pvtmem_size_per_item = perItem;
        ext2.vs_pvtmem_total_size = perSp;
        if (vsFn->_pvtmemPerWave) ext2.ext2_flags |= NM_V2_RP_EXT2_VS_PVT_PER_WAVE;
    }
    if (fsFn->_pvtmemSizeBytes > 0u) {
        uint32_t perItem = 0u, perSp = 0u;
        uint64_t totalBo = 0ULL;
        if (!nm_v2_compute_a740_pvtmem_layout(fsFn->_pvtmemSizeBytes, fsFn->_pvtmemPerWave, &perItem, &perSp, &totalBo) ||
            !(fsPvtBO = [st _ensurePvtMemBOForTotalBytes:totalBo perItem:perItem perWave:fsFn->_pvtmemPerWave])) {
            nm_v2_resource_destroy(st->_dev, vsInfo.token_id, vsInfo.token_generation, vsInfo.token_kind, vsInfo.token_flags);
            nm_v2_resource_destroy(st->_dev, fsInfo.token_id, fsInfo.token_generation, fsInfo.token_kind, fsInfo.token_flags);
            if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate FS PVT_MEM scratch BO");
            return nil;
        }
        ext2.fs_pvtmem_va = fsPvtBO->_res.gpu_va;
        ext2.fs_pvtmem_size_per_item = perItem;
        ext2.fs_pvtmem_total_size = perSp;
        if (fsFn->_pvtmemPerWave) ext2.ext2_flags |= NM_V2_RP_EXT2_FS_PVT_PER_WAVE;
    }

#if NM_V2_HAS_AIR_COMPILER
    if (vsFn->_hasAirCompiled && (fsFn->_hasAirCompiled || synthesizedEmptyDepthFs)) {
        NmAirReflection emptyFsRefl{};
        emptyFsRefl.stage = NM_AIR_STAGE_FRAGMENT;
        emptyFsRefl.fs_face_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_sample_id_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_sample_mask_in_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_coord_xy_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_coord_zw_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_depth_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_smask_out_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_stencilref_regid = NM_AIR_INVALID_REGID;
        emptyFsRefl.fs_primid_loc = 255u;
        emptyFsRefl.fs_viewid_loc = 255u;
        for (int i = 0; i < 8; ++i) emptyFsRefl.fs_mrt_regid[i] = NM_AIR_INVALID_REGID;
        for (int i = 0; i < 7; ++i) emptyFsRefl.fs_ij_regid[i] = NM_AIR_INVALID_REGID;
        const NmAirReflection *fsReflPtr =
            fsFn->_hasAirCompiled ? &fsFn->_airCompiled.reflection : &emptyFsRefl;
        NmAirVsFsLinkage link{};
        const NmAirStatus linkSt = nm_air_link_vs_fs(&vsFn->_airCompiled.reflection, fsReflPtr, &link);
        if (linkSt != NM_AIR_OK) {
            // D1-P0.1: NEVER silently fall back to broken legacy 4-slot linkage when AIR VS-FS link fails!
            // 0014: name the const file sizes too; -13 here is the shared VS+FS const budget, not a varying.
            const uint32_t vsCl = vsFn->_airCompiled.reflection.constlen_vec4s;
            const uint32_t fsCl = fsReflPtr->constlen_vec4s;
            nm_v2_diag_logf("nm_air_link_vs_fs FAILED status=%d vs=%s fs=%s vs_cl=%u fs_cl=%u",
                            (int)linkSt, vsFn->_name.UTF8String ?: "", fsFn->_name.UTF8String ?: "", vsCl, fsCl);
            nm_v2_resource_destroy(st->_dev, vsInfo.token_id, vsInfo.token_generation, vsInfo.token_kind, vsInfo.token_flags);
            nm_v2_resource_destroy(st->_dev, fsInfo.token_id, fsInfo.token_generation, fsInfo.token_kind, fsInfo.token_flags);
            if (error) {
                *error = nm_make_error(
                    NM_V2_ERR_UNSUPPORTED,
                    [NSString stringWithFormat:@"VS/FS AIR linkage failed (status=%d, vs=%@, fs=%@, vs_cl=%u, fs_cl=%u)",
                                               (int)linkSt, vsFn->_name ?: @"", fsFn->_name ?: @"", vsCl, fsCl]);
            }
            return nil;
        }
        tpl.vpc_stride = link.stride_in_vpc ? link.stride_in_vpc : 4u;
        tpl.pos_loc = link.pos_loc;
        tpl.psize_loc = link.psize_loc;
        if (link.psize_loc != 255u) ext2.ext2_flags |= NM_V2_RP_EXT2_HAS_PSIZE;
        tpl.num_nonpos_var = link.num_nonpos_var;
        tpl.vs_out_count = link.vs_out_count ? link.vs_out_count : 1u;
        for (int i = 0; i < 4; ++i) {
            tpl.vs_out_reg[i] = link.vs_out_reg[i];
            tpl.vs_vpc_dst[i] = link.vs_vpc_dst[i];
        }
        // P0-1: Populate full 32-output VS->VPC->FS linkage + FS sysvals without truncation.
        linkExt.flags = fsFn->_fsLinkFlags | NM_LINK_FLAG_HAS_VARMASK;
        linkExt.sp_out_reg_count = link.sp_out_reg_count;
        linkExt.sp_vpc_dst_count = link.sp_vpc_dst_count;
        linkExt.layer_loc = link.layer_loc;
        linkExt.viewport_loc = link.viewport_loc;
        linkExt.primid_loc = link.primid_loc;
        linkExt.viewid_loc = link.viewid_loc;
        linkExt.fs_fragcoord_compmask = fsFn->_fsFragcoordCompmask;
        linkExt.fs_face_regid = fsFn->_fsFaceRegid;
        linkExt.fs_sample_id_regid = fsFn->_fsSampleIdRegid;
        linkExt.fs_sample_mask_in_regid = fsFn->_fsSampleMaskInRegid;
        linkExt.fs_coord_xy_regid = fsFn->_fsCoordXyRegid;
        linkExt.fs_coord_zw_regid = fsFn->_fsCoordZwRegid;
        linkExt.fs_stencilref_regid = fsFn->_fsStencilrefRegid;
        for (int i = 0; i < 7; ++i) linkExt.fs_ij_regid[i] = fsFn->_fsIjRegid[i];
        for (int i = 0; i < 16; ++i) linkExt.vs_out_reg[i] = link.vs_out_reg[i];
        for (int i = 0; i < 8; ++i) {
            linkExt.vs_vpc_dst[i] = link.vs_vpc_dst[i];
            linkExt.vpc_interp_mode[i] = link.vpc_interp_mode[i];
            linkExt.vpc_ps_repl_mode[i] = link.vpc_ps_repl_mode[i];
        }
        for (int i = 0; i < 4; ++i) linkExt.varmask[i] = link.varmask[i];
        ext2.clip_mask = link.clip_mask & 0xFFu;
        ext2.clip_dist_03_loc = link.clip_dist_03_loc;
        ext2.clip_dist_47_loc = link.clip_dist_47_loc;
        linkedFromAir = YES;
    }
#endif
    if (!linkedFromAir) {
        tpl.vpc_stride = vsFn->_vpcStride ? vsFn->_vpcStride : 4u;
        tpl.pos_loc = vsFn->_posLoc;
        // CRITICAL (#199.2): NEVER use ternary `?:` on regids or psize_loc — r0.x == 0 is valid!
        tpl.psize_loc = vsFn->_psizeLoc;
        tpl.num_nonpos_var = vsFn->_numNonposVar;
        tpl.vs_out_count = vsFn->_vsOutCount ? vsFn->_vsOutCount : 1u;
        for (int i = 0; i < 4; ++i) {
            tpl.vs_out_reg[i] = vsFn->_vsOutReg[i];
            tpl.vs_vpc_dst[i] = vsFn->_vsVpcDst[i];
        }
    }
    // CRITICAL (#199.2): copy regids directly; NMV2Function -init sets unused sentinel to 0xFC.
    tpl.vfd_vertex_regid = vsFn->_vfdVertexRegid;
    tpl.vfd_instance_regid = vsFn->_vfdInstanceRegid;
    tpl.ps_ij_persp_pixel_regid = fsFn->_psIjPerspPixelRegid;
    tpl.ps_output_regid = fsFn->_psOutputRegid;
    tpl.ps_sysval_regs = fsFn->_psSysvalRegs;
    tpl.cull_mode = NM_CULL_NONE;
    // Pass D1/D2 P1: Metal default front-facing winding is MTLWindingClockwise (1).
    tpl.front_facing_cw = 1u;
    tpl.sample_count = sampleCount;
    tpl.color_write_mask = colorWriteMask;
    tpl.mrt0_format = mrt0Fmt;
    tpl.blend_enable = blendEnable;
    tpl.src_rgb_factor = srcRgb;
    tpl.dst_rgb_factor = dstRgb;
    tpl.rgb_blend_op = rgbOp;
    tpl.src_alpha_factor = srcAlpha;
    tpl.dst_alpha_factor = dstAlpha;
    tpl.alpha_blend_op = alphaOp;

    NMV2RenderPipelineState *pso = [[NMV2RenderPipelineState alloc] init];
    pso->_xrDescriptor = [descriptor copy];
    pso->_xrInputs = inputs;
#if NM_V2_HAS_AIR_COMPILER
    pso->_xrOutputs = (uint32_t)(outputs.packed | outputs.words);
#endif
    pso->_device = (id<MTLDevice>)self;
    pso->_backendBox = st->_backendBox;
    pso->_vertexFunction = vsFn;
    pso->_fragmentFunction = fsFn;
    pso->_vertexLinkedFunctions = [vsResolvedLinked copy];
    pso->_fragmentLinkedFunctions = [fsResolvedLinked copy];
    pso->_vsRes = vsInfo;
    pso->_fsRes = fsInfo;
    pso->_vsShaderSlab = vsShaderSlab;
    pso->_fsShaderSlab = fsShaderSlab;
    pso->_vsPvtMemBO = vsPvtBO;
    pso->_fsPvtMemBO = fsPvtBO;
    pso->_descTemplate = tpl;
    pso->_mrtExt = mrtExt;
    // #237.2: ALWAYS pass mrtExt (including mrt_count == 0 for depth-only PSOs) so pm4-a740
    // explicitly zeroes all 8 MRTs and never leaks stale MRT0..7 state across PSO switches!
    pso->_hasMrtExt = YES;
    pso->_linkageExt = linkExt;
    pso->_hasLinkageExt = linkedFromAir;
    if (logicOpEnabled) {
        ext2.ext2_flags |= NM_V2_RP_EXT2_LOGIC_OP_ENABLE |
                           ((logicOpCode & 0xFu) << NM_V2_RP_EXT2_LOGIC_OP_SHIFT);
    }
    if (openGLModeEnabled) {
        ext2.ext2_flags |= NM_V2_RP_EXT2_DEPTH_CLIP_NEG1_TO_1;
    }
    pso->_openGLModeEnabled = openGLModeEnabled;
    pso->_ext2 = ext2;
    pso->_hasExt2 = YES;
    pso->_fsPrefetch = fsFn->_fsPrefetch;
    pso->_vsConstsUboIdx = vsFn->_constsUboIdx;
    pso->_vsConstantDataOffset = vsFn->_constantDataOffset;
    pso->_vsConstantDataSize = vsFn->_constantDataSize;
    pso->_fsConstsUboIdx = fsFn->_constsUboIdx;
    pso->_fsConstantDataOffset = fsFn->_constantDataOffset;
    pso->_fsConstantDataSize = fsFn->_constantDataSize;
    pso->_vsImmWords = vsFn->_immWordsData;
    pso->_vsImmConstOffsetVec4 = vsFn->_immConstOffsetVec4;
    pso->_vsImmWordsOffset = vsImmOffset;
    {
        const uint32_t rawVec4s = (uint32_t)((vsImmBytes + 15ULL) / 16ULL);
        const uint32_t alignedVec4s = (rawVec4s + 3u) & ~3u;
        const uint32_t effVsCl = std::min<uint32_t>(
            std::max<uint32_t>(8u, (tpl.vs_constlen_vec4s + 3u) & ~3u), 512u);
        pso->_vsImmWordsVec4s =
            (alignedVec4s > 0u &&
             (pso->_vsImmConstOffsetVec4 & 3u) == 0u &&
             pso->_vsImmConstOffsetVec4 + alignedVec4s <= effVsCl)
                ? alignedVec4s
                : 0u;
    }
    pso->_fsImmWords = fsFn->_immWordsData;
    pso->_fsImmConstOffsetVec4 = fsFn->_immConstOffsetVec4;
    pso->_fsImmWordsOffset = fsImmOffset;
    {
        const uint32_t rawVec4s = (uint32_t)((fsImmBytes + 15ULL) / 16ULL);
        const uint32_t alignedVec4s = (rawVec4s + 3u) & ~3u;
        const uint32_t effFsCl = std::min<uint32_t>(
            std::max<uint32_t>(4u, (tpl.fs_constlen_vec4s + 3u) & ~3u), 512u);
        pso->_fsImmWordsVec4s =
            (alignedVec4s > 0u &&
             (pso->_fsImmConstOffsetVec4 & 3u) == 0u &&
             pso->_fsImmConstOffsetVec4 + alignedVec4s <= effFsCl)
                ? alignedVec4s
                : 0u;
    }
    pso->_uboSlotMask = vsFn->_uboSlotMask | fsFn->_uboSlotMask;
    pso->_rwBufSlotMask = vsFn->_rwBufSlotMask | fsFn->_rwBufSlotMask;
    pso->_rwTexSlotMaskLo = vsFn->_rwTexSlotMaskLo | fsFn->_rwTexSlotMaskLo;
    pso->_rwTexSlotMaskHi = vsFn->_rwTexSlotMaskHi | fsFn->_rwTexSlotMaskHi;
    pso->_vsUsedBufSlotMask =
        (vsFn->_hasBindingReflection && !vsFn->_usesArgbufSlots && !vsFn->_usesBufferVaTable)
            ? vsFn->_usedBufSlotMask : 0xFFFFFFFFu;
    pso->_fsUsedBufSlotMask =
        (fsFn->_hasBindingReflection && !fsFn->_usesArgbufSlots && !fsFn->_usesBufferVaTable)
            ? fsFn->_usedBufSlotMask : 0xFFFFFFFFu;
    pso->_usedBufSlotMask = pso->_vsUsedBufSlotMask | pso->_fsUsedBufSlotMask;
    pso->_vsUboSlotMask = vsFn->_uboSlotMask;
    pso->_vsRwBufSlotMask = vsFn->_rwBufSlotMask;
    pso->_vsRwTexSlotMaskLo = vsFn->_rwTexSlotMaskLo;
    pso->_vsRwTexSlotMaskHi = vsFn->_rwTexSlotMaskHi;
    pso->_fsUboSlotMask = fsFn->_uboSlotMask;
    pso->_fsRwBufSlotMask = fsFn->_rwBufSlotMask;
    pso->_fsRwTexSlotMaskLo = fsFn->_rwTexSlotMaskLo;
    pso->_fsRwTexSlotMaskHi = fsFn->_rwTexSlotMaskHi;
    pso->_fsFbFetchMask = fsFn->_fbFetchMask;
    pso->_usesArgbufSlots = (vsFn->_usesArgbufSlots || fsFn->_usesArgbufSlots);
    pso->_vsUsesArgbufSlots = vsFn->_usesArgbufSlots;
    pso->_fsUsesArgbufSlots = fsFn->_usesArgbufSlots;
    pso->_vsUsesBufferVaTable = vsFn->_usesBufferVaTable;
    pso->_fsUsesBufferVaTable = fsFn->_usesBufferVaTable;
    pso->_isPostTessVertex = vsIsPostTess;
    if (vsIsPostTess) {
        const NmAirReflection &vr = vsFn->_airCompiled.reflection;
        pso->_tessPatchType = vr.tess_patch_type;
        pso->_tessControlPointCount = vr.tess_control_point_count;
        pso->_tessUsesCpTable = (vr.tess_uses_cp_table != 0);
        pso->_tessPartitionMode = descriptor.tessellationPartitionMode;
        pso->_tessCpIndexType = descriptor.tessellationControlPointIndexType;
        pso->_tessOutputWinding = descriptor.tessellationOutputWindingOrder;
        pso->_tessFactorScaleEnabled = descriptor.isTessellationFactorScaleEnabled;
        earlyKey = nil;
    }
    pso->_fsUsesDescSet1 = fsFn->_usesDescSet1;
    pso->_vsMaxBindlessSlot = vsFn->_maxReflectedBindlessSlot;
    pso->_fsMaxBindlessSlot = fsFn->_maxReflectedBindlessSlot;
    pso->_maxBindlessSlot = std::max(vsFn->_maxReflectedBindlessSlot, fsFn->_maxReflectedBindlessSlot);
    memcpy(pso->_vsReflectedSlotMask, vsFn->_reflectedSlotMask, sizeof(pso->_vsReflectedSlotMask));
    memcpy(pso->_fsReflectedSlotMask, fsFn->_reflectedSlotMask, sizeof(pso->_fsReflectedSlotMask));
    for (uint32_t w = 0u; w < 4u; ++w) {
        pso->_reflectedSlotMask[w] = vsFn->_reflectedSlotMask[w] | fsFn->_reflectedSlotMask[w];
    }
    pso->_vsHasReflectedSlotMask = vsFn->_hasReflectedSlotMask;
    pso->_fsHasReflectedSlotMask = fsFn->_hasReflectedSlotMask;
    pso->_hasReflectedSlotMask = (vsFn->_hasReflectedSlotMask && fsFn->_hasReflectedSlotMask);
    pso->_hasBindingReflection = (vsFn->_hasBindingReflection && fsFn->_hasBindingReflection);
    pso->_vsHasBindingReflection = vsFn->_hasBindingReflection;
    pso->_fsHasBindingReflection = fsFn->_hasBindingReflection;
    pso->_inlineSamplerCount = 0;
    pso->_vsInlineSamplerCount = 0;
    pso->_fsInlineSamplerCount = 0;
    for (uint32_t i = 0; i < vsFn->_inlineSamplerCount && pso->_vsInlineSamplerCount < kNMV2MaxInlineSamplers; ++i) {
        pso->_vsInlineSamplers[pso->_vsInlineSamplerCount++] = vsFn->_inlineSamplers[i];
        if (pso->_inlineSamplerCount < kNMV2MaxInlineSamplers) {
            pso->_inlineSamplers[pso->_inlineSamplerCount++] = vsFn->_inlineSamplers[i];
        }
    }
    for (uint32_t i = 0; i < fsFn->_inlineSamplerCount && pso->_fsInlineSamplerCount < kNMV2MaxInlineSamplers; ++i) {
        pso->_fsInlineSamplers[pso->_fsInlineSamplerCount++] = fsFn->_inlineSamplers[i];
        if (pso->_inlineSamplerCount < kNMV2MaxInlineSamplers) {
            pso->_inlineSamplers[pso->_inlineSamplerCount++] = fsFn->_inlineSamplers[i];
        }
    }
    // M5-1 (P0-4) + Guardrail #3: Precompute zero-bindless fast gates at PSO creation, but NEVER
    // enable them for WindowServer on A830 (must keep all 31 buffer slots bound).
    const BOOL allowZeroBindlessFast = !nm_v2_a830_compositor_uses_all_buffer_slots();
    pso->_vsZeroBindlessFast = (allowZeroBindlessFast && pso->_fsUsesDescSet1 &&
        pso->_vsHasBindingReflection && pso->_vsHasReflectedSlotMask &&
        !pso->_vsUsesArgbufSlots && !pso->_vsUsesBufferVaTable &&
        (pso->_vsReflectedSlotMask[0] | pso->_vsReflectedSlotMask[1] |
         pso->_vsReflectedSlotMask[2] | pso->_vsReflectedSlotMask[3]) == 0ULL &&
        pso->_vsInlineSamplerCount == 0u);
    pso->_fsZeroBindlessFast = (allowZeroBindlessFast && pso->_fsUsesDescSet1 &&
        pso->_fsHasBindingReflection && pso->_fsHasReflectedSlotMask &&
        !pso->_fsUsesArgbufSlots && !pso->_fsUsesBufferVaTable &&
        (pso->_fsReflectedSlotMask[0] | pso->_fsReflectedSlotMask[1] |
         pso->_fsReflectedSlotMask[2] | pso->_fsReflectedSlotMask[3]) == 0ULL &&
        pso->_fsInlineSamplerCount == 0u &&
        pso->_fsFbFetchMask == 0u);
    pso->_vertexBindingCount = bindingCount;
    pso->_vertexBindingDynamicStrideMask = bindingDynamicStrideMask;
    for (uint32_t i = 0; i < bindingCount; ++i) {
        pso->_vertexBindingSlotMap[i] = bindingSlotMap[i];
        pso->_vertexBindingStrides[i] = bindingStrides[i];
        pso->_vertexBindingPerInstance[i] = bindingPerInstance[i];
        pso->_vertexBindingBaseOffsets[i] = bindingBaseOffsets[i];
    }
    pso->_vertexAttrCount = attrCount;
    for (uint32_t i = 0; i < attrCount; ++i) {
        pso->_vertexAttrs[i] = parsedAttrs[i];
    }
    pso->_label = [descriptor.label copy];
    static std::atomic<uint64_t> sNextPsoUid{1ULL};
    pso->_psoUid = sNextPsoUid.fetch_add(1ULL, std::memory_order_relaxed);

    // nm04a Pillar 2: Pre-compile immutable A740 PSO state into a deduplicated `CP_SET_DRAW_STATE`
    // group 0 segment (kill switch: NM_DISABLE_SDS=1). Falls back cleanly to inline emit if skipped.
    const BOOL sDisableSds = nm_v2_cfg()->disable_sds ? YES : NO;
    if (!sDisableSds) {
        uint32_t sdsWords[512];
        uint32_t sdsWritten = 0u;
        if (nm_v2_compile_pso_draw_state(
                st->_dev, &pso->_descTemplate,
                pso->_hasMrtExt ? &pso->_mrtExt : nullptr,
                pso->_hasLinkageExt ? &pso->_linkageExt : nullptr,
                pso->_hasExt2 ? &pso->_ext2 : nullptr,
                sdsWords, (uint32_t)(sizeof(sdsWords) / sizeof(sdsWords[0])),
                &sdsWritten) == NM_V2_OK &&
            sdsWritten > 0u) {
            NMV2StateSegmentSlab *sdsSlab = nil;
            uint64_t sdsVa = 0ULL;
            if ([st _uploadPsoDrawStateWords:sdsWords count:sdsWritten outSlab:&sdsSlab outVa:&sdsVa] &&
                sdsSlab && sdsVa != 0ULL) {
                pso->_sdsSlab = sdsSlab;
                pso->_sdsVa = sdsVa;
                pso->_sdsDwords = sdsWritten;
                pso->_sdsEpoch = sdsSlab->_epoch;
            }
        }
#if NM_V2_HAS_AIR_COMPILER
        // M3-4: Pre-compile optional A830 position-only BinningVS SDS (kill switch: NM_A830_BINNING_VS=0).
        // Shares full VS UBO/VFD/PVT_MEM layout; bound only in HW VSC binning IB2.
        if (nm_v2_cfg()->binning_vs && nm_chip_is_gen8(st->_devInfo.chip_id) != 0 && pso->_sdsVa != 0ULL &&
            vsFn->_hasAirCompiled && vsFn->_airCompiled.reflection.binning_vs.valid &&
            vsFn->_airCompiled.binning_ir3_bytes != nullptr &&
            vsFn->_airCompiled.binning_ir3_byte_count > 0u &&
            vsFn->_airCompiled.reflection.binning_vs.pvtmem_size_bytes <= vsFn->_pvtmemSizeBytes) {
            const NmAirBinningVsInfo &binInfo = vsFn->_airCompiled.reflection.binning_vs;
            NmAirVsFsLinkage binLink{};
            if (nm_air_link_binning_vs(&vsFn->_airCompiled.reflection, &binLink) == NM_AIR_OK) {
                const uint64_t binBytes = (uint64_t)vsFn->_airCompiled.binning_ir3_byte_count;
                NMV2ShaderBinarySlab *binVsSlab = nil;
                NmV2ResourceInfo binVsInfo{};
                uint64_t binImmOffset = 0ULL;
                int32_t binAllocRc = NM_V2_OK;
                if ([st _allocShaderBinaryBytes:binBytes
                                          bytes:vsFn->_airCompiled.binning_ir3_bytes
                                       immBytes:vsImmBytes
                                         immSrc:vsFn->_immWordsData.bytes
                                        outSlab:&binVsSlab
                                        outInfo:&binVsInfo
                                   outImmOffset:&binImmOffset
                                          outRc:&binAllocRc]) {
                    NmV2RenderPipelineDesc binTpl = pso->_descTemplate;
                    binTpl.vs_token_id = binVsInfo.token_id;
                    binTpl.vs_token_generation = binVsInfo.token_generation;
                    binTpl.vs_token_kind = binVsInfo.token_kind;
                    binTpl.vs_token_flags = binVsInfo.token_flags;
                    binTpl.vs_constlen_vec4s = binInfo.constlen_vec4s ? binInfo.constlen_vec4s : pso->_descTemplate.vs_constlen_vec4s;
                    binTpl.vs_instrlen = binInfo.instrlen_blocks ? binInfo.instrlen_blocks : (uint32_t)((binBytes + 127u) / 128u);
                    binTpl.vs_full_regs = binInfo.full_reg_footprint;
                    binTpl.vs_half_regs = binInfo.half_reg_footprint;
                    binTpl.vs_branchstack = binInfo.branchstack;
                    uint32_t binShaderFlags = 0u;
                    if (binInfo.flags & NM_AIR_REFL_EARLY_PREAMBLE) binShaderFlags |= 1u << 0;
                    if (binInfo.flags & NM_AIR_REFL_DOUBLE_THREADSIZE) binShaderFlags |= 1u << 1;
                    binTpl.vs_flags = binShaderFlags;
                    binTpl.vfd_vertex_regid = binInfo.vs_vertex_id_regid;
                    binTpl.vfd_instance_regid = binInfo.vs_instance_id_regid;
                    binTpl.vpc_stride = binLink.stride_in_vpc ? binLink.stride_in_vpc : 4u;
                    binTpl.pos_loc = binLink.pos_loc;
                    binTpl.psize_loc = binLink.psize_loc;
                    binTpl.num_nonpos_var = binLink.num_nonpos_var;
                    binTpl.vs_out_count = binLink.vs_out_count ? binLink.vs_out_count : 1u;
                    for (int i = 0; i < 4; ++i) {
                        binTpl.vs_out_reg[i] = binLink.vs_out_reg[i];
                        binTpl.vs_vpc_dst[i] = binLink.vs_vpc_dst[i];
                    }
                    NmV2RenderPipelineLinkageExt binLinkExt = pso->_linkageExt;
                    binLinkExt.flags = NM_LINK_FLAG_HAS_VARMASK;
                    binLinkExt.sp_out_reg_count = binLink.sp_out_reg_count;
                    binLinkExt.sp_vpc_dst_count = binLink.sp_vpc_dst_count;
                    binLinkExt.layer_loc = binLink.layer_loc;
                    binLinkExt.viewport_loc = binLink.viewport_loc;
                    binLinkExt.primid_loc = binLink.primid_loc;
                    binLinkExt.viewid_loc = binLink.viewid_loc;
                    for (int i = 0; i < 16; ++i) binLinkExt.vs_out_reg[i] = binLink.vs_out_reg[i];
                    for (int i = 0; i < 8; ++i) {
                        binLinkExt.vs_vpc_dst[i] = binLink.vs_vpc_dst[i];
                        binLinkExt.vpc_interp_mode[i] = binLink.vpc_interp_mode[i];
                        binLinkExt.vpc_ps_repl_mode[i] = binLink.vpc_ps_repl_mode[i];
                    }
                    for (int i = 0; i < 4; ++i) binLinkExt.varmask[i] = binLink.varmask[i];
                    NmV2RenderPipelineExt2 binExt2 = pso->_ext2;
                    if (binLink.psize_loc != 255u) binExt2.ext2_flags |= NM_V2_RP_EXT2_HAS_PSIZE;
                    else binExt2.ext2_flags &= ~NM_V2_RP_EXT2_HAS_PSIZE;
                    binExt2.clip_mask = binLink.clip_mask & 0xFFu;
                    binExt2.clip_dist_03_loc = binLink.clip_dist_03_loc;
                    binExt2.clip_dist_47_loc = binLink.clip_dist_47_loc;

                    uint32_t binSdsWords[512];
                    uint32_t binSdsWritten = 0u;
                    NMV2StateSegmentSlab *binSdsSlab = nil;
                    uint64_t binSdsVa = 0ULL;
                    if (nm_v2_compile_pso_draw_state(
                            st->_dev, &binTpl,
                            pso->_hasMrtExt ? &pso->_mrtExt : nullptr,
                            &binLinkExt,
                            pso->_hasExt2 ? &binExt2 : nullptr,
                            binSdsWords, (uint32_t)(sizeof(binSdsWords) / sizeof(binSdsWords[0])),
                            &binSdsWritten) == NM_V2_OK &&
                        binSdsWritten > 0u &&
                        [st _uploadPsoDrawStateWords:binSdsWords count:binSdsWritten outSlab:&binSdsSlab outVa:&binSdsVa] &&
                        binSdsSlab && binSdsVa != 0ULL) {
                        pso->_binVsRes = binVsInfo;
                        pso->_binVsShaderSlab = binVsSlab;
                        pso->_binSdsSlab = binSdsSlab;
                        pso->_binSdsVa = binSdsVa;
                        pso->_binSdsDwords = binSdsWritten;
                        pso->_binSdsEpoch = binSdsSlab->_epoch;
                        const uint32_t binSbCnt =
                            (binInfo.vs_vertex_id_regid < 0xFCu ? 1u : 0u) +
                            (binInfo.vs_instance_id_regid < 0xFCu ? 1u : 0u);
                        pso->_binSidebandEncoded = 0x80u | (binSbCnt & 0xFu);
                    } else if (binVsInfo.token_id != 0) {
                        nm_v2_resource_destroy(st->_dev, binVsInfo.token_id, binVsInfo.token_generation,
                                               binVsInfo.token_kind, binVsInfo.token_flags);
                    }
                }
            }
        }
#endif
    }
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropPipelines = nil;
    NMV2_LOCK(st) {
        if (st->_pipelineCache.count >= nm_v2_pipeline_cache_max_entries()) {
            dropPipelines = st->_pipelineCache;
            st->_pipelineCache = [[NSMutableDictionary alloc] init];
        }
        st->_pipelineCache[cacheKey] = pso;
    }
    dropPipelines = nil;
    return pso;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                           options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection
                                                             error:(NSError **)error {
    if (reflection) *reflection = nil;
    id<MTLRenderPipelineState> pso = [self _newRenderPipelineStateWithDescriptor:descriptor
                                                                         xrInputs:NMV2XRMasks{}
                                                                         options:options
                                                                  storeToArchive:nil
                                                                           error:error];
    if (pso && reflection) *reflection = ((NMV2RenderPipelineState *)pso).reflection;
    return pso;
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                           completionHandler:(MTLNewRenderPipelineStateCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLRenderPipelineState> pso = [self newRenderPipelineStateWithDescriptor:descriptor error:&err];
        if (completionHandler) completionHandler(pso, err);
    });
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                     options:(MTLPipelineOption)options
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        MTLRenderPipelineReflection *refl = nil;
        id<MTLRenderPipelineState> pso = [self newRenderPipelineStateWithDescriptor:descriptor
                                                                            options:options
                                                                         reflection:&refl
                                                                              error:&err];
        if (completionHandler) completionHandler(pso, refl, err);
    });
}

- (nullable id<MTLRenderPipelineState>)newRenderPipelineStateWithMeshDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor
                                                                        options:(MTLPipelineOption)options
                                                                     reflection:(MTLAutoreleasedRenderPipelineReflection * __nullable)reflection
                                                                          error:(__autoreleasing NSError **)error {
    (void)descriptor; (void)options;
    if (reflection) *reflection = nil;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"mesh render pipelines are not supported");
    return nil;
}

- (void)newRenderPipelineStateWithMeshDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor
                                         options:(MTLPipelineOption)options
                               completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)completionHandler {
    NSError *err = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"mesh render pipelines are not supported");
    if (completionHandler) completionHandler(nil, nil, err);
}

- (nullable id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function {
    (void)function;
    NM_V2_NOTE_UNSUPPORTED("device functionHandleWithFunction:");
    return nil;
}
- (MTLAccelerationStructureSizes)accelerationStructureSizesWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor {
    (void)descriptor;
    NM_V2_NOTE_UNSUPPORTED("accelerationStructureSizesWithDescriptor:");
    return MTLAccelerationStructureSizes{0, 0, 0};
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size {
    (void)size;
    NM_V2_NOTE_UNSUPPORTED("newAccelerationStructureWithSize:");
    return nil;
}
- (nullable id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor {
    (void)descriptor;
    NM_V2_NOTE_UNSUPPORTED("newAccelerationStructureWithDescriptor:");
    return nil;
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithSize:(NSUInteger)size {
    (void)size;
    NM_V2_NOTE_UNSUPPORTED("heapAccelerationStructureSizeAndAlignWithSize:");
    return MTLSizeAndAlign{0, 0};
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor {
    (void)descriptor;
    NM_V2_NOTE_UNSUPPORTED("heapAccelerationStructureSizeAndAlignWithDescriptor:");
    return MTLSizeAndAlign{0, 0};
}

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor {
    NMV2SamplerState *s = [[NMV2SamplerState alloc] init];
    s->_device = (id<MTLDevice>)self;
    NmA740SamplerDescParams sp{};
    sp.max_anisotropy = 1u;
    sp.lod_min_clamp = 0.0f;
    sp.lod_max_clamp = 1000.0f;
    if (descriptor) {
        // MTLSamplerMinMagFilter has Nearest = 0 and Linear = 1; 2 is the SPI cubic filter.
        if ((NSUInteger)descriptor.minFilter == 2u && (NSUInteger)descriptor.magFilter == 2u) {
            s->_isCubic = YES;
        } else if ((NSUInteger)descriptor.minFilter == 2u || (NSUInteger)descriptor.magFilter == 2u) {
            NM_V2_NOTE_UNSUPPORTED("cubic filtering approximated by nearest");
        }
        sp.min_filter = (descriptor.minFilter == MTLSamplerMinMagFilterLinear)
            ? NM_A740_FILTER_LINEAR : NM_A740_FILTER_NEAREST;
        sp.mag_filter = (descriptor.magFilter == MTLSamplerMinMagFilterLinear)
            ? NM_A740_FILTER_LINEAR : NM_A740_FILTER_NEAREST;
        switch (descriptor.mipFilter) {
            case MTLSamplerMipFilterNearest: sp.mip_filter = NM_A740_MIP_NEAREST; break;
            case MTLSamplerMipFilterLinear:  sp.mip_filter = NM_A740_MIP_LINEAR; break;
            default:                         sp.mip_filter = NM_A740_MIP_NONE; break;
        }
        sp.max_anisotropy = descriptor.maxAnisotropy ? (uint32_t)descriptor.maxAnisotropy : 1u;
        sp.addr_s = nm_v2_map_sampler_addr(descriptor.sAddressMode);
        sp.addr_t = nm_v2_map_sampler_addr(descriptor.tAddressMode);
        sp.addr_r = nm_v2_map_sampler_addr(descriptor.rAddressMode);
        if (descriptor.compareFunction != MTLCompareFunctionNever) {
            sp.compare_enable = 1u;
            sp.compare_func = nm_v2_map_compare_func(descriptor.compareFunction);
        }
        sp.unnormalized_coords = descriptor.normalizedCoordinates ? 0u : 1u;
        sp.border_color = nm_v2_map_sampler_border(descriptor.borderColor);
        // iceland NMF3 (NM_A840_BORDER): a custom RGBA border colour (read dynamically, so this
        // compiles against any SDK) takes a TPL1 table slot on gen8; the gen8 packer writes
        // BCOLOR = slot + 6 with the fast path off. Any failure keeps the builtin fast colour.
        if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(self))) {
            float rgba[4] = {0.0f, 0.0f, 0.0f, 0.0f};
            BOOL hasCustom = NO;
            if (nm_border_is_custom((uint64_t)descriptor.borderColor)) {
                const SEL s0 = sel_registerName("customBorderColorValue_0");
                const SEL s1 = sel_registerName("customBorderColorValue_1");
                const SEL s2 = sel_registerName("customBorderColorValue_2");
                const SEL s3 = sel_registerName("customBorderColorValue_3");
                if ([descriptor respondsToSelector:s0] && [descriptor respondsToSelector:s1] &&
                    [descriptor respondsToSelector:s2] && [descriptor respondsToSelector:s3]) {
                    NmBorderColor bc{};
                    bc.bits[0] = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, s0);
                    bc.bits[1] = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, s1);
                    bc.bits[2] = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, s2);
                    bc.bits[3] = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, s3);
                    bc.rgba(rgba);
                    hasCustom = YES;
                }
            }
            if (!hasCustom && [descriptor respondsToSelector:@selector(customBorderColor)]) {
                const MTLClearColor cc =
                    ((MTLClearColor (*)(id, SEL))objc_msgSend)(descriptor, @selector(customBorderColor));
                rgba[0] = (float)cc.red;
                rgba[1] = (float)cc.green;
                rgba[2] = (float)cc.blue;
                rgba[3] = (float)cc.alpha;
                hasCustom = YES;
            }
            if (hasCustom) {
                if (NMV2DeviceState *st = nm_v2_state(self)) {
                    uint32_t slot = 0u;
                    if ([st _borderAllocSlotWithRGBA:rgba outSlot:&slot]) {
                        sp.border_custom = 1u;
                        sp.border_index = slot;
                        for (int i = 0; i < 4; ++i) sp.border_rgba[i] = rgba[i];
                    }
                }
            }
        }
        sp.lod_min_clamp = descriptor.lodMinClamp;
        sp.lod_max_clamp = descriptor.lodMaxClamp;
        const SEL lodBiasSel = sel_registerName("lodBias");
        if ([descriptor respondsToSelector:lodBiasSel]) {
            sp.lod_bias = ((float (*)(id, SEL))objc_msgSend)(descriptor, lodBiasSel);
        }
        const SEL redModeSel = sel_registerName("reductionMode");
        if ([descriptor respondsToSelector:redModeSel]) {
            const NSUInteger rm = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, redModeSel);
            sp.reduction_mode = (rm <= 2u) ? (uint32_t)rm : 0u;
        }
        s->_label = [descriptor.label copy];
    }
    if (nm_v2_pack_sampler_descriptor(&sp, s->_a740Descriptor) != NM_EMIT_OK) {
        return nil;
    }
    s->_params = sp;
    s->_hasParams = YES;
    return s;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor {
    NMV2DepthStencilState *ds = [[NMV2DepthStencilState alloc] init];
    ds->_device = (id<MTLDevice>)self;
    if (descriptor) {
        ds->_depthCompareFunc = nm_v2_map_compare_func(descriptor.depthCompareFunction);
        ds->_depthWriteEnable = descriptor.isDepthWriteEnabled ? 1u : 0u;
        ds->_depthTestEnable =
            (descriptor.depthCompareFunction != MTLCompareFunctionAlways || descriptor.isDepthWriteEnabled)
                ? 1u
                : 0u;
        // Pass D1/D2 P1: NEVER mirror front onto back when backFaceStencil == nil!
        // Leaving back nil packs 0 (disabled) for back-face stencil while keeping front enabled.
        MTLStencilDescriptor *front = descriptor.frontFaceStencil;
        MTLStencilDescriptor *back = descriptor.backFaceStencil;
        ds->_stencilEnable = (front != nil || back != nil) ? 1u : 0u;
        ds->_stencilFrontWord = nm_v2_pack_stencil_word(front);
        ds->_stencilBackWord = nm_v2_pack_stencil_word(back);
        ds->_stencilFrontReadMask = (uint8_t)(front ? (front.readMask & 0xFFu) : 0xFFu);
        ds->_stencilBackReadMask = (uint8_t)(back ? (back.readMask & 0xFFu) : 0xFFu);
        ds->_stencilFrontWriteMask = (uint8_t)(front ? (front.writeMask & 0xFFu) : 0x00u);
        ds->_stencilBackWriteMask = (uint8_t)(back ? (back.writeMask & 0xFFu) : 0x00u);
        ds->_label = [descriptor.label copy];
    } else {
        ds->_depthCompareFunc = NM_COMPARE_ALWAYS;
        ds->_stencilFrontReadMask = 0xFFu;
        ds->_stencilBackReadMask = 0xFFu;
        ds->_stencilFrontWriteMask = 0x00u;
        ds->_stencilBackWriteMask = 0x00u;
    }
    return ds;
}

- (id<MTLEvent>)newEvent {
    NMV2Event *ev = [[NMV2Event alloc] init];
    ev->_device = (id<MTLDevice>)self;
    NMV2DeviceState *st = nm_v2_state(self);
    if (st && st->_dev) {
        ev->_backendBox = st->_backendBox;
        uint64_t sliceOff = 0ULL;
        BOOL isFresh = NO;
        NMV2SmallBufferSlab *slab = [st _allocSmallBufferSliceBytes:kNMV2SmallBufAlign
                                                          outOffset:&sliceOff
                                                           outFresh:&isFresh];
        if (slab && slab->_res.token_id != 0) {
            NmV2ResourceInfo viewInfo{};
            const int32_t vrc = nm_v2_resource_create_view(
                st->_dev, slab->_res.token_id, slab->_res.token_generation,
                slab->_res.token_kind, slab->_res.token_flags,
                NM_RES_BUFFER, sliceOff, kNMV2SmallBufAlign,
                NM_FMT_NONE, (uint32_t)kNMV2SmallBufAlign, 1u, (uint32_t)kNMV2SmallBufAlign, &viewInfo);
            if (vrc == NM_V2_OK && viewInfo.token_id != 0 && viewInfo.cpu_ptr) {
                memset(viewInfo.cpu_ptr, 0, 64);
                nm_v2_resource_mark_cpu_written(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                                viewInfo.token_kind, viewInfo.token_flags);
                ev->_eventRes = viewInfo;
                ev->_smallSlab = slab;
                ev->_smallSliceOffset = sliceOff;
                ev->_smallSliceAllocSize = kNMV2SmallBufAlign;
                return ev;
            }
            if (vrc == NM_V2_OK && viewInfo.token_id != 0) {
                nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                       viewInfo.token_kind, viewInfo.token_flags);
            }
            [st _returnSmallBufferSliceToSlab:slab offset:sliceOff size:kNMV2SmallBufAlign];
        }
        NmV2ResourceInfo info{};
        if (nm_v2_resource_alloc(st->_dev, NM_RES_BUFFER, 4096, 4096, NM_FMT_NONE,
                                 4096, 1, 4096, 0, &info) == NM_V2_OK) {
            if (info.cpu_ptr) {
                memset(info.cpu_ptr, 0, 64);
                nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags);
            }
            ev->_eventRes = info;
        }
    }
    return ev;
}

- (id<MTLEvent>)newEventWithOptions:(NSInteger)options {
    (void)options;
    return [self newEvent];
}

- (id<MTLSharedEvent>)_newSharedEventWithIOSurfaceEvent:(id)iosEv label:(NSString *)label {
    NMV2SharedEvent *ev = [[NMV2SharedEvent alloc] initWithIOSurfaceSharedEvent:iosEv];
    ev->_device = (id<MTLDevice>)self;
    if (label) ev.label = label;
    NMV2DeviceState *st = nm_v2_state(self);
    if (st && st->_dev) {
        ev->_backendBox = st->_backendBox;
        uint64_t sliceOff = 0ULL;
        BOOL isFresh = NO;
        NMV2SmallBufferSlab *slab = [st _allocSmallBufferSliceBytes:kNMV2SmallBufAlign
                                                          outOffset:&sliceOff
                                                           outFresh:&isFresh];
        if (slab && slab->_res.token_id != 0) {
            NmV2ResourceInfo viewInfo{};
            const int32_t vrc = nm_v2_resource_create_view(
                st->_dev, slab->_res.token_id, slab->_res.token_generation,
                slab->_res.token_kind, slab->_res.token_flags,
                NM_RES_BUFFER, sliceOff, kNMV2SmallBufAlign,
                NM_FMT_NONE, (uint32_t)kNMV2SmallBufAlign, 1u, (uint32_t)kNMV2SmallBufAlign, &viewInfo);
            if (vrc == NM_V2_OK && viewInfo.token_id != 0 && viewInfo.cpu_ptr) {
                memset(viewInfo.cpu_ptr, 0, 64);
                const uint64_t cur = ev.signaledValue;
                if (cur != 0ULL) memcpy(viewInfo.cpu_ptr, &cur, sizeof(cur));
                nm_v2_resource_mark_cpu_written(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                                viewInfo.token_kind, viewInfo.token_flags);
                ev->_eventRes = viewInfo;
                ev->_smallSlab = slab;
                ev->_smallSliceOffset = sliceOff;
                ev->_smallSliceAllocSize = kNMV2SmallBufAlign;
                return ev;
            }
            if (vrc == NM_V2_OK && viewInfo.token_id != 0) {
                nm_v2_resource_destroy(st->_dev, viewInfo.token_id, viewInfo.token_generation,
                                       viewInfo.token_kind, viewInfo.token_flags);
            }
            [st _returnSmallBufferSliceToSlab:slab offset:sliceOff size:kNMV2SmallBufAlign];
        }
        NmV2ResourceInfo info{};
        if (nm_v2_resource_alloc(st->_dev, NM_RES_BUFFER, 4096, 4096, NM_FMT_NONE,
                                 4096, 1, 4096, 0, &info) == NM_V2_OK) {
            if (info.cpu_ptr) {
                memset(info.cpu_ptr, 0, 64);
                const uint64_t cur = ev.signaledValue;
                if (cur != 0ULL) memcpy(info.cpu_ptr, &cur, sizeof(cur));
                nm_v2_resource_mark_cpu_written(st->_dev, info.token_id, info.token_generation,
                                                info.token_kind, info.token_flags);
            }
            ev->_eventRes = info;
        }
    }
    return ev;
}

- (id<MTLSharedEvent>)newSharedEvent {
    return [self _newSharedEventWithIOSurfaceEvent:nil label:nil];
}

- (id<MTLSharedEvent>)newSharedEventWithOptions:(NSInteger)options {
    id iosEv = nil;
    Class cls = NSClassFromString(@"IOSurfaceSharedEvent");
    if (cls && [cls instancesRespondToSelector:@selector(initWithOptions:)]) {
        iosEv = [(id<NMV2IOSurfaceSharedEventProtocol>)[cls alloc] initWithOptions:(uint64_t)options];
    }
    return [self _newSharedEventWithIOSurfaceEvent:iosEv label:nil];
}

- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)sharedEventHandle {
    if (!sharedEventHandle || ![sharedEventHandle respondsToSelector:@selector(eventPort)]) {
        return nil;
    }
    const mach_port_t port = [sharedEventHandle eventPort];
    if (!MACH_PORT_VALID(port)) return nil;
    Class cls = NSClassFromString(@"IOSurfaceSharedEvent");
    if (!cls || ![cls instancesRespondToSelector:@selector(initWithMachPort:)]) return nil;
    id iosEv = [(id<NMV2IOSurfaceSharedEventProtocol>)[cls alloc] initWithMachPort:port];
    if (!iosEv) return nil;
    return [self _newSharedEventWithIOSurfaceEvent:iosEv label:sharedEventHandle.label];
}

- (id<MTLSharedEvent>)newSharedEventWithMachPort:(mach_port_t)machPort {
    if (!MACH_PORT_VALID(machPort)) return nil;
    Class cls = NSClassFromString(@"IOSurfaceSharedEvent");
    if (!cls || ![cls instancesRespondToSelector:@selector(initWithMachPort:)]) return nil;
    id iosEv = [(id<NMV2IOSurfaceSharedEventProtocol>)[cls alloc] initWithMachPort:machPort];
    if (!iosEv) return nil;
    return [self _newSharedEventWithIOSurfaceEvent:iosEv label:nil];
}

- (id<MTLFence>)newFence {
    NMV2Fence *f = [[NMV2Fence alloc] init];
    f->_device = (id<MTLDevice>)self;
    return f;
}

- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)descriptor
                                                 error:(NSError **)error {
#if NM_V2_HAS_AIR_CACHE
    NMV2DeviceState *st = nm_v2_state(self);
    if (!st) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable");
        return nil;
    }
    const uint32_t chipId = st->_devInfo.chip_id ? st->_devInfo.chip_id : NM_AIR_CHIP_ADRENO_740;
    NmAirArchive *raw = nm_air_archive_create(chipId);
    if (!raw) {
        if (error) *error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate binary archive");
        return nil;
    }
    if (descriptor && descriptor.url) {
        NSError *ioErr = nil;
        NSData *data = [NSData dataWithContentsOfURL:descriptor.url options:0 error:&ioErr];
        if (!data) {
            nm_air_archive_destroy(raw);
            if (error) {
                *error = ioErr ?: [NSError errorWithDomain:MTLBinaryArchiveDomain
                                                      code:MTLBinaryArchiveErrorInvalidFile
                                                  userInfo:@{NSLocalizedDescriptionKey: @"failed to read binary archive file"}];
            }
            return nil;
        }
        const NmAirCacheStatus lst = nm_air_archive_load_bytes(raw, (const uint8_t *)data.bytes, data.length);
        if (lst != NM_AIR_CACHE_STORED) {
            nm_air_archive_destroy(raw);
            if (error) {
                *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
                                             code:MTLBinaryArchiveErrorInvalidFile
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"invalid or incompatible binary archive (status=%d)", (int)lst]}];
            }
            return nil;
        }
    }
    NMV2BinaryArchive *arch = [[NMV2BinaryArchive alloc] init];
    arch->_device = (id<MTLDevice>)self;
    arch->_archive = raw;
    return arch;
#else
    (void)descriptor;
    if (error) {
        *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"MTLBinaryArchive is unsupported");
    }
    return nil;
#endif
}

// nm03 P0-1: Populate `_MTLDevice`'s embedded limits struct (read directly by macOS IconRendering /
// iconservicesagent via `[device limits]`; prevents 0x0 maxTextureWidth2D/Height2D failures and
// blank System Settings SF-symbol squircle icons, ported from upstream AdrenoMetal@95e9feeb).
static void nm_v2_fill_base_limits(id device);
- (void)initLimits {
    nm_v2_fill_base_limits(self);
}
- (void)initFeatureQueries {}
- (void)initGPUFamilySupport {}
- (void)initWorkarounds {}

// macOS 27 selectors that clients call without checking respondsToSelector: first (SecurityAgent's
// AvatarKit / VFX), and `_MTLDeviceFeatureQueries` answers that the generic Mac2 feature profile
// gets wrong for this driver.
- (BOOL)depth24Stencil8PixelFormatSupported {
    NMV2DeviceState *st = nm_v2_state(self);
    return nm_v2_a840_d24s8_enabled(st ? st->_devInfo.chip_id : 0u);
}
// sampleTimestamps:gpuTimestamp: reports nanoseconds.
- (uint64_t)queryTimestampFrequency { return 1000000000ULL; }
- (NSUInteger)maxArgumentBufferSamplerCount { return nm_v2_device_is_gen8(self) ? 0u : 2048u; }
// No FP-capability bits are claimed for any precision.
- (NSUInteger)singleFPConfig { return 0; }
- (NSUInteger)halfFPConfig { return 0; }
- (NSUInteger)doubleFPConfig { return 0; }
- (void)setMetalAssertionsEnabled:(BOOL)enabled { (void)enabled; }
- (BOOL)supportsTessellation { return NO; }
- (BOOL)supportsIndirectTessellation { return NO; }
- (BOOL)supportsIndirectStageInRegion { return NO; }
- (BOOL)supportsGFXIndirectCommandBuffers { return NO; }
- (BOOL)supportsCMPIndirectCommandBuffers { return NO; }
- (BOOL)supports3DBCTextures { return NO; }
- (BOOL)supportsBinaryLibraries { return NO; }
- (BOOL)supportsStatefulDynamicLibraries { return NO; }
// Render passes refuse depth/stencil resolveTexture.
- (BOOL)supportsMSAADepthResolve { return YES; }
- (BOOL)supportsMSAADepthResolveFilter { return NO; }
- (BOOL)supportsMSAAStencilResolve { return NO; }
- (BOOL)supportsMSAAStencilResolveFilter { return NO; }
- (BOOL)supportsGPUStatistics { return NO; }
- (BOOL)supportsPerformanceStateAssertion { return NO; }
- (BOOL)supportsHeapAccelerationStructureAllocation { return NO; }
- (BOOL)supportsRayTracingPerPrimitiveData { return NO; }
- (BOOL)supportsRayTracingIndirectInstanceAccelerationStructureBuild { return NO; }
- (BOOL)supportsRayTracingExtendedVertexFormats { return NO; }
- (BOOL)supportsRayTracingMultiLevelInstancing { return NO; }
- (BOOL)supportsRayTracingICBs { return NO; }
- (BOOL)supportsRayTracingGPUTableUpdateBuffers { return NO; }
- (BOOL)supportsRayTracingBuffersFromTables { return NO; }
- (BOOL)supportsRayTracingCurves { return NO; }

- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor {
    return nm_v2_new_visible_function_table((id<MTLDevice>)self, descriptor);
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)arguments {
    return [NMV2ArgumentEncoder _encoderWithDevice:(id<MTLDevice>)self descriptors:arguments];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferBinding:(id<MTLBufferBinding>)bufferBinding {
    return [NMV2ArgumentEncoder _encoderWithDevice:(id<MTLDevice>)self bufferBinding:bufferBinding];
}
// CPU replay only. Keep GPU indirect command generation capabilities disabled.
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor
                                                       maxCommandCount:(NSUInteger)maxCount
                                                               options:(MTLResourceOptions)options {
    return nm_v2_icb((id<MTLDevice>)self, descriptor, maxCount, options);
}
- (id)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor
                                    maxCount:(NSUInteger)maxCount
                                     options:(MTLResourceOptions)options {
    return nm_v2_icb((id<MTLDevice>)self, descriptor, maxCount, options);
}
- (id)newIndirectRenderCommandEncoderWithBuffer:(id<MTLBuffer>)buffer {
    (void)buffer;
    return nil;
}
- (id)newIndirectComputeCommandEncoderWithBuffer:(id<MTLBuffer>)buffer {
    (void)buffer;
    return nil;
}
- (id)newIndirectArgumentBufferLayoutWithStructType:(id)structType {
    (void)structType;
    return nil;
}
- (id)newIntersectionFunctionTableWithDescriptor:(id)descriptor {
    (void)descriptor;
    return nil;
}
// -newSharedTextureWithDescriptor: / -newSharedTextureWithHandle: are left to _MTLDevice, which builds them on
// -copyIOSurfaceSharedTextureProperties: and -newTextureWithDescriptor:iosurface:plane: above.
// `_MTLDevice` answers these with nil; say so once per process.
- (id)newMTL4CommandQueue {
    NM_V2_NOTE_UNSUPPORTED("");
    return nil;
}
- (id)newCommandAllocator {
    NM_V2_NOTE_UNSUPPORTED("");
    return nil;
}

static id<MTLDynamicLibrary> nm_v2_wrap_library(id<MTLDevice> device, id<MTLLibrary> library) {
    NMV2Library *lib = (NMV2Library *)library;
    NMV2DynamicLibrary *dl = [[NMV2DynamicLibrary alloc] init];
    dl->_device = device;
    dl->_library = lib;
    NSString *installName = lib.installName.length > 0 ? lib.installName : lib.label;
    dl->_installName = installName.length > 0 ? [installName copy] : @"NativeAdrenoMetalV2.metallib";
    dl.label = lib.label;
    return dl;
}

static id<MTLDynamicLibrary> nm_v2_dynamic_library_unsupported(NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:MTLDynamicLibraryDomain
                                     code:MTLDynamicLibraryErrorUnsupported
                                 userInfo:@{NSLocalizedDescriptionKey: @"This device does not support dynamic libraries."}];
    }
    return nil;
}

- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)error {
    if (![self supportsDynamicLibraries]) return nm_v2_dynamic_library_unsupported(error);
    if (![library isKindOfClass:[NMV2Library class]]) {
        if (error) {
            *error = [NSError errorWithDomain:MTLDynamicLibraryDomain
                                         code:MTLDynamicLibraryErrorUnsupported
                                     userInfo:@{NSLocalizedDescriptionKey: @"library was not created by this device"}];
        }
        return nil;
    }
    return nm_v2_wrap_library((id<MTLDevice>)self, library);
}
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error {
    if (![self supportsDynamicLibraries]) return nm_v2_dynamic_library_unsupported(error);
    id<MTLLibrary> lib = [self newLibraryWithURL:url error:error];
    if (!lib) return nil;
    NMV2DynamicLibrary *dl = (NMV2DynamicLibrary *)[self newDynamicLibrary:lib error:error];
    if (dl && url.path.length > 0) dl->_installName = [url.path copy];
    return dl;
}

@end

static void nm_v2_fill_base_limits(id device) {
    Class base = objc_getClass("_MTLDevice");
    SEL limitsSel = sel_registerName("limits");
    if (!base || !device || ![device isKindOfClass:base] || !class_getInstanceMethod(base, limitsSel)) {
        return;
    }
    // nm03 P0-5: Require attached NMV2DeviceState and claim per-device atomic once-flag so
    // `initLimits` runs strictly once during initWithAcceleratorPort: before publishing `deviceObj`
    // (never racing concurrent readers or probing an unattached instance).
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return;
    bool expected = false;
    if (!st->_baseLimitsFilled.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    uint8_t *limits = ((uint8_t *(*)(id, SEL))objc_msgSend)(device, limitsSel);
    if (!limits) return;
    const ptrdiff_t at = limits - (uint8_t *)(__bridge void *)device;
    const ptrdiff_t instance = (ptrdiff_t)class_getInstanceSize(base);
    if (at <= 0 || at >= instance) return;

    ptrdiff_t end = instance;
    bool found = false;
    unsigned ivarCount = 0;
    Ivar *ivars = class_copyIvarList(base, &ivarCount);
    for (unsigned i = 0; i < ivarCount; ++i) {
        const ptrdiff_t offset = ivar_getOffset(ivars[i]);
        if (offset == at) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (enc && enc[0] == '{') {
                found = true;
            }
        } else if (offset > at && offset < end) {
            end = offset;
        }
    }
    free(ivars);
    if (!found || end - at < 8) return;

    const size_t size = (size_t)(end - at);
    unsigned filled = 0;
    unsigned mcount = 0;
    Method *methods = class_copyMethodList([NMV2DeviceMethods class], &mcount);
    for (unsigned i = 0; i < mcount; ++i) {
        SEL sel = method_getName(methods[i]);
        const char *name = sel_getName(sel);
        if (!name) continue;
        if (strncmp(name, "max", 3) != 0 && strncmp(name, "min", 3) != 0 &&
            strstr(name, "Alignment") == nullptr) {
            continue;
        }
        Method own = methods[i];
        Method original = class_getInstanceMethod(base, sel);
        if (!own || !original) continue;
        const char *ownEnc = method_getTypeEncoding(own);
        const char *origEnc = method_getTypeEncoding(original);
        if (!ownEnc || !origEnc || ownEnc[0] != 'Q' || (origEnc[0] != 'Q' && origEnc[0] != 'I') ||
            method_getNumberOfArguments(own) != 2 || method_getNumberOfArguments(original) != 2) {
            continue;
        }
        const uint64_t value = (uint64_t)((NSUInteger (*)(id, SEL))method_getImplementation(own))(device, sel);
        auto readOrig = [&]() -> uint64_t {
            if (origEnc[0] == 'I') {
                return (uint64_t)((uint32_t (*)(id, SEL))method_getImplementation(original))(device, sel);
            }
            return (uint64_t)((NSUInteger (*)(id, SEL))method_getImplementation(original))(device, sel);
        };
        for (size_t offset = 0; offset + 4u <= size; offset += 4u) {
            uint32_t saved = 0u;
            memcpy(&saved, limits + offset, 4u);
            const uint32_t marker = 0x5a17c000u | (uint32_t)(offset & 0xfffu);
            memcpy(limits + offset, &marker, 4u);
            const uint64_t seen = readOrig();
            memcpy(limits + offset, &saved, 4u);
            if ((uint32_t)seen != marker || (seen >> 32) != 0ULL) continue;
            bool wide = false;
            if (origEnc[0] == 'Q' && offset + 8u <= size) {
                uint32_t next = 0u;
                const uint32_t one = 1u;
                memcpy(&next, limits + offset + 4u, 4u);
                memcpy(limits + offset, &marker, 4u);
                memcpy(limits + offset + 4u, &one, 4u);
                wide = (readOrig() >> 32) == 1ULL;
                memcpy(limits + offset, &saved, 4u);
                memcpy(limits + offset + 4u, &next, 4u);
            }
            if (wide) {
                memcpy(limits + offset, &value, 8u);
            } else {
                const uint32_t narrow = (value > UINT32_MAX) ? UINT32_MAX : (uint32_t)value;
                memcpy(limits + offset, &narrow, 4u);
            }
            ++filled;
            break;
        }
    }
    free(methods);
    nm_v2_diag_logf("base limits: filled %u fields in %zu bytes", filled, size);
}

NMV2_PRIVATE void nm_v2_register_spi_protocols(void) {
    // Use an atomic guard instead of dispatch_once because evaluating `[NMV2... class]`
    // triggers `+[NMV2Object initialize]`, which re-enters this function.
    static std::atomic<bool> started{false};
    if (started.exchange(true, std::memory_order_acq_rel)) {
        return;
    }
    struct Entry {
        Class cls;
        const char *protoName;
    };
    const Entry entries[] = {
        {[NMV2CommandQueue class], "MTLCommandQueueSPI"},
        {[NMV2CommandBuffer class], "MTLCommandBufferSPI"},
        {[NMV2IndirectCommandBuffer class], "MTLResourceSPI"},
        {[NMV2IndirectCommandBuffer class], "MTLIndirectCommandBufferSPI"},
        {[NMV2Buffer class], "MTLResourceSPI"},
        {[NMV2Buffer class], "MTLBufferSPI"},
        {[NMV2Texture class], "MTLResourceSPI"},
        {[NMV2Texture class], "MTLTextureSPI"},
        {[NMV2Heap class], "MTLHeapSPI"},
        {[NMV2RenderCommandEncoder class], "MTLRenderCommandEncoderSPI"},
        {[NMV2ComputeCommandEncoder class], "MTLComputeCommandEncoderSPI"},
        {[NMV2BlitCommandEncoder class], "MTLBlitCommandEncoderSPI"},
        {[NMV2RenderPipelineState class], "MTLRenderPipelineStateSPI"},
        {[NMV2ComputePipelineState class], "MTLComputePipelineStateSPI"},
        {[NMV2SamplerState class], "MTLSamplerStateSPI"},
        {[NMV2DepthStencilState class], "MTLDepthStencilStateSPI"},
        {[NMV2Fence class], "MTLFenceSPI"},
        {[NMV2Event class], "MTLEventSPI"},
        {[NMV2SharedEvent class], "MTLEventSPI"},
        {[NMV2SharedEvent class], "MTLSharedEventSPI"},
        {[NMV2Library class], "MTLLibrarySPI"},
        {[NMV2Function class], "MTLFunctionSPI"},
        {[NMV2ResourceGroup class], "MTLResourceGroupSPI"},
        {[NMV2VisibleFunctionTable class], "MTLResourceSPI"},
        {[NMV2VisibleFunctionTable class], "MTLVisibleFunctionTableSPI"},
        {[NMV2ResidencySet class], "MTLResidencySetSPI"},
    };
    for (const Entry &e : entries) {
        Protocol *p = objc_getProtocol(e.protoName);
        if (e.cls && p) {
            class_addProtocol(e.cls, p);
        }
    }
}

static Class nm_v2_metal_device_class(void) {
    static Class deviceCls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nm_v2_register_spi_protocols();
        Class base = objc_getClass("_MTLDevice");
        if (!base) base = [NSObject class];
        Class cls = objc_allocateClassPair(base, "NMV2MetalDevice", 0);
        if (!cls) {
            // Another NMAdrenoMetal.bundle image is already loaded in this process (e.g.
            // system-installed NMAdrenoMetal.bundle + `--driver /var/tmp/.../NMAdrenoMetal.bundle`).
            // Never reuse the other image's NMV2MetalDevice class, because its methods look up the
            // other image's static `&kNMV2DeviceStateKey` associated-object key.
            char uniqueName[64];
            snprintf(uniqueName, sizeof(uniqueName), "NMV2MetalDevice_%p",
                     (const void *)&kNMV2DeviceStateKey);
            cls = objc_allocateClassPair(base, uniqueName, 0);
            if (!cls) {
                cls = objc_getClass(uniqueName);
                deviceCls = cls;
                return;
            }
        }
        unsigned count = 0;
        Method *methods = class_copyMethodList([NMV2DeviceMethods class], &count);
        for (unsigned i = 0; i < count; ++i) {
            class_addMethod(cls, method_getName(methods[i]), method_getImplementation(methods[i]),
                            method_getTypeEncoding(methods[i]));
        }
        free(methods);
#if NM_V2_HAS_AIR_CACHE && defined(NM_ENABLE_AIR_SERVICE)
        if (nm_v2_air_service_is_enabled()) {
            methods = class_copyMethodList(nm_v2_air_device_callbacks_class(), &count);
            for (unsigned i = 0; i < count; ++i) {
                class_addMethod(cls, method_getName(methods[i]), method_getImplementation(methods[i]),
                                method_getTypeEncoding(methods[i]));
            }
            free(methods);
        }
#endif
        class_addProtocol(cls, @protocol(MTLDevice));
        if (Protocol *spi = objc_getProtocol("MTLDeviceSPI")) {
            class_addProtocol(cls, spi);
        }
        class_addMethod(object_getClass(cls), @selector(resolveInstanceMethod:),
                        (IMP)nm_v2_resolve_iogpu_instance_method, "B24@0:8:16");
        objc_registerClassPair(cls);
        deviceCls = cls;
    });
    return deviceCls;
}

// Wrap a fully initialized NMV2DeviceState in a fresh `NMV2MetalDevice` instance.
static id nm_v2_make_metal_device(NMV2DeviceState *state) {
    Class cls = nm_v2_metal_device_class();
    if (!cls || !state) {
        return nil;
    }
    id deviceObj = [[cls alloc] init];
    if (!deviceObj) {
        return nil;
    }
    objc_setAssociatedObject(deviceObj, &kNMV2DeviceStateKey, state,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void *expected = nullptr;
    if (sNMV2PrimaryDevicePtr.load(std::memory_order_relaxed) == nullptr) {
        sNMV2PrimaryStatePtr.store((__bridge void *)state, std::memory_order_relaxed);
        sNMV2PrimaryChipId.store(state->_devInfo.chip_id, std::memory_order_relaxed);
        (void)sNMV2PrimaryDevicePtr.compare_exchange_strong(
            expected, (__bridge void *)deviceObj, std::memory_order_release, std::memory_order_relaxed);
    }
    nm_v2_fill_base_limits(deviceObj);
#if NM_V2_HAS_AIR_CACHE && defined(NM_ENABLE_AIR_SERVICE)
    nm_v2_air_service_prewarm(deviceObj);
#endif
    return deviceObj;
}

@implementation NMAdrenoMetalDevice

- (instancetype)initWithAcceleratorPort:(io_service_t)port {
    // Keep this IOGPUMetalDevice discovery shell alive forever because -[IOGPUMetalDevice dealloc]
    // crashes tearing down uninitialized _deviceRef state when IOGPUMetalDevice's own private
    // initializer was not run. The registered Metal device returned to callers is our separate
    // dynamically-subclassed _MTLDevice instance (`NMV2MetalDevice`, #179.4).
    static NSMutableArray *keptShells = nil;
    static NMV2Lock sKeptShellsLock{};
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keptShells = [[NSMutableArray alloc] init]; });
    NMV2_LOCK_RAW(sKeptShellsLock) {
        [keptShells addObject:self];
    }

    if (!port || !nm_check_publish_marker()) {
        return nil;
    }
    nm_v2_config_log_overrides();
    NMV2DeviceState *state = [[NMV2DeviceState alloc] initWithAcceleratorPort:port];
    if (!state) {
        return nil;
    }
    return (NMAdrenoMetalDevice *)nm_v2_make_metal_device(state);
}
@end

#ifdef NM_V2_HOST_TEST
#pragma GCC visibility push(default)
// iceland NMUP7: the host-test hooks of upstream f884d7e that bd92010 dropped while the runtime test still calls
// them; verbatim (huanmeng, Jelly10086; MIT).
// Shared texture handles resolve their device from the registry ID stored on the IOSurface among the devices
// Metal enumerates. The host test device is not one of them; a test points it at the registry ID of one that is.
extern "C" void nm_v2_host_test_set_registry_id(id<MTLDevice> device, uint64_t registryID) {
    NMV2DeviceState *state = nm_v2_state(device);
    if (state) state->_registryID = registryID;
}

extern "C" id<MTLDevice> nm_v2_create_host_test_device(void) {
    NMV2DeviceState *state = [[NMV2DeviceState alloc] initWithAcceleratorPort:0];
    if (!state) return nil;
    Class cls = nm_v2_metal_device_class();
    if (!cls) return nil;
    id deviceObj = [[cls alloc] init];
    if (!deviceObj) return nil;
    objc_setAssociatedObject(deviceObj, &kNMV2DeviceStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    nm_v2_fill_base_limits(deviceObj);
    SEL initFQ = sel_registerName("initFeatureQueries");
    if ([deviceObj respondsToSelector:initFQ]) {
        ((void (*)(id, SEL))objc_msgSend)(deviceObj, initFQ);
    }
    return (id<MTLDevice>)deviceObj;
}

// Exercise the static linker independently of public dynamic-library support.
extern "C" id<MTLDynamicLibrary> nm_v2_host_test_wrap_library(id<MTLDevice> device, id<MTLLibrary> library) {
    return nm_v2_wrap_library(device, library);
}

// Names of the functions nm_v2_collect_linked_functions() resolves from `lf`, in order, plus its missing
// count and a fold of the per-function hashes (what pipeline cache keys are built from).
extern "C" NSArray<NSString *> *nm_v2_host_test_collect_linked_function_names_ex(MTLLinkedFunctions *lf,
                                                                                NSArray *preloadedLibraries,
                                                                                uint32_t *outMissing,
                                                                                uint64_t *outHashXor);
extern "C" NSArray<NSString *> *nm_v2_host_test_collect_linked_function_names(MTLLinkedFunctions *lf,
                                                                             uint32_t *outMissing,
                                                                             uint64_t *outHashXor) {
    return nm_v2_host_test_collect_linked_function_names_ex(lf, nil, outMissing, outHashXor);
}

// As above, with preloaded libraries.
extern "C" NSArray<NSString *> *nm_v2_host_test_collect_linked_function_names_ex(MTLLinkedFunctions *lf,
                                                                                NSArray *preloadedLibraries,
                                                                                uint32_t *outMissing,
                                                                                uint64_t *outHashXor) {
    std::vector<uint8_t> hashes;
    uint32_t missing = 0u;
    NSArray<NMV2Function *> *fns = nm_v2_collect_linked_functions(lf, &hashes, &missing, preloadedLibraries);
    if (outMissing) *outMissing = missing;
    if (outHashXor) {
        uint64_t acc = 0ULL;
        for (size_t i = 0; i + 8 <= hashes.size(); i += 8) {
            uint64_t w = 0ULL;
            memcpy(&w, hashes.data() + i, 8);
            acc = (acc * 1099511628211ULL) ^ w;
        }
        *outHashXor = acc;
    }
    NSMutableArray<NSString *> *names = [[NSMutableArray alloc] initWithCapacity:fns.count];
    for (NMV2Function *f in fns) [names addObject:(f.name ?: @"")];
    return names;
}

// The functions a compute pipeline built from `desc` links into `fn` (what
// _newComputePipelineStateWithFunction:... collects).
extern "C" NSArray<NSString *> *nm_v2_host_test_compute_linked_function_names(id<MTLFunction> fn,
                                                                             MTLComputePipelineDescriptor *desc,
                                                                             uint32_t *outMissing) {
    NMV2Function *nfn = [fn isKindOfClass:[NMV2Function class]] ? (NMV2Function *)fn : nil;
    NSArray *preloaded = nm_v2_effective_preloaded_libraries(desc.preloadedLibraries, nfn);
    return nm_v2_host_test_collect_linked_function_names_ex(desc.linkedFunctions, preloaded, outMissing, nullptr);
}

// Store a stand-in compiled `fnName` under `fcHash` in `lib`'s specialization cache, then look it up
// twice. YES when the first lookup missed and both later ones returned distinct clones (not the stored
// function) carrying its IR3 and reflection; reports the cache's hit / miss counters.
extern "C" BOOL nm_v2_host_test_library_spec_cache_roundtrip(id<MTLLibrary> lib, NSString *fnName,
                                                            const uint8_t fcHash[32], uint64_t *outHits,
                                                            uint64_t *outMisses) {
    if (![lib isKindOfClass:[NMV2Library class]] || !fnName || !fcHash) return NO;
    NMV2Library *nvLib = (NMV2Library *)lib;
    NSString *key = nm_v2_library_spec_cache_key(fnName, fcHash);
    if (!key || [nvLib _newCachedSpecializedFunctionForKey:key] != nil) return NO;
    NMV2Function *proto = nvLib->_functions[fnName];
    if (!proto) return NO;
    NMV2Function *compiled = nm_v2_clone_compiled_function(proto);
    const uint32_t fakeIr3[4] = {0x11223344u, 0x03000000u, 0u, 0u};
    compiled->_ir3Bytecode = [NSData dataWithBytes:fakeIr3 length:sizeof(fakeIr3)];
    compiled->_constlenVec4s = 12u;
    compiled->_fullRegs = 8u;
    memcpy(compiled->_fcHash, fcHash, 32);
    [nvLib _storeCachedSpecializedFunction:compiled forKey:key];
    NMV2Function *c1 = [nvLib _newCachedSpecializedFunctionForKey:key];
    NMV2Function *c2 = [nvLib _newCachedSpecializedFunctionForKey:key];
    if (!c1 || !c2 || c1 == c2 || c1 == compiled || c2 == compiled) return NO;
    c1->_specializedName = @"spec_alias_A";
    c2.label = @"clone label";
    if (c1->_ir3Bytecode != compiled->_ir3Bytecode || c2->_constlenVec4s != 12u || c2->_fullRegs != 8u ||
        memcmp(c1->_fcHash, fcHash, 32) != 0 || compiled->_specializedName != nil || compiled.label != nil) {
        return NO;
    }
    if (outHits) *outHits = nvLib->_diagSpecCacheHits;
    if (outMisses) *outMisses = nvLib->_diagSpecCacheMisses;
    return YES;
}

// nm_v2_clone_compiled_function() on an arbitrary function object (the test fills every ivar first).
extern "C" id<MTLFunction> nm_v2_host_test_clone_compiled_function(id<MTLFunction> fn) {
    return [fn isKindOfClass:[NMV2Function class]] ? nm_v2_clone_compiled_function((NMV2Function *)fn) : nil;
}

// What -newLibraryWithSource:options:error: records from `options` on the library it returns.
extern "C" void nm_v2_host_test_adopt_compile_options(id<MTLLibrary> lib, MTLCompileOptions *options) {
    if ([lib isKindOfClass:[NMV2Library class]]) nm_v2_library_adopt_compile_options((NMV2Library *)lib, options);
}

// Host builds have no AIR compiler, so nm_air_metallib_inspect_reflection cannot run; install `refl` (a
// hand-built table in the C-ABI layout) as `fn`'s reflection through the same object builder.
extern "C" BOOL nm_v2_host_test_install_inspected_reflection(id<MTLFunction> fn, const NmAirInspectedReflection *refl) {
    if (!refl || ![(id)fn isKindOfClass:[NMV2Function class]]) return NO;
    NMV2Function *nvFn = (NMV2Function *)fn;
    NSArray<NMV2Argument *> *args = nm_v2_build_reflection_arguments(refl);
    NMV2_LOCK(nvFn) {
        nvFn->_airReflectionArguments = args;
        nvFn->_hasAirReflectionArguments = YES;
    }
    return YES;
}

// Holds the lock nm_air_compile() runs under for `holdUs` microseconds, as a cold shader compile on
// another thread would; `acquired` runs once the lock is held.
extern "C" void nm_v2_host_test_hold_air_compiler_lock(id<MTLDevice> device, uint32_t holdUs,
                                                       void (^acquired)(void)) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return;
    NMV2_AIR_COMPILER_LOCK(st) {
        if (acquired) acquired();
        usleep(holdUs);
    }
}

extern "C" uint64_t nm_v2_host_test_buffer_tracking_root_token(id<MTLBuffer> buf) {
    if (![buf isKindOfClass:[NMV2Buffer class]]) return 0ULL;
    return nm_v2_buffer_root_token((NMV2Buffer *)buf);
}

extern "C" const void *nm_v2_host_test_shared_desc_arena_ptr(id<MTLDevice> device) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return nullptr;
    const void *ptr = nullptr;
    NMV2_LOCK_RAW(st->_sharedArenaLock) {
        ptr = (__bridge const void *)st->_sharedDescArenaChunk;
    }
    return ptr;
}

extern "C" int32_t nm_v2_host_test_copy_last_frozen_batch(NmV2Device *dev,
                                                          uint8_t *outBuf,
                                                          size_t bufCap,
                                                          size_t *outLen,
                                                          uint64_t *outAsGen);

extern "C" BOOL nm_v2_host_test_emit_last_batch_pm4(id<MTLDevice> device,
                                                    uint32_t *outWords,
                                                    uint32_t maxWords,
                                                    uint32_t *outWordCount) {
    if (!device || !outWords || !outWordCount) return NO;
    *outWordCount = 0u;
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st || !st->_dev) return NO;
    size_t len = 0;
    uint64_t asGen = 0ULL;
    (void)nm_v2_host_test_copy_last_frozen_batch(st->_dev, nullptr, 0, &len, &asGen);
    if (len == 0) return NO;
    std::vector<uint8_t> bytes(len);
    if (nm_v2_host_test_copy_last_frozen_batch(st->_dev, bytes.data(), bytes.size(), &len, &asGen) != NM_V2_OK) {
        return NO;
    }
    NmPm4EmitConfig cfg{};
    cfg.max_dwords_per_ib = 16384u;
    cfg.max_bo_refs_per_ib = 256u;
    cfg.max_relocs_per_ib = 1024u;
    cfg.max_segments = 128u;
    cfg.chip_id = st->_devInfo.chip_id ? st->_devInfo.chip_id : NM_ADRENO740_CHIP_ID;
    cfg.flags = NM_PM4_EMIT_FLAG_NO_RELOC_TABLES;
    // M3b: the emitter instance the live route (ffi pm4_route_for_chip) uses for this chip: gen8 -> A8XX.
    const bool gen8 = nm_chip_is_gen8(cfg.chip_id) != 0;
    NmPm4SegmentedResult res{};
    const NmEmitStatus est = gen8 ? nm_pm4_a8xx_emit_batch_inprocess(bytes.data(), bytes.size(), asGen, &cfg, &res)
                                  : nm_pm4_a740_emit_batch_inprocess(bytes.data(), bytes.size(), asGen, &cfg, &res);
    if (est != NM_EMIT_OK) {
        return NO;
    }
    const BOOL ok = (res.word_count > 0u && res.word_count <= maxWords && res.words != nullptr);
    if (ok) {
        memcpy(outWords, res.words, (size_t)res.word_count * sizeof(uint32_t));
        *outWordCount = res.word_count;
    }
    if (gen8) {
        nm_pm4_a8xx_result_free(&res);
    } else {
        nm_pm4_a740_result_free(&res);
    }
    return ok;
}

extern "C" NSString *nm_v2_host_test_msl_compile_args(MTLCompileOptions *options, NSString *__autoreleasing *outCacheKeyArgs) {
    NSString *ck = nil;
    NSString *full = nm_v2_msl_compile_args(options, &ck);
    if (outCacheKeyArgs) *outCacheKeyArgs = ck;
    return full;
}

extern "C" void nm_v2_host_test_force_purge_volatile(id<MTLDevice> device) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (st) {
        (void)[st _purgeVolatileResourcesForce:YES atNs:nm_v2_uptime_ns()];
    }
}

// iceland GBO: runs the memory-pressure answer (fire != NO) and reads the BO trim counters.
extern "C" void nm_v2_host_test_memory_pressure(id<MTLDevice> device, BOOL fire,
                                                uint64_t *outEvents, uint64_t *outBytes) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return;
    if (fire) {
        [st _respondToMemoryPressure];
    }
    if (outEvents) *outEvents = st->_diagBoTrimEvents.load(std::memory_order_relaxed);
    if (outBytes) *outBytes = st->_diagBoTrimBytes.load(std::memory_order_relaxed);
}

extern "C" BOOL nm_v2_host_test_is_raw_llvm_bitcode(const uint8_t *bytes, size_t len) {
    return nm_v2_is_raw_llvm_bitcode(bytes, len);
}

extern "C" NSData *nm_v2_host_test_wrap_air_bitcode_as_mtlb(const uint8_t *bytes, size_t len,
                                                            NSString *name, MTLFunctionType fnType) {
    return nm_v2_wrap_air_bitcode_as_mtlb(bytes, len, name, fnType);
}

extern "C" id nm_v2_host_test_make_render_pipeline_reflection(NSData *vsPluginRet, NSData *fsPluginRet) {
    NMV2RenderPipelineReflection *refl = [[NMV2RenderPipelineReflection alloc] init];
    refl->_vertexArguments = @[];
    refl->_fragmentArguments = @[];
    refl->_vertexPluginReturnData = vsPluginRet;
    refl->_fragmentPluginReturnData = fsPluginRet;
    return refl;
}

extern "C" id<MTLFunction> nm_v2_host_test_make_glir_function(id<MTLDevice> device,
                                                              NSData *glirData,
                                                              uint8_t bitcodeType,
                                                              NSString *name,
                                                              MTLFunctionType fnType) {
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = device;
    fn->_name = [name copy] ?: @"__main";
    fn->_functionType = fnType;
    fn->_glirData = nm_v2_extract_contiguous_data(glirData);
    fn->_glirBitcodeType = bitcodeType;
    fn->_glirCompiled = NO;
    return fn;
}

extern "C" uint16_t nm_v2_host_test_texture_layout(id<MTLTexture> tex) {
    return [(id)tex isKindOfClass:[NMV2Texture class]] ? ((NMV2Texture *)tex)->_layout : 0u;
}

extern "C" BOOL nm_v2_host_test_msl_options_supported_inprocess(MTLCompileOptions *options) {
    return nm_v2_msl_options_supported_inprocess(options);
}

extern "C" NSString *nm_v2_host_test_msl_cache_path(NSString *cacheKeyArgs, NSData *sourceUtf8) {
    return nm_v2_msl_cache_path(cacheKeyArgs, sourceUtf8);
}

extern "C" void nm_v2_host_test_iosurface_idle_stats(id<MTLDevice> device,
                                                     uint64_t *outIdleHits,
                                                     uint64_t *outMisses,
                                                     uint64_t *outIdleCount) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st || !st->_ioSurfaceRootCond) return;
    [st->_ioSurfaceRootCond lock];
    if (outIdleHits) *outIdleHits = st->_diagIoSurfaceIdleHits;
    if (outMisses) *outMisses = st->_diagIoSurfaceMisses;
    if (outIdleCount) *outIdleCount = (uint64_t)st->_idleIoSurfaceLru.count;
    [st->_ioSurfaceRootCond unlock];
}

extern "C" uint64_t nm_v2_host_test_texture_iosurface_root_token(id<MTLTexture> tex,
                                                                 uint32_t *outLastSyncedSeed) {
    if (![(id)tex isKindOfClass:[NMV2Texture class]]) return 0ULL;
    NMV2Texture *nt = (NMV2Texture *)tex;
    NMV2IoSurfaceRoot *root = nt->_iosurfaceRoot;
    if (!root) return 0ULL;
    if (outLastSyncedSeed) *outLastSyncedSeed = root->_lastSyncedSeed;
    return root->_res.token_id;
}

extern "C" uint32_t nm_v2_host_test_texture_iosurface_root_access_mask(id<MTLTexture> tex) {
    if (![(id)tex isKindOfClass:[NMV2Texture class]]) return 0u;
    NMV2Texture *nt = (NMV2Texture *)tex;
    NMV2IoSurfaceRoot *root = nt->_iosurfaceRoot;
    return root ? root->_gpuAccessMask : 0u;
}

extern "C" BOOL nm_v2_host_test_has_air_compiler(id<MTLDevice> device) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return NO;
#if NM_V2_HAS_AIR_COMPILER
    BOOL alive = NO;
    NMV2_AIR_COMPILER_LOCK(st) {
        alive = (st->_airCompiler != nullptr);
    }
    return alive;
#else
    return NO;
#endif
}

extern "C" BOOL nm_v2_host_test_touch_air_compiler(id<MTLDevice> device) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return NO;
#if NM_V2_HAS_AIR_COMPILER
    std::shared_ptr<NmAirCompiler> comp = [st _acquireAirCompiler];
    if (!comp) return NO;
    [st _releaseAirCompiler:std::move(comp)];
    return YES;
#else
    return NO;
#endif
}

#if defined(NM_V2_HOST_TEST)
// iceland NMNEXT 0017 (host mock only): the status poll and the mock kernel's status, for the runtime test.
extern "C" int32_t nm_v2_host_test_poll_device_status(id<MTLDevice> device, NmV2DeviceStatus *outStatus) {
    NMV2DeviceState *st = nm_v2_state(device);
    return (st && st->_dev) ? nm_v2_device_poll_status(st->_dev, outStatus) : (int32_t)NM_V2_ERR_INVALID_ARG;
}

extern "C" int32_t nm_v2_host_test_set_kernel_status(id<MTLDevice> device, uint64_t faults, uint64_t suspends) {
    NMV2DeviceState *st = nm_v2_state(device);
    return (st && st->_dev) ? nm_v2_host_mock_set_status(st->_dev, faults, suspends) : (int32_t)NM_V2_ERR_INVALID_ARG;
}
#endif

extern "C" uint64_t nm_v2_host_test_owned_tex_pool_count(id<MTLDevice> device) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return 0ULL;
    uint64_t cnt = 0ULL;
    NMV2_LOCK_RAW(st->_ownedBoPoolLock) {
        cnt = (uint64_t)st->_idleOwnedTexBos.size();
    }
    return cnt;
}

extern "C" uint32_t nm_v2_host_test_texture_hw_sample_count(id<MTLTexture> tex) {
    return [(id)tex isKindOfClass:[NMV2Texture class]] ? nm_v2_tex_hw_sample_count((NMV2Texture *)tex) : 0u;
}

extern "C" BOOL nm_v2_host_test_texture_pack_a740_desc(id<MTLTexture> tex, uint32_t outDwords[16]) {
    if (![(id)tex isKindOfClass:[NMV2Texture class]] || !outDwords) return NO;
    return [(NMV2Texture *)tex _packA740Descriptor:outDwords];
}

extern "C" void nm_v2_host_test_owned_pool_stats(id<MTLDevice> device,
                                                 uint64_t *outHits,
                                                 uint64_t *outMisses,
                                                 uint64_t *outStageAllocs,
                                                 uint64_t *outIdleBufCount) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return;
    if (outHits) *outHits = st->_diagOwnedPoolHits.load(std::memory_order_relaxed);
    if (outMisses) *outMisses = st->_diagOwnedPoolMisses.load(std::memory_order_relaxed);
    if (outStageAllocs) *outStageAllocs = st->_diagStagingBoAllocs.load(std::memory_order_relaxed);
    if (outIdleBufCount) {
        NMV2_LOCK_RAW(st->_ownedBoPoolLock) {
            *outIdleBufCount = (uint64_t)st->_idleOwnedBos.size();
        }
    }
}

extern "C" id<MTLFunction> nm_v2_host_test_make_reflected_fn(id<MTLDevice> device,
                                                             const char *name,
                                                             NSUInteger fnType,
                                                             const uint64_t slotMask[4],
                                                             uint32_t maxSlot,
                                                             BOOL fsUsesDescSet1) {
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = device;
    fn->_name = [NSString stringWithUTF8String:name];
    fn->_functionType = (MTLFunctionType)fnType;
    fn->_hasBindingReflection = YES;
    fn->_hasReflectedSlotMask = (slotMask != nullptr);
    fn->_maxReflectedBindlessSlot = maxSlot;
    fn->_usesDescSet1 = fsUsesDescSet1;
    fn->_usedBufSlotMask = 0x1u;
    if (slotMask) {
        memcpy(fn->_reflectedSlotMask, slotMask, sizeof(fn->_reflectedSlotMask));
    }
    static const uint32_t kNopShader[4] = {0u, 0u, 0u, 0u};
    fn->_ir3Bytecode = [NSData dataWithBytes:kNopShader length:sizeof(kNopShader)];
    fn->_glirCompiled = YES;
    CC_SHA256(name, (CC_LONG)strlen(name), fn->_bitCodeHash);
    return (id<MTLFunction>)fn;
}

extern "C" void nm_v2_host_test_desc_arena_poison_and_read(id<MTLCommandBuffer> cbObj,
                                                           uint8_t **outBase,
                                                           uint64_t *outOffset) {
    if (outBase) *outBase = nullptr;
    if (outOffset) *outOffset = 0ULL;
    if (![(id)cbObj isKindOfClass:[NMV2CommandBuffer class]]) return;
    NMV2CommandBuffer *cb = (NMV2CommandBuffer *)cbObj;
    NMV2_LOCK(cb) {
        if (outBase && cb->_descArenaChunk) {
            *outBase = (uint8_t *)cb->_descArenaChunk->_res.cpu_ptr;
        }
        if (outOffset) {
            *outOffset = cb->_descArenaOffset;
        }
    }
}

extern "C" uint8_t *nm_v2_host_test_poison_shared_desc_arena(id<MTLDevice> device,
                                                             uint8_t fillByte,
                                                             uint64_t *outCurOffset) {
    if (outCurOffset) *outCurOffset = 0ULL;
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return nullptr;
    uint8_t *base = nullptr;
    NMV2_LOCK(st) {
        if (st->_sharedDescArenaChunk && st->_sharedDescArenaChunk->_res.cpu_ptr) {
            const size_t sz = (size_t)st->_sharedDescArenaChunk->_res.size_bytes;
            const size_t cur = (size_t)st->_sharedDescArenaOffset;
            base = (uint8_t *)st->_sharedDescArenaChunk->_res.cpu_ptr;
            if (outCurOffset) *outCurOffset = (uint64_t)cur;
            if (cur < sz) {
                memset(base + cur, fillByte, sz - cur);
            }
        }
    }
    return base;
}

// iceland PRST (0037): the pool re-init counters, and a texture's own BO through the CPU (owned textures only).
extern "C" void nm_v2_host_test_pool_reinit_stats(id<MTLDevice> device, uint64_t *outN, uint64_t *outUbwc,
                                                  uint64_t *outBytes, uint64_t *outStale) {
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return;
    if (outN) *outN = st->_diagPoolReinitN.load(std::memory_order_relaxed);
    if (outUbwc) *outUbwc = st->_diagPoolReinitUbwc.load(std::memory_order_relaxed);
    if (outBytes) *outBytes = st->_diagPoolReinitBytes.load(std::memory_order_relaxed);
    if (outStale) *outStale = st->_diagPoolStaleN.load(std::memory_order_relaxed);
}

extern "C" void *nm_v2_host_test_texture_bo_bytes(id<MTLTexture> tex, uint64_t *outLen) {
    if (outLen) *outLen = 0ULL;
    if (![(id)tex isKindOfClass:[NMV2Texture class]]) return nullptr;
    NMV2Texture *t = (NMV2Texture *)tex;
    if (!t->_res.cpu_ptr || t->_ownedPoolAllocBytes == 0ULL) return nullptr;
    const uint64_t len = (t->_res.size_bytes != 0ULL && t->_res.size_bytes < t->_ownedPoolAllocBytes)
        ? t->_res.size_bytes
        : t->_ownedPoolAllocBytes;
    if (outLen) *outLen = len;
    return t->_res.cpu_ptr;
}

// iceland NMX (0039): the render-encoder barrier counters (A840 only) and the drain switch as this process reads it.
extern "C" void nm_v2_host_test_rb_drain_stats(uint64_t *outBarriers, uint64_t *outRt, BOOL *outOn) {
    if (outBarriers) *outBarriers = g_nmv2RbBarriers.load(std::memory_order_relaxed);
    if (outRt) *outRt = g_nmv2RbRtBarriers.load(std::memory_order_relaxed);
    if (outOn) *outOn = nm_v2_rb_drain_enabled() ? YES : NO;
}

// iceland NMX (0040): the seal counters and the switch as this process reads it.
extern "C" void nm_v2_host_test_seal_writes_stats(uint64_t *outSeals, uint64_t *outUboWaits, uint64_t *outRsCommit,
                                                  BOOL *outOn) {
    if (outSeals) *outSeals = g_nmv2SealPasses.load(std::memory_order_relaxed);
    if (outUboWaits) *outUboWaits = g_nmv2SealUboWaits.load(std::memory_order_relaxed);
    if (outRsCommit) *outRsCommit = g_nmv2SealRsCommit.load(std::memory_order_relaxed);
    if (outOn) *outOn = nm_v2_seal_writes_enabled() ? YES : NO;
}
// iceland A740ALIGN (0043): mid-CB signal routing counters and the switch.
extern "C" void nm_v2_host_test_signal_fifo_stats(uint64_t *outRouted, uint64_t *outDirect, BOOL *outOn) {
    if (outRouted) *outRouted = g_nmv2SignalFifoRouted.load(std::memory_order_relaxed);
    if (outDirect) *outDirect = g_nmv2SignalFifoDirect.load(std::memory_order_relaxed);
    if (outOn) *outOn = nm_v2_signal_fifo_enabled() ? YES : NO;
}
#pragma GCC visibility pop
#endif

#pragma clang diagnostic pop
