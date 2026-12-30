// SPDX-License-Identifier: MIT
// NMV2Internal.h — Shared internal types, @interface declarations, and cross-TU prototypes.
// Layer 2 in header DAG: Layer 0 -> NMV2Config.h -> NMV2Internal.h -> NMV2HotInline.h -> *.mm.

#pragma once

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#pragma clang diagnostic ignored "-Wnullability-completeness-on-arrays"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
extern "C" uint32_t IOSurfaceGetCompressionTypeOfPlane(IOSurfaceRef buffer, size_t planeIndex);
#include <CommonCrypto/CommonDigest.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_policy.h>
#include <malloc/malloc.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string>
#include <string.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>
#include "NMV2Config.h"
#include "nm_border_color.h"
#import "NMV2StagingPool.h"
#import "NMV2Reflection.h"
#include "RenderByteRange.h"

#include "NativeMetalV2FFI.h"
#include "native_metal/command_batch.h"
#include "native_metal/resource_contract.h"
#include "../../cpp/pm4-a740/include/pm4_a740/descriptors_a740.h"
#include "Scanout.h"
#include "TransferRows.h"
#include "NMV2VertexOffsetShift.h"
#include "../../cpp/pm4-a740/include/pm4_a740/pm4_a740_cabi.h"
#include "../../cpp/pm4-a8xx/include/pm4_a8xx/descriptors_a8xx.h"
#include "../../cpp/pm4-a8xx/include/pm4_a8xx/pm4_a8xx_cabi.h"

#include "XR10.h"
#include "PipelineKey.h"
#include "Tessellation.h"
#include "DescriptorPair.h"
#include "SlicePrefix.h"
#include "GpuTimes.h"
#include <mach/mach_time.h>

// Shared chip id for bindless descriptor packing (defined in NativeAdrenoMetalV2.mm)
NMV2_PRIVATE extern std::atomic<uint32_t> g_nmv2DescChipId;
static inline uint32_t nm_v2_desc_chip(void) { return g_nmv2DescChipId.load(std::memory_order_relaxed); }
static inline uint32_t nm_v2_f32_bits(double v) {
    float f = (float)v;
    uint32_t u = 0;
    memcpy(&u, &f, sizeof(u));
    return u;
}

struct NMV2Lock {
    os_unfair_lock unfair;
    std::atomic<uintptr_t> owner;
    uint32_t depth;
};

struct NMV2UnfairGuard {
    NMV2Lock *lk;
    explicit NMV2UnfairGuard(NMV2Lock *l) noexcept : lk(l) {
        if (!lk) return;
        const uintptr_t tid = (uintptr_t)pthread_self();
        if (lk->owner.load(std::memory_order_relaxed) == tid) {
            lk->depth += 1u;
            return;
        }
        os_unfair_lock_lock(&lk->unfair);
        lk->owner.store(tid, std::memory_order_relaxed);
        lk->depth = 1u;
    }
    ~NMV2UnfairGuard() noexcept {
        if (!lk) return;
        if (--lk->depth == 0u) {
            lk->owner.store(0u, std::memory_order_relaxed);
            os_unfair_lock_unlock(&lk->unfair);
        }
    }
    NMV2UnfairGuard(const NMV2UnfairGuard &) = delete;
    NMV2UnfairGuard &operator=(const NMV2UnfairGuard &) = delete;
};
#define NMV2_CAT_IMPL(a, b) a##b
#define NMV2_CAT(a, b) NMV2_CAT_IMPL(a, b)
#define NMV2_LOCK(ptr) if (NMV2UnfairGuard NMV2_CAT(_nmv2_lk_, __LINE__){(ptr) ? &(ptr)->_lock : nullptr}; true)
#define NMV2_LOCK_RAW(lockRef) if (NMV2UnfairGuard NMV2_CAT(_nmv2_lk_, __LINE__){&(lockRef)}; true)
// ============================================================================
// Real-time executors for WindowServer submit and completion work
// ============================================================================
// WindowServer's compositor threads run with a real-time (Mach time-constraint or fixed-priority) policy,
// while libdispatch worker threads top out at QOS_CLASS_USER_INTERACTIVE. When submit or completion work for
// such a thread runs on a dispatch queue, the compositor waits (waitUntilScheduled / waitUntilCompleted /
// completion handlers) on a thread that every user-interactive thread in the system competes with. The
// executors below run that work on dedicated threads that take on the compositor's policy instead.

// The kernel's compare-and-wait on a 32-bit word and its wake (xnu bsd/sys/ulock.h).
extern "C" int __ulock_wait(uint32_t operation, void *addr, uint64_t value, uint32_t timeout_us);
extern "C" int __ulock_wake(uint32_t operation, void *addr, uint64_t wake_value);

namespace nm_v2_rt_sync {

// ChangeWord is adapted from drivers/TegraGM20BMetal/word_wait.h of brunostjohn/ios-on-switch-lmao
// (commit 2f29f78ff), which is SPDX-License-Identifier: MIT.
//
// A change others wait for with no lock: the changer bumps the word after its change and wakes only when
// someone waits; a waiter reads the word before it checks and sleeps only while the word still reads that
// value (each side stores before it loads the other's: seq_cst), so no change is slept through.
class ChangeWord {
public:
    void changed() noexcept {
        word_.fetch_add(1u);
        if (waiters_.load() != 0u) {
            (void)__ulock_wake(kCompareAndWait | kWakeAll | kNoErrno, &word_, 0);
        }
    }

    template <typename Done>
    void waitFor(Done &&done) noexcept {
        waiters_.fetch_add(1u);
        for (;;) {
            const uint32_t seen = word_.load();
            if (done()) break;
            (void)__ulock_wait(kCompareAndWait | kNoErrno, &word_, seen, 0);
        }
        waiters_.fetch_sub(1u, std::memory_order_relaxed);
    }

private:
    static constexpr uint32_t kCompareAndWait = 1u, kWakeAll = 0x100u, kNoErrno = 0x1000000u;
    std::atomic<uint32_t> word_{0}, waiters_{0};
};

// A thread's real-time scheduling policy, ordered by preference: Mach time-constraint, then Mach fixed
// priority (non-timeshare + precedence; POSIX SCHED_FIFO/SCHED_RR threads report this too).
struct ThreadRtPolicy {
    enum Kind : uint32_t { kNone = 0u, kFixed = 1u, kTimeConstraint = 2u };
    Kind kind = kNone;
    thread_time_constraint_policy_data_t timeConstraint{};
    thread_precedence_policy_data_t precedence{};
};

// pthread_mach_thread_np() returns the thread's own port name without creating a send right, so unlike
// mach_thread_self() there is nothing to deallocate.
static ThreadRtPolicy currentThreadRtPolicy() noexcept {
    ThreadRtPolicy p{};
    const thread_t self = pthread_mach_thread_np(pthread_self());
    if (self == MACH_PORT_NULL) return p;
    thread_time_constraint_policy_data_t tc{};
    mach_msg_type_number_t count = THREAD_TIME_CONSTRAINT_POLICY_COUNT;
    boolean_t isDefault = FALSE;
    if (thread_policy_get(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&tc, &count, &isDefault) ==
            KERN_SUCCESS &&
        !isDefault && tc.period != 0u && tc.computation != 0u) {
        p.kind = ThreadRtPolicy::kTimeConstraint;
        p.timeConstraint = tc;
        return p;
    }
    thread_extended_policy_data_t ext{};
    count = THREAD_EXTENDED_POLICY_COUNT;
    isDefault = FALSE;
    if (thread_policy_get(self, THREAD_EXTENDED_POLICY, (thread_policy_t)&ext, &count, &isDefault) ==
            KERN_SUCCESS &&
        !ext.timeshare) {
        thread_precedence_policy_data_t prec{};
        count = THREAD_PRECEDENCE_POLICY_COUNT;
        isDefault = FALSE;
        if (thread_policy_get(self, THREAD_PRECEDENCE_POLICY, (thread_policy_t)&prec, &count, &isDefault) ==
            KERN_SUCCESS) {
            p.kind = ThreadRtPolicy::kFixed;
            p.precedence = prec;
        }
    }
    return p;
}

static bool applyToCurrentThread(const ThreadRtPolicy &p) noexcept {
    const thread_t self = pthread_mach_thread_np(pthread_self());
    if (self == MACH_PORT_NULL) return false;
    if (p.kind == ThreadRtPolicy::kTimeConstraint) {
        thread_time_constraint_policy_data_t tc = p.timeConstraint;
        return thread_policy_set(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&tc,
                                 THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
    }
    if (p.kind == ThreadRtPolicy::kFixed) {
        thread_extended_policy_data_t ext{};
        ext.timeshare = FALSE;
        if (thread_policy_set(self, THREAD_EXTENDED_POLICY, (thread_policy_t)&ext, THREAD_EXTENDED_POLICY_COUNT) !=
            KERN_SUCCESS) {
            return false;
        }
        thread_precedence_policy_data_t prec = p.precedence;
        (void)thread_policy_set(self, THREAD_PRECEDENCE_POLICY, (thread_policy_t)&prec,
                                THREAD_PRECEDENCE_POLICY_COUNT);
        return true;
    }
    return false;
}

// FIFO executor on its own pthread (started at QOS_CLASS_USER_INTERACTIVE). The first time a thread with a
// stronger real-time policy than the executor has enqueues work, the executor thread switches to that
// policy before it runs its next block, so blocks enqueued by WindowServer's compositor run at the
// compositor's priority. Idle, the thread sleeps on a ChangeWord.
class RealtimeExecutor : public std::enable_shared_from_this<RealtimeExecutor> {
public:
    static std::shared_ptr<RealtimeExecutor> create(
        const char *name,
        bool adoptRtPolicy = true,
        qos_class_t qos = QOS_CLASS_USER_INTERACTIVE) {
        std::shared_ptr<RealtimeExecutor> e(new RealtimeExecutor(name, adoptRtPolicy, qos));
        if (!e->start()) return nullptr;
        return e;
    }

    void enqueue(dispatch_block_t block) {
        if (!block) return;
        dispatch_block_t copied = [block copy];
        // Sample the caller's policy only for RT executors until offered a time-constraint one.
        // Cache per calling thread once an RT policy is observed (or after 4 probes for normal
        // threads) so WindowServer does not issue up to 3 thread_policy_get Mach RPCs on every
        // submit/completion enqueue. NM_A830_RT_POLICY_CACHE=0 / NM_A840_RT_POLICY_CACHE=0 opts out.
        ThreadRtPolicy callerPolicy{};
        if (adoptRtPolicy_ &&
            offeredKind_.load(std::memory_order_acquire) < ThreadRtPolicy::kTimeConstraint) {
            if (nm_v2_config()->rt_policy_cache) {
                thread_local uint8_t sPolicyProbes = 0;
                thread_local ThreadRtPolicy sCachedPolicy{};
                if (sCachedPolicy.kind == ThreadRtPolicy::kNone && sPolicyProbes < 4) {
                    sCachedPolicy = currentThreadRtPolicy();
                    ++sPolicyProbes;
                }
                callerPolicy = sCachedPolicy;
            } else {
                callerPolicy = currentThreadRtPolicy();
            }
        }
        NMV2_LOCK_RAW(lock_) {
            if (stopping_) return;
            if (adoptRtPolicy_ && callerPolicy.kind > offered_.kind) {
                offered_ = callerPolicy;
                offeredKind_.store(callerPolicy.kind, std::memory_order_release);
            }
            tasks_.push_back(copied);
        }
        wake_.changed();
    }

    bool isCurrentThread() const noexcept {
        return pthread_equal(pthread_self(), thread_) != 0;
    }

    ThreadRtPolicy::Kind adoptedKind() const noexcept {
        return (ThreadRtPolicy::Kind)adoptedKind_.load(std::memory_order_acquire);
    }

    // Lets the thread exit once its queue is empty. Called by the owner's -dealloc; blocks hold strong
    // references to their owners, so the queue is already empty unless the owner is released by the block
    // running now, in which case the thread finishes that block and exits.
    void stop() noexcept {
        NMV2_LOCK_RAW(lock_) {
            stopping_ = true;
        }
        wake_.changed();
    }

private:
    explicit RealtimeExecutor(const char *name, bool adoptRtPolicy, qos_class_t qos)
        : name_(name ? name : "nmv2-realtime-executor"),
          adoptRtPolicy_(adoptRtPolicy),
          qos_(qos) {}

    bool start() {
        pthread_attr_t attr;
        if (pthread_attr_init(&attr) != 0) return false;
        (void)pthread_attr_set_qos_class_np(&attr, qos_, 0);
        (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        // The thread keeps the executor alive until it exits.
        auto *self = new std::shared_ptr<RealtimeExecutor>(shared_from_this());
        const int rc = pthread_create(&thread_, &attr, &RealtimeExecutor::threadMain, self);
        (void)pthread_attr_destroy(&attr);
        if (rc != 0) {
            delete self;
            return false;
        }
        return true;
    }

    static void *threadMain(void *arg) {
        std::shared_ptr<RealtimeExecutor> self = std::move(*static_cast<std::shared_ptr<RealtimeExecutor> *>(arg));
        delete static_cast<std::shared_ptr<RealtimeExecutor> *>(arg);
        pthread_setname_np(self->name_.c_str());
        self->run();
        return nullptr;
    }

    void run() {
        uint32_t attemptedKind = ThreadRtPolicy::kNone;
        for (;;) {
            dispatch_block_t task = nil;
            ThreadRtPolicy toApply{};
            bool done = false;
            wake_.waitFor([&]() -> bool {
                NMV2_LOCK_RAW(lock_) {
                    return !tasks_.empty() || stopping_;
                }
            });
            NMV2_LOCK_RAW(lock_) {
                if (!tasks_.empty()) {
                    task = tasks_.front();
                    tasks_.pop_front();
                    if (offered_.kind > attemptedKind) toApply = offered_;
                } else {
                    done = stopping_;
                }
            }
            if (done) break;
            if (!task) continue;
            if (adoptRtPolicy_ && toApply.kind > attemptedKind) {
                attemptedKind = toApply.kind;
                if (applyToCurrentThread(toApply)) adoptedKind_.store(toApply.kind, std::memory_order_release);
            }
            @autoreleasepool {
                task();
                task = nil;
            }
        }
    }

    std::string name_;
    bool adoptRtPolicy_{true};
    qos_class_t qos_{QOS_CLASS_USER_INTERACTIVE};
    pthread_t thread_{};
    NMV2Lock lock_{};
    std::deque<dispatch_block_t> tasks_;
    bool stopping_ = false;
    ThreadRtPolicy offered_{};
    std::atomic<uint32_t> offeredKind_{ThreadRtPolicy::kNone};
    std::atomic<uint32_t> adoptedKind_{ThreadRtPolicy::kNone};
    ChangeWord wake_;
};

} // namespace nm_v2_rt_sync

// Submit and completion work runs on nm_v2_rt_sync::RealtimeExecutor threads in WindowServer.
// NM_V2_REALTIME_EXECUTORS=1 / =0 forces them on / off for a process (read when a device is created).
static inline BOOL nm_v2_use_realtime_executors(void) {
    const int8_t env = nm_v2_config_realtime_executors_env();
    if (env >= 0) return env ? YES : NO;
    const char *prog = getprogname();
    return (prog && strcmp(prog, "WindowServer") == 0) ? YES : NO;
}

// Adreno 750 shares a single FIFO CP ring across WindowServer and background Metal compute apps
// (e.g. llama.cpp flash-attention dispatches or heavy game shader/scene batches that can exceed 5s).
// A premature fence-wait timeout marks direct IOSurface ranges permanently faulted for the lifetime
// of WindowServer, so allow 30s before treating an unretired fence as a genuine GPU hang.
static constexpr uint64_t kNMV2FenceWaitTimeoutNs = 30000000000ULL;

static inline uint64_t nm_v2_fence_wait_timeout_ns(void) {
    const uint64_t t = nm_v2_cfg()->fence_wait_timeout_ns;
    return t ? t : kNMV2FenceWaitTimeoutNs;
}

#if !defined(NM_V2_NO_AIR_COMPILER) && __has_include("../../cpp/air-to-nir/include/air_to_nir/air_to_nir_cabi.h")
#define NM_V2_HAS_AIR_COMPILER 1
#include "../../cpp/air-to-nir/include/air_to_nir/air_to_nir_cabi.h"
#if __has_include("../../cpp/air-to-nir/include/air_to_nir/air_cache_cabi.h")
#define NM_V2_HAS_AIR_CACHE 1
#include "../../cpp/air-to-nir/include/air_to_nir/air_cache_cabi.h"
#else
#define NM_V2_HAS_AIR_CACHE 0
#endif
#else
#define NM_V2_HAS_AIR_COMPILER 0
#define NM_V2_HAS_AIR_CACHE 0
#endif

// Reflection-table types (NmAirInspectedReflection) are needed to turn AIR argument metadata into Metal
// reflection objects.
#if NM_V2_HAS_AIR_COMPILER
#define NM_V2_HAS_AIR_REFLECTION_TYPES 1
#elif defined(NM_V2_HOST_TEST) && __has_include("../../cpp/air-to-nir/include/air_to_nir/air_to_nir_cabi.h")
#include "../../cpp/air-to-nir/include/air_to_nir/air_to_nir_cabi.h"
#define NM_V2_HAS_AIR_REFLECTION_TYPES 1
#else
#define NM_V2_HAS_AIR_REFLECTION_TYPES 0
#endif

#if NM_V2_HAS_AIR_CACHE || NM_V2_HAS_AIR_COMPILER || defined(NM_V2_HOST_TEST)
NMV2_PRIVATE BOOL nm_v2_log_cache_enabled(void);
NMV2_PRIVATE BOOL nm_v2_probe_writable_dir(NSFileManager *fm, NSString *dir, const char *metalFilePrefix);
NMV2_PRIVATE NSString *nm_v2_pick_writable_cache_dir(NSString *subName,
                                                     const char *metalFilePrefix,
                                                     BOOL *outUsedMetalSandboxNaming);
NMV2_PRIVATE bool nm_v2_disk_cache_off_by_boot_word(void);
NMV2_PRIVATE bool nm_v2_disk_cache_disabled(void);
#endif
#if NM_V2_HAS_AIR_CACHE
NMV2_PRIVATE const char *nm_v2_air_cache_dir(void);
NMV2_PRIVATE const char *nm_v2_system_air_cache_dir(void);
#endif

static inline BOOL nm_v2_is_depth_stencil_format(uint16_t fmt) {
    return fmt == NM_FMT_DEPTH16_UNORM ||
           fmt == NM_FMT_DEPTH32_FLOAT ||
           fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8 ||
           fmt == NM_FMT_DEPTH24_STENCIL8 ||
           fmt == NM_FMT_STENCIL8;
}

static inline BOOL nm_v2_is_depth_ubwc_format(uint16_t fmt) {
    return fmt == NM_FMT_DEPTH16_UNORM || fmt == NM_FMT_DEPTH32_FLOAT;
}

static inline BOOL nm_v2_is_uint_format(uint16_t fmt) {
    switch (fmt) {
        case NM_FMT_R8_UINT:
        case NM_FMT_R16_UINT:
        case NM_FMT_R32_UINT:
        case NM_FMT_RG8_UINT:
        case NM_FMT_RG16_UINT:
        case NM_FMT_RG32_UINT:
        case NM_FMT_RGBA8_UINT:
        case NM_FMT_RGB10A2_UINT:
        case NM_FMT_RGBA16_UINT:
        case NM_FMT_RGBA32_UINT:
            return YES;
        default:
            return NO;
    }
}

static inline BOOL nm_v2_is_sint_format(uint16_t fmt) {
    switch (fmt) {
        case NM_FMT_R8_SINT:
        case NM_FMT_R16_SINT:
        case NM_FMT_R32_SINT:
        case NM_FMT_RG8_SINT:
        case NM_FMT_RG16_SINT:
        case NM_FMT_RG32_SINT:
        case NM_FMT_RGBA8_SINT:
        case NM_FMT_RGBA16_SINT:
        case NM_FMT_RGBA32_SINT:
            return YES;
        default:
            return NO;
    }
}

static inline uint32_t nm_v2_pack_clear_channel(uint16_t fmt, double v) {
    if (nm_v2_is_uint_format(fmt)) {
        if (v <= 0.0) return 0u;
        if (v >= 4294967295.0) return 0xFFFFFFFFu;
        return (uint32_t)v;
    }
    if (nm_v2_is_sint_format(fmt)) {
        if (v <= -2147483648.0) return (uint32_t)INT32_MIN;
        if (v >= 2147483647.0) return (uint32_t)INT32_MAX;
        return (uint32_t)(int32_t)v;
    }
    return nm_v2_f32_bits(v);
}

static inline int nm_v2_volatile_backing_purge_env(void) {
    return (int)nm_v2_cfg()->volatile_purge_env;
}
static inline BOOL nm_v2_volatile_backing_purge_enabled(uint32_t chip_id) {
    const int e = nm_v2_volatile_backing_purge_env();
    if (e >= 0) return e ? YES : NO;
    return (nm_chip_is_gen8(chip_id) != 0) ? YES : NO;
}

// iceland A840 feature switches (Batch 1): each feature is ON by default only on gen8
// (A830/A840, nm_chip_is_gen8) and =0 turns it off; on A7XX every feature stays off exactly
// as before, whatever the variable says. Parsed once in NMV2Config (-1 = unset).
#define NM_V2_A840_FEATURE_CFG(NAME, FIELD)                                                   \
    static inline int nm_v2_a840_##NAME##_env(void) {                                         \
        return (int)nm_v2_cfg()->FIELD;                                                       \
    }                                                                                         \
    static inline BOOL nm_v2_a840_##NAME##_enabled(uint32_t chip_id) {                        \
        if (nm_chip_is_gen8(chip_id) == 0) return NO;                                         \
        return nm_v2_a840_##NAME##_env() != 0 ? YES : NO;                                     \
    }
NM_V2_A840_FEATURE_CFG(d24s8, a840_d24s8_env)
NM_V2_A840_FEATURE_CFG(astc, a840_astc_env)
NM_V2_A840_FEATURE_CFG(etc2, a840_etc2_env)
NM_V2_A840_FEATURE_CFG(xr10, a840_xr10_env)
NM_V2_A840_FEATURE_CFG(ubwc_depth, a840_ubwc_depth_env)
NM_V2_A840_FEATURE_CFG(ubwc_tex, a840_ubwc_tex_env)
// Shared render-target (and depth/stencil) textures may take UBWC 4.0 on gen8 (A830/A840)
// instead of being forced linear; replaceRegion:/getBytes: stage through GPU blit (iceland 0081).
// NM_A840_SHARED_UBWC=0 or NM_A830_SHARED_UBWC=0 restores forced-linear creation gates.
NM_V2_A840_FEATURE_CFG(shared_ubwc_40, a840_shared_ubwc_40_env)
NM_V2_A840_FEATURE_CFG(shared_ubwc_30, a840_shared_ubwc_30_env)
static inline BOOL nm_v2_a840_shared_ubwc_enabled(uint32_t chip_id) {
    if (nm_chip_is_gen8(chip_id) == 0) return NO;
    if (chip_id == NM_ADRENO830_CHIP_ID) {
        const int8_t rt_env = nm_v2_cfg()->a830_shared_rt_ubwc_env;
        if (rt_env >= 0) return rt_env ? YES : NO;
    }
    return nm_v2_a840_shared_ubwc_40_enabled(chip_id) && nm_v2_a840_shared_ubwc_30_enabled(chip_id);
}
// iceland NMF2 (Batch 2): on A830, default OFF because Adreno cannot do 8x MSAA on 64bpp
// RGBA16Float which Metal requires when supportsTextureSampleCount:8 is YES. Opt-in via NM_A840_MSAA8=1.
static inline BOOL nm_v2_a840_msaa8_enabled(uint32_t chip_id) {
    if (nm_chip_is_gen8(chip_id) == 0) return NO;
    const int8_t e = nm_v2_config_a840_msaa8_env();
    if (e >= 0) return e ? YES : NO;
    return (chip_id == NM_ADRENO840_CHIP_ID) ? YES : NO;
}
// iceland NMF3 (Batch 3): YUV answers, the working-set cap and the custom border colour, same
// read-once pattern (on by default on gen8, =0 restores the answers/behaviour at 24f03b2).
NM_V2_A840_FEATURE_CFG(yuv, a840_yuv_env)
NM_V2_A840_FEATURE_CFG(workingset, a840_workingset_env)
NM_V2_A840_FEATURE_CFG(border, a840_border_env)
#undef NM_V2_A840_FEATURE_CFG

// iceland NMF2 (NM_A840_MSAA8): 1/2/4 always; 8 only on gen8 with the switch on and only for
// formats of at most 64bpp (Mesa tu_formats.cc:654-657: CHIP >= A7XX and blocksizebits <= 64;
// NM keeps A7XX at 1/2/4 exactly as before).
static inline BOOL nm_v2_a840_sample_count_allowed(uint32_t chip_id, uint16_t fmt, NSUInteger req) {
    if (req == 1 || req == 2 || req == 4) return YES;
    if (req == 8 && nm_v2_a840_msaa8_enabled(chip_id)) {
        const uint32_t bpp = nm_v2_bytes_per_pixel(fmt);
        return (bpp != 0u && bpp <= 8u) ? YES : NO;
    }
    return NO;
}

// Format classifiers for the gated A840 features above (the NM_FMT values are the MTL numbers
// for the ASTC/ETC2/XR10/Depth24 families; see nm_v2_map_mtl_pixel_format in the Rust FFI).
static inline BOOL nm_v2_is_astc_format(uint16_t fmt) {
    switch (fmt) {
        case NM_FMT_ASTC_4x4_SRGB:
        case NM_FMT_ASTC_5x4_SRGB:
        case NM_FMT_ASTC_5x5_SRGB:
        case NM_FMT_ASTC_6x5_SRGB:
        case NM_FMT_ASTC_6x6_SRGB:
        case NM_FMT_ASTC_8x5_SRGB:
        case NM_FMT_ASTC_8x6_SRGB:
        case NM_FMT_ASTC_8x8_SRGB:
        case NM_FMT_ASTC_10x5_SRGB:
        case NM_FMT_ASTC_10x6_SRGB:
        case NM_FMT_ASTC_10x8_SRGB:
        case NM_FMT_ASTC_10x10_SRGB:
        case NM_FMT_ASTC_12x10_SRGB:
        case NM_FMT_ASTC_12x12_SRGB:
        case NM_FMT_ASTC_4x4_LDR:
        case NM_FMT_ASTC_5x4_LDR:
        case NM_FMT_ASTC_5x5_LDR:
        case NM_FMT_ASTC_6x5_LDR:
        case NM_FMT_ASTC_6x6_LDR:
        case NM_FMT_ASTC_8x5_LDR:
        case NM_FMT_ASTC_8x6_LDR:
        case NM_FMT_ASTC_8x8_LDR:
        case NM_FMT_ASTC_10x5_LDR:
        case NM_FMT_ASTC_10x6_LDR:
        case NM_FMT_ASTC_10x8_LDR:
        case NM_FMT_ASTC_10x10_LDR:
        case NM_FMT_ASTC_12x10_LDR:
        case NM_FMT_ASTC_12x12_LDR:
        case NM_FMT_ASTC_4x4_HDR:
        case NM_FMT_ASTC_5x4_HDR:
        case NM_FMT_ASTC_5x5_HDR:
        case NM_FMT_ASTC_6x5_HDR:
        case NM_FMT_ASTC_6x6_HDR:
        case NM_FMT_ASTC_8x5_HDR:
        case NM_FMT_ASTC_8x6_HDR:
        case NM_FMT_ASTC_8x8_HDR:
        case NM_FMT_ASTC_10x5_HDR:
        case NM_FMT_ASTC_10x6_HDR:
        case NM_FMT_ASTC_10x8_HDR:
        case NM_FMT_ASTC_10x10_HDR:
        case NM_FMT_ASTC_12x10_HDR:
        case NM_FMT_ASTC_12x12_HDR:
            return YES;
        default:
            return NO;
    }
}

static inline BOOL nm_v2_is_etc2_format(uint16_t fmt) {
    switch (fmt) {
        case NM_FMT_EAC_R11_UNORM:
        case NM_FMT_EAC_R11_SNORM:
        case NM_FMT_ETC2_RGB8:
        case NM_FMT_ETC2_RGB8_SRGB:
        case NM_FMT_ETC2_RGB8A1:
        case NM_FMT_ETC2_RGB8A1_SRGB:
        case NM_FMT_EAC_RG11_UNORM:
        case NM_FMT_EAC_RG11_SNORM:
        case NM_FMT_EAC_RGBA8:
        case NM_FMT_EAC_RGBA8_SRGB:
            return YES;
        default:
            return NO;
    }
}

static inline BOOL nm_v2_is_xr10_format(uint16_t fmt) {
    return fmt == NM_FMT_BGR10_XR_UNORM || fmt == NM_FMT_BGR10_XR_SRGB ||
           fmt == NM_FMT_BGRA10_XR_UNORM || fmt == NM_FMT_BGRA10_XR_SRGB;
}

// Creation gate for the Batch-1 feature formats: each needs its gen8 switch on; every other
// format (and every A7XX texture) behaves exactly as before.
static inline BOOL nm_v2_a840_format_allowed(uint32_t chip_id, uint16_t fmt) {
    if (fmt == NM_FMT_DEPTH24_STENCIL8) return nm_v2_a840_d24s8_enabled(chip_id);
    if (nm_v2_is_astc_format(fmt)) return nm_v2_a840_astc_enabled(chip_id);
    if (nm_v2_is_etc2_format(fmt)) return nm_v2_a840_etc2_enabled(chip_id);
    if (nm_v2_is_xr10_format(fmt)) return nm_v2_a840_xr10_enabled(chip_id);
    return YES;
}

static inline BOOL nm_v2_desc_page_align_enabled(void) {
    return nm_v2_config()->desc_page_align ? YES : NO;
}

static inline BOOL nm_v2_disable_bindless_skip(void) {
    return nm_v2_config()->disable_bindless_skip ? YES : NO;
}

static inline BOOL nm_v2_disable_multi_draw(void) {
    return nm_v2_config()->disable_multi_draw ? YES : NO;
}

// R7 Fix 1: Opt-in NATIVE_METAL_SINGLE_SAMPLE=1 lowers 2x/4x MSAA backing/PSOs/passes to 1x.
// Default NO on OPD2404 / Adreno 750 so native 2x/4x MSAA, heap MSAA layouts, and MSAA texture
// copies preserve exact sample counts without single-sample lowering mismatches.
// iceland NMUP7 (0053): bd92010 turned this default from on (f884d7e) to off on every chip. The A840 has
// run with single-sample lowering on since f884d7e, so on gen8 it stays on when the variable is not set;
// NATIVE_METAL_SINGLE_SAMPLE=0 turns it off there (real 2x/4x MSAA). Other chips keep upstream's opt-in.
// Read on every call, as upstream does (the runtime test changes it between parts).
static inline BOOL nm_v2_single_sample_enabled(uint32_t chip_id) {
    const int8_t env = nm_v2_config_single_sample_env();
    if (env < 0) return (chip_id == NM_ADRENO840_CHIP_ID) ? YES : NO;
    return env ? YES : NO;
}
static inline NSUInteger nm_v2_effective_sample_count(NSUInteger requested, uint32_t chip_id) {
    const NSUInteger s = requested ? requested : 1;
    return (nm_v2_single_sample_enabled(chip_id) && s > 1) ? 1 : s;
}
static inline NSUInteger nm_v2_total_slices_for_desc(MTLTextureDescriptor *desc) {
    if (!desc) return 1;
    const NSUInteger arr = desc.arrayLength ? desc.arrayLength : 1;
    const NSUInteger faces =
        (desc.textureType == MTLTextureTypeCube || desc.textureType == MTLTextureTypeCubeArray) ? 6 : 1;
    return arr * faces;
}

// Adreno 740 GMEM `CCU_RESOLVE` transfers whole 16x4 blocks (`attachment_safe_for_fast_gmem_resolve_msaa`).
// Owned linear MSAA and RenderTarget textures must pad backing slice height up to a 4-row multiple so
// `res.size_bytes >= bpr * align_up(height, 4)` holds while logical `desc.height` stays untouched.
static inline BOOL nm_v2_needs_gmem_height_padding(MTLTextureDescriptor *desc, NSUInteger sampleCount) {
    return (sampleCount > 1) || (desc && ((desc.usage & MTLTextureUsageRenderTarget) != 0));
}

static inline uint64_t nm_v2_linear_alloc_height(MTLTextureDescriptor *desc, NSUInteger sampleCount) {
    const uint64_t h = desc ? (uint64_t)desc.height : 0ULL;
    if (h == 0ULL || !nm_v2_needs_gmem_height_padding(desc, sampleCount)) {
        return h;
    }
    if (h > UINT64_MAX - 3ULL) {
        return 0ULL;
    }
    return (h + 3ULL) & ~3ULL;
}

#ifdef NM_V2_HOST_TEST
static constexpr BOOL kNMV2AllowNullAcceleratorPort = YES;
#else
static constexpr BOOL kNMV2AllowNullAcceleratorPort = NO;
#endif

struct NMV2FormatBlockInfo {
    uint32_t blockW;
    uint32_t blockH;
    uint32_t bytesPerBlock;
    BOOL isCompressed;
};

static inline BOOL nm_v2_get_format_block_info(uint16_t fmt, NMV2FormatBlockInfo *out) {
    if (!out) return NO;
    uint32_t bw = 0u, bh = 0u, bpb = 0u;
    if (nm_v2_format_block_info(fmt, &bw, &bh, &bpb) == 0u || bw == 0u || bh == 0u || bpb == 0u) {
        return NO;
    }
    out->blockW = bw;
    out->blockH = bh;
    out->bytesPerBlock = bpb;
    out->isCompressed = (bw > 1u || bh > 1u);
    return YES;
}

static inline NSString *nm_v2_hex16(const uint8_t digest[16]) {
    char buf[33];
    static const char kHex[] = "0123456789abcdef";
    for (int i = 0; i < 16; ++i) {
        buf[i * 2] = kHex[(digest[i] >> 4) & 0xFu];
        buf[i * 2 + 1] = kHex[digest[i] & 0xFu];
    }
    buf[32] = '\0';
    return [NSString stringWithUTF8String:buf];
}

// NATIVE_METAL_DIAG_TRACE=1 enables the structured per-frame trace (`TRC ...` lines) on the same
// NATIVE_METAL_DIAG_LOG file channel for black-block capture. Off by default.
static inline BOOL nm_v2_diag_trace_enabled(void) {
    return nm_v2_config()->diag_trace ? YES : NO;
}

// Bounded (<= 64 KiB) lock-safe runtime diagnostic log (#354) persisted to
// /private/var/tmp/NMAdrenoMetal.cache/runtime-stderr.log (or NATIVE_METAL_DIAG_LOG).

NMV2_PRIVATE void nm_v2_diag_logf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
NMV2_PRIVATE void nm_v2_tracef(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

struct NMV2SampleStat { double opaqueBlack; double transparent; };
static inline BOOL nm_v2_trace_sample_dims(uint32_t width, uint32_t height) {
    return (width == 1440u && height == 1120u) || (width == 1120u && height == 1440u);
}
NMV2_PRIVATE void nm_v2_trace_sample_surface(const char *tag, uint32_t iosurfaceId, IOSurfaceRef surf,
                                             uint32_t width, uint32_t height, uint32_t bpr,
                                             uint32_t fmt, const char *ctx);
static inline bool nm_v2_disable_ss6_indirect_consts(void) {
    return nm_v2_cfg()->disable_ss6_indirect_consts;
}
NMV2_PRIVATE os_log_t nm_v2_os_log(void);
NMV2_PRIVATE void nm_v2_oslog_err(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
NMV2_PRIVATE void nm_v2_note_device_status(NmV2Device *dev, int32_t waitRc);
NMV2_PRIVATE void nm_v2_note_error_once(const char *domain, NSInteger code, NSString *msg);

#define NM_V2_NOTE_UNSUPPORTED(detail)                                                               \
    do {                                                                                             \
        static std::atomic<bool> sNmV2Noted{false};                                                  \
        if (!sNmV2Noted.exchange(true, std::memory_order_relaxed)) {                                 \
            nm_v2_oslog_err("unsupported: %s%s%s", __PRETTY_FUNCTION__, (detail)[0] ? " -- " : "", \
                            (detail));                                                               \
        }                                                                                            \
    } while (0)

NMV2_PRIVATE const char *nm_v2_fetch_dev_err(NmV2Device *dev, char *buf, size_t bufLen);

static inline BOOL nm_v2_chip_is_a830_gen1(void) {
    const uint32_t c = nm_v2_desc_chip();
    return c == NM_ADRENO830_CHIP_ID || c == NM_ADRENO830_CHIP_ID_KGSL;
}
static inline BOOL nm_v2_compute_a740_pvtmem_layout(uint32_t rawBytes,
                                                    BOOL perWave,
                                                    uint32_t *outPerItem,
                                                    uint32_t *outPerSp,
                                                    uint64_t *outTotalBo) {
    if (rawBytes == 0u) {
        if (outPerItem) *outPerItem = 0u;
        if (outPerSp) *outPerSp = 0u;
        if (outTotalBo) *outTotalBo = 0ULL;
        return YES;
    }
    uint32_t aligned = (rawBytes + 511u) & ~511u;
    // Round up to power-of-two per Mesa `util_next_power_of_two(ALIGN(sz, 512))`.
    uint32_t perItem = 512u;
    while (perItem < aligned && perItem < (0xFFu << 9u)) {
        perItem <<= 1u;
    }
    if (perItem < aligned || (perItem & 0x1FFu) != 0u || (perItem >> 9u) > 0xFFu) {
        return NO;
    }
    uint64_t perSp64 = (((uint64_t)perItem * 4096ULL) + 4095ULL) & ~4095ULL;
    // QCTDD10982019 (A830 a8xx_gen1): the per-wave layout needs twice the per-SP private memory
    // window. air-to-nir advertises it (NM_AIR_REFL_QCTDD10982019_PVTMEM2X, bit 24) but the linked
    // common A8XX emitter never applied it; the separate pm4-a830 builder does (pm4_a830.cpp:358-364).
    if (perWave && nm_v2_chip_is_a830_gen1()) {
        perSp64 *= 2ULL;
    }
    if (perSp64 == 0ULL || perSp64 > UINT32_MAX ||
        (perSp64 >> 12u) > 0x3FFFFULL || (perSp64 >> 11u) > 0x7FFFFULL) {
        return NO;
    }
    const uint32_t perSp = (uint32_t)perSp64;
    const uint64_t totalBo = 6ULL * (uint64_t)perSp; // A740 num_sp_cores = 6
    // Cap per-process PVT_MEM scratch BO to 256 MiB (8192 B/fiber * 4096 fibers * 6 SPs = 192 MiB
    // required by Cyberpunk 2077's max-spill compute shader at 6656 B/fiber on 14 GiB OPD2404).
    // Cap per-process PVT_MEM scratch BO to 256 MiB on >=10 GiB visible RAM systems (matching
    // Cyberpunk 2077's max-spill compute shaders) and 192 MiB on tighter-RAM systems, with an
    // optional NATIVE_METAL_MAX_PVTMEM_MIB override.
    static const uint64_t kNMV2MaxPvtMemBoBytes = []() -> uint64_t {
        const uint64_t mib = nm_v2_cfg()->max_pvtmem_mib;
        if (mib >= 32ULL && mib <= 512ULL) return mib * 1024ULL * 1024ULL;
        const uint64_t physBytes = (uint64_t)[NSProcessInfo processInfo].physicalMemory;
        const uint64_t defaultMib = (physBytes >= (10ULL << 30)) ? 256ULL : 192ULL;
        return defaultMib * 1024ULL * 1024ULL;
    }();
    if (totalBo > kNMV2MaxPvtMemBoBytes) {
        nm_v2_oslog_err("pvtmem layout rejected: rawBytes=%u perItem=%u totalBo=%llu MiB exceeds %llu MiB budget",
                        rawBytes, perItem, (unsigned long long)(totalBo >> 20),
                        (unsigned long long)(kNMV2MaxPvtMemBoBytes >> 20));
        return NO;
    }
    if (outPerItem) *outPerItem = perItem;
    if (outPerSp) *outPerSp = perSp;
    if (outTotalBo) *outTotalBo = totalBo;
    return YES;
}

// D1-P0.4: Lightweight ref-counted owner of the Rust `NmV2Device *` and IOKit service port.
// Held strongly by NMV2DeviceState AND by all GPU resource / PSO / event objects so surviving
// resources NEVER UAF if MTLDevice deallocates first — without creating any retain cycle with
// NMV2DeviceState._pipelineCache!
@interface NMV2BackendBox : NSObject {
@public
    NMV2Lock _lock;
    io_service_t _acceleratorPort;
    NmV2Device *_dev;
    // Pure C IOSurfaceRef handles (guaranteed back-pointer-FREE — NEVER store ObjC objects or
    // caller blocks here so no retain cycle can ever pin the kernel connection!).
    std::vector<IOSurfaceRef> _deferredIoSurfaces;
    // R14-3: Pure-leaf lock + device-level mirrors for linearizable `didModifyRange:` fast-path.
    // Strict lock DAG: {_ioSurfaceRootCond, _shadowCond, encoder, buffer} -> _didModifyFastLock -> d.pending_cpu_writes.
    os_unfair_lock _didModifyFastLock;
    std::atomic<uint32_t> _liveShadowRootCount;
    std::atomic<bool> _hasFaultedDirectRanges;
}
- (instancetype)initWithAcceleratorPort:(io_service_t)port;
- (void)_deferIoSurfaceReleaseUntilDeviceClose:(IOSurfaceRef)surf;
@end
@interface NMV2TransientBO : NSObject {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    BOOL _poolEligible;
    BOOL _checkedOut;
    BOOL _sharedArena;
    BOOL _isStandaloneWritable;
    uint64_t _poolEpoch;
    uint64_t _ownedPoolEpoch;
    uint64_t _ownedPoolAllocBytes;
    uint64_t _idleSinceNs;
    size_t _highWaterBytes;
}
@end

// Private IOGPU discovery base class resolved from IOGPU.framework at link time.
// macOS +[IOGPUMetalDevice registerAcceleratorService:] requires MetalPluginClassName to
// subclass IOGPUMetalDevice, while the returned device itself is a dynamically subclassed
// _MTLDevice so -[IOGPUMetalDevice dealloc] never tears down uninitialized _deviceRef (#179.4).
@interface IOGPUMetalDevice : NSObject
@end

NMV2_PRIVATE extern NSString *const kNMV2ErrorDomain;
NMV2_PRIVATE extern char kNMV2DeviceStateKey;
NMV2_PRIVATE extern std::atomic<void *> sNMV2PrimaryDevicePtr;
NMV2_PRIVATE extern std::atomic<void *> sNMV2PrimaryStatePtr;
NMV2_PRIVATE extern std::atomic<uint32_t> sNMV2PrimaryChipId;
NMV2_PRIVATE extern char kNMV2PresentQueueKey;
NMV2_PRIVATE extern char kNMV2SubmitQueueKey;
NMV2_PRIVATE extern char kNMV2CustomCompQueueKey;
NMV2_PRIVATE extern thread_local const void *tNMV2ActiveSubmitQueue;
NMV2_PRIVATE extern thread_local const void *tNMV2ActiveCallbackQueue;
NMV2_PRIVATE extern thread_local const void *tNMV2ActiveScheduledCB;
NMV2_PRIVATE extern thread_local const void *tNMV2ActiveCompletedCB;

NMV2_PRIVATE NSError *nm_make_error(NSInteger code, NSString *msg);
NMV2_PRIVATE NSError *nm_make_library_error(MTLLibraryError code, NSString *msg);

static inline BOOL nm_v2_is_strict_ro_texture_usage(MTLTextureUsage usage) {
    const MTLTextureUsage kAllowedRo = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    return (usage != MTLTextureUsageUnknown) && ((usage & ~kAllowedRo) == 0);
}

static inline uint64_t nm_v2_uptime_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static inline BOOL nm_v2_iosurface_coherency_cacheable(uint32_t mode) {
    return (mode == NM_COHERENCY_OWNED_COHERENT ||
            mode == NM_COHERENCY_HOST_IMPORT_EXPLICIT_MAINT);
}

static inline BOOL nm_v2_iosurface_is_non_volatile(IOSurfaceRef surf) {
    if (!surf) return NO;
    uint32_t state = kIOSurfacePurgeableEmpty;
    const kern_return_t kr = IOSurfaceSetPurgeable(surf, kIOSurfacePurgeableKeepCurrent, &state);
    return (kr == kIOReturnSuccess && state == kIOSurfacePurgeableNonVolatile);
}

typedef NS_ENUM(uint8_t, NMV2IoSurfaceRootState) {
    NMV2IoSurfaceRootStateImporting = 0,     // Reservation while BO_IMPORT+BO_MAP runs outside lock
    NMV2IoSurfaceRootStateActive = 1,        // _refCount > 0
    NMV2IoSurfaceRootStateIdle = 2,          // _refCount == 0, cached coherent RO root in LRU
    NMV2IoSurfaceRootStateDestroying = 3,    // BO_FREE in progress or deferred in metal-plan
    NMV2IoSurfaceRootStateDestroyFailed = 4, // Kernel BO_FREE failed; retained for retry
};

// Refcounted root BO for imported IOSurfaces with bounded short-TTL idle LRU cache for
// hardware-coherent `import ro` mappings (eliminating per-frame WindowServer BO_IMPORT/BO_MAP/
// BO_UNMAP churn while keeping `import rw` unpinned at refCount==0 so kernel `publishMapped()`
// never grows, and holding CFRetain(iosurface) strictly until confirmed kernel BO_FREE to prevent
// IOSurfaceID/VA recycling and int-233/234 vm_deallocate hangs without touching IOSurfaceIsInUse).
@interface NMV2IoSurfaceRoot : NSObject {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    IOSurfaceRef _iosurface;
    uint64_t _pageAlignedBase;
    uint64_t _totalPinBytes;
    uint64_t _vmObjectId;     // #510 F8: kernel vm_object_id_t for cross-VA physical identity
    uint64_t _vmObjectOffset; // #510 F8: byte offset of _pageAlignedBase inside _vmObjectId
    uint64_t _idleSinceNs;
    uint64_t _cacheEpoch;
    uint32_t _iosurfaceId;
    uint16_t _fmt;
    uint32_t _width;
    uint32_t _height;
    uint32_t _strideBytes;
    uint32_t _gpuAccessMask; // 1 = RO (import ro coherent), 3 = RW (import rw)
    uint32_t _lastSyncedSeed; // IOSurfaceGetSeed() snapshot at last CPU-dirty sync for RW idle LRU reuse
    uint32_t _refCount;
    NMV2IoSurfaceRootState _state;
    BOOL _chargedToIdleBudget;
    BOOL _destroyInFlight;
    BOOL _isNoCopyReservation;
    BOOL _isUbwcOrXr10Publisher; // M5-1: non-WS RW UBWC/XR10 publisher protected while anchor externally owned
    std::atomic<bool> _cpuMappedDirectly; // True if ever wrapped in MTLBuffer/bytesNoCopy -> disable P0-B1 cpu_tag skip
}
@end
// ============================================================================
// #510: Physical Surface Identity & 64B-Pitched GPU Shadow Backing for
// Non-64B-Aligned IOSurface Planes/Slices (100% Zero-Copy Kept for Aligned)
// ============================================================================
// #510 F8: Query Darwin kernel `vm_object_id_t` and object-relative byte offset for a user VA range.
// Two distinct virtual mappings (e.g. `IOSurfaceLookup` + `vm_remap` / `bytesNoCopy`) of the same
// physical backing share identical `(vmObjectId, vmObjectOffset)`, while unrelated `malloc` buffers
// carry distinct `vmObjectId`s (zero false conflicts). Returns YES only when the entire `[va, va+len)`
// lives in one single identified VM object.
static inline BOOL nm_v2_query_vm_object_identity(uint64_t cpuAddr,
                                                  uint64_t byteExtent,
                                                  uint64_t *outObjId,
                                                  uint64_t *outObjOffset) {
    if (outObjId) *outObjId = 0ULL;
    if (outObjOffset) *outObjOffset = 0ULL;
    if (cpuAddr == 0ULL || byteExtent == 0ULL) return NO;
    mach_vm_address_t addr = (mach_vm_address_t)cpuAddr;
    mach_vm_size_t size = 0;
    natural_t depth = 0;
    for (uint32_t step = 0; step < 16u; ++step) {
        vm_region_submap_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        const kern_return_t kr = mach_vm_region_recurse(
            mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &count);
        if (kr != KERN_SUCCESS) return NO;
        if (addr > (mach_vm_address_t)cpuAddr) return NO;
        if (info.is_submap) {
            depth += 1u;
            addr = (mach_vm_address_t)cpuAddr;
            continue;
        }
        const uint64_t relInRegion = cpuAddr - (uint64_t)addr;
        if (relInRegion > (uint64_t)size || byteExtent > (uint64_t)size - relInRegion) {
            return NO;
        }
        const uint64_t objId = info.object_id_full ? (uint64_t)info.object_id_full : (uint64_t)info.object_id;
        if (objId == 0ULL) return NO;
        if (outObjId) *outObjId = objId;
        if (outObjOffset) *outObjOffset = (uint64_t)info.offset + relInRegion;
        return YES;
    }
    return NO;
}

static inline uint64_t nm_v2_import_page_size(void) {
    const uint64_t ps = (uint64_t)vm_page_size;
    return (ps >= 4096ULL && (ps & (ps - 1ULL)) == 0ULL) ? ps : 4096ULL;
}

// nm03 P0-2: Full-range VM object identity for `NMV2NoCopyImportRoot` deduplication.
// Walks `mach_vm_region_recurse` across the entire `[startVa, startVa + byteLen)` span so
// multi-region host ranges, VA holes, or remapped VM objects NEVER alias stale physical pages.
struct NMV2VmSubrange {
    uint64_t vaBase;
    uint64_t byteLen;
    uint64_t vmObjId;
    uint64_t vmObjOffset;
};

static inline BOOL nm_v2_vm_subranges_overlap_vm_obj(const std::vector<NMV2VmSubrange> &a,
                                                     const std::vector<NMV2VmSubrange> &b) {
    for (const NMV2VmSubrange &sa : a) {
        if (sa.vmObjId == 0ULL || sa.byteLen == 0ULL) continue;
        const uint64_t aEnd = (sa.vmObjOffset <= UINT64_MAX - sa.byteLen) ? (sa.vmObjOffset + sa.byteLen) : UINT64_MAX;
        for (const NMV2VmSubrange &sb : b) {
            if (sb.vmObjId != sa.vmObjId || sb.byteLen == 0ULL) continue;
            const uint64_t bEnd = (sb.vmObjOffset <= UINT64_MAX - sb.byteLen) ? (sb.vmObjOffset + sb.byteLen) : UINT64_MAX;
            if (sa.vmObjOffset < bEnd && sb.vmObjOffset < aEnd) return YES;
        }
    }
    return NO;
}

static inline BOOL nm_v2_vm_subranges_overlap_ios_obj(const std::vector<NMV2VmSubrange> &a,
                                                      uint64_t iosVmObjId,
                                                      uint64_t iosVmObjOff,
                                                      uint64_t iosPinBytes) {
    if (iosVmObjId == 0ULL || iosPinBytes == 0ULL) return NO;
    const uint64_t iEnd = (iosVmObjOff <= UINT64_MAX - iosPinBytes) ? (iosVmObjOff + iosPinBytes) : UINT64_MAX;
    for (const NMV2VmSubrange &sa : a) {
        if (sa.vmObjId != iosVmObjId || sa.byteLen == 0ULL) continue;
        const uint64_t aEnd = (sa.vmObjOffset <= UINT64_MAX - sa.byteLen) ? (sa.vmObjOffset + sa.byteLen) : UINT64_MAX;
        if (sa.vmObjOffset < iEnd && iosVmObjOff < aEnd) return YES;
    }
    return NO;
}

static inline BOOL nm_v2_vm_range_is_mapped_rw(uint64_t startVa, uint64_t byteLen) {
    if (startVa == 0ULL || byteLen == 0ULL || byteLen > UINT64_MAX - startVa) return NO;
    const uint64_t endVa = startVa + byteLen;
    uint64_t cursor = startVa;
    uint32_t totalSteps = 0u;
    while (cursor < endVa) {
        if (++totalSteps > 128u) return NO;
        mach_vm_address_t addr = (mach_vm_address_t)cursor;
        mach_vm_size_t size = 0;
        natural_t depth = 0;
        BOOL foundLeaf = NO;
        vm_region_submap_info_data_64_t info{};
        for (uint32_t sub = 0u; sub < 16u; ++sub) {
            mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
            const kern_return_t kr = mach_vm_region_recurse(
                mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &count);
            if (kr != KERN_SUCCESS || addr > (mach_vm_address_t)cursor || size == 0) return NO;
            if (info.is_submap) {
                depth += 1u;
                addr = (mach_vm_address_t)cursor;
                continue;
            }
            foundLeaf = YES;
            break;
        }
        if (!foundLeaf) return NO;
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) return NO;
        const uint64_t rel = cursor - (uint64_t)addr;
        if (rel >= (uint64_t)size) return NO;
        const uint64_t avail = (uint64_t)size - rel;
        cursor += std::min<uint64_t>(avail, endVa - cursor);
    }
    return YES;
}

static constexpr size_t kNMV2MaxVmSubranges = 16u;

static inline BOOL nm_v2_query_vm_range_identity(uint64_t startVa,
                                                 uint64_t byteLen,
                                                 std::vector<NMV2VmSubrange> *outSubranges,
                                                 BOOL *outImmutableRo = nullptr) {
    if (outSubranges) outSubranges->clear();
    if (outImmutableRo) *outImmutableRo = NO;
    if (startVa == 0ULL || byteLen == 0ULL || byteLen > UINT64_MAX - startVa || !outSubranges) {
        return NO;
    }
    const uint64_t endVa = startVa + byteLen;
    uint64_t cursor = startVa;
    uint32_t totalSteps = 0u;
    BOOL allImmutableRo = YES;
    while (cursor < endVa) {
        if (++totalSteps > 64u) {
            outSubranges->clear();
            return NO;
        }
        mach_vm_address_t addr = (mach_vm_address_t)cursor;
        mach_vm_size_t size = 0;
        natural_t depth = 0;
        BOOL foundLeaf = NO;
        vm_region_submap_info_data_64_t info{};
        for (uint32_t sub = 0u; sub < 16u; ++sub) {
            mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
            const kern_return_t kr = mach_vm_region_recurse(
                mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &count);
            if (kr != KERN_SUCCESS || addr > (mach_vm_address_t)cursor || size == 0) {
                outSubranges->clear();
                return NO;
            }
            if (info.is_submap) {
                depth += 1u;
                addr = (mach_vm_address_t)cursor;
                continue;
            }
            foundLeaf = YES;
            break;
        }
        if (!foundLeaf) {
            outSubranges->clear();
            return NO;
        }
        if ((info.protection & VM_PROT_WRITE) != 0 || (info.max_protection & VM_PROT_WRITE) != 0) {
            allImmutableRo = NO;
        }
        const uint64_t rel = cursor - (uint64_t)addr;
        if (rel >= (uint64_t)size) {
            outSubranges->clear();
            return NO;
        }
        const uint64_t objId = info.object_id_full ? (uint64_t)info.object_id_full : (uint64_t)info.object_id;
        if (objId == 0ULL) {
            outSubranges->clear();
            return NO;
        }
        const uint64_t avail = (uint64_t)size - rel;
        const uint64_t take = std::min<uint64_t>(avail, endVa - cursor);
        const uint64_t objOff = (uint64_t)info.offset + rel;
        if (!outSubranges->empty()) {
            NMV2VmSubrange &prev = outSubranges->back();
            if (prev.vmObjId == objId &&
                prev.vaBase + prev.byteLen == cursor &&
                prev.vmObjOffset + prev.byteLen == objOff) {
                prev.byteLen += take;
                cursor += take;
                continue;
            }
        }
        if (outSubranges->size() >= kNMV2MaxVmSubranges) {
            outSubranges->clear();
            return NO;
        }
        outSubranges->push_back(NMV2VmSubrange{cursor, take, objId, objOff});
        cursor += take;
    }
    if (outImmutableRo) {
        *outImmutableRo = (!outSubranges->empty() && allImmutableRo);
    }
    return !outSubranges->empty();
}

static inline BOOL nm_v2_vm_subranges_covered_by(const std::vector<NMV2VmSubrange> &req,
                                                 const std::vector<NMV2VmSubrange> &root) {
    if (req.empty() || root.empty()) return NO;
    for (const NMV2VmSubrange &r : req) {
        uint64_t cur = r.vaBase;
        const uint64_t rEnd = r.vaBase + r.byteLen;
        while (cur < rEnd) {
            BOOL matched = NO;
            for (const NMV2VmSubrange &e : root) {
                const uint64_t eEnd = e.vaBase + e.byteLen;
                if (cur >= e.vaBase && cur < eEnd) {
                    const uint64_t reqOff = r.vmObjOffset + (cur - r.vaBase);
                    const uint64_t rootOff = e.vmObjOffset + (cur - e.vaBase);
                    if (e.vmObjId != r.vmObjId || rootOff != reqOff) {
                        return NO;
                    }
                    cur = std::min<uint64_t>(rEnd, eEnd);
                    matched = YES;
                    break;
                }
            }
            if (!matched) return NO;
        }
    }
    return YES;
}

typedef NS_ENUM(uint8_t, NMV2NoCopyRootState) {
    NMV2NoCopyRootStateImporting = 0,
    NMV2NoCopyRootStateActive = 1,
    NMV2NoCopyRootStateDestroying = 2,
};

struct NMV2DeferredNoCopyDealloc {
    void (^block)(void *pointer, NSUInteger length);
    void *pointer;
    NSUInteger length;
};

// nm03 P0-2: Refcounted 16 KiB-aligned host import root BO for `newBufferWithBytesNoCopy:`,
// deduplicating exact & enclosing same-VM-object mappings into a single kernel BO handle.
// All sibling buffer deallocators are deferred onto this root and executed strictly AFTER
// `_refCount` hits 0 AND kernel `BO_FREE` returns `NM_V2_DESTROY_FREED` (outside all locks).
@interface NMV2NoCopyImportRoot : NSObject {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    uint64_t _pageBase;
    uint64_t _pinBytes;
    uint32_t _gpuAccessMask; // 1 = RO, 3 = RW
    std::atomic<uint32_t> _refCount;
    NMV2NoCopyRootState _state;
    BOOL _vmVerified;
    BOOL _allViewsManaged;    // R13 P0-5: protected by _ioSurfaceRootCond; YES only while all views are MTLStorageModeManaged & unaliased
    std::atomic<bool> _allViewsManagedAtomic; // R14-3: atomic release/acquire mirror of _allViewsManaged
    std::atomic<bool> _everGpuWritten;        // R14-3: latched true on first GPU write or linear texture view
    BOOL _managedTagDraining; // R13 P0-5: protected by _ioSurfaceRootCond; YES while draining in-flight seed=1u commit
    BOOL _countedUnverified;  // R13 P0-5: protected by _ioSurfaceRootCond; YES if counted in _liveUnverifiedNoCopyCount
    BOOL _retiringForDealloc; // protected by st->_ioSurfaceRootCond; stops new sharing once a deallocator waits
    std::vector<NMV2VmSubrange> _vmSubranges;
    NMV2Lock _deallocLock; // leaf lock; never nested with _ioSurfaceRootCond or FFI
    std::vector<NMV2DeferredNoCopyDealloc> _deferredDeallocs;
    BOOL _anyViewFailedDestroy;
}
- (uint32_t)_destroyBoAndRunDeferredDeallocatorsWithDev:(NmV2Device *)dev;
@end
static constexpr uint64_t kNMV2SmallBufSlabBytes = 256ULL * 1024ULL;
static constexpr uint64_t kNMV2SmallBufAlign = 256ULL;
static constexpr uint64_t kNMV2SmallBufMaxAllocBytes = 64ULL * 1024ULL;
static constexpr NSUInteger kNMV2SmallBufMaxIdleSlabs = 32u; // Max 8 MiB idle small-buffer slabs (R12)

@interface NMV2SmallBufferSlab : NSObject {
@public
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    uint64_t _epoch;
    uint64_t _highWater;
    uint32_t _liveCount;
    std::vector<std::pair<uint64_t, uint64_t>> _freeRanges;
}
@end
struct NMV2PendingSmallSlice {
    NMV2SmallBufferSlab *slab;
    NmV2ResourceInfo res;
    uint64_t offset;
    uint64_t size;
};

// nm03 P0-3: 256 KiB append-only IR3 shader binary slab (256B aligned, <=64 KiB shaders).
static constexpr uint64_t kNMV2ShaderSlabBytes = 256ULL * 1024ULL;
static constexpr uint64_t kNMV2ShaderSlabAlign = 256ULL;
static constexpr uint64_t kNMV2ShaderSlabMaxAllocBytes = 64ULL * 1024ULL;

@interface NMV2ShaderBinarySlab : NSObject {
@public
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    uint64_t _epoch;
    uint64_t _cursor;
}
@end
static constexpr uint64_t kNMV2SdsSlabBytes = 64ULL * 1024ULL;
static constexpr uint64_t kNMV2SdsAlign = 16ULL;
static constexpr size_t kNMV2SdsMaxDedupEntries = 2048u;

@interface NMV2StateSegmentSlab : NSObject {
@public
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    uint64_t _epoch;
    uint64_t _cursor;
}
@end
struct NMV2SdsCacheEntry {
    NMV2StateSegmentSlab *slab;
    uint64_t offset;
    uint64_t gpuVa;
    uint32_t dwords;
};

// nm04a Pillar 3 + v76 + v112: Bounded owned buffer & texture BO reuse pool (16 KiB min buffer,
// 4 KiB min texture, 64 KiB buffer buckets, up to 16 MiB single / 128 MiB total / 512 idle BOs)
// with dual-gate 0-trap status-page retirement and strict zero-init (+ UBWC 4.0 flag reset) on reuse.
static constexpr uint64_t kNMV2OwnedPoolMinBytes = 16ULL * 1024ULL;
static constexpr uint64_t kNMV2OwnedPoolTexMinBytes = 4ULL * 1024ULL;
static constexpr uint64_t kNMV2OwnedPoolBufBucketAlign = 64ULL * 1024ULL;
static constexpr uint64_t kNMV2OwnedPoolMaxSingleBytes = 16ULL * 1024ULL * 1024ULL;
[[maybe_unused]] static constexpr uint64_t kNMV2OwnedPoolMaxTotalBytes = 128ULL * 1024ULL * 1024ULL;
static constexpr size_t kNMV2OwnedPoolMaxCount = 512u;
static constexpr size_t kNMV2OwnedPoolMaxPending = 128u;
static constexpr uint64_t kNMV2OwnedPoolIdleTtlNs = 1500ULL * 1000ULL * 1000ULL;
static inline BOOL nm_v2_is_window_server_proc(void) {
    static BOOL sIsWs = NO;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        const char *prog = getprogname();
        sIsWs = (prog != nullptr && strcmp(prog, "WindowServer") == 0);
    });
    return sIsWs;
}
// Guardrail #3: The A830 macOS compositor (WindowServer) can change buffer bindings that
// are not covered by the pipeline's reflected slot mask. Keep all 31 buffer slots bound and
// disable zero-bindless fast-skipping for WindowServer on A830.
static inline BOOL nm_v2_a830_compositor_uses_all_buffer_slots(void) {
    return nm_v2_is_window_server_proc() && nm_v2_chip_is_a830_gen1();
}
// S18 F160: replayd also hands capture IOSurfaces back over IPC at scheduled time.
static inline BOOL nm_v2_is_replayd_proc(void) {
    static BOOL sIsReplayd = NO;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        const char *prog = getprogname();
        sIsReplayd = (prog != nullptr && strcmp(prog, "replayd") == 0);
    });
    return sIsReplayd;
}
static inline uint64_t nm_v2_owned_pool_max_bytes(void) {
    return 64ULL * 1024ULL * 1024ULL;
}
// Dedicated bounded owned TEXTURE_2D BO reuse pool (perf17: 96 MiB single-RT / 192 MiB total / 64 count
// with 1.5s TTL so QuartzCore 4x MSAA Memoryless path/color/stencil targets > 32 MiB stay pooled
// without per-frame BoAlloc/BoDestroy churn while still draining cleanly to 0 MiB at idle and on PROC_LIMIT_WARN).
static constexpr uint64_t kNMV2OwnedTexPoolMaxSingleBytes = 96ULL * 1024ULL * 1024ULL;
static inline uint64_t nm_v2_owned_tex_pool_max_bytes(void) {
    return 192ULL * 1024ULL * 1024ULL;
}
static inline uint64_t nm_v2_owned_tex_pool_max_single_bytes(void) {
    const uint64_t maxPool = nm_v2_owned_tex_pool_max_bytes();
    return (kNMV2OwnedTexPoolMaxSingleBytes < maxPool) ? kNMV2OwnedTexPoolMaxSingleBytes : maxPool;
}
static constexpr size_t kNMV2OwnedTexPoolMaxCount = 64u;
static constexpr uint64_t kNMV2OwnedTexPoolIdleTtlNs = 1500ULL * 1000ULL * 1000ULL;
static constexpr uint64_t kNMV2VolatileIdleTtlNs = 500ULL * 1000ULL * 1000ULL;

struct NMV2PooledOwnedBo {
    NmV2ResourceInfo res;
    uint64_t allocBytes;
    uint64_t epoch;
    uint64_t idleSinceNs;
    uint16_t kind;
    uint16_t layout;
    uint16_t pixelFormat;
    uint32_t width;
    uint32_t height;
    uint32_t strideBytes;
    uint32_t sampleCount;
};

static inline uint64_t nm_v2_fnv1a_u32(const uint32_t *words, uint32_t count) {
    uint64_t h = 14695981039346656037ULL;
    const uint8_t *p = reinterpret_cast<const uint8_t *>(words);
    const size_t n = (size_t)count * sizeof(uint32_t);
    for (size_t i = 0; i < n; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

struct NMV2PhysRange {
    uint32_t iosurfaceId;     // IOSurfaceGetID(surf), or 0 for anonymous / bytesNoCopy host buffer
    uint64_t fallbackSurfPtr; // (uintptr_t)surf when iosurfaceId == 0 && IOSurface-backed
    uint64_t cpuBaseAddr;     // CPU VA of byte 0 of this range (for noCopy VA overlap detection)
    uint64_t relOffset;       // byte offset from IOSurfaceGetBaseAddress(surf) (0 for non-IOSurface)
    uint64_t byteExtent;      // verified accessible byte extent (> 0 when valid)
    uint64_t vmObjectId;      // #510 F8: kernel vm_object_id_t (0 if unverified/spanning regions)
    uint64_t vmObjectOffset;  // #510 F8: byte offset inside vmObjectId
};

static inline NMV2PhysRange nm_v2_make_phys_range(uint32_t iosurfaceId,
                                                  uint64_t fallbackSurfPtr,
                                                  uint64_t cpuBaseAddr,
                                                  uint64_t relOffset,
                                                  uint64_t byteExtent) {
    NMV2PhysRange pr{};
    pr.iosurfaceId = iosurfaceId;
    pr.fallbackSurfPtr = fallbackSurfPtr;
    pr.cpuBaseAddr = cpuBaseAddr;
    pr.relOffset = relOffset;
    pr.byteExtent = byteExtent;
    if (cpuBaseAddr != 0ULL && byteExtent > 0ULL) {
        (void)nm_v2_query_vm_object_identity(cpuBaseAddr, byteExtent, &pr.vmObjectId, &pr.vmObjectOffset);
    }
    return pr;
}

static inline BOOL nm_v2_phys_range_is_unverified_host(const NMV2PhysRange &r) {
    return (r.byteExtent > 0ULL && r.iosurfaceId == 0u && r.fallbackSurfPtr == 0ULL && r.vmObjectId == 0ULL);
}

static inline BOOL nm_v2_u64_ranges_overlap(uint64_t aBase, uint64_t aLen,
                                            uint64_t bBase, uint64_t bLen) {
    if (aLen == 0ULL || bLen == 0ULL) return NO;
    if (aBase <= bBase) {
        return (bBase - aBase) < aLen;
    }
    return (aBase - bBase) < bLen;
}

static inline BOOL nm_v2_phys_ranges_overlap(const NMV2PhysRange &a, const NMV2PhysRange &b) {
    if (a.byteExtent == 0ULL || b.byteExtent == 0ULL) return NO;
    if (a.iosurfaceId != 0u && b.iosurfaceId != 0u) {
        if (a.iosurfaceId == b.iosurfaceId) {
            return nm_v2_u64_ranges_overlap(a.relOffset, a.byteExtent, b.relOffset, b.byteExtent);
        }
        return NO;
    }
    if (a.iosurfaceId == 0u && b.iosurfaceId == 0u &&
        a.fallbackSurfPtr != 0ULL && a.fallbackSurfPtr == b.fallbackSurfPtr) {
        return nm_v2_u64_ranges_overlap(a.relOffset, a.byteExtent, b.relOffset, b.byteExtent);
    }
    // #510 F8: Kernel VM object identity accurately detects cross-VA aliasing (e.g. a second
    // mapping of an IOSurface passed to `newBufferWithBytesNoCopy:`) while keeping unrelated
    // host allocations strictly disjoint.
    if (a.vmObjectId != 0ULL && b.vmObjectId != 0ULL) {
        if (a.vmObjectId == b.vmObjectId) {
            return nm_v2_u64_ranges_overlap(a.vmObjectOffset, a.byteExtent, b.vmObjectOffset, b.byteExtent);
        }
        return NO;
    }
    if (a.cpuBaseAddr != 0ULL && b.cpuBaseAddr != 0ULL) {
        if (nm_v2_u64_ranges_overlap(a.cpuBaseAddr, a.byteExtent, b.cpuBaseAddr, b.byteExtent)) {
            return YES;
        }
    }
    return NO;
}

// #510 F8 / P5-3: Conservative "may overlap" predicate shared across ALL cache maintenance,
// direct-lease, shadow-reservation, hazard, and fault-quarantine paths: exact when both ranges
// have verified identity (IOSurfaceID, anonymous IOSurface pointer, or kernel vm_object_id_t),
// and conservatively TRUE whenever either side is an unverified multi-region/unqueryable host mapping.
static inline BOOL nm_v2_phys_ranges_may_overlap(const NMV2PhysRange &a, const NMV2PhysRange &b) {
    if (a.byteExtent == 0ULL || b.byteExtent == 0ULL) return NO;
    if (nm_v2_phys_ranges_overlap(a, b)) return YES;
    return nm_v2_phys_range_is_unverified_host(a) || nm_v2_phys_range_is_unverified_host(b);
}

static inline BOOL nm_v2_plane_needs_shadow(uint64_t bpr, uint64_t offsetFromPage) {
    return ((bpr & 63ULL) != 0ULL) || ((offsetFromPage & 63ULL) != 0ULL);
}

enum NMV2IoSurfaceShadowRootState : uint32_t {
    NMV2IoSurfaceShadowRootStateCreating   = 0u,
    NMV2IoSurfaceShadowRootStateActive     = 1u,
    NMV2IoSurfaceShadowRootStateDestroying = 2u,
    NMV2IoSurfaceShadowRootStateFaulted    = 3u,
};

enum NMV2ShadowAccessFlags : uint32_t {
    kNMV2ShadowAccessNone        = 0u,
    kNMV2ShadowAccessShadowRead  = 1u << 0,
    kNMV2ShadowAccessShadowWrite = 1u << 1,
    kNMV2ShadowAccessDirectRead  = 1u << 2,
    kNMV2ShadowAccessDirectWrite = 1u << 3,
};

struct NMV2DirectAccessRecord {
    NMV2PhysRange range;
    NmV2ResourceInfo token;
    BOOL isWrite;
};

struct NMV2InFlightDirectLease {
    uint64_t leaseId;
    BOOL gpuSubmitted; // #510 P5-2: set right before nm_v2_batch_commit for BOTH read & write leases (strict DAG vs _activeCpuPrepHolds)
    std::vector<NMV2PhysRange> readRanges;
    std::vector<NMV2PhysRange> writeRanges;
};

struct NMV2CommittedDirectWrite {
    uint64_t commitWriteId;
    std::vector<NMV2PhysRange> ranges;
};

struct NMV2CpuPrepHold {
    uint64_t holdId;
    BOOL isCpuWrite; // #510 P5-2: YES for CPU write scopes (blocks both GPU read & write), NO for CPU read (blocks GPU write)
    std::vector<NMV2PhysRange> ranges;
};

@interface NMV2HostImportLeaseAnchor : NSObject {
@public
    __weak id _owner; // Weak ref to NMV2Buffer; strong load prevents NMV2Buffer -dealloc during FFI!
    NmV2ResourceInfo _res;
    NMV2PhysRange _physRange;
}
@end
struct NMV2DirectTokenLeases {
    NSMutableArray<NMV2IoSurfaceRoot *> *ioSurfaceRoots; // each holds _refCount += 1; release via _releaseIoSurfaceRoot:
    NSMutableArray *hostImportOwners;                    // strong refs keeping NMV2Buffer & token alive during FFI
    std::vector<NmV2ResourceInfo> hostImportTokens;
    std::vector<NMV2PhysRange> hostImportRanges;
};

// #510 F2/F3/F10: Scoped whole-root CPU cache maintenance credential held across
// [prepare_cpu_read -> CPU read/write -> mark_cpu_written] so concurrent GPU direct writes on
// another plane of the same root BO can never race `GpuDirty`/`CpuDirty` transitions!
struct NMV2DirectRootCpuScope {
    uint64_t holdId;
    NMV2DirectTokenLeases leases;
};

@interface NMV2IoSurfaceShadowRoot : NSObject {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;        // Owned RW 64B-pitched GPU BO (NM_RES_BUFFER, 4K-aligned)
    IOSurfaceRef _iosurface;      // CFRetained strictly until confirmed BO free / backend close
    NMV2PhysRange _physRange;     // Verified physical surface identity + exact byte range
    uint64_t _boGeneration;       // Unique monotonic generation (canonical lock order & non-reusable)
    NSUInteger _plane;
    NSUInteger _slice;
    NMV2XR10Planes _xr10Planes;
    size_t _origBpr;
    size_t _planeHeight;
    size_t _lastRowCopyBytes;     // Verified copyable bytes on final row (<= _origBpr)
    uint32_t _shadowBpr;          // (origBpr + 63) & ~63
    uint64_t _shadowViewBytes;    // shadowBpr * planeHeight (exact, NOT page-rounded!)
    uint64_t _shadowAllocBytes;   // page-rounded BO allocation size
    uint32_t _refCount;           // Top-level wrapper refcount (protected by st->_shadowCond)
    NMV2IoSurfaceShadowRootState _state;
    BOOL _reserved;               // Cross-thread exclusive reservation (protected by st->_shadowCond)
    BOOL _pendingWriteback;       // YES while active submitted shadow write has not yet published
    uint32_t _pendingCommittedWriteCount; // #510 P1 #6: committed CBs that will write this shadow root
    BOOL _shadowHasValidData;     // YES iff shadow BO matches IOSurface at _lastSyncedSeed
    BOOL _directNeedsCpuClean;    // YES after shadow writeback/CPU write until direct reader cleans CPU cache
    uint32_t _lastSyncedSeed;
    BOOL _faulted;                // Permanently YES after ANY unretired GPU fence -> never reusable!
}
@end
struct NMV2CmdPhysAccess {
    NMV2IoSurfaceShadowRoot *shadowRoot; // non-nil for shadow access; nil for direct access
    NMV2PhysRange range;                 // always valid (byteExtent > 0)
    NmV2ResourceInfo directToken;        // valid when shadowRoot == nil
    BOOL isWrite;
    BOOL syncDirectWrite = NO;           // S18 F160: capture write, wait GPU fence before IPC return (WindowServer / replayd)
};

@interface NMV2ShadowSyncEntry : NSObject {
@public
    NMV2IoSurfaceShadowRoot *_root;
    uint32_t _accessFlags; // bitwise OR of NMV2ShadowAccessFlags
    std::vector<NmV2ResourceInfo> _directTokens;
}
@end

#if NM_V2_HAS_AIR_COMPILER
NMV2_PRIVATE NmAirStatus nm_v2_air_shader_clone(const NmAirCompiledShader *src,
                                                NmAirCompiledShader *dst);

struct NMV2AirCacheKeyHash {
    size_t operator()(const std::array<uint8_t, 32> &k) const noexcept {
        size_t h = 0;
        std::memcpy(&h, k.data(), sizeof(h));
        return h;
    }
};

struct NMV2AirInFlightCompile {
    std::mutex mu;
    std::condition_variable cv;
    uint32_t waiters = 0u;
    bool done = false;
    NmAirStatus status = NM_AIR_ERR_BACKEND_UNAVAILABLE;
    NmAirCompiledShader result{};
    ~NMV2AirInFlightCompile() {
        nm_air_shader_free(&result);
    }
};
#endif
@interface NMV2DeviceState : NSObject {
@public
    NMV2Lock _lock;
    NMV2Lock _ioSurfaceTimerUnfairLock;
    NMV2BackendBox *_backendBox;
    io_service_t _acceleratorPort;
    NMV2Lock _glSurfaceLock;
    BOOL _usesGpuAbiV16;
    io_connect_t _glSurfaceConnect;
    id _acceleratorService;
    __weak id _deviceWrapper;
    NmV2Device *_dev;
    NmV2DeviceInfo _devInfo;
    uint32_t _a830ColorLayouts;
    uint64_t _registryID;
    // iceland NMF3 (NM_A840_BORDER): gen8 border-colour table (device-lifetime BO owned by the
    // Rust device; guarded by _tier2HeapLock). Deduplicated via nm_border_place (256-slot cap)
    // so repeated custom colours share a slot and LOD clones stay valid.
    NmV2ResourceInfo _borderTableInfo;
    BOOL _borderTableReady;
    std::vector<NmBorderColor> _borderColors;
    dispatch_queue_t _completionQueue;
    // Runs the `_completionQueue` work instead when nm_v2_use_realtime_executors() (WindowServer).
    std::shared_ptr<nm_v2_rt_sync::RealtimeExecutor> _rtCompletionExecutor;
    BOOL _useRealtimeExecutors;
    dispatch_queue_t _presentQueue; // #510 F1: dedicated FIFO present queue decoupled from fence/lease retirement!
    std::atomic<uint32_t> _pendingDeferredPresents; // v79: FIFO barrier between post-retire shadowed presents and scheduled-time direct presents
    dispatch_queue_t _deferredReleaseQueue; // #510 P5-6: async drop queue for weak-loaded NMV2Buffer owners (never runs deallocator under locks/reservations!)
    dispatch_queue_t _ioSurfaceMaintQueue;
    dispatch_source_t _ioSurfaceSweepTimer;
    dispatch_source_t _ioSurfaceMemPressureSource;
    NSObject *_ioSurfaceTimerLock;
    NSMutableDictionary *_pipelineCache;
    NSMutableDictionary<NSString *, id> *_stitchedLibCache;
    NMV2TransientBO *_wavePvtMemBOs[8];
    NMV2TransientBO *_fiberPvtMemBOs[8];
    NSMutableArray *_timedOutRetained;
    NSMutableArray<NMV2TransientBO *> *_transientBoPool;
    uint64_t _transientBoPoolBytes;
    uint64_t _transientBoPoolEpoch;
    std::vector<std::pair<NmV2ResourceInfo, uint64_t>> _pendingSharedTransientBos;
    std::atomic<bool> _hasPendingSharedTransientBos;
    std::atomic<uint64_t> _diagTransientPoolHits;
    std::atomic<uint64_t> _diagTransientPoolMisses;
    // v77: Shared device-wide bump-allocated desc/data transient arena chunks so dozens of
    // concurrent/small command buffers pack tightly into ~4-8 shared 1M/512K BOs per frame
    // instead of allocating 160+ per-CB chunks and draining _transientBoPool under d.inner.lock().
    NMV2Lock _sharedArenaLock;
    NMV2TransientBO *_sharedDescArenaChunk;
    uint64_t _sharedDescArenaOffset;
    uint64_t _sharedDescLastUseNs;
    uint32_t _sharedDescAllocTick;
    NMV2TransientBO *_sharedDataArenaChunk;
    uint64_t _sharedDataArenaOffset;
    uint64_t _sharedDataLastUseNs;
    uint32_t _sharedDataAllocTick;
    NSCondition *_ioSurfaceRootCond;
    NSMutableArray<NMV2IoSurfaceRoot *> *_liveIoSurfaceRoots;
    NSMutableArray<NMV2NoCopyImportRoot *> *_liveNoCopyRoots; // nm03 P0-2: protected by _ioSurfaceRootCond
    uint32_t _liveUnverifiedNoCopyCount; // R13 P0-5: protected by _ioSurfaceRootCond
    NSMutableArray<NMV2HostImportLeaseAnchor *> *_liveHostImportAnchors; // #510 P1 #9/#16: weak anchors to live bytesNoCopy buffers
    NSUInteger _hostImportPruneThreshold; // #510 P2 #15: amortized O(1) compaction threshold
    // nm03 P0-3: Bounded 256 KiB small-buffer & shader-binary slabs (protected by _smallBufLock).
    NMV2Lock _smallBufLock;
    NmStageSlot<id<MTLBuffer>> _transferSlots[2];
    uint64_t _transferEpoch;
    NSMutableArray<NMV2SmallBufferSlab *> *_activeSmallBufSlabs;
    NSMutableArray<NMV2SmallBufferSlab *> *_idleSmallBufSlabs;
    std::vector<NMV2PendingSmallSlice> _pendingSmallBufSlices;
    std::atomic<bool> _hasPendingSmallSlices;
    NMV2ShaderBinarySlab *_curShaderSlab;
    NMV2StateSegmentSlab *_curSdsSlab; // nm04a Pillar 2: protected by _smallBufLock
    std::unordered_multimap<uint64_t, NMV2SdsCacheEntry> _sdsDedup;
    uint64_t _smallBufEpoch;
    std::atomic<uint64_t> _smallBufEpochAtomic; // #912 P1-4: lock-free PSO SDS fault-epoch check
    BOOL _smallBufClosing;
    // nm04a Pillar 3: Bounded 64K..2M owned BO pool (16 MiB / 24 BO cap, protected by _ownedBoPoolLock).
    NMV2Lock _ownedBoPoolLock;
    std::deque<NMV2PooledOwnedBo> _idleOwnedBos;
    std::deque<NMV2PooledOwnedBo> _idleOwnedTexBos;
    std::vector<NMV2PooledOwnedBo> _pendingOwnedBos;
    std::vector<NMV2PooledOwnedBo> _pendingOwnedTexBos;
    uint64_t _idleOwnedBoBytes;
    uint64_t _idleOwnedTexBoBytes;
    uint64_t _ownedBoPoolEpoch;
    BOOL _ownedBoPoolClosing;
    std::atomic<bool> _hasPendingOwnedBos;
    std::atomic<uint64_t> _diagNoCopyRootHits;
    std::atomic<uint64_t> _diagNoCopyRootMisses;
    std::atomic<uint64_t> _diagSmallBufSlabAllocs;
    std::atomic<uint64_t> _diagSmallBufSliceAllocs;
    std::atomic<uint64_t> _diagSmallBufDeferredFrees;
    std::atomic<uint64_t> _diagShaderSlabAllocs;
    std::atomic<uint64_t> _diagShaderSliceAllocs;
    std::atomic<uint64_t> _diagSdsCompiled;
    std::atomic<uint64_t> _diagSdsDedupHits;
    std::atomic<uint64_t> _diagOwnedPoolHits;
    std::atomic<uint64_t> _diagOwnedPoolMisses;
    std::atomic<uint64_t> _diagStagingBoAllocs;
    // iceland GBO: memory-pressure trims of the idle BO pools, and the bytes they took out of the pools.
    std::atomic<uint64_t> _diagBoTrimEvents;
    std::atomic<uint64_t> _diagBoTrimBytes;
    // iceland PRST (0037): recycled texture BOs re-initialised (all, and the UBWC ones), their bytes; with the switch
    // off, the recycled render targets handed out with their previous owner's contents and their bytes.
    std::atomic<uint64_t> _diagPoolReinitN;
    std::atomic<uint64_t> _diagPoolReinitUbwc;
    std::atomic<uint64_t> _diagPoolReinitBytes;
    std::atomic<uint64_t> _diagPoolStaleN;
    std::atomic<uint64_t> _diagPoolStaleBytes;
    NSMutableArray<NMV2IoSurfaceRoot *> *_idleIoSurfaceLru;
    NSMutableArray<NMV2IoSurfaceRoot *> *_pendingDestroyIoSurfaceRoots;
    uint64_t _idleIoSurfaceBytes;
    uint64_t _idleAndEvictingIoSurfaceBytes;
    uint64_t _ioSurfaceCacheEpoch;
    uint64_t _ioSurfaceTimerArmedDeadlineNs;
    BOOL _ioSurfaceCacheClosing;
    BOOL _ioSurfaceCacheFaulted;
    uint64_t _diagIoSurfaceIdleHits;
    uint64_t _diagIoSurfaceActiveHits;
    uint64_t _diagIoSurfaceMisses;
    uint64_t _diagIoSurfaceEvictions;
    uint64_t _diagIoSurfacePeakIdleBytes;
    uint64_t _diagIoSurfaceRejNoExt;
    uint64_t _diagIoSurfaceRejVolatile;
    uint64_t _diagIoSurfaceRejOverlap;
    uint64_t _diagIoSurfaceRejBudget;
    std::unordered_set<uint32_t> _rwSeenIoSurfaceIds;
    std::atomic<uint64_t> _diagSubmitCount;
    std::atomic<uint64_t> _cpuDirtyEpoch;
    // #510: Shadow backing coordinator for non-64B-aligned IOSurface planes/slices.
    NSLock *_directCommitLock; // #510 P5-5: closes window between quarantine check & nm_v2_batch_commit (order: _directCommitLock -> _shadowCond)
    NSCondition *_shadowCond;
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *_liveShadowRoots;
    std::atomic<uint32_t> _liveShadowRootCount;
    uint64_t _nextShadowBoGen;
    uint64_t _nextDirectLeaseId;
    uint64_t _nextCommittedDirectWriteId;
    uint64_t _nextCpuPrepHoldId;
    std::vector<NMV2InFlightDirectLease> _inFlightDirectLeases;   // #510 P1 #4/#12: protected by _shadowCond
    std::vector<NMV2InFlightDirectLease> _directLeasePool;        // R5: reusable lease buffers (cap 16, protected by _shadowCond)
    std::vector<NMV2CommittedDirectWrite> _committedDirectWrites; // #510 P1 #6: late shadow root visibility
    std::vector<NMV2CpuPrepHold> _activeCpuPrepHolds;             // #510 P1 #8: serializes whole-root prepare_cpu_read vs direct writes
    id<MTLComputePipelineState> _tessQuadPso;
    id<MTLComputePipelineState> _tessTriPso;
    id<MTLBuffer> _tessDummyCpBuf;
    id<MTLLibrary> _gmemPreloadLib;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *_gmemPreloadPsos;
    std::vector<NMV2PhysRange> _faultedDirectRanges;              // #510 P1 #12: quarantined until device teardown
    BOOL _shadowClosing;
    std::atomic<uint64_t> _diagDirectIoSurfaceImports;
    std::atomic<uint64_t> _diagShadowImportAttempts;
    std::atomic<uint64_t> _diagShadowImportFails;
    std::atomic<uint64_t> _diagShadowAllocCount;
    std::atomic<uint64_t> _diagShadowHitCount;
    std::atomic<uint64_t> _diagShadowAllocBytes;
    std::atomic<uint64_t> _diagShadowUploadCount;
    std::atomic<uint64_t> _diagShadowWritebackCount;
    std::atomic<uint64_t> _diagInlineSubmitCount;
    std::atomic<uint64_t> _pressureCheckCounter;
    std::atomic<uint64_t> _diagQueuedSubmitCount;
    std::atomic<uint32_t> _pendingAsyncSubmits;
    NSCondition *_asyncSubmitCond;
    std::atomic<bool> _baseLimitsFilled;
    NMV2Lock _volatileResourcesLock;
    NSHashTable<id> *_volatileResources; // weak registry of standalone purgeable Volatile resources
    std::atomic<uint64_t> _lastMallocReliefNs;
    std::atomic<uint64_t> _mallocReliefFirstRequestNs;
    std::atomic<uint64_t> _mallocReliefDeadlineNs;
    std::atomic<bool> _mallocReliefPending;
    id<MTLCommandQueue> _internalUploadQueue; // cached internal upload queue for tiled replaceRegion:
    // Tier 2 Argument Buffer global bindless heaps:
    //   SP_BINDLESS_BASE[2] = 65,536 x 64B texture descriptors (4 MiB)
    //   SP_BINDLESS_BASE[3] =  4,096 x 64B sampler descriptors (256 KiB)
    NMV2Lock _tier2HeapLock;
    std::atomic<bool> _tier2HeapsReady;
    NmV2ResourceInfo _tier2TexHeap;
    NmV2ResourceInfo _tier2SmpHeap;
    uint32_t _tier2TexNextSlot;
    uint32_t _tier2SmpNextSlot;
    std::vector<uint32_t> _tier2TexFreeSlots;
    std::vector<uint32_t> _tier2SmpFreeSlots;
    // Fence-quarantined freed Tier-2 descriptor slots: never zeroed or recycled while prior GPU
    // submissions referencing their gpuResourceID may still be executing.
    std::deque<std::pair<uint64_t, uint32_t>> _tier2TexRetireQueue;
    std::deque<std::pair<uint64_t, uint32_t>> _tier2SmpRetireQueue;
    NMV2Lock _airCompilerLock; // NMV2_AIR_COMPILER_LOCK: guards O(1) compiler lifecycle only (never held across nm_air_compile)
#if NM_V2_HAS_AIR_COMPILER
    std::shared_ptr<NmAirCompiler> _airCompiler;
    uint32_t _airCompilerActiveCompiles;
    uint64_t _airCompilerLastUseNs;       // guarded by NMV2_AIR_COMPILER_LOCK
    BOOL _airCompilerTeardownPending;     // guarded by NMV2_AIR_COMPILER_LOCK
    std::mutex _airInFlightMu;
    std::unordered_map<std::array<uint8_t, 32>, std::shared_ptr<NMV2AirInFlightCompile>,
                       NMV2AirCacheKeyHash> _airInFlight;
#endif
}
- (instancetype)initWithAcceleratorPort:(io_service_t)port;
#if NM_V2_HAS_AIR_COMPILER
- (std::shared_ptr<NmAirCompiler>)_acquireAirCompiler;
- (void)_releaseAirCompiler:(std::shared_ptr<NmAirCompiler>)comp;
#endif
- (void)_dispatchCompletion:(dispatch_block_t)block;
- (NMV2TransientBO *)_ensurePvtMemBOForTotalBytes:(uint64_t)totalBytes perItem:(uint32_t)perItem perWave:(BOOL)perWave;
- (uint32_t)_allocTier2TexSlotWithDwords:(const uint32_t[16])dwords;
- (void)_freeTier2TexSlot:(uint32_t)slot;
- (uint32_t)_allocTier2SmpSlotWithDwords:(const uint32_t[16])dwords;
- (void)_freeTier2SmpSlot:(uint32_t)slot;
- (BOOL)_borderAllocSlotWithRGBA:(const float[4])rgba outSlot:(uint32_t *)outSlot;
- (BOOL)_getTier2HeapTokensTex:(NmV2ResourceInfo *)outTex smp:(NmV2ResourceInfo *)outSmp;
- (NMV2TransientBO *)_popTransientBOForKind:(uint16_t)kind alignedBytes:(uint64_t)alignedBytes;
- (void)_recycleTransientBO:(NMV2TransientBO *)bo;
- (NMV2TransientBO *)_allocSharedArenaSliceForDevice:(id<MTLDevice>)device
                                              isDesc:(BOOL)isDesc
                                          sliceBytes:(size_t)sliceBytes
                                           outOffset:(uint64_t *)outOffset;
- (BOOL)_tryRecycleSharedTransientBoResource:(NmV2ResourceInfo)res epoch:(uint64_t)epoch;
- (void)_reapPendingSharedTransientBos;
- (uint64_t)_purgeTransientBoPool;
- (void)_scheduleIoSurfaceSweepForDeadlineNs:(uint64_t)deadlineNs;
- (void)_destroyMarkedIoSurfaceRoots:(NSArray<NMV2IoSurfaceRoot *> *)roots;
- (void)_reapPendingDestroyIoSurfaceRoots;
- (void)_sweepExpiredIoSurfaceRoots;
- (BOOL)_purgeIdleIoSurfaceRootsForFault:(BOOL)faulted bumpEpoch:(BOOL)bumpEpoch;
- (BOOL)_purgeIdleIoSurfaceRootsForFault:(BOOL)faulted
                               bumpEpoch:(BOOL)bumpEpoch
                  preserveLivePublishers:(BOOL)preserveLivePublishers;
- (BOOL)_hasIdleOrPendingIoSurfaceRoots;
- (NMV2IoSurfaceRoot *)_beginNoCopyHostImportRangeBase:(uint64_t)base
                                                 bytes:(uint64_t)bytes
                                                 outRc:(int32_t *)outRc;
- (void)_endNoCopyHostImportReservation:(NMV2IoSurfaceRoot *)reservation
                    failedRollbackInfo:(const NmV2ResourceInfo *)failedInfo;
- (NMV2NoCopyImportRoot *)_acquireNoCopyRootForDevice:(id<MTLDevice>)device
                                             pageBase:(uint64_t)pageBase
                                             pinBytes:(uint64_t)pinBytes
                                               wantRo:(BOOL)wantRo
                                            isManaged:(BOOL)isManaged
                                                outRc:(int32_t *)outRc;
- (void)_releaseNoCopyRoot:(NMV2NoCopyImportRoot *)root
        hasDeferredDealloc:(BOOL)hasDeferredDealloc
          outDestroyStatus:(uint32_t *)outStatus;
- (void)_releaseNoCopyRoot:(NMV2NoCopyImportRoot *)root
          outDestroyStatus:(uint32_t *)outStatus;
- (NMV2SmallBufferSlab *)_allocSmallBufferSliceBytes:(uint64_t)alignedBytes
                                           outOffset:(uint64_t *)outOffset
                                            outFresh:(BOOL *)outFresh;
- (void)_returnSmallBufferSliceToSlab:(NMV2SmallBufferSlab *)slab
                               offset:(uint64_t)offset
                                 size:(uint64_t)size;
- (void)_deferSmallBufferSliceRetireSlab:(NMV2SmallBufferSlab *)slab
                                     res:(const NmV2ResourceInfo &)res
                                  offset:(uint64_t)offset
                                    size:(uint64_t)size;
- (void)_reapPendingSmallBufSlices;
- (uint64_t)_purgeSmallBufferSlabsForFault:(BOOL)faulted;
- (void)_releaseIdleShaderAndSdsSlabs;
- (BOOL)_allocShaderBinaryBytes:(uint64_t)codeBytes
                          bytes:(const void *)srcBytes
                        outSlab:(NMV2ShaderBinarySlab *__autoreleasing *)outSlab
                        outInfo:(NmV2ResourceInfo *)outInfo
                          outRc:(int32_t *)outRc;
- (BOOL)_allocShaderBinaryBytes:(uint64_t)codeBytes
                          bytes:(const void *)srcBytes
                       immBytes:(uint64_t)immBytes
                         immSrc:(const void *)immSrc
                        outSlab:(NMV2ShaderBinarySlab *__autoreleasing *)outSlab
                        outInfo:(NmV2ResourceInfo *)outInfo
                   outImmOffset:(uint64_t *)outImmOffset
                          outRc:(int32_t *)outRc;
- (BOOL)_uploadPsoDrawStateWords:(const uint32_t *)words
                           count:(uint32_t)dwords
                         outSlab:(NMV2StateSegmentSlab *__autoreleasing *)outSlab
                           outVa:(uint64_t *)outVa;
- (void)_reapPendingOwnedBos;
- (BOOL)_popOwnedBoForKind:(uint16_t)kind
                allocBytes:(uint64_t)allocBytes
                    layout:(uint16_t)layout
               pixelFormat:(uint16_t)pixelFormat
                     width:(uint32_t)width
                    height:(uint32_t)height
               strideBytes:(uint32_t)strideBytes
               sampleCount:(uint32_t)sampleCount
                   outInfo:(NmV2ResourceInfo *)outInfo
                  outEpoch:(uint64_t *)outEpoch;
- (uint64_t)_currentOwnedBoPoolEpoch;
- (BOOL)_tryRecycleOwnedBo:(const NMV2PooledOwnedBo &)entry;
- (uint64_t)_trimExpiredOwnedTexBosAtNs:(uint64_t)nowNs;
- (uint64_t)_purgeOwnedBoPoolForFault:(BOOL)faulted;
- (void)_respondToMemoryPressure;
- (void)_notePoolTextureReuseBytes:(uint64_t)bytes ubwc:(BOOL)ubwc reinitialised:(BOOL)reinitialised;
- (void)_reclaimGpuMemoryForAllocFailure;
- (void)_trackVolatileResource:(id)res;
- (void)_untrackVolatileResource:(id)res;
- (void)_untrackVolatileResource:(id)res expectedGen:(uint64_t)expectedGen;
- (uint64_t)_purgeVolatileResourcesForce:(BOOL)force atNs:(uint64_t)nowNs;
- (void)_scheduleDebouncedMallocRelief;
- (id<MTLCommandQueue>)_internalUploadQueueForDevice:(id<MTLDevice>)device;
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
                                                outRc:(int32_t *)outRc;
- (void)_releaseIoSurfaceRoot:(NMV2IoSurfaceRoot *)root;
- (NMV2IoSurfaceShadowRoot *)_acquireShadowRootForDevice:(id<MTLDevice>)device
                                               iosurface:(IOSurfaceRef)iosurface
                                               physRange:(const NMV2PhysRange &)physRange
                                                   plane:(NSUInteger)plane
                                                   slice:(NSUInteger)slice
                                                 origBpr:(size_t)origBpr
                                             planeHeight:(size_t)planeHeight
                                        lastRowCopyBytes:(size_t)lastRowCopyBytes
                                             xr10Planes:(const NMV2XR10Planes &)xr10Planes
                                                   outRc:(int32_t *)outRc;
- (void)_releaseShadowRoot:(NMV2IoSurfaceShadowRoot *)root;
- (NSArray<NMV2IoSurfaceShadowRoot *> *)_findLiveShadowRootsOverlappingRange:(const NMV2PhysRange &)range;
- (void)_invalidateShadowRootsOverlappingRange:(const NMV2PhysRange &)range;
- (BOOL)_hasPendingShadowWritebackOverlappingRange:(const NMV2PhysRange &)range;
- (void)_waitForShadowRootWriteback:(NMV2IoSurfaceShadowRoot *)root;
- (void)_waitForPendingShadowWritebacksOverlappingRange:(const NMV2PhysRange &)range;
- (void)_waitForAllPendingShadowWritebacks;
- (BOOL)_hasLiveShadowRootOverlappingAnyDirectAccess:(const std::vector<NMV2DirectAccessRecord> &)accesses;
- (BOOL)_isRangeFaultedForShadow:(const NMV2PhysRange &)range;
- (int32_t)_beginDirectCpuCacheScopeForRanges:(const std::vector<NMV2PhysRange> &)ranges
                                  extraTokens:(const std::vector<NmV2ResourceInfo> &)extraTokens
                                  skipLeaseId:(uint64_t)skipLeaseId
                                   isCpuWrite:(BOOL)isCpuWrite
                             doPrepareCpuRead:(BOOL)doPrepareCpuRead
                                     outScope:(NMV2DirectRootCpuScope *)outScope
                                  outHasAlias:(BOOL *)outHasAlias;
- (void)_endDirectCpuCacheScope:(NMV2DirectRootCpuScope &)scope
                    writeRanges:(const std::vector<NMV2PhysRange> &)writeRanges
               writeExtraTokens:(const std::vector<NmV2ResourceInfo> &)writeExtraTokens;
- (void)_markDirectRootsCpuWrittenOverlappingRange:(const NMV2PhysRange &)range
                                       extraTokens:(const std::vector<NmV2ResourceInfo> &)extraTokens
                                       skipLeaseId:(uint64_t)skipLeaseId;
- (NSArray<NMV2IoSurfaceShadowRoot *> *)_registerCommittedShadowWritesForExplicitRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)explicitRoots
                                                                          writeRanges:(const std::vector<NMV2PhysRange> &)writeRanges
                                                            outCommittedDirectWriteId:(uint64_t *)outCommittedDirectWriteId;
- (void)_finishCommittedShadowWrites:(NSArray<NMV2IoSurfaceShadowRoot *> *)roots
               committedDirectWriteId:(uint64_t)committedDirectWriteId;
- (void)_markShadowRootsFaulted:(NSArray<NMV2IoSurfaceShadowRoot *> *)roots;
- (BOOL)_acquireSingleShadowReservation:(NMV2IoSurfaceShadowRoot *)root outFaulted:(BOOL *)outFaulted;
- (void)_releaseSingleShadowReservation:(NMV2IoSurfaceShadowRoot *)root;
- (BOOL)_acquireShadowReservationsForEntries:(NSArray<NMV2ShadowSyncEntry *> *)entries
                              directAccesses:(const std::vector<NMV2DirectAccessRecord> &)directAccesses
                            outMergedEntries:(NSArray<NMV2ShadowSyncEntry *> *__autoreleasing *)outMergedEntries
                            outDirectLeaseId:(uint64_t *)outDirectLeaseId
                                  outFaulted:(BOOL *)outFaulted;
- (int32_t)_commitBatchWithDirectLease:(uint64_t)leaseId
                                 batch:(NmV2CommandBatch *)batch
                              outFence:(uint64_t *)outFence
                            outFaulted:(BOOL *)outFaulted;
- (void)_endInFlightDirectLease:(uint64_t)leaseId fenceRetired:(BOOL)fenceRetired;
- (void)_retireOrDeferDirectLease:(uint64_t)leaseId
                         waitCode:(int32_t)wrc
                     fenceRetired:(BOOL)fenceRetired
                            fence:(uint64_t)fenceValue;
- (void)_releaseShadowReservationsForEntries:(NSArray<NMV2ShadowSyncEntry *> *)entries;
- (BOOL)_prepareShadowEntriesForSubmit:(NSArray<NMV2ShadowSyncEntry *> *)entries
                     selfDirectLeaseId:(uint64_t)selfDirectLeaseId
                              outError:(NSError **)outErr;
- (BOOL)_finalizeShadowEntriesAfterRetire:(NSArray<NMV2ShadowSyncEntry *> *)entries
                                 commitOk:(BOOL)commitOk
                             fenceRetired:(BOOL)fenceRetired
                                 outError:(NSError **)outErr;
- (void)_markDirectRootsCpuWrittenOverlappingRange:(const NMV2PhysRange &)range;
- (BOOL)_hasCommittedDirectWriteOverlappingLocked:(const NMV2PhysRange &)range;
- (BOOL)_hasFaultedDirectRangeOverlappingLocked:(const NMV2PhysRange &)range;
- (BOOL)_hasInFlightDirectAccessOverlappingLocked:(const NMV2PhysRange &)range
                                       writesOnly:(BOOL)writesOnly
                                      skipLeaseId:(uint64_t)skipLeaseId;
@end

#define NMV2_AIR_COMPILER_LOCK(st) NMV2_LOCK_RAW((st)->_airCompilerLock)

static inline bool nm_v2_bo_trim_enabled(void) { return nm_v2_cfg()->bo_trim_enabled; }
static inline bool nm_v2_pool_reinit_enabled(void) { return nm_v2_cfg()->pool_reinit_enabled; }

static inline void nm_v2_pool_reinit_clean_lines(const void *ptr, uint64_t len) {
#if defined(__aarch64__)
    if (!ptr || len == 0ULL) return;
    const uintptr_t start = (uintptr_t)ptr & ~(uintptr_t)63u;
    const uintptr_t end = (uintptr_t)ptr + (uintptr_t)len;
    for (uintptr_t a = start; a < end; a += 64u) {
        __asm__ volatile("dc civac, %0" : : "r"(a) : "memory");
    }
    __asm__ volatile("dsb sy" : : : "memory");
#else
    (void)ptr;
    (void)len;
#endif
}
// iceland NMX (patches 0039-): a built-in switch read the way nm-bo-trim=0 / nm-pool-reinit=0 are. Off for one

static inline bool nm_v2_nmx_switch_on(const char *env, const char *offWord) {
    return nm_v2_config_nmx_switch_on(env, offWord);
}
static inline bool nm_v2_rb_drain_enabled(void) { return nm_v2_cfg()->rb_drain_enabled; }
NMV2_PRIVATE BOOL nm_v2_force_sysmem_decide(uint32_t chip_id, const char *prog);
NMV2_PRIVATE BOOL nm_v2_force_sysmem(void);
static inline bool nm_v2_signal_fifo_enabled(void) { return nm_v2_cfg()->signal_fifo_enabled; }
NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2SignalFifoRouted;
NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2SignalFifoDirect;
NMV2_PRIVATE extern std::atomic<uint32_t> g_nmv2SignalFifoRt;

static inline uint32_t nm_v2_render_barrier_flush_arg(bool fbFetchOnly, bool drain) {
    return (fbFetchOnly && !drain) ? 2u : 1u;
}
// 0039's counters (per process, A840 only): render-encoder barriers, and of them the fragment -> fragment

NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2RbBarriers;
NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2RbRtBarriers;
static inline bool nm_v2_seal_writes_enabled(void) { return nm_v2_cfg()->seal_writes_enabled; }

static inline bool nm_v2_seal_wait_before_next(bool on, bool nextHasDeferredUbo) {
    return on && nextHasDeferredUbo;
}
// 0040's counters (per process): render passes that sealed the GPU buffer writes before them, segment waits for the
// next segment's UBO copies, residency sets applied at commit. Logged at the 1st, 8th, 64th, 512th, then every 1024th
// event of a process as
//   nmv2-seal-writes seals=<n> ubo_waits=<n> rs_commit=<n>

NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2SealPasses;
NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2SealUboWaits;
NMV2_PRIVATE extern std::atomic<uint64_t> g_nmv2SealRsCommit;
NMV2_PRIVATE void nm_v2_seal_note(std::atomic<uint64_t> &counter);

static constexpr uint64_t kNMV2TransientPoolMaxBoBytes = 4ULL * 1024ULL * 1024ULL;
static constexpr NSUInteger kNMV2TransientPoolMaxCount = 256u;
static constexpr size_t kNMV2PendingSharedTransientMax = 64u;
static constexpr uint64_t kNMV2TransientPoolMaxTotalBytesWs = 16ULL * 1024ULL * 1024ULL;
static constexpr uint64_t kNMV2TransientPoolMaxTotalBytesClient = 32ULL * 1024ULL * 1024ULL;
static constexpr uint64_t kNMV2TransientPoolIdleTtlNs = 1500ULL * 1000ULL * 1000ULL;
static constexpr uint64_t kNMV2DataArenaChunkBytesWs = 512ULL * 1024ULL;
static constexpr uint64_t kNMV2DataArenaChunkBytesClient = 1024ULL * 1024ULL;
// MTLBufferLayoutStrideDynamic / MTLAttributeStrideStatic (NSUIntegerMax); spelled out so older SDKs build.
static constexpr NSUInteger kNMV2BufferLayoutStrideDynamic = ~(NSUInteger)0;
// A6XX/A7XX VFD_VERTEX_BUFFER[i].STRIDE is 12 bits.
static constexpr NSUInteger kNMV2MaxVertexStride = 4095u;
static constexpr uint64_t kNMV2DescArenaChunkBytesWs = 1024ULL * 1024ULL;
static constexpr uint64_t kNMV2DescArenaChunkBytesClient = 1024ULL * 1024ULL;
static inline uint64_t nm_v2_transient_pool_max_bytes(void) {
    return nm_v2_is_window_server_proc() ? kNMV2TransientPoolMaxTotalBytesWs : kNMV2TransientPoolMaxTotalBytesClient;
}
static inline uint64_t nm_v2_data_arena_chunk_bytes(void) {
    return nm_v2_is_window_server_proc() ? kNMV2DataArenaChunkBytesWs : kNMV2DataArenaChunkBytesClient;
}
static inline uint64_t nm_v2_desc_arena_chunk_bytes(void) {
    return nm_v2_is_window_server_proc() ? kNMV2DescArenaChunkBytesWs : kNMV2DescArenaChunkBytesClient;
}
static inline NSUInteger nm_v2_iosurface_idle_max_count(void) {
    return nm_v2_is_window_server_proc() ? 128u : 32u;
}
// R9: coherent RO IOSurface imports (zero map/submit/complete CPU cache maintenance) were enabled by default.
// A830 (gen1): cross-process handed-off layers (WorkBuddy / Electron) are misjudged by
// nm_v2_iosurface_has_external_owner() (useCount=0, single local ref) and rejected from the idle cache every
// frame; the RO import then samples a torn-down / not-yet-written surface -> large black blocks in the composited
// layer. Live A/B (2026-12-19): ALLOW_RO=0 for WindowServer eliminated the blocks in 10/10 hover frames. Default
// RO off on A830; other chips keep the R9 default. Env override still wins (=1 force on, =0 force off).
static inline BOOL nm_v2_iosurface_allow_ro_import(void) {
    const int8_t env = nm_v2_config_iosurface_allow_ro_env();
    if (env >= 0) return env ? YES : NO;
    const uint32_t chip = nm_v2_desc_chip();
    // A830 only (gen1): cross-process handed-off layers are misjudged by nm_v2_iosurface_has_external_owner()
    // (useCount=0, single local ref) and rejected from the idle cache every frame; the RO import then samples a
    // torn-down / not-yet-written surface -> large black blocks (live A/B: ALLOW_RO=0 removed blocks in 10/10
    // hover frames). A840 (gen2) has no such evidence and keeps the R9 default.
    return !(chip == NM_ADRENO830_CHIP_ID || chip == NM_ADRENO830_CHIP_ID_KGSL);
}
static inline uint64_t nm_v2_iosurface_idle_max_bytes(void) {
    // M5-1 (ref UniXNU/NativeMetal@86fd9f7): allow up to 256 MiB idle budget so multi-window
    // event-driven apps do not evict live externally-owned UBWC/XR10 companion surfaces.
    return 256ULL * 1024ULL * 1024ULL;
}
static inline uint64_t nm_v2_iosurface_idle_ttl_ns(void) {
    return 1500ULL * 1000ULL * 1000ULL;
}
static inline uint64_t nm_v2_iosurface_evicting_headroom_bytes(void) {
    return nm_v2_is_window_server_proc() ? (32ULL * 1024ULL * 1024ULL) : (16ULL * 1024ULL * 1024ULL);
}
static constexpr uint64_t kNMV2IoSurfaceIdleMaxSingleBytes = 64ULL * 1024ULL * 1024ULL;
static inline NSUInteger nm_v2_pipeline_cache_max_entries(void) {
    return nm_v2_is_window_server_proc() ? 256u : 128u;
}
// Owned textures may pick the UBWC layout on A7XX (0 = host mock default A740) and on the A840. The layout
// (NM_LAYOUT_UBWC_4, nm_a740_compute_ubwc4_layout) is Mesa's fdl6 one, the same for a6xx..a8xx; the A840's
// UBWC 6.0 / highest bank bit 16 are mode-register values our kernel programs (hakios_iceland_gpu.c, from
// Linux a8xx_set_ubwc_config for kaanapali). The A830 stays linear + TILED_6_3.
static inline BOOL nm_v2_chip_uses_ubwc4(uint32_t chip_id) {
    return chip_id == 0u || chip_id == NM_ADRENO740_CHIP_ID || chip_id == NM_ADRENO750_CHIP_ID ||
           chip_id == NM_ADRENO840_CHIP_ID;
}
// On the A840 only colour render targets are UBWC by default: depth keeps TILED_6_3 and a colour
// texture that is not a render target keeps LINEAR, the layouts they have run with on the tablet.
// NM_A840_UBWC_DEPTH / NM_A840_UBWC_TEX (default on gen8) lift exactly those two restrictions.
static inline BOOL nm_v2_chip_ubwc_color_targets_only(uint32_t chip_id) {
    return chip_id == NM_ADRENO840_CHIP_ID;
}

// MTLDevice identity strings keyed on the chip id from GetDeviceInfo (A740 when unknown / host mock).
struct NMV2ChipIdentity {
    NSString *name;
    NSString *productName;
    NSString *familyName;
};
// Chips whose ir3 props include a7xx_gen3 (load_inline_uniforms_via_preamble_ldgk): A750, and the gen8 chips,
// which Mesa builds from [a7xx_base, a7xx_gen3, a8xx_base, ...] (freedreno_devices.py). Their constants are
// re-uploaded when the bindless base changes, as upstream does for A750.
static inline BOOL nm_v2_chip_has_a7xx_gen3_consts(uint32_t chip_id) {
    return chip_id == NM_ADRENO750_CHIP_ID || nm_chip_is_gen8(chip_id) != 0;
}

static inline NMV2ChipIdentity nm_v2_chip_identity(uint32_t chip_id) {
    if (chip_id == NM_ADRENO840_CHIP_ID) {
        return {@"Qualcomm Adreno 840 (NativeMetal V2)", @"Qualcomm Adreno 840", @"Adreno840"};
    }
    if (chip_id == NM_ADRENO750_CHIP_ID) {
        return {@"Qualcomm Adreno 750 (NativeMetal V2)", @"Qualcomm Adreno 750", @"Adreno750"};
    }
    if (chip_id == NM_ADRENO830_CHIP_ID || chip_id == NM_ADRENO830_CHIP_ID_KGSL) {
        return {@"Qualcomm Adreno 830 (NativeMetal V2)", @"Qualcomm Adreno 830", @"Adreno830"};
    }
    if (chip_id == NM_ADRENO740_CHIP_ID) {
        return {@"Qualcomm Adreno 740 (NativeMetal V2)", @"Qualcomm Adreno 740", @"Adreno740"};
    }
    // Unknown chip: never masquerade as A740. Surface the raw id so a wrong dispatch is visible.
    NSString *tag = [NSString stringWithFormat:@"Adreno (chip_id 0x%08x)", chip_id];
    return {tag, tag, tag};
}

static inline BOOL nm_v2_iosurface_has_external_owner(IOSurfaceRef s) {
    return (s != nullptr) && (CFGetRetainCount(s) > 1 || IOSurfaceGetUseCount(s) > 0);
}
static inline CFIndex nm_v2_root_local_owner_retains(NMV2IoSurfaceRoot *r, IOSurfaceRef ownerSurf) {
    if (!r || !ownerSurf) return 0;
    return (r->_iosurface == ownerSurf) ? 1 : 0;
}
static inline BOOL nm_v2_root_has_external_owner(NMV2IoSurfaceRoot *r, CFIndex extraStackRetains) {
    if (!r || !r->_iosurface) return NO;
    const CFIndex localRetains = nm_v2_root_local_owner_retains(r, r->_iosurface);
    return (CFGetRetainCount(r->_iosurface) > (localRetains + extraStackRetains) ||
            IOSurfaceGetUseCount(r->_iosurface) > 0);
}
// M5-1 (ref UniXNU/NativeMetal@86fd9f7): protect non-WindowServer live externally-owned
// UBWC/XR10 publisher roots from premature idle TTL or opportunistic memory-pressure eviction.
static inline BOOL nm_v2_root_is_live_companion_publisher(NMV2IoSurfaceRoot *r) {
    if (!r || !r->_isUbwcOrXr10Publisher || r->_res.token_id == 0 ||
        nm_v2_is_window_server_proc()) {
        return NO;
    }
    return nm_v2_root_has_external_owner(r, 0);
}

static constexpr uint32_t kNMV2GlSelBrokerQuery = 20u;
static constexpr uint32_t kNMV2GlSelBrokerRegPorts = 21u;
static constexpr uint32_t kNMV2GlSelBrokerUnreg = 22u;
static constexpr uint32_t kNMV2GlMaxDrawableDim = 16384u;
NMV2_PRIVATE io_connect_t nm_v2_device_gl_connect(NMV2DeviceState *st);
NMV2_PRIVATE int nm_v2_gl_window(NMV2DeviceState *st, uint32_t sid, uint64_t *mode,
                                 uint32_t *width, uint32_t *height);

@protocol NMV2GLAlignment
- (NSUInteger)linearTextureAlignmentBytes;
@end
@interface NMV2GLDrawable : NSObject {
@public
    NMV2Lock _lock;
    id _device;
    NMV2DeviceState *_st;
    uint32_t _sid;
    uint64_t _regGen;
    uint32_t _width;
    uint32_t _height;
    uint32_t _surfaceWidth;
    uint32_t _surfaceHeight;
    uint32_t _colorDepthMode;
    uint64_t _windowMode;
    IOSurfaceRef _surfs[2];
    mach_port_t _ports[2];
    int32_t _swapInterval;
    int32_t _swapLimit;
    uint32_t _swapRect[4];
}
- (instancetype)initWithDevice:(id)device;
- (int)clearDrawable;
- (uint32_t)width;
- (uint32_t)height;
- (uint32_t)surfaceWidth;
- (uint32_t)surfaceHeight;
- (uint64_t)windowMode;
- (int)setSwapRectX:(uint32_t)x y:(uint32_t)y w:(uint32_t)w h:(uint32_t)h;
- (int)setSwapInterval:(int32_t)interval limit:(int32_t)limit;
- (int)signalSharedEvent:(id)sharedEvent value:(uint64_t)value operation:(uint64_t)operation;
- (int)setDrawableSurface:(uint32_t)sid
                     mode:(uint64_t)mode
           colorDepthMode:(uint32_t)colorDepthMode
                     face:(uint32_t)face
                    level:(uint32_t)level
                 volatile:(uint32_t)isVolatile
              fixedSource:(uint32_t)fixedSource
             scaleOptions:(uint32_t)scaleOptions
              scaledWidth:(uint32_t)scaledWidth
             scaledHeight:(uint32_t)scaledHeight;
- (IOSurfaceRef)lookupIOSurfaceAtIndex:(uint64_t)index CF_RETURNS_RETAINED;
@end
static inline double nm_v2_uptime_sec(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

// Queue for the compile work of the asynchronous library / function / pipeline creation methods
// (`...completionHandler:`): the global queue at the caller's QoS, capped at USER_INITIATED, as Metal keeps
// the caller's QoS when it forwards a request to the compiler service. A background or utility caller's
// compiles stay at its priority instead of being raised to USER_INITIATED, where they compete with
// foreground work for the performance cores; a user-interactive caller's compile does not run at the

NMV2_PRIVATE dispatch_queue_t nm_v2_async_compile_queue(void);
NMV2_PRIVATE void nm_v2_dispatch_async_compile(dispatch_block_t block);

static inline uint64_t nm_v2_next_trace_id(void) {
    static std::atomic<uint64_t> sNextId{1};
    return sNextId.fetch_add(1, std::memory_order_relaxed);
}

// P0-3: ARM64e ABI-safe dynamic SPI fallback resolver shared by NMV2MetalDevice and NMV2Object.
// Inspects the exact ObjC method encoding on the matching macOS IOGPUMetal*/_MTL* reference class
// so methods returning structs/unions/arrays (passed via x8 / HFA / x0+x1) are NEVER bound to a

NMV2_PRIVATE BOOL nm_v2_resolve_ref_instance_method(Class cls, SEL selector, const char *refClassName);
NMV2_PRIVATE void nm_v2_register_spi_protocols(void);

@class NMV2RenderCommandEncoder;

@interface NMV2Object : NSObject {
@public
    uint64_t _globalTraceObjectID;
}
- (uint64_t)globalTraceObjectID;
+ (const char *)nmV2ReferenceIOGPUClassName;
@end

@interface NMV2ResourceGroup : NMV2Object {
@public
    NSArray *_resources;
}
- (BOOL)containsResource:(id<MTLResource>)resource;
@end

// ============================================================================
// Resource Objects: Buffer, Texture (Linear / Aliased Buffer / IOSurface), Heap
// ============================================================================
@class NMV2Heap;

@interface NMV2Buffer : NMV2Object <MTLBuffer> {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    NmV2ResourceInfo _rootRes;
    NMV2IoSurfaceRoot *_iosurfaceRoot;
    NMV2NoCopyImportRoot *_noCopyRoot; // nm03 P0-2: shared 16 KiB-aligned host import root BO
    NMV2SmallBufferSlab *_smallSlab;   // nm03 P0-3: owned 256 KiB small-buffer slab
    uint64_t _smallSliceOffset;
    uint64_t _smallSliceAllocSize;
    IOSurfaceRef _iosurface;
    NSUInteger _length;
    MTLResourceOptions _options;
    NMV2Heap *_heap;
    NSUInteger _heapOffset;
    std::atomic<uint64_t> _lastCpuWrittenEpoch;
    uint64_t _heapAllocSize;
    BOOL _aliasable;
    pid_t _responsiblePid;
    uint64_t _parentGPUAddress;
    uint64_t _parentGPUSize;
    void (^_deallocator)(void *pointer, NSUInteger length);
    void *_noCopyPtr;
    NSUInteger _noCopyLen;
    BOOL _isHostImport;
    BOOL _isGpuRo;               // nm04a Pillar 3: YES iff mapped RO (gpu_access_mask == 1)
    std::atomic<bool> _contentsTouched;
    uint64_t _ownedPoolEpoch;    // nm04a Pillar 3: non-zero when eligible for 64K..2M owned BO pool
    uint64_t _ownedPoolBucketBytes;
    NMV2PhysRange _physRange; // #510: populated for IOSurface / bytesNoCopy host buffers
    NMV2Lock _purgeLock;
    MTLPurgeableState _purgeableState;
    uint64_t _volatileSinceNs;
    uint64_t _purgedAllocBytes;
    uint32_t _childViewPinCount;
    std::atomic<uint64_t> _purgeGen;
    BOOL _backingPurged;
}
@property(copy, nullable) NSString *label;
@end

@class NMV2YCbCrConvBox;

@interface NMV2Buffer (NMV2LinearTexSPI)
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                          offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bytesPerRow
                                   bytesPerImage:(NSUInteger)bytesPerImage;
@end

@interface NMV2Texture : NMV2Object <MTLTexture> {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    NmV2ResourceInfo _rootRes; // Non-zero only when _res is a sub-view of an owned root IOSurface BO
    uint64_t _ownedPoolEpoch;    // nm04a Pillar 3: non-zero when eligible for owned BO pool
    uint64_t _ownedPoolAllocBytes;
    NMV2SmallBufferSlab *_smallSlab; // Sub-allocated <=64 KiB linear texture slice (zero kernel BO_ALLOC)
    uint64_t _smallSliceOffset;
    uint64_t _smallSliceAllocSize;
    NMV2IoSurfaceRoot *_iosurfaceRoot; // Live refcounted direct IOSurface root BO holder
    NMV2IoSurfaceShadowRoot *_iosurfaceShadowRoot; // #510: non-nil when plane 0 is 64B-pitched shadow BO
    NMV2IoSurfaceShadowRoot *_plane1ShadowRoot;    // #510: non-nil when bi-planar plane 1 is shadow BO
    BOOL _ownsShadowRootRef; // YES only on top-level wrapper; NO on child views (parent keeps root alive)
    NMV2PhysRange _physRange;        // #510: physical IOSurface/noCopy range of plane 0
    NMV2PhysRange _plane1PhysRange;  // #510: physical IOSurface range of plane 1 (bi-planar YCbCr)
    NmV2ResourceInfo _plane1Res; // Non-zero for bi-planar YCbCr (420v/420f/P010) plane 1 view
    MTLTextureDescriptor *_desc;
    NMV2Buffer *_parentBuffer; // Non-nil when aliasing a parent NMV2Buffer (#179.4)
    NMV2Texture *_parentTexture; // Non-nil for texture views (Layer 6B)
    NMV2Heap *_heap; // Non-nil when sub-allocated from NMV2Heap (Layer 6C)
    NSUInteger _heapOffset;
    uint64_t _heapAllocSize;
    IOSurfaceRef _iosurface;
    NSUInteger _iosurfacePlane;
    NSUInteger _bytesPerRow;
    NSUInteger _plane1BytesPerRow;
    NSUInteger _bytesPerImage;
    NSUInteger _bufferOffset;
    NSUInteger _baseMipLevel;
    NSUInteger _baseArrayLayer;
    NSUInteger _parentRelativeLevel;
    NSUInteger _parentRelativeSlice;
    uint32_t _layerSizeBytes;
    uint32_t _hwDescWidth;
    uint32_t _hwDescHeight;
    uint32_t _hwDescStride;
    uint32_t _hwDescMips;
    uint32_t _cachedWidth;
    uint32_t _cachedHeight;
    uint16_t _cachedSampleCount;
    uint16_t _cachedTexType;
    uint16_t _cachedStorageMode;
    uint8_t _descPodValid;
    float _minLodClamp;
    uint8_t _swizzle[4];
    NmV2LinearMipLayout _mipLayout;
    BOOL _hasMipLayout;
    uint16_t _nmPixelFormat;
    uint16_t _layout;
    uint32_t _hwSampleCount;
    BOOL _gpuReadOnly;
    BOOL _isImmutableGpuRo; // #912 P0-1: inherited from immutable-RO parent buffer (blocks BOTH GPU & CPU writes)
    BOOL _aliasable;
    BOOL _iosurfaceUseCounted;
    BOOL _isBufferShadow;
    NSUInteger _bufShadowOrigBpr;
    NSUInteger _bufShadowLastRowBytes;
    NSUInteger _bufShadowHeight;
    NSUInteger _bufShadowSlices;
    uint64_t _bufShadowSrcSliceStride;
    uint64_t _bufShadowDstSliceStride;
    uint32_t _cachedA740Descriptor[16];
    NMV2Lock _purgeLock;
    MTLPurgeableState _purgeableState;
    uint64_t _volatileSinceNs;
    uint64_t _purgedAllocBytes;
    uint32_t _childViewPinCount;
    std::atomic<uint64_t> _purgeGen;
    BOOL _backingPurged;
    BOOL _pinnedParentBuffer;
    BOOL _pinnedParentTexture;
    uint64_t _cachedA740DescGpuVa;
    // 0 = empty, 1 = being published, 2 = ready. Readers acquire on 2; the one publisher releases
    // after the descriptor words and VA are written, so no thread copies a half-written descriptor.
    std::atomic<uint8_t> _cachedA740DescState;
    uint32_t _tier2TexSlot;
    pid_t _responsiblePid;
    NMV2YCbCrConvBox *_ycbcrConv;
    // Immutable flag set at creation for IOSurface-backed textures & views so hot encoder
    // texture-binding paths skip IOSurface checks and parent walks with zero overhead.
    BOOL _hasIosurfaceBacking;
}
@property(copy, nullable) NSString *label;
- (BOOL)_packA740Descriptor:(uint32_t[16])outDwords;
- (uint64_t)_sliceStrideForMipLevel:(NSUInteger)level pitch:(NSUInteger)pitch height:(NSUInteger)lh;
- (BOOL)_resolveMipLevel:(NSUInteger)level
                   slice:(NSUInteger)slice
               outOffset:(uint64_t *)outOffset
                outPitch:(NSUInteger *)outPitch
                outWidth:(NSUInteger *)outWidth
               outHeight:(NSUInteger *)outHeight;
- (IOSurfaceRef)_effectiveIoSurface;
@end

static inline uint32_t nm_v2_tex_hw_sample_count(NMV2Texture *tex) {
    if (!tex) return 1u;
    if (tex->_hwSampleCount != 0u) return tex->_hwSampleCount;
    return (tex->_desc && tex->_desc.sampleCount) ? (uint32_t)tex->_desc.sampleCount : 1u;
}

@interface NMV2Heap : NMV2Object <MTLHeap> {
@public
    NMV2Lock _lock;
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NmV2ResourceInfo _res;
    MTLHeapDescriptor *_desc;
    std::vector<std::pair<uint64_t, uint64_t>> _freeRanges;
    uint64_t _usedBytes;
    MTLPurgeableState _purgeableState;
    uint64_t _volatileSinceNs;
    uint64_t _purgedAllocBytes;
    std::atomic<uint64_t> _purgeGen;
    BOOL _backingPurged;
}
@property(copy, nullable) NSString *label;
- (BOOL)_allocateOffset:(uint64_t *)outOffset
                   size:(uint64_t)size
                  align:(uint64_t)align
         explicitOffset:(NSUInteger)explicitOff
      hasExplicitOffset:(BOOL)hasExplicit;
- (void)_reclaimAliasableRangeOffset:(uint64_t)offset size:(uint64_t)size;
@end

@interface NMV2ResidencySet : NMV2Object <MTLResidencySet> {
@public
    NMV2Lock _lock;
    __weak id<MTLDevice> _device;
    NSString *_label;
    NSMutableOrderedSet<id<MTLAllocation>> *_pending;
    NSArray<id<MTLAllocation>> *_committed;
    uint64_t _allocatedSize;
    BOOL _resident;
}
- (NSArray<id<MTLAllocation>> *)_snapshotAllocations;
@end

// ============================================================================
// Shader / Pipeline / State / Sync Objects
// ============================================================================
static constexpr uint32_t kNMV2MaxInlineSamplers = 16;

struct NMV2InlineSamplerSlot {
    uint32_t slot;          // 176..191
    uint32_t dwords[16];    // Pre-packed A740 64B sampler descriptor
};

// Reflection & stitch graph metadata types live in NMV2Reflection.{h,mm}.

static constexpr uint32_t kNMV2MaxComputeBufferSlots = 31;

@class NMV2Library;

@interface NMV2Function : NMV2Object <MTLFunction> {
@public
    NMV2Lock _lock;
    __weak id<MTLDevice> _device;
    __weak NMV2Library *_parentLibrary;
    NSString *_name;
    NSString *_specializedName;
    MTLFunctionType _functionType;
    MTLFunctionOptions _options;
    NSData *_metallibData; // Optional raw MTLB/FAT32 bytes for on-demand air-to-nir compilation
    id _appleFunction; // Retained Apple _MTLFunctionInternal when bridged from GLCoreIR SPI
    NSData *_glirData; // Raw Apple GLCoreIR/GLIR/GLESIR bytecode awaiting libGLDPlugin -> AIR compilation
    NSData *_glirPluginData; // Optional pluginData passed via newFunctionWithPluginData:bitcodeType:
    NSData *_pluginReturnData; // Serialized binary plist returned by libGLDPlugin for pipeline reflection
    uint8_t _glirBitcodeType;
    BOOL _glirCompiled;
    NSData *_specializedBitcodeData; // Cached wrapped AIR bitcode specialized via Apple _MTLLibrary for DAG stitching
    NSArray *_dependentLibraries; // MTLCompileOptions.libraries of the owning library (linked at compile)
    BOOL _isStitched;
    NMV2StitchGraphData *_stitchData;
    MTLFunctionConstantValues *_constantValuesSnapshot;
    NSDictionary<NSString *, MTLFunctionConstant *> *_functionConstantsDictionary;
    NSSet<NSNumber *> *_declaredFunctionConstantIndices;
    BOOL _hasFunctionConstantMetadata;
    BOOL _stitchReflectionParsed;
    NSArray *_stitchArguments;
    id _stitchReturnType;
    // Pipeline reflection arguments from AIR metadata, built on first request (guarded by _lock).
    NSArray<NMV2Argument *> *_airReflectionArguments;
    BOOL _hasAirReflectionArguments;
    NSData *_ir3Bytecode;  // Must be non-empty compiled A740 IR3 before PSO creation (Contract 7)
    NSData *_immWordsData; // Optional IR3 immediate constant words (multiple of 4B)
    uint32_t _immConstOffsetVec4;
    int32_t _constsUboIdx;
    uint32_t _constantDataOffset;
    uint32_t _constantDataSize;
    uint32_t _constlenVec4s;
    uint32_t _instrlenBlocks;
    uint32_t _fullRegs;
    uint32_t _halfRegs;
    uint32_t _branchstack;
    uint32_t _sharedSizeBytes;
    uint32_t _pvtmemSizeBytes;
    BOOL _pvtmemPerWave;
    uint32_t _vsDriverParamOffsetVec4;
    uint32_t _vsDriverParamDwords;
    BOOL _vsWritesPsize;
    uint32_t _vsClipMask;
    uint32_t _shaderFlags;
    // Compute system-value regids (initialized to 0xFC in -init, #199.2).
    uint32_t _csLocalIdRegid;
    uint32_t _csWgidConstid;
    uint32_t _csWgsizeConstid;
    uint32_t _csNumWorkgroupsConstid;
    uint32_t _csMaxWaves;
    uint32_t _csMaxTotalThreads;
    BOOL _csHasBarrier;
    // Graphics VS/FS linkage metadata (initialized to 0xFC/255 in -init so r0.x==0 is valid, #199.2).
    uint32_t _vpcStride;
    uint32_t _posLoc;
    uint32_t _psizeLoc;
    uint32_t _numNonposVar;
    uint32_t _vsOutCount;
    uint32_t _vfdVertexRegid;
    uint32_t _vfdInstanceRegid;
    uint32_t _psIjPerspPixelRegid;
    uint32_t _psOutputRegid;
    uint32_t _psSysvalRegs;
    uint32_t _fsMrtRegid[8];
    uint32_t _fsMrtHalfMask;
    uint32_t _fsOutputConstMask;
    uint32_t _fsDepthRegid;
    uint32_t _fsSmaskOutRegid;
    // P0-1 full FS sysval / barycentric / VPC reflection fields (unused regids = 0xFC, locs = 255).
    uint32_t _fsFragcoordCompmask;
    uint32_t _fsFaceRegid;
    uint32_t _fsSampleIdRegid;
    uint32_t _fsSampleMaskInRegid;
    uint32_t _fsCoordXyRegid;
    uint32_t _fsCoordZwRegid;
    uint32_t _fsStencilrefRegid;
    uint32_t _fsIjRegid[7];
    uint32_t _fsLinkFlags;
    uint32_t _vsOutReg[4];
    uint32_t _vsVpcDst[4];
    NmV2FsPrefetchDesc _fsPrefetch;
    NMV2InlineSamplerSlot _inlineSamplers[kNMV2MaxInlineSamplers];
    uint32_t _inlineSamplerCount;
    // Binding reflection bitmasks (#203.1 UBO vs SSBO, #203.4 R/W hazard tracking,
    // Layer 2 FB fetch mask, #206 subgroup_size & argbuf slot detection).
    uint32_t _uboSlotMask;
    uint32_t _usedBufSlotMask;
    uint32_t _rwBufSlotMask;
    uint64_t _rwTexSlotMaskLo;
    uint64_t _rwTexSlotMaskHi;
    uint32_t _fbFetchMask;
    uint32_t _subgroupSize;
    // Highest bindless descriptor slot (< NM_A740_BINDLESS_SLOT_COUNT) the shader can read according to its
    // binding reflection; graphics FAST_BINDLESS slices are sized to cover it even when nothing is bound there.
    uint32_t _maxReflectedBindlessSlot;
    uint64_t _reflectedSlotMask[4];
    BOOL _hasReflectedSlotMask;
    BOOL _usesArgbufSlots;
    BOOL _usesBufferVaTable;
    BOOL _usesCsMipViews;
    uint32_t _dynTgSlotCount;
    uint32_t _dynTgSlots[kNMV2MaxComputeBufferSlots];
    BOOL _usesDescSet1;
    BOOL _hasBindingReflection;
    uint8_t _bitCodeHash[32];
    uint8_t _fcHash[32];
#if NM_V2_HAS_AIR_COMPILER
    NmAirCompiledShader _airCompiled;
    BOOL _hasAirCompiled;
    // Non-nil when `_airCompiled` is borrowed from this (immutable, cached) function, which owns and
    // frees it; see nm_v2_clone_compiled_function().
    NMV2Function *_airCompiledOwner;
#endif
    uint64_t _stageSerial;
}
@property(copy, nullable) NSString *label;
- (const void *)bitCodeHash;
- (void)_ensureFunctionConstantMetadata;
- (BOOL)_ensureGlirCompiled:(NSError **)error;
- (NSData *)_pluginReturnDataLocked;
- (NSArray<NMV2Argument *> *)_airReflectionArguments;
@end

@interface NMV2Function (NMV2MetadataCopySPI)
- (void)_copyFunctionConstantMetadataFrom:(NMV2Function *)proto;
@end

@interface NMV2FunctionHandle : NMV2Object <MTLFunctionHandle> {
@public
    __weak id<MTLDevice> _device;
    NMV2Function *_function;
    MTLFunctionType _functionType;
    NSString *_name;
}
@end

@interface NMV2VisibleFunctionTable : NMV2Object <MTLVisibleFunctionTable> {
@public
    __weak id<MTLDevice> _device;
    NSUInteger _functionCount;
    NSMutableArray *_entries;
}
@property(copy, nullable) NSString *label;
@end

enum NMV2ArgBufFieldKind : uint32_t {
    kNMV2ArgBufConstant = 0u,
    kNMV2ArgBufBuffer   = 1u,
    kNMV2ArgBufTexture  = 2u,
    kNMV2ArgBufSampler  = 3u,
    kNMV2ArgBufVft      = 4u,
};
#if NM_V2_HAS_AIR_REFLECTION_TYPES
static_assert(static_cast<uint32_t>(kNMV2ArgBufConstant) == static_cast<uint32_t>(NM_AIR_ARGBUF_CONSTANT) &&
              static_cast<uint32_t>(kNMV2ArgBufBuffer) == static_cast<uint32_t>(NM_AIR_ARGBUF_BUFFER) &&
              static_cast<uint32_t>(kNMV2ArgBufTexture) == static_cast<uint32_t>(NM_AIR_ARGBUF_TEXTURE) &&
              static_cast<uint32_t>(kNMV2ArgBufSampler) == static_cast<uint32_t>(NM_AIR_ARGBUF_SAMPLER) &&
              static_cast<uint32_t>(kNMV2ArgBufVft) == static_cast<uint32_t>(NM_AIR_ARGBUF_VFT),
              "NMV2ArgBufFieldKind must match NmAirArgBufFieldKind");
#endif

struct NMV2ArgBufSlotEntry {
    uint32_t argument_index;
    uint32_t kind;
    uint32_t byte_offset;
    uint32_t byte_size;
    uint32_t nested_layout;
};

struct NMV2ArgBufLayoutEntry {
    uint32_t encoded_length;
    uint32_t alignment;
    uint32_t slot_start;
    uint32_t slot_count;
};

struct NMV2ArgBufTable {
    std::vector<NMV2ArgBufLayoutEntry> layouts;
    std::vector<NMV2ArgBufSlotEntry> slots;
};

@interface NMV2ArgumentEncoder : NMV2Object <MTLArgumentEncoder> {
@public
    __weak id<MTLDevice> _device;
    NSUInteger _encodedLength;
    NSUInteger _alignment;
    std::shared_ptr<NMV2ArgBufTable> _table;
    uint32_t _layoutIndex;
    std::unordered_map<uint32_t, NMV2ArgBufSlotEntry> _slotMap;
    NMV2Buffer *_argBuffer;
    NSUInteger _argOffset;
    uint8_t *_argBasePtr;
}
@property(copy, nullable) NSString *label;
+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                             table:(std::shared_ptr<NMV2ArgBufTable>)table
                       layoutIndex:(uint32_t)layoutIndex;
+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                       descriptors:(NSArray<MTLArgumentDescriptor *> *)arguments;
+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                     bufferBinding:(id<MTLBufferBinding>)binding;
@end

@interface NMV2Library : NMV2Object <MTLLibrary> {
@public
    __weak id<MTLDevice> _device;
    NSData *_metallibData;
    NMV2Lock _appleLibLock;
    id _appleLibrary;
    NSMutableDictionary<NSString *, NMV2Function *> *_functions;
    NSMutableArray<NSString *> *_externFunctionNames;
    BOOL _shaderValidationEnabled;
    NSString *_overrideTriple;
    // From the MTLCompileOptions a source library was compiled with.
    MTLLibraryType _libraryType;
    NSString *_installName;
    NSArray *_dependentLibraries;
    // Compiled entry points by (name, function-constant hash), see -newFunctionWithName:constantValues:error:.
    NMV2Lock _specCacheLock;
    NSMutableDictionary<NSString *, NMV2Function *> *_specializedFuncCache;
    uint64_t _diagSpecCacheHits;
    uint64_t _diagSpecCacheMisses;
}
@property(copy, nullable) NSString *label;
@end

// MTLDynamicLibrary over an NMV2Library: its functions are linked into pipelines that list it in
// preloadedLibraries / insertLibraries, or whose library was compiled against it (MTLCompileOptions.libraries).
@interface NMV2DynamicLibrary : NMV2Object <MTLDynamicLibrary> {
@public
    __weak id<MTLDevice> _device;
    NMV2Library *_library;
    NSString *_installName;
}
@property(copy, nullable) NSString *label;
@end
struct NMV2SavedPassBegin {
    NmV2RenderPassDesc rp;
    NmV2RenderAttachmentDesc resolveColors[8];
    uint32_t resolveMask;
    BOOL hasSepStencil;
    NmV2RenderAttachmentDesc sepStencilAtt;
    uint32_t renderArrayLen;
    BOOL hasVisDesc;
    NmV2VisibilityPassDesc visDesc;
    BOOL valid;
};
struct NMV2XRMasks {
    uint64_t packed = 0, words = 0, srgb = 0;
    void add(uint16_t format, unsigned index) {
        const auto bit = 1ULL << index;
        if (!nm_v2_is_xr10_format(format)) return;
        if (format == NM_FMT_BGRA10_XR_UNORM || format == NM_FMT_BGRA10_XR_SRGB) words |= bit;
        else packed |= bit;
        if (format == NM_FMT_BGRA10_XR_SRGB || format == NM_FMT_BGR10_XR_SRGB) srgb |= bit;
    }
    bool operator==(const NMV2XRMasks &) const = default;
};

@interface NMV2ComputePipelineState : NMV2Object <MTLComputePipelineState> {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NMV2Function *_function;
    NSArray<NMV2Function *> *_linkedFunctions;
    NmV2ResourceInfo _shaderRes;
    NMV2ShaderBinarySlab *_shaderSlab; // nm03 P0-3: retains parent shader binary slab
    NMV2TransientBO *_pvtmemBO;
    uint32_t _pvtmemSizePerItem;
    uint32_t _pvtmemTotalSize;
    BOOL _pvtmemPerWave;
    BOOL _hasAirCompiled;
    uint32_t _constlenVec4s;
    uint32_t _instrlenBlocks;
    uint32_t _fullRegs;
    uint32_t _halfRegs;
    uint32_t _branchstack;
    uint32_t _sharedSizeBytes;
    uint32_t _threadsizeMode;
    uint32_t _reflectFlags;
    uint32_t _localIdRegid;
    uint32_t _wgidConstid;
    uint32_t _wgsizeConstid;
    uint32_t _wgoffsetConstid;
    uint32_t _maxWaves;
    uint32_t _maxTotalThreads;
    BOOL _hasBarrier;
    int32_t _constsUboIdx;
    uint32_t _constantDataOffset;
    uint32_t _constantDataSize;
    NSData *_immWords;
    uint32_t _immConstOffsetVec4;
    uint64_t _immWordsOffset;
    uint32_t _immWordsVec4s;
    uint32_t _uboSlotMask;
    uint32_t _usedBufSlotMask;
    uint32_t _rwBufSlotMask;
    uint32_t _maxBindlessSlot;
    uint64_t _reflectedSlotMask[4];
    BOOL _hasReflectedSlotMask;
    uint64_t _rwTexSlotMaskLo;
    uint64_t _rwTexSlotMaskHi;
    uint32_t _subgroupSize;
    BOOL _usesArgbufSlots;
    BOOL _usesBufferVaTable;
    BOOL _usesCsMipViews;
    uint32_t _dynTgSlotCount;
    uint32_t _dynTgSlots[kNMV2MaxComputeBufferSlots];
    BOOL _hasBindingReflection;
    NMV2InlineSamplerSlot _inlineSamplers[kNMV2MaxInlineSamplers];
    uint32_t _inlineSamplerCount;
    NSString *_label;
    MTLLinkedFunctions *_linkedFunctionsDescriptor;
    NSArray *_preloadedLibraries;
    NSMutableDictionary<NSNumber *, id> *_tpgSpecCache;
    NSMutableDictionary<NSString *, id> *_variantSpecCache;
    NMV2Lock _lock;
    BOOL _isTpgSpecialized;
    BOOL _hasStageIn;
    uint32_t _stageInRegionBufSlot;
    uint32_t _csRequiredThreads;
#if NM_V2_HAS_AIR_COMPILER
    NmAirStageInput _stageInLayout;
#endif
}
@property(readonly, nullable) NSString *label;
- (NMV2ComputePipelineState *)_specializedPipelineForThreadsPerThreadgroup:(MTLSize)tpg;
- (NMV2ComputePipelineState *)_specializedVariantWithCubicMask:(uint32_t)cubicMask
                                                     xrMasks:(const NMV2XRMasks &)xr
                                               requiredThreads:(uint32_t)reqThreads;
@end

static constexpr uint32_t kNMV2MaxVertexBindings = 32;
static constexpr uint32_t kNMV2MaxVertexAttrs = 32;

@interface NMV2RenderPipelineState : NMV2Object <MTLRenderPipelineState> {
@public
    MTLRenderPipelineDescriptor *_xrDescriptor;
    NMV2XRMasks _xrInputs;
    uint32_t _xrOutputs;
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NMV2Function *_vertexFunction;
    NMV2Function *_fragmentFunction;
    NSArray<NMV2Function *> *_vertexLinkedFunctions;
    NSArray<NMV2Function *> *_fragmentLinkedFunctions;
    NmV2ResourceInfo _vsRes;
    NmV2ResourceInfo _fsRes;
    NmV2ResourceInfo _binVsRes;          // M3-4: optional A830 position-only BinningVS binary BO
    NMV2ShaderBinarySlab *_vsShaderSlab; // nm03 P0-3: retains parent VS shader slab
    NMV2ShaderBinarySlab *_fsShaderSlab; // nm03 P0-3: retains parent FS shader slab
    NMV2ShaderBinarySlab *_binVsShaderSlab; // M3-4: retains parent BinningVS shader slab
    NMV2StateSegmentSlab *_sdsSlab;      // nm04a Pillar 2: pre-compiled CP_SET_DRAW_STATE group 0 BO
    NMV2StateSegmentSlab *_binSdsSlab;   // M3-4: pre-compiled BinningVS CP_SET_DRAW_STATE group 0 BO
    BOOL _openGLModeEnabled;
    uint64_t _sdsVa;
    uint64_t _sdsEpoch;                  // #912 P1-4: matches NMV2DeviceState::_smallBufEpochAtomic
    uint32_t _sdsDwords;
    uint64_t _binSdsVa;
    uint64_t _binSdsEpoch;
    uint32_t _binSdsDwords;
    uint32_t _binSidebandEncoded;        // bit 7 valid, bits 3:0 = Gen8 PC_VS_INPUT_CNTL.sideband_cnt
    uint64_t _psoUid;                    // vsc_r7: monotonic per-PSO ID for fast-key pipeline binds
    NMV2TransientBO *_vsPvtMemBO;
    NMV2TransientBO *_fsPvtMemBO;
    NmV2RenderPipelineDesc _descTemplate;
    NmV2RenderPipelineMrtExt _mrtExt;
    BOOL _hasMrtExt;
    NmV2RenderPipelineLinkageExt _linkageExt;
    BOOL _hasLinkageExt;
    NmV2RenderPipelineExt2 _ext2;
    BOOL _hasExt2;
    NmV2FsPrefetchDesc _fsPrefetch;
    int32_t _vsConstsUboIdx;
    uint32_t _vsConstantDataOffset;
    uint32_t _vsConstantDataSize;
    int32_t _fsConstsUboIdx;
    uint32_t _fsConstantDataOffset;
    uint32_t _fsConstantDataSize;
    NSData *_vsImmWords;
    uint32_t _vsImmConstOffsetVec4;
    uint64_t _vsImmWordsOffset;
    uint32_t _vsImmWordsVec4s;
    NSData *_fsImmWords;
    uint32_t _fsImmConstOffsetVec4;
    uint64_t _fsImmWordsOffset;
    uint32_t _fsImmWordsVec4s;
    uint32_t _uboSlotMask;
    uint32_t _rwBufSlotMask;
    uint64_t _rwTexSlotMaskLo;
    uint64_t _rwTexSlotMaskHi;
    uint32_t _usedBufSlotMask;
    uint32_t _vsUsedBufSlotMask;
    uint32_t _fsUsedBufSlotMask;
    uint32_t _vsUboSlotMask;
    uint32_t _vsRwBufSlotMask;
    uint64_t _vsRwTexSlotMaskLo;
    uint64_t _vsRwTexSlotMaskHi;
    uint32_t _fsUboSlotMask;
    uint32_t _fsRwBufSlotMask;
    uint64_t _fsRwTexSlotMaskLo;
    uint64_t _fsRwTexSlotMaskHi;
    uint32_t _fsFbFetchMask;
    uint32_t _maxBindlessSlot;   // max of the VS and FS reflected slots (shared descriptor set 0)
    uint32_t _vsMaxBindlessSlot;
    uint32_t _fsMaxBindlessSlot;
    uint64_t _reflectedSlotMask[4];
    uint64_t _vsReflectedSlotMask[4];
    uint64_t _fsReflectedSlotMask[4];
    BOOL _hasReflectedSlotMask;
    BOOL _vsHasReflectedSlotMask;
    BOOL _fsHasReflectedSlotMask;
    BOOL _usesArgbufSlots;
    BOOL _vsUsesArgbufSlots;
    BOOL _fsUsesArgbufSlots;
    BOOL _vsUsesBufferVaTable;
    BOOL _isPostTessVertex;
    uint8_t _tessPatchType;
    uint8_t _tessControlPointCount;
    BOOL _tessUsesCpTable;
    MTLTessellationPartitionMode _tessPartitionMode;
    MTLTessellationControlPointIndexType _tessCpIndexType;
    MTLWinding _tessOutputWinding;
    BOOL _tessFactorScaleEnabled;
    BOOL _fsUsesBufferVaTable;
    BOOL _fsUsesDescSet1;
    BOOL _hasBindingReflection;
    BOOL _vsZeroBindlessFast;
    BOOL _fsZeroBindlessFast;
    BOOL _vsHasBindingReflection;
    BOOL _fsHasBindingReflection;
    NMV2InlineSamplerSlot _inlineSamplers[kNMV2MaxInlineSamplers];
    uint32_t _inlineSamplerCount;
    NMV2InlineSamplerSlot _vsInlineSamplers[kNMV2MaxInlineSamplers];
    uint32_t _vsInlineSamplerCount;
    NMV2InlineSamplerSlot _fsInlineSamplers[kNMV2MaxInlineSamplers];
    uint32_t _fsInlineSamplerCount;
    uint32_t _vertexBindingSlotMap[kNMV2MaxVertexBindings];
    uint32_t _vertexBindingStrides[kNMV2MaxVertexBindings];
    uint32_t _vertexBindingPerInstance[kNMV2MaxVertexBindings];
    uint64_t _vertexBindingBaseOffsets[kNMV2MaxVertexBindings];
    uint32_t _vertexBindingDynamicStrideMask; // bit i: binding i uses MTLBufferLayoutStrideDynamic
    uint32_t _vertexBindingCount;
    NmV2VertexAttrDesc _vertexAttrs[kNMV2MaxVertexAttrs];
    uint32_t _vertexAttrCount;
    NSString *_label;
}
@property(readonly, nullable) NSString *label;
@end
static constexpr uint32_t kNMV2SamplerLodCacheSize = 4u;

@interface NMV2SamplerState : NMV2Object <MTLSamplerState> {
@public
    __weak id<MTLDevice> _device;
    uint32_t _a740Descriptor[16];
    NmA740SamplerDescParams _params; // what _a740Descriptor was packed from (for per-draw LOD overrides)
    BOOL _hasParams;
    NMV2Lock _lodCacheLock;
    float _lodCacheMin[kNMV2SamplerLodCacheSize];
    float _lodCacheMax[kNMV2SamplerLodCacheSize];
    float _lodCacheBias[kNMV2SamplerLodCacheSize];
    NMV2SamplerState *_lodCacheState[kNMV2SamplerLodCacheSize];
    uint32_t _lodCacheCount;
    uint32_t _lodCacheNext;
    uint32_t _tier2SmpSlot;
    BOOL _isCubic;
    NSString *_label;
}
@property(readonly, nullable) NSString *label;
@end

// Metal's set*SamplerState:lodMinClamp:lodMaxClamp:[lodBias:] override the sampler's LOD range for this
// binding only. Returns `sampler` itself when nothing changes, otherwise caches a re-packed clone in a
// 4-slot inline cache on the source sampler (inspired by ios-on-switch-lmao clampedSampler cache).

@interface NMV2DepthStencilState : NMV2Object <MTLDepthStencilState> {
@public
    __weak id<MTLDevice> _device;
    uint32_t _depthTestEnable;
    uint32_t _depthWriteEnable;
    uint32_t _depthCompareFunc;
    uint32_t _stencilEnable;
    uint32_t _stencilFrontWord;
    uint32_t _stencilBackWord;
    uint8_t _stencilFrontReadMask;
    uint8_t _stencilBackReadMask;
    uint8_t _stencilFrontWriteMask;
    uint8_t _stencilBackWriteMask;
    NSString *_label;
}
@property(readonly, nullable) NSString *label;
@end

@interface NMV2Event : NMV2Object <MTLEvent> {
@public
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    NSCondition *_cond;
    uint64_t _signaledValue;
    NmV2ResourceInfo _eventRes;
    NMV2SmallBufferSlab *_smallSlab;
    uint64_t _smallSliceOffset;
    uint64_t _smallSliceAllocSize;
    BOOL _enableBarrier;
}
@property(copy, nullable) NSString *label;
- (BOOL)_waitForValue:(uint64_t)targetValue timeoutSeconds:(double)timeoutSec;
- (void)_signalFromGpuOrCpu:(uint64_t)newValue;
@end

@interface NMV2SharedEventListenerEntry : NSObject {
@public
    uint64_t _targetValue;
    dispatch_queue_t _queue;
    MTLSharedEventNotificationBlock _block;
}
@end
@interface NMV2SharedEvent : NMV2Event <MTLSharedEvent> {
@public
    NSMutableArray<NMV2SharedEventListenerEntry *> *_listeners;
    id _ioSurfaceSharedEvent;
    uint64_t _lastLocalSignaledValue;
    uint32_t _consecutiveTimeouts;
    BOOL _everExternallySignaled;
}
@property uint64_t signaledValue;
- (instancetype)initWithIOSurfaceSharedEvent:(id)iosEv;
- (mach_port_t)eventPort;
- (uint64_t)labelTraceID;
@end

@interface NMV2Fence : NMV2Object <MTLFence> {
@public
    __weak id<MTLDevice> _device;
}
@property(copy, nullable) NSString *label;
@end

@interface NMV2BinaryArchive : NMV2Object <MTLBinaryArchive> {
@public
    __weak id<MTLDevice> _device;
    NSString *_label;
    NMV2Lock _lock;
#if NM_V2_HAS_AIR_CACHE
    NmAirArchive *_archive;
#endif
}
@property(copy, nullable) NSString *label;
@end
typedef struct {
    uint64_t key[2];
} NMV2TextureLayoutWatermark;

static inline BOOL nm_v2_texture_layout_block_metrics(MTLPixelFormat mtlFmt,
                                                      uint32_t *outBw,
                                                      uint32_t *outBh,
                                                      uint32_t *outBpp) {
    uint32_t bw = 1u, bh = 1u, bpp = 0u;
    switch (mtlFmt) {
        // BC1..BC7 (4x4 blocks)
        case MTLPixelFormatBC1_RGBA:
        case MTLPixelFormatBC1_RGBA_sRGB:
        case MTLPixelFormatBC4_RUnorm:
        case MTLPixelFormatBC4_RSnorm:
            bw = 4u; bh = 4u; bpp = 8u; break;
        case MTLPixelFormatBC2_RGBA:
        case MTLPixelFormatBC2_RGBA_sRGB:
        case MTLPixelFormatBC3_RGBA:
        case MTLPixelFormatBC3_RGBA_sRGB:
        case MTLPixelFormatBC5_RGUnorm:
        case MTLPixelFormatBC5_RGSnorm:
        case MTLPixelFormatBC6H_RGBFloat:
        case MTLPixelFormatBC6H_RGBUfloat:
        case MTLPixelFormatBC7_RGBAUnorm:
        case MTLPixelFormatBC7_RGBAUnorm_sRGB:
            bw = 4u; bh = 4u; bpp = 16u; break;

        // ETC2 / EAC (4x4 blocks)
        case MTLPixelFormatEAC_R11Unorm:
        case MTLPixelFormatEAC_R11Snorm:
        case MTLPixelFormatETC2_RGB8:
        case MTLPixelFormatETC2_RGB8_sRGB:
        case MTLPixelFormatETC2_RGB8A1:
        case MTLPixelFormatETC2_RGB8A1_sRGB:
            bw = 4u; bh = 4u; bpp = 8u; break;
        case MTLPixelFormatEAC_RG11Unorm:
        case MTLPixelFormatEAC_RG11Snorm:
        case MTLPixelFormatEAC_RGBA8:
        case MTLPixelFormatEAC_RGBA8_sRGB:
            bw = 4u; bh = 4u; bpp = 16u; break;

        // ASTC sRGB / LDR / HDR (all 14 standard block sizes, 16 bytes/block)
        case MTLPixelFormatASTC_4x4_sRGB:
        case MTLPixelFormatASTC_4x4_LDR:
        case MTLPixelFormatASTC_4x4_HDR:
            bw = 4u; bh = 4u; bpp = 16u; break;
        case MTLPixelFormatASTC_5x4_sRGB:
        case MTLPixelFormatASTC_5x4_LDR:
        case MTLPixelFormatASTC_5x4_HDR:
            bw = 5u; bh = 4u; bpp = 16u; break;
        case MTLPixelFormatASTC_5x5_sRGB:
        case MTLPixelFormatASTC_5x5_LDR:
        case MTLPixelFormatASTC_5x5_HDR:
            bw = 5u; bh = 5u; bpp = 16u; break;
        case MTLPixelFormatASTC_6x5_sRGB:
        case MTLPixelFormatASTC_6x5_LDR:
        case MTLPixelFormatASTC_6x5_HDR:
            bw = 6u; bh = 5u; bpp = 16u; break;
        case MTLPixelFormatASTC_6x6_sRGB:
        case MTLPixelFormatASTC_6x6_LDR:
        case MTLPixelFormatASTC_6x6_HDR:
            bw = 6u; bh = 6u; bpp = 16u; break;
        case MTLPixelFormatASTC_8x5_sRGB:
        case MTLPixelFormatASTC_8x5_LDR:
        case MTLPixelFormatASTC_8x5_HDR:
            bw = 8u; bh = 5u; bpp = 16u; break;
        case MTLPixelFormatASTC_8x6_sRGB:
        case MTLPixelFormatASTC_8x6_LDR:
        case MTLPixelFormatASTC_8x6_HDR:
            bw = 8u; bh = 6u; bpp = 16u; break;
        case MTLPixelFormatASTC_8x8_sRGB:
        case MTLPixelFormatASTC_8x8_LDR:
        case MTLPixelFormatASTC_8x8_HDR:
            bw = 8u; bh = 8u; bpp = 16u; break;
        case MTLPixelFormatASTC_10x5_sRGB:
        case MTLPixelFormatASTC_10x5_LDR:
        case MTLPixelFormatASTC_10x5_HDR:
            bw = 10u; bh = 5u; bpp = 16u; break;
        case MTLPixelFormatASTC_10x6_sRGB:
        case MTLPixelFormatASTC_10x6_LDR:
        case MTLPixelFormatASTC_10x6_HDR:
            bw = 10u; bh = 6u; bpp = 16u; break;
        case MTLPixelFormatASTC_10x8_sRGB:
        case MTLPixelFormatASTC_10x8_LDR:
        case MTLPixelFormatASTC_10x8_HDR:
            bw = 10u; bh = 8u; bpp = 16u; break;
        case MTLPixelFormatASTC_10x10_sRGB:
        case MTLPixelFormatASTC_10x10_LDR:
        case MTLPixelFormatASTC_10x10_HDR:
            bw = 10u; bh = 10u; bpp = 16u; break;
        case MTLPixelFormatASTC_12x10_sRGB:
        case MTLPixelFormatASTC_12x10_LDR:
        case MTLPixelFormatASTC_12x10_HDR:
            bw = 12u; bh = 10u; bpp = 16u; break;
        case MTLPixelFormatASTC_12x12_sRGB:
        case MTLPixelFormatASTC_12x12_LDR:
        case MTLPixelFormatASTC_12x12_HDR:
            bw = 12u; bh = 12u; bpp = 16u; break;

        // Extended XR10 formats
        case MTLPixelFormatBGR10_XR:
        case MTLPixelFormatBGR10_XR_sRGB:
            bw = 1u; bh = 1u; bpp = 4u; break;
        case MTLPixelFormatBGRA10_XR:
        case MTLPixelFormatBGRA10_XR_sRGB:
            bw = 1u; bh = 1u; bpp = 8u; break;

        default: {
            const uint16_t nmFmt = nm_v2_map_mtl_pixel_format((uint64_t)mtlFmt);
            if (nmFmt == NM_FMT_NONE) return NO;
            bw = nm_v2_block_width(nmFmt);
            bh = nm_v2_block_height(nmFmt);
            bpp = nm_v2_block_size_bytes(nmFmt);
            break;
        }
    }
    if (bw == 0u || bh == 0u || bpp == 0u) return NO;
    if (outBw) *outBw = bw;
    if (outBh) *outBh = bh;
    if (outBpp) *outBpp = bpp;
    return YES;
}

@interface NMV2LinearTextureLayout : NSObject {
@public
    NSUInteger _size;
    NSUInteger _alignment;
    MTLSize _copyGranularity;
    NMV2TextureLayoutWatermark _watermark;
    NSUInteger _width;
    NSUInteger _height;
    NSUInteger _depth;
    NSUInteger _mipLevels;
    NSUInteger _arraySlices;
    BOOL _is3D;
    uint32_t _blockWidth;
    uint32_t _blockHeight;
    uint32_t _bytesPerBlock;
    uint64_t _sliceStrideBytes;
    uint64_t _levelOffset[16];
    uint64_t _levelRowBytes[16];
    uint64_t _levelSliceBytes[16];
}
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)desc isHeapOrBufferBacked:(BOOL)isHeapOrBufferBacked;
- (NSUInteger)size;
- (NSUInteger)alignment;
- (MTLSize)copyGranularity;
- (NMV2TextureLayoutWatermark)watermark;
- (void)initializeTextureMemory:(void *)textureMemory;
- (void)finalizeTextureMemory:(void *)textureMemory;
- (void)copyFromLinearBytes:(const void *)linearBytes
               linearOffset:(NSUInteger)linearOffset
          linearBytesPerRow:(NSUInteger)linearBytesPerRow
        linearBytesPerImage:(NSUInteger)linearBytesPerImage
            toTextureMemory:(void *)textureMemory
               textureSlice:(NSUInteger)textureSlice
               textureLevel:(NSUInteger)textureLevel
              textureRegion:(MTLRegion)textureRegion;
- (void)copyFromTextureMemory:(const void *)textureMemory
                 textureSlice:(NSUInteger)textureSlice
                 textureLevel:(NSUInteger)textureLevel
                textureRegion:(MTLRegion)textureRegion
                toLinearBytes:(void *)linearBytes
                 linearOffset:(NSUInteger)linearOffset
            linearBytesPerRow:(NSUInteger)linearBytesPerRow
          linearBytesPerImage:(NSUInteger)linearBytesPerImage;
@end
struct NMV2ThreadPtrScope {
    const void **slot;
    const void *prev;
    NMV2ThreadPtrScope(const void **s, const void *v) : slot(s), prev(*s) { *slot = v; }
    ~NMV2ThreadPtrScope() { *slot = prev; }
};

@class NMV2CommandBuffer;

NMV2_PRIVATE void nm_v2_device_note_submit_queued(NMV2DeviceState *st);
NMV2_PRIVATE void nm_v2_device_note_submit_finished(NMV2DeviceState *st);
NMV2_PRIVATE void nm_v2_device_drain_pending_submits_for_purge(NMV2DeviceState *st);

@interface NMV2CommandQueue : NMV2Object <MTLCommandQueue> {
@public
    NMV2Lock _lock;
    __weak id<MTLDevice> _device;
    NMV2BackendBox *_backendBox;
    dispatch_queue_t _submitQueue;
    // Drains submits instead of `_submitQueue` when the device uses real-time executors (WindowServer).
    std::shared_ptr<nm_v2_rt_sync::RealtimeExecutor> _rtSubmitExecutor;
    dispatch_queue_t _callbackQueue;
    // Runs the handlers meant for `_callbackQueue` when the device uses real-time executors.
    std::shared_ptr<nm_v2_rt_sync::RealtimeExecutor> _rtCallbackExecutor;
    dispatch_queue_t _completionQueue;
    dispatch_queue_t _submissionQueue;
    NSCondition *_queueCond;
    NSMutableArray<NMV2CommandBuffer *> *_enqueuedOrder; // D2-P0.3: preserves strict Metal enqueue() order
    NSMutableArray<NMV2CommandBuffer *> *_readyToSubmit; // Strict FIFO ready prefix awaiting single submitter
    NSMutableSet<NMV2CommandBuffer *> *_inFlightCommitted; // Committed CBs whose submit has not yet finished
    NMV2CommandBuffer *_currentExecutingCB;              // Single CB currently inside _executeCommitOnSubmitQueue
    BOOL _submitExecuting;                               // YES strictly while a thread is inside _executeCommitOnSubmitQueue
    BOOL _submitWorkerDispatched;                        // YES while a _drainSubmitWorker block is queued/running on _submitQueue
    uint64_t _issuedSubmitSeq;                           // Monotonic seq assigned on entering _readyToSubmit
    uint64_t _finishedSubmitSeq;                         // Highest seq whose _executeCommitOnSubmitQueue returned
    uint32_t _pendingSubmitCount;                        // Ready + running CB count (protected by _queueCond)
    uint32_t _pendingEventWaitSubmitCount;               // Ready + running CBs with _waitFlagAtCommit (protected by _queueCond)
    uint32_t _queueCondWaiters;                          // Active _queueCond wait count (protected by _queueCond)
    NSUInteger _maxCommandBufferCount;
    dispatch_semaphore_t _availableBuffers;
    std::atomic<bool> _waitedForSingleDispatch;
    NSUInteger _gpuPriority;
    NSUInteger _bgPriority;
    pid_t _responsiblePid;
    int _backgroundTrackingPID;
    BOOL _isOpenGLQueue;
    BOOL _openGLModeEnabled;
    BOOL _profilingEnabled;
    BOOL _statEnabled;
    BOOL _executionEnabled;
    BOOL _skipRender;
    uint64_t _statOptions;
    uint64_t _statLocations;
    NSUInteger _numInternalSampleCounters;
    NSUInteger _numRequestedCounters;
    id _counterInfo;
    NSMutableArray<NMV2ResidencySet *> *_residencySets;
    NSMutableArray<NMV2TransientBO *> *_queueOqScratchIdle;
}
- (NMV2TransientBO *)_takeQueueOqScratchBo;
- (void)_returnQueueOqScratchBo:(NMV2TransientBO *)bo;
- (void)_purgeQueueOqScratchIdle;
@property(copy, nullable) NSString *label;
- (BOOL)setGPUPriority:(NSUInteger)priority;
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(unsigned short)offset;
- (NSUInteger)getGPUPriority;
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority;
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(unsigned short)offset;
- (NSUInteger)getBackgroundGPUPriority;
- (BOOL)_setGPUPriority:(NSUInteger)priority backgroundPriority:(NSUInteger)bgPriority;
- (void)setResponsibleProcess:(pid_t)pid;
- (void)setCompletionQueue:(dispatch_queue_t)queue;
- (dispatch_queue_t)completionQueue;
- (void)setSubmissionQueue:(dispatch_queue_t)queue;
- (dispatch_queue_t)commitQueue;
- (void)_commitBuffer:(NMV2CommandBuffer *)cb preferInline:(BOOL)preferInline;
- (BOOL)_isOnSubmitQueue;
- (void)_takeOverReadyOnSubmitQueueUpTo:(NMV2CommandBuffer *)targetCb;
- (void)_drainSubmitWorker;
@end

@interface NMV2PendingEventOp : NSObject {
@public
    NMV2Event *_event;
    uint64_t _value;
}
@end
enum : uint32_t {
    kNMV2PresentNow = 0,
    kNMV2PresentAtTime = 1,
    kNMV2PresentAfterMinDuration = 2,
};

@interface NMV2PendingPresent : NSObject {
@public
    id<MTLDrawable> _drawable;
    NMV2Texture *_texture;
    uint32_t _mode;
    double _param;
}
@end
enum : uint32_t {
    kNMV2SegGpuBatch = 0,
    kNMV2SegWaitEvent = 1,
    kNMV2SegCpuBlit = 2,
};

@interface NMV2DeferredUboCopy : NSObject {
@public
    NMV2Buffer *_srcBuf;
    uint64_t _srcOff;
    NMV2TransientBO *_dstBo;
    uint64_t _dstOff; // byte offset of the staging slice inside _dstBo (data-arena slices)
    size_t _copyBytes;
}
@end
@interface NMV2CmdSegment : NSObject {
@public
    uint32_t _kind;
    NmV2CommandBatch *_batch; // owned when _kind == kNMV2SegGpuBatch
    NSMutableArray<NMV2PendingEventOp *> *_signals; // signaled upon completion of this GPU segment
    NMV2Event *_waitEvent; // used when _kind == kNMV2SegWaitEvent
    uint64_t _waitValue;
    BOOL (^_cpuAction)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr); // used when _kind == kNMV2SegCpuBlit
    uint64_t _cpuWriteRootToken; // root BO token written by _cpuAction (0 = unknown/conservative)
    uint32_t _cpuWriteIosurfaceId; // non-zero when _cpuAction writes an IOSurface-backed resource
    NMV2PhysRange _cpuWritePhysRange; // #510: physical range written by _cpuAction
    NMV2PhysRange _cpuReadPhysRange;  // #510: physical range read by _cpuAction (optional)
    NSMutableArray<NMV2ShadowSyncEntry *> *_shadowSyncs; // #510: explicit shadow entries for this segment
    std::vector<NMV2DirectAccessRecord> _directAccesses; // #510 P1 #4/#5: dynamically resolved direct IOSurface/noCopy accesses
    NSMutableArray<NMV2DeferredUboCopy *> *_deferredUboCopies; // #510 P1 #4/#5: submit-time UBO copies after event waits
}
@end
static constexpr uint32_t kNMV2MaxTextureSlots = 128;
static constexpr uint32_t kNMV2MaxSamplerSlots = 16;
static constexpr uint32_t kNMV2MaxViewports = 16;

// Reusable CB-owned render-encoder binding table (~5.2 KiB), shrinking per-pass
// `NMV2RenderCommandEncoder` allocations to ~256 bytes and avoiding per-pass full-table bzero
// (O(popcount) dirty-slot reset on endEncoding, inspired by ios-on-switch-lmao RenderEncoder slimming).
struct NMV2RenderSlotTable {
    MTLViewport viewports[kNMV2MaxViewports];
    MTLScissorRect scissors[kNMV2MaxViewports];
    // Phase 3 Layer 8A: Stage-isolated bindless tables:
    // VS -> SP_GFX_BINDLESS_BASE[0] (desc_set=0), FS -> SP_GFX_BINDLESS_BASE[1] (desc_set=1)
    // (fallback to unified desc_set=0 for synthetic non-AIR pipelines).
    __unsafe_unretained NMV2Buffer *vertexBuffers[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2TransientBO *vertexTransientBuffers[kNMV2MaxComputeBufferSlots];
    uint64_t vertexOffsets[kNMV2MaxComputeBufferSlots];
    uint64_t vertexSizes[kNMV2MaxComputeBufferSlots];
    uint32_t vertexAttributeStrides[kNMV2MaxComputeBufferSlots]; // attributeStride: for dynamic-stride layouts
    __unsafe_unretained NMV2Texture *vertexTextures[kNMV2MaxTextureSlots];
    __unsafe_unretained NMV2SamplerState *vertexSamplers[kNMV2MaxSamplerSlots];
    __unsafe_unretained NMV2VisibleFunctionTable *vertexVFTs[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2Buffer *fragmentBuffers[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2TransientBO *fragmentTransientBuffers[kNMV2MaxComputeBufferSlots];
    uint64_t fragmentOffsets[kNMV2MaxComputeBufferSlots];
    uint64_t fragmentSizes[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2Texture *fragmentTextures[kNMV2MaxTextureSlots];
    __unsafe_unretained NMV2SamplerState *fragmentSamplers[kNMV2MaxSamplerSlots];
    __unsafe_unretained NMV2VisibleFunctionTable *fragmentVFTs[kNMV2MaxComputeBufferSlots];
    // M5-1 (P0-4): L1-cached shadows for <= 64 B setVertexBytes/setFragmentBytes dedup without
    // reading uncached Write-Combined (WC) dataArena memory back on CPU.
    static constexpr size_t kInlineShadowBytes = 64u;
    uint8_t vertexInlineShadow[kNMV2MaxComputeBufferSlots][kInlineShadowBytes];
    uint8_t vertexInlineShadowLen[kNMV2MaxComputeBufferSlots];
    uint8_t fragmentInlineShadow[kNMV2MaxComputeBufferSlots][kInlineShadowBytes];
    uint8_t fragmentInlineShadowLen[kNMV2MaxComputeBufferSlots];
};

@interface NMV2CommandBuffer : NMV2Object <MTLCommandBuffer> {
@public
    NMV2Lock _lock;
    __weak id<MTLDevice> _device;
    NMV2DeviceState *_deviceState; // R13 P0-3: cached state ref (no objc_getAssociatedObject per draw/dispatch)
    NMV2BackendBox *_backendBox;
    NMV2CommandQueue *_queue;
    BOOL _ownsQueueSlot;
    NmV2CommandBatch *_batch;
    NMV2RenderSlotTable *_renderSlotTable; // Lazily allocated once per CB, reused across render passes
    BOOL _renderSlotTableInUse;
    NMV2TransientBO *_oqScratchBo; // Lazily allocated 64 KiB scratch BO only when OQ is used in this CB
    uint64_t _fenceValue;
    MTLCommandBufferStatus _status;
    NSError *_error;
    NSMutableDictionary *_userDictionary;
    NSMutableArray<MTLCommandBufferHandler> *_scheduledHandlers;
    std::vector<MTLCommandBufferHandler> _completedHandlers;
    NSMutableArray<NMV2PendingPresent *> *_presentedDrawables;
    NSMutableArray<NMV2PendingEventOp *> *_pendingEventWaits;
    NSMutableArray<NMV2PendingEventOp *> *_pendingEventSignals;
    NSMutableArray<NMV2ResidencySet *> *_residencySets;
    NSMutableArray<NMV2CmdSegment *> *_segments;
    NSMutableArray<NMV2ShadowSyncEntry *> *_curBatchShadowSyncs; // #510: explicit shadow entries for unsealed batch
    std::vector<NMV2DirectAccessRecord> _curBatchDirectAccesses; // #510 P1 #4/#5: direct accesses for unsealed batch
    size_t _lastDirectAccIdx[4];
    NSMutableArray<NMV2DeferredUboCopy *> *_curBatchDeferredUboCopies; // #510 P1 #4/#5: submit-time UBO copies
    NSMutableArray<NMV2DeferredUboCopy *> *_commitTimeUboCopies; // unaligned UBO slices filled at -commit
    NSArray<NMV2IoSurfaceShadowRoot *> *_committedShadowWriteRoots; // #510 P1 #6: commit-time pending write roots
    uint64_t _committedDirectWriteId; // #510 P1 #6: commit-time direct write tracker ID
    uint8_t _commitRegState;          // #510 F7: 0=NotStarted, 1=Registering, 2=Registered (guarded by _waitCond)
    NSMutableArray *_retainedObjects;
    uintptr_t _retainedRecent[64];
    NMV2TransientBO *_dataArenaChunk;
    uint64_t _dataArenaOffset;
    BOOL _dataArenaMarkedForBatch;
    NMV2TransientBO *_descArenaChunk;
    uint64_t _descArenaOffset;
    BOOL _descArenaMarkedForBatch;
    os_unfair_lock _cbArenaLocalLock;
    __unsafe_unretained NMV2TransientBO *_cbDataLocalChunk;
    uint64_t _cbDataLocalCur;
    uint64_t _cbDataLocalEnd;
    uint32_t _cbDataLocalRefills;
    __unsafe_unretained NMV2TransientBO *_cbDescLocalChunk;
    uint64_t _cbDescLocalCur;
    uint64_t _cbDescLocalEnd;
    uint32_t _cbDescLocalRefills;
    NMV2DescriptorPair _largeDesc;
    __unsafe_unretained NMV2TransientBO *_largeDescChunk;
    std::vector<NmV2ResourceInfo> _sharedArenaDirtyBos;
    NSCondition *_waitCond;
    dispatch_queue_t _resolvedCallbackQueue;
    const void *_resolvedCallbackQueuePtr;
    BOOL _submitDone;
    std::atomic<bool> _submitDoneAtomic;
    uint32_t _waitCondWaiters;
    BOOL _gpuFenceRetired;            // #510 F1: GPU fence + direct lease retired on _completionQueue
    BOOL _completionStatePublished;
    BOOL _scheduledHandlersDone;
    BOOL _completedHandlersDone;
    BOOL _schedHandlersSealed;
    BOOL _compHandlersSealed;
    BOOL _schedDrainerActive;
    BOOL _compDrainerActive;
    BOOL _schedDispatchInFlight;
    BOOL _completePendingAfterSched;
    BOOL _committingTailBatch;
    BOOL _enqueuedInQueue;
    BOOL _committedFlag;
    BOOL _queuedForSubmit;
    BOOL _waitFlagAtCommit;
    BOOL _hasSegmentsAtCommit;
    BOOL _hasShadowAtCommit; // #510: frozen at commit; forces _submitQueue (never inline on caller thread)
    BOOL _inRenderPass; // #510: YES while inside an active NMV2RenderCommandEncoder
    uint64_t _submitSeq;
    BOOL _completing;
    BOOL _finished;
    BOOL _countedDeferredPresent;
    BOOL _hasGpuCommands;
    BOOL _curBatchHasGpuBufferWrite;
    BOOL _hasEventWaits;
    BOOL _hasDirectCaptureWrite;   // S18 F160: this CB writes a linear capture IOSurface (WindowServer / replayd)
    BOOL _hasSkippedCaptureWrite;  // M5-3 #4: WindowServer main-thread frame update write (skip GPU wait, keep submit wait)
    BOOL _retainedReferences;
    NSMutableArray<NSString *> *_msaaPassLog;
    uint32_t _diagDrawCount;
    uint32_t _diagDispatchCount;
    uint32_t _diagLastRpW;
    uint32_t _diagLastRpH;
    uint32_t _diagLastRpMrt;
    uint32_t _diagLastRpLay;
    uint32_t _diagMaxCsGridX;
    uint32_t _diagMaxCsGridY;
    uint32_t _diagMaxCsTpgX;
    uint32_t _diagMaxCsTpgY;
    uint32_t _diagMaxCsPvt;
    uint32_t _diagMaxCsRegs;
    NSMutableArray<NSArray<id<MTLAllocation>> *> *_residencySnapshots;
    MTLCommandBufferErrorOption _errorOptions;
    BOOL _profilingEnabled;
    BOOL _sharedIndirectionTable;
    uint64_t _protectionOptions;
    id _logs;
    id _privateData;
    NSUInteger _privateDataOffset;
    id _privateLoggingBuffer;
    CFTimeInterval _kernelStartTime;
    CFTimeInterval _kernelEndTime;
    CFTimeInterval _gpuStartTime;
    CFTimeInterval _gpuEndTime;
    NMV2TransientBO *_gpuSamples;
    uint64_t _gpuClockZero;
    BOOL _gpuSamplesSealed;
    std::vector<IOSurfaceRef> _inUseSurfaces;
    // M3-2: Caller-thread direct fence wait & inline completion fast-path for waitUntilCompleted.
    std::atomic<bool> _canInlineComplete;
    std::atomic<bool> _completionClaimed;
    std::atomic<bool> _completedHandlersDoneAtomic;
    uint64_t _directWaitFence;
    int32_t _directWaitCommitRc;
    BOOL _directWaitAllRetired;
    BOOL _directWaitTailCommitOk;
}
@property(copy, nullable) NSString *label;
- (NSMutableDictionary *)userDictionary;
- (void)configWithCommandBufferDescriptor:(MTLCommandBufferDescriptor *)descriptor;
- (BOOL)_sealCurrentBatchSegment;
- (BOOL)_recordCommandAccesses:(const std::vector<NMV2CmdPhysAccess> &)accesses
                    allowSplit:(BOOL)allowSplit
                   outDidSplit:(BOOL *)outDidSplit;
- (void)_registerCommittedShadowWritesIfNeeded;
- (void)_retainInUseSurfacesAtCommit;
- (void)_releaseInUseSurfaces;
- (BOOL)_hasAnyDirectShadowOverlapForDeviceState:(NMV2DeviceState *)st;
- (BOOL)_appendDeferredCpuBlit:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block;
- (BOOL)_appendDeferredCpuBlitToRootToken:(uint64_t)dstRootToken
                              iosurfaceId:(uint32_t)dstIosurfaceId
                                    block:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block;
- (BOOL)_appendDeferredCpuBlitToRootToken:(uint64_t)dstRootToken
                              iosurfaceId:(uint32_t)dstIosurfaceId
                             srcPhysRange:(const NMV2PhysRange *)srcPhysRange
                             dstPhysRange:(const NMV2PhysRange *)dstPhysRange
                          readShadowRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)readShadowRoots
                         writeShadowRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)writeShadowRoots
                                    block:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block;
- (NMV2TransientBO *)_allocDataArenaSlice:(const void *)initBytes
                                  byteLen:(size_t)byteLen
                               allocBytes:(size_t)allocBytes
                                outOffset:(uint64_t *)outOffset;
- (NMV2TransientBO *)_allocDescArenaSliceBytes:(size_t)poolBytes
                                     outOffset:(uint64_t *)outOffset;
- (void)_executeCommitOnSubmitQueue;
- (BOOL)commitAndWaitUntilSubmitted;
- (void)_runCommitTimeUboCopies;
- (void)_applyResidencySetsBeforeCommit:(NSArray<NMV2ResidencySet *> *)queueSets;
- (void)_useResidencySetNow:(NMV2ResidencySet *)rs;
- (void)_completeWithWaitCode:(int32_t)wrc
                 fenceRetired:(BOOL)fenceRetired
                  deviceState:(NMV2DeviceState *)capturedState
              tailShadowSyncs:(NSArray<NMV2ShadowSyncEntry *> *)tailShadowSyncs
         tailReservationsHeld:(BOOL)tailReservationsHeld
                 tailCommitOk:(BOOL)tailCommitOk
            tailDirectLeaseId:(uint64_t)tailDirectLeaseId;
- (void)_deliverPresentsAndFinishCompletion:(NSArray<NMV2PendingPresent *> *)presents
                              shouldPresent:(BOOL)shouldPresent
                                   waitCode:(int32_t)wrc
                               fenceRetired:(BOOL)fenceRetired
                                deviceState:(NMV2DeviceState *)capturedState;
@end

struct NMV2RenderBytes {
    NmRenderByteRange range;
    __unsafe_unretained NMV2TransientBO *chunk;
};

@interface NMV2BlitCommandEncoder : NMV2Object <MTLBlitCommandEncoder> {
@public
    NMV2CommandBuffer *_cmdBuf;
}
@property(copy, nullable) NSString *label;
@end

@interface NMV2DeclaredResourceEntry : NSObject {
@public
    id<MTLResource> _resource;
    MTLResourceUsage _usage;
}
@end
@interface NMV2ComputeCommandEncoder : NMV2Object <MTLComputeCommandEncoder> {
@public
    NMV2CommandBuffer *_cmdBuf;
    MTLDispatchType _dispatchType;
    NMV2ComputePipelineState *_pipeline;
    __unsafe_unretained NMV2ComputePipelineState *_lastCsBindlessPso;
    uint64_t _threadgroupMemLengths[kNMV2MaxComputeBufferSlots];
    BOOL _computePipelineDirty;
    BOOL _csBindlessDirty;
    BOOL _csHasEmittedBindless;
    BOOL _cachedCsHasBoundTex;
    BOOL _tier2HeapsBound;
    BOOL _hasLastDpWords;
    uint32_t _lastDpVec4;
    uint32_t _lastDpWords[12];
    uint32_t _csBufMask;
    uint32_t _csDirtyBufMask;
    uint64_t _csTexMaskLo;
    uint64_t _csTexMaskHi;
    uint16_t _csSampMask;
    uint32_t _csVftMask;
    uint64_t _cachedCsBoundIds[kNMV2MaxComputeBufferSlots];
    uint32_t _cachedCsBoundGens[kNMV2MaxComputeBufferSlots];
    uint16_t _cachedCsBoundKinds[kNMV2MaxComputeBufferSlots];
    uint64_t _cachedCsBoundOffsets[kNMV2MaxComputeBufferSlots];
    uint32_t _cachedCsBoundSlots[kNMV2MaxComputeBufferSlots];
    uint8_t _cachedCsBoundIsWrite[kNMV2MaxComputeBufferSlots];
    uint32_t _cachedCsBoundCount;
    uint8_t _cachedCsPushConsts[256];
    uint32_t _cachedCsPushConstBytes;
    std::vector<NMV2CmdPhysAccess> _scratchPhysAcc;
    NSMutableArray<NMV2DeclaredResourceEntry *> *_declaredResources;
    // A useResource: declaration lasts beyond the dispatch that first registered
    // the resource. Argument-buffer pointees are absent from ordinary slot tracking.
    BOOL _pendingDeclaredBufferWrite;
    NSMutableArray<NMV2Heap *> *_declaredHeaps;
    // R13 P0-1: All objects stored in these slot arrays are retained by `_cmdBuf->_retainedObjects`
    // for the full command-buffer lifetime; `__unsafe_unretained` eliminates 336 ARC retains/releases per dispatch.
    __unsafe_unretained NMV2Buffer *_boundBuffers[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2TransientBO *_boundTransientBuffers[kNMV2MaxComputeBufferSlots];
    uint64_t _boundOffsets[kNMV2MaxComputeBufferSlots];
    uint64_t _boundSizes[kNMV2MaxComputeBufferSlots];
    __unsafe_unretained NMV2Texture *_boundTextures[kNMV2MaxTextureSlots];
    __unsafe_unretained NMV2SamplerState *_boundSamplers[kNMV2MaxSamplerSlots];
    __unsafe_unretained NMV2VisibleFunctionTable *_boundVFTs[kNMV2MaxComputeBufferSlots];
    NSData *_boundInlineBytes[kNMV2MaxComputeBufferSlots];
    MTLRegion _stageInRegion;
    BOOL _hasStageInRegion;
}
@property(copy, nullable) NSString *label;
@end

struct NMV2SingleSampleResolveCopy {
    __unsafe_unretained NMV2Texture *src; // retained in _cmdBuf->_retainedObjects
    __unsafe_unretained NMV2Texture *dst; // retained in _cmdBuf->_retainedObjects
    uint32_t width;
    uint32_t height;
    uint32_t layers;
    uint8_t slot;       // 0..7 color, 8 depth, 9 stencil
    uint8_t aspectMask; // 0=color/full, 1=depth, 2=stencil, 3=depth+stencil
    BOOL active;
};
@interface NMV2DeferredRenderCommandEncoder : NMV2Object <MTLRenderCommandEncoder> {
@public
    id<MTLDevice> _device;
    NSMutableArray<void (^)(NMV2RenderCommandEncoder *)> *_ops;
    BOOL _ended;
}
@property(copy, nullable) NSString *label;
- (void)_replayInto:(NMV2RenderCommandEncoder *)enc;
@end

@interface NMV2ParallelRenderCommandEncoder : NMV2Object <MTLParallelRenderCommandEncoder> {
@public
    NMV2CommandBuffer *_cmdBuf;
    MTLRenderPassDescriptor *_descriptor;
    NMV2Lock _lock;
    NSMutableArray<NMV2DeferredRenderCommandEncoder *> *_subEncoders;
    BOOL _ended;
}
@property(copy, nullable) NSString *label;
@end
@class NMV2BinaryArchive;

struct NmV2AirSpecOpts {
    uint32_t cubicSamplerMask = 0u;
#if NM_V2_HAS_AIR_COMPILER
    const NmAirStageInput *stageInput = nullptr;
#endif
    uint64_t bgra10XrTextureMask = 0, xrSrgbTextureMask = 0;
    uint32_t bgra10XrRenderMask = 0, xrSrgbRenderMask = 0;
    uint64_t bgr10XrTextureMask = 0ULL;
    uint32_t bgr10XrRenderMask = 0u;
    uint32_t csRequiredThreads = 0u;
    NSArray *binaryArchives = nil;
    BOOL failOnBinaryArchiveMiss = NO;
    NMV2BinaryArchive *storeToArchive = nil;
    BOOL *outArchiveStoreFailed = nullptr;
};

// Method template class copied onto our dynamic `_MTLDevice` subclass `"NMV2MetalDevice"`.
@interface NMV2DeviceMethods : NSObject
- (id<MTLComputePipelineState>)_newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                    linkedFunctions:(MTLLinkedFunctions *)linkedFunctions
                                                 preloadedLibraries:(NSArray *)preloadedLibraries
                                                              label:(NSString *)label
                                                  localSizeOverride:(const uint32_t *)localSizeOverride
                                                           specOpts:(const NmV2AirSpecOpts *)specOpts
                                                              error:(NSError **)error;
- (id<MTLRenderPipelineState>)_newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                            xrInputs:(NMV2XRMasks)inputs
                                                            options:(MTLPipelineOption)options
                                                     storeToArchive:(NMV2BinaryArchive *)storeToArchive
                                                              error:(NSError **)error;
@end

// Principal discovery shell (`MetalPluginClassName` in Info.plist).
NMV2_EXPORT
@interface NMAdrenoMetalDevice : IOGPUMetalDevice
- (instancetype)initWithAcceleratorPort:(io_service_t)port;
@end
@interface MTLSharedTextureHandle (NMV2SharedTextureHandleSPI)
- (instancetype)initWithIOSurface:(IOSurfaceRef)ioSurface label:(NSString *)label;
@end
@interface MTLSharedEventHandle (NMV2SharedEventPrivate)
- (instancetype)initWithSharedEvent:(id)event;
- (mach_port_t)eventPort;
@end

@protocol NMV2IOSurfaceSharedEventProtocol <NSObject>
@optional
- (instancetype)initWithOptions:(uint64_t)options;
- (instancetype)initWithMachPort:(mach_port_t)machPort;
@property (readonly) mach_port_t eventPort;
@property (readonly) uint64_t globalTraceObjectID;
@property uint64_t signaledValue;
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)ms;
- (void)notifyListener:(id)listener atValue:(uint64_t)value block:(void (^)(id event, uint64_t value))block;
@end

@protocol NMV2IOSurfaceSharedEventListenerProtocol <NSObject>
@optional
- (instancetype)initWithDispatchQueue:(dispatch_queue_t)dispatchQueue;
@end
struct NMV2YCbCrGpuParams {
    float scale[4]; // (y_off, y_scale, c_mid, c_scale)
    float mat[4];   // (r_cr, g_cb, g_cr, b_cb)
    float extra[4]; // (norm_mul, codes_flag, 0, 0)
};

@interface NMV2YCbCrConvBox : NSObject {
@public
    uint32_t _surfaceId;
    uint32_t _format;
    uint32_t _seed;
    uint64_t _fingerprint;
    bool _sumValid;
    bool _forceRefresh;
    unsigned _bits;
    IOSurfaceRef _source;
    NMV2YCbCrGpuParams _params;
    id<MTLTexture> _yTex;
    id<MTLTexture> _uvTex;
    __weak id<MTLTexture> _rawTex;
    __weak id<MTLDevice> _device;
    uintptr_t _lastCheckedCb;
    std::mutex _lock;
}
@end
static inline BOOL nm_v2_texture_effective_phys_range(NMV2Texture *tex, NMV2PhysRange *outRange) {
    if (!tex || !outRange) return NO;
    if (tex->_iosurfaceShadowRoot) {
        *outRange = tex->_iosurfaceShadowRoot->_physRange;
        return outRange->byteExtent > 0ULL;
    }
    if (tex->_physRange.byteExtent > 0ULL) {
        *outRange = tex->_physRange;
        return YES;
    }
    NMV2Texture *cur = tex;
    for (uint32_t d = 0; cur && d < 16u; ++d) {
        if (cur->_iosurfaceShadowRoot) {
            *outRange = cur->_iosurfaceShadowRoot->_physRange;
            return outRange->byteExtent > 0ULL;
        }
        if (cur->_physRange.byteExtent > 0ULL) {
            *outRange = cur->_physRange;
            return YES;
        }
        if (cur->_parentBuffer && cur->_parentBuffer->_physRange.byteExtent > 0ULL) {
            NMV2PhysRange pr = cur->_parentBuffer->_physRange;
            const uint64_t off = (uint64_t)cur->_bufferOffset;
            if (off < pr.byteExtent) {
                pr.relOffset += off;
                if (pr.cpuBaseAddr != 0ULL) pr.cpuBaseAddr += off;
                if (pr.vmObjectId != 0ULL) pr.vmObjectOffset += off;
                const uint64_t rem = pr.byteExtent - off;
                pr.byteExtent = (cur->_res.size_bytes > 0ULL && cur->_res.size_bytes < rem)
                    ? cur->_res.size_bytes
                    : rem;
                *outRange = pr;
                return pr.byteExtent > 0ULL;
            }
            return NO;
        }
        cur = cur->_parentTexture;
    }
    return NO;
}

static inline BOOL nm_v2_texture_effective_plane1_phys_range(NMV2Texture *tex, NMV2PhysRange *outRange) {
    if (!tex || !outRange) return NO;
    if (tex->_plane1ShadowRoot) {
        *outRange = tex->_plane1ShadowRoot->_physRange;
        return outRange->byteExtent > 0ULL;
    }
    if (tex->_plane1PhysRange.byteExtent > 0ULL) {
        *outRange = tex->_plane1PhysRange;
        return YES;
    }
    return NO;
}

static inline BOOL nm_v2_buffer_sub_phys_range(__unsafe_unretained NMV2Buffer *buf,
                                               uint64_t subOffset,
                                               uint64_t subLen,
                                               NMV2PhysRange *outRange) {
    if (!buf || !outRange || buf->_physRange.byteExtent == 0ULL) return NO;
    NMV2PhysRange pr = buf->_physRange;
    if (subOffset >= pr.byteExtent) return NO;
    pr.relOffset += subOffset;
    if (pr.cpuBaseAddr != 0ULL) pr.cpuBaseAddr += subOffset;
    if (pr.vmObjectId != 0ULL) pr.vmObjectOffset += subOffset;
    const uint64_t rem = pr.byteExtent - subOffset;
    if (subLen > 0ULL && subLen < rem) {
        pr.byteExtent = subLen;
    } else {
        pr.byteExtent = rem;
    }
    if (pr.byteExtent == 0ULL) return NO;
    *outRange = pr;
    return YES;
}


// S18 F160 (PR #74 ade6b0b, BSD-2-Clause-Patent): UniXNU has no IOGPUFamily implicit write fence inside
// IOSurfaceLock, so a capture IOSurface handed back over IPC at scheduled time can be half-written. A direct GPU write
// to a linear, non-swapchain IOSurface in WindowServer / replayd is flagged (syncDirectWrite) and the CB waits for GPU
// retirement before it reports scheduled. Swapchain '&BGA'/'&w4a' and UBWC are skipped. Off: nm-capsync=0 /
// NATIVE_METAL_DISABLE_CAPSYNC=1 (upstream NATIVE_METAL_DISABLE_CAPTURE_SYNC=1 also honoured).
static uint32_t nm_v2_capsync_extra_skip_fourcc(void) {
    return nm_v2_config()->capsync_skip_fourcc;
}
static inline BOOL nm_v2_is_ws_linear_iosurface_write(NMV2Texture *tex) {
    if (__builtin_expect(!nm_v2_is_window_server_proc() && !nm_v2_is_replayd_proc(), 1)) return NO;
    if (!nm_v2_config()->capsync_enabled || !tex) return NO;
    NMV2Texture *base = tex;
    while (base->_parentTexture) base = base->_parentTexture;
    if (!base->_iosurface || base->_iosurfaceShadowRoot || !base->_iosurfaceRoot) return NO;
    if (base->_layout == NM_LAYOUT_UBWC_4) return NO;
    const OSType fourcc = IOSurfaceGetPixelFormat(base->_iosurface);
    if (fourcc == 0x26424741u /* '&BGA' */ || fourcc == 0x26773461u /* '&w4a' */) return NO;
    const uint32_t extra = nm_v2_capsync_extra_skip_fourcc();
    if (extra != 0u && fourcc == extra) return NO;
    static std::atomic<uint32_t> sSeen[8];
    static std::atomic<uint32_t> sSeenN{0};
    bool seen = false;
    const uint32_t n = std::min<uint32_t>(sSeenN.load(std::memory_order_acquire), 8u);
    for (uint32_t i = 0; i < n; ++i) {
        if (sSeen[i].load(std::memory_order_relaxed) == (uint32_t)fourcc) { seen = true; break; }
    }
    if (!seen) {
        const uint32_t idx = sSeenN.fetch_add(1u, std::memory_order_acq_rel);
        if (idx < 8u) {
            sSeen[idx].store((uint32_t)fourcc, std::memory_order_relaxed);
            const char c[5] = {(char)(fourcc >> 24), (char)(fourcc >> 16), (char)(fourcc >> 8), (char)fourcc, 0};
            os_log(nm_v2_os_log(), "nmv2-capsync sync fourcc=0x%08x '%{public}s' %ux%u (add nm-capsync-skip=%08x to skip if this is a display swapchain)",
                   (unsigned)fourcc, c, (unsigned)IOSurfaceGetWidth(base->_iosurface), (unsigned)IOSurfaceGetHeight(base->_iosurface),
                   (unsigned)fourcc);
        }
    }
    return YES;
}


static inline void nm_v2_append_buffer_subrange_access(std::vector<NMV2CmdPhysAccess> &out,
                                                       __unsafe_unretained NMV2Buffer *buf,
                                                       uint64_t subOffset,
                                                       uint64_t subLen,
                                                       BOOL isWrite) {
    if (!buf || buf->_physRange.byteExtent == 0ULL) return;
    if (isWrite && buf->_noCopyRoot &&
        !buf->_noCopyRoot->_everGpuWritten.load(std::memory_order_acquire)) {
        __unsafe_unretained NMV2BackendBox *bb = buf->_backendBox ? buf->_backendBox : buf->_noCopyRoot->_backendBox;
        if (bb) os_unfair_lock_lock(&bb->_didModifyFastLock);
        buf->_noCopyRoot->_everGpuWritten.store(true, std::memory_order_release);
        if (bb) os_unfair_lock_unlock(&bb->_didModifyFastLock);
    }
    NMV2PhysRange pr{};
    if (nm_v2_buffer_sub_phys_range(buf, subOffset, subLen, &pr)) {
        out.push_back(NMV2CmdPhysAccess{nil, pr, buf->_res, isWrite});
    }
}

struct NMV2IoSurfaceLockPair {
    IOSurfaceRef firstSurf;
    IOSurfaceLockOptions firstOpts;
    IOSurfaceRef secondSurf;
    IOSurfaceLockOptions secondOpts;
    BOOL samePhysicalSurface;
};

static inline BOOL nm_v2_lock_iosurface_pair(IOSurfaceRef readSurf,
                                             IOSurfaceRef writeSurf,
                                             NMV2IoSurfaceLockPair *outPair) {
    if (!outPair) return NO;
    *outPair = NMV2IoSurfaceLockPair{nullptr, 0, nullptr, 0, NO};
    const uint32_t rId = readSurf ? IOSurfaceGetID(readSurf) : 0u;
    const uint32_t wId = writeSurf ? IOSurfaceGetID(writeSurf) : 0u;
    const BOOL sameSurf = (readSurf != nullptr && writeSurf != nullptr) &&
                          (readSurf == writeSurf || (rId != 0u && rId == wId));
    outPair->samePhysicalSurface = sameSurf;
    if (sameSurf) {
        outPair->firstSurf = writeSurf;
        outPair->firstOpts = 0;
    } else if (readSurf && writeSurf) {
        // Canonical cross-process IOSurfaceID order (tie-broken by pointer) avoids AB-BA deadlocks.
        if (rId < wId || (rId == wId && (uintptr_t)readSurf < (uintptr_t)writeSurf)) {
            outPair->firstSurf = readSurf;  outPair->firstOpts = kIOSurfaceLockReadOnly;
            outPair->secondSurf = writeSurf; outPair->secondOpts = 0;
        } else {
            outPair->firstSurf = writeSurf; outPair->firstOpts = 0;
            outPair->secondSurf = readSurf; outPair->secondOpts = kIOSurfaceLockReadOnly;
        }
    } else if (readSurf) {
        outPair->firstSurf = readSurf;
        outPair->firstOpts = kIOSurfaceLockReadOnly;
    } else if (writeSurf) {
        outPair->firstSurf = writeSurf;
        outPair->firstOpts = 0;
    }
    if (outPair->firstSurf && IOSurfaceLock(outPair->firstSurf, outPair->firstOpts, nullptr) != kIOReturnSuccess) {
        outPair->firstSurf = nullptr;
        outPair->secondSurf = nullptr;
        return NO;
    }
    if (outPair->secondSurf && IOSurfaceLock(outPair->secondSurf, outPair->secondOpts, nullptr) != kIOReturnSuccess) {
        IOSurfaceUnlock(outPair->firstSurf, outPair->firstOpts, nullptr);
        outPair->firstSurf = nullptr;
        outPair->secondSurf = nullptr;
        return NO;
    }
    return YES;
}

static inline void nm_v2_unlock_iosurface_pair(const NMV2IoSurfaceLockPair &pair) {
    if (pair.secondSurf) IOSurfaceUnlock(pair.secondSurf, pair.secondOpts, nullptr);
    if (pair.firstSurf) IOSurfaceUnlock(pair.firstSurf, pair.firstOpts, nullptr);
}

// #510 F8: Resolve whether two physical ranges share physical backing (via IOSurfaceID, anonymous
// IOSurface pointer, OR Darwin kernel `vm_object_id_t`) and whether unverified host provenance
// requires forcing an exception-safe bounce snapshot copy.
static inline void nm_v2_resolve_copy_phys_backing(BOOL lockPairSameSurf,
                                                   BOOL hasSrcPr,
                                                   const NMV2PhysRange &srcPr,
                                                   uint64_t srcLocalOff,
                                                   BOOL hasDstPr,
                                                   const NMV2PhysRange &dstPr,
                                                   uint64_t dstLocalOff,
                                                   BOOL *outSamePhys,
                                                   uint64_t *outSrcPhysStart,
                                                   uint64_t *outDstPhysStart,
                                                   BOOL *outForceBounce) {
    BOOL samePhys = lockPairSameSurf;
    uint64_t sPhys = (hasSrcPr ? srcPr.relOffset : 0ULL) + srcLocalOff;
    uint64_t dPhys = (hasDstPr ? dstPr.relOffset : 0ULL) + dstLocalOff;
    BOOL forceBounce = NO;
    if (hasSrcPr && hasDstPr) {
        if (srcPr.iosurfaceId != 0u && dstPr.iosurfaceId != 0u) {
            if (srcPr.iosurfaceId == dstPr.iosurfaceId) {
                samePhys = YES;
                sPhys = srcPr.relOffset + srcLocalOff;
                dPhys = dstPr.relOffset + dstLocalOff;
            }
        } else if (srcPr.iosurfaceId == 0u && dstPr.iosurfaceId == 0u &&
                   srcPr.fallbackSurfPtr != 0ULL && srcPr.fallbackSurfPtr == dstPr.fallbackSurfPtr) {
            samePhys = YES;
            sPhys = srcPr.relOffset + srcLocalOff;
            dPhys = dstPr.relOffset + dstLocalOff;
        } else if (srcPr.vmObjectId != 0ULL && dstPr.vmObjectId != 0ULL) {
            if (srcPr.vmObjectId == dstPr.vmObjectId) {
                samePhys = YES;
                sPhys = srcPr.vmObjectOffset + srcLocalOff;
                dPhys = dstPr.vmObjectOffset + dstLocalOff;
            }
        } else if (nm_v2_phys_range_is_unverified_host(srcPr) ||
                   nm_v2_phys_range_is_unverified_host(dstPr)) {
            // Unverified host-import provenance vs another IOSurface/host range -> force bounce snapshot!
            forceBounce = YES;
        }
    }
    if (outSamePhys) *outSamePhys = samePhys;
    if (outSrcPhysStart) *outSrcPhysStart = sPhys;
    if (outDstPhysStart) *outDstPhysStart = dPhys;
    if (outForceBounce) *outForceBounce = forceBounce;
}

// #510 P1 #10 / P2 #18 / F8: Exception-safe (malloc/free, never throws under locks!) 2D/3D row copy
// with exact physical overlap detection (immune to aliased VA mappings via IOSurfaceID + vm_object_id),
// reverse-row/slice `memmove` for equal pitch, and heap bounce buffer for overlapping pitch mismatch
static inline uint32_t nm_v2_mtl_purgeable_to_v16(MTLPurgeableState s) {
    if (s == MTLPurgeableStateVolatile) return 1u;
    if (s == MTLPurgeableStateEmpty) return 2u;
    return 0u;
}
static inline MTLPurgeableState nm_v2_v16_to_mtl_purgeable(uint32_t s) {
    if (s == 1u) return MTLPurgeableStateVolatile;
    if (s == 2u) return MTLPurgeableStateEmpty;
    return MTLPurgeableStateNonVolatile;
}
static inline MTLPurgeableState nm_v2_effective_purge_state(MTLPurgeableState s, BOOL purged) {
    if (purged) return MTLPurgeableStateEmpty;
    return (s != 0) ? s : MTLPurgeableStateNonVolatile;
}
static inline BOOL nm_v2_is_raw_llvm_bitcode(const uint8_t *bytes, size_t len) {
    if (!bytes || len < 4u) return NO;
    // Raw LLVM bitcode ("BC\xC0\xDE") or Darwin LLVM bitcode wrapper (0x0B17C0DE LE).
    return (bytes[0] == 'B' && bytes[1] == 'C' && bytes[2] == 0xC0u && bytes[3] == 0xDEu) ||
           (bytes[0] == 0xDEu && bytes[1] == 0xC0u && bytes[2] == 0x17u && bytes[3] == 0x0Bu);
}

static constexpr size_t kNMV2MaxAirBitcodeBytes = 256u << 20;

static inline BOOL nm_v2_is_mtlb_or_fat(const uint8_t *bytes, size_t len) {
    if (!bytes || len < 4u) return NO;
    const BOOL isMtlb = (bytes[0] == 'M' && bytes[1] == 'T' && bytes[2] == 'L' && bytes[3] == 'B');
    const BOOL isFat = (bytes[0] == 0xCAu && bytes[1] == 0xFEu && bytes[2] == 0xBAu && bytes[3] == 0xBEu);
    return isMtlb || isFat;
}

// Shared Mesa fd6_layout.c:291-324 linear 3D mip-pyramid layout helper used identically by
// newTextureWithDescriptor:, heapTextureSizeAndAlignWithDescriptor:, and NMV2Heap.
static inline BOOL nm_v2_compute_3d_linear_mip_layout(MTLTextureDescriptor *desc,
                                                      uint16_t fmt,
                                                      NSUInteger mips,
                                                      NmV2LinearMipLayout *outLayout) {
    if (!desc || !outLayout || mips == 0 || mips > 16) return NO;
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    if (bpp == 0) return NO;
    NmV2LinearMipLayout ml{};
    ml.mip_levels = (uint32_t)mips;
    ml.array_layers = 1u;
    const NSUInteger depth0 = desc.depth ? desc.depth : 1u;
    uint64_t off3d = 0;
    uint64_t minSlice3d = 0;
    uint64_t slice0 = 0;
    for (NSUInteger l = 0; l < mips; ++l) {
        const uint32_t lw = (desc.width >> l) ? (uint32_t)(desc.width >> l) : 1u;
        const uint32_t lh = (desc.height >> l) ? (uint32_t)(desc.height >> l) : 1u;
        const uint32_t ld = (depth0 >> l) ? (uint32_t)(depth0 >> l) : 1u;
        const uint32_t bx = (lw + bw - 1u) / bw;
        uint32_t by = (lh + bh - 1u) / bh;
        if (l == mips - 1u) {
            by = (by + 3u) & ~3u;
        }
        const uint32_t pitch = ((bx * bpp) + 63u) & ~63u;
        uint64_t sliceBytes = (uint64_t)by * (uint64_t)pitch;
        if (l == 0) {
            sliceBytes = (sliceBytes + 4095ULL) & ~4095ULL;
            slice0 = sliceBytes;
        } else if (minSlice3d != 0) {
            sliceBytes = minSlice3d;
        } else {
            uint64_t shrunk = slice0 >> (2u * l);
            if (shrunk == 0) shrunk = 1;
            const uint64_t minPlane = sliceBytes;
            if (pitch != ml.level_pitch[l - 1] / 2u || shrunk < minPlane) {
                minSlice3d = sliceBytes = minPlane;
            } else {
                sliceBytes = shrunk;
            }
            if ((sliceBytes & 4095ULL) != 0ULL) {
                minSlice3d = sliceBytes = (sliceBytes + 4095ULL) & ~4095ULL;
            }
        }
        const uint64_t lvlBytes = sliceBytes * (uint64_t)ld;
        ml.level_offset[l] = off3d;
        ml.level_pitch[l] = pitch;
        ml.level_size[l] = lvlBytes;
        off3d += lvlBytes;
    }
    ml.layer_size_bytes = (uint32_t)std::min<uint64_t>(slice0, 0xFFFFF000ULL);
    ml.total_bo_bytes = (off3d + 4095ULL) & ~4095ULL;
    *outLayout = ml;
    return YES;
}

// Shared Mesa fd6_layout.c tiled (TILE6_3) mip-pyramid layout for depth/stencil textures.
// Mirrors fdl6_layout_image's per-level loop: pitch_l = align(max(pitch0 >> l, 1), pitch_align),
// rows aligned to height_align (and 4 on the last level), level offsets packed contiguously inside
// a 4 KiB-aligned layer; array layers repeat the full mip chain at layer_size.
static inline BOOL nm_v2_compute_tiled63_mip_layout(uint32_t width0, uint32_t height0, uint16_t fmt,
                                                    uint32_t mips, uint32_t layers,
                                                    NmV2LinearMipLayout *outLayout) {
    if (!outLayout || width0 == 0 || height0 == 0 || width0 > 16384 || height0 > 16384 ||
        mips == 0 || mips > 15 || layers == 0 || layers > 2048) return NO;
    const BOOL isD32S8 = (fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8);
    if (isD32S8 && layers > 1u) return NO;
    const uint16_t planeFmt = isD32S8 ? (uint16_t)NM_FMT_DEPTH32_FLOAT : fmt;
    NmA740Tiled63Layout base{};
    if (nm_a740_compute_tiled63_layout(width0, height0, planeFmt, 1u, 1u, &base) != NM_EMIT_OK) return NO;
    const uint32_t pitch0 = base.pixel_pitch;
    const uint32_t pitchAlign = base.pitch_align_bytes;
    const uint32_t heightAlign = base.height_align;
    NmV2LinearMipLayout ml{};
    ml.width0 = width0;
    ml.height0 = height0;
    ml.mip_levels = mips;
    ml.array_layers = layers;
    ml.cpp = base.cpp;
    ml.pitchalign_shift = base.pitchalign_rel + 6u;
    uint64_t off = 0;
    for (uint32_t l = 0; l < mips; ++l) {
        const uint32_t hl = (height0 >> l) ? (height0 >> l) : 1u;
        const uint32_t minPitch = (pitch0 >> l) ? (pitch0 >> l) : 1u;
        const uint32_t pitchL = (minPitch + pitchAlign - 1u) & ~(pitchAlign - 1u);
        uint32_t rows = (hl + heightAlign - 1u) & ~(heightAlign - 1u);
        if (l == mips - 1u) rows = (rows + 3u) & ~3u;
        const uint64_t sizeL = (uint64_t)pitchL * (uint64_t)rows;
        if (off > UINT32_MAX || sizeL > UINT32_MAX || off + sizeL > UINT32_MAX) return NO;
        ml.level_offset[l] = (uint32_t)off;
        ml.level_pitch[l] = pitchL;
        ml.level_size[l] = (uint32_t)sizeL;
        off += sizeL;
    }
    uint64_t layerSz = (off + 4095ULL) & ~4095ULL;
    if (isD32S8) {
        NmA740Tiled63Layout stLayout{};
        if (nm_a740_compute_tiled63_layout(width0, height0, NM_FMT_STENCIL8, 1u, 1u, &stLayout) != NM_EMIT_OK) return NO;
        layerSz += (uint64_t)stLayout.layer_size;
    }
    if (layerSz == 0 || layerSz > UINT32_MAX) return NO;
    if (layers > (uint64_t)UINT64_MAX / layerSz) return NO;
    ml.layer_size_bytes = (uint32_t)layerSz;
    ml.total_bo_bytes = layerSz * (uint64_t)layers;
    *outLayout = ml;
    return YES;
}

static inline BOOL nm_v2_diag_sky_enabled() {
    return nm_v2_cfg()->diag_sky ? YES : NO;
}

// NM_A840_UBWC_DEPTH for heap depth textures (mirrors the owned path in
// newTextureWithDescriptor:): D16/D32F only — D32F+S8 keeps its separate-stencil TILED_6_3
// plane (Mesa tu_image.cc:773-775).
static inline BOOL nm_v2_heap_depth_wants_ubwc(uint16_t fmt, uint32_t chip_id) {
    const NMV2RuntimeConfig *cfg = nm_v2_cfg();
    const BOOL sDisable = (cfg->disable_heap_ubwc || cfg->disable_ubwc) ? YES : NO;
    return !sDisable && nm_v2_chip_uses_ubwc4(chip_id) &&
           nm_v2_is_depth_ubwc_format(fmt) && nm_v2_a840_ubwc_depth_enabled(chip_id);
}

// A830 color layout opt-in bits for this device (0 for WindowServer; Rust policy decides).

// Shared heap color texture layout decision used identically by both
// heapTextureSizeAndAlignWithDescriptor: and _newHeapTextureWithDescriptor:
// so explicit placement offsets and allocated sizes always match bit-for-bit.
static inline uint64_t nm_v2_buffer_root_token(NMV2Buffer *buf) {
    if (!buf) return 0ULL;
    if (buf->_heap && buf->_heap->_res.token_id != 0ULL) return buf->_heap->_res.token_id;
    if (buf->_iosurfaceRoot && buf->_iosurfaceRoot->_res.token_id != 0ULL) return buf->_iosurfaceRoot->_res.token_id;
    if (buf->_noCopyRoot && buf->_noCopyRoot->_res.token_id != 0ULL) return buf->_noCopyRoot->_res.token_id;
    if (buf->_smallSlab && buf->_smallSlab->_res.token_id != 0ULL) return buf->_smallSlab->_res.token_id;
    if (buf->_rootRes.token_id != 0ULL) return buf->_rootRes.token_id;
    return buf->_res.token_id;
}

// YES when `resource` is mapped GPU read-only (immutable host pages or a strict-RO IOSurface
// import). A Write *declaration* on such a resource (useResource:, or a binding to a pipeline that
// has no access reflection) is conservative bookkeeping, not a proven write: it is tracked as a read
// instead of failing the whole command buffer. Definite writes (attachments, blit/fill/copy
// destinations, mipmap generation, reflected shader writes) still fail closed.
static inline BOOL nm_v2_resource_is_gpu_ro(id<MTLResource> resource) {
    if ([resource isKindOfClass:[NMV2Buffer class]]) return ((NMV2Buffer *)resource)->_isGpuRo;
    if ([resource isKindOfClass:[NMV2Texture class]]) {
        NMV2Texture *t = (NMV2Texture *)resource;
        return t->_gpuReadOnly || t->_isImmutableGpuRo;
    }
    return NO;
}

static inline uint64_t nm_v2_texture_root_token(NMV2Texture *tex) {
    NMV2Texture *cur = tex;
    for (uint32_t depth = 0; cur && depth < 16u; ++depth) {
        if (cur->_parentBuffer) return nm_v2_buffer_root_token(cur->_parentBuffer);
        if (cur->_heap && cur->_heap->_res.token_id != 0ULL) return cur->_heap->_res.token_id;
        if (cur->_iosurfaceRoot && cur->_iosurfaceRoot->_res.token_id != 0ULL) return cur->_iosurfaceRoot->_res.token_id;
        if (cur->_rootRes.token_id != 0ULL) return cur->_rootRes.token_id;
        if (!cur->_parentTexture || cur->_parentTexture == cur) {
            return cur->_res.token_id;
        }
        cur = cur->_parentTexture;
    }
    return cur ? cur->_res.token_id : 0ULL;
}

// --- Cross-TU NMV2_PRIVATE prototypes ---
NMV2_PRIVATE BOOL nm_v2_copy_2d_rows_safe(uint8_t *dstBase,
                                          uint64_t dstLimit,
                                          uint64_t dstStartOff,
                                          uint64_t dstPitch,
                                          uint64_t dstSliceStride,
                                          uint64_t dstPhysStartOff,
                                          const uint8_t *srcBase,
                                          uint64_t srcLimit,
                                          uint64_t srcStartOff,
                                          uint64_t srcPitch,
                                          uint64_t srcSliceStride,
                                          uint64_t srcPhysStartOff,
                                          BOOL samePhysicalBacking,
                                          size_t rowBytes,
                                          size_t height,
                                          size_t depth,
                                          BOOL forceSnapshotBounce = NO);
NMV2_PRIVATE Class nm_v2_device_superclass(void);
NMV2_PRIVATE id<MTLTexture> nm_v2_converted_ycbcr_texture(id<MTLDevice> device,
                                                          MTLTextureDescriptor *desc,
                                                          IOSurfaceRef surface,
                                                          NSUInteger plane);
NMV2_PRIVATE void nm_v2_refresh_ycbcr_texture(NMV2Texture *tex, NMV2CommandBuffer *curCb);

static inline void nm_v2_maybe_refresh_ycbcr_texture(__unsafe_unretained NMV2Texture *tex,
                                                     __unsafe_unretained NMV2CommandBuffer *curCb) {
    if (__builtin_expect(tex != nil && tex->_hasIosurfaceBacking, 0)) {
        if (__builtin_expect(tex->_ycbcrConv != nil ||
                             (tex->_parentTexture != nil && tex->_parentTexture->_ycbcrConv != nil), 0)) {
            nm_v2_refresh_ycbcr_texture(tex, curCb);
        }
    }
}
#if NM_V2_HAS_AIR_CACHE && defined(NM_ENABLE_AIR_SERVICE)
NMV2_PRIVATE bool nm_v2_air_service_is_enabled(void);
NMV2_PRIVATE Class nm_v2_air_device_callbacks_class(void);
NMV2_PRIVATE void nm_v2_air_service_prewarm(id device);
#endif

NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_transient_bo_ex(id<MTLDevice> device, uint16_t kind,
                                                          const void *initBytes, size_t byteLen,
                                                          size_t allocBytes, BOOL poolable);
NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_transient_bo(id<MTLDevice> device, uint16_t kind,
                                                       const void *initBytes, size_t byteLen,
                                                       size_t allocBytes);
NMV2_PRIVATE NMV2TransientBO *nm_v2_alloc_pooled_staging_bo(id<MTLDevice> device,
                                                            const void *initBytes, size_t byteLen,
                                                            size_t allocBytes, BOOL zeroInit);
NMV2_PRIVATE BOOL nm_v2_cb_has_write_to_buffer(NMV2DeviceState *st,
                                               NMV2CommandBuffer *cb,
                                               NMV2Buffer *buf,
                                               uint64_t off,
                                               uint64_t len);
NMV2_PRIVATE BOOL nm_v2_cb_has_write_to_buffer_in_current_batch(NMV2DeviceState *st,
                                                                NMV2CommandBuffer *cb,
                                                                NMV2Buffer *buf,
                                                                uint64_t off,
                                                                uint64_t len);
NMV2_PRIVATE BOOL nm_v2_cb_has_unsatisfied_event_wait(NMV2CommandBuffer *cb);
NMV2_PRIVATE NmEmitStatus nm_v2_pack_ubo_or_stage(id<MTLDevice> device,
                                                  NMV2CommandBuffer *cmdBuf,
                                                  NMV2Buffer *buf,
                                                  uint64_t offset,
                                                  uint64_t sz,
                                                  uint32_t *outSlotDwords,
                                                  NmV2ResourceInfo *outBoundRes,
                                                  uint64_t *outBoundOffset = nullptr,
                                                  BOOL inRenderPass = NO);

// Pipeline compiler / library / reflection cross-TU helpers (NMV2PipelineCompiler.mm)
NMV2_PRIVATE NSData *nm_v2_extract_contiguous_data(id obj);
NMV2_PRIVATE NSData *nm_v2_wrap_air_bitcode_as_mtlb(const uint8_t *bcBytes,
                                                    size_t bcLen,
                                                    NSString *funcName,
                                                    MTLFunctionType fnType);
NMV2_PRIVATE NSData *nm_v2_compile_glir_to_air_mtlb(NSData *glirData,
                                                    MTLFunctionType fnType,
                                                    NSString *fallbackName,
                                                    NSString *__autoreleasing *outResolvedName,
                                                    NSData *__autoreleasing *outPluginReturnData,
                                                    NSString *__autoreleasing *outError);
NMV2_PRIVATE NSArray<NMV2Function *> *nm_v2_collect_linked_functions(
    MTLLinkedFunctions *lf,
    std::vector<uint8_t> *outHashes32,
    uint32_t *outMissingCount,
    NSArray *preloadedLibraries = nil);
NMV2_PRIVATE NSArray *nm_v2_effective_preloaded_libraries(NSArray *descriptorLibraries, NMV2Function *fn);
#if NM_V2_HAS_AIR_COMPILER
NMV2_PRIVATE BOOL nm_v2_compile_air_function_ex(NMV2DeviceState *st, NMV2Function *fn,
                                                MTLFunctionConstantValues *constantValues,
                                                MTLLinkedFunctions *linkedFunctions,
                                                BOOL allowDeferOnMissingLinked,
                                                BOOL forceFsDescSet1,
                                                BOOL *outDeferred,
                                                NSError **error,
                                                uint32_t rasterSampleCount = 1u,
                                                const uint32_t *localSizeOverride = nullptr,
                                                NSArray *preloadedLibraries = nil,
                                                uint32_t extraAirFlags = 0u,
                                                const NmV2AirSpecOpts *specOpts = nullptr);
NMV2_PRIVATE BOOL nm_v2_compile_air_function(NMV2DeviceState *st, NMV2Function *fn,
                                             MTLFunctionConstantValues *constantValues,
                                             MTLLinkedFunctions *linkedFunctions,
                                             NSError **error,
                                             NSArray *preloadedLibraries = nil);
#endif
#if NM_V2_HAS_AIR_REFLECTION_TYPES
NMV2_PRIVATE NSArray<NMV2Argument *> *nm_v2_build_reflection_arguments(const NmAirInspectedReflection *refl);
#endif
NMV2_PRIVATE NMV2Function *nm_v2_clone_compiled_function(NMV2Function *src);
NMV2_PRIVATE void nm_v2_library_adopt_compile_options(NMV2Library *lib, MTLCompileOptions *options);
NMV2_PRIVATE NMV2VisibleFunctionTable *nm_v2_new_visible_function_table(id<MTLDevice> device,
                                                                        MTLVisibleFunctionTableDescriptor *descriptor);

// Slow-path arena allocators (called only on chunk miss from NMV2HotInline.h fast-paths)
NMV2_PRIVATE BOOL nm_v2_cb_data_arena_slice_slow(
    __unsafe_unretained NMV2CommandBuffer *cb,
    const void *initBytes,
    size_t byteLen,
    size_t sliceBytes,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset);
NMV2_PRIVATE BOOL nm_v2_cb_desc_arena_slice_slow(
    __unsafe_unretained NMV2CommandBuffer *cb,
    size_t poolBytes,
    size_t sliceBytes,
    BOOL zeroInit,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset);

// Cached Class pointers for nm_v2_as_* fast-path checks (defined in NativeAdrenoMetalV2.mm)
NMV2_PRIVATE extern Class g_nmv2ClsBuffer;
NMV2_PRIVATE extern Class g_nmv2ClsTexture;
NMV2_PRIVATE extern Class g_nmv2ClsSampler;
NMV2_PRIVATE extern Class g_nmv2ClsDepthStencil;
NMV2_PRIVATE extern Class g_nmv2ClsRenderPso;


#pragma clang diagnostic pop
