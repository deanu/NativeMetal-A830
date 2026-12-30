// SPDX-License-Identifier: MIT
// NMV2SyncAndQueue.mm — Event, SharedEvent, Fence, CommandQueue, CommandBuffer & arena slow-paths.

#import "NMV2HotInline.h"
#include "nm_ws_capture_skip.h"

namespace {
std::atomic<bool> gWsCapSkipHooked{false};
std::atomic<uint32_t> gWsExtUpdateDepth{0u};
std::atomic<uint64_t> gWsExtUpdateStartNs{0ULL};
std::atomic<uint64_t> gWsCapSkipped{0ULL};
std::atomic<uint64_t> gWsCapKeptOff{0ULL};
std::atomic<uint64_t> gWsCapKeptThread{0ULL};
std::atomic<uint64_t> gWsCapKeptNoUpd{0ULL};
std::atomic<uint64_t> gWsCapKeptStale{0ULL};
std::atomic<uint64_t> gWsCapLastLogNs{0ULL};

using WsBeginExtUpdFn = uintptr_t (*)(id, SEL, void *, BOOL);
using WsFinishExtUpdFn = uintptr_t (*)(id, SEL, void *, uint64_t, void *);
WsBeginExtUpdFn gOrigWsBeginExtUpd = nullptr;
WsFinishExtUpdFn gOrigWsFinishExtUpd = nullptr;

uintptr_t nm_v2_ws_begin_ext_upd(id self, SEL _cmd, void *a1, BOOL sw) {
    if (pthread_main_np() != 0) {
        if (gWsExtUpdateDepth.fetch_add(1u, std::memory_order_acq_rel) == 0u) {
            gWsExtUpdateStartNs.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), std::memory_order_release);
        }
    }
    return gOrigWsBeginExtUpd ? gOrigWsBeginExtUpd(self, _cmd, a1, sw) : 0u;
}

uintptr_t nm_v2_ws_finish_ext_upd(id self, SEL _cmd, void *a1, uint64_t flags, void *dbg) {
    const uintptr_t r = gOrigWsFinishExtUpd ? gOrigWsFinishExtUpd(self, _cmd, a1, flags, dbg) : 0u;
    if (pthread_main_np() != 0) {
        uint32_t cur = gWsExtUpdateDepth.load(std::memory_order_acquire);
        while (cur > 0u && !gWsExtUpdateDepth.compare_exchange_weak(cur, cur - 1u, std::memory_order_acq_rel)) {}
        if (cur == 1u) {
            gWsExtUpdateStartNs.store(0ULL, std::memory_order_release);
        }
    }
    return r;
}

void nm_v2_ws_capskip_install_once() {
    static std::once_flag sOnce;
    std::call_once(sOnce, []() {
        if (!nm_v2_is_window_server_proc() || !nm_v2_cfg()->capskip_enabled) return;
        Class cls = objc_getClass("CAWindowServerDisplay");
        if (!cls) return;
        Method mBegin = class_getInstanceMethod(cls, sel_registerName("beginExternalUpdate:usingSoftwareRenderer:"));
        Method mFinish = class_getInstanceMethod(cls, sel_registerName("finishExternalUpdate:withFlags:debugInfo:"));
        if (!mBegin || !mFinish) return;
        gOrigWsBeginExtUpd = reinterpret_cast<WsBeginExtUpdFn>(method_setImplementation(mBegin, reinterpret_cast<IMP>(nm_v2_ws_begin_ext_upd)));
        gOrigWsFinishExtUpd = reinterpret_cast<WsFinishExtUpdFn>(method_setImplementation(mFinish, reinterpret_cast<IMP>(nm_v2_ws_finish_ext_upd)));
        if (gOrigWsBeginExtUpd && gOrigWsFinishExtUpd) {
            gWsCapSkipHooked.store(true, std::memory_order_release);
            os_log_info(nm_v2_os_log(), "nmv2-wscap: hooked CAWindowServerDisplay external update");
        }
    });
}

NmWsCapDecision nm_v2_ws_capture_decide_now() {
    nm_v2_ws_capskip_install_once();
    const bool capskipOn = nm_v2_is_window_server_proc() && nm_v2_cfg()->capskip_enabled;
    const bool hooked = gWsCapSkipHooked.load(std::memory_order_acquire);
    const bool onMain = (pthread_main_np() != 0);
    const bool inUpd = (gWsExtUpdateDepth.load(std::memory_order_acquire) > 0u);
    const uint64_t startNs = gWsExtUpdateStartNs.load(std::memory_order_acquire);
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const NmWsCapDecision dec = nm_ws_capture_decide(capskipOn, hooked, onMain, inUpd, startNs, nowNs);
    switch (dec) {
        case NM_WS_CAP_SKIP: gWsCapSkipped.fetch_add(1u, std::memory_order_relaxed); break;
        case NM_WS_CAP_KEEP_OFF: gWsCapKeptOff.fetch_add(1u, std::memory_order_relaxed); break;
        case NM_WS_CAP_KEEP_OTHER_THREAD: gWsCapKeptThread.fetch_add(1u, std::memory_order_relaxed); break;
        case NM_WS_CAP_KEEP_NO_UPDATE: gWsCapKeptNoUpd.fetch_add(1u, std::memory_order_relaxed); break;
        case NM_WS_CAP_KEEP_STALE: gWsCapKeptStale.fetch_add(1u, std::memory_order_relaxed); break;
    }
    if (nm_v2_is_window_server_proc()) {
        uint64_t prevLog = gWsCapLastLogNs.load(std::memory_order_relaxed);
        if (nm_ws_capture_log_due(prevLog, nowNs) &&
            gWsCapLastLogNs.compare_exchange_strong(prevLog, nowNs, std::memory_order_relaxed)) {
            os_log_info(nm_v2_os_log(), "nmv2-wscap: skipped=%llu kept_off=%llu kept_thread=%llu kept_no_upd=%llu kept_stale=%llu",
                        (unsigned long long)gWsCapSkipped.load(std::memory_order_relaxed),
                        (unsigned long long)gWsCapKeptOff.load(std::memory_order_relaxed),
                        (unsigned long long)gWsCapKeptThread.load(std::memory_order_relaxed),
                        (unsigned long long)gWsCapKeptNoUpd.load(std::memory_order_relaxed),
                        (unsigned long long)gWsCapKeptStale.load(std::memory_order_relaxed));
        }
    }
    return dec;
}
}  // namespace

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

@implementation NMV2SharedEventListenerEntry
@end
@implementation NMV2PendingEventOp
@end
@implementation NMV2PendingPresent
@end
@implementation NMV2DeferredUboCopy
@end
@implementation NMV2CmdSegment
- (void)dealloc {
    if (_batch) {
        nm_v2_batch_destroy(_batch);
        _batch = nullptr;
    }
}
@end
@implementation NMV2DeclaredResourceEntry
@end

@implementation NMV2Event
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalEvent"; }
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _cond = [[NSCondition alloc] init];
    _signaledValue = 0;
    _enableBarrier = YES;
    return self;
}
- (id<MTLDevice>)device { return _device; }
- (BOOL)enableBarrier { return _enableBarrier; }
- (void)setEnableBarrier:(BOOL)enable { _enableBarrier = enable; }
- (BOOL)supportsRollback { return NO; }
- (BOOL)_waitForValue:(uint64_t)targetValue timeoutSeconds:(double)timeoutSec {
    // Pass D1/D2 P1: timeoutSec == 0.0 MUST poll immediately without blocking!
    // Pass negative timeoutSec (< 0.0) for infinite wait.
    [_cond lock];
    if (_signaledValue >= targetValue) {
        [_cond unlock];
        return YES;
    }
    if (timeoutSec == 0.0) {
        [_cond unlock];
        return NO;
    }
    NSDate *deadline = (timeoutSec > 0.0) ? [NSDate dateWithTimeIntervalSinceNow:timeoutSec] : nil;
    while (_signaledValue < targetValue) {
        if (deadline) {
            if (![_cond waitUntilDate:deadline]) {
                const BOOL met = (_signaledValue >= targetValue);
                [_cond unlock];
                return met;
            }
        } else {
            [_cond wait];
        }
    }
    [_cond unlock];
    return YES;
}
- (void)_signalFromGpuOrCpu:(uint64_t)newValue {
    [_cond lock];
    if (newValue > _signaledValue) {
        _signaledValue = newValue;
        if (_eventRes.cpu_ptr) {
            memcpy(_eventRes.cpu_ptr, &newValue, sizeof(newValue));
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev && _eventRes.token_id != 0) {
                nm_v2_resource_mark_cpu_written(dev, _eventRes.token_id,
                                                _eventRes.token_generation,
                                                _eventRes.token_kind, _eventRes.token_flags);
            }
        }
    }
    [_cond broadcast];
    [_cond unlock];
}
- (void)dealloc {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (_smallSlab) {
        const NmV2ResourceInfo savedRes = _eventRes;
        uint32_t sliceDestroyStatus = NM_V2_DESTROY_FREED;
        if (dev && _eventRes.token_id != 0) {
            (void)nm_v2_resource_destroy_ex(dev, _eventRes.token_id, _eventRes.token_generation,
                                            _eventRes.token_kind, _eventRes.token_flags, &sliceDestroyStatus);
            _eventRes.token_id = 0;
        }
        NMV2DeviceState *slabSt = nm_v2_state(_device);
        if (slabSt) {
            if (sliceDestroyStatus == NM_V2_DESTROY_FREED) {
                [slabSt _returnSmallBufferSliceToSlab:_smallSlab
                                               offset:_smallSliceOffset
                                                 size:_smallSliceAllocSize];
            } else {
                [slabSt _deferSmallBufferSliceRetireSlab:_smallSlab
                                                     res:savedRes
                                                  offset:_smallSliceOffset
                                                    size:_smallSliceAllocSize];
            }
        }
        _smallSlab = nil;
    } else if (dev && _eventRes.token_id != 0) {
        nm_v2_resource_destroy(dev, _eventRes.token_id, _eventRes.token_generation,
                               _eventRes.token_kind, _eventRes.token_flags);
    }
}
@end
static char kNMV2IosSharedEventListenerKey;
static os_unfair_lock sIosSharedEventListenerLock = OS_UNFAIR_LOCK_INIT;
static id nm_v2_iosurface_listener_for(MTLSharedEventListener *listener, dispatch_queue_t q) {
    Class lCls = NSClassFromString(@"IOSurfaceSharedEventListener");
    if (!lCls || ![lCls instancesRespondToSelector:@selector(initWithDispatchQueue:)]) {
        return nil;
    }
    if (!listener) {
        static id sDefaultIosListener = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            dispatch_queue_t defQ = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
            sDefaultIosListener = [(id<NMV2IOSurfaceSharedEventListenerProtocol>)[lCls alloc]
                initWithDispatchQueue:defQ];
        });
        return sDefaultIosListener;
    }
    os_unfair_lock_lock(&sIosSharedEventListenerLock);
    id existing = objc_getAssociatedObject(listener, &kNMV2IosSharedEventListenerKey);
    os_unfair_lock_unlock(&sIosSharedEventListenerLock);
    if (existing) return existing;
    id created = [(id<NMV2IOSurfaceSharedEventListenerProtocol>)[lCls alloc] initWithDispatchQueue:q];
    if (!created) return nil;
    os_unfair_lock_lock(&sIosSharedEventListenerLock);
    id chosen = objc_getAssociatedObject(listener, &kNMV2IosSharedEventListenerKey);
    if (!chosen) {
        objc_setAssociatedObject(listener, &kNMV2IosSharedEventListenerKey, created,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        chosen = created;
    }
    os_unfair_lock_unlock(&sIosSharedEventListenerLock);
    return chosen;
}

@implementation NMV2SharedEvent
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalSharedEvent"; }
- (instancetype)initWithIOSurfaceSharedEvent:(id)iosEv {
    self = [super init];
    if (!self) return nil;
    _listeners = [[NSMutableArray alloc] init];
    if (iosEv) {
        _ioSurfaceSharedEvent = iosEv;
    } else {
        Class cls = NSClassFromString(@"IOSurfaceSharedEvent");
        if (cls) {
            _ioSurfaceSharedEvent = [[cls alloc] init];
        }
    }
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(signaledValue)]) {
        _signaledValue = [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent signaledValue];
    }
    _lastLocalSignaledValue = _signaledValue;
    _consecutiveTimeouts = 0u;
    _everExternallySignaled = (iosEv != nil && _signaledValue > 0ULL) ? YES : NO;
    return self;
}
- (instancetype)init {
    return [self initWithIOSurfaceSharedEvent:nil];
}
- (mach_port_t)eventPort {
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(eventPort)]) {
        return [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent eventPort];
    }
    return MACH_PORT_NULL;
}
- (uint64_t)labelTraceID {
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(globalTraceObjectID)]) {
        return [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent globalTraceObjectID];
    }
    return _globalTraceObjectID;
}
- (MTLSharedEventHandle *)newSharedEventHandle {
    if (self.eventPort == MACH_PORT_NULL) return nil;
    Class cls = NSClassFromString(@"MTLSharedEventHandle");
    if (!cls || ![cls instancesRespondToSelector:@selector(initWithSharedEvent:)]) return nil;
    return [[cls alloc] initWithSharedEvent:self];
}
- (id)IOSurfaceSharedEvent { return _ioSurfaceSharedEvent; }
- (BOOL)supportsRollback { return NO; }
- (uint64_t)signaledValue {
    uint64_t iosVal = 0ULL;
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(signaledValue)]) {
        iosVal = [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent signaledValue];
    }
    [_cond lock];
    if (iosVal > _lastLocalSignaledValue) {
        _everExternallySignaled = YES;
        _consecutiveTimeouts = 0u;
    }
    if (iosVal > _signaledValue) _signaledValue = iosVal;
    const uint64_t v = _signaledValue;
    [_cond unlock];
    return v;
}
- (void)setSignaledValue:(uint64_t)value {
    [self _signalFromGpuOrCpu:value];
}
- (void)_signalFromGpuOrCpu:(uint64_t)newValue {
    NSMutableArray<NMV2SharedEventListenerEntry *> *toFire = nil;
    uint64_t firedVal = 0;
    [_cond lock];
    if (newValue > _lastLocalSignaledValue) {
        _lastLocalSignaledValue = newValue;
    }
    _consecutiveTimeouts = 0u;
    if (newValue > _signaledValue) {
        _signaledValue = newValue;
        if (_eventRes.cpu_ptr) {
            memcpy(_eventRes.cpu_ptr, &newValue, sizeof(newValue));
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev && _eventRes.token_id != 0) {
                nm_v2_resource_mark_cpu_written(dev, _eventRes.token_id,
                                                _eventRes.token_generation,
                                                _eventRes.token_kind, _eventRes.token_flags);
            }
        }
    }
    firedVal = _signaledValue;
    if (_listeners.count > 0) {
        toFire = [[NSMutableArray alloc] init];
        NSMutableArray<NMV2SharedEventListenerEntry *> *remaining = [[NSMutableArray alloc] init];
        for (NMV2SharedEventListenerEntry *entry in _listeners) {
            if (firedVal >= entry->_targetValue) {
                [toFire addObject:entry];
            } else {
                [remaining addObject:entry];
            }
        }
        _listeners = remaining;
    }
    [_cond broadcast];
    [_cond unlock];

    // Propagate monotonically to XNU IOSurfaceSharedEvent so cross-process waiters/listeners
    // (e.g. com.apple.WebKit.GPU <-> WindowServer / CoreAnimation) wake immediately.
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(setSignaledValue:)]) {
        id<NMV2IOSurfaceSharedEventProtocol> iosEv = (id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent;
        if (firedVal > iosEv.signaledValue) {
            iosEv.signaledValue = firedVal;
        }
    }

    for (NMV2SharedEventListenerEntry *entry in toFire) {
        dispatch_queue_t q = entry->_queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
        MTLSharedEventNotificationBlock blk = entry->_block;
        if (blk) {
            dispatch_async(q, ^{
                blk(self, firedVal);
            });
        }
    }
}
- (BOOL)_waitForValue:(uint64_t)targetValue timeoutSeconds:(double)timeoutSec {
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(waitUntilSignaledValue:timeoutMS:)]) {
        if ([self signaledValue] >= targetValue) return YES;
        if (timeoutSec == 0.0) return NO;
        // Cross-process timeout circuit breaker: if an event has timed out repeatedly
        // without EVER observing an external producer signal, avoid stalling subsequent
        // waits. Once an external producer is proven (_everExternallySignaled == YES),
        // NEVER zero out the wait budget so transient load spikes cannot cause tearing.
        BOOL breakerTrip = NO;
        if (timeoutSec > 0.0) {
            [_cond lock];
            breakerTrip = (!_everExternallySignaled && _consecutiveTimeouts >= 3u);
            [_cond unlock];
        }
        const uint64_t timeoutMs = breakerTrip
            ? 0ULL
            : ((timeoutSec < 0.0) ? UINT64_MAX : (uint64_t)ceil(timeoutSec * 1000.0));
        const BOOL met = [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent
            waitUntilSignaledValue:targetValue timeoutMS:timeoutMs];
        if (met) {
            const uint64_t cur = [self signaledValue];
            [_cond lock];
            if (cur > _lastLocalSignaledValue) {
                _everExternallySignaled = YES;
            }
            _consecutiveTimeouts = 0u;
            [_cond unlock];
        } else if (timeoutSec > 0.0 && !breakerTrip) {
            [_cond lock];
            if (_consecutiveTimeouts < UINT32_MAX) {
                ++_consecutiveTimeouts;
            }
            [_cond unlock];
        }
        return met;
    }
    return [super _waitForValue:targetValue timeoutSeconds:timeoutSec];
}
- (void)notifyListener:(MTLSharedEventListener *)listener
               atValue:(uint64_t)value
                 block:(MTLSharedEventNotificationBlock)block {
    if (!block) return;
    dispatch_queue_t q = (listener && listener.dispatchQueue)
        ? listener.dispatchQueue
        : dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    MTLSharedEventNotificationBlock copied = [block copy];
    if (_ioSurfaceSharedEvent &&
        [_ioSurfaceSharedEvent respondsToSelector:@selector(notifyListener:atValue:block:)]) {
        id iosListener = nm_v2_iosurface_listener_for(listener, q);
        if (iosListener) {
            NMV2SharedEvent *strongSelf = self;
            [(id<NMV2IOSurfaceSharedEventProtocol>)_ioSurfaceSharedEvent
                notifyListener:iosListener
                       atValue:value
                         block:^(id _ev, uint64_t signaled) {
                (void)_ev;
                (void)iosListener;
                @autoreleasepool {
                    copied(strongSelf, signaled);
                }
            }];
            return;
        }
    }
    uint64_t curVal = 0;
    BOOL fireNow = NO;
    [_cond lock];
    curVal = _signaledValue;
    if (curVal >= value) {
        fireNow = YES;
    } else {
        NMV2SharedEventListenerEntry *entry = [[NMV2SharedEventListenerEntry alloc] init];
        entry->_targetValue = value;
        entry->_queue = q;
        entry->_block = copied;
        [_listeners addObject:entry];
    }
    [_cond unlock];
    if (fireNow) {
        dispatch_async(q, ^{
            copied(self, curVal);
        });
    }
}
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds {
    if (milliseconds == 0ULL) {
        return [self _waitForValue:value timeoutSeconds:0.0];
    }
    if (milliseconds == UINT64_MAX) {
        return [self _waitForValue:value timeoutSeconds:-1.0];
    }
    return [self _waitForValue:value timeoutSeconds:((double)milliseconds / 1000.0)];
}
@end

@implementation NMV2Fence
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalFence"; }
- (id<MTLDevice>)device { return _device; }
@end

NMV2_PRIVATE void nm_v2_device_note_submit_queued(NMV2DeviceState *st) {
    if (!st) return;
    st->_pendingAsyncSubmits.fetch_add(1u, std::memory_order_acq_rel);
}

NMV2_PRIVATE void nm_v2_device_note_submit_finished(NMV2DeviceState *st) {
    if (!st) return;
    const uint32_t prev = st->_pendingAsyncSubmits.fetch_sub(1u, std::memory_order_acq_rel);
    if (prev <= 1u && st->_asyncSubmitCond) {
        [st->_asyncSubmitCond lock];
        [st->_asyncSubmitCond broadcast];
        [st->_asyncSubmitCond unlock];
    }
}

NMV2_PRIVATE void nm_v2_device_drain_pending_submits_for_purge(NMV2DeviceState *st) {
    if (!st || !st->_asyncSubmitCond) return;
    if (tNMV2ActiveSubmitQueue != nullptr) return;
    if (st->_pendingAsyncSubmits.load(std::memory_order_acquire) == 0u) return;
    [st->_asyncSubmitCond lock];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
    while (st->_pendingAsyncSubmits.load(std::memory_order_acquire) > 0u) {
        if (![st->_asyncSubmitCond waitUntilDate:deadline]) break;
    }
    [st->_asyncSubmitCond unlock];
}

@implementation NMV2CommandQueue
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalCommandQueue"; }
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _maxCommandBufferCount = 64;
    _waitedForSingleDispatch.store(false, std::memory_order_relaxed);
    _gpuPriority = 2; // Normal (Ring 1); avoids 0 (High / Ring 0) when only bg priority is set
    _bgPriority = 3;  // Low (Ring 1)
    _executionEnabled = YES;
    _queueCond = [[NSCondition alloc] init];
    _enqueuedOrder = [[NSMutableArray alloc] init];
    _readyToSubmit = [[NSMutableArray alloc] init];
    _inFlightCommitted = [[NSMutableSet alloc] init];
    return self;
}
- (void)dealloc {
    if (_rtSubmitExecutor) _rtSubmitExecutor->stop();
    if (_rtCallbackExecutor) _rtCallbackExecutor->stop();
}
static constexpr NSUInteger kNMV2QueueOqScratchMaxIdle = 8u;
- (NMV2TransientBO *)_takeQueueOqScratchBo {
    NMV2TransientBO *bo = nil;
    NMV2_LOCK(self) {
        while (_queueOqScratchIdle.count > 0) {
            NMV2TransientBO *cand = _queueOqScratchIdle.lastObject;
            [_queueOqScratchIdle removeLastObject];
            if (cand && cand->_res.token_id != 0 && cand->_res.gpu_va != 0ULL &&
                (cand->_res.gpu_va & 31ULL) == 0ULL) {
                bo = cand;
                break;
            }
        }
    }
    if (bo) {
        return bo;
    }
    // Allocate outside queue lock; non-poolable so CB retirement returns it exclusively via
    // `_returnQueueOqScratchBo:` only after its GPU fence retires cleanly (never shared between
    // concurrently in-flight CBs, so a timed-out/quarantined CB can never poison a sibling CB).
    NMV2TransientBO *fresh = nm_v2_alloc_transient_bo_ex(_device, NM_RES_BUFFER, nullptr, 0, 64u * 1024u, NO);
    if (!fresh || fresh->_res.token_id == 0 || fresh->_res.gpu_va == 0ULL || (fresh->_res.gpu_va & 31ULL) != 0ULL) {
        return nil;
    }
    return fresh;
}
- (void)_returnQueueOqScratchBo:(NMV2TransientBO *)bo {
    if (!bo || bo->_res.token_id == 0 || bo->_res.gpu_va == 0ULL || (bo->_res.gpu_va & 31ULL) != 0ULL) {
        return;
    }
    NMV2_LOCK(self) {
        if (!_queueOqScratchIdle) {
            _queueOqScratchIdle = [[NSMutableArray alloc] initWithCapacity:kNMV2QueueOqScratchMaxIdle];
        }
        if (_queueOqScratchIdle.count < kNMV2QueueOqScratchMaxIdle) {
            [_queueOqScratchIdle addObject:bo];
        }
    }
}
- (void)_purgeQueueOqScratchIdle {
    __attribute__((objc_precise_lifetime)) NSArray<NMV2TransientBO *> *dropped = nil;
    NMV2_LOCK(self) {
        if (_queueOqScratchIdle.count > 0) {
            dropped = [_queueOqScratchIdle copy];
            [_queueOqScratchIdle removeAllObjects];
        }
    }
    dropped = nil;
}
// YES on `_submitQueue` and on the real-time submit executor's thread.
- (BOOL)_isOnSubmitQueue {
    if (dispatch_get_specific(&kNMV2SubmitQueueKey) == (__bridge void *)self) return YES;
    return (_rtSubmitExecutor && _rtSubmitExecutor->isCurrentThread()) ? YES : NO;
}
// Caller holds `_queueCond`.
- (void)_scheduleSubmitDrainLocked {
    _submitWorkerDispatched = YES;
    if (_rtSubmitExecutor) {
        _rtSubmitExecutor->enqueue(^{
            [self _drainSubmitWorker];
        });
        return;
    }
    dispatch_async(_submitQueue, ^{
        [self _drainSubmitWorker];
    });
}
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxCommandBufferCount { return _maxCommandBufferCount ? _maxCommandBufferCount : 64; }
- (int)backgroundTrackingPID { return _backgroundTrackingPID; }
- (void)setBackgroundTrackingPID:(int)pid { _backgroundTrackingPID = pid; }
- (BOOL)isOpenGLQueue { return _isOpenGLQueue; }
- (void)setIsOpenGLQueue:(BOOL)isGL { _isOpenGLQueue = isGL; }
- (BOOL)openGLModeEnabled { return _openGLModeEnabled; }
- (void)setOpenGLModeEnabled:(BOOL)enabled { _openGLModeEnabled = enabled; }
- (BOOL)isProfilingEnabled { return _profilingEnabled; }
- (void)setProfilingEnabled:(BOOL)enabled { _profilingEnabled = enabled; }
- (BOOL)isStatEnabled { return _statEnabled; }
- (void)setStatEnabled:(BOOL)enabled { _statEnabled = enabled; }
- (uint64_t)getStatOptions { return _statOptions; }
- (uint64_t)StatOptions { return _statOptions; }
- (void)setStatOptions:(uint64_t)opts { _statOptions = opts; }
- (uint64_t)getStatLocations { return _statLocations; }
- (uint64_t)StatLocations { return _statLocations; }
- (void)setStatLocations:(uint64_t)locs { _statLocations = locs; }
- (NSUInteger)numInternalSampleCounters { return _numInternalSampleCounters; }
- (void)setNumInternalSampleCounters:(NSUInteger)n { _numInternalSampleCounters = n; }
- (NSUInteger)numRequestedCounters { return _numRequestedCounters; }
- (void)setNumRequestedCounters:(NSUInteger)n { _numRequestedCounters = n; }
- (id)counterInfo { return _counterInfo; }
- (void)setCounterInfo:(id)info { _counterInfo = info; }
- (NSArray *)availableCounters { return @[]; }
- (NSArray *)availableCountersAndDict { return @[]; }
- (NSArray *)getRequestedCounters { return @[]; }
- (NSArray *)subdivideCounterList:(NSArray *)list { (void)list; return @[]; }
- (int)requestCounters:(NSArray *)counters { (void)counters; return 0; }
- (int)requestCounters:(NSArray *)counters withIndex:(NSUInteger)idx { (void)counters; (void)idx; return 0; }
- (void)addPerfSampleHandler:(id)handler { (void)handler; }
- (BOOL)executionEnabled { return _executionEnabled; }
- (void)setExecutionEnabled:(BOOL)enabled { _executionEnabled = enabled; }
- (BOOL)skipRender { return _skipRender; }
- (void)setSkipRender:(BOOL)skip { _skipRender = skip; }
- (BOOL)commitSynchronously { return NO; }
- (BOOL)commitsWithQoS { return NO; }
- (BOOL)disableCrossQueueHazardTracking { return NO; }
- (NSUInteger)qosLevel { return 0; }
- (BOOL)supportsBackgroundAppRole { return NO; }
- (void)setCompletionQueue:(dispatch_queue_t)queue {
    if (queue) {
        // Tag custom completion queues with our private key so `waitUntilScheduled` /
        // `waitUntilCompleted` can detect callers directly occupying a custom serial queue!
        dispatch_queue_set_specific(queue, &kNMV2CustomCompQueueKey, (__bridge void *)queue, nullptr);
    }
    NMV2_LOCK(self) {
        _completionQueue = queue;
    }
}
- (dispatch_queue_t)completionQueue {
    NMV2_LOCK(self) {
        return _completionQueue;
    }
}
- (void)setSubmissionQueue:(dispatch_queue_t)queue {
    NMV2_LOCK(self) {
        _submissionQueue = queue;
    }
}
- (dispatch_queue_t)commitQueue {
    NMV2_LOCK(self) {
        return _submissionQueue ? _submissionQueue : _submitQueue;
    }
}
- (void)_takeOverReadyOnSubmitQueueUpTo:(NMV2CommandBuffer *)targetCb {
    if (![self _isOnSubmitQueue] ||
        tNMV2ActiveSubmitQueue == (__bridge const void *)self) {
        return;
    }
    NMV2DeviceState *st = nm_v2_state(_device);
    for (;;) {
        [_queueCond lock];
        // Wait if an external inline thread is actively executing; otherwise take over
        // pending FIFO work directly on `_submitQueue` ONE CB AT A TIME (#510 P1 #13) so
        // remaining ready CBs stay visible in `_readyToSubmit` for concurrent UBO staging scans.
        while (_submitExecuting) {
            _queueCondWaiters += 1u;
            [_queueCond wait];
            _queueCondWaiters -= 1u;
        }
        if (_readyToSubmit.count == 0 ||
            (targetCb && [_readyToSubmit indexOfObjectIdenticalTo:targetCb] == NSNotFound)) {
            [_queueCond unlock];
            return;
        }
        _submitExecuting = YES;
        [_queueCond unlock];

        BOOL reachedTarget = NO;
        {
            NMV2ThreadPtrScope submitScope(&tNMV2ActiveSubmitQueue, (__bridge const void *)self);
            for (;;) {
                NMV2CommandBuffer *item = nil;
                [_queueCond lock];
                if (_readyToSubmit.count > 0 &&
                    (!targetCb || [_readyToSubmit indexOfObjectIdenticalTo:targetCb] != NSNotFound)) {
                    item = _readyToSubmit[0];
                    [_readyToSubmit removeObjectAtIndex:0];
                    _currentExecutingCB = item;
                }
                [_queueCond unlock];
                if (!item) break;
                if (st) st->_diagQueuedSubmitCount.fetch_add(1ULL, std::memory_order_relaxed);
                [item _executeCommitOnSubmitQueue];
                [_queueCond lock];
                _currentExecutingCB = nil;
                [_inFlightCommitted removeObject:item];
                if (_pendingSubmitCount > 0u) _pendingSubmitCount -= 1u;
                nm_v2_device_note_submit_finished(st);
                if (item->_waitFlagAtCommit && _pendingEventWaitSubmitCount > 0u) {
                    _pendingEventWaitSubmitCount -= 1u;
                }
                if (item->_submitSeq > _finishedSubmitSeq) {
                    _finishedSubmitSeq = item->_submitSeq;
                }
                if (_queueCondWaiters > 0u) [_queueCond broadcast];
                [_queueCond unlock];
                if (targetCb && item == targetCb) {
                    reachedTarget = YES;
                    break;
                }
            }
        }

        [_queueCond lock];
        _submitExecuting = NO;
        if (_readyToSubmit.count > 0 && !_submitWorkerDispatched) {
            [self _scheduleSubmitDrainLocked];
        }
        if (_queueCondWaiters > 0u) [_queueCond broadcast];
        [_queueCond unlock];
        if (targetCb || reachedTarget) return;
    }
}
- (void)finish {
    if (tNMV2ActiveSubmitQueue != (__bridge const void *)self) {
        const BOOL onSubmitQ = [self _isOnSubmitQueue];
        [_queueCond lock];
        NSSet<NMV2CommandBuffer *> *snapshotSet = [_inFlightCommitted copy];
        [_queueCond unlock];
        for (;;) {
            NMV2CommandBuffer *takeOverTarget = nil;
            [_queueCond lock];
            BOOL anyLeft = NO;
            for (NMV2CommandBuffer *cb in snapshotSet) {
                if ([_inFlightCommitted containsObject:cb]) {
                    anyLeft = YES;
                    break;
                }
            }
            if (!anyLeft) {
                [_queueCond unlock];
                break;
            }
            if (onSubmitQ) {
                // Only take over ready CBs up to the LAST CB belonging to `snapshotSet` so
                // CBs committed AFTER `finish` was called are never executed/waited on by `finish`!
                for (NSInteger i = (NSInteger)_readyToSubmit.count - 1; i >= 0; --i) {
                    NMV2CommandBuffer *cand = _readyToSubmit[(NSUInteger)i];
                    if ([snapshotSet containsObject:cand]) {
                        takeOverTarget = cand;
                        break;
                    }
                }
            }
            if (takeOverTarget) {
                [_queueCond unlock];
                [self _takeOverReadyOnSubmitQueueUpTo:takeOverTarget];
                continue;
            }
            _queueCondWaiters += 1u;
            [_queueCond wait];
            _queueCondWaiters -= 1u;
            [_queueCond unlock];
        }
    }
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st && st->_dev) {
        (void)nm_v2_device_wait_idle(st->_dev, nm_v2_fence_wait_timeout_ns());
    }
}
- (void)insertDebugCaptureBoundary {}
- (void)dispatchAvailableCompletionNotifications {}
- (void)addResidencySet:(id<MTLResidencySet>)residencySet {
    if (!residencySet || ![residencySet isKindOfClass:[NMV2ResidencySet class]]) return;
    NMV2_LOCK(self) {
        if (!_residencySets) _residencySets = [[NSMutableArray alloc] init];
        if ([_residencySets indexOfObjectIdenticalTo:(NMV2ResidencySet *)residencySet] == NSNotFound) {
            [_residencySets addObject:(NMV2ResidencySet *)residencySet];
        }
    }
}
- (void)addResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (!residencySets) return;
    for (NSUInteger i = 0; i < count; ++i) [self addResidencySet:residencySets[i]];
}
- (void)removeResidencySet:(id<MTLResidencySet>)residencySet {
    if (!residencySet || ![residencySet isKindOfClass:[NMV2ResidencySet class]]) return;
    NMV2_LOCK(self) {
        [_residencySets removeObjectIdenticalTo:(NMV2ResidencySet *)residencySet];
    }
}
- (void)removeResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (!residencySets) return;
    for (NSUInteger i = 0; i < count; ++i) [self removeResidencySet:residencySets[i]];
}
- (void)addInternalResidencySet:(id<MTLResidencySet>)residencySet { [self addResidencySet:residencySet]; }
- (void)addInternalResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    [self addResidencySets:residencySets count:count];
}
- (void)removeInternalResidencySet:(id<MTLResidencySet>)residencySet { [self removeResidencySet:residencySet]; }
- (void)removeInternalResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    [self removeResidencySets:residencySets count:count];
}
- (BOOL)setGPUPriority:(NSUInteger)priority {
    return [self setGPUPriority:priority offset:0];
}
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(unsigned short)offset {
    (void)offset;
    if (priority == 3 || priority > 5) return NO;
    _gpuPriority = priority;
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st && st->_dev) {
        nm_v2_device_set_priority(st->_dev, (uint32_t)_gpuPriority, (uint32_t)_bgPriority);
    }
    return YES;
}
- (NSUInteger)getGPUPriority { return _gpuPriority; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority {
    return [self setBackgroundGPUPriority:priority offset:0];
}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(unsigned short)offset {
    (void)offset;
    if (priority > 5) return NO;
    _bgPriority = priority;
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st && st->_dev) {
        nm_v2_device_set_priority(st->_dev, (uint32_t)_gpuPriority, (uint32_t)_bgPriority);
    }
    return YES;
}
- (NSUInteger)getBackgroundGPUPriority { return _bgPriority; }
- (BOOL)_setGPUPriority:(NSUInteger)priority backgroundPriority:(NSUInteger)bgPriority {
    if (priority == 3 || priority > 5 || bgPriority > 5) return NO;
    _gpuPriority = priority;
    _bgPriority = bgPriority;
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st && st->_dev) {
        nm_v2_device_set_priority(st->_dev, (uint32_t)_gpuPriority, (uint32_t)_bgPriority);
    }
    return YES;
}
- (pid_t)responsibleProcess { return _responsiblePid; }
- (void)setResponsibleProcess:(pid_t)pid { _responsiblePid = pid; }
- (void)_commitBuffer:(NMV2CommandBuffer *)cb preferInline:(BOOL)preferInline {
    if (!cb) return;
    [cb _runCommitTimeUboCopies];
    NSArray<NMV2ResidencySet *> *queueSets = nil;
    NMV2_LOCK(self) {
        if (_residencySets.count > 0) queueSets = [_residencySets copy];
    }
    [cb _applyResidencySetsBeforeCommit:queueSets];
    // #510 P1 #6: Register committed shadow write counts BEFORE returning from `commit`
    // (and outside `_queueCond` to maintain strict lock hierarchy!).
    [cb _registerCommittedShadowWritesIfNeeded];
    [cb _retainInUseSurfacesAtCommit];
    BOOL runInline = NO;
    NMV2DeviceState *commitSt = nm_v2_state(_device);
    // #510 P2 #16: Only disable inline submit when this CB actually overlaps a live shadow root
    // (never let an unrelated shadow root on the same device penalize 64B-aligned WindowServer drawables!).
    const BOOL hasDirectShadowOverlap = [cb _hasAnyDirectShadowOverlapForDeviceState:commitSt];

    [_queueCond lock];
    if (!cb->_enqueuedInQueue) {
        cb->_enqueuedInQueue = YES;
        [_enqueuedOrder addObject:cb];
    }
    if (!cb->_committedFlag) {
        NMV2_LOCK(cb) {
            if (cb->_status < MTLCommandBufferStatusCommitted) {
                cb->_status = MTLCommandBufferStatusCommitted;
            }
            cb->_waitFlagAtCommit = cb->_hasEventWaits;
            cb->_hasSegmentsAtCommit = (cb->_segments.count > 0);
            BOOL hasShadow = (cb->_curBatchShadowSyncs.count > 0) ||
                             (cb->_committedShadowWriteRoots.count > 0) ||
                             (cb->_curBatchDeferredUboCopies.count > 0) ||
                             hasDirectShadowOverlap;
            if (!hasShadow) {
                for (NMV2CmdSegment *seg in cb->_segments) {
                    if (seg && (seg->_shadowSyncs.count > 0 || seg->_deferredUboCopies.count > 0)) {
                        hasShadow = YES;
                        break;
                    }
                }
            }
            if (!hasShadow) {
                for (NMV2PendingPresent *p in cb->_presentedDrawables) {
                    if (p && p->_texture && (p->_texture->_iosurfaceShadowRoot || p->_texture->_plane1ShadowRoot)) {
                        hasShadow = YES;
                        break;
                    }
                }
            }
            cb->_hasShadowAtCommit = hasShadow;
        }
        cb->_committedFlag = YES;
        [_inFlightCommitted addObject:cb];
    }

    // Move continuous committed prefix from `_enqueuedOrder` into `_readyToSubmit`
    // in strict Metal enqueue order while holding `_queueCond`.
    BOOL movedAnyToReady = NO;
    while (_enqueuedOrder.count > 0) {
        NMV2CommandBuffer *head = _enqueuedOrder[0];
        if (!head->_committedFlag) break;
        [_enqueuedOrder removeObjectAtIndex:0];
        if (!head->_queuedForSubmit) {
            head->_queuedForSubmit = YES;
            head->_submitSeq = ++_issuedSubmitSeq;
            [_readyToSubmit addObject:head];
            _pendingSubmitCount += 1u;
            nm_v2_device_note_submit_queued(nm_v2_state(_device));
            if (head->_waitFlagAtCommit) {
                _pendingEventWaitSubmitCount += 1u;
            }
            movedAnyToReady = YES;
        }
    }

    // Inline caller-thread fast-path for `commitAndWaitUntilSubmitted` (eliminates the
    // 48-level XNU priority inversion between pri-79 WindowServer and background submit workers!):
    // Claim the single `_submitExecuting` token and execute the prefix `[0..idx(cb)]` ONE CB AT A TIME
    // (keeping remaining CBs visible in `_readyToSubmit` for concurrent UBO staging checks)
    // when no active submitter holds the token, caller is not re-entering `_executeCommitOnSubmitQueue`,
    // and `cb` reached `_readyToSubmit`. Any CB in the prefix with waits, segments, or shadow work
    // stays on `_submitQueue` unless the caller is already on `commitQueue` (`_submitQueue`).
    const BOOL onSubmitQ = [self _isOnSubmitQueue];
    if (preferInline && !_submitExecuting &&
        tNMV2ActiveSubmitQueue != (__bridge const void *)self) {
        const NSUInteger idx = [_readyToSubmit indexOfObjectIdenticalTo:cb];
        if (idx != NSNotFound) {
            BOOL prefixAllowed = YES;
            if (!onSubmitQ) {
                for (NSUInteger i = 0; i <= idx; ++i) {
                    NMV2CommandBuffer *item = _readyToSubmit[i];
                    if (item->_waitFlagAtCommit || item->_hasSegmentsAtCommit || item->_hasShadowAtCommit) {
                        prefixAllowed = NO;
                        break;
                    }
                }
            }
            if (prefixAllowed) {
                _submitExecuting = YES;
                runInline = YES;
            }
        }
    }

    // M3-2: Pop the first inline item inside the same `_queueCond` lock to halve lock traffic
    // (4 -> 2 acquisitions on the common single-CB inline fast-path).
    NMV2CommandBuffer *inlineItem = nil;
    if (runInline && _readyToSubmit.count > 0) {
        inlineItem = _readyToSubmit[0];
        [_readyToSubmit removeObjectAtIndex:0];
        _currentExecutingCB = inlineItem;
    }

    // Schedule `_submitQueue` INSIDE `_queueCond` so no two threads can race dispatch order.
    if (!runInline && !_submitExecuting && !_submitWorkerDispatched && _readyToSubmit.count > 0) {
        [self _scheduleSubmitDrainLocked];
    }
    if (movedAnyToReady) {
        // Wake any waiter on `_queueCond` (e.g. `finish` or `commitQueue` waiting for a blocked CB).
        if (_queueCondWaiters > 0u) [_queueCond broadcast];
    }
    [_queueCond unlock];

    if (runInline) {
        NMV2DeviceState *st = nm_v2_state(_device);
        NMV2ThreadPtrScope submitScope(&tNMV2ActiveSubmitQueue, (__bridge const void *)self);
        BOOL releasedExecuting = NO;
        for (NMV2CommandBuffer *item = inlineItem; item != nil; ) {
            // nm03 P0-5a: Close late-shadow-root inline commit window: if a non-64B IOSurface
            // shadow root overlapping `item`'s direct accesses appeared after commit, return `item`
            // to `_readyToSubmit` head (still under `_submitExecuting` FIFO ownership) and hand off
            // to `_submitQueue` so a caller thread can never block on `_shadowCond`.
            // Fast path is 1 atomic load (`_liveShadowRootCount == 0`).
            if (!onSubmitQ && [item _hasAnyDirectShadowOverlapForDeviceState:st]) {
                [_queueCond lock];
                _currentExecutingCB = nil;
                [_readyToSubmit insertObject:item atIndex:0];
                _submitExecuting = NO;
                if (!_submitWorkerDispatched) {
                    [self _scheduleSubmitDrainLocked];
                }
                if (_queueCondWaiters > 0u) [_queueCond broadcast];
                [_queueCond unlock];
                releasedExecuting = YES;
                break;
            }
            if (st) st->_diagInlineSubmitCount.fetch_add(1ULL, std::memory_order_relaxed);
            [item _executeCommitOnSubmitQueue];
            const BOOL isTarget = (item == cb);
            NMV2CommandBuffer *nextItem = nil;
            [_queueCond lock];
            _currentExecutingCB = nil;
            [_inFlightCommitted removeObject:item];
            if (_pendingSubmitCount > 0u) _pendingSubmitCount -= 1u;
            nm_v2_device_note_submit_finished(st);
            if (item->_waitFlagAtCommit && _pendingEventWaitSubmitCount > 0u) {
                _pendingEventWaitSubmitCount -= 1u;
            }
            if (item->_submitSeq > _finishedSubmitSeq) {
                _finishedSubmitSeq = item->_submitSeq;
            }
            if (isTarget || _readyToSubmit.count == 0) {
                _submitExecuting = NO;
                if (_readyToSubmit.count > 0 && !_submitWorkerDispatched) {
                    [self _scheduleSubmitDrainLocked];
                }
                releasedExecuting = YES;
            } else {
                nextItem = _readyToSubmit[0];
                [_readyToSubmit removeObjectAtIndex:0];
                _currentExecutingCB = nextItem;
            }
            if (_queueCondWaiters > 0u) [_queueCond broadcast];
            [_queueCond unlock];
            if (releasedExecuting) break;
            item = nextItem;
        }
        if (!releasedExecuting) {
            [_queueCond lock];
            _submitExecuting = NO;
            if (_readyToSubmit.count > 0 && !_submitWorkerDispatched) {
                [self _scheduleSubmitDrainLocked];
            }
            if (_queueCondWaiters > 0u) [_queueCond broadcast];
            [_queueCond unlock];
        }
    }
}
- (void)_drainSubmitWorker {
    NMV2DeviceState *st = nm_v2_state(_device);
    NMV2ThreadPtrScope submitScope(&tNMV2ActiveSubmitQueue, (__bridge const void *)self);
    for (;;) {
        NMV2CommandBuffer *item = nil;
        [_queueCond lock];
        while (_submitExecuting) {
            _queueCondWaiters += 1u;
            [_queueCond wait];
            _queueCondWaiters -= 1u;
        }
        if (_readyToSubmit.count > 0) {
            item = _readyToSubmit[0];
            [_readyToSubmit removeObjectAtIndex:0];
            _submitExecuting = YES;
            _currentExecutingCB = item;
        } else {
            _submitWorkerDispatched = NO;
            if (_queueCondWaiters > 0u) [_queueCond broadcast];
            [_queueCond unlock];
            return;
        }
        [_queueCond unlock];

        if (st) st->_diagQueuedSubmitCount.fetch_add(1ULL, std::memory_order_relaxed);
        [item _executeCommitOnSubmitQueue];

        [_queueCond lock];
        _currentExecutingCB = nil;
        _submitExecuting = NO;
        [_inFlightCommitted removeObject:item];
        if (_pendingSubmitCount > 0u) _pendingSubmitCount -= 1u;
        nm_v2_device_note_submit_finished(st);
        if (item->_waitFlagAtCommit && _pendingEventWaitSubmitCount > 0u) {
            _pendingEventWaitSubmitCount -= 1u;
        }
        if (item->_submitSeq > _finishedSubmitSeq) {
            _finishedSubmitSeq = item->_submitSeq;
        }
        if (_queueCondWaiters > 0u) [_queueCond broadcast];
        [_queueCond unlock];
    }
}
- (id<MTLCommandBuffer>)commandBuffer {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (!st || !st->_dev) return nil;
    // Wait outside all submission and resource locks. The Rust in-flight cap
    // rejects excess work rather than providing Metal command queue backpressure.
    dispatch_semaphore_wait(_availableBuffers, DISPATCH_TIME_FOREVER);
    NMV2CommandBuffer *cb = [[NMV2CommandBuffer alloc] init];
    if (!cb) {
        dispatch_semaphore_signal(_availableBuffers);
        return nil;
    }
    cb->_ownsQueueSlot = YES;
    cb->_device = _device;
    cb->_deviceState = st;
    cb->_backendBox = st->_backendBox;
    cb->_queue = self;
    cb->_status = MTLCommandBufferStatusNotEnqueued;
    cb->_retainedReferences = YES;
    // R7: Lazy-allocate rarely-used per-CB ObjC collections on first insert (nil-safe on all readers),
    // saving 7 heap alloc + 7 dealloc pairs on every command buffer (~500+ CBs/s).
    cb->_userDictionary = nil;
    cb->_scheduledHandlers = nil;
    cb->_presentedDrawables = nil;
    cb->_pendingEventWaits = nil;
    cb->_pendingEventSignals = nil;
    cb->_segments = nil;
    cb->_curBatchShadowSyncs = nil;
    cb->_retainedObjects = [[NSMutableArray alloc] initWithCapacity:32];
    cb->_lastDirectAccIdx[0] = SIZE_MAX;
    cb->_lastDirectAccIdx[1] = SIZE_MAX;
    cb->_lastDirectAccIdx[2] = SIZE_MAX;
    cb->_lastDirectAccIdx[3] = SIZE_MAX;
    cb->_waitCond = [[NSCondition alloc] init];
    cb->_submitDoneAtomic.store(false, std::memory_order_relaxed);
    if (nm_v2_batch_create(st->_dev, &cb->_batch) != NM_V2_OK) {
        return nil;
    }
    if (nm_v2_cfg()->gpu_times_enabled && (cb->_gpuClockZero = nm_v2_gpu_clock_zero(st->_dev))) {
        const uint64_t empty[2] = {};
        NMV2TransientBO *bo = nm_v2_alloc_transient_bo_ex(
            _device, NM_RES_BUFFER, empty, sizeof(empty), sizeof(empty), NO);
        if (bo) {
            const auto &r = bo->_res;
            if (nm_v2_batch_write_timestamp(cb->_batch, r.token_id, r.token_generation,
                                            r.token_kind, r.token_flags, 0) == NM_V2_OK) {
                cb->_gpuSamples = bo;
                [cb->_retainedObjects addObject:bo]; // includes timeout quarantine
            }
        }
    }
    return cb;
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
    NMV2CommandBuffer *cb = (NMV2CommandBuffer *)[self commandBuffer];
    if (cb) cb->_retainedReferences = NO;
    return cb;
}
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor {
    NMV2CommandBuffer *cb = (NMV2CommandBuffer *)[self commandBuffer];
    if (!cb) return nil;
    if (descriptor) {
        [cb configWithCommandBufferDescriptor:descriptor];
    }
    return cb;
}
- (void)setCommandDataCorruptModeSPI:(NSUInteger)mode { (void)mode; }
- (void)setQosLevel:(NSUInteger)level { (void)level; }
@end

static void nm_v2_apply_residency_allocs_to_batch(NmV2CommandBatch *batch,
                                                  NSArray<id<MTLAllocation>> *allocs) {
    if (!batch || !allocs || allocs.count == 0) return;
    for (id<MTLAllocation> a in allocs) {
        if ([a isKindOfClass:[NMV2Buffer class]]) {
            NMV2Buffer *b = (NMV2Buffer *)a;
            if (b->_res.token_id != 0) {
                if (b->_noCopyRoot &&
                    !b->_noCopyRoot->_everGpuWritten.load(std::memory_order_acquire)) {
                    NMV2BackendBox *bb = b->_backendBox ? b->_backendBox : b->_noCopyRoot->_backendBox;
                    if (bb) os_unfair_lock_lock(&bb->_didModifyFastLock);
                    b->_noCopyRoot->_everGpuWritten.store(true, std::memory_order_release);
                    if (bb) os_unfair_lock_unlock(&bb->_didModifyFastLock);
                }
                nm_v2_batch_use_resource(batch, b->_res.token_id, b->_res.token_generation,
                                         b->_res.token_kind, b->_res.token_flags, 1u);
            }
        } else if ([a isKindOfClass:[NMV2Texture class]]) {
            NMV2Texture *t = (NMV2Texture *)a;
            const uint32_t isWr = (t->_desc && (t->_desc.usage & (MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget))) ? 1u : 0u;
            if (t->_res.token_id != 0) {
                nm_v2_batch_use_resource(batch, t->_res.token_id, t->_res.token_generation,
                                         t->_res.token_kind, t->_res.token_flags, isWr);
            }
            if (t->_plane1Res.token_id != 0) {
                nm_v2_batch_use_resource(batch, t->_plane1Res.token_id, t->_plane1Res.token_generation,
                                         t->_plane1Res.token_kind, t->_plane1Res.token_flags, isWr);
            }
        } else if ([a isKindOfClass:[NMV2Heap class]]) {
            NMV2Heap *h = (NMV2Heap *)a;
            if (h->_res.token_id != 0) {
                nm_v2_batch_use_resource(batch, h->_res.token_id, h->_res.token_generation,
                                         h->_res.token_kind, h->_res.token_flags, 0u);
            }
        }
    }
}

@implementation NMV2CommandBuffer
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalCommandBuffer"; }
- (id<MTLDevice>)device { return _device; }
- (id<MTLCommandQueue>)commandQueue { return _queue; }
- (MTLCommandBufferStatus)status {
    NMV2_LOCK(self) { return _status; }
}
- (NSError *)error {
    NMV2_LOCK(self) { return _error; }
}
- (BOOL)retainedReferences { return _retainedReferences; }
- (MTLCommandBufferErrorOption)errorOptions { return _errorOptions; }
- (void)configWithCommandBufferDescriptor:(MTLCommandBufferDescriptor *)descriptor {
    if (!descriptor) return;
    _retainedReferences = descriptor.retainedReferences;
    _errorOptions = descriptor.errorOptions;
}
- (id)logs { return _logs ? _logs : @[]; }
- (void)setLogs:(id)logs { _logs = logs; }
- (BOOL)isProfilingEnabled { return _profilingEnabled; }
- (void)setProfilingEnabled:(BOOL)enabled { _profilingEnabled = enabled; }
- (NSDictionary *)profilingResults { return @{}; }
- (id)deadlineProfile { return nil; }
- (BOOL)sharedIndirectionTable { return _sharedIndirectionTable; }
- (void)setSharedIndirectionTable:(BOOL)flag { _sharedIndirectionTable = flag; }
- (NSUInteger)protectionOptions { return (NSUInteger)_protectionOptions; }
- (void)setProtectionOptions:(NSUInteger)opts { _protectionOptions = (uint64_t)opts; }
- (id)privateData { return _privateData; }
- (void)setPrivateData:(id)data { _privateData = data; }
- (NSUInteger)privateDataOffset { return _privateDataOffset; }
- (void)setPrivateDataOffset:(NSUInteger)offset { _privateDataOffset = offset; }
- (id)privateLoggingBuffer { return _privateLoggingBuffer; }
- (void)setPrivateLoggingBuffer:(id)buf { _privateLoggingBuffer = buf; }
- (NSUInteger)getListIndex { return 0; }
- (CFTimeInterval)kernelStartTime { NMV2_LOCK(self) { return _kernelStartTime; } }
- (CFTimeInterval)kernelEndTime { NMV2_LOCK(self) { return _kernelEndTime; } }
- (CFTimeInterval)GPUStartTime { NMV2_LOCK(self) { return _gpuStartTime; } }
- (CFTimeInterval)GPUEndTime { NMV2_LOCK(self) { return _gpuEndTime; } }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)setResponsibleTaskIDs:(const uint32_t *)taskIDs count:(uint32_t)count {
    (void)taskIDs; (void)count;
}
- (void)addPurgedResource:(id<MTLResource>)resource { (void)resource; }
- (void)addPurgedHeap:(id<MTLHeap>)heap { (void)heap; }
- (void)encodeCacheHintTag:(NSUInteger)tag resourceGroups:(const id __nonnull [__nonnull])groups count:(NSUInteger)count {
    (void)tag; (void)groups; (void)count;
}
- (void)encodeCacheHintFinalize:(NSUInteger)tag resourceGroups:(const id __nonnull [__nonnull])groups count:(NSUInteger)count {
    (void)tag; (void)groups; (void)count;
}
- (void)setResourceGroups:(const id __nonnull [__nonnull])groups count:(NSUInteger)count {
    (void)groups; (void)count;
}
- (void)dropResourceGroups:(const id __nonnull [__nonnull])groups count:(NSUInteger)count {
    (void)groups; (void)count;
}
- (void)encodeDashboardTagForResourceGroup:(id)group { (void)group; }
- (void)encodeDashboardFinalizeForResourceGroup:(id)group dashboard:(NSUInteger)dashboard value:(NSUInteger)value forIndex:(NSUInteger)index {
    (void)group; (void)dashboard; (void)value; (void)index;
}
- (void)encodeDashboardFinalizeForResourceGroup:(id)group dashboard:(NSUInteger)dashboard values:(const NSUInteger *)values indices:(const NSUInteger *)indices count:(NSUInteger)count {
    (void)group; (void)dashboard; (void)values; (void)indices; (void)count;
}
- (void)encodeConditionalAbortEvent:(id<MTLEvent>)event { (void)event; }
// Upstream's R14-3 latch, unchanged: a buffer of a residency set may be written by the GPU, so a Managed NoCopy root's
// `_everGpuWritten` is set (under its didModify fast lock) and -didModifyRange: no longer takes the fast path.
static void nm_v2_residency_latch_buffer(NMV2Buffer *b) {
    if (!b || b->_res.token_id == 0 || !b->_noCopyRoot ||
        b->_noCopyRoot->_everGpuWritten.load(std::memory_order_acquire)) return;
    NMV2BackendBox *bb = b->_backendBox ? b->_backendBox : b->_noCopyRoot->_backendBox;
    if (bb) os_unfair_lock_lock(&bb->_didModifyFastLock);
    b->_noCopyRoot->_everGpuWritten.store(true, std::memory_order_release);
    if (bb) os_unfair_lock_unlock(&bb->_didModifyFastLock);
}
static void nm_v2_residency_latch_gpu_written(NSArray<id<MTLAllocation>> *allocs) {
    for (id<MTLAllocation> a in allocs) {
        if ([a isKindOfClass:[NMV2Buffer class]]) nm_v2_residency_latch_buffer((NMV2Buffer *)a);
    }
}
// iceland NMX (0040, Allenwdk_NativeMetal 7f6c569, MIT): residency-set leases are applied at commit, to the open
// batch and to every sealed segment, so segments split off after -useResidencySet: get them too, and declaring a set
// does not mark its buffers GPU-written in the open batch while it is encoded (a UBO read from such a buffer inside a
// render pass then failed as "written in THIS SAME batch"). `queueSets` are the queue's sets; the command buffer's own
// are taken here. With nm-seal-writes=0 the queue's sets are applied as before and -useResidencySet: applies at once.
// Only the batch leases wait for commit: the CPU-side latch of upstream's R14-3 (`_everGpuWritten` on a Managed NoCopy
// buffer of the set, so a later -didModifyRange: takes the full slow path) is still set when the set is declared
// (nm_v2_residency_latch_gpu_written; upstream test test_r14_batched_indexed_draws_did_modify_and_async_gl_flush).
- (void)_applyResidencySetsBeforeCommit:(NSArray<NMV2ResidencySet *> *)queueSets {
    if (!nm_v2_seal_writes_enabled()) {
        for (NMV2ResidencySet *rs in queueSets) [self _useResidencySetNow:rs];
        return;
    }
    NSMutableArray<NMV2ResidencySet *> *sets = nil;
    NMV2_LOCK(self) {
        if (_residencySets.count > 0) {
            sets = _residencySets;
            _residencySets = nil;
        }
    }
    for (NMV2ResidencySet *rs in queueSets) {
        if (!rs) continue;
        if (!sets) sets = [[NSMutableArray alloc] init];
        if ([sets indexOfObjectIdenticalTo:rs] == NSNotFound) [sets addObject:rs];
    }
    for (NMV2ResidencySet *rs in sets) {
        [self _useResidencySetNow:rs];
        nm_v2_seal_note(g_nmv2SealRsCommit);
    }
}
- (void)useResidencySet:(id<MTLResidencySet>)residencySet {
    if (!residencySet || ![residencySet isKindOfClass:[NMV2ResidencySet class]]) return;
    NMV2ResidencySet *rs = (NMV2ResidencySet *)residencySet;
    if (!nm_v2_seal_writes_enabled()) {
        [self _useResidencySetNow:rs];
        return;
    }
    nm_v2_residency_latch_gpu_written([rs _snapshotAllocations]);
    NMV2_LOCK(self) {
        if (!_residencySets) _residencySets = [[NSMutableArray alloc] init];
        if ([_residencySets indexOfObjectIdenticalTo:rs] == NSNotFound) [_residencySets addObject:rs];
    }
}
// The set's allocations as leases of the open batch and of every sealed segment (upstream's -useResidencySet: body).
- (void)_useResidencySetNow:(NMV2ResidencySet *)rs {
    if (!rs || ![rs isKindOfClass:[NMV2ResidencySet class]]) return;
    NSArray<id<MTLAllocation>> *allocs = [rs _snapshotAllocations];
    if (allocs.count == 0) return;
    if (_batch) nm_v2_apply_residency_allocs_to_batch(_batch, allocs);
    for (NMV2CmdSegment *seg in _segments) {
        if (seg && seg->_batch) nm_v2_apply_residency_allocs_to_batch(seg->_batch, allocs);
    }
    NMV2_LOCK(self) {
        if (!_residencySnapshots) _residencySnapshots = [[NSMutableArray alloc] init];
        [_residencySnapshots addObject:allocs];
        [_retainedObjects addObject:allocs];
    }
}
- (void)useResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (!residencySets) return;
    for (NSUInteger i = 0; i < count; ++i) [self useResidencySet:residencySets[i]];
}
- (NSMutableDictionary *)userDictionary {
    NMV2_LOCK(self) {
        if (!_userDictionary) {
            _userDictionary = [[NSMutableDictionary alloc] init];
        }
        return _userDictionary;
    }
}
- (void)enqueue {
    NMV2CommandQueue *q = _queue;
    if (q) {
        [q->_queueCond lock];
        NMV2_LOCK(self) {
            if (_status == MTLCommandBufferStatusNotEnqueued) {
                _status = MTLCommandBufferStatusEnqueued;
            }
        }
        if (!_enqueuedInQueue) {
            _enqueuedInQueue = YES;
            [q->_enqueuedOrder addObject:self];
        }
        [q->_queueCond unlock];
    } else {
        NMV2_LOCK(self) {
            if (_status == MTLCommandBufferStatusNotEnqueued) {
                _status = MTLCommandBufferStatusEnqueued;
            }
        }
    }
}
- (void)_markSubmitDoneWithQueue:(dispatch_queue_t)cbQ {
    [_waitCond lock];
    _resolvedCallbackQueuePtr = (__bridge const void *)cbQ;
    _submitDone = YES;
    _submitDoneAtomic.store(true, std::memory_order_release);
    if (_waitCondWaiters > 0u) [_waitCond broadcast];
    [_waitCond unlock];
}
- (void)_markCompletionStatePublished {
    [_waitCond lock];
    _completionStatePublished = YES;
    if (_waitCondWaiters > 0u) [_waitCond broadcast];
    [_waitCond unlock];
}
- (void)_markScheduledHandlersDoneWithQueue:(dispatch_queue_t)cbQ {
    [_waitCond lock];
    _resolvedCallbackQueuePtr = (__bridge const void *)cbQ;
    _submitDone = YES;
    _scheduledHandlersDone = YES;
    _submitDoneAtomic.store(true, std::memory_order_release);
    if (_waitCondWaiters > 0u) [_waitCond broadcast];
    [_waitCond unlock];
}
- (void)_markCompletedHandlersDone {
    [_waitCond lock];
    _completionStatePublished = YES;
    _completedHandlersDone = YES;
    _completedHandlersDoneAtomic.store(true, std::memory_order_release);
    if (_waitCondWaiters > 0u) [_waitCond broadcast];
    [_waitCond unlock];
}
// Handlers for the queue's own `_callbackQueue` run on its real-time callback executor when it has one;
// a client-set completionQueue is always used as is.
- (void)_dispatchHandlerBlock:(dispatch_block_t)runBlock onQueue:(dispatch_queue_t)cbQ {
    NMV2CommandQueue *q = _queue;
    if (q && q->_rtCallbackExecutor && cbQ == q->_callbackQueue) {
        q->_rtCallbackExecutor->enqueue(runBlock);
        return;
    }
    dispatch_async(cbQ, runBlock);
}
- (void)_runCompletedDrainerOnQueue:(dispatch_queue_t)cbQ {
    void (^runBlock)(void) = ^{
        NMV2ThreadPtrScope qScope(&tNMV2ActiveCallbackQueue, cbQ ? (__bridge const void *)cbQ : tNMV2ActiveCallbackQueue);
        NMV2ThreadPtrScope cbScope(&tNMV2ActiveCompletedCB, (__bridge const void *)self);
        for (;;) {
            std::vector<MTLCommandBufferHandler> batch;
            NMV2_LOCK(self) {
                if (!_completedHandlers.empty()) {
                    batch.swap(_completedHandlers);
                } else {
                    _compHandlersSealed = YES;
                    _compDrainerActive = NO;
                    break;
                }
            }
            for (const auto &h : batch) {
                h(self);
            }
        }
        [self _markCompletedHandlersDone];
    };
    if (cbQ) {
        [self _dispatchHandlerBlock:runBlock onQueue:cbQ];
    } else {
        runBlock();
    }
}
- (void)_startCompletedDeliveryOnQueue:(dispatch_queue_t)cbQ {
    BOOL emptyFastPath = NO;
    BOOL shouldLaunch = NO;
    NMV2_LOCK(self) {
        if (_completedHandlers.empty()) {
            _compHandlersSealed = YES;
            emptyFastPath = YES;
        } else if (!_compDrainerActive) {
            _compDrainerActive = YES;
            shouldLaunch = YES;
        }
    }
    if (emptyFastPath) {
        [self _markCompletedHandlersDone];
        return;
    }
    if (shouldLaunch) {
        [self _runCompletedDrainerOnQueue:cbQ];
    }
}
- (void)_runScheduledDrainerOnQueue:(dispatch_queue_t)cbQ {
    void (^runBlock)(void) = ^{
        NMV2ThreadPtrScope qScope(&tNMV2ActiveCallbackQueue, cbQ ? (__bridge const void *)cbQ : tNMV2ActiveCallbackQueue);
        NMV2ThreadPtrScope cbScope(&tNMV2ActiveScheduledCB, (__bridge const void *)self);
        BOOL triggerComp = NO;
        for (;;) {
            NSArray<MTLCommandBufferHandler> *batch = nil;
            NMV2_LOCK(self) {
                if (_scheduledHandlers.count > 0) {
                    batch = [_scheduledHandlers copy];
                    [_scheduledHandlers removeAllObjects];
                } else {
                    _schedHandlersSealed = YES;
                    _schedDrainerActive = NO;
                    _schedDispatchInFlight = NO;
                    if (_completePendingAfterSched) {
                        _completePendingAfterSched = NO;
                        triggerComp = YES;
                    }
                    break;
                }
            }
            for (MTLCommandBufferHandler h in batch) {
                h(self);
            }
        }
        [self _markScheduledHandlersDoneWithQueue:cbQ];
        if (triggerComp) {
            [self _startCompletedDeliveryOnQueue:cbQ];
        }
    };
    if (cbQ) {
        [self _dispatchHandlerBlock:runBlock onQueue:cbQ];
    } else {
        runBlock();
    }
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {
    if (!block) return;
    MTLCommandBufferHandler copied = [block copy];
    BOOL launchDrainer = NO;
    dispatch_queue_t cbQ = nil;
    NMV2_LOCK(self) {
        if (!_scheduledHandlers) _scheduledHandlers = [[NSMutableArray alloc] init];
        [_scheduledHandlers addObject:copied];
        if (_schedHandlersSealed && !_schedDrainerActive) {
            // Post-seal late handler: keep strict per-CB FIFO even on concurrent custom `compQ`
            // by routing through the single active drainer loop on `_resolvedCallbackQueue`!
            _schedDrainerActive = YES;
            launchDrainer = YES;
            cbQ = _resolvedCallbackQueue;
        }
    }
    if (launchDrainer) {
        [self _runScheduledDrainerOnQueue:cbQ];
    }
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
    if (!block) return;
    MTLCommandBufferHandler copied = [block copy];
    BOOL launchDrainer = NO;
    dispatch_queue_t cbQ = nil;
    NMV2_LOCK(self) {
        if (_completedHandlers.capacity() == 0) {
            _completedHandlers.reserve(16);
        }
        _completedHandlers.push_back(std::move(copied));
        if (_compHandlersSealed && !_compDrainerActive) {
            _compDrainerActive = YES;
            launchDrainer = YES;
            cbQ = _resolvedCallbackQueue;
        }
    }
    if (launchDrainer) {
        [self _runCompletedDrainerOnQueue:cbQ];
    }
}
- (void)__waitUntilScheduledAsync:(MTLCommandBufferHandler)handler {
    [self addScheduledHandler:handler];
}
- (void)__waitUntilCompletedAsync:(MTLCommandBufferHandler)handler {
    [self addCompletedHandler:handler];
}
- (void)_enqueuePresentDrawable:(id<MTLDrawable>)drawable mode:(uint32_t)mode param:(double)param {
    if (!drawable) return;
    NMV2_LOCK(self) {
        if (_status >= MTLCommandBufferStatusCommitted) return;
    }
    NMV2Texture *nmTex = nil;
    if ([drawable respondsToSelector:@selector(texture)]) {
        id<MTLTexture> dtex = ((id<MTLTexture> (*)(id, SEL))objc_msgSend)(drawable, @selector(texture));
        if ([dtex isKindOfClass:[NMV2Texture class]]) {
            nmTex = (NMV2Texture *)dtex;
        }
    }
    if (nm_v2_diag_trace_enabled()) {
        uint32_t tIos = 0u, tW = 0u, tH = 0u, tBpr = 0u, tFmt = 0u, tLay = 0u;
        uint64_t tTok = 0ULL;
        uint32_t tGen = 0u;
        BOOL tShadow = NO;
        if (nmTex) {
            if (nmTex->_iosurface) tIos = IOSurfaceGetID(nmTex->_iosurface);
            tW = nmTex->_cachedWidth;
            tH = nmTex->_cachedHeight;
            if (tW == 0u && nmTex->_desc) tW = (uint32_t)nmTex->_desc.width;
            if (tH == 0u && nmTex->_desc) tH = (uint32_t)nmTex->_desc.height;
            tBpr = (uint32_t)nmTex->_bytesPerRow;
            tFmt = nmTex->_nmPixelFormat;
            tLay = nmTex->_layout;
            tTok = nmTex->_res.token_id;
            tGen = nmTex->_res.token_generation;
            tShadow = (nmTex->_iosurfaceShadowRoot || nmTex->_plane1ShadowRoot) ? YES : NO;
        }
        nm_v2_tracef("TRC present-enq cmd=%p mode=%u param=%.3f tex=%d ios=%u %ux%u bpr=%u fmt=%u lay=%u tok=%llu/%u shadow=%d drawable=%s",
                     (__bridge void *)self, mode, param, nmTex ? 1 : 0, tIos, tW, tH, tBpr, tFmt, tLay,
                     (unsigned long long)tTok, tGen, tShadow ? 1 : 0,
                     nmTex ? "NM" : object_getClassName(drawable));
    }
    if (nmTex && _batch && nmTex->_res.token_id != 0) {
        // #510 P0 #1: Record presented drawable as a shadow/direct read BEFORE emitting present
        // barriers so shadowed drawables retire & publish synchronously before display handoff
        // without ever blocking the serial `_completionQueue`.
        std::vector<NMV2CmdPhysAccess> presentAcc;
        nm_v2_append_texture_accesses(presentAcc, nmTex, NO);
        if (!presentAcc.empty() &&
            ![self _recordCommandAccesses:presentAcc allowSplit:!_inRenderPass outDidSplit:nullptr]) {
            return;
        }
        // Phase 3 Layer 4: emit A740 CCU clean + CACHE_FLUSH7 + WAIT_MEM_WRITES + WFI
        // and reject direct UBWC compressed scanout (Contract 7) before display handoff.
        const int32_t rc = nm_v2_batch_present_drawable(
            _batch,
            nmTex->_res.token_id,
            nmTex->_res.token_generation,
            nmTex->_res.token_kind,
            nmTex->_res.token_flags);
        if (rc != NM_V2_OK) {
            nm_v2_tracef("TRC present-rej cmd=%p rc=%d ios=%u", (__bridge void *)self, rc,
                         nmTex->_iosurface ? IOSurfaceGetID(nmTex->_iosurface) : 0u);
            NMV2_LOCK(self) {
                if (!_error) {
                    _error = nm_make_error(rc, @"presentDrawable rejected by scanout contract (e.g. UBWC or invalid target)");
                }
            }
            return;
        }
        [_retainedObjects addObject:nmTex];
        _hasGpuCommands = YES;
    }
    NMV2PendingPresent *pending = [[NMV2PendingPresent alloc] init];
    pending->_drawable = drawable;
    pending->_texture = nmTex;
    pending->_mode = mode;
    pending->_param = param;
    NMV2_LOCK(self) {
        if (!_presentedDrawables) _presentedDrawables = [[NSMutableArray alloc] init];
        [_presentedDrawables addObject:pending];
        [_retainedObjects addObject:drawable];
    }
}
- (void)presentDrawable:(id<MTLDrawable>)drawable {
    [self _enqueuePresentDrawable:drawable mode:kNMV2PresentNow param:0.0];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime {
    [self _enqueuePresentDrawable:drawable mode:kNMV2PresentAtTime param:(double)presentationTime];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
    [self _enqueuePresentDrawable:drawable mode:kNMV2PresentAfterMinDuration param:(double)duration];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable options:(NSDictionary *)options {
    (void)options;
    [self presentDrawable:drawable];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (![event isKindOfClass:[NMV2Event class]] || !_batch) return;
    BOOL hasPendingShadowWrite = NO;
    NMV2_LOCK(self) {
        if (_status >= MTLCommandBufferStatusCommitted) return;
        for (NMV2ShadowSyncEntry *e in _curBatchShadowSyncs) {
            if (e && (e->_accessFlags & kNMV2ShadowAccessShadowWrite) != 0u) {
                hasPendingShadowWrite = YES;
                break;
            }
        }
    }
    NMV2Event *ev = (NMV2Event *)event;
    if (hasPendingShadowWrite) {
        // #510 P0 #4: When the current batch has pending shadow writes, seal it BEFORE signaling
        // WITHOUT emitting a premature GPU CP_MEM_WRITE! The segment retires, writes back to the
        // real IOSurface, and releases shadow reservations strictly BEFORE firing `ev = value`
        // (and BEFORE any subsequent writes in this CB execute).
        NMV2PendingEventOp *op = [[NMV2PendingEventOp alloc] init];
        op->_event = ev;
        op->_value = value;
        NMV2_LOCK(self) {
            if (!_pendingEventSignals) _pendingEventSignals = [[NSMutableArray alloc] init];
        [_pendingEventSignals addObject:op];
            [_retainedObjects addObject:ev];
        }
        (void)[self _sealCurrentBatchSegment];
        return;
    }
    const int32_t rc = nm_v2_batch_signal_event(
        _batch, ev->_eventRes.token_id, ev->_eventRes.token_generation,
        ev->_eventRes.token_kind, ev->_eventRes.token_flags, 0ULL, value);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(self) {
            if (!_error) _error = nm_make_error(rc, @"encodeSignalEvent failed");
        }
        return;
    }
    NMV2PendingEventOp *op = [[NMV2PendingEventOp alloc] init];
    op->_event = ev;
    op->_value = value;
    NMV2_LOCK(self) {
        if (!_pendingEventSignals) _pendingEventSignals = [[NSMutableArray alloc] init];
        [_pendingEventSignals addObject:op];
        [_retainedObjects addObject:ev];
    }
    _hasGpuCommands = YES;
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value agentMask:(uint64_t)agentMask {
    (void)agentMask;
    [self encodeSignalEvent:event value:value];
}
- (void)encodeSignalEventScheduled:(id<MTLEvent>)event value:(uint64_t)value {
    [self encodeSignalEvent:event value:value];
}
- (BOOL)_sealCurrentBatchSegment {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (!st || !st->_dev || !_batch) return NO;
    NmV2CommandBatch *fresh = nullptr;
    if (nm_v2_batch_create(st->_dev, &fresh) != NM_V2_OK || !fresh) {
        NMV2_LOCK(self) {
            if (!_error) _error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to create split command batch");
        }
        return NO;
    }
    NMV2CmdSegment *seg = [[NMV2CmdSegment alloc] init];
    seg->_kind = kNMV2SegGpuBatch;
    NMV2_LOCK(self) {
        seg->_batch = _batch;
        if (_pendingEventSignals.count > 0) {
            seg->_signals = [_pendingEventSignals mutableCopy];
            [_pendingEventSignals removeAllObjects];
        }
        if (_curBatchShadowSyncs.count > 0) {
            seg->_shadowSyncs = _curBatchShadowSyncs;
            _curBatchShadowSyncs = nil;
        }
        if (!_curBatchDirectAccesses.empty()) {
            seg->_directAccesses.swap(_curBatchDirectAccesses);
            _curBatchDirectAccesses.clear();
            _lastDirectAccIdx[0] = SIZE_MAX;
            _lastDirectAccIdx[1] = SIZE_MAX;
            _lastDirectAccIdx[2] = SIZE_MAX;
            _lastDirectAccIdx[3] = SIZE_MAX;
        }
        if (_curBatchDeferredUboCopies.count > 0) {
            seg->_deferredUboCopies = _curBatchDeferredUboCopies;
            _curBatchDeferredUboCopies = nil;
        }
        if (!_segments) _segments = [[NSMutableArray alloc] init];
        [_segments addObject:seg];
        _batch = fresh;
        // A later GPU batch segment writing new slices into the same arena chunk must
        // re-mark the chunk CPU-dirty before the later segment commits.
        _dataArenaMarkedForBatch = NO;
        _descArenaMarkedForBatch = NO;
    }
    _hasGpuCommands = NO;
    _curBatchHasGpuBufferWrite = NO;
    return YES;
}
- (NMV2TransientBO *)_ensureOqScratchBo {
    if (_oqScratchBo && _oqScratchBo->_res.token_id != 0 && _oqScratchBo->_res.gpu_va != 0ULL) {
        return _oqScratchBo;
    }
    NMV2TransientBO *bo = _queue
        ? [_queue _takeQueueOqScratchBo]
        : nm_v2_alloc_pooled_staging_bo(_device, nullptr, 0, 64u * 1024u, NO);
    if (!bo || bo->_res.token_id == 0 || bo->_res.gpu_va == 0ULL || (bo->_res.gpu_va & 31ULL) != 0ULL) {
        return nil;
    }
    nm_v2_cb_retain_fast(self, bo);
    _oqScratchBo = bo;
    return bo;
}
// #510 P1 #2/#3/#4/#5/#12: Atomic 3-phase command access recorder.
// Phase 0: Reject faulted shadow roots or quarantined physical ranges.
// Phase 1: Reject intra-command overlapping (shadow, direct) conflicts when either side writes.
// Phase 2: Check ALL accesses against the active unsealed batch ONCE to decide whether to split.
// Phase 3: Commit ALL accesses atomically into the single active batch so no command can ever
// have half its resources sealed into a prior segment and half left in the new batch.
- (BOOL)_recordCommandAccesses:(const std::vector<NMV2CmdPhysAccess> &)accesses
                    allowSplit:(BOOL)allowSplit
                   outDidSplit:(BOOL *)outDidSplit {
    if (outDidSplit) *outDidSplit = NO;
    if (accesses.empty()) return YES;

    NMV2DeviceState *st = _deviceState ? _deviceState : nm_v2_state(_device);
    BOOL anyShadow = NO;
    BOOL anySyncDirect = NO;
    for (const NMV2CmdPhysAccess &a : accesses) {
        if (a.shadowRoot != nil) anyShadow = YES;
        if (a.syncDirectWrite) anySyncDirect = YES;
    }
    if (__builtin_expect(anySyncDirect, 0)) {
        const NmWsCapDecision capDec = nm_v2_ws_capture_decide_now();
        NMV2_LOCK(self) {
            if (capDec == NM_WS_CAP_SKIP) {
                _hasSkippedCaptureWrite = YES;
            } else {
                _hasDirectCaptureWrite = YES;   // S18 F160
            }
        }
    }
    // R13/R14-2 fast-path: when no access is a shadow root and the active batch has no shadow syncs,
    // Phases 0, 1, and 2 are guaranteed conflict-free -> single lock directly into Phase 3 with O(1)
    // 2-slot recent-hit cache and same-BO read range coalescing (eliminates O(N^2) Sodium IB scan!).
    if (!anyShadow) {
        BOOL fastDone = NO;
        NMV2_LOCK(self) {
            if (_curBatchShadowSyncs.count == 0) {
                if (_curBatchDirectAccesses.empty()) {
                    _curBatchDirectAccesses.reserve(64);
                    _lastDirectAccIdx[0] = SIZE_MAX;
                    _lastDirectAccIdx[1] = SIZE_MAX;
                    _lastDirectAccIdx[2] = SIZE_MAX;
                    _lastDirectAccIdx[3] = SIZE_MAX;
                }
                auto tryMergeAt = [&](size_t idx, const NMV2CmdPhysAccess &a) -> BOOL {
                    if (idx >= _curBatchDirectAccesses.size()) return NO;
                    NMV2DirectAccessRecord &d = _curBatchDirectAccesses[idx];
                    if (d.token.token_id != a.directToken.token_id ||
                        d.token.token_generation != a.directToken.token_generation ||
                        d.range.iosurfaceId != a.range.iosurfaceId ||
                        d.range.fallbackSurfPtr != a.range.fallbackSurfPtr) {
                        return NO;
                    }
                    if (d.range.cpuBaseAddr == a.range.cpuBaseAddr &&
                        d.range.relOffset == a.range.relOffset &&
                        d.range.byteExtent == a.range.byteExtent) {
                        if (a.isWrite) d.isWrite = YES;
                        return YES;
                    }
                    // Coalesce read-only subranges on the same physical buffer BO into their
                    // conservative bounding union [minStart, maxEnd) (keeps 1 entry per IB BO!).
                    if (!d.isWrite && !a.isWrite &&
                        d.range.iosurfaceId == 0u && d.range.fallbackSurfPtr == 0ULL &&
                        d.range.vmObjectId == a.range.vmObjectId &&
                        d.range.cpuBaseAddr != 0ULL && a.range.cpuBaseAddr != 0ULL &&
                        d.range.cpuBaseAddr >= d.range.relOffset &&
                        a.range.cpuBaseAddr >= a.range.relOffset &&
                        d.range.relOffset <= UINT64_MAX - d.range.byteExtent &&
                        a.range.relOffset <= UINT64_MAX - a.range.byteExtent) {
                        const uint64_t dBase = d.range.cpuBaseAddr - d.range.relOffset;
                        const uint64_t aBase = a.range.cpuBaseAddr - a.range.relOffset;
                        if (dBase == aBase) {
                            const uint64_t dStart = d.range.relOffset;
                            const uint64_t dEnd = dStart + d.range.byteExtent;
                            const uint64_t aStart = a.range.relOffset;
                            const uint64_t aEnd = aStart + a.range.byteExtent;
                            const uint64_t minStart = (aStart < dStart) ? aStart : dStart;
                            const uint64_t maxEnd = (aEnd > dEnd) ? aEnd : dEnd;
                            const uint64_t newExt = maxEnd - minStart;
                            if (minStart < dStart) {
                                const uint64_t delta = dStart - minStart;
                                if (d.range.cpuBaseAddr >= delta) d.range.cpuBaseAddr -= delta;
                                if (d.range.vmObjectId != 0ULL && d.range.vmObjectOffset >= delta) {
                                    d.range.vmObjectOffset -= delta;
                                }
                                d.range.relOffset = minStart;
                            }
                            d.range.byteExtent = newExt;
                            return YES;
                        }
                    }
                    return NO;
                };
                for (const NMV2CmdPhysAccess &a : accesses) {
                    if (a.range.byteExtent == 0ULL) continue;
                    size_t hitIdx = SIZE_MAX;
                    size_t hitSlot = 4;
                    for (size_t s = 0; s < 4; ++s) {
                        if (tryMergeAt(_lastDirectAccIdx[s], a)) {
                            hitIdx = _lastDirectAccIdx[s];
                            hitSlot = s;
                            break;
                        }
                    }
                    if (hitIdx == SIZE_MAX) {
                        const size_t n = _curBatchDirectAccesses.size();
                        for (size_t i = 0; i < n; ++i) {
                            if (i == _lastDirectAccIdx[0] || i == _lastDirectAccIdx[1] ||
                                i == _lastDirectAccIdx[2] || i == _lastDirectAccIdx[3]) continue;
                            if (tryMergeAt(i, a)) {
                                hitIdx = i;
                                break;
                            }
                        }
                    }
                    if (hitIdx == SIZE_MAX) {
                        hitIdx = _curBatchDirectAccesses.size();
                        _curBatchDirectAccesses.push_back(NMV2DirectAccessRecord{a.range, a.directToken, a.isWrite});
                    }
                    if (hitSlot != 0) {
                        const size_t shiftEnd = (hitSlot < 4) ? hitSlot : 3;
                        for (size_t s = shiftEnd; s > 0; --s) {
                            _lastDirectAccIdx[s] = _lastDirectAccIdx[s - 1];
                        }
                        _lastDirectAccIdx[0] = hitIdx;
                    }
                }
                fastDone = YES;
            }
        }
        if (fastDone) return YES;
    }
    // Phase 0: Fault check on any explicit shadow root.
    if (st && st->_shadowCond) {
        if (anyShadow) {
            BOOL faulted = NO;
            [st->_shadowCond lock];
            for (const NMV2CmdPhysAccess &a : accesses) {
                if (!a.shadowRoot) continue;
                if (a.shadowRoot->_faulted ||
                    a.shadowRoot->_state != NMV2IoSurfaceShadowRootStateActive ||
                    [st _hasFaultedDirectRangeOverlappingLocked:a.shadowRoot->_physRange]) {
                    faulted = YES;
                    break;
                }
            }
            [st->_shadowCond unlock];
            if (faulted) {
                NMV2_LOCK(self) {
                    if (!_error) _error = nm_make_error(NM_V2_ERR_FAULT, @"shadow IOSurface BO was previously faulted");
                }
                return NO;
            }
        }
    }

    // Phase 1: Intra-command conflict check across ALL pairs (textures AND buffers, both planes).
    for (size_t i = 0; i < accesses.size(); ++i) {
        const NMV2CmdPhysAccess &ai = accesses[i];
        if (ai.range.byteExtent == 0ULL) continue;
        for (size_t j = i + 1; j < accesses.size(); ++j) {
            const NMV2CmdPhysAccess &aj = accesses[j];
            if (aj.range.byteExtent == 0ULL) continue;
            if ((ai.shadowRoot != nil) == (aj.shadowRoot != nil)) continue;
            if ((ai.isWrite || aj.isWrite) && nm_v2_phys_ranges_may_overlap(ai.range, aj.range)) {
                NMV2_LOCK(self) {
                    if (!_error) {
                        _error = nm_make_error(
                            NM_V2_ERR_UNSUPPORTED,
                            @"simultaneous shadowed IOSurface texture and overlapping direct IOSurface/buffer write in same GPU command");
                    }
                }
                return NO;
            }
        }
    }

    // Phase 2: Single atomic check against the active unsealed batch (`_curBatchShadowSyncs` AND
    // `_curBatchDirectAccesses`, covering direct writes encoded BEFORE a shadow root existed!).
    BOOL hasBatchConflict = NO;
    NMV2_LOCK(self) {
        for (const NMV2CmdPhysAccess &a : accesses) {
            if (a.range.byteExtent == 0ULL) continue;
            if (a.shadowRoot != nil) {
                for (const NMV2DirectAccessRecord &d : _curBatchDirectAccesses) {
                    if ((d.isWrite || a.isWrite) && nm_v2_phys_ranges_may_overlap(a.range, d.range)) {
                        hasBatchConflict = YES;
                        break;
                    }
                }
            } else {
                for (NMV2ShadowSyncEntry *e in _curBatchShadowSyncs) {
                    if (!e || !e->_root) continue;
                    const BOOL eShadowWrite = (e->_accessFlags & kNMV2ShadowAccessShadowWrite) != 0u;
                    const BOOL eShadowRead = (e->_accessFlags & kNMV2ShadowAccessShadowRead) != 0u;
                    if ((eShadowWrite || (a.isWrite && eShadowRead)) &&
                        nm_v2_phys_ranges_may_overlap(a.range, e->_root->_physRange)) {
                        hasBatchConflict = YES;
                        break;
                    }
                }
            }
            if (hasBatchConflict) break;
        }
    }
    if (hasBatchConflict) {
        if (!allowSplit || _inRenderPass) {
            NMV2_LOCK(self) {
                if (!_error) {
                    _error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        @"conflicting shadowed IOSurface texture and direct IOSurface/buffer access in same pass/command");
                }
            }
            return NO;
        }
        if (![self _sealCurrentBatchSegment]) return NO;
        if (outDidSplit) *outDidSplit = YES;
    }

    // Phase 3: Commit ALL accesses atomically into the single active batch.
    NMV2_LOCK(self) {
        for (const NMV2CmdPhysAccess &a : accesses) {
            if (a.range.byteExtent == 0ULL) continue;
            if (a.shadowRoot != nil) {
                const uint32_t newFlag = a.isWrite ? kNMV2ShadowAccessShadowWrite : kNMV2ShadowAccessShadowRead;
                NMV2ShadowSyncEntry *found = nil;
                for (NMV2ShadowSyncEntry *e in _curBatchShadowSyncs) {
                    if (e && e->_root == a.shadowRoot) {
                        found = e;
                        break;
                    }
                }
                if (!found) {
                    found = [[NMV2ShadowSyncEntry alloc] init];
                    found->_root = a.shadowRoot;
                    found->_accessFlags = newFlag;
                    if (!_curBatchShadowSyncs) _curBatchShadowSyncs = [[NSMutableArray alloc] init];
                    [_curBatchShadowSyncs addObject:found];
                } else {
                    found->_accessFlags |= newFlag;
                }
                [_retainedObjects addObject:a.shadowRoot];
            } else {
                BOOL merged = NO;
                for (NMV2DirectAccessRecord &d : _curBatchDirectAccesses) {
                    if (d.token.token_id == a.directToken.token_id &&
                        d.token.token_generation == a.directToken.token_generation &&
                        d.range.iosurfaceId == a.range.iosurfaceId &&
                        d.range.fallbackSurfPtr == a.range.fallbackSurfPtr &&
                        d.range.cpuBaseAddr == a.range.cpuBaseAddr &&
                        d.range.relOffset == a.range.relOffset &&
                        d.range.byteExtent == a.range.byteExtent) {
                        if (a.isWrite) d.isWrite = YES;
                        merged = YES;
                        break;
                    }
                }
                if (!merged) {
                    _curBatchDirectAccesses.push_back(NMV2DirectAccessRecord{a.range, a.directToken, a.isWrite});
                }
            }
        }
    }
    return YES;
}
- (void)_registerCommittedShadowWritesIfNeeded {
    NMV2DeviceState *st = _deviceState ? _deviceState : nm_v2_state(_device);
    if (!st || !st->_shadowCond || !_waitCond) return;
    // #510 F7: 3-state registration (`0=NotStarted, 1=Registering, 2=Registered`) under `_waitCond`
    // ensures concurrent implicit commits (e.g. `waitUntilScheduled`) wait until `_committedShadowWriteRoots`
    // and `_committedDirectWriteId` are fully stored before enqueueing/retiring the CB!
    [_waitCond lock];
    while (_commitRegState == 1u) {
        _waitCondWaiters += 1u;
        [_waitCond wait];
        _waitCondWaiters -= 1u;
    }
    if (_commitRegState == 2u) {
        [_waitCond unlock];
        return;
    }
    _commitRegState = 1u;
    [_waitCond unlock];

    NSMutableArray<NMV2IoSurfaceShadowRoot *> *explicitWrites = nil;
    std::vector<NMV2PhysRange> writeRanges;
    NMV2_LOCK(self) {
        auto collectEntries = [&](NSArray<NMV2ShadowSyncEntry *> *list) {
            for (NMV2ShadowSyncEntry *e in list) {
                if (e && e->_root && (e->_accessFlags & kNMV2ShadowAccessShadowWrite) != 0u) {
                    if (!explicitWrites) explicitWrites = [[NSMutableArray alloc] init];
                    if ([explicitWrites indexOfObjectIdenticalTo:e->_root] == NSNotFound) {
                        [explicitWrites addObject:e->_root];
                    }
                }
            }
        };
        collectEntries(_curBatchShadowSyncs);
        for (const NMV2DirectAccessRecord &d : _curBatchDirectAccesses) {
            if (d.isWrite && d.range.byteExtent > 0ULL) writeRanges.push_back(d.range);
        }
        for (NMV2CmdSegment *seg in _segments) {
            if (!seg) continue;
            collectEntries(seg->_shadowSyncs);
            if (seg->_kind == kNMV2SegGpuBatch) {
                for (const NMV2DirectAccessRecord &d : seg->_directAccesses) {
                    if (d.isWrite && d.range.byteExtent > 0ULL) writeRanges.push_back(d.range);
                }
            } else if (seg->_kind == kNMV2SegCpuBlit && seg->_cpuWritePhysRange.byteExtent > 0ULL) {
                writeRanges.push_back(seg->_cpuWritePhysRange);
            }
        }
    }
    if (explicitWrites.count > 0 || !writeRanges.empty()) {
        uint64_t cwId = 0ULL;
        NSArray<NMV2IoSurfaceShadowRoot *> *registered =
            [st _registerCommittedShadowWritesForExplicitRoots:explicitWrites
                                                   writeRanges:writeRanges
                                     outCommittedDirectWriteId:&cwId];
        if (registered.count > 0 || cwId != 0ULL) {
            NMV2_LOCK(self) {
                _committedShadowWriteRoots = registered;
                _committedDirectWriteId = cwId;
            }
        }
    }
    [_waitCond lock];
    _commitRegState = 2u;
    if (_waitCondWaiters > 0u) [_waitCond broadcast];
    [_waitCond unlock];
}
- (BOOL)_hasAnyDirectShadowOverlapForDeviceState:(NMV2DeviceState *)st {
    if (!st || st->_liveShadowRootCount.load(std::memory_order_acquire) == 0u) return NO;
    std::vector<NMV2DirectAccessRecord> allDirect;
    NMV2_LOCK(self) {
        allDirect.insert(allDirect.end(), _curBatchDirectAccesses.begin(), _curBatchDirectAccesses.end());
        for (NMV2CmdSegment *seg in _segments) {
            if (!seg) continue;
            if (seg->_kind == kNMV2SegGpuBatch && !seg->_directAccesses.empty()) {
                allDirect.insert(allDirect.end(), seg->_directAccesses.begin(), seg->_directAccesses.end());
            } else if (seg->_kind == kNMV2SegCpuBlit) {
                if (seg->_cpuReadPhysRange.byteExtent > 0ULL) {
                    allDirect.push_back(NMV2DirectAccessRecord{seg->_cpuReadPhysRange, NmV2ResourceInfo{}, NO});
                }
                if (seg->_cpuWritePhysRange.byteExtent > 0ULL) {
                    allDirect.push_back(NMV2DirectAccessRecord{seg->_cpuWritePhysRange, NmV2ResourceInfo{}, YES});
                }
            }
        }
    }
    if (allDirect.empty()) return NO;
    return [st _hasLiveShadowRootOverlappingAnyDirectAccess:allDirect];
}
- (BOOL)_executeDeferredUboCopies:(NSArray<NMV2DeferredUboCopy *> *)copies
                      deviceState:(NMV2DeviceState *)st
                selfDirectLeaseId:(uint64_t)selfDirectLeaseId
                         outError:(NSError **)outErr {
    if (copies.count == 0) return YES;
    if (!st || !st->_dev) {
        if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable during deferred UBO staging");
        return NO;
    }
    for (NMV2DeferredUboCopy *dc in copies) {
        if (!dc || !dc->_srcBuf || !dc->_dstBo || !dc->_srcBuf->_res.cpu_ptr || !dc->_dstBo->_res.cpu_ptr) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred UBO staging buffer unavailable");
            return NO;
        }
        if (dc->_dstOff > dc->_dstBo->_res.size_bytes ||
            (uint64_t)dc->_copyBytes > dc->_dstBo->_res.size_bytes - dc->_dstOff) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_INVALID_ARG, @"deferred UBO staging slice out of bounds");
            return NO;
        }
        NMV2Buffer *buf = dc->_srcBuf;
        if (dc->_srcOff > buf->_length || dc->_copyBytes > (size_t)(buf->_length - dc->_srcOff)) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_INVALID_ARG, @"deferred UBO staging range out of bounds");
            return NO;
        }
        NMV2PhysRange subPr{};
        const BOOL hasSubPr = (buf->_physRange.byteExtent > 0ULL) &&
                              nm_v2_buffer_sub_phys_range(buf, dc->_srcOff, (uint64_t)dc->_copyBytes, &subPr);
        NMV2DirectRootCpuScope uboScope{};
        if (hasSubPr) {
            // #510 F2 / F9: Hold whole-root CPU cache scope across BOTH `prepare_cpu_read` of
            // `buf->_res` + all overlapping direct/host aliases AND the CPU copy into `dc->_dstBo`!
            std::vector<NmV2ResourceInfo> tokVec;
            if (buf->_res.token_id != 0) tokVec.push_back(buf->_res);
            const int32_t aliasRc = [st _beginDirectCpuCacheScopeForRanges:{subPr}
                                                               extraTokens:tokVec
                                                               skipLeaseId:selfDirectLeaseId
                                                                isCpuWrite:NO
                                                          doPrepareCpuRead:YES
                                                                  outScope:&uboScope
                                                               outHasAlias:nullptr];
            if (aliasRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(aliasRc, @"prepare_cpu_read failed on deferred UBO direct alias");
                return NO;
            }
        } else if (buf->_res.token_id != 0) {
            if (nm_v2_resource_is_gpu_dirty(st->_dev, buf->_res.token_id, buf->_res.token_generation,
                                            buf->_res.token_kind, buf->_res.token_flags) != 0) {
                const int32_t idleRc = nm_v2_device_wait_idle(st->_dev, nm_v2_fence_wait_timeout_ns());
                if (idleRc != NM_V2_OK) {
                    if (outErr) *outErr = nm_make_error(idleRc, @"device wait idle failed before deferred UBO copy");
                    return NO;
                }
                const int32_t prepRc = nm_v2_resource_prepare_cpu_read(
                    st->_dev, buf->_res.token_id, buf->_res.token_generation,
                    buf->_res.token_kind, buf->_res.token_flags);
                if (prepRc != NM_V2_OK) {
                    if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed before deferred UBO copy");
                    return NO;
                }
            }
        }
        if (buf->_iosurface && IOSurfaceLock(buf->_iosurface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
            if (hasSubPr) [st _endDirectCpuCacheScope:uboScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock(RO) failed during deferred UBO copy");
            return NO;
        }
        memcpy((uint8_t *)dc->_dstBo->_res.cpu_ptr + dc->_dstOff,
               (const uint8_t *)buf->_res.cpu_ptr + dc->_srcOff, dc->_copyBytes);
        if (buf->_iosurface) IOSurfaceUnlock(buf->_iosurface, kIOSurfaceLockReadOnly, nullptr);
        if (hasSubPr) {
            [st _endDirectCpuCacheScope:uboScope writeRanges:{} writeExtraTokens:{}];
        }
        const int32_t mrc = nm_v2_resource_mark_cpu_written(
            st->_dev, dc->_dstBo->_res.token_id, dc->_dstBo->_res.token_generation,
            dc->_dstBo->_res.token_kind, dc->_dstBo->_res.token_flags);
        if (mrc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(mrc, @"mark_cpu_written failed after deferred UBO copy");
            return NO;
        }
    }
    return YES;
}

NMV2_PRIVATE BOOL nm_v2_cb_data_arena_slice_slow(
    __unsafe_unretained NMV2CommandBuffer *cb,
    const void *initBytes,
    size_t byteLen,
    size_t sliceBytes,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset) {
    const size_t maxChunkBytes = (size_t)nm_v2_data_arena_chunk_bytes();
    if (sliceBytes > maxChunkBytes) {
        NMV2TransientBO *standalone = nm_v2_alloc_transient_bo(
            cb->_device, NM_RES_BUFFER, initBytes, byteLen, sliceBytes);
        if (!standalone) return NO;
        NMV2_LOCK(cb) {
            [cb->_retainedObjects addObject:standalone];
        }
        if (outChunk) *outChunk = standalone;
        return YES;
    }
    NMV2DeviceState *st = cb->_deviceState ? cb->_deviceState : nm_v2_state(cb->_device);
    if (!st || !st->_dev) return NO;
    size_t reqBytes = sliceBytes;
    if (sliceBytes <= 4096u) {
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        const uint32_t refills = cb->_cbDataLocalRefills;
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        const size_t targetBlock = (refills == 0u) ? 4096u : 16384u;
        if (targetBlock <= maxChunkBytes && targetBlock > reqBytes) {
            reqBytes = targetBlock;
        }
    }
    uint64_t off = 0ULL;
    NMV2TransientBO *chunk = [st _allocSharedArenaSliceForDevice:cb->_device
                                                          isDesc:NO
                                                      sliceBytes:reqBytes
                                                       outOffset:&off];
    if (!chunk || !chunk->_res.cpu_ptr) return NO;
    NMV2_LOCK(cb) {
        if (cb->_dataArenaChunk != chunk) {
            cb->_dataArenaChunk = chunk;
            [cb->_retainedObjects addObject:chunk];
            cb->_sharedArenaDirtyBos.push_back(chunk->_res);
            nm_v2_resource_mark_cpu_written(st->_dev, chunk->_res.token_id,
                                            chunk->_res.token_generation,
                                            chunk->_res.token_kind,
                                            chunk->_res.token_flags);
        }
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        cb->_dataArenaOffset += (uint64_t)sliceBytes;
        if (reqBytes > sliceBytes && !cb->_committedFlag && !cb->_finished) {
            cb->_cbDataLocalChunk = chunk;
            cb->_cbDataLocalCur = off + (uint64_t)sliceBytes;
            cb->_cbDataLocalEnd = off + (uint64_t)reqBytes;
            cb->_cbDataLocalRefills += 1u;
        }
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
    }
    uint8_t *dst = (uint8_t *)chunk->_res.cpu_ptr + off;
    if (initBytes && byteLen > 0) {
        const size_t n = (byteLen < sliceBytes) ? byteLen : sliceBytes;
        memcpy(dst, initBytes, n);
        if (n < sliceBytes) {
            memset(dst + n, 0, sliceBytes - n);
        }
    } else {
        memset(dst, 0, sliceBytes);
    }
    if (outChunk) *outChunk = chunk;
    if (outOffset) *outOffset = off;
    return YES;
}

NMV2_PRIVATE BOOL nm_v2_cb_desc_arena_slice_slow(
    __unsafe_unretained NMV2CommandBuffer *cb,
    size_t poolBytes,
    size_t sliceBytes,
    BOOL zeroInit,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset) {
    id<MTLDevice> dev = cb->_device;
    if (!dev) return NO;
    const size_t maxChunkBytes = (size_t)nm_v2_desc_arena_chunk_bytes();
    if (sliceBytes > maxChunkBytes) {
        NMV2TransientBO *standalone = nm_v2_alloc_transient_bo(
            dev, NM_RES_DESCRIPTOR_POOL, nullptr, 0, sliceBytes);
        if (!standalone) return NO;
        NMV2DeviceState *st = cb->_deviceState ? cb->_deviceState : nm_v2_state(dev);
        if (st && st->_dev) {
            nm_v2_resource_mark_cpu_written(st->_dev, standalone->_res.token_id,
                                            standalone->_res.token_generation,
                                            standalone->_res.token_kind,
                                            standalone->_res.token_flags);
        }
        NMV2_LOCK(cb) {
            [cb->_retainedObjects addObject:standalone];
            os_unfair_lock_lock(&cb->_cbArenaLocalLock);
            cb->_descArenaOffset += (uint64_t)sliceBytes;
            os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        }
        if (outChunk) *outChunk = standalone;
        return YES;
    }
    NMV2DeviceState *st = cb->_deviceState ? cb->_deviceState : nm_v2_state(dev);
    if (!st || !st->_dev) return NO;
    const bool large = !nm_v2_desc_page_align_enabled() && sliceBytes > 4096 &&
                       sliceBytes <= NM_A740_BINDLESS_TABLE_BYTES;
    size_t reqBytes = sliceBytes;
    if (!nm_v2_desc_page_align_enabled() && sliceBytes <= 4096u) {
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        const uint32_t refills = cb->_cbDescLocalRefills;
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        const size_t targetBlock = (refills == 0u) ? 4096u : 16384u;
        if (targetBlock <= maxChunkBytes && targetBlock > reqBytes) {
            reqBytes = targetBlock;
        }
    } else if (large) {
        __unsafe_unretained NMV2TransientBO *fastChunk = nil;
        uint64_t fastOff = 0ULL;
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        reqBytes = cb->_largeDesc.request(sliceBytes, maxChunkBytes);
        if (!reqBytes) {
            fastChunk = cb->_largeDescChunk;
            fastOff = cb->_largeDesc.offset;
            cb->_descArenaOffset += sliceBytes;
        }
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        if (!reqBytes) {
            if (zeroInit) memset((uint8_t *)fastChunk->_res.cpu_ptr + fastOff, 0, poolBytes);
            if (outChunk) *outChunk = fastChunk;
            if (outOffset) *outOffset = fastOff;
            return YES;
        }
    }
    uint64_t off = 0ULL;
    NMV2TransientBO *chunk = [st _allocSharedArenaSliceForDevice:dev
                                                          isDesc:YES
                                                      sliceBytes:reqBytes
                                                       outOffset:&off];
    if (!chunk || !chunk->_res.cpu_ptr) return NO;
    NMV2_LOCK(cb) {
        if (cb->_descArenaChunk != chunk) {
            cb->_descArenaChunk = chunk;
            [cb->_retainedObjects addObject:chunk];
            cb->_sharedArenaDirtyBos.push_back(chunk->_res);
            nm_v2_resource_mark_cpu_written(st->_dev, chunk->_res.token_id,
                                            chunk->_res.token_generation,
                                            chunk->_res.token_kind,
                                            chunk->_res.token_flags);
        }
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        cb->_descArenaOffset += (uint64_t)sliceBytes;
        if (reqBytes > sliceBytes && !cb->_committedFlag && !cb->_finished) {
            if (large) {
                cb->_largeDescChunk = chunk;
                cb->_largeDesc.offset = off + sliceBytes;
                cb->_largeDesc.available = sliceBytes;
            } else {
                cb->_cbDescLocalChunk = chunk;
                cb->_cbDescLocalCur = off + (uint64_t)sliceBytes;
                cb->_cbDescLocalEnd = off + (uint64_t)reqBytes;
                cb->_cbDescLocalRefills += 1u;
            }
        }
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
    }
    if (zeroInit) memset((uint8_t *)chunk->_res.cpu_ptr + off, 0, poolBytes);
    if (outChunk) *outChunk = chunk;
    if (outOffset) *outOffset = off;
    return YES;
}

- (NMV2TransientBO *)_allocDataArenaSlice:(const void *)initBytes
                                  byteLen:(size_t)byteLen
                               allocBytes:(size_t)allocBytes
                                outOffset:(uint64_t *)outOffset {
    __unsafe_unretained NMV2TransientBO *chunk = nil;
    if (!nm_v2_cb_data_arena_slice_fast(self, initBytes, byteLen, allocBytes, &chunk, outOffset)) {
        return nil;
    }
    return chunk;
}
- (NMV2TransientBO *)_allocDescArenaSliceBytes:(size_t)poolBytes
                                     outOffset:(uint64_t *)outOffset {
    __unsafe_unretained NMV2TransientBO *chunk = nil;
    if (!nm_v2_cb_desc_arena_slice_fast(self, poolBytes, YES, &chunk, outOffset)) {
        return nil;
    }
    return chunk;
}
- (BOOL)_appendDeferredCpuBlit:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block {
    return [self _appendDeferredCpuBlitToRootToken:0ULL
                                       iosurfaceId:0u
                                      srcPhysRange:nullptr
                                      dstPhysRange:nullptr
                                   readShadowRoots:nil
                                  writeShadowRoots:nil
                                             block:block];
}
- (BOOL)_appendDeferredCpuBlitToRootToken:(uint64_t)dstRootToken
                              iosurfaceId:(uint32_t)dstIosurfaceId
                                    block:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block {
    return [self _appendDeferredCpuBlitToRootToken:dstRootToken
                                       iosurfaceId:dstIosurfaceId
                                      srcPhysRange:nullptr
                                      dstPhysRange:nullptr
                                   readShadowRoots:nil
                                  writeShadowRoots:nil
                                             block:block];
}
- (BOOL)_appendDeferredCpuBlitToRootToken:(uint64_t)dstRootToken
                              iosurfaceId:(uint32_t)dstIosurfaceId
                             srcPhysRange:(const NMV2PhysRange *)srcPhysRange
                             dstPhysRange:(const NMV2PhysRange *)dstPhysRange
                          readShadowRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)readShadowRoots
                         writeShadowRoots:(NSArray<NMV2IoSurfaceShadowRoot *> *)writeShadowRoots
                                    block:(BOOL (^)(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr))block {
    if (!block) return YES;
    BOOL needSeal = NO;
    NMV2_LOCK(self) {
        if (_status >= MTLCommandBufferStatusCommitted) return NO;
        needSeal = (_hasGpuCommands || _pendingEventSignals.count > 0 ||
                    _curBatchShadowSyncs.count > 0 || !_curBatchDirectAccesses.empty());
    }
    if (needSeal) {
        if (![self _sealCurrentBatchSegment]) return NO;
    }
    NMV2CmdSegment *seg = [[NMV2CmdSegment alloc] init];
    seg->_kind = kNMV2SegCpuBlit;
    seg->_cpuAction = [block copy];
    seg->_cpuWriteRootToken = dstRootToken;
    seg->_cpuWriteIosurfaceId = dstIosurfaceId;
    if (srcPhysRange) {
        seg->_cpuReadPhysRange = *srcPhysRange;
    }
    if (dstPhysRange) {
        seg->_cpuWritePhysRange = *dstPhysRange;
    }
    if (readShadowRoots.count > 0 || writeShadowRoots.count > 0) {
        NSMutableArray<NMV2ShadowSyncEntry *> *entries = [[NSMutableArray alloc] init];
        auto addCpuRoot = [&](NMV2IoSurfaceShadowRoot *sr, uint32_t flag) {
            if (!sr) return;
            for (NMV2ShadowSyncEntry *ex in entries) {
                if (ex->_root == sr) {
                    ex->_accessFlags |= flag;
                    return;
                }
            }
            NMV2ShadowSyncEntry *e = [[NMV2ShadowSyncEntry alloc] init];
            e->_root = sr;
            e->_accessFlags = flag;
            [entries addObject:e];
        };
        for (NMV2IoSurfaceShadowRoot *sr in readShadowRoots) {
            addCpuRoot(sr, kNMV2ShadowAccessShadowRead);
        }
        // #510 P1 #6: Tag deferred CPU blit destination shadow roots as ShadowWrite!
        for (NMV2IoSurfaceShadowRoot *sr in writeShadowRoots) {
            addCpuRoot(sr, kNMV2ShadowAccessShadowWrite);
        }
        if (entries.count > 0) {
            seg->_shadowSyncs = entries;
        }
    }
    NMV2_LOCK(self) {
        if (!_segments) _segments = [[NSMutableArray alloc] init];
        [_segments addObject:seg];
        for (NMV2IoSurfaceShadowRoot *sr in readShadowRoots) {
            if (sr) [_retainedObjects addObject:sr];
        }
        for (NMV2IoSurfaceShadowRoot *sr in writeShadowRoots) {
            if (sr) [_retainedObjects addObject:sr];
        }
    }
    return YES;
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (![event isKindOfClass:[NMV2Event class]] || !_batch) return;
    NMV2_LOCK(self) {
        if (_status >= MTLCommandBufferStatusCommitted) return;
    }
    NMV2Event *ev = (NMV2Event *)event;
    // Detect same-command-buffer self-dependency (signal >= value already encoded on `self`).
    // D2-P0.3: Track the LATEST signal value encoded on `self` for `ev` (including sealed segments)
    // so `signal(>32-bit)` followed by `wait(<=32-bit)` NEVER uses 32-bit `CP_WAIT_REG_MEM`!
    BOOL signaledInSelf = NO;
    uint64_t latestSignaledVal = 0ULL;
    BOOL latestInCurrentBatch = NO;
    NMV2_LOCK(self) {
        for (NMV2CmdSegment *seg in _segments) {
            if (seg->_kind == kNMV2SegGpuBatch && seg->_signals) {
                for (NMV2PendingEventOp *s in seg->_signals) {
                    if (s->_event == ev && s->_value >= latestSignaledVal) {
                        latestSignaledVal = s->_value;
                        if (s->_value >= value) {
                            signaledInSelf = YES;
                            latestInCurrentBatch = NO;
                        }
                    }
                }
            }
        }
        for (NMV2PendingEventOp *s in _pendingEventSignals) {
            if (s->_event == ev && s->_value >= latestSignaledVal) {
                latestSignaledVal = s->_value;
                if (s->_value >= value) {
                    signaledInSelf = YES;
                    latestInCurrentBatch = YES;
                }
            }
        }
    }
    if (signaledInSelf) {
        // #237.4 + D2-P0.3: CP_WAIT_REG_MEM(WRITE_GE) is a 32-bit hardware compare on A740.
        // Only enable gpuPoll=1 when BOTH the waited value AND the latest signaled value fit in 32 bits
        // and sit in the current unsealed GPU batch.
        const uint32_t gpuPoll = (latestInCurrentBatch && ev->_eventRes.token_id != 0 &&
                                  value <= UINT32_MAX && latestSignaledVal <= UINT32_MAX) ? 1u : 0u;
        const int32_t rc = nm_v2_batch_wait_event(
            _batch, ev->_eventRes.token_id, ev->_eventRes.token_generation,
            ev->_eventRes.token_kind, ev->_eventRes.token_flags, 0ULL, value, gpuPoll);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(self) {
                if (!_error) _error = nm_make_error(rc, @"encodeWaitForEvent failed");
            }
            return;
        }
        NMV2_LOCK(self) {
            [_retainedObjects addObject:ev];
        }
        _hasGpuCommands = YES;
        return;
    }

    // Cross-queue / CPU-signaled wait:
    // D2-P0.3: If we already encoded GPU commands or event signals before this wait, seal them
    // into an earlier segment so `CB A (signal X, wait Y)` submits & signals X BEFORE waiting on Y!
    BOOL needsSegmentSplit = NO;
    NMV2_LOCK(self) {
        needsSegmentSplit = (_hasGpuCommands || _pendingEventSignals.count > 0 || _segments.count > 0);
    }
    if (needsSegmentSplit) {
        if (_hasGpuCommands || _pendingEventSignals.count > 0) {
            if (![self _sealCurrentBatchSegment]) return;
        }
        NMV2CmdSegment *wseg = [[NMV2CmdSegment alloc] init];
        wseg->_kind = kNMV2SegWaitEvent;
        wseg->_waitEvent = ev;
        wseg->_waitValue = value;
        NMV2_LOCK(self) {
            if (!_segments) _segments = [[NSMutableArray alloc] init];
            [_segments addObject:wseg];
            [_retainedObjects addObject:ev];
            _hasEventWaits = YES;
        }
        // Emit a GPU barrier on the new batch after the host wait resolves.
        const int32_t rc = nm_v2_batch_wait_event(
            _batch, ev->_eventRes.token_id, ev->_eventRes.token_generation,
            ev->_eventRes.token_kind, ev->_eventRes.token_flags, 0ULL, value, 0u);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(self) {
                if (!_error) _error = nm_make_error(rc, @"encodeWaitForEvent failed");
            }
            return;
        }
        _hasGpuCommands = YES;
        return;
    }

    const int32_t rc = nm_v2_batch_wait_event(
        _batch, ev->_eventRes.token_id, ev->_eventRes.token_generation,
        ev->_eventRes.token_kind, ev->_eventRes.token_flags, 0ULL, value, 0u);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(self) {
            if (!_error) _error = nm_make_error(rc, @"encodeWaitForEvent failed");
        }
        return;
    }
    NMV2_LOCK(self) {
        NMV2PendingEventOp *op = [[NMV2PendingEventOp alloc] init];
        op->_event = ev;
        op->_value = value;
        if (!_pendingEventWaits) _pendingEventWaits = [[NSMutableArray alloc] init];
        [_pendingEventWaits addObject:op];
        [_retainedObjects addObject:ev];
        _hasEventWaits = YES;
    }
    _hasGpuCommands = YES;
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value timeout:(uint32_t)timeout {
    (void)timeout;
    NM_V2_NOTE_UNSUPPORTED("timeout ignored");
    [self encodeWaitForEvent:event value:value];
}
- (void)_completeWithWaitCode:(int32_t)wrc
                 fenceRetired:(BOOL)fenceRetired
                  deviceState:(NMV2DeviceState *)capturedState
              tailShadowSyncs:(NSArray<NMV2ShadowSyncEntry *> *)tailShadowSyncs
         tailReservationsHeld:(BOOL)tailReservationsHeld
                 tailCommitOk:(BOOL)tailCommitOk
            tailDirectLeaseId:(uint64_t)tailDirectLeaseId {
    NMV2DeviceState *shadowSt = capturedState ?: nm_v2_state(_device);
    // #510 P1 #4/#12: Release (or permanently quarantine on `!fenceRetired`) direct-access lease FIRST
    // so shadow writeback/subsequent uploads immediately observe retired GPU fences or fault state.
    if (tailDirectLeaseId != 0ULL && shadowSt) {
        [shadowSt _retireOrDeferDirectLease:tailDirectLeaseId
                                   waitCode:wrc
                               fenceRetired:fenceRetired
                                      fence:_fenceValue];
    }
    // #510 P1 #4/#5: Finalize shadow writeback & release ALL reservations strictly BEFORE
    // publishing `_status = Completed`, BEFORE MTLEvent signals, BEFORE presentDrawable,
    // and BEFORE `_markCompletionStatePublished` / completedHandlers!
    if (tailReservationsHeld && shadowSt && tailShadowSyncs.count > 0) {
        NSError *wbErr = nil;
        const BOOL wbOk = [shadowSt _finalizeShadowEntriesAfterRetire:tailShadowSyncs
                                                             commitOk:tailCommitOk
                                                         fenceRetired:fenceRetired
                                                             outError:&wbErr];
        if (wrc == NM_V2_OK && tailCommitOk && fenceRetired && !wbOk) {
            wrc = wbErr ? (int32_t)wbErr.code : NM_V2_ERR_BACKEND;
            if (wbErr) {
                NMV2_LOCK(self) {
                    if (!_error) _error = wbErr;
                }
            }
        }
    }
    // #510 P1 #6: Balance commit-time pending shadow write counters strictly AFTER writeback finishes.
    NSArray<NMV2IoSurfaceShadowRoot *> *committedWrites = nil;
    uint64_t committedDirectWriteId = 0ULL;
    NMV2_LOCK(self) {
        committedWrites = _committedShadowWriteRoots;
        _committedShadowWriteRoots = nil;
        committedDirectWriteId = _committedDirectWriteId;
        _committedDirectWriteId = 0ULL;
    }
    if ((committedWrites.count > 0 || committedDirectWriteId != 0ULL) && shadowSt) {
        [shadowSt _finishCommittedShadowWrites:committedWrites
                        committedDirectWriteId:committedDirectWriteId];
    }

    NSArray<NMV2PendingPresent *> *presents = nil;
    NSArray<NMV2PendingEventOp *> *signals = nil;
    BOOL shouldPresent = NO;
    const double nowSec = nm_v2_uptime_sec();
    NmGpuTimes times{};
    if (_gpuSamplesSealed && tailCommitOk && fenceRetired && wrc == NM_V2_OK && shadowSt) {
        NMV2TransientBO *sampleBO;
        NMV2_LOCK(self) {
            if (_completing || _finished) return;
            sampleBO = _gpuSamples;
        }
        const auto &r = sampleBO->_res;
        mach_timebase_info_data_t tb{};
        if (mach_timebase_info(&tb) == KERN_SUCCESS &&
            nm_v2_resource_prepare_cpu_read(shadowSt->_dev, r.token_id, r.token_generation,
                                            r.token_kind, r.token_flags) == NM_V2_OK) {
            uint64_t samples[2];
            memcpy(samples, r.cpu_ptr, sizeof(samples));
            times = nm_gpu_times(samples[0], samples[1], _gpuClockZero,
                                 nm_v2_gpu_clock_zero(shadowSt->_dev), tb.numer, tb.denom,
                                 _kernelStartTime, nowSec);
        }
    }
    if (_gpuClockZero && nm_v2_diag_trace_enabled()) {
        nm_v2_diag_logf("gpu-times source=%s sealed=%d retired=%d",
                        times.end ? "hardware" : "cpu", (int)_gpuSamplesSealed, (int)fenceRetired);
    }
    NMV2_LOCK(self) {
        if (_completing || _finished) return;
        _completing = YES;
        if (times.end) _gpuStartTime = times.start;
        _gpuEndTime = times.end ? times.end : nowSec;
        if (_gpuStartTime == 0.0) _gpuStartTime = nowSec;
        if (_kernelEndTime == 0.0) _kernelEndTime = nowSec;
        if (_kernelStartTime == 0.0) _kernelStartTime = nowSec;
        if (wrc != NM_V2_OK) {
            _status = MTLCommandBufferStatusError;
            if (!_error) {
                _error = nm_make_error(wrc, @"nm_v2_wait_fence failed");
            }
        } else if (_status != MTLCommandBufferStatusError) {
            _status = MTLCommandBufferStatusCompleted;
            shouldPresent = YES;
        }
        presents = [_presentedDrawables copy];
        [_presentedDrawables removeAllObjects];
        signals = [_pendingEventSignals copy];
        [_pendingEventSignals removeAllObjects];
        [_pendingEventWaits removeAllObjects];
    }
    // The terminal transition above is single-owner. Return capacity before
    // any user callback can re-enter the queue, even if the buffer stays retained.
    if (_ownsQueueSlot) {
        _ownsQueueSlot = NO;
        dispatch_semaphore_signal(_queue->_availableBuffers);
    }
    // Signal encoded events whether or not the command buffer succeeded: waiters observe the failure through
    // the command buffer's status/error, and an unsignalled event would block them until they time out.
    if (signals.count > 0) {
        for (NMV2PendingEventOp *sig in signals) {
            if (sig->_event) {
                [sig->_event _signalFromGpuOrCpu:sig->_value];
            }
        }
    }
    // #510 F1: Signal GPU fence & lease retirement immediately on `_waitCond`, then dispatch
    // `[drawable present]` onto the dedicated serial `st->_presentQueue` so re-entrant present
    // callbacks can NEVER block `_completionQueue` from retiring subsequent direct leases!
    if (_waitCond) {
        [_waitCond lock];
        _gpuFenceRetired = YES;
        if (_waitCondWaiters > 0u) [_waitCond broadcast];
        [_waitCond unlock];
    }
    if (shouldPresent && presents.count > 0 && shadowSt && shadowSt->_presentQueue) {
        dispatch_async(shadowSt->_presentQueue, ^{
            [self _deliverPresentsAndFinishCompletion:presents
                                        shouldPresent:shouldPresent
                                             waitCode:wrc
                                         fenceRetired:fenceRetired
                                          deviceState:shadowSt];
        });
        return;
    }
    [self _deliverPresentsAndFinishCompletion:presents
                                shouldPresent:shouldPresent
                                     waitCode:wrc
                                 fenceRetired:fenceRetired
                                  deviceState:shadowSt];
}
- (void)_deliverPresentsAndFinishCompletion:(NSArray<NMV2PendingPresent *> *)presents
                              shouldPresent:(BOOL)shouldPresent
                                   waitCode:(int32_t)wrc
                               fenceRetired:(BOOL)fenceRetired
                                deviceState:(NMV2DeviceState *)capturedState {
    if (shouldPresent && presents.count > 0) {
        nm_v2_tracef("TRC present-deliver cmd=%p wrc=%d n=%lu fence=%llu",
                     (__bridge void *)self, wrc, (unsigned long)presents.count,
                     (unsigned long long)_fenceValue);
        const BOOL sForcePresentCpuSync = nm_v2_cfg()->present_cpu_sync ? YES : NO;
        NMV2DeviceState *st = capturedState ?: nm_v2_state(_device);
        for (NMV2PendingPresent *p in presents) {
            if (sForcePresentCpuSync && p->_texture && st && st->_dev && p->_texture->_res.token_id != 0) {
                NMV2PhysRange pPr{};
                const BOOL hasPPr = nm_v2_texture_effective_phys_range(p->_texture, &pPr);
                std::vector<NMV2PhysRange> rgs;
                if (hasPPr) rgs.push_back(pPr);
                std::vector<NmV2ResourceInfo> toks;
                toks.push_back(p->_texture->_res);
                NMV2DirectRootCpuScope pScope{};
                const int32_t syncRc = [st _beginDirectCpuCacheScopeForRanges:rgs
                                                                  extraTokens:toks
                                                                  skipLeaseId:0ULL
                                                                   isCpuWrite:NO
                                                             doPrepareCpuRead:YES
                                                                     outScope:&pScope
                                                                  outHasAlias:nullptr];
                if (syncRc == NM_V2_OK) {
                    [st _endDirectCpuCacheScope:pScope writeRanges:{} writeExtraTokens:{}];
                } else {
                    // #510 P5-12: Forced present CPU sync failure must abort presentation & fail CB!
                    wrc = syncRc;
                    NMV2_LOCK(self) {
                        _status = MTLCommandBufferStatusError;
                        if (!_error) {
                            _error = nm_make_error(syncRc, @"NATIVE_METAL_PRESENT_CPU_SYNC prepare_cpu_read failed");
                        }
                    }
                    continue;
                }
            }
            if (p->_drawable) {
                if (nm_v2_diag_trace_enabled()) {
                    NMV2Texture *pt = p->_texture;
                    const uint32_t ptIos = (pt && pt->_iosurface) ? IOSurfaceGetID(pt->_iosurface) : 0u;
                    nm_v2_tracef("TRC present-call cmd=%p ios=%u mode=%u param=%.3f",
                                 (__bridge void *)self, ptIos, p->_mode, p->_param);
                }
                if (p->_mode == kNMV2PresentAtTime &&
                    [p->_drawable respondsToSelector:@selector(presentAtTime:)]) {
                    [p->_drawable presentAtTime:p->_param];
                } else if (p->_mode == kNMV2PresentAfterMinDuration &&
                           [p->_drawable respondsToSelector:@selector(presentAfterMinimumDuration:)]) {
                    [p->_drawable presentAfterMinimumDuration:p->_param];
                } else {
                    [p->_drawable present];
                }
            }
        }
    }
    if (_countedDeferredPresent) {
        _countedDeferredPresent = NO;
        NMV2DeviceState *dpSt = capturedState ?: nm_v2_state(_device);
        if (dpSt) {
            dpSt->_pendingDeferredPresents.fetch_sub(1u, std::memory_order_acq_rel);
        }
    }
    if (wrc != NM_V2_OK) {
        nm_v2_oslog_err("CB complete error wrc=%d fence=%llu draws=%u dispatches=%u err=%s",
                        wrc, (unsigned long long)_fenceValue, _diagDrawCount, _diagDispatchCount,
                        _error.localizedDescription.UTF8String ?: "");
        nm_v2_diag_logf("CB complete error wrc=%d fence=%llu draws=%u dispatches=%u err=%s",
                        wrc, (unsigned long long)_fenceValue, _diagDrawCount, _diagDispatchCount,
                        _error.localizedDescription.UTF8String ?: "");
    }
    NMV2DeviceState *recycleSt = capturedState ?: nm_v2_state(_device);
    __attribute__((objc_precise_lifetime)) NSArray *retiredToRecycle = nil;
    __attribute__((objc_precise_lifetime)) NSArray *droppedRetained = nil;
    __attribute__((objc_precise_lifetime)) NSArray *toQuarantine = nil;
    NMV2TransientBO *oqToReturn = nil;
    BOOL shouldPurgeQueueOqIdle = NO;
    NMV2_LOCK(self) {
        _finished = YES;
        const BOOL shouldDetachOq = !fenceRetired ||
            wrc == NM_V2_ERR_FAULT ||
            wrc == NM_V2_ERR_TIMEOUT ||
            wrc == NM_V2_ERR_BACKEND ||
            wrc == NM_V2_ERR_PANIC;
        if (shouldDetachOq) {
            shouldPurgeQueueOqIdle = YES;
        } else if (wrc == NM_V2_OK && _oqScratchBo && !_oqScratchBo->_poolEligible) {
            oqToReturn = _oqScratchBo;
        }
        _oqScratchBo = nil;
        // The retained list below owns the sample through retirement or quarantine.
        _gpuSamples = nil;
        _dataArenaChunk = nil;
        _dataArenaMarkedForBatch = NO;
        _descArenaChunk = nil;
        _descArenaMarkedForBatch = NO;
        os_unfair_lock_lock(&_cbArenaLocalLock);
        _dataArenaOffset = 0ULL;
        _descArenaOffset = 0ULL;
        _cbDataLocalChunk = nil;
        _cbDataLocalCur = 0ULL;
        _cbDataLocalEnd = 0ULL;
        _largeDesc = {};
        _largeDescChunk = nil;
        _cbDescLocalChunk = nil;
        _cbDescLocalCur = 0ULL;
        _cbDescLocalEnd = 0ULL;
        os_unfair_lock_unlock(&_cbArenaLocalLock);
        _sharedArenaDirtyBos.clear();
        // Pass D1/D2 P1 + Phase 5 P0: Whenever any submitted kernel fence is NOT confirmed retired
        // (whether timeout OR fault/I/O error), the GPU may STILL be reading transient/arena BOs!
        // Quarantine ALL _retainedObjects on NMV2DeviceState (no retain cycle with `_backendBox`;
        // on device teardown, each unretired root/buffer transfers its back-pointer-free IOSurface
        // or host deallocator to `_backendBox` until kernel connection close!).
        if (!fenceRetired) {
            if (_retainedObjects.count > 0) {
                toQuarantine = [_retainedObjects copy];
            }
        } else if (wrc == NM_V2_OK && recycleSt && _retainedObjects.count > 0) {
            retiredToRecycle = [_retainedObjects copy];
        } else if (_retainedObjects.count > 0) {
            // Release strictly outside `@synchronized(self)` so wrapper dealloc -> `_releaseIoSurfaceRoot:`
            // never nests inside CB lock.
            droppedRetained = [_retainedObjects copy];
        }
        [_retainedObjects removeAllObjects];
        memset(_retainedRecent, 0, sizeof(_retainedRecent));
    }
    if (shouldPurgeQueueOqIdle && _queue) {
        [_queue _purgeQueueOqScratchIdle];
    } else if (oqToReturn && _queue) {
        [_queue _returnQueueOqScratchBo:oqToReturn];
    }
    oqToReturn = nil;
    if (toQuarantine.count > 0 && recycleSt) {
        NMV2_LOCK(recycleSt) {
            [recycleSt->_timedOutRetained addObjectsFromArray:toQuarantine];
        }
    }
    // `objc_precise_lifetime` guarantees ARC releases these snapshots strictly AFTER `@synchronized(self)`.
    toQuarantine = nil;
    droppedRetained = nil;
    if (wrc != NM_V2_OK && recycleSt) {
        nm_v2_note_device_status(recycleSt->_dev, wrc);
        const BOOL confirmedDeviceFault = (wrc == NM_V2_ERR_FAULT);
        const BOOL isUnretiredOrFaulted = (confirmedDeviceFault || !fenceRetired);
        // Only purge device-wide pools / shared 1 MiB descriptor arenas on actual GPU/backend/
        // unretired failures (fault, timeout, backend/OOM, panic). CPU-side pre-submit rejections
        // (NM_V2_ERR_EMIT / PLAN / INVALID_ARG / UNSUPPORTED with fenceRetired == YES) never touched
        // GPU hardware and must not trigger 120 Hz 1 MiB BO thrash across healthy command buffers.
        const BOOL shouldPurgePools = isUnretiredOrFaulted ||
            (wrc == NM_V2_ERR_TIMEOUT) ||
            (wrc == NM_V2_ERR_BACKEND) ||
            (wrc == NM_V2_ERR_PANIC);
        if (shouldPurgePools) {
            [recycleSt _purgeTransientBoPool];
            [recycleSt _purgeSmallBufferSlabsForFault:isUnretiredOrFaulted];
            [recycleSt _purgeOwnedBoPoolForFault:isUnretiredOrFaulted];
            // Bump epoch and purge idle RO roots (never touches quarantined objects!). Permanently
            // disable idle admission only on a confirmed device fault/reset, not a bare wait timeout.
            [recycleSt _purgeIdleIoSurfaceRootsForFault:confirmedDeviceFault
                                              bumpEpoch:YES];
        } else {
            [recycleSt _reapPendingDestroyIoSurfaceRoots];
            [recycleSt _reapPendingSmallBufSlices];
            [recycleSt _reapPendingSharedTransientBos];
        }
    } else if (recycleSt) {
        if (retiredToRecycle) {
            static Class const sTransientBoCls = [NMV2TransientBO class];
            for (id obj in retiredToRecycle) {
                if (__builtin_expect(object_getClass(obj) == sTransientBoCls, 0)) {
                    NMV2TransientBO *tbo = (NMV2TransientBO *)obj;
                    if (tbo->_poolEligible && !tbo->_sharedArena) {
                        [recycleSt _recycleTransientBO:tbo];
                    }
                }
            }
        }
        // Fast no-op when empty; reaps any deferred-destroy IOSurface root or small-buffer slice now that this fence retired.
        [recycleSt _reapPendingDestroyIoSurfaceRoots];
        [recycleSt _reapPendingSmallBufSlices];
        [recycleSt _reapPendingSharedTransientBos];
    }
    retiredToRecycle = nil;
    [self _releaseInUseSurfaces];
    // Publish completion state BEFORE delivering completedHandlers (for normal retirement this
    // happens strictly after `nm_v2_wait_fence == NM_V2_OK`; on 5s timeout/error, resources are
    // quarantined above and callers observe `MTLCommandBufferStatusError`).
    [self _markCompletionStatePublished];
    BOOL deferUntilSchedFinishes = NO;
    dispatch_queue_t cbQ = nil;
    NMV2_LOCK(self) {
        cbQ = _resolvedCallbackQueue;
        if (_schedDispatchInFlight) {
            _completePendingAfterSched = YES;
            deferUntilSchedFinishes = YES;
        }
    }
    if (!deferUntilSchedFinishes) {
        [self _startCompletedDeliveryOnQueue:cbQ];
    }
}
- (void)_executeCommitOnSubmitQueue {
    NSArray<NMV2PendingEventOp *> *waits = nil;
    NSArray<NMV2CmdSegment *> *segs = nil;
    NSArray<NMV2ShadowSyncEntry *> *tailExplicitShadowSyncs = nil;
    NSArray<NMV2ShadowSyncEntry *> *mergedTailShadowSyncs = nil;
    NSArray<NMV2DeferredUboCopy *> *tailDeferredUboCopies = nil;
    std::vector<NMV2DirectAccessRecord> tailDirectAccesses;
    std::vector<NmV2ResourceInfo> sharedArenaDirtyBos;
    BOOL hasAnyPresent = NO;
    BOOL hasShadowedPresent = NO;
    BOOL hasDirectCaptureWrite = NO;   // S18 F160
    NMV2DeviceState *st = nm_v2_state(_device);
    uint64_t submittedFence = 0;
    uint64_t lastAsyncSegFence = 0;
    int32_t commitRc = NM_V2_OK;
    BOOL hasExistingError = NO;
    BOOL allSubmittedFencesRetired = YES;
    BOOL tailReservationsHeld = NO;
    uint64_t tailDirectLeaseId = 0ULL;

    NMV2_LOCK(self) {
        _kernelStartTime = nm_v2_uptime_sec();
        hasExistingError = (_error != nil);
        waits = [_pendingEventWaits copy];
        // Keep `_segments`, `_curBatchShadowSyncs`, and `_curBatchDirectAccesses` attached on
        // `self` until after waits and commit finish so concurrent `nm_v2_cb_has_write_to_buffer`
        // checks remain safe!
        segs = [_segments copy];
        tailExplicitShadowSyncs = (_curBatchShadowSyncs.count > 0) ? [_curBatchShadowSyncs copy] : nil;
        tailDeferredUboCopies = (_curBatchDeferredUboCopies.count > 0) ? [_curBatchDeferredUboCopies copy] : nil;
        tailDirectAccesses = _curBatchDirectAccesses;
        hasAnyPresent = (_presentedDrawables.count > 0);
        hasDirectCaptureWrite = _hasDirectCaptureWrite;   // S18 F160
        for (NMV2PendingPresent *p in _presentedDrawables) {
            if (p && p->_texture && (p->_texture->_iosurfaceShadowRoot || p->_texture->_plane1ShadowRoot)) {
                hasShadowedPresent = YES;
                break;
            }
        }
        // Seal per-CB arenas on commit; chunks remain retained in `_retainedObjects` until all
        // submitted segments finish (or are quarantined on timeout). Keep `_oqScratchBo` attached
        // until `_deliverPresentsAndFinishCompletion:` so clean retirement returns it to `_queue`.
        _dataArenaChunk = nil;
        _dataArenaMarkedForBatch = NO;
        _descArenaChunk = nil;
        _descArenaMarkedForBatch = NO;
        os_unfair_lock_lock(&_cbArenaLocalLock);
        _dataArenaOffset = 0ULL;
        _descArenaOffset = 0ULL;
        _cbDataLocalChunk = nil;
        _cbDataLocalCur = 0ULL;
        _cbDataLocalEnd = 0ULL;
        _largeDesc = {};
        _largeDescChunk = nil;
        _cbDescLocalChunk = nil;
        _cbDescLocalCur = 0ULL;
        _cbDescLocalEnd = 0ULL;
        os_unfair_lock_unlock(&_cbArenaLocalLock);
        sharedArenaDirtyBos.swap(_sharedArenaDirtyBos);
    }
    // Re-mark all shared transient arena chunks touched by this CB right before GPU submission
    // so non-coherent ARM64 DDR cache cleaning always observes slices written after an earlier
    // sibling CB committed on the same shared chunk.
    if (st && st->_dev && !sharedArenaDirtyBos.empty()) {
        nm_v2_resources_mark_cpu_written_batch(st->_dev, sharedArenaDirtyBos.data(),
                                               sharedArenaDirtyBos.size());
    }

    // Phase 3 Layer 7: Wait on leading cross-queue / CPU-signaled MTLEvent / MTLSharedEvent conditions
    // BEFORE submitting to the single-ring A740 hardware queue -> 100% deadlock-free across queues!
    // Never holds any shadow reservation across event waits (#510 P0 #4).
    if (!hasExistingError && waits.count > 0) {
        for (NMV2PendingEventOp *w in waits) {
            if (w->_event && ![w->_event _waitForValue:w->_value timeoutSeconds:10.0]) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_TIMEOUT, @"encodeWaitForEvent timed out waiting for signal");
                }
                hasExistingError = YES;
                commitRc = NM_V2_ERR_TIMEOUT;
                break;
            }
        }
    }

    // Share one monotonic wait budget across all segments + tail wait of this command buffer.
    const uint64_t waitBudgetNs = nm_v2_fence_wait_timeout_ns();
    const uint64_t startWaitNs = nm_v2_uptime_ns();
    const uint64_t sharedWaitDeadlineNs =
        (startWaitNs <= UINT64_MAX - waitBudgetNs) ? (startWaitNs + waitBudgetNs) : UINT64_MAX;
    auto remainingWaitNs = [sharedWaitDeadlineNs]() -> uint64_t {
        const uint64_t now = nm_v2_uptime_ns();
        return (now < sharedWaitDeadlineNs) ? (sharedWaitDeadlineNs - now) : 1ULL;
    };

    // D2-P0.3 / D2-P0.4 / #510: Execute any earlier ordered segments (split GPU batches, mid-CB
    // event waits, and deferred CPU blit fallbacks) strictly in program order BEFORE committing tail.
    if (!hasExistingError && _msaaPassLog) {
        for (NSString *line in _msaaPassLog) nm_v2_diag_logf("%s", line.UTF8String);
        _msaaPassLog = nil;
    }
    if (!hasExistingError && segs.count > 0) {
        if (!st || !st->_dev) {
            hasExistingError = YES;
            commitRc = NM_V2_ERR_BACKEND;
            NMV2_LOCK(self) {
                if (!_error) _error = nm_make_error(NM_V2_ERR_BACKEND, @"device unavailable during segment execution");
            }
        } else {
            for (NSUInteger segIdx = 0; segIdx < segs.count; ++segIdx) {
                NMV2CmdSegment *seg = segs[segIdx];
                if (seg->_kind == kNMV2SegGpuBatch && seg->_batch) {
                    NSArray<NMV2ShadowSyncEntry *> *mergedSegSyncs = nil;
                    uint64_t segLeaseId = 0ULL;
                    BOOL segResHeld = NO;
                    if (seg->_shadowSyncs.count > 0 || !seg->_directAccesses.empty()) {
                        BOOL faulted = NO;
                        if (![st _acquireShadowReservationsForEntries:seg->_shadowSyncs
                                                       directAccesses:seg->_directAccesses
                                                     outMergedEntries:&mergedSegSyncs
                                                     outDirectLeaseId:&segLeaseId
                                                           outFaulted:&faulted]) {
                            commitRc = NM_V2_ERR_FAULT;
                            hasExistingError = YES;
                            NMV2_LOCK(self) {
                                if (!_error) _error = nm_make_error(NM_V2_ERR_FAULT, @"split segment shadow BO or direct range previously faulted");
                            }
                            break;
                        }
                        segResHeld = (mergedSegSyncs.count > 0);
                        if (segResHeld) {
                            NSError *prepErr = nil;
                            if (![st _prepareShadowEntriesForSubmit:mergedSegSyncs
                                                  selfDirectLeaseId:segLeaseId
                                                           outError:&prepErr]) {
                                [st _endInFlightDirectLease:segLeaseId fenceRetired:YES];
                                [st _releaseShadowReservationsForEntries:mergedSegSyncs];
                                commitRc = prepErr ? (int32_t)prepErr.code : NM_V2_ERR_BACKEND;
                                hasExistingError = YES;
                                NMV2_LOCK(self) {
                                    if (!_error) _error = prepErr ?: nm_make_error(commitRc, @"split segment shadow upload failed");
                                }
                                break;
                            }
                        }
                    }
                    if (seg->_deferredUboCopies.count > 0) {
                        NSError *uboErr = nil;
                        if (![self _executeDeferredUboCopies:seg->_deferredUboCopies
                                                 deviceState:st
                                           selfDirectLeaseId:segLeaseId
                                                    outError:&uboErr]) {
                            if (segLeaseId != 0ULL) [st _endInFlightDirectLease:segLeaseId fenceRetired:YES];
                            if (segResHeld) [st _releaseShadowReservationsForEntries:mergedSegSyncs];
                            commitRc = uboErr ? (int32_t)uboErr.code : NM_V2_ERR_BACKEND;
                            hasExistingError = YES;
                            NMV2_LOCK(self) {
                                if (!_error) _error = uboErr ?: nm_make_error(commitRc, @"split segment deferred UBO staging failed");
                            }
                            break;
                        }
                    }
                    uint64_t segFence = 0;
                    BOOL segPreFault = NO;
                    const int32_t crc = [st _commitBatchWithDirectLease:segLeaseId
                                                                  batch:seg->_batch
                                                               outFence:&segFence
                                                             outFaulted:&segPreFault];
                    if (segPreFault) {
                        if (segLeaseId != 0ULL) [st _endInFlightDirectLease:segLeaseId fenceRetired:YES];
                        if (segResHeld) [st _releaseShadowReservationsForEntries:mergedSegSyncs];
                        commitRc = NM_V2_ERR_FAULT;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = nm_make_error(NM_V2_ERR_FAULT, @"split segment direct range faulted before submit");
                        }
                        break;
                    }
                    // Only block the serial submit thread on `nm_v2_wait_fence` when CPU action
                    // on this submit thread depends on this segment retiring first (shadow writeback,
                    // direct lease end, upcoming CPU blit segment, or missing completionQueue).
                    // Plain GPU segments with or without `seg->_signals` stay fully pipelined on the
                    // FIFO ring; event signals fire asynchronously on the serial `st->_completionQueue`
                    // strictly when `segFence` retires on GPU!
                    const BOOL nextSegIsCpuBlit =
                        (segIdx + 1u < segs.count && segs[segIdx + 1u]->_kind == kNMV2SegCpuBlit);
                    // iceland NMX (0040, Allenwdk_NativeMetal 7f6c569, MIT): the next segment's (or the tail's)
                    // submit-time UBO copies read on the CPU what this segment's GPU work may write: wait for it.
                    const BOOL nextHasDeferredUbo = nm_v2_seal_wait_before_next(
                        nm_v2_seal_writes_enabled(),
                        (segIdx + 1u < segs.count)
                            ? (segs[segIdx + 1u]->_deferredUboCopies.count > 0)
                            : (tailDeferredUboCopies.count > 0));
                    if (nextHasDeferredUbo && segFence != 0) nm_v2_seal_note(g_nmv2SealUboWaits);
                    const BOOL canAsyncSegSignals =
                        !segResHeld && (segLeaseId == 0ULL) && !nextSegIsCpuBlit && !nextHasDeferredUbo &&
                        (st->_completionQueue != nil);
                    const BOOL needSyncSegWait =
                        segResHeld || (segLeaseId != 0ULL) || nextSegIsCpuBlit || nextHasDeferredUbo ||
                        (seg->_signals.count > 0 && !canAsyncSegSignals);
                    BOOL segRetired = YES;
                    int32_t segWaitRc = NM_V2_OK;
                    if (segFence != 0) {
                        if (needSyncSegWait) {
                            segWaitRc = nm_v2_wait_fence(st->_dev, segFence, remainingWaitNs());
                            if (segWaitRc != NM_V2_OK) {
                                segRetired = NO;
                                allSubmittedFencesRetired = NO;
                            }
                        } else if (segFence > lastAsyncSegFence) {
                            lastAsyncSegFence = segFence;
                        }
                    }
                    if (segLeaseId != 0ULL) {
                        [st _retireOrDeferDirectLease:segLeaseId
                                             waitCode:segWaitRc
                                         fenceRetired:segRetired
                                                fence:segFence];
                    }
                    NSError *wbErr = nil;
                    BOOL wbOk = YES;
                    if (segResHeld) {
                        wbOk = [st _finalizeShadowEntriesAfterRetire:mergedSegSyncs
                                                            commitOk:(crc == NM_V2_OK)
                                                        fenceRetired:segRetired
                                                            outError:&wbErr];
                    }
                    if (crc != NM_V2_OK) {
                        char errBuf[512];
                        nm_v2_diag_logf("split segment commit failed rc=%d fence=%llu draws=%u dispatches=%u detail=%s",
                                        crc, (unsigned long long)segFence, _diagDrawCount, _diagDispatchCount,
                                        nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf)));
                        commitRc = (segWaitRc == NM_V2_ERR_TIMEOUT) ? NM_V2_ERR_TIMEOUT : crc;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = nm_make_error(commitRc, @"split segment nm_v2_batch_commit failed");
                        }
                        break;
                    }
                    if (!segRetired) {
                        commitRc = segWaitRc;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = nm_make_error(segWaitRc, @"split segment nm_v2_wait_fence failed");
                        }
                        break;
                    }
                    if (!wbOk) {
                        commitRc = wbErr ? (int32_t)wbErr.code : NM_V2_ERR_BACKEND;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = wbErr ?: nm_make_error(commitRc, @"split segment shadow writeback failed");
                        }
                        break;
                    }
                    // Signal events strictly AFTER shadow writeback & reservation release (#510 P0 #4)!
                    if (seg->_signals.count > 0) {
                        if (!needSyncSegWait && segFence != 0 && st->_completionQueue) {
                            NSArray<NMV2PendingEventOp *> *asyncSigs = [seg->_signals copy];
                            const uint64_t waitSegFence = segFence;
                            NMV2BackendBox *sigBox = st->_backendBox;
                            dispatch_block_t sigBlock = ^{
                                NmV2Device *sigDev = sigBox ? sigBox->_dev : nullptr;
                                if (sigDev && nm_v2_wait_fence(sigDev, waitSegFence, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK) {
                                    for (NMV2PendingEventOp *sig in asyncSigs) {
                                        if (sig->_event) {
                                            [sig->_event _signalFromGpuOrCpu:sig->_value];
                                        }
                                    }
                                }
                            };
                            // iceland A740ALIGN (0043, upstream 6a24ac4): FIFO with the command buffers' completions.
                            if (nm_v2_signal_fifo_enabled()) {
                                g_nmv2SignalFifoRouted.fetch_add(1ULL, std::memory_order_relaxed);
                                if (st->_rtCompletionExecutor) g_nmv2SignalFifoRt.store(1u, std::memory_order_relaxed);
                                [st _dispatchCompletion:sigBlock];
                            } else {
                                g_nmv2SignalFifoDirect.fetch_add(1ULL, std::memory_order_relaxed);
                                dispatch_async(st->_completionQueue, sigBlock);
                            }
                        } else {
                            for (NMV2PendingEventOp *sig in seg->_signals) {
                                if (sig->_event) {
                                    [sig->_event _signalFromGpuOrCpu:sig->_value];
                                }
                            }
                        }
                    }
                } else if (seg->_kind == kNMV2SegWaitEvent && seg->_waitEvent) {
                    if (![seg->_waitEvent _waitForValue:seg->_waitValue timeoutSeconds:10.0]) {
                        commitRc = NM_V2_ERR_TIMEOUT;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = nm_make_error(NM_V2_ERR_TIMEOUT, @"mid-CB encodeWaitForEvent timed out");
                        }
                        break;
                    }
                } else if (seg->_kind == kNMV2SegCpuBlit && seg->_cpuAction) {
                    std::vector<NMV2DirectAccessRecord> cpuDirect;
                    if (seg->_cpuReadPhysRange.byteExtent > 0ULL) {
                        cpuDirect.push_back(NMV2DirectAccessRecord{seg->_cpuReadPhysRange, NmV2ResourceInfo{}, NO});
                    }
                    if (seg->_cpuWritePhysRange.byteExtent > 0ULL) {
                        cpuDirect.push_back(NMV2DirectAccessRecord{seg->_cpuWritePhysRange, NmV2ResourceInfo{}, YES});
                    }
                    NSArray<NMV2ShadowSyncEntry *> *mergedCpuSyncs = nil;
                    uint64_t cpuLeaseId = 0ULL;
                    BOOL cpuResHeld = NO;
                    if (seg->_shadowSyncs.count > 0 || !cpuDirect.empty()) {
                        BOOL faulted = NO;
                        if (![st _acquireShadowReservationsForEntries:seg->_shadowSyncs
                                                       directAccesses:cpuDirect
                                                     outMergedEntries:&mergedCpuSyncs
                                                     outDirectLeaseId:&cpuLeaseId
                                                           outFaulted:&faulted]) {
                            commitRc = NM_V2_ERR_FAULT;
                            hasExistingError = YES;
                            NMV2_LOCK(self) {
                                if (!_error) _error = nm_make_error(NM_V2_ERR_FAULT, @"deferred CPU blit shadow BO or direct range previously faulted");
                            }
                            break;
                        }
                        cpuResHeld = (mergedCpuSyncs.count > 0);
                    }
                    // Drain any earlier asynchronously submitted GPU batches on this device before
                    // host CPU blit reads/writes shared memory so cross-CB ordering is strictly preserved!
                    const int32_t idleRc = nm_v2_device_wait_idle(st->_dev, remainingWaitNs());
                    if (idleRc != NM_V2_OK) {
                        if (cpuLeaseId != 0ULL) [st _endInFlightDirectLease:cpuLeaseId fenceRetired:YES];
                        if (cpuResHeld) [st _releaseShadowReservationsForEntries:mergedCpuSyncs];
                        commitRc = idleRc;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = nm_make_error(idleRc, @"device wait idle failed before deferred CPU blit");
                        }
                        break;
                    }
                    NSError *cpuErr = nil;
                    const BOOL cpuOk = seg->_cpuAction(st, cpuLeaseId, &cpuErr);
                    if (cpuLeaseId != 0ULL) {
                        [st _endInFlightDirectLease:cpuLeaseId fenceRetired:YES];
                    }
                    if (cpuResHeld) {
                        [st _releaseShadowReservationsForEntries:mergedCpuSyncs];
                    }
                    if (!cpuOk) {
                        commitRc = cpuErr ? (int32_t)cpuErr.code : NM_V2_ERR_BACKEND;
                        hasExistingError = YES;
                        NMV2_LOCK(self) {
                            if (!_error) _error = cpuErr ?: nm_make_error(NM_V2_ERR_BACKEND, @"deferred CPU blit failed");
                        }
                        break;
                    }
                }
            }
        }
    }
    // A failed command buffer still advances the MTLEvent / MTLSharedEvent values its segments encoded
    // (signals only ever raise the value, so segments that already signalled are unaffected). Otherwise a
    // later encodeWaitForEvent: or another client's waitUntilSignaledValue: blocks until it times out.
    if (hasExistingError && segs.count > 0) {
        NMV2_LOCK(self) {
            if (!_pendingEventSignals) _pendingEventSignals = [[NSMutableArray alloc] init];
            for (NMV2CmdSegment *seg in segs) {
                if (seg->_kind == kNMV2SegGpuBatch && seg->_signals.count > 0) {
                    [_pendingEventSignals addObjectsFromArray:seg->_signals];
                }
            }
        }
    }

    if (!hasExistingError && st && st->_dev && _batch &&
        (tailExplicitShadowSyncs.count > 0 || !tailDirectAccesses.empty())) {
        BOOL faulted = NO;
        if (![st _acquireShadowReservationsForEntries:tailExplicitShadowSyncs
                                       directAccesses:tailDirectAccesses
                                     outMergedEntries:&mergedTailShadowSyncs
                                     outDirectLeaseId:&tailDirectLeaseId
                                           outFaulted:&faulted]) {
            commitRc = NM_V2_ERR_FAULT;
            hasExistingError = YES;
            NMV2_LOCK(self) {
                if (!_error) _error = nm_make_error(NM_V2_ERR_FAULT, @"tail batch shadow BO or direct range previously faulted");
            }
        } else {
            tailReservationsHeld = (mergedTailShadowSyncs.count > 0);
            if (tailReservationsHeld) {
                NSError *prepErr = nil;
                if (![st _prepareShadowEntriesForSubmit:mergedTailShadowSyncs
                                      selfDirectLeaseId:tailDirectLeaseId
                                               outError:&prepErr]) {
                    [st _endInFlightDirectLease:tailDirectLeaseId fenceRetired:YES];
                    tailDirectLeaseId = 0ULL;
                    [st _releaseShadowReservationsForEntries:mergedTailShadowSyncs];
                    tailReservationsHeld = NO;
                    commitRc = prepErr ? (int32_t)prepErr.code : NM_V2_ERR_BACKEND;
                    hasExistingError = YES;
                    NMV2_LOCK(self) {
                        if (!_error) _error = prepErr ?: nm_make_error(commitRc, @"tail batch shadow upload failed");
                    }
                }
            }
        }
    }

    if (!hasExistingError && st && st->_dev && _batch && tailDeferredUboCopies.count > 0) {
        NSError *uboErr = nil;
        if (![self _executeDeferredUboCopies:tailDeferredUboCopies
                                 deviceState:st
                           selfDirectLeaseId:tailDirectLeaseId
                                    outError:&uboErr]) {
            if (tailDirectLeaseId != 0ULL) {
                [st _endInFlightDirectLease:tailDirectLeaseId fenceRetired:YES];
                tailDirectLeaseId = 0ULL;
            }
            if (tailReservationsHeld) {
                [st _releaseShadowReservationsForEntries:mergedTailShadowSyncs];
                tailReservationsHeld = NO;
            }
            commitRc = uboErr ? (int32_t)uboErr.code : NM_V2_ERR_BACKEND;
            hasExistingError = YES;
            NMV2_LOCK(self) {
                if (!_error) _error = uboErr ?: nm_make_error(commitRc, @"tail batch deferred UBO staging failed");
            }
        }
    }

    if (hasExistingError) {
        if (commitRc == NM_V2_OK) commitRc = NM_V2_ERR_UNSUPPORTED;
        NMV2_LOCK(self) {
            _kernelEndTime = nm_v2_uptime_sec();
            _gpuStartTime = _kernelEndTime;
            _status = MTLCommandBufferStatusError;
            [_segments removeAllObjects];
            [_curBatchShadowSyncs removeAllObjects];
            _curBatchDirectAccesses.clear();
            _curBatchDeferredUboCopies = nil;
        }
    } else if (!st || !st->_dev || !_batch) {
        commitRc = NM_V2_ERR_BACKEND;
        NMV2_LOCK(self) {
            _kernelEndTime = nm_v2_uptime_sec();
            _gpuStartTime = _kernelEndTime;
            _status = MTLCommandBufferStatusError;
            _error = nm_make_error(NM_V2_ERR_BACKEND, @"device or batch unavailable");
            [_segments removeAllObjects];
            [_curBatchShadowSyncs removeAllObjects];
            _curBatchDirectAccesses.clear();
            _curBatchDeferredUboCopies = nil;
        }
    } else {
        const NMV2RuntimeConfig *cfg = nm_v2_cfg();
        const bool sLogAllSubmits = cfg->log_all_submits;
        const bool sSyncSubmit = cfg->sync_submit;
        const double sSlowSubmitMs = cfg->log_slow_submit_ms;
        uint64_t preSeq = 0;
        if (sLogAllSubmits) {
            preSeq = st->_diagSubmitCount.load(std::memory_order_relaxed) + 1ULL;
            nm_v2_diag_logf("PRE-SUBMIT #%llu draws=%u dispatches=%u segs=%lu",
                            (unsigned long long)preSeq, _diagDrawCount, _diagDispatchCount,
                            (unsigned long)segs.count);
        }
        NMV2_LOCK(self) {
            _committingTailBatch = YES;
        }
        if (_gpuSamples) {
            const auto &r = _gpuSamples->_res;
            _gpuSamplesSealed = nm_v2_batch_barrier(_batch, 1, 1) == NM_V2_OK &&
                nm_v2_batch_write_timestamp(_batch, r.token_id, r.token_generation,
                                            r.token_kind, r.token_flags, 8) == NM_V2_OK;
        }
        BOOL tailPreFault = NO;
        commitRc = [st _commitBatchWithDirectLease:tailDirectLeaseId
                                             batch:_batch
                                          outFence:&submittedFence
                                        outFaulted:&tailPreFault];
        if (tailPreFault) {
            if (tailDirectLeaseId != 0ULL) {
                [st _endInFlightDirectLease:tailDirectLeaseId fenceRetired:YES];
                tailDirectLeaseId = 0ULL;
            }
            if (tailReservationsHeld) {
                [st _releaseShadowReservationsForEntries:mergedTailShadowSyncs];
                tailReservationsHeld = NO;
            }
            hasExistingError = YES;
        }
        const double tSched = nm_v2_uptime_sec();
        const uint64_t subNo = st->_diagSubmitCount.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
        if (commitRc != NM_V2_OK) {
            char errBuf[512];
            const char *detail = nm_v2_fetch_dev_err(st->_dev, errBuf, sizeof(errBuf));
            nm_v2_oslog_err("submit #%llu rc=%d draws=%u dispatches=%u segs=%lu detail=%s",
                            (unsigned long long)subNo, commitRc,
                            _diagDrawCount, _diagDispatchCount, (unsigned long)segs.count, detail);
            nm_v2_diag_logf("submit #%llu rc=%d fence=%llu draws=%u dispatches=%u segs=%lu detail=%s",
                            (unsigned long long)subNo, commitRc, (unsigned long long)submittedFence,
                            _diagDrawCount, _diagDispatchCount, (unsigned long)segs.count, detail);
        } else if (sLogAllSubmits || subNo <= 16ULL || (nm_v2_diag_sky_enabled() && _diagDrawCount > 2000u)) {
            nm_v2_diag_logf("submit #%llu rc=%d fence=%llu draws=%u dispatches=%u segs=%lu rp=%ux%u(mrt=%u,lay=%u)",
                            (unsigned long long)subNo, commitRc, (unsigned long long)submittedFence,
                            _diagDrawCount, _diagDispatchCount, (unsigned long)segs.count,
                            _diagLastRpW, _diagLastRpH, _diagLastRpMrt, _diagLastRpLay);
        }
        if (nm_v2_diag_trace_enabled()) {
            NSUInteger pendN = 0;
            uint32_t pIos0 = 0u;
            uint32_t pW0 = 0u, pH0 = 0u;
            NMV2_LOCK(self) {
                pendN = _presentedDrawables.count;
                NMV2PendingPresent *pp = pendN ? _presentedDrawables[0] : nil;
                NMV2Texture *pt = pp ? pp->_texture : nil;
                if (pt) {
                    pIos0 = pt->_iosurface ? IOSurfaceGetID(pt->_iosurface) : 0u;
                    pW0 = pt->_cachedWidth;
                    pH0 = pt->_cachedHeight;
                }
            }
            nm_v2_tracef("TRC submit cmd=%p #%llu rc=%d fence=%llu draws=%u disp=%u segs=%lu rp=%ux%u mrt=%u lay=%u presents=%lu p0=(ios=%u %ux%u)",
                         (__bridge void *)self, (unsigned long long)subNo, commitRc,
                         (unsigned long long)submittedFence, _diagDrawCount, _diagDispatchCount,
                         (unsigned long)segs.count, _diagLastRpW, _diagLastRpH, _diagLastRpMrt, _diagLastRpLay,
                         (unsigned long)pendN, pIos0, pW0, pH0);
        }
        if ((sSyncSubmit || sSlowSubmitMs > 0.0) &&
            commitRc == NM_V2_OK && submittedFence != 0ULL) {
            const double tWait0 = nm_v2_uptime_sec();
            const int32_t swrc = nm_v2_wait_fence(st->_dev, submittedFence, nm_v2_fence_wait_timeout_ns());
            const double waitMs = (nm_v2_uptime_sec() - tWait0) * 1000.0;
            if (sLogAllSubmits || (sSlowSubmitMs > 0.0 && waitMs >= sSlowSubmitMs)) {
                nm_v2_diag_logf("FENCE-DONE #%llu fence=%llu wrc=%d ms=%.2f draws=%u dispatches=%u segs=%lu rp=%ux%u(mrt=%u,lay=%u) cs=(%ux%u@%ux%u,pvt=%u,reg=%u)",
                                (unsigned long long)subNo, (unsigned long long)submittedFence, swrc,
                                waitMs, _diagDrawCount, _diagDispatchCount, (unsigned long)segs.count,
                                _diagLastRpW, _diagLastRpH, _diagLastRpMrt, _diagLastRpLay,
                                _diagMaxCsGridX, _diagMaxCsGridY, _diagMaxCsTpgX, _diagMaxCsTpgY,
                                _diagMaxCsPvt, _diagMaxCsRegs);
            }
        }
        NMV2_LOCK(self) {
            _committingTailBatch = NO;
            [_segments removeAllObjects];
            [_curBatchShadowSyncs removeAllObjects];
            _curBatchDirectAccesses.clear();
            _curBatchDeferredUboCopies = nil;
            _kernelEndTime = tSched;
            _gpuStartTime = tSched;
            if (commitRc != NM_V2_OK) {
                _status = MTLCommandBufferStatusError;
                _error = nm_make_error(commitRc, @"nm_v2_batch_commit failed");
            } else {
                _fenceValue = submittedFence;
                _status = MTLCommandBufferStatusScheduled;
            }
        }
    }

    // S18 F160 (PR #74 ade6b0b): a capture write (linear non-swapchain IOSurface in WindowServer / replayd) must be
    // retired before this CB reports scheduled, because the capture IOSurface goes back over IPC at scheduled time. A CB
    // that presents a drawable keeps the present path's own ordering. nm-capsync=0 turns it off.
    if (__builtin_expect(hasDirectCaptureWrite && !hasAnyPresent && commitRc == NM_V2_OK && st && st->_dev, 0)) {
        const uint64_t capFence = submittedFence ? submittedFence : lastAsyncSegFence;
        if (capFence != 0ULL) {
            (void)nm_v2_wait_fence(st->_dev, capFence, nm_v2_fence_wait_timeout_ns());
        }
    }

    // Fix one immutable callback queue per CB for both scheduled and completed phases so
    // concurrent/switched completionQueues still strictly order scheduled BEFORE completed!
    dispatch_queue_t cbQ = _queue ? ([_queue completionQueue] ?: _queue->_callbackQueue) : nil;
    BOOL needSchedDrainer = NO;
    NMV2_LOCK(self) {
        _resolvedCallbackQueue = cbQ;
        if (_scheduledHandlers.count == 0) {
            _schedHandlersSealed = YES;
            _schedDrainerActive = NO;
            _schedDispatchInFlight = NO;
        } else {
            _schedDrainerActive = YES;
            _schedDispatchInFlight = YES;
            needSchedDrainer = YES;
        }
    }
    if (needSchedDrainer) {
        [self _markSubmitDoneWithQueue:cbQ];
        [self _runScheduledDrainerOnQueue:cbQ];
    } else {
        // Fast path (99.9% of WindowServer/CA frames): zero scheduledHandlers -> mark done inline!
        [self _markScheduledHandlersDoneWithQueue:cbQ];
    }

    // #510 P0 #1 / P1 #2 / P1 #3 / P1 #7:
    // For any CB touching a shadow root (or presenting a shadowed drawable):
    //   1) Wait GPU fence, finalize shadow writebacks, release shadow reservations, end direct lease,
    //      and clear committed write counts SYNCHRONOUSLY inside `_executeCommitOnSubmitQueue` (so
    //      same-queue subsequent CBs NEVER overtake shadow writebacks and `_completionQueue` NEVER
    //      waits on `_shadowCond`).
    //   2) Dispatch `_completeWithWaitCode:` (`[drawable present]`, status, handlers) onto the serial
    //      `st->_completionQueue` so present order is strictly FIFO with preceding direct frames AND
    //      re-entrant `[drawable present]` can NEVER deadlock while holding `_submitExecuting`!
    // Non-shadowed CBs (100% of WindowServer frames!) stay on the fast async `_completionQueue` path!
    if (submittedFence == 0 && lastAsyncSegFence != 0) {
        submittedFence = lastAsyncSegFence;
    }
    const BOOL tailCommitOk = (!hasExistingError && commitRc == NM_V2_OK);
    const BOOL needSyncRetire = tailReservationsHeld || hasShadowedPresent;

    // v79: Scheduled-time CAMetalDrawable presentation on single-ring IO-coherent hardware.
    // Once nm_v2_batch_commit has enqueued the GPU commands (ending with CCU_CLEAN + CACHE_FLUSH7
    // + WAIT_MEM_WRITES + WFI) onto the single FIFO CP ring, direct (non-shadowed) drawables can
    // be handed to CoreAnimation/WindowServer immediately at Scheduled time instead of waiting
    // behind GPU completion + IRQ + _completionQueue + _presentQueue hops. WindowServer's own
    // GPU composite executes strictly after our FIFO job on the same ring, and direct DPU scanout
    // waits on native_adreno_fences before latching.
    // R5: Default to post-GPU-completion presentation (matching m2v) so high-priority 2-ring
    // preemption never lets WindowServer sample an uncompleted client drawable (eliminates
    // obs5_blur_chain_3k_bordered 42.6% DUPs). Opt-in via NATIVE_METAL_SCHEDULED_PRESENT=1.
    const NMV2RuntimeConfig *pCfg = nm_v2_cfg();
    const BOOL sScheduledPresentEnabled =
        (pCfg->scheduled_present_opt_in && !pCfg->present_cpu_sync && !pCfg->post_complete_present) ? YES : NO;
    if (tailCommitOk && !needSyncRetire && hasAnyPresent && sScheduledPresentEnabled &&
        st && st->_presentQueue &&
        st->_pendingDeferredPresents.load(std::memory_order_acquire) == 0u) {
        NSArray<NMV2PendingPresent *> *schedPresents = nil;
        NMV2_LOCK(self) {
            if (_presentedDrawables.count > 0) {
                schedPresents = [_presentedDrawables copy];
                [_presentedDrawables removeAllObjects];
            }
        }
        if (schedPresents.count > 0) {
            hasAnyPresent = NO;
            dispatch_async(st->_presentQueue, ^{
                for (NMV2PendingPresent *p in schedPresents) {
                    if (p->_drawable) {
                        if (p->_mode == kNMV2PresentAtTime &&
                            [p->_drawable respondsToSelector:@selector(presentAtTime:)]) {
                            [p->_drawable presentAtTime:p->_param];
                        } else if (p->_mode == kNMV2PresentAfterMinDuration &&
                                   [p->_drawable respondsToSelector:@selector(presentAfterMinimumDuration:)]) {
                            [p->_drawable presentAfterMinimumDuration:p->_param];
                        } else {
                            [p->_drawable present];
                        }
                    }
                }
            });
        }
    } else if (tailCommitOk && hasAnyPresent && st) {
        _countedDeferredPresent = YES;
        st->_pendingDeferredPresents.fetch_add(1u, std::memory_order_acq_rel);
    }
    if (needSyncRetire) {
        int32_t finalRc = commitRc;
        BOOL allRetired = allSubmittedFencesRetired;
        if (submittedFence != 0 && st && st->_dev) {
            const int32_t wrc = nm_v2_wait_fence(st->_dev, submittedFence, remainingWaitNs());
            const BOOL tailRetired = (wrc == NM_V2_OK);
            allRetired = (allSubmittedFencesRetired && tailRetired);
            finalRc = (wrc == NM_V2_ERR_TIMEOUT)
                ? NM_V2_ERR_TIMEOUT
                : ((commitRc != NM_V2_OK) ? commitRc : wrc);
        }
        if (tailDirectLeaseId != 0ULL && st) {
            [st _retireOrDeferDirectLease:tailDirectLeaseId
                                 waitCode:finalRc
                             fenceRetired:allRetired
                                    fence:submittedFence];
            tailDirectLeaseId = 0ULL;
        }
        if (tailReservationsHeld && st && mergedTailShadowSyncs.count > 0) {
            NSError *wbErr = nil;
            const BOOL wbOk = [st _finalizeShadowEntriesAfterRetire:mergedTailShadowSyncs
                                                           commitOk:tailCommitOk
                                                       fenceRetired:allRetired
                                                           outError:&wbErr];
            if (finalRc == NM_V2_OK && tailCommitOk && allRetired && !wbOk) {
                finalRc = wbErr ? (int32_t)wbErr.code : NM_V2_ERR_BACKEND;
                if (wbErr) {
                    NMV2_LOCK(self) {
                        if (!_error) _error = wbErr;
                    }
                }
            }
            tailReservationsHeld = NO;
        }
        NSArray<NMV2IoSurfaceShadowRoot *> *committedWrites = nil;
        uint64_t committedDirectWriteId = 0ULL;
        NMV2_LOCK(self) {
            committedWrites = _committedShadowWriteRoots;
            _committedShadowWriteRoots = nil;
            committedDirectWriteId = _committedDirectWriteId;
            _committedDirectWriteId = 0ULL;
        }
        if ((committedWrites.count > 0 || committedDirectWriteId != 0ULL) && st) {
            [st _finishCommittedShadowWrites:committedWrites
                      committedDirectWriteId:committedDirectWriteId];
        }
        if (st && st->_completionQueue) {
            [st _dispatchCompletion:^{
                [self _completeWithWaitCode:finalRc
                               fenceRetired:allRetired
                                deviceState:st
                            tailShadowSyncs:nil
                       tailReservationsHeld:NO
                               tailCommitOk:tailCommitOk
                          tailDirectLeaseId:0ULL];
            }];
        } else {
            [self _completeWithWaitCode:finalRc
                           fenceRetired:allRetired
                            deviceState:st
                        tailShadowSyncs:nil
                   tailReservationsHeld:NO
                           tailCommitOk:tailCommitOk
                      tailDirectLeaseId:0ULL];
        }
    } else if (submittedFence != 0 && st && st->_dev) {
        if (st->_completionQueue) {
            // M3-2: Enable caller-thread direct fence wait & inline completion in `waitUntilCompleted`
            // for simple, non-presenting, handler-free CBs so synchronous callers avoid the GCD
            // `_completionQueue` wakeup + `__psynch_cvwait` ping-pong (~25-35 us).
            // Fire-and-forget CBs still retire via `_completionQueue`.
            const BOOL canInline = tailCommitOk && !hasAnyPresent && tailDirectLeaseId == 0ULL &&
                                   !needSchedDrainer && _completedHandlers.empty() &&
                                   _pendingEventSignals.count == 0;
            if (canInline) {
                _directWaitFence = submittedFence;
                _directWaitCommitRc = commitRc;
                _directWaitAllRetired = allSubmittedFencesRetired;
                _directWaitTailCommitOk = tailCommitOk;
                _canInlineComplete.store(true, std::memory_order_release);
            }
            [st _dispatchCompletion:^{
                if (canInline && _completionClaimed.load(std::memory_order_acquire)) {
                    return;
                }
                const int32_t wrc = nm_v2_wait_fence(st->_dev, submittedFence, remainingWaitNs());
                if (canInline && _completionClaimed.exchange(true, std::memory_order_acq_rel)) {
                    return;
                }
                const BOOL tailRetired = (wrc == NM_V2_OK);
                const int32_t finalRc = (wrc == NM_V2_ERR_TIMEOUT)
                    ? NM_V2_ERR_TIMEOUT
                    : ((commitRc != NM_V2_OK) ? commitRc : wrc);
                [self _completeWithWaitCode:finalRc
                               fenceRetired:(allSubmittedFencesRetired && tailRetired)
                                deviceState:st
                            tailShadowSyncs:nil
                       tailReservationsHeld:NO
                               tailCommitOk:tailCommitOk
                          tailDirectLeaseId:tailDirectLeaseId];
            }];
        } else {
            const int32_t wrc = nm_v2_wait_fence(st->_dev, submittedFence, remainingWaitNs());
            const BOOL tailRetired = (wrc == NM_V2_OK);
            const int32_t finalRc = (wrc == NM_V2_ERR_TIMEOUT)
                ? NM_V2_ERR_TIMEOUT
                : ((commitRc != NM_V2_OK) ? commitRc : wrc);
            [self _completeWithWaitCode:finalRc
                           fenceRetired:(allSubmittedFencesRetired && tailRetired)
                            deviceState:st
                        tailShadowSyncs:nil
                   tailReservationsHeld:NO
                           tailCommitOk:tailCommitOk
                      tailDirectLeaseId:tailDirectLeaseId];
        }
    } else if (hasAnyPresent && st && st->_completionQueue) {
        [st _dispatchCompletion:^{
            [self _completeWithWaitCode:commitRc
                           fenceRetired:allSubmittedFencesRetired
                            deviceState:st
                        tailShadowSyncs:nil
                   tailReservationsHeld:NO
                           tailCommitOk:tailCommitOk
                      tailDirectLeaseId:tailDirectLeaseId];
        }];
    } else {
        [self _completeWithWaitCode:commitRc
                       fenceRetired:allSubmittedFencesRetired
                        deviceState:st
                    tailShadowSyncs:nil
               tailReservationsHeld:NO
                       tailCommitOk:tailCommitOk
                  tailDirectLeaseId:tailDirectLeaseId];
    }
}
// Fill the unaligned-UBO staging slices reserved while encoding with the source bytes as they are now,
// so CPU writes made after the draw was encoded but before -commit reach the GPU (Metal shared-storage
// semantics). Runs on the committing thread before the command buffer can be submitted.
- (void)_runCommitTimeUboCopies {
    NSArray<NMV2DeferredUboCopy *> *copies = nil;
    NMV2_LOCK(self) {
        if (_committedFlag) return;
        copies = _commitTimeUboCopies;
        _commitTimeUboCopies = nil;
    }
    if (copies.count == 0) return;
    NSError *err = nil;
    if (![self _executeDeferredUboCopies:copies deviceState:nm_v2_state(_device) selfDirectLeaseId:0ULL outError:&err]) {
        NMV2_LOCK(self) {
            if (!_error) _error = err ?: nm_make_error(NM_V2_ERR_BACKEND, @"commit-time UBO staging failed");
        }
    }
}
- (void)commit {
    if (_queue) {
        const NMV2RuntimeConfig *icCfg = nm_v2_cfg();
        const BOOL inlineCommitEnabled = icCfg->disable_inline_commit ? NO : YES;
        // R13 P0-4 + R3: Keep OpenGL client CBs inline by default (`flushPreprocessingCommandEncoders`
        // calls `[preCB commit]` microseconds before `flushContext` calls `[mainCB commitAndWaitUntilSubmitted]`;
        // offloading `preCB` to `_submitQueue` races `_submitExecuting`, blocking `Render thread` in
        // `__psynch_cvwait` and letting GCD workers steal Prime X3 GPU-client tracking). Any CB with waits,
        // segments, or shadow work still safely falls back to `_submitQueue` inside `_commitBuffer:preferInline:`.
        // Rollback: `NM_V2_GL_ASYNC_COMMIT=1` restores async offload for OpenGL queues.
        const BOOL sGlAsyncCommit = icCfg->gl_async_commit ? YES : NO;
        // Only predict a synchronous caller after a real wait. A burst consumes
        // the hint once, without forcing the rest of the stream onto the caller.
        // Existing explicit policies, GL and display submissions keep precedence.
        const bool adaptCompute = nm_v2_chip_is_a830_gen1() && !icCfg->inline_commit_max_ops_set;
        const uint32_t sInlineMaxOps = icCfg->inline_commit_max_ops;
        const BOOL isGlQueue = (_queue->_isOpenGLQueue || _queue->_openGLModeEnabled);
        // S18 F160 + M5-3 #4: capture writes (and skipped WindowServer frame writes) never offload async
        // and wait for submission before returning from -commit.
        BOOL hasCapWrite = NO;
        BOOL hasSkippedCapWrite = NO;
        BOOL hasPresentAtCommit = NO;
        if (__builtin_expect(_hasDirectCaptureWrite || _hasSkippedCaptureWrite, 0)) {
            NMV2_LOCK(self) {
                hasCapWrite = _hasDirectCaptureWrite;
                hasSkippedCapWrite = _hasSkippedCaptureWrite;
                hasPresentAtCommit = (_presentedDrawables.count > 0);
            }
        }
        const bool afterWait = adaptCompute &&
            _queue->_waitedForSingleDispatch.load(std::memory_order_relaxed) &&
            _queue->_waitedForSingleDispatch.exchange(false, std::memory_order_relaxed);
        const BOOL inlineSingle = afterWait && _diagDispatchCount == 1 &&
            _diagDrawCount == 0 && !_presentedDrawables.count;
        const BOOL shouldOffloadAsync =
            _hasGpuCommands && !nm_v2_is_window_server_proc() &&
            nm_ws_commit_may_offload(hasCapWrite, hasSkippedCapWrite) &&
            ((isGlQueue && sGlAsyncCommit) ||
             (!isGlQueue && !inlineSingle && (_diagDispatchCount + _diagDrawCount) >= sInlineMaxOps));
        const BOOL preferInline = inlineCommitEnabled && !shouldOffloadAsync;
        [_queue _commitBuffer:self preferInline:preferInline];
        if (__builtin_expect(nm_ws_commit_waits_for_submission(hasCapWrite, hasSkippedCapWrite,
                                                               hasPresentAtCommit, _hasShadowAtCommit), 0)) {
            [self waitUntilScheduled];   // S18 F160 / M5-3 #4: submission ordered (and GPU retired for real capture)
        }
        return;
    }
    [self _runCommitTimeUboCopies];
    [self _applyResidencySetsBeforeCommit:nil];
    [self _registerCommittedShadowWritesIfNeeded];
    [self _retainInUseSurfacesAtCommit];
    BOOL shouldRun = NO;
    NMV2_LOCK(self) {
        if (_status < MTLCommandBufferStatusCommitted) {
            _status = MTLCommandBufferStatusCommitted;
            _committedFlag = YES;
            shouldRun = YES;
        }
    }
    if (shouldRun) {
        [self _executeCommitOnSubmitQueue];
    }
}
- (void)commitAndHold {
    [self commit];
}
- (void)commitWithDeadline:(uint64_t)deadline {
    (void)deadline;
    [self commit];
}
- (BOOL)commitAndWaitUntilSubmitted {
    if (_queue) {
        [_queue _commitBuffer:self preferInline:YES];
    } else {
        [self commit];
    }
    // MTLCommandBufferSPI commitAndWaitUntilSubmitted guarantees kernel submission (`_submitDone`),
    // NOT completion of async `addScheduledHandler:` callbacks on `_callbackQueue`. Fast-path returns
    // immediately on inline submit without locking `_waitCond` or sleeping in `__psynch_cvwait`.
    if (!_submitDoneAtomic.load(std::memory_order_acquire)) {
        [self _ensureSubmittedIfOnSubmitQueue];
        [_waitCond lock];
        while (!_submitDone) {
            _waitCondWaiters += 1u;
            [_waitCond wait];
            _waitCondWaiters -= 1u;
        }
        [_waitCond unlock];
    }
    return ([self status] != MTLCommandBufferStatusError);
}
- (BOOL)commitAndWaitUntilSubmittedWithDeadline:(uint64_t)deadline {
    (void)deadline;
    return [self commitAndWaitUntilSubmitted];
}
- (BOOL)_isOccupyingCallbackQueueLocked {
    // Caller MUST hold `_waitCond`. Uses only leaf checks (TLS, dispatch_get_specific,
    // pthread_main_np, and `_resolvedCallbackQueuePtr` protected by `_waitCond`).
    if (tNMV2ActiveScheduledCB == (__bridge const void *)self ||
        tNMV2ActiveCompletedCB == (__bridge const void *)self) {
        return YES;
    }
    const void *resolvedPtr = _resolvedCallbackQueuePtr;
    if (resolvedPtr) {
        if (tNMV2ActiveCallbackQueue == resolvedPtr) return YES;
        if (dispatch_get_specific(&kNMV2CustomCompQueueKey) == resolvedPtr) return YES;
        if (resolvedPtr == (__bridge const void *)dispatch_get_main_queue() && pthread_main_np() != 0) {
            return YES;
        }
        if (_queue && resolvedPtr == (__bridge const void *)_queue->_submitQueue &&
            [_queue _isOnSubmitQueue]) {
            return YES;
        }
    }
    if (_queue && _queue->_callbackQueue &&
        tNMV2ActiveCallbackQueue == (__bridge const void *)_queue->_callbackQueue) {
        return YES;
    }
    return NO;
}
- (void)_ensureSubmittedIfOnSubmitQueue {
    NMV2CommandQueue *q = _queue;
    if (!q ||
        ![q _isOnSubmitQueue] ||
        tNMV2ActiveSubmitQueue == (__bridge const void *)q) {
        return;
    }
    for (;;) {
        [_waitCond lock];
        const BOOL done = _submitDone;
        [_waitCond unlock];
        if (done) return;

        [q->_queueCond lock];
        if ([q->_readyToSubmit containsObject:self]) {
            [q->_queueCond unlock];
            [q _takeOverReadyOnSubmitQueueUpTo:self];
            continue;
        }
        // Check again if another thread finished submitting `self` (or `self` is still behind
        // an uncommitted predecessor in `_enqueuedOrder`, waiting for another thread to commit).
        const BOOL stillTracked = (q->_currentExecutingCB == self) ||
                                  [q->_enqueuedOrder containsObject:self] ||
                                  [q->_inFlightCommitted containsObject:self];
        if (!stillTracked) {
            [q->_queueCond unlock];
            return;
        }
        q->_queueCondWaiters += 1u;
        [q->_queueCond wait];
        q->_queueCondWaiters -= 1u;
        [q->_queueCond unlock];
    }
}
- (void)waitUntilScheduled {
    if ([self status] < MTLCommandBufferStatusCommitted) {
        if (_queue) {
            [_queue _commitBuffer:self preferInline:YES];
        } else {
            [self commit];
        }
    }
    [self _ensureSubmittedIfOnSubmitQueue];
    NMV2DeviceState *st = nm_v2_state(_device);
    const BOOL onPresentQ = (st && dispatch_get_specific(&kNMV2PresentQueueKey) == (__bridge void *)st);
    [_waitCond lock];
    for (;;) {
        const BOOL reentrant = [self _isOccupyingCallbackQueueLocked];
        if ((reentrant || onPresentQ) ? _submitDone : _scheduledHandlersDone) {
            break;
        }
        _waitCondWaiters += 1u;
        [_waitCond wait];
        _waitCondWaiters -= 1u;
    }
    [_waitCond unlock];
}
- (void)waitUntilCompleted {
    if ([self status] < MTLCommandBufferStatusCommitted) {
        if (_queue) {
            [_queue _commitBuffer:self preferInline:YES];
        } else {
            [self commit];
        }
    }
    [self _ensureSubmittedIfOnSubmitQueue];
    NMV2DeviceState *st = nm_v2_state(_device);
    const BOOL onPresentQ = (st && dispatch_get_specific(&kNMV2PresentQueueKey) == (__bridge void *)st);
    // M3-2: Caller-thread direct fence wait & inline completion fast-path.
    if (!onPresentQ && st && st->_dev &&
        _canInlineComplete.load(std::memory_order_acquire) &&
        !_completionClaimed.exchange(true, std::memory_order_acq_rel)) {
        const uint64_t f = _directWaitFence;
        const int32_t cRc = _directWaitCommitRc;
        const BOOL allRet = _directWaitAllRetired;
        const BOOL tailOk = _directWaitTailCommitOk;
        const int32_t wrc = (f != 0ULL)
            ? nm_v2_wait_fence(st->_dev, f, nm_v2_fence_wait_timeout_ns())
            : NM_V2_OK;
        const BOOL tailRetired = (wrc == NM_V2_OK);
        const int32_t finalRc = (wrc == NM_V2_ERR_TIMEOUT)
            ? NM_V2_ERR_TIMEOUT
            : ((cRc != NM_V2_OK) ? cRc : wrc);
        [self _completeWithWaitCode:finalRc
                       fenceRetired:(allRet && tailRetired)
                        deviceState:st
                    tailShadowSyncs:nil
               tailReservationsHeld:NO
                       tailCommitOk:tailOk
                  tailDirectLeaseId:0ULL];
    }
    if (onPresentQ || !_completedHandlersDoneAtomic.load(std::memory_order_acquire)) {
        [_waitCond lock];
        for (;;) {
            const BOOL reentrant = [self _isOccupyingCallbackQueueLocked];
            if (onPresentQ) {
                if (_gpuFenceRetired || _completionStatePublished) {
                    break;
                }
            } else if (reentrant ? _completionStatePublished : _completedHandlersDone) {
                break;
            }
            _waitCondWaiters += 1u;
            [_waitCond wait];
            _waitCondWaiters -= 1u;
        }
        [_waitCond unlock];
    }
    if (_queue && _diagDispatchCount == 1 && _diagDrawCount == 0 &&
        nm_v2_chip_is_a830_gen1() && !onPresentQ) {
        _queue->_waitedForSingleDispatch.store(true, std::memory_order_relaxed);
    }
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    NMV2BlitCommandEncoder *enc = [[NMV2BlitCommandEncoder alloc] init];
    enc->_cmdBuf = self;
    return enc;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor {
    (void)descriptor;
    return [self blitCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)sampledBlitCommandEncoder:(void *)programInfoBuffer capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self blitCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)sampledBlitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
                                                   programInfoBuffer:(void *)programInfoBuffer
                                                            capacity:(NSUInteger)capacity {
    (void)descriptor; (void)programInfoBuffer; (void)capacity;
    return [self blitCommandEncoder];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
    return [self computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType {
    NMV2ComputeCommandEncoder *enc = [[NMV2ComputeCommandEncoder alloc] init];
    enc->_cmdBuf = self;
    enc->_dispatchType = dispatchType;
    enc->_csBindlessDirty = YES;
    if (_batch) {
        nm_v2_batch_set_compute_concurrent(_batch, dispatchType == MTLDispatchTypeConcurrent ? 1u : 0u);
    }
    return enc;
}
- (nullable id<MTLResourceStateCommandEncoder>)resourceStateCommandEncoderWithDescriptor:(MTLResourceStatePassDescriptor *)resourceStatePassDescriptor {
    (void)resourceStatePassDescriptor;
    NM_V2_NOTE_UNSUPPORTED("resourceStateCommandEncoderWithDescriptor:");
    return nil;
}
- (nullable id<MTLAccelerationStructureCommandEncoder>)accelerationStructureCommandEncoder {
    NM_V2_NOTE_UNSUPPORTED("accelerationStructureCommandEncoder");
    return nil;
}
- (id<MTLAccelerationStructureCommandEncoder>)accelerationStructureCommandEncoderWithDescriptor:(MTLAccelerationStructurePassDescriptor *)descriptor {
    (void)descriptor;
    NM_V2_NOTE_UNSUPPORTED("accelerationStructureCommandEncoderWithDescriptor:");
    return nil;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType
                                                       substreamCount:(uint32_t)substreamCount {
    (void)substreamCount;
    return [self computeCommandEncoderWithDispatchType:dispatchType];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor {
    const MTLDispatchType dt = descriptor ? descriptor.dispatchType : MTLDispatchTypeSerial;
    return [self computeCommandEncoderWithDispatchType:dt];
}
- (id<MTLComputeCommandEncoder>)sampledComputeCommandEncoderWithProgramInfoBuffer:(void *)programInfoBuffer
                                                                         capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self computeCommandEncoder];
}
- (id<MTLComputeCommandEncoder>)sampledComputeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType
                                                           programInfoBuffer:(void *)programInfoBuffer
                                                                    capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self computeCommandEncoderWithDispatchType:dispatchType];
}
- (id<MTLComputeCommandEncoder>)sampledComputeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor
                                                         programInfoBuffer:(void *)programInfoBuffer
                                                                  capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self computeCommandEncoderWithDescriptor:descriptor];
}
- (id<MTLRenderCommandEncoder>)sampledRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                       programInfoBuffer:(void *)programInfoBuffer
                                                                capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self renderCommandEncoderWithDescriptor:descriptor];
}
- (id<MTLParallelRenderCommandEncoder>)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc {
    if (!desc || !_batch) {
        NMV2_LOCK(self) {
            _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"parallelRenderCommandEncoderWithDescriptor: invalid descriptor or batch");
        }
        return nil;
    }
    NMV2ParallelRenderCommandEncoder *penc = [[NMV2ParallelRenderCommandEncoder alloc] init];
    penc->_cmdBuf = self;
    penc->_descriptor = [desc copy];
    penc->_subEncoders = [[NSMutableArray alloc] init];
    penc->_ended = NO;
    return (id<MTLParallelRenderCommandEncoder>)penc;
}
- (id<MTLParallelRenderCommandEncoder>)sampledParallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                                       programInfoBuffer:(void *)programInfoBuffer
                                                                                capacity:(NSUInteger)capacity {
    (void)programInfoBuffer; (void)capacity;
    return [self parallelRenderCommandEncoderWithDescriptor:descriptor];
}
- (id<MTLResourceStateCommandEncoder>)resourceStateCommandEncoder {
    NM_V2_NOTE_UNSUPPORTED("");
    return nil;
}
struct NMV2PassSlotLayout {
    BOOL valid = NO;
    Class arrClass = Nil;
    ptrdiff_t colorOff = 0;
    ptrdiff_t depthOff = 0;
    ptrdiff_t stencilOff = 0;
};

static const NMV2PassSlotLayout &nm_v2_pass_slot_layout(void) {
    static NMV2PassSlotLayout sLayout;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        if (nm_v2_cfg()->disable_pass_cache) return;
        @autoreleasepool {
            MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
            if (!d) return;
            MTLRenderPassColorAttachmentDescriptorArray *arr = d.colorAttachments;
            if (!arr) return;
            Class arrCls = object_getClass(arr);
            Ivar ivColors = class_getInstanceVariable(arrCls, "_color_descriptors");
            Ivar ivDepth = class_getInstanceVariable(arrCls, "_depth_descriptor");
            Ivar ivStencil = class_getInstanceVariable(arrCls, "_stencil_descriptor");
            if (!ivColors || !ivDepth || !ivStencil) return;
            const ptrdiff_t cOff = ivar_getOffset(ivColors);
            const ptrdiff_t dOff = ivar_getOffset(ivDepth);
            const ptrdiff_t sOff = ivar_getOffset(ivStencil);
            const uint8_t *base = reinterpret_cast<const uint8_t *>((__bridge const void *)arr);
            // Verify untouched slots start NULL before lazy instantiation.
            void *preSlots[10] = {};
            memcpy(preSlots, base + cOff, 8 * sizeof(void *));
            memcpy(&preSlots[8], base + dOff, sizeof(void *));
            memcpy(&preSlots[9], base + sOff, sizeof(void *));
            for (int k = 0; k < 10; ++k) {
                if (preSlots[k] != nullptr) return;
            }
            id c0 = arr[0];
            id da = d.depthAttachment;
            id sa = d.stencilAttachment;
            void *p0 = nullptr, *p1 = nullptr, *pd = nullptr, *ps = nullptr;
            memcpy(&p0, base + cOff, sizeof(void *));
            memcpy(&p1, base + cOff + sizeof(void *), sizeof(void *));
            memcpy(&pd, base + dOff, sizeof(void *));
            memcpy(&ps, base + sOff, sizeof(void *));
            if (p0 == (__bridge void *)c0 && p1 == nullptr &&
                pd == (__bridge void *)da && ps == (__bridge void *)sa) {
                sLayout.arrClass = arrCls;
                sLayout.colorOff = cOff;
                sLayout.depthOff = dOff;
                sLayout.stencilOff = sOff;
                sLayout.valid = YES;
            }
        }
    });
    return sLayout;
}

static uint32_t nm_v2_gmem_linear_preload_bpp(uint16_t nmFmt) {
    switch (nmFmt) {
        case NM_FMT_R8_UNORM: return 1u;
        case NM_FMT_RG8_UNORM:
        case NM_FMT_R16_FLOAT: return 2u;
        case NM_FMT_BGRA8_UNORM:
        case NM_FMT_BGRA8_UNORM_SRGB:
        case NM_FMT_RGBA8_UNORM:
        case NM_FMT_RGBA8_UNORM_SRGB:
        case NM_FMT_RGB10A2_UNORM:
        case NM_FMT_BGR10A2_UNORM:
        case NM_FMT_RG16_FLOAT:
        case NM_FMT_RG11B10_FLOAT: return 4u;
        case NM_FMT_RGBA16_FLOAT: return 8u;
        case NM_FMT_RGBA32_FLOAT: return 16u;
        default: return 0u;
    }
}

static NSString *const kNMV2GmemPreloadMslSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct NMV2PreloadOut { float4 pos [[position]]; };\n"
     "vertex NMV2PreloadOut nm_gmem_preload_vs(uint vid [[vertex_id]]) {\n"
     "    NMV2PreloadOut o;\n"
     "    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);\n"
     "    o.pos = float4(p, 0.0f, 1.0f);\n"
     "    return o;\n"
     "}\n"
     "struct NMV2PreloadC0 { float4 c [[color(0)]]; };\n"
     "struct NMV2PreloadC1 { float4 c [[color(1)]]; };\n"
     "struct NMV2PreloadC2 { float4 c [[color(2)]]; };\n"
     "struct NMV2PreloadC3 { float4 c [[color(3)]]; };\n"
     "struct NMV2PreloadC4 { float4 c [[color(4)]]; };\n"
     "struct NMV2PreloadC5 { float4 c [[color(5)]]; };\n"
     "struct NMV2PreloadC6 { float4 c [[color(6)]]; };\n"
     "struct NMV2PreloadC7 { float4 c [[color(7)]]; };\n"
     "fragment NMV2PreloadC0 nm_gmem_preload_fs0(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC1 nm_gmem_preload_fs1(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC2 nm_gmem_preload_fs2(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC3 nm_gmem_preload_fs3(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC4 nm_gmem_preload_fs4(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC5 nm_gmem_preload_fs5(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC6 nm_gmem_preload_fs6(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n"
     "fragment NMV2PreloadC7 nm_gmem_preload_fs7(NMV2PreloadOut in [[stage_in]], texture2d<float, access::read> tex [[texture(0)]]) { return { tex.read(uint2(in.pos.xy)) }; }\n";

static id<MTLRenderPipelineState> nm_v2_get_gmem_preload_pso(id<MTLDevice> dev,
                                                             NMV2DeviceState *st,
                                                             uint32_t slot,
                                                             MTLPixelFormat mtlFmt) {
    if (!dev || !st || slot >= 8u || mtlFmt == MTLPixelFormatInvalid) return nil;
    NSNumber *key = @((((uint64_t)slot) << 32u) | (uint64_t)mtlFmt);
    id<MTLRenderPipelineState> cached = nil;
    id<MTLLibrary> lib = nil;
    NMV2_LOCK(st) {
        cached = st->_gmemPreloadPsos ? st->_gmemPreloadPsos[key] : nil;
        lib = st->_gmemPreloadLib;
    }
    if (cached) return cached;
    if (!lib) {
        NSError *err = nil;
        lib = [dev newLibraryWithSource:kNMV2GmemPreloadMslSource options:nil error:&err];
        if (!lib) {
            nm_v2_oslog_err("gmem_preload MSL compile failed: %s",
                            err ? err.localizedDescription.UTF8String : "unknown");
            return nil;
        }
        NMV2_LOCK(st) {
            if (!st->_gmemPreloadLib) st->_gmemPreloadLib = lib;
            lib = st->_gmemPreloadLib;
        }
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"nm_gmem_preload_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:[NSString stringWithFormat:@"nm_gmem_preload_fs%u", slot]];
    if (!vs || !fs) return nil;
    MTLRenderPipelineDescriptor *pdesc = [[MTLRenderPipelineDescriptor alloc] init];
    pdesc.vertexFunction = vs;
    pdesc.fragmentFunction = fs;
    pdesc.colorAttachments[slot].pixelFormat = mtlFmt;
    pdesc.colorAttachments[slot].blendingEnabled = NO;
    pdesc.colorAttachments[slot].writeMask = MTLColorWriteMaskAll;
    NSError *perr = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pdesc error:&perr];
    if (!pso) {
        nm_v2_oslog_err("gmem_preload PSO build failed slot=%u fmt=%lu: %s",
                        slot, (unsigned long)mtlFmt, perr ? perr.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    NMV2_LOCK(st) {
        if (!st->_gmemPreloadPsos) st->_gmemPreloadPsos = [[NSMutableDictionary alloc] init];
        if (!st->_gmemPreloadPsos[key]) st->_gmemPreloadPsos[key] = pso;
        cached = st->_gmemPreloadPsos[key];
    }
    return cached;
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc {
    if (!desc || !_batch) {
        NMV2_LOCK(self) {
            _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"renderCommandEncoderWithDescriptor: invalid descriptor or batch");
        }
        return nil;
    }

    NmV2RenderPassDesc rp{};
    // Phase 3 Layer 2: default to GMEM Binning & Resolve (breaking m2v's 0% GMEM wall).
    // Rust metal-plan safely auto-downgrades individual passes to SYSMEM ONLY when genuinely
    // ineligible (real self-feedback loop, unpadded external IOSurface, or missing approval).
    // Diagnostic override: NATIVE_METAL_FORCE_SYSMEM=1.
    // iceland I76S (0045): also the A840 WindowServer default, see nm_v2_force_sysmem_decide.
    rp.render_mode = nm_v2_force_sysmem() ? NM_RENDER_MODE_SYSMEM : NM_RENDER_MODE_GMEM;
    rp.sample_count = 1;
    uint32_t passSampleCount = 0;
    uint32_t passApiSampleCount = 0;
    uint32_t resolveMask = 0u;
    NmV2RenderAttachmentDesc resolveColors[8]{};
    id passTextures[20] = {};
    NSUInteger passTextureCount = 0u;
    const uint32_t renderArrayLen = (uint32_t)desc.renderTargetArrayLength;
    const uint32_t resolveCopyLayers = renderArrayLen ? renderArrayLen : 1u;
    NMV2SingleSampleResolveCopy ssResolveCopies[10]{};
    uint32_t ssResolveCount = 0u;
    BOOL depthDirectSwapped = NO;

    const NSUInteger rtW = desc.renderTargetWidth;
    const NSUInteger rtH = desc.renderTargetHeight;
    const BOOL explicitWidth = (rtW > 0);
    const BOOL explicitHeight = (rtH > 0);
    uint32_t derivedWidth = explicitWidth ? (uint32_t)rtW : 0u;
    uint32_t derivedHeight = explicitHeight ? (uint32_t)rtH : 0u;
    NMV2Texture *colorTextures[8] = {nil, nil, nil, nil, nil, nil, nil, nil};
    NMV2Texture *resolveTextures[8] = {nil, nil, nil, nil, nil, nil, nil, nil};
    NMV2Texture *candidateResolveTextures[8] = {nil, nil, nil, nil, nil, nil, nil, nil};
    NMV2Texture *depth0Tex = nil;
    NMV2Texture *depthResolveTex = nil;
    NMV2Texture *stencil0Tex = nil;
    NMV2Texture *stencilResolveTex = nil;
    BOOL stencil0Stores = NO;
    NmV2RenderAttachmentDesc sepStencilAtt{};
    BOOL hasSepStencil = NO;
    id<MTLTexture> depthRawTex = nil;
    NSUInteger depthRawLevel = 0;
    NSUInteger depthRawSlice = 0;
    uint32_t activeColorCount = 0u;

    // Fast PassCache attachment extraction (adapted from ios-on-switch-lmao PassCache):
    // reads internal slot array directly to skip untouched NULL slots without triggering
    // lazy ObjC descriptor allocation on colorAttachments[1..7] / depth / stencil.
    const NMV2PassSlotLayout &passLayout = nm_v2_pass_slot_layout();
    MTLRenderPassColorAttachmentDescriptorArray *colorArr = desc.colorAttachments;
    const BOOL useFastSlots = passLayout.valid && colorArr && object_getClass(colorArr) == passLayout.arrClass;
    void *fastColorSlots[8] = {};
    void *fastDepthSlot = nullptr;
    void *fastStencilSlot = nullptr;
    if (useFastSlots) {
        const uint8_t *arrBase = reinterpret_cast<const uint8_t *>((__bridge const void *)colorArr);
        memcpy(fastColorSlots, arrBase + passLayout.colorOff, sizeof(fastColorSlots));
        memcpy(&fastDepthSlot, arrBase + passLayout.depthOff, sizeof(fastDepthSlot));
        memcpy(&fastStencilSlot, arrBase + passLayout.stencilOff, sizeof(fastStencilSlot));
        static std::atomic<uint64_t> sPassCacheHits{0};
        static std::atomic<uint64_t> sPassCacheSkipped{0};
        uint64_t skippedHere = (fastDepthSlot == nullptr ? 1u : 0u) + (fastStencilSlot == nullptr ? 1u : 0u);
        for (int k = 0; k < 8; ++k) {
            if (fastColorSlots[k] == nullptr) ++skippedHere;
        }
        const uint64_t hits = sPassCacheHits.fetch_add(1u, std::memory_order_relaxed) + 1u;
        const uint64_t totalSkip = sPassCacheSkipped.fetch_add(skippedHere, std::memory_order_relaxed) + skippedHere;
        if (__builtin_expect(hits == 1000u, 0)) {
            fprintf(stderr, "[NM-V2 pid=%d] PassCache active: hits=%llu skipped_empty_slots=%llu\n",
                    (int)getpid(), (unsigned long long)hits, (unsigned long long)totalSkip);
        }
    }

    // Phase 3 Layer 7: Multi-MRT (1..8) including sparse unused slots and per-MRT resolve targets!
    for (NSUInteger i = 0; i < 8; ++i) {
        MTLRenderPassColorAttachmentDescriptor *att = useFastSlots
            ? (__bridge MTLRenderPassColorAttachmentDescriptor *)fastColorSlots[i]
            : (colorArr ? colorArr[i] : nil);
        if (!att) continue;
        id<MTLTexture> texObj = att.texture;
        if (!texObj) continue;
        if (![texObj isKindOfClass:[NMV2Texture class]]) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"color attachment is not a NativeAdrenoMetalV2 texture");
            }
            return nil;
        }
        NMV2Texture *tex = (NMV2Texture *)texObj;
        nm_v2_tex_ensure_pod(tex);
        const BOOL is3dAtt = (tex->_descPodValid && tex->_cachedTexType == MTLTextureType3D);
        if (is3dAtt && (att.level > 0 || att.depthPlane > 0)) {
            const NSUInteger lw = (tex->_desc.width >> att.level) ? (tex->_desc.width >> att.level) : 1;
            const NSUInteger lh = (tex->_desc.height >> att.level) ? (tex->_desc.height >> att.level) : 1;
            const NSUInteger ld = (tex->_desc.depth >> att.level) ? (tex->_desc.depth >> att.level) : 1;
            if (att.depthPlane >= ld) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"3D color attachment depthPlane out of range");
                }
                return nil;
            }
            uint64_t lvlOff = 0;
            uint32_t lvlPitch = (uint32_t)tex->_bytesPerRow;
            if (tex->_hasMipLayout) {
                const NSUInteger absLvl = tex->_baseMipLevel + att.level;
                if (absLvl >= tex->_mipLayout.mip_levels) return nil;
                lvlOff = tex->_mipLayout.level_offset[absLvl] - tex->_mipLayout.level_offset[tex->_baseMipLevel];
                lvlPitch = tex->_mipLayout.level_pitch[absLvl];
            } else if (att.level > 0) {
                return nil;
            }
            const uint64_t sliceStride = [tex _sliceStrideForMipLevel:att.level pitch:lvlPitch height:lh];
            const uint64_t planeOff = lvlOff + (uint64_t)att.depthPlane * sliceStride;
            const uint64_t planeBytes = (sliceStride <= tex->_res.size_bytes - planeOff)
                ? sliceStride : (tex->_res.size_bytes - planeOff);
            NmV2Device *rdev = nm_v2_dev_ptr(tex->_device, tex->_backendBox);
            NmV2ResourceInfo viewInfo{};
            const uint16_t vfmt = tex->_nmPixelFormat ? tex->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)tex->_desc.pixelFormat);
            if (!rdev || nm_v2_resource_create_view_with_layout(
                    rdev, tex->_res.token_id, tex->_res.token_generation, tex->_res.token_kind, tex->_res.token_flags,
                    NM_RES_TEXTURE_VIEW, tex->_layout, planeOff, planeBytes,
                    vfmt, (uint32_t)lw, (uint32_t)lh, lvlPitch, &viewInfo) != NM_V2_OK) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"3D color attachment depthPlane sub-view failed");
                }
                return nil;
            }
            MTLTextureDescriptor *vdesc = [tex->_desc copy];
            vdesc.textureType = MTLTextureType2D;
            vdesc.width = lw;
            vdesc.height = lh;
            vdesc.depth = 1;
            vdesc.mipmapLevelCount = 1;
            vdesc.arrayLength = 1;
            NMV2Texture *subTex = [[NMV2Texture alloc] init];
            subTex->_device = tex->_device;
            subTex->_backendBox = tex->_backendBox;
            subTex->_parentTexture = tex;
            subTex->_res = viewInfo;
            subTex->_desc = vdesc;
            subTex->_bytesPerRow = lvlPitch;
            subTex->_bytesPerImage = (NSUInteger)planeBytes;
            subTex->_layerSizeBytes = 0;
            subTex->_nmPixelFormat = vfmt;
            subTex->_layout = tex->_layout;
            subTex->_hwSampleCount = nm_v2_tex_hw_sample_count(tex);
            memcpy(subTex->_swizzle, tex->_swizzle, sizeof(subTex->_swizzle));
            tex = subTex;
        } else if (att.level > 0 || att.slice > 0) {
            id<MTLTexture> subTex = [tex newTextureViewWithPixelFormat:tex.pixelFormat
                                                           textureType:MTLTextureType2D
                                                                levels:NSMakeRange(att.level, 1)
                                                                slices:NSMakeRange(att.slice, 1)];
            if (![subTex isKindOfClass:[NMV2Texture class]]) {
                if (nm_v2_diag_sky_enabled()) {
                    nm_v2_diag_logf("SKY-DIAG rp.subTex NIL type=%lu fmt=%u %lux%lu lvl=%lu slc=%lu lay=%u",
                                    (unsigned long)tex->_desc.textureType, (unsigned)tex->_nmPixelFormat,
                                    (unsigned long)tex->_desc.width, (unsigned long)tex->_desc.height,
                                    (unsigned long)att.level, (unsigned long)att.slice, (unsigned)tex->_layout);
                }
                NMV2_LOCK(self) {
                    _error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        @"color attachment mip level/slice sub-view targeting failed or is unsupported for this layout");
                }
                return nil;
            }
            tex = (NMV2Texture *)subTex;
        }
        if (tex->_res.token_id == 0) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"color attachment texture lacks backing BO");
            }
            return nil;
        }
        if (tex->_gpuReadOnly || tex->_isImmutableGpuRo) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"color attachment texture is GPU read-only");
            }
            return nil;
        }
        nm_v2_tex_ensure_pod(tex);
        const uint32_t apiSamples = tex->_descPodValid
            ? (uint32_t)tex->_cachedSampleCount
            : (tex->_desc.sampleCount ? (uint32_t)tex->_desc.sampleCount : 1u);
        if (!nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(tex->_device), tex->_nmPixelFormat, apiSamples)) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"color attachment MSAA sampleCount only supports 1, 2, or 4 on Adreno 740");
            }
            return nil;
        }
        const uint32_t cSamples = nm_v2_tex_hw_sample_count(tex);
        if (passApiSampleCount != 0u && apiSamples != passApiSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"all color attachments must share the same MSAA sampleCount");
            }
            return nil;
        }
        if (passSampleCount != 0u && cSamples != passSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"all color attachments must share the same hardware MSAA sampleCount");
            }
            return nil;
        }
        passApiSampleCount = apiSamples;
        passSampleCount = cSamples;
        const BOOL singleSampleLowered = (apiSamples > 1u && cSamples == 1u);
        uint32_t cStore = 0;
        const MTLStoreAction attStore = att.storeAction;
        if (attStore == MTLStoreActionUnknown) {
            cStore = (tex->_descPodValid && tex->_cachedStorageMode == MTLStorageModeMemoryless)
                ? NM_STORE_ACTION_DONT_CARE
                : NM_STORE_ACTION_STORE;
        } else if (!nm_v2_map_store_action(attStore, &cStore)) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"unsupported color attachment MTLStoreAction");
            }
            return nil;
        }
        const BOOL wantsResolve =
            (cStore == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
             cStore == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE);
        const BOOL deferredResolveCandidate =
            (!wantsResolve && att.storeAction == MTLStoreActionUnknown &&
             att.resolveTexture != nil && apiSamples > 1u);
        const BOOL optionalResolveCandidate =
            (!wantsResolve && !deferredResolveCandidate &&
             att.resolveTexture != nil && apiSamples > 1u);
        if (wantsResolve || deferredResolveCandidate || optionalResolveCandidate) {
            const BOOL strictResolveCheck = (wantsResolve || deferredResolveCandidate);
            if (wantsResolve && apiSamples <= 1u) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                           @"MultisampleResolve storeAction requires MSAA sampleCount > 1");
                }
                return nil;
            }
            NMV2Texture *rtex = nil;
            if (!att.resolveTexture || ![att.resolveTexture isKindOfClass:[NMV2Texture class]]) {
                if (strictResolveCheck) {
                    NMV2_LOCK(self) {
                        _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                               @"MultisampleResolve requires a valid NativeAdrenoMetalV2 resolveTexture");
                    }
                    return nil;
                }
            } else {
                rtex = (NMV2Texture *)att.resolveTexture;
                if (singleSampleLowered && att.resolveDepthPlane > 0) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"single-sample color resolveDepthPlane > 0 is unsupported"); }
                        return nil;
                    }
                    rtex = nil;
                } else if (att.resolveLevel > 0 || att.resolveSlice > 0) {
                    const NSUInteger viewSlices = (resolveCopyLayers > 1u) ? (NSUInteger)resolveCopyLayers : 1u;
                    const MTLTextureType viewType = (viewSlices > 1u) ? MTLTextureType2DArray : MTLTextureType2D;
                    const NSUInteger totalRSlices = nm_v2_total_slices_for_desc(rtex->_desc);
                    id<MTLTexture> subR =
                        (att.resolveSlice <= totalRSlices && viewSlices <= totalRSlices - att.resolveSlice)
                            ? [rtex newTextureViewWithPixelFormat:rtex.pixelFormat
                                                      textureType:viewType
                                                           levels:NSMakeRange(att.resolveLevel, 1)
                                                           slices:NSMakeRange(att.resolveSlice, viewSlices)]
                            : nil;
                    if (![subR isKindOfClass:[NMV2Texture class]]) {
                        if (strictResolveCheck) {
                            NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"resolveTexture level/slice sub-view targeting failed"); }
                            return nil;
                        }
                        rtex = nil;
                    } else {
                        rtex = (NMV2Texture *)subR;
                    }
                }
            }
            if (rtex) {
                const uint32_t rSamples = rtex->_desc.sampleCount ? (uint32_t)rtex->_desc.sampleCount : 1u;
                if (rtex->_res.token_id == 0 || rSamples != 1u) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"resolveTexture must be a 1x non-MSAA texture with backing BO"); }
                        return nil;
                    }
                    rtex = nil;
                } else if (rtex->_gpuReadOnly || rtex->_isImmutableGpuRo) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"resolveTexture is GPU read-only"); }
                        return nil;
                    }
                    rtex = nil;
                } else if (rtex == tex || rtex->_res.token_id == tex->_res.token_id) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"resolveTexture must not alias multisample color attachment"); }
                        return nil;
                    }
                    rtex = nil;
                } else if (rtex->_nmPixelFormat != tex->_nmPixelFormat) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"resolveTexture pixelFormat must match color attachment pixelFormat"); }
                        return nil;
                    }
                    rtex = nil;
                } else if (rtex->_desc.width < tex->_desc.width || rtex->_desc.height < tex->_desc.height) {
                    if (strictResolveCheck) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"resolveTexture dimensions must cover color attachment dimensions"); }
                        return nil;
                    }
                    rtex = nil;
                }
            }
            if (rtex) {
                candidateResolveTextures[i] = rtex;
                if (passTextureCount < 20u) passTextures[passTextureCount++] = rtex;
                if (singleSampleLowered) {
                    const BOOL exactDimsMatch =
                        (rtex->_desc.width == tex->_desc.width && rtex->_desc.height == tex->_desc.height);
                    if (wantsResolve && att.loadAction != MTLLoadActionLoad &&
                        att.storeAction == MTLStoreActionMultisampleResolve && exactDimsMatch) {
                        // Direct-render straight into 1x resolveTexture when MSAA source is discarded.
                        tex = rtex;
                        cStore = NM_STORE_ACTION_STORE;
                    } else if (ssResolveCount < 10u) {
                        const BOOL activeCopy = (wantsResolve || deferredResolveCandidate);
                        if (activeCopy) {
                            cStore = NM_STORE_ACTION_STORE;
                        }
                        ssResolveCopies[ssResolveCount++] = NMV2SingleSampleResolveCopy{
                            tex, rtex, (uint32_t)tex->_desc.width, (uint32_t)tex->_desc.height,
                            resolveCopyLayers, (uint8_t)i, 0u, activeCopy
                        };
                    }
                } else if (wantsResolve) {
                    resolveColors[i].token_id = rtex->_res.token_id;
                    resolveColors[i].token_generation = rtex->_res.token_generation;
                    resolveColors[i].token_kind = rtex->_res.token_kind;
                    resolveColors[i].token_flags = rtex->_res.token_flags;
                    resolveColors[i].load_action = NM_LOAD_ACTION_DONT_CARE;
                    resolveColors[i].store_action = NM_STORE_ACTION_STORE;
                    resolveMask |= (1u << (uint32_t)i);
                    resolveTextures[i] = rtex;
                }
            }
        }
        if (!explicitWidth) {
            const uint32_t w = tex->_descPodValid ? tex->_cachedWidth : (uint32_t)tex->_desc.width;
            derivedWidth = (derivedWidth == 0u || w < derivedWidth) ? w : derivedWidth;
        }
        if (!explicitHeight) {
            const uint32_t h = tex->_descPodValid ? tex->_cachedHeight : (uint32_t)tex->_desc.height;
            derivedHeight = (derivedHeight == 0u || h < derivedHeight) ? h : derivedHeight;
        }

        NmV2RenderAttachmentDesc &dst = rp.colors[i];
        dst.token_id = tex->_res.token_id;
        dst.token_generation = tex->_res.token_generation;
        dst.token_kind = tex->_res.token_kind;
        dst.token_flags = tex->_res.token_flags;
        const MTLLoadAction cLoadAction = att.loadAction;
        dst.load_action = nm_v2_map_load_action(cLoadAction);
        dst.store_action = cStore;
        if (cLoadAction == MTLLoadActionClear) {
            const MTLClearColor cc = att.clearColor;
            const uint16_t cFmt = tex->_nmPixelFormat;
            if (nm_v2_is_xr10_format(cFmt)) {
                const bool words = cFmt == NM_FMT_BGRA10_XR_UNORM || cFmt == NM_FMT_BGRA10_XR_SRGB;
                const bool srgb = cFmt == NM_FMT_BGRA10_XR_SRGB || cFmt == NM_FMT_BGR10_XR_SRGB;
                const double channels[] = {cc.red, cc.green, cc.blue, cc.alpha};
                for (unsigned c = 0; c < 4; ++c) {
                    const unsigned lane = words && c < 3 ? 2 - c : c;
                    const auto code = nm_xr_encode(channels[c], srgb && c < 3);
                    dst.clear_value[lane] = nm_v2_pack_clear_channel(cFmt,
                        words ? (code << 6) / 65535.0 : c == 3 ? 1.0 : code / 1023.0);
                }
            } else {
                dst.clear_value[0] = nm_v2_pack_clear_channel(cFmt, cc.red);
                dst.clear_value[1] = nm_v2_pack_clear_channel(cFmt, cc.green);
                dst.clear_value[2] = nm_v2_pack_clear_channel(cFmt, cc.blue);
                dst.clear_value[3] = nm_v2_pack_clear_channel(cFmt, cc.alpha);
            }
        }
        rp.color_count = (uint32_t)(i + 1u);
        activeColorCount += 1u;
        colorTextures[i] = tex;
        if (passTextureCount < 20u) passTextures[passTextureCount++] = tex;
    }

    MTLRenderPassDepthAttachmentDescriptor *depthAtt = useFastSlots
        ? (__bridge MTLRenderPassDepthAttachmentDescriptor *)fastDepthSlot
        : desc.depthAttachment;
    if (depthAtt && depthAtt.texture) {
        if (![depthAtt.texture isKindOfClass:[NMV2Texture class]]) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"depth attachment is not a NativeAdrenoMetalV2 texture");
            }
            return nil;
        }
        NMV2Texture *dtex = (NMV2Texture *)depthAtt.texture;
        depthRawTex = depthAtt.texture;
        depthRawLevel = depthAtt.level;
        depthRawSlice = depthAtt.slice;
        if (depthAtt.level > 0 || depthAtt.slice > 0) {
            id<MTLTexture> subD = [dtex newTextureViewWithPixelFormat:dtex.pixelFormat
                                                          textureType:MTLTextureType2D
                                                               levels:NSMakeRange(depthAtt.level, 1)
                                                               slices:NSMakeRange(depthAtt.slice, 1)];
            if (![subD isKindOfClass:[NMV2Texture class]]) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        @"depth attachment mip level/slice sub-view targeting failed or is unsupported for tiled/UBWC depth");
                }
                return nil;
            }
            dtex = (NMV2Texture *)subD;
        }
        if (dtex->_res.token_id == 0) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"depth attachment texture lacks backing BO");
            }
            return nil;
        }
        if (dtex->_gpuReadOnly || dtex->_isImmutableGpuRo) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"depth attachment texture is GPU read-only");
            }
            return nil;
        }
        if (dtex->_nmPixelFormat == NM_FMT_STENCIL8) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"MTLPixelFormatStencil8 cannot be used as depthAttachment");
            }
            return nil;
        }
        const uint32_t dApiSamples = dtex->_desc.sampleCount ? (uint32_t)dtex->_desc.sampleCount : 1u;
        if (!nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(dtex->_device), dtex->_nmPixelFormat, dApiSamples)) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"depth attachment MSAA sampleCount only supports 1, 2, or 4 on Adreno 740");
            }
            return nil;
        }
        const uint32_t dSamples = nm_v2_tex_hw_sample_count(dtex);
        if (passApiSampleCount != 0u && dApiSamples != passApiSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"depth attachment sampleCount must match color attachment sampleCount");
            }
            return nil;
        }
        if (passSampleCount != 0u && dSamples != passSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"depth attachment hardware sampleCount must match color attachment sampleCount");
            }
            return nil;
        }
        passApiSampleCount = dApiSamples;
        passSampleCount = dSamples;
        const BOOL dSingleLowered = (dApiSamples > 1u && dSamples == 1u);
        uint32_t dStore = 0;
        if (depthAtt.resolveTexture != nil) {
            if (depthAtt.depthResolveFilter != MTLMultisampleDepthResolveFilterSample0) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                           @"MSAA depth resolve filter other than Sample0 is unsupported");
                }
                return nil;
            }
            const BOOL dRealMsaaResolve =
                (!dSingleLowered && dSamples > 1u &&
                 dtex->_desc.storageMode != MTLStorageModeMemoryless &&
                 (dtex->_layout == NM_LAYOUT_TILED_6_3 || dtex->_layout == NM_LAYOUT_UBWC_4) &&
                 (dtex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT ||
                  dtex->_nmPixelFormat == NM_FMT_DEPTH16_UNORM ||
                  dtex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8));
            if (!dSingleLowered && !dRealMsaaResolve) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                           @"MSAA depth resolveTexture is not yet supported");
                }
                return nil;
            }
            if (![depthAtt.resolveTexture isKindOfClass:[NMV2Texture class]]) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"depth resolveTexture is not a NativeAdrenoMetalV2 texture");
                }
                return nil;
            }
            if (depthAtt.resolveDepthPlane > 0) {
                NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"single-sample depth resolveDepthPlane > 0 is unsupported"); }
                return nil;
            }
            NMV2Texture *drtex = (NMV2Texture *)depthAtt.resolveTexture;
            if (depthAtt.resolveLevel > 0 || depthAtt.resolveSlice > 0) {
                const NSUInteger viewSlices = (resolveCopyLayers > 1u) ? (NSUInteger)resolveCopyLayers : 1u;
                const MTLTextureType viewType = (viewSlices > 1u) ? MTLTextureType2DArray : MTLTextureType2D;
                const NSUInteger totalRSlices = nm_v2_total_slices_for_desc(drtex->_desc);
                id<MTLTexture> subDR =
                    (depthAtt.resolveSlice <= totalRSlices && viewSlices <= totalRSlices - depthAtt.resolveSlice)
                        ? [drtex newTextureViewWithPixelFormat:drtex.pixelFormat
                                                   textureType:viewType
                                                        levels:NSMakeRange(depthAtt.resolveLevel, 1)
                                                        slices:NSMakeRange(depthAtt.resolveSlice, viewSlices)]
                        : nil;
                if (![subDR isKindOfClass:[NMV2Texture class]]) {
                    NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"depth resolveTexture level/slice sub-view failed"); }
                    return nil;
                }
                drtex = (NMV2Texture *)subDR;
            }
            const uint32_t drSamples = drtex->_desc.sampleCount ? (uint32_t)drtex->_desc.sampleCount : 1u;
            if (drtex->_res.token_id == 0 || drSamples != 1u || drtex->_gpuReadOnly || drtex->_isImmutableGpuRo ||
                drtex == dtex || drtex->_res.token_id == dtex->_res.token_id ||
                drtex->_nmPixelFormat != dtex->_nmPixelFormat ||
                drtex->_desc.width != dtex->_desc.width || drtex->_desc.height != dtex->_desc.height ||
                (dtex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
                 (dtex->_layout != NM_LAYOUT_TILED_6_3 || drtex->_layout != NM_LAYOUT_TILED_6_3)) ||
                (dRealMsaaResolve && drtex->_layout != NM_LAYOUT_TILED_6_3 && drtex->_layout != NM_LAYOUT_UBWC_4)) {
                NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid depth resolveTexture"); }
                return nil;
            }
            depthResolveTex = drtex;
            if (passTextureCount < 20u) passTextures[passTextureCount++] = depthResolveTex;
            const BOOL dWantsResolve =
                (depthAtt.storeAction == MTLStoreActionMultisampleResolve ||
                 depthAtt.storeAction == MTLStoreActionStoreAndMultisampleResolve);
            const BOOL dDeferredResolve = (depthAtt.storeAction == MTLStoreActionUnknown);
            MTLRenderPassStencilAttachmentDescriptor *stCheck = desc.stencilAttachment;
            const BOOL sharedWithStencil =
                (stCheck && stCheck.texture == depthRawTex &&
                 stCheck.level == depthRawLevel && stCheck.slice == depthRawSlice);
            const BOOL stencilAllowsDirectSwap =
                !sharedWithStencil ||
                (stCheck.resolveTexture == depthAtt.resolveTexture &&
                 stCheck.resolveLevel == depthAtt.resolveLevel &&
                 stCheck.resolveSlice == depthAtt.resolveSlice &&
                 stCheck.resolveDepthPlane == 0 &&
                 stCheck.loadAction != MTLLoadActionLoad &&
                 stCheck.storeAction == MTLStoreActionMultisampleResolve);
            const BOOL dExactDims =
                (drtex->_desc.width == dtex->_desc.width && drtex->_desc.height == dtex->_desc.height);
            if (dSingleLowered &&
                depthAtt.storeAction == MTLStoreActionMultisampleResolve &&
                depthAtt.loadAction != MTLLoadActionLoad && dExactDims && stencilAllowsDirectSwap &&
                (drtex->_layout == NM_LAYOUT_TILED_6_3 || drtex->_layout == NM_LAYOUT_UBWC_4)) {
                dtex = drtex;
                dStore = NM_STORE_ACTION_STORE;
                depthDirectSwapped = YES;
            } else {
                if (dWantsResolve || dDeferredResolve) {
                    dStore = NM_STORE_ACTION_STORE;
                } else if (!nm_v2_map_store_action(depthAtt.storeAction, &dStore)) {
                    NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unsupported depth attachment MTLStoreAction"); }
                    return nil;
                }
                if (ssResolveCount < 10u) {
                    ssResolveCopies[ssResolveCount++] = NMV2SingleSampleResolveCopy{
                        dtex, depthResolveTex, (uint32_t)dtex->_desc.width, (uint32_t)dtex->_desc.height,
                        resolveCopyLayers, 8u, 1u, (dWantsResolve || dDeferredResolve)
                    };
                }
            }
        } else if (depthAtt.storeAction == MTLStoreActionUnknown) {
            dStore = (dtex->_desc && dtex->_desc.storageMode == MTLStorageModeMemoryless)
                ? NM_STORE_ACTION_DONT_CARE
                : NM_STORE_ACTION_STORE;
        } else if (!nm_v2_map_store_action(depthAtt.storeAction, &dStore) ||
                   dStore == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
                   dStore == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"unsupported depth attachment MTLStoreAction (e.g. MultisampleResolve)");
            }
            return nil;
        }
        if (!explicitWidth) {
            const uint32_t w = (uint32_t)dtex->_desc.width;
            derivedWidth = (derivedWidth == 0u || w < derivedWidth) ? w : derivedWidth;
        }
        if (!explicitHeight) {
            const uint32_t h = (uint32_t)dtex->_desc.height;
            derivedHeight = (derivedHeight == 0u || h < derivedHeight) ? h : derivedHeight;
        }
        rp.has_depth_stencil = 1;
        rp.depth_stencil.token_id = dtex->_res.token_id;
        rp.depth_stencil.token_generation = dtex->_res.token_generation;
        rp.depth_stencil.token_kind = dtex->_res.token_kind;
        rp.depth_stencil.token_flags = dtex->_res.token_flags;
        rp.depth_stencil.load_action = nm_v2_map_load_action(depthAtt.loadAction);
        rp.depth_stencil.store_action = dStore;
        rp.depth_stencil.clear_value[0] = nm_v2_f32_bits(depthAtt.clearDepth);
        depth0Tex = dtex;
        if (passTextureCount < 20u) passTextures[passTextureCount++] = dtex;
    }

    // Stage B Run #8: Support BOTH standalone MTLPixelFormatStencil8 (253) (RenderBox / WidgetKit /
    // NotificationCenter / ControlCenter) AND persistent TILE6_3 Depth32Float_Stencil8 (260) in both
    // GMEM (transient & DDR LOAD/STORE) and SYSMEM. Reject mismatched separate depth+stencil textures
    // or non-TILE6_3 stencil DDR I/O honestly per Contract 7.
    MTLRenderPassStencilAttachmentDescriptor *stencilAtt = useFastSlots
        ? (__bridge MTLRenderPassStencilAttachmentDescriptor *)fastStencilSlot
        : desc.stencilAttachment;
    if (stencilAtt && stencilAtt.texture) {
        if (![stencilAtt.texture isKindOfClass:[NMV2Texture class]]) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"stencil attachment is not a NativeAdrenoMetalV2 texture");
            }
            return nil;
        }
        NMV2Texture *stex = (NMV2Texture *)stencilAtt.texture;
        if (stencilAtt.level > 0 || stencilAtt.slice > 0) {
            id<MTLTexture> subS = [stex newTextureViewWithPixelFormat:stex.pixelFormat
                                                          textureType:MTLTextureType2D
                                                               levels:NSMakeRange(stencilAtt.level, 1)
                                                               slices:NSMakeRange(stencilAtt.slice, 1)];
            if (![subS isKindOfClass:[NMV2Texture class]]) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        @"stencil attachment mip level/slice sub-view targeting failed or is unsupported");
                }
                return nil;
            }
            stex = (NMV2Texture *)subS;
        }
        if (stex->_res.token_id == 0) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"stencil attachment texture lacks backing BO");
            }
            return nil;
        }
        if (stex->_gpuReadOnly || stex->_isImmutableGpuRo) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"stencil attachment texture is GPU read-only");
            }
            return nil;
        }
        const uint32_t sApiSamples = stex->_desc.sampleCount ? (uint32_t)stex->_desc.sampleCount : 1u;
        if (!nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(stex->_device), stex->_nmPixelFormat, sApiSamples)) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"stencil attachment MSAA sampleCount only supports 1, 2, or 4 on Adreno 740");
            }
            return nil;
        }
        const uint32_t sSamples = nm_v2_tex_hw_sample_count(stex);
        if (passApiSampleCount != 0u && sApiSamples != passApiSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"stencil attachment sampleCount must match render pass sampleCount");
            }
            return nil;
        }
        if (passSampleCount != 0u && sSamples != passSampleCount) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                       @"stencil attachment hardware sampleCount must match render pass sampleCount");
            }
            return nil;
        }
        passApiSampleCount = sApiSamples;
        passSampleCount = sSamples;
        const BOOL sSingleLowered = (sApiSamples > 1u && sSamples == 1u);
        uint32_t sStore = 0;
        if (stencilAtt.resolveTexture != nil) {
            const BOOL sRealMsaaResolve =
                (!sSingleLowered && sSamples > 1u &&
                 stex->_desc.storageMode != MTLStorageModeMemoryless &&
                 stex->_layout == NM_LAYOUT_TILED_6_3 &&
                 (stex->_nmPixelFormat == NM_FMT_STENCIL8 ||
                  stex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8));
            if (!sSingleLowered && !sRealMsaaResolve) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                           @"MSAA stencil resolveTexture is not yet supported");
                }
                return nil;
            }
            if (depthDirectSwapped && depth0Tex != nil &&
                stencilAtt.texture == depthRawTex && stencilAtt.level == depthRawLevel &&
                stencilAtt.slice == depthRawSlice) {
                sStore = NM_STORE_ACTION_STORE;
            } else {
                if (![stencilAtt.resolveTexture isKindOfClass:[NMV2Texture class]]) {
                    NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"stencil resolveTexture is not a NativeAdrenoMetalV2 texture"); }
                    return nil;
                }
                if (stencilAtt.resolveDepthPlane > 0) {
                    NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"single-sample stencil resolveDepthPlane > 0 is unsupported"); }
                    return nil;
                }
                NMV2Texture *srtex = (NMV2Texture *)stencilAtt.resolveTexture;
                if (stencilAtt.resolveLevel > 0 || stencilAtt.resolveSlice > 0) {
                    const NSUInteger viewSlices = (resolveCopyLayers > 1u) ? (NSUInteger)resolveCopyLayers : 1u;
                    const MTLTextureType viewType = (viewSlices > 1u) ? MTLTextureType2DArray : MTLTextureType2D;
                    const NSUInteger totalRSlices = nm_v2_total_slices_for_desc(srtex->_desc);
                    id<MTLTexture> subSR =
                        (stencilAtt.resolveSlice <= totalRSlices && viewSlices <= totalRSlices - stencilAtt.resolveSlice)
                            ? [srtex newTextureViewWithPixelFormat:srtex.pixelFormat
                                                       textureType:viewType
                                                            levels:NSMakeRange(stencilAtt.resolveLevel, 1)
                                                            slices:NSMakeRange(stencilAtt.resolveSlice, viewSlices)]
                            : nil;
                    if (![subSR isKindOfClass:[NMV2Texture class]]) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"stencil resolveTexture level/slice sub-view failed"); }
                        return nil;
                    }
                    srtex = (NMV2Texture *)subSR;
                }
                const uint32_t srSamples = srtex->_desc.sampleCount ? (uint32_t)srtex->_desc.sampleCount : 1u;
                if (srtex->_res.token_id == 0 || srSamples != 1u || srtex->_gpuReadOnly || srtex->_isImmutableGpuRo ||
                    srtex == stex || srtex->_res.token_id == stex->_res.token_id ||
                    srtex->_nmPixelFormat != stex->_nmPixelFormat ||
                    srtex->_desc.width != stex->_desc.width || srtex->_desc.height != stex->_desc.height ||
                    (stex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
                     (stex->_layout != NM_LAYOUT_TILED_6_3 || srtex->_layout != NM_LAYOUT_TILED_6_3)) ||
                    (sRealMsaaResolve && srtex->_layout != NM_LAYOUT_TILED_6_3)) {
                    NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid stencil resolveTexture"); }
                    return nil;
                }
                stencilResolveTex = srtex;
                if (passTextureCount < 20u) passTextures[passTextureCount++] = stencilResolveTex;
                const BOOL sWantsResolve =
                    (stencilAtt.storeAction == MTLStoreActionMultisampleResolve ||
                     stencilAtt.storeAction == MTLStoreActionStoreAndMultisampleResolve);
                const BOOL sDeferredResolve = (stencilAtt.storeAction == MTLStoreActionUnknown);
                const BOOL sExactDims =
                    (srtex->_desc.width == stex->_desc.width && srtex->_desc.height == stex->_desc.height);
                if (sSingleLowered && depth0Tex == nil &&
                    stencilAtt.storeAction == MTLStoreActionMultisampleResolve &&
                    stencilAtt.loadAction != MTLLoadActionLoad && sExactDims &&
                    srtex->_layout == NM_LAYOUT_TILED_6_3) {
                    stex = srtex;
                    sStore = NM_STORE_ACTION_STORE;
                } else {
                    if (sWantsResolve || sDeferredResolve) {
                        sStore = NM_STORE_ACTION_STORE;
                    } else if (!nm_v2_map_store_action(stencilAtt.storeAction, &sStore)) {
                        NMV2_LOCK(self) { _error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unsupported stencil attachment MTLStoreAction"); }
                        return nil;
                    }
                    if (ssResolveCount < 10u) {
                        ssResolveCopies[ssResolveCount++] = NMV2SingleSampleResolveCopy{
                            stex, stencilResolveTex, (uint32_t)stex->_desc.width, (uint32_t)stex->_desc.height,
                            resolveCopyLayers, 9u, 2u, (sWantsResolve || sDeferredResolve)
                        };
                    }
                }
            }
        } else if (stencilAtt.storeAction == MTLStoreActionUnknown) {
            sStore = (stex->_desc && stex->_desc.storageMode == MTLStorageModeMemoryless)
                ? NM_STORE_ACTION_DONT_CARE
                : NM_STORE_ACTION_STORE;
        } else if (!nm_v2_map_store_action(stencilAtt.storeAction, &sStore) ||
                   sStore == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
                   sStore == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"unsupported stencil attachment MTLStoreAction");
            }
            return nil;
        }
        const uint32_t sLoad = nm_v2_map_load_action(stencilAtt.loadAction);
        if (depth0Tex != nil) {
            // Pass D1/D2 P1: Compare raw texture/level/slice identity so non-zero mip/slice subviews match!
            // Also collapse an X32_Stencil8 plane view of the same Depth32Float_Stencil8 parent texture.
            const BOOL sameCombinedDS =
                (depth0Tex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) &&
                (((stencilAtt.texture == depthRawTex) &&
                  (stencilAtt.level == depthRawLevel) &&
                  (stencilAtt.slice == depthRawSlice)) ||
                 (stex->_parentTexture == depthRawTex &&
                  stex->_nmPixelFormat == NM_FMT_STENCIL8 &&
                  (stex->_parentRelativeLevel + stencilAtt.level) == depthRawLevel &&
                  (stex->_parentRelativeSlice + stencilAtt.slice) == depthRawSlice &&
                  stex->_desc.width == depth0Tex->_desc.width &&
                  stex->_desc.height == depth0Tex->_desc.height));
            // Depth24Stencil8 combined attachment: same texture (or its X24_Stencil8 view) on both
            // slots; the packed plane carries depth+stencil together (no separate stencil plane).
            const BOOL sameCombinedD24S8 =
                (depth0Tex->_nmPixelFormat == NM_FMT_DEPTH24_STENCIL8) &&
                (((stencilAtt.texture == depthRawTex) &&
                  (stencilAtt.level == depthRawLevel) &&
                  (stencilAtt.slice == depthRawSlice)) ||
                 (stex->_parentTexture == depthRawTex &&
                  stex->_nmPixelFormat == NM_FMT_X24S8_UINT &&
                  (stex->_parentRelativeLevel + stencilAtt.level) == depthRawLevel &&
                  (stex->_parentRelativeSlice + stencilAtt.slice) == depthRawSlice &&
                  stex->_desc.width == depth0Tex->_desc.width &&
                  stex->_desc.height == depth0Tex->_desc.height));
            if (sameCombinedDS || sameCombinedD24S8) {
                const BOOL dsNeedsIo =
                    (rp.render_mode == NM_RENDER_MODE_SYSMEM ||
                     sLoad == NM_LOAD_ACTION_LOAD || sStore == NM_STORE_ACTION_STORE ||
                     rp.depth_stencil.load_action == NM_LOAD_ACTION_LOAD ||
                     rp.depth_stencil.store_action == NM_STORE_ACTION_STORE);
                if (dsNeedsIo && depth0Tex->_layout != NM_LAYOUT_TILED_6_3) {
                    nm_v2_diag_logf("renderCommandEncoder -> nil (non-TILE6_3 D32S8 layout=%u mode=%u dLoad=%u dStore=%u sLoad=%u sStore=%u)",
                                    (unsigned)depth0Tex->_layout, rp.render_mode, rp.depth_stencil.load_action,
                                    rp.depth_stencil.store_action, sLoad, sStore);
                    NMV2_LOCK(self) {
                        _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                               @"Depth32Float_Stencil8 DDR LOAD/STORE or SYSMEM requires TILE6_3 layout");
                    }
                    return nil;
                }
                stencil0Tex = depth0Tex;
                stencil0Stores = (sStore != NM_STORE_ACTION_DONT_CARE);
            } else {
                // Separate distinct depth + stencil attachment textures (Adreno 740/750 programs
                // RB_DEPTH_BUFFER_* and RB_STENCIL_BUFFER_* independently in both GMEM & SYSMEM).
                if (depth0Tex->_nmPixelFormat == NM_FMT_DEPTH24_STENCIL8) {
                    // Mesa tu6_emit_zs: DEPTH6_24_8 has no separate stencil buffer; a distinct
                    // stencil texture cannot be paired with it.
                    NMV2_LOCK(self) {
                        _error = nm_make_error(
                            NM_V2_ERR_UNSUPPORTED,
                            @"Depth24Stencil8 requires the combined stencil attachment (X24_Stencil8)");
                    }
                    return nil;
                }
                if (stex->_nmPixelFormat != NM_FMT_STENCIL8 &&
                    stex->_nmPixelFormat != NM_FMT_DEPTH32_FLOAT_STENCIL8) {
                    nm_v2_oslog_err("renderCommandEncoder -> nil (sep-DS bad stencil fmt=%u dFmt=%u)",
                                    (unsigned)stex->_nmPixelFormat, (unsigned)depth0Tex->_nmPixelFormat);
                    NMV2_LOCK(self) {
                        _error = nm_make_error(
                            NM_V2_ERR_UNSUPPORTED,
                            @"separate stencil attachment requires MTLPixelFormatStencil8 or MTLPixelFormatDepth32Float_Stencil8");
                    }
                    return nil;
                }
                const BOOL dNeedsIo =
                    (rp.render_mode == NM_RENDER_MODE_SYSMEM ||
                     rp.depth_stencil.load_action == NM_LOAD_ACTION_LOAD ||
                     rp.depth_stencil.store_action == NM_STORE_ACTION_STORE);
                if (dNeedsIo &&
                    (depth0Tex->_layout == NM_LAYOUT_LINEAR ||
                     (depth0Tex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
                      depth0Tex->_layout != NM_LAYOUT_TILED_6_3))) {
                    nm_v2_diag_logf("renderCommandEncoder -> nil (sep-DS bad depth layout=%u fmt=%u mode=%u dLoad=%u dStore=%u)",
                                    (unsigned)depth0Tex->_layout, (unsigned)depth0Tex->_nmPixelFormat,
                                    rp.render_mode, rp.depth_stencil.load_action, rp.depth_stencil.store_action);
                    NMV2_LOCK(self) {
                        _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                               @"separate depth attachment DDR LOAD/STORE or SYSMEM requires tiled/UBWC layout");
                    }
                    return nil;
                }
                const BOOL sNeedsIo =
                    (rp.render_mode == NM_RENDER_MODE_SYSMEM ||
                     sLoad == NM_LOAD_ACTION_LOAD || sStore == NM_STORE_ACTION_STORE);
                if (sNeedsIo && stex->_layout != NM_LAYOUT_TILED_6_3) {
                    nm_v2_diag_logf("renderCommandEncoder -> nil (sep-DS non-TILE6_3 stencil fmt=%u layout=%u mode=%u sLoad=%u sStore=%u)",
                                    (unsigned)stex->_nmPixelFormat, (unsigned)stex->_layout,
                                    rp.render_mode, sLoad, sStore);
                    NMV2_LOCK(self) {
                        _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                               @"separate stencil attachment DDR LOAD/STORE or SYSMEM requires TILE6_3 layout");
                    }
                    return nil;
                }
                if (!explicitWidth) {
                    const uint32_t w = (uint32_t)stex->_desc.width;
                    derivedWidth = (derivedWidth == 0u || w < derivedWidth) ? w : derivedWidth;
                }
                if (!explicitHeight) {
                    const uint32_t h = (uint32_t)stex->_desc.height;
                    derivedHeight = (derivedHeight == 0u || h < derivedHeight) ? h : derivedHeight;
                }
                hasSepStencil = YES;
                sepStencilAtt.token_id = stex->_res.token_id;
                sepStencilAtt.token_generation = stex->_res.token_generation;
                sepStencilAtt.token_kind = stex->_res.token_kind;
                sepStencilAtt.token_flags = stex->_res.token_flags;
                sepStencilAtt.load_action = sLoad;
                sepStencilAtt.store_action = sStore;
                sepStencilAtt.clear_value[0] = (uint32_t)(stencilAtt.clearStencil & 0xFFu);
                stencil0Tex = stex;
                stencil0Stores = (sStore != NM_STORE_ACTION_DONT_CARE);
                if (passTextureCount < 20u) passTextures[passTextureCount++] = stex;
            }
        } else {
            // Stencil-only pass (depthAttachment == nil): accepts STENCIL8 (253) or DEPTH32_FLOAT_STENCIL8 (260).
            if (stex->_nmPixelFormat != NM_FMT_STENCIL8 &&
                stex->_nmPixelFormat != NM_FMT_DEPTH32_FLOAT_STENCIL8) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        @"stencil-only attachment requires MTLPixelFormatStencil8 or MTLPixelFormatDepth32Float_Stencil8");
                }
                return nil;
            }
            const BOOL sNeedsIo =
                (rp.render_mode == NM_RENDER_MODE_SYSMEM ||
                 sLoad == NM_LOAD_ACTION_LOAD || sStore == NM_STORE_ACTION_STORE);
            if (sNeedsIo && stex->_layout != NM_LAYOUT_TILED_6_3) {
                nm_v2_diag_logf("renderCommandEncoder -> nil (non-TILE6_3 stencil-only fmt=%u layout=%u mode=%u sLoad=%u sStore=%u)",
                                (unsigned)stex->_nmPixelFormat, (unsigned)stex->_layout,
                                rp.render_mode, sLoad, sStore);
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                           @"stencil attachment DDR LOAD/STORE or SYSMEM requires TILE6_3 layout");
                }
                return nil;
            }
            if (!explicitWidth) {
                const uint32_t w = (uint32_t)stex->_desc.width;
                derivedWidth = (derivedWidth == 0u || w < derivedWidth) ? w : derivedWidth;
            }
            if (!explicitHeight) {
                const uint32_t h = (uint32_t)stex->_desc.height;
                derivedHeight = (derivedHeight == 0u || h < derivedHeight) ? h : derivedHeight;
            }
            rp.has_depth_stencil = 1;
            rp.depth_stencil.token_id = stex->_res.token_id;
            rp.depth_stencil.token_generation = stex->_res.token_generation;
            rp.depth_stencil.token_kind = stex->_res.token_kind;
            rp.depth_stencil.token_flags = stex->_res.token_flags;
            rp.depth_stencil.load_action = NM_LOAD_ACTION_DONT_CARE;
            rp.depth_stencil.store_action = NM_STORE_ACTION_DONT_CARE;
            rp.depth_stencil.clear_value[0] = nm_v2_f32_bits(1.0);
            stencil0Tex = stex;
            stencil0Stores = (sStore != NM_STORE_ACTION_DONT_CARE);
            if (passTextureCount < 20u) passTextures[passTextureCount++] = stex;
        }
        rp.stencil_clear_value = (uint32_t)(stencilAtt.clearStencil & 0xFFu);
        rp.stencil_flags = NM_V2_STENCIL_FLAG_HAS_ACTIONS |
                           ((sLoad & NM_V2_STENCIL_LOAD_MASK) << NM_V2_STENCIL_LOAD_SHIFT) |
                           ((sStore & NM_V2_STENCIL_STORE_MASK) << NM_V2_STENCIL_STORE_SHIFT) |
                           (hasSepStencil ? NM_V2_STENCIL_FLAG_SEPARATE_STENCIL : 0u);
    } else if (depth0Tex && (depth0Tex->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 ||
                             depth0Tex->_nmPixelFormat == NM_FMT_DEPTH24_STENCIL8)) {
        const BOOL dNeedsIo =
            (rp.render_mode == NM_RENDER_MODE_SYSMEM ||
             rp.depth_stencil.load_action == NM_LOAD_ACTION_LOAD ||
             rp.depth_stencil.store_action == NM_STORE_ACTION_STORE);
        if (dNeedsIo && depth0Tex->_layout != NM_LAYOUT_TILED_6_3) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"Depth32Float_Stencil8 / Depth24Stencil8 DDR LOAD/STORE or SYSMEM requires TILE6_3 layout");
            }
            return nil;
        }
        rp.stencil_flags = NM_V2_STENCIL_FLAG_HAS_ACTIONS |
                           ((NM_LOAD_ACTION_DONT_CARE & NM_V2_STENCIL_LOAD_MASK) << NM_V2_STENCIL_LOAD_SHIFT) |
                           ((NM_STORE_ACTION_DONT_CARE & NM_V2_STENCIL_STORE_MASK) << NM_V2_STENCIL_STORE_SHIFT);
    }

    const BOOL attachmentless = (activeColorCount == 0 && rp.has_depth_stencil == 0);
    if (derivedWidth == 0 || derivedHeight == 0) {
        NMV2_LOCK(self) {
            _error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                   @"render pass requires non-zero dimensions (from attachments or renderTargetWidth/Height)");
        }
        return nil;
    }
    if (attachmentless) {
        rp.render_mode = NM_RENDER_MODE_SYSMEM;
        if (passSampleCount == 0u) {
            const NSUInteger defSamples = desc.defaultRasterSampleCount;
            passSampleCount = defSamples ? (uint32_t)defSamples : 1u;
        }
    }
    rp.render_width = derivedWidth;
    rp.render_height = derivedHeight;
    rp.sample_count = passSampleCount ? passSampleCount : 1u;
    // The A830 compositor has no tile visibility culling. A persistent color
    // pass would replay the entire layer stack and its feedback waits per tile.
    // Decide after validating the attachments so transient and MSAA passes keep GMEM.
    if (rp.render_mode == NM_RENDER_MODE_GMEM && rp.sample_count == 1 && !rp.has_depth_stencil &&
        rp.color_count == 1 && rp.colors[0].store_action == NM_STORE_ACTION_STORE &&
        colorTextures[0] && colorTextures[0]->_desc.storageMode != MTLStorageModeMemoryless &&
        nm_v2_chip_is_a830_gen1() && nm_v2_is_window_server_proc()) {
        static const bool preferSysmem = nm_v2_nmx_switch_on("NATIVE_METAL_DISABLE_A830_FORCE_SYSMEM", "nm-force-sysmem=0");
        if (preferSysmem) rp.render_mode = NM_RENDER_MODE_SYSMEM;
    }
    // DIAG-SKY: render-target sizing census (draw→present→composite black-block investigation).
    if (nm_v2_diag_sky_enabled() && colorTextures[0]) {
        static std::atomic<uint32_t> sRpDiagN{0};
        NMV2Texture *c0 = colorTextures[0];
        if (sRpDiagN.fetch_add(1u, std::memory_order_relaxed) < 40u) {
            os_log(nm_v2_os_log(), "RPDiag mode=%u rtW=%lu rtH=%lu derived=%ux%u tex0=%ux%u fmt=%u lay=%u ios=%d",
                   (unsigned)rp.render_mode, (unsigned long)rtW, (unsigned long)rtH,
                   derivedWidth, derivedHeight, (unsigned)c0->_cachedWidth, (unsigned)c0->_cachedHeight,
                   (unsigned)c0->_nmPixelFormat, (unsigned)c0->_layout, c0->_iosurface ? 1 : 0);
        }
    }

    NMV2Buffer *visBuf = nil;
    NmV2VisibilityPassDesc visDesc{};
    BOOL hasVisDesc = NO;
    id<MTLBuffer> visBufObj = desc.visibilityResultBuffer;
    if (visBufObj) {
        if (![visBufObj isKindOfClass:[NMV2Buffer class]]) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"visibilityResultBuffer is not a NativeAdrenoMetalV2 buffer");
            }
            return nil;
        }
        NMV2Buffer *vb = (NMV2Buffer *)visBufObj;
        BOOL vbPurged = NO;
        NMV2_LOCK_RAW(vb->_purgeLock) {
            vbPurged = vb->_backingPurged;
        }
        if (vbPurged || vb->_isGpuRo || vb->_res.token_id == 0 || vb->_length < 8u || (vb->_res.gpu_va & 7ULL) != 0ULL) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"visibilityResultBuffer must be a writable, non-purged, >=8B 8B-aligned buffer");
            }
            return nil;
        }
        uint32_t visType = NM_VISIBILITY_RESULT_TYPE_RESET;
        SEL visTypeSel = sel_registerName("visibilityResultType");
        if ([desc respondsToSelector:visTypeSel]) {
            const NSUInteger rawType = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, visTypeSel);
            if (rawType == 1u) {
                visType = NM_VISIBILITY_RESULT_TYPE_ACCUMULATE;
            } else if (rawType != 0u) {
                NMV2_LOCK(self) {
                    _error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"unsupported visibilityResultType");
                }
                return nil;
            }
        }
        NMV2TransientBO *oqBo = [self _ensureOqScratchBo];
        if (!oqBo) {
            NMV2_LOCK(self) {
                _error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate occlusion query scratch BO");
            }
            return nil;
        }
        visBuf = vb;
        visDesc.buffer_id = vb->_res.token_id;
        visDesc.buffer_gen = vb->_res.token_generation;
        visDesc.buffer_kind = vb->_res.token_kind;
        visDesc.buffer_flags = vb->_res.token_flags;
        visDesc.visibility_result_type = visType;
        visDesc.scratch_id = oqBo->_res.token_id;
        visDesc.scratch_gen = oqBo->_res.token_generation;
        visDesc.scratch_kind = oqBo->_res.token_kind;
        visDesc.scratch_flags = oqBo->_res.token_flags;
        visDesc.scratch_va = oqBo->_res.gpu_va;
        visDesc.scratch_bytes = (uint32_t)oqBo->_res.size_bytes;
        hasVisDesc = YES;
    }

    // iceland NMX (0040, Allenwdk_NativeMetal 7f6c569, MIT): seal prior GPU buffer writes (blit / compute / bindless /
    // useResource) into an earlier segment before starting a render pass, so a UBO inside the pass that reads such a
    // buffer takes the submit-time staging (`NMV2DeferredUboCopy`, after that segment retired) instead of failing
    // with `NM_EMIT_ERR_INVALID_ALIGNMENT` ("written in THIS SAME batch" below). Off: nm-seal-writes=0.
    if (_hasGpuCommands && _curBatchHasGpuBufferWrite && nm_v2_seal_writes_enabled()) {
        if (![self _sealCurrentBatchSegment]) {
            return nil;
        }
        nm_v2_seal_note(g_nmv2SealPasses);
    }

    // #510 P1 #2/#4 + P5-8: Collect ALL render pass attachment accesses atomically and record via
    // `_recordCommandAccesses:allowSplit:YES` BEFORE beginning the render pass, sealing any
    // conflicting prior batch segment (including direct writes encoded before a shadow existed!).
    // Direct render target attachments ALWAYS record `isWrite = YES` (even with `storeAction=DontCare`)
    // because SYSMEM clear/draws still physically write the attachment BO!
    {
        std::vector<NMV2CmdPhysAccess> passAccesses;
        for (int i = 0; i < 8; ++i) {
            if (colorTextures[i]) {
                const BOOL writesColor = (!colorTextures[i]->_iosurfaceShadowRoot) ||
                    (rp.colors[i].store_action != NM_STORE_ACTION_DONT_CARE) ||
                    (rp.colors[i].load_action == NM_LOAD_ACTION_CLEAR);
                nm_v2_append_texture_accesses(passAccesses, colorTextures[i], writesColor);
            }
            if (resolveTextures[i]) {
                nm_v2_append_texture_accesses(passAccesses, resolveTextures[i], YES);
            }
        }
        if (depth0Tex) {
            const BOOL writesDepth = (!depth0Tex->_iosurfaceShadowRoot) ||
                (rp.depth_stencil.store_action != NM_STORE_ACTION_DONT_CARE) ||
                (rp.depth_stencil.load_action == NM_LOAD_ACTION_CLEAR);
            nm_v2_append_texture_accesses(passAccesses, depth0Tex, writesDepth);
        }
        if (stencil0Tex && (stencil0Tex != depth0Tex || stencil0Stores)) {
            const BOOL writesStencil = (!stencil0Tex->_iosurfaceShadowRoot) || stencil0Stores;
            nm_v2_append_texture_accesses(passAccesses, stencil0Tex, writesStencil);
        }
        if (visBuf) {
            nm_v2_append_buffer_subrange_access(passAccesses, visBuf, 0ULL, (uint64_t)visBuf->_length, YES);
        }
        if (![self _recordCommandAccesses:passAccesses allowSplit:YES outDidSplit:nullptr]) {
            return nil;
        }
    }

    // Exact-rect 3D GMEM preload (mirrors Turnip tu_load_gmem_attachment -> load_3d_blit):
    // Unpadded 1x Linear IOSurfaces (e.g. Safari 2650x1542 Canvas, height % 4 != 0) cannot use
    // 16x4-aligned BLIT_EVENT_LOAD without faulting past IOSurfaceGetAllocSize(). Rewrite LOAD ->
    // DONT_CARE and emit a 3-vertex fullscreen preload draw at pass start so the pass stays in
    // GMEM + HW VSC + zero-DDR memoryless instead of downgrading to SYSMEM.
    uint32_t gmemLinearPreloadMask = 0u;
    id<MTLRenderPipelineState> gmemLinearPreloadPsos[8] = {};
    {
        const bool sGmemLinearLoad = nm_v2_cfg()->gmem_linear_load;
        NMV2DeviceState *plSt = _deviceState ? _deviceState : nm_v2_state(_device);
        if (sGmemLinearLoad && plSt && nm_chip_is_gen8(plSt->_devInfo.chip_id) != 0 &&
            !attachmentless && rp.render_mode == NM_RENDER_MODE_GMEM &&
            rp.sample_count == 1u && renderArrayLen <= 1u) {
            const uint32_t alignedW = (derivedWidth + 15u) & ~15u;
            const uint32_t alignedH = (derivedHeight + 3u) & ~3u;
            for (uint32_t i = 0u; i < rp.color_count && i < 8u; ++i) {
                NMV2Texture *tex = colorTextures[i];
                if (!tex || rp.colors[i].load_action != NM_LOAD_ACTION_LOAD) continue;
                if (tex->_layout != NM_LAYOUT_LINEAR || tex->_res.gpu_va == 0ULL ||
                    (tex->_res.gpu_va & 63ULL) != 0ULL || tex->_bytesPerRow == 0u ||
                    (tex->_bytesPerRow & 63u) != 0u) {
                    continue;
                }
                const uint32_t bpp = nm_v2_gmem_linear_preload_bpp(tex->_nmPixelFormat);
                if (bpp == 0u) continue;
                const uint64_t rowBytes = (uint64_t)derivedWidth * (uint64_t)bpp;
                const uint64_t minExactBytes =
                    (uint64_t)(derivedHeight - 1u) * (uint64_t)tex->_bytesPerRow + rowBytes;
                if ((uint64_t)tex->_bytesPerRow < rowBytes || tex->_res.size_bytes < minExactBytes) {
                    continue;
                }
                const BOOL fastLoadSafe =
                    ((derivedWidth % 16u) == 0u && (derivedHeight % 4u) == 0u) ||
                    (tex->_iosurface == nullptr &&
                     (uint64_t)tex->_bytesPerRow >= (uint64_t)alignedW * (uint64_t)bpp &&
                     tex->_res.size_bytes >= (uint64_t)tex->_bytesPerRow * (uint64_t)alignedH);
                if (fastLoadSafe) continue;
                id<MTLRenderPipelineState> pso = nm_v2_get_gmem_preload_pso(
                    _device, plSt, i, tex->_desc ? tex->_desc.pixelFormat : MTLPixelFormatInvalid);
                if (pso) {
                    gmemLinearPreloadPsos[i] = pso;
                    gmemLinearPreloadMask |= (1u << i);
                }
            }
            for (uint32_t i = 0u; i < 8u; ++i) {
                if ((gmemLinearPreloadMask & (1u << i)) != 0u) {
                    rp.colors[i].load_action = NM_LOAD_ACTION_DONT_CARE;
                }
            }
        }
    }

    const int32_t rc = (hasVisDesc || hasSepStencil)
        ? nm_v2_batch_begin_render_pass_mrt_full(
              _batch, &rp, resolveMask ? resolveColors : nullptr, resolveMask,
              hasSepStencil ? &sepStencilAtt : nullptr, renderArrayLen,
              hasVisDesc ? &visDesc : nullptr)
        : nm_v2_batch_begin_render_pass_mrt_ex(
              _batch, &rp, resolveMask ? resolveColors : nullptr, resolveMask, renderArrayLen);
    if (rc != NM_V2_OK) {
        nm_v2_oslog_err("begin_render_pass_mrt_ex failed rc=%d %ux%u colors=%u ds=%u mode=%u arr=%u",
                        rc, rp.render_width, rp.render_height, rp.color_count,
                        rp.has_depth_stencil, rp.render_mode, renderArrayLen);
        nm_v2_diag_logf("begin_render_pass_mrt_ex failed rc=%d %ux%u colors=%u ds=%u mode=%u arr=%u",
                        rc, rp.render_width, rp.render_height, rp.color_count,
                        rp.has_depth_stencil, rp.render_mode, renderArrayLen);
        NMV2_LOCK(self) {
            _error = nm_make_error(rc, @"nm_v2_batch_begin_render_pass_mrt_ex failed");
        }
        return nil;
    }

    for (NSUInteger pi = 0; pi < passTextureCount; ++pi) {
        nm_v2_cb_retain_fast(self, passTextures[pi]);
    }
    if (visBuf) {
        nm_v2_cb_retain_fast(self, visBuf);
    }
    _hasGpuCommands = YES;
    _inRenderPass = YES;

    NMV2RenderCommandEncoder *enc = [[NMV2RenderCommandEncoder alloc] init];
    enc->_cmdBuf = self;
    enc->_tessFactorScale = 1.0f;
    enc->_savedPass.rp = rp;
    if (rp.sample_count > 1) enc->_msaaDrawStart = _diagDrawCount;
    for (int i = 0; i < 8; ++i) enc->_savedPass.resolveColors[i] = resolveColors[i];
    enc->_savedPass.resolveMask = resolveMask;
    enc->_savedPass.hasSepStencil = hasSepStencil;
    if (hasSepStencil) enc->_savedPass.sepStencilAtt = sepStencilAtt;
    enc->_savedPass.renderArrayLen = renderArrayLen;
    enc->_savedPass.hasVisDesc = hasVisDesc;
    if (hasVisDesc) enc->_savedPass.visDesc = visDesc;
    enc->_savedPass.valid = YES;
    enc->_visibilityResultBuffer = visBuf;
    enc->_visibilityMode = MTLVisibilityResultModeDisabled;
    enc->_visibilityOffset = 0u;
    if (!_renderSlotTableInUse) {
        if (!_renderSlotTable) {
            _renderSlotTable = new NMV2RenderSlotTable{};
        }
        enc->_slots = _renderSlotTable;
        enc->_ownsSlots = NO;
        _renderSlotTableInUse = YES;
    } else {
        enc->_slots = new NMV2RenderSlotTable{};
        enc->_ownsSlots = YES;
    }
    for (int i = 0; i < 8; ++i) {
        enc->_colorAttachments[i] = colorTextures[i];
        enc->_resolveAttachments[i] = candidateResolveTextures[i];
    }
    enc->_depthAttachment = depth0Tex;
    enc->_stencilAttachment = stencil0Tex;
    enc->_singleSampleResolveCount = ssResolveCount;
    for (uint32_t ri = 0u; ri < ssResolveCount; ++ri) {
        enc->_singleSampleResolveCopies[ri] = ssResolveCopies[ri];
    }
    enc->_renderWidth = derivedWidth;
    enc->_renderHeight = derivedHeight;
    enc->_slots->viewports[0] = MTLViewport{0.0, 0.0, (double)derivedWidth, (double)derivedHeight, 0.0, 1.0};
    enc->_slots->scissors[0] = MTLScissorRect{0, 0, derivedWidth, derivedHeight};
    enc->_viewportCount = 1u;
    enc->_scissorCount = 1u;
    // pm4-a740 `emit_metal_default_dynamic_state` already emits exact (0,0,W,H,0,1) default
    // viewport/scissor and (0,0,0,0) blend color on pass begin; leave dirty=NO so passes using
    // default dynamic state skip redundant FFI calls and avoid per-tile GMEM viewport resets!
    enc->_viewportScissorDirty = NO;
    enc->_cullMode = NM_CULL_NONE;
    // Pass D1/D2 P1: Metal default front-facing winding is MTLWindingClockwise (1), NOT CCW (0)!
    enc->_frontFacingCw = 1u;
    enc->_fillMode = 0u;
    enc->_lineWidth = 1.0f;
    enc->_pointSize = 1.0f;
    enc->_sampleMask = 0xFFFFu;
    enc->_sampleCoverage = 1.0f;
    enc->_sampleCoverageInvert = NO;
    enc->_stencilFrontRef = 0;
    enc->_stencilBackRef = 0;
    enc->_blendColor[0] = 0.0f;
    enc->_blendColor[1] = 0.0f;
    enc->_blendColor[2] = 0.0f;
    enc->_blendColor[3] = 0.0f;
    enc->_blendColorDirty = NO;
    enc->_depthBias = 0.0f;
    enc->_depthSlopeScale = 0.0f;
    enc->_depthBiasClamp = 0.0f;
    enc->_depthClipClamp = 0u;
    enc->_viewportTransformEnabled = YES;
    {
        SEL glModeSel = sel_registerName("openGLModeEnabled");
        if (desc && [desc respondsToSelector:glModeSel]) {
            enc->_passOpenGLModeEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(desc, glModeSel);
        } else {
            enc->_passOpenGLModeEnabled = NO;
        }
    }
    // When pass-level openGLModeEnabled is set, force emitting the [-1,1] Z-clip flags.
    if (enc->_passOpenGLModeEnabled) {
        enc->_viewportScissorDirty = YES;
        enc->_depthBiasDirty = YES;
    } else {
        enc->_depthBiasDirty = NO;
    }
    enc->_pipelineStateDirty = NO;
    enc->_depthStencilDirty = NO;
    enc->_vertexBuffersDirty = NO;
    enc->_vsBindlessDirty = YES;
    enc->_fsBindlessDirty = YES;
    enc->_vsDirtyBufMask = 0u;
    enc->_fsDirtyBufMask = 0u;
    // Metal Spec Section 5.6.3: Primitive restart is enabled by default for all indexed draws
    // (0xFFFF for UInt16, 0xFFFFFFFF for UInt32), overridable via private SPI below.
    enc->_primitiveRestartEnabled = YES;
    enc->_hasCustomPrimitiveRestartIndex = NO;
    enc->_primitiveRestartIndex = 0u;
    enc->_hasDrawnInPass = NO;
    enc->_ended = NO;
    _diagLastRpW = rp.render_width;
    _diagLastRpH = rp.render_height;
    _diagLastRpMrt = rp.color_count;
    _diagLastRpLay = (enc->_colorAttachments[0]) ? enc->_colorAttachments[0]->_layout : 0u;
    if (nm_v2_diag_trace_enabled()) {
        NMV2Texture *c0 = colorTextures[0];
        uint32_t cIos = 0u, cW = 0u, cH = 0u, cBpr = 0u, cFmt = 0u, cLay = 0u;
        BOOL cShadow = NO, cRoot = NO;
        if (c0) {
            cIos = c0->_iosurface ? IOSurfaceGetID(c0->_iosurface) : 0u;
            cW = c0->_cachedWidth ? c0->_cachedWidth : (c0->_desc ? (uint32_t)c0->_desc.width : 0u);
            cH = c0->_cachedHeight ? c0->_cachedHeight : (c0->_desc ? (uint32_t)c0->_desc.height : 0u);
            cBpr = (uint32_t)c0->_bytesPerRow;
            cFmt = c0->_nmPixelFormat;
            cLay = c0->_layout;
            cShadow = (c0->_iosurfaceShadowRoot || c0->_plane1ShadowRoot) ? YES : NO;
            cRoot = (c0->_iosurfaceRoot != nil) ? YES : NO;
        }
        nm_v2_tracef("TRC pass cmd=%p enc=%p mode=%u rt=%ux%u mrt=%u smp=%u ds=%u lay=%u c0=(ios=%u %ux%u bpr=%u fmt=%u lay=%u root=%d shadow=%d) load=%u store=%u clr=%08x/%08x/%08x/%08x res=0x%x",
                     (__bridge void *)self, (__bridge void *)enc, rp.render_mode,
                     rp.render_width, rp.render_height, rp.color_count, rp.sample_count,
                     rp.has_depth_stencil, cLay, cIos, cW, cH, cBpr, cFmt, cLay,
                     cRoot ? 1 : 0, cShadow ? 1 : 0,
                     rp.colors[0].load_action, rp.colors[0].store_action,
                     rp.colors[0].clear_value[0], rp.colors[0].clear_value[1],
                     rp.colors[0].clear_value[2], rp.colors[0].clear_value[3], resolveMask);
    }
    if (gmemLinearPreloadMask != 0u) {
        enc->_inGmemPreloadDraw = YES;
        for (uint32_t i = 0u; i < 8u; ++i) {
            if ((gmemLinearPreloadMask & (1u << i)) == 0u) continue;
            [enc setRenderPipelineState:gmemLinearPreloadPsos[i]];
            [enc setFragmentTexture:colorTextures[i] atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        enc->_inGmemPreloadDraw = NO;
        enc->_slots->fragmentTextures[0] = nil;
        enc->_fsTexMaskLo = 0ULL;
        enc->_fsBindlessDirty = YES;
        enc->_hasEmittedFsBindless = NO;
        enc->_lastFsBindlessPso = nil;
        enc->_pipeline = nil;
        enc->_requestedPipeline = nil;
        enc->_pipelineStateDirty = NO;
    }
    return enc;
}
- (void)_retainInUseSurfacesAtCommit {
    std::vector<IOSurfaceRef> toMark;
    NMV2_LOCK(self) {
        if (!_inUseSurfaces.empty()) return;
        static Class const sTexCls = [NMV2Texture class];
        auto addSurf = [&](IOSurfaceRef s) {
            if (!s) return;
            for (IOSurfaceRef existing : toMark) {
                if (existing == s) return;
            }
            CFRetain(s);
            toMark.push_back(s);
        };
        for (id obj in _retainedObjects) {
            if (object_getClass(obj) == sTexCls) {
                NMV2Texture *t = (NMV2Texture *)obj;
                if (t->_iosurface) addSurf(t->_iosurface);
                if (t->_iosurfaceShadowRoot && t->_iosurfaceShadowRoot->_iosurface) {
                    addSurf(t->_iosurfaceShadowRoot->_iosurface);
                }
            }
        }
        _inUseSurfaces = toMark;
    }
    for (IOSurfaceRef s : toMark) {
        IOSurfaceIncrementUseCount(s);
    }
}
- (void)_releaseInUseSurfaces {
    std::vector<IOSurfaceRef> toUnmark;
    NMV2_LOCK(self) {
        toUnmark.swap(_inUseSurfaces);
    }
    for (IOSurfaceRef s : toUnmark) {
        IOSurfaceDecrementUseCount(s);
        CFRelease(s);
    }
}
- (void)dealloc {
    // Includes abandoned buffers and failures during batch creation.
    if (_ownsQueueSlot) dispatch_semaphore_signal(_queue->_availableBuffers);
    [self _releaseInUseSurfaces];
    if (_committedShadowWriteRoots.count > 0 || _committedDirectWriteId != 0ULL) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            [st _finishCommittedShadowWrites:_committedShadowWriteRoots
                      committedDirectWriteId:_committedDirectWriteId];
        }
        _committedShadowWriteRoots = nil;
        _committedDirectWriteId = 0ULL;
    }
    if (_renderSlotTable) {
        delete _renderSlotTable;
        _renderSlotTable = nullptr;
    }
    if (_batch) {
        nm_v2_batch_destroy(_batch);
        _batch = nullptr;
    }
}
@end

#pragma clang diagnostic pop
