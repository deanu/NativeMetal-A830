// SPDX-License-Identifier: MIT
// Included by NativeAdrenoMetalV2.mm only in service builds.
#include "../../cpp/air-to-nir/service/Request.hpp"
#include "../../cpp/air-to-nir/service/Reply.hpp"
#include "nm_air_prewarm.h"

@interface MTLCompiler : NSObject
- (instancetype)initWithTargetData:(dispatch_data_t)data cacheUUID:(const uint8_t *)identity
    pluginPath:(NSString *)path device:(id<MTLDevice>)device compilerFlags:(NSUInteger)flags;
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptorInternal:(MTLComputePipelineDescriptor *)desc
    options:(NSUInteger)options pipelineCache:(id)cache destinationBinaryArchive:(id<MTLBinaryArchive>)archive
    reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error
    compilerTask:(id)task completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler;
@end
@interface MTLFunctionVariant : NSObject
- (instancetype)initWithCompilerOutput:(dispatch_data_t)output;
@end

@interface NMAirVariant : MTLFunctionVariant
@property(nonatomic, strong) NSData *blob;
@end
@implementation NMAirVariant
@end
@interface NMAirResult : NMV2ComputePipelineState
@property(nonatomic, strong) NSData *blob;
@end
@implementation NMAirResult
@end

static bool nm_air_service_enabled() {
#ifdef NM_AIR_SERVICE_ONLY
    return true;
#else
    return nm_v2_cfg()->air_service_env;
#endif
}

static constexpr uint32_t kNmAirMaxWorkers = 4u;

static uint32_t nm_air_service_worker_count() {
    uint32_t w = nm_v2_cfg()->air_service_workers;
    if (w < 1u) w = 2u;
    if (w > kNmAirMaxWorkers) w = kNmAirMaxWorkers;
    return w;
}

static uint64_t nm_air_service_timeout_ns() {
    uint64_t ms = nm_v2_cfg()->air_service_timeout_ms;
    if (ms < 1000ULL) ms = 15000ULL;
    if (ms > 60000ULL) ms = 60000ULL;
    return ms * 1000000ULL;
}

static char nmAirKey;
static char nmAirContext;
static constexpr NSUInteger nmAirFlags = (1u << 3) | (1u << 4) | (1u << 8);

@interface NMAirService : NSObject {
@public
    dispatch_semaphore_t _available;
    dispatch_queue_t _worker;
    MTLCompiler *_compiler;
    id<MTLLibrary> _lib;
    id<MTLFunction> _entries[kNmAirMaxWorkers];
    uint32_t _slotCount;
    uint32_t _freeSlotMask;
    NmAirPrewarmState _prewarm;
}
@end
@implementation NMAirService
- (instancetype)init {
    if ((self = [super init])) {
        _slotCount = nm_air_service_worker_count();
        _freeSlotMask = (1u << _slotCount) - 1u;
        _available = dispatch_semaphore_create((long)_slotCount);
        _worker = dispatch_queue_create("org.deanu.nm.air", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}
@end

static NMAirService *nm_air_service(id device) {
    @synchronized (device) {
        NMAirService *s = objc_getAssociatedObject(device, &nmAirContext);
        if (!s) {
            s = [NMAirService new];
            objc_setAssociatedObject(device, &nmAirContext, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return s;
    }
}

// These selectors are installed only on explicit opt-in. Keep the device's
// normal PSO entry points and resource management out of the transport.
@interface NMAirDeviceCallbacks : NSObject
@end
@implementation NMAirDeviceCallbacks
- (int)llvmVersion { return 32023; }
- (int)threadsPerCompilerProcess { return 1; }
- (int)maximumCompilerProcessesCount { return (int)nm_air_service_worker_count(); }
- (int)defaultCompilerProcessesCount { return 1; }
- (MTLCompiler *)newCompilerWithFlags:(NSUInteger)flags {
    const uint32_t chip = nm_v2_device_chip_id(self);
    if (chip != NM_AIR_CHIP_ADRENO_830 && chip != NM_AIR_CHIP_ADRENO_830_KGSL) return nil;
    NSBundle *bundle = [NSBundle bundleForClass:[NMAirService class]];
    NSString *path = [bundle pathForResource:@"libNMAirCompiler" ofType:@"dylib"];
    NSURL *url = [bundle URLForResource:@"compiler" withExtension:@"identity"];
    NSData *identity = url ? [NSData dataWithContentsOfURL:url] : nil;
    if (!path || identity.length != 32) return nil;
    // MTLCompilerService's Seatbelt sandbox only permits dlopen from system bundle paths.
    // For L1 `--driver /var/tmp/...` tests, reuse the installed plugin iff its 32-byte
    // compiler.identity matches identically.
    if (![path hasPrefix:@"/System/Library/Extensions/"] && ![path hasPrefix:@"/Library/GPUBundles/"]) {
        NSString *sysDir = @"/System/Library/Extensions/NMAdrenoMetal.bundle/Contents/Resources";
        NSData *sysId = [NSData dataWithContentsOfFile:[sysDir stringByAppendingPathComponent:@"compiler.identity"]];
        NSString *sysLib = [sysDir stringByAppendingPathComponent:@"libNMAirCompiler.dylib"];
        if (sysId.length == 32 && [sysId isEqualToData:identity] &&
            [[NSFileManager defaultManager] isReadableFileAtPath:sysLib]) {
            path = sysLib;
        }
    }
    dispatch_data_t target = dispatch_data_create(&chip, sizeof chip, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    return [[MTLCompiler alloc] initWithTargetData:target cacheUUID:(const uint8_t *)identity.bytes
        pluginPath:path device:(id<MTLDevice>)self compilerFlags:flags];
}
- (MTLCompiler *)compiler {
    NMAirService *s = nm_air_service(self);
    @synchronized (s) {
        if (!s->_compiler) s->_compiler = [self newCompilerWithFlags:nmAirFlags];
        return s->_compiler;
    }
}
- (void *)computeFunctionKeyWithComputePipelineDescriptor:(MTLComputePipelineDescriptor *)desc
    options:(NSUInteger)options keySize:(NSUInteger *)size {
    (void)options;
    NSData *data = objc_getAssociatedObject(desc.computeFunction, &nmAirKey);
    *size = 0;
    if (!data.length) return nullptr;
    void *key = malloc(data.length);
    if (key) {
        memcpy(key, data.bytes, data.length);
        *size = data.length;
    }
    return key;
}
- (void)freeComputeFunctionKey:(void *)key keySize:(NSUInteger)size {
    (void)size;
    free(key);
}
- (MTLFunctionVariant *)newComputeVariantWithCompilerOutput:(dispatch_data_t)output
    pipelineStatisticsOutput:(dispatch_data_t)statistics {
    (void)statistics;
    if (!output || dispatch_data_get_size(output) > (64u << 20)) return nil;
    NMAirVariant *v = [[NMAirVariant alloc] initWithCompilerOutput:output];
    v.blob = [(NSData *)output copy];
    return v;
}
- (id<MTLComputePipelineState>)newComputePipelineWithDescriptor:(MTLComputePipelineDescriptor *)desc
    variant:(NMAirVariant *)variant errorMessage:(NSString **)message {
    (void)message;
    if (!objc_getAssociatedObject(desc.computeFunction, &nmAirKey) ||
        ![variant isKindOfClass:NMAirVariant.class] || !variant.blob) return nil;
    NMAirResult *result = [NMAirResult new];
    result->_device = (id<MTLDevice>)self;
    result.blob = variant.blob;
    return result;
}
@end

static bool nm_air_is_plugin_diagnostic(NSError *err) {
    NSString *desc = err.localizedDescription;
    if (!desc.length) return false;
    return [desc containsString:@"NM AIR ("] ||
           [desc containsString:@"Invalid NM AIR"] ||
           [desc containsString:@"Rejected NM AIR"] ||
           [desc containsString:@"NM AIR reply still in use"];
}

// Headerless minimal transport kernels avoid parsing metal_stdlib on cold start,
// and give each concurrent worker slot a distinct id<MTLFunction> for key attachment.
static id<MTLFunction> nm_air_service_entry(NMAirService *s, id device, uint32_t slotIdx, NSError **error) {
    if (slotIdx >= kNmAirMaxWorkers) return nil;
    @synchronized (s) {
        if (s->_entries[slotIdx]) return s->_entries[slotIdx];
        if (!s->_lib) {
            Class base = nm_v2_device_superclass();
            SEL sel = @selector(newLibraryWithSource:options:error:);
            if (!base || !class_respondsToSelector(base, sel)) return nil;
            struct objc_super sup = {device, base};
            auto send = (void *(*)(struct objc_super *, SEL, NSString *, MTLCompileOptions *, NSError **))objc_msgSendSuper;
            id<MTLLibrary> lib = CFBridgingRelease(send(&sup, sel,
                @"kernel void nm_air_req0(){}\n"
                 "kernel void nm_air_req1(){}\n"
                 "kernel void nm_air_req2(){}\n"
                 "kernel void nm_air_req3(){}\n",
                nil, error));
            if (!lib || [lib isKindOfClass:NMV2Library.class]) return nil;
            s->_lib = lib;
        }
        static NSString *const kNames[kNmAirMaxWorkers] = {
            @"nm_air_req0", @"nm_air_req1", @"nm_air_req2", @"nm_air_req3"
        };
        s->_entries[slotIdx] = [s->_lib newFunctionWithName:kNames[slotIdx]];
        return s->_entries[slotIdx];
    }
}

static void nm_air_service_reset_compiler(NMAirService *s, MTLCompiler *stale) {
    @synchronized (s) {
        if (stale && s->_compiler == stale) {
            s->_compiler = nil;
        }
    }
}

// Metal owns the service connection. A private compute entry transports the
// driver key for any AIR stage. It never enters an application pipeline or IB.
static NSData *nm_air_service_request(NMAirService *s, id device, uint32_t slotIdx, NSData *data,
                                      MTLCompiler **outCompiler, NSError **error) {
    MTLCompiler *compiler = [(NMAirDeviceCallbacks *)device compiler];
    if (outCompiler) *outCompiler = compiler;
    if (!compiler || ![compiler respondsToSelector:
        @selector(newComputePipelineStateWithDescriptorInternal:options:pipelineCache:destinationBinaryArchive:reflection:error:compilerTask:completionHandler:)])
        return nil;
    id<MTLFunction> entry = nm_air_service_entry(s, device, slotIdx, error);
    if (!entry) return nil;
    MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
    desc.computeFunction = entry;
    objc_setAssociatedObject(entry, &nmAirKey, data, OBJC_ASSOCIATION_RETAIN);
    @try {
        id result = [compiler newComputePipelineStateWithDescriptorInternal:desc options:0
            pipelineCache:nil destinationBinaryArchive:nil reflection:nullptr error:error
            compilerTask:nil completionHandler:nil];
        return [result isKindOfClass:NMAirResult.class] ? ((NMAirResult *)result).blob : nil;
    } @finally {
        objc_setAssociatedObject(entry, &nmAirKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

static NmAirStatus nm_air_remote_compile(id device, uint32_t chip, const NmAirCompileRequest &req,
                                         const NmAirCacheKey &key, NmAirCompiledShader &out) try {
    if (!device) return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    NMAirService *s = nm_air_service(device);
    const uint64_t timeoutNs = nm_air_service_timeout_ns();
    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutNs);
    if (dispatch_semaphore_wait(s->_available, deadline)) return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    uint32_t slotIdx = 0u;
    bool gotSlot = false;
    @synchronized (s) {
        if (s->_freeSlotMask != 0u) {
            slotIdx = (uint32_t)__builtin_ctz(s->_freeSlotMask);
            s->_freeSlotMask &= ~(1u << slotIdx);
            gotSlot = true;
        }
    }
    if (!gotSlot) {
        dispatch_semaphore_signal(s->_available);
        return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    }
    __block NSData *reply = nil;
    __block NSError *failure = nil;
    __block MTLCompiler *activeCompiler = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSData *payload;
    try {
        auto wire = nm::service::encode(chip, req);
        payload = [NSData dataWithBytes:wire.data() length:wire.size()];
    } catch (...) {
        @synchronized (s) { s->_freeSlotMask |= (1u << slotIdx); }
        dispatch_semaphore_signal(s->_available);
        return NM_AIR_ERR_INVALID_ARGUMENT;
    }
    dispatch_async(s->_worker, ^{
        @autoreleasepool {
            @try {
                for (unsigned attempt = 0; attempt < 2u; ++attempt) {
                    NSError *err = nil;
                    MTLCompiler *used = nil;
                    NSData *res = nm_air_service_request(s, device, slotIdx, payload, &used, &err);
                    @synchronized (s) { activeCompiler = used; }
                    if (res) {
                        reply = res;
                        failure = nil;
                        break;
                    }
                    failure = err;
                    if (nm_air_is_plugin_diagnostic(err) || attempt > 0u) {
                        break;
                    }
                    // Service disconnect/crash recovery: drop stale compiler handle and retry once.
                    if (nm_v2_diag_trace_enabled()) {
                        nm_v2_diag_logf("air-service transport retry slot=%u err=%s",
                                        slotIdx, err.localizedDescription.UTF8String ?: "nil");
                    }
                    nm_air_service_reset_compiler(s, used);
                }
            } @catch (NSException *e) {
                failure = nm_make_error(NM_V2_ERR_BACKEND, e.reason ?: @"Metal compiler exception");
            } @finally {
                @synchronized (s) { s->_freeSlotMask |= (1u << slotIdx); }
                dispatch_semaphore_signal(done);
                dispatch_semaphore_signal(s->_available);
            }
        }
    });
    if (dispatch_semaphore_wait(done, deadline)) {
        @synchronized (s) {
            if (activeCompiler && s->_compiler == activeCompiler) {
                s->_compiler = nil;
            }
        }
        return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    }
    if (!reply) {
        NSString *message = failure.localizedDescription ?: @"Metal compiler service unavailable";
        out.error_detail_utf8 = strdup(message.UTF8String ?: "NM AIR service error");
        return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    }
    const std::span<const uint8_t> bytes((const uint8_t *)reply.bytes, reply.length);
    if (nm::service::isDeferred(key, bytes)) return NM_AIR_ERR_MISSING_LINKED_FUNCTION;
    if (!nm::service::unpack(chip, key, bytes, out))
        return NM_AIR_ERR_INVALID_ARGUMENT;
    if (nm_v2_diag_trace_enabled())
        nm_v2_diag_logf("air-service validated slot=%u request=%zu reply=%zu",
                        slotIdx, (size_t)payload.length, (size_t)reply.length);
    return NM_AIR_OK;
} catch (...) { return NM_AIR_ERR_BACKEND_UNAVAILABLE; }

// Background async prewarm triggered after NMV2Device init (M6-2).
// Warms MTLCompiler creation, headerless nm_air_req0..3 transport library, XPC
// connection spawn, and dlopen(libNMAirCompiler.dylib) + MTLCompilerCreate() on a
// low-priority queue without blocking MTLCreateSystemDefaultDevice() or allocating
// Mesa/LLVM heap for processes that never compile a shader.
static void nm_air_service_prewarm(id device) {
    if (!device) return;
    const uint32_t chip = nm_v2_device_chip_id(device);
    if (!nm_air_prewarm_should_schedule(nm_air_service_enabled(),
                                        nm_v2_cfg()->air_service_prewarm,
                                        chip,
#ifdef NM_V2_HOST_TEST
                                        true
#else
                                        false
#endif
                                        )) {
        return;
    }
    NMAirService *s = nm_air_service(device);
    if (!s || !s->_prewarm.try_schedule()) return;
    __weak id weakDev = device;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            id strongDev = weakDev;
            if (!strongDev) {
                s->_prewarm.mark_skipped();
                return;
            }
            bool alreadyReady = false;
            @synchronized (s) {
                alreadyReady = (s->_compiler != nil);
            }
            if (!s->_prewarm.try_begin(alreadyReady)) return;
            // Non-blocking slot acquire: if all worker slots are already occupied by
            // foreground compiles, bail immediately so real compiles never wait.
            if (dispatch_semaphore_wait(s->_available, DISPATCH_TIME_NOW) != 0) {
                s->_prewarm.finish(false);
                return;
            }
            uint32_t slotIdx = 0u;
            bool gotSlot = false;
            @synchronized (s) {
                if (s->_compiler == nil && s->_freeSlotMask != 0u) {
                    slotIdx = (uint32_t)__builtin_ctz(s->_freeSlotMask);
                    s->_freeSlotMask &= ~(1u << slotIdx);
                    gotSlot = true;
                }
            }
            if (!gotSlot) {
                dispatch_semaphore_signal(s->_available);
                s->_prewarm.finish(false);
                return;
            }
            bool warmed = false;
            @try {
                // 4-byte non-matching ping: reaches Plugin.cpp after XPC spawn and
                // dlopen(libNMAirCompiler.dylib), then returns "Rejected NM AIR request"
                // cleanly before nm_air_compiler_create().
                static const uint8_t kPing[4] = {0u, 0u, 0u, 0u};
                NSData *ping = [NSData dataWithBytesNoCopy:(void *)kPing
                                                    length:sizeof(kPing)
                                              freeWhenDone:NO];
                NSError *err = nil;
                MTLCompiler *used = nil;
                (void)nm_air_service_request(s, strongDev, slotIdx, ping, &used, &err);
                warmed = (used != nil && nm_air_is_plugin_diagnostic(err));
                if (nm_v2_diag_trace_enabled()) {
                    nm_v2_diag_logf("air-service prewarm done slot=%u warmed=%d err=%s",
                                    slotIdx, warmed ? 1 : 0,
                                    err.localizedDescription.UTF8String ?: "nil");
                }
            } @catch (NSException *) {
                warmed = false;
            } @finally {
                @synchronized (s) { s->_freeSlotMask |= (1u << slotIdx); }
                dispatch_semaphore_signal(s->_available);
                s->_prewarm.finish(warmed);
            }
        }
    });
}
