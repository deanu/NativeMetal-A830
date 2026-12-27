// SPDX-License-Identifier: MIT
// Included by NativeAdrenoMetalV2.mm only in service builds.
#include "../../cpp/air-to-nir/service/Request.hpp"
#include "../../cpp/air-to-nir/service/Reply.hpp"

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
    static const bool enabled = [] {
        const char *v = getenv("NM_A830_AIR_SERVICE");
        return v && !strcmp(v, "1");
    }();
    return enabled;
#endif
}

static char nmAirKey;
static char nmAirContext;
static constexpr NSUInteger nmAirFlags = (1u << 3) | (1u << 4) | (1u << 8);
static inline Class nm_v2_device_superclass(void);

@interface NMAirService : NSObject {
@public
    dispatch_semaphore_t _available;
    dispatch_queue_t _worker;
    MTLCompiler *_compiler;
    id<MTLFunction> _entry;
}
@end
@implementation NMAirService
- (instancetype)init {
    if ((self = [super init])) {
        _available = dispatch_semaphore_create(1);
        _worker = dispatch_queue_create("org.deanu.nm.air", DISPATCH_QUEUE_SERIAL);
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
- (int)maximumCompilerProcessesCount { return 1; }
- (int)defaultCompilerProcessesCount { return 1; }
- (MTLCompiler *)newCompilerWithFlags:(NSUInteger)flags {
    const uint32_t chip = nm_v2_device_chip_id(self);
    if (chip != NM_AIR_CHIP_ADRENO_830 && chip != NM_AIR_CHIP_ADRENO_830_KGSL) return nil;
    NSBundle *bundle = [NSBundle bundleForClass:[NMAirService class]];
    NSString *path = [bundle pathForResource:@"libNMAirCompiler" ofType:@"dylib"];
    NSURL *url = [bundle URLForResource:@"compiler" withExtension:@"identity"];
    NSData *identity = url ? [NSData dataWithContentsOfURL:url] : nil;
    if (!path || identity.length != 32) return nil;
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

// Metal owns the service connection. A private compute entry transports the
// driver key for any AIR stage. It never enters an application pipeline or IB.
static NSData *nm_air_service_request(NMAirService *s, id device, NSData *data, NSError **error) {
    MTLCompiler *compiler = [(NMAirDeviceCallbacks *)device compiler];
    if (!compiler || ![compiler respondsToSelector:
        @selector(newComputePipelineStateWithDescriptorInternal:options:pipelineCache:destinationBinaryArchive:reflection:error:compilerTask:completionHandler:)])
        return nil;
    if (!s->_entry) {
        Class base = nm_v2_device_superclass();
        SEL sel = @selector(newLibraryWithSource:options:error:);
        if (!base || !class_respondsToSelector(base, sel)) return nil;
        struct objc_super sup = {device, base};
        auto send = (void *(*)(struct objc_super *, SEL, NSString *, MTLCompileOptions *, NSError **))objc_msgSendSuper;
        id<MTLLibrary> lib = CFBridgingRelease(send(&sup, sel,
            @"#include <metal_stdlib>\nusing namespace metal;\nkernel void nm_air_request() {}", nil, error));
        if (!lib || [lib isKindOfClass:NMV2Library.class]) return nil;
        s->_entry = [lib newFunctionWithName:@"nm_air_request"];
        if (!s->_entry) return nil;
    }
    MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
    desc.computeFunction = s->_entry;
    objc_setAssociatedObject(s->_entry, &nmAirKey, data, OBJC_ASSOCIATION_RETAIN);
    @try {
        id result = [compiler newComputePipelineStateWithDescriptorInternal:desc options:0
            pipelineCache:nil destinationBinaryArchive:nil reflection:nullptr error:error
            compilerTask:nil completionHandler:nil];
        return [result isKindOfClass:NMAirResult.class] ? ((NMAirResult *)result).blob : nil;
    } @finally {
        objc_setAssociatedObject(s->_entry, &nmAirKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

static NmAirStatus nm_air_remote_compile(id device, uint32_t chip, const NmAirCompileRequest &req,
                                         const NmAirCacheKey &key, NmAirCompiledShader &out) try {
    if (!device) return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    NMAirService *s = nm_air_service(device);
    // Bound both admission and service time. A stalled worker keeps its slot
    // until it exits; late replies cannot touch the caller's shader or cache.
    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(s->_available, deadline)) return NM_AIR_ERR_BACKEND_UNAVAILABLE;
    __block NSData *reply = nil;
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSData *payload;
    try {
        auto wire = nm::service::encode(chip, req);
        payload = [NSData dataWithBytes:wire.data() length:wire.size()];
    } catch (...) {
        dispatch_semaphore_signal(s->_available);
        return NM_AIR_ERR_INVALID_ARGUMENT;
    }
    dispatch_async(s->_worker, ^{
        @autoreleasepool {
            @try {
                NSError *err = nil;
                reply = nm_air_service_request(s, device, payload, &err);
                failure = err;
            } @catch (NSException *e) {
                failure = nm_make_error(NM_V2_ERR_BACKEND, e.reason ?: @"Metal compiler exception");
            } @finally {
                dispatch_semaphore_signal(done);
                dispatch_semaphore_signal(s->_available);
            }
        }
    });
    if (dispatch_semaphore_wait(done, deadline)) return NM_AIR_ERR_BACKEND_UNAVAILABLE;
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
        nm_v2_diag_logf("air-service validated request=%zu reply=%zu", (size_t)payload.length, (size_t)reply.length);
    return NM_AIR_OK;
} catch (...) { return NM_AIR_ERR_BACKEND_UNAVAILABLE; }
