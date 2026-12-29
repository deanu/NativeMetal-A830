// SPDX-License-Identifier: MIT
// NMV2StateObjects.mm — Base object, resource group, GL drawable, binary archive, sampler & depth-stencil states.

#import "NMV2HotInline.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

@implementation NMV2Object
+ (void)initialize {
    if (self == [NMV2Object class]) {
        nm_v2_register_spi_protocols();
    }
}
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _globalTraceObjectID = nm_v2_next_trace_id();
    return self;
}
- (uint64_t)globalTraceObjectID {
    return _globalTraceObjectID;
}
+ (const char *)nmV2ReferenceIOGPUClassName {
    return nullptr;
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    // A null reference class still gets the conformed-protocol fallback.
    if (nm_v2_resolve_ref_instance_method(self, sel, [self nmV2ReferenceIOGPUClassName])) {
        return YES;
    }
    return [super resolveInstanceMethod:sel];
}
@end

@implementation NMV2ResourceGroup
- (BOOL)containsResource:(id<MTLResource>)resource {
    if (!resource || !_resources) return NO;
    return [_resources containsObject:resource];
}
@end

static inline NMV2DeviceState *nm_v2_state(id device);

static mach_port_t nm_v2_iosurface_create_mach_port_no_usecount(IOSurfaceRef surf) {
    if (!surf) return MACH_PORT_NULL;
    using CreatePortWithOptsFn = mach_port_t (*)(IOSurfaceRef, uint64_t);
    static CreatePortWithOptsFn sFn = nullptr;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        sFn = (CreatePortWithOptsFn)dlsym(RTLD_DEFAULT, "IOSurfaceCreateMachPortWithOptions");
    });
    // Option bit 1 (0x2): IOSurfaceSendRight::init skips increment_use_count_for_category(0) so
    // IOSurfaceIsInUse() remains 0 until WindowServer/CAImageQueue actively holds a presented frame.
    if (sFn) return sFn(surf, 2ULL);
    return IOSurfaceCreateMachPort(surf);
}

NMV2_PRIVATE io_connect_t nm_v2_device_gl_connect(NMV2DeviceState *st) {
    if (!st || st->_usesGpuAbiV16 || !st->_acceleratorPort) return 0;
    NMV2UnfairGuard guard(&st->_glSurfaceLock);
    if (st->_glSurfaceConnect) return st->_glSurfaceConnect;
    io_connect_t conn = 0;
    if (IOServiceOpen(st->_acceleratorPort, mach_task_self(), 0u, &conn) == KERN_SUCCESS && conn) {
        st->_glSurfaceConnect = conn;
    }
    return st->_glSurfaceConnect;
}
NMV2_PRIVATE int nm_v2_gl_window(NMV2DeviceState *st, uint32_t sid, uint64_t *mode,
                           uint32_t *width, uint32_t *height) {
    uint32_t m, w, h;
    int rc = nm_v2_find_window(st->_dev, sid, &m, &w, &h);
    if (rc) return rc;
    if (!w || !h) return (int)kIOReturnNotReady;
    if (mode) *mode = m;
    if (width) *width = w;
    if (height) *height = h;
    return 0;
}

struct NMV2GLFormat { uint32_t code, bytes; };
static NMV2GLFormat nm_v2_gl_format(uint64_t mode) {
    switch (mode & 15u) {
        case 11: return {'l64r', 8};
        case 12: return {'RGhA', 8};
        case 13: return {'RGfA', 16};
        case 15: return {'l10r', 4};
        default: return {'BGRA', 4};
    }
}
@implementation NMV2GLDrawable
- (instancetype)initWithDevice:(id)device {
    self = [super init];
    if (!self) return nil;
    _device = device;
    _st = nm_v2_state(device);
    _swapInterval = 1;
    return self;
}
- (void)_clearLocked {
    // v16 owns its slots in the kernel. Only the legacy broker needs an unregister.
    if (_sid && _regGen && !_st->_usesGpuAbiV16) {
        io_connect_t conn = nm_v2_device_gl_connect(_st);
        if (conn) {
            const uint64_t unregIn[2] = { (uint64_t)_sid, _regGen };
            (void)IOConnectCallScalarMethod(conn, kNMV2GlSelBrokerUnreg, unregIn, 2u, nullptr, nullptr);
        }
    }
    for (unsigned i = 0; i < 2u; ++i) {
        if (_ports[i] != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), _ports[i]);
            _ports[i] = MACH_PORT_NULL;
        }
        if (_surfs[i] != nullptr) {
            CFRelease(_surfs[i]);
            _surfs[i] = nullptr;
        }
    }
    _sid = 0u;
    _regGen = 0ULL;
    _width = 0u;
    _height = 0u;
    _surfaceWidth = 0u;
    _surfaceHeight = 0u;
    _colorDepthMode = 0u;
    _windowMode = 0ULL;
}
- (void)dealloc {
    NMV2UnfairGuard guard(&_lock);
    [self _clearLocked];
}
- (int)clearDrawable {
    NMV2UnfairGuard guard(&_lock);
    [self _clearLocked];
    return 0;
}
- (uint32_t)width {
    NMV2UnfairGuard guard(&_lock);
    return _width;
}
- (uint32_t)height {
    NMV2UnfairGuard guard(&_lock);
    return _height;
}
- (uint32_t)surfaceWidth {
    NMV2UnfairGuard guard(&_lock);
    return _surfaceWidth;
}
- (uint32_t)surfaceHeight {
    NMV2UnfairGuard guard(&_lock);
    return _surfaceHeight;
}
- (uint64_t)windowMode {
    NMV2UnfairGuard guard(&_lock);
    return _windowMode;
}
- (int)setSwapRectX:(uint32_t)x y:(uint32_t)y w:(uint32_t)w h:(uint32_t)h {
    NMV2UnfairGuard guard(&_lock);
    _swapRect[0] = x;
    _swapRect[1] = y;
    _swapRect[2] = w;
    _swapRect[3] = h;
    return 0;
}
- (int)setSwapInterval:(int32_t)interval limit:(int32_t)limit {
    NMV2UnfairGuard guard(&_lock);
    _swapInterval = interval;
    _swapLimit = limit;
    return 0;
}
- (int)signalSharedEvent:(id)sharedEvent value:(uint64_t)value operation:(uint64_t)operation {
    (void)operation;
    if (sharedEvent && [sharedEvent respondsToSelector:@selector(setSignaledValue:)]) {
        [(id<MTLSharedEvent>)sharedEvent setSignaledValue:value];
    }
    return 0;
}
- (int)setDrawableSurface:(uint32_t)sid
                     mode:(uint64_t)mode
           colorDepthMode:(uint32_t)colorDepthMode
                     face:(uint32_t)face
                    level:(uint32_t)level
                 volatile:(uint32_t)isVolatile
              fixedSource:(uint32_t)fixedSource
             scaleOptions:(uint32_t)scaleOptions
              scaledWidth:(uint32_t)scaledWidth
             scaledHeight:(uint32_t)scaledHeight {
    (void)face;
    (void)level;
    (void)isVolatile;
    NMV2UnfairGuard guard(&_lock);
    if (_st && _st->_usesGpuAbiV16) {
        [self _clearLocked];
        uint64_t foundMode;
        uint32_t w, h;
        int rc = nm_v2_gl_window(_st, sid, &foundMode, &w, &h);
        if (rc) return rc;
        if (colorDepthMode != UINT32_MAX && colorDepthMode != (foundMode & 15u))
            return (int)kIOReturnBadArgument;
        const uint32_t bw = (scaleOptions & 2u) ? scaledWidth : w;
        const uint32_t bh = (scaleOptions & 2u) ? scaledHeight : h;
        if (!bw || !bh || bw > kNMV2GlMaxDrawableDim || bh > kNMV2GlMaxDrawableDim)
            return (int)kIOReturnBadArgument;
        _sid = sid;
        _windowMode = foundMode;
        _surfaceWidth = w;
        _surfaceHeight = h;
        _width = bw;
        _height = bh;
        return 0;
    }
    if (sid == 0u) {
        [self _clearLocked];
        return 0;
    }
    io_connect_t conn = nm_v2_device_gl_connect(_st);
    if (!conn && !kNMV2AllowNullAcceleratorPort) {
        return (int)kIOReturnNotReady;
    }
    uint32_t kw = 0u, kh = 0u;
    uint64_t kmode = 0ULL;
    if (conn) {
        const uint64_t inSid = (uint64_t)sid;
        uint64_t out[4] = {};
        uint32_t outCnt = 4u;
        if (IOConnectCallScalarMethod(conn, kNMV2GlSelBrokerQuery, &inSid, 1u, out, &outCnt) == KERN_SUCCESS &&
            outCnt >= 4u && out[0] != 0ULL) {
            kw = (uint32_t)out[1];
            kh = (uint32_t)out[2];
            kmode = out[3];
        }
    }
    uint32_t backingW = (fixedSource && scaledWidth > 0u) ? scaledWidth : (kw > 0u ? kw : scaledWidth);
    uint32_t backingH = (fixedSource && scaledHeight > 0u) ? scaledHeight : (kh > 0u ? kh : scaledHeight);
    if (backingW == 0u) backingW = 1u;
    if (backingH == 0u) backingH = 1u;
    if (backingW > kNMV2GlMaxDrawableDim) backingW = kNMV2GlMaxDrawableDim;
    if (backingH > kNMV2GlMaxDrawableDim) backingH = kNMV2GlMaxDrawableDim;
    const uint32_t surfW = (kw > 0u && kw <= kNMV2GlMaxDrawableDim) ? kw : backingW;
    const uint32_t surfH = (kh > 0u && kh <= kNMV2GlMaxDrawableDim) ? kh : backingH;
    const uint64_t effMode = mode ? mode : kmode;

    if (_sid == sid && _width == backingW && _height == backingH &&
        _colorDepthMode == colorDepthMode && _windowMode == effMode &&
        _surfs[0] != nullptr && _surfs[1] != nullptr && (!conn || _regGen != 0ULL)) {
        _surfaceWidth = surfW;
        _surfaceHeight = surfH;
        return 0;
    }

    uint32_t pixelFormat = 'BGRA';
    uint32_t bpp = 4u;
    if (colorDepthMode == 0x0bu || colorDepthMode == 0x0cu) {
        pixelFormat = 'RGhA';
        bpp = 8u;
    } else if (colorDepthMode == 0x0du) {
        pixelFormat = 'RGfA';
        bpp = 16u;
    } else if (colorDepthMode == 0x0fu) {
        pixelFormat = 'R10k';
        bpp = 4u;
    }
    const size_t rawRow = (size_t)backingW * (size_t)bpp;
    const size_t bytesPerRow = (rawRow + 255u) & ~(size_t)255u;
    const size_t alignedH = ((size_t)backingH + 3u) & ~(size_t)3u;
    if (bytesPerRow == 0u || alignedH == 0u || bytesPerRow > (SIZE_MAX / alignedH)) {
        return (int)kIOReturnNoMemory;
    }
    const size_t allocSize = bytesPerRow * alignedH;
    // R12: 4-row-padded allocSize satisfies A740 16x4 GMEM alignment (e.g. 3048x1706 -> 1708 rows),
    // and WriteCombine cache mode makes GL drawable pages non-cacheable in pmap (Adreno740 import nc:
    // zero submit clean + zero complete invalidate across mid-frame flushes while staying CPU-safe).
    NSDictionary *baseProps = @{
        (__bridge NSString *)kIOSurfaceWidth: @(backingW),
        (__bridge NSString *)kIOSurfaceHeight: @(backingH),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @(bpp),
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(bytesPerRow),
        (__bridge NSString *)kIOSurfaceAllocSize: @(allocSize),
        (__bridge NSString *)kIOSurfacePixelFormat: @(pixelFormat),
    };
    NSMutableDictionary *wcProps = [baseProps mutableCopy];
    wcProps[(__bridge NSString *)kIOSurfaceCacheMode] = @(kIOMapWriteCombineCache);

    IOSurfaceRef newSurfs[2] = { nullptr, nullptr };
    mach_port_t newPorts[2] = { MACH_PORT_NULL, MACH_PORT_NULL };
    auto dropNew = [&]() {
        for (unsigned i = 0; i < 2u; ++i) {
            if (newPorts[i] != MACH_PORT_NULL) {
                mach_port_deallocate(mach_task_self(), newPorts[i]);
                newPorts[i] = MACH_PORT_NULL;
            }
            if (newSurfs[i] != nullptr) {
                CFRelease(newSurfs[i]);
                newSurfs[i] = nullptr;
            }
        }
    };
    for (unsigned i = 0; i < 2u; ++i) {
        newSurfs[i] = IOSurfaceCreate((__bridge CFDictionaryRef)wcProps);
        if (!newSurfs[i]) {
            newSurfs[i] = IOSurfaceCreate((__bridge CFDictionaryRef)baseProps);
        }
        if (!newSurfs[i]) {
            dropNew();
            return (int)kIOReturnNoMemory;
        }
        newPorts[i] = nm_v2_iosurface_create_mach_port_no_usecount(newSurfs[i]);
        if (newPorts[i] == MACH_PORT_NULL) {
            dropNew();
            return (int)kIOReturnNoMemory;
        }
    }

    uint64_t newGen = 0ULL;
    if (conn) {
        const uint64_t regIn[4] = { (uint64_t)sid, (uint64_t)newPorts[0], (uint64_t)newPorts[1], effMode };
        uint64_t outGen = 0ULL;
        uint32_t outCnt = 1u;
        const kern_return_t kr = IOConnectCallScalarMethod(conn, kNMV2GlSelBrokerRegPorts, regIn, 4u, &outGen, &outCnt);
        if (kr != KERN_SUCCESS || outCnt < 1u || outGen == 0ULL) {
            dropNew();
            return (int)(kr != KERN_SUCCESS ? kr : kIOReturnError);
        }
        newGen = outGen;
    } else {
        newGen = _regGen + 1ULL;
    }

    // Atomic replacement succeeded: unregister any prior distinct sid before releasing old ports/IOSurfaces.
    if (_sid != 0u && _sid != sid && _regGen != 0ULL && conn) {
        const uint64_t unregIn[2] = { (uint64_t)_sid, _regGen };
        (void)IOConnectCallScalarMethod(conn, kNMV2GlSelBrokerUnreg, unregIn, 2u, nullptr, nullptr);
    }
    for (unsigned i = 0; i < 2u; ++i) {
        if (_ports[i] != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), _ports[i]);
        }
        if (_surfs[i] != nullptr) {
            CFRelease(_surfs[i]);
        }
        _surfs[i] = newSurfs[i];
        _ports[i] = newPorts[i];
    }
    _sid = sid;
    _regGen = newGen;
    _width = backingW;
    _height = backingH;
    _surfaceWidth = surfW;
    _surfaceHeight = surfH;
    _colorDepthMode = colorDepthMode;
    _windowMode = effMode;
    return 0;
}
- (IOSurfaceRef)lookupIOSurfaceAtIndex:(uint64_t)index CF_RETURNS_RETAINED {
    NMV2UnfairGuard guard(&_lock);
    if (index >= 2u) return nullptr;
    if (_st && _st->_usesGpuAbiV16) {
        if (!_sid) return nullptr;
        // Serialize query/create/register across drawables sharing this device.
        NMV2UnfairGuard deviceGuard(&_st->_glSurfaceLock);
        const auto slot = [&](uint32_t surface, uint32_t *held) {
            return nm_v2_window_image(_st->_dev, _sid, (uint32_t)index, _surfaceWidth,
                                      _surfaceHeight, surface, held);
        };
        uint32_t held = 0;
        if (slot(0, &held)) return nullptr;
        const auto format = nm_v2_gl_format(_windowMode);
        const size_t align = [(id<NMV2GLAlignment>)_device linearTextureAlignmentBytes];
        if (!align) return nullptr;
        if (held) {
            IOSurfaceRef image = IOSurfaceLookup(held);
            if (image) {
                if (IOSurfaceGetWidth(image) == _width && IOSurfaceGetHeight(image) == _height &&
                    IOSurfaceGetPixelFormat(image) == format.code &&
                    IOSurfaceGetBytesPerRow(image) % align == 0)
                    return image;
                CFRelease(image);
            }
        }
        const size_t row = (_width * format.bytes + align - 1) / align * align;
        IOSurfaceRef image = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (__bridge NSString *)kIOSurfaceWidth: @(_width),
            (__bridge NSString *)kIOSurfaceHeight: @(_height),
            (__bridge NSString *)kIOSurfacePixelFormat: @(format.code),
            (__bridge NSString *)kIOSurfaceBytesPerElement: @(format.bytes),
            (__bridge NSString *)kIOSurfaceBytesPerRow: @(row),
        });
        if (!image) return nullptr;
        const uint32_t candidate = IOSurfaceGetID(image);
        if (!candidate || slot(candidate, &held) || held != candidate) {
            CFRelease(image);
            return nullptr;
        }
        // Lookup/Create already yields +1. Never cache a v16 image across resize.
        return image;
    }
    if (!_surfs[index]) return nullptr;
    CFRetain(_surfs[index]);
    return _surfs[index];
}
@end
@implementation NMV2BinaryArchive
@synthesize label = _label;
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLBinaryArchive"; }
- (id<MTLDevice>)device { return _device; }
- (void)dealloc {
#if NM_V2_HAS_AIR_CACHE
    NMV2_LOCK(self) {
        if (_archive) {
            nm_air_archive_destroy(_archive);
            _archive = nullptr;
        }
    }
#endif
}
- (BOOL)addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                            error:(NSError **)error {
#if NM_V2_HAS_AIR_CACHE
    id<MTLDevice> dev = _device;
    if (!dev || !descriptor || !descriptor.computeFunction) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid compute pipeline descriptor for binary archive");
        return NO;
    }
    NmV2AirSpecOpts opts{};
    BOOL storeFailed = NO;
    opts.storeToArchive = self;
    opts.outArchiveStoreFailed = &storeFailed;
    if (descriptor.maxTotalThreadsPerThreadgroup > 0) {
        opts.csRequiredThreads = (uint32_t)descriptor.maxTotalThreadsPerThreadgroup;
    }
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
                return NO;
            }
            const NSUInteger bi = ad.bufferIndex;
            if (bi >= 31) {
                if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"compute stage_in bufferIndex out of range");
                return NO;
            }
            MTLBufferLayoutDescriptor *bl = sid.layouts[bi];
            stageInput.attributes[a].format = fmt;
            stageInput.attributes[a].buffer_index = (uint32_t)bi;
            stageInput.attributes[a].offset = (uint32_t)ad.offset;
            stageInput.attributes[a].stride = bl ? (uint32_t)bl.stride : 0u;
            stageInput.attributes[a].axis = (bl && bl.stepFunction == MTLStepFunctionThreadPositionInGridY) ? 1u : 0u;
            usedBufMask |= (1u << (uint32_t)bi);
            anyStageAttr = YES;
        }
        if (anyStageAttr) {
            uint32_t freeSlot = 30u;
            while (freeSlot > 0u && (usedBufMask & (1u << freeSlot)) != 0u) --freeSlot;
            stageInput.region_buffer = freeSlot;
            opts.stageInput = &stageInput;
        }
    }
    id<MTLComputePipelineState> pso =
        [(NMV2DeviceMethods *)dev _newComputePipelineStateWithFunction:descriptor.computeFunction
                                                       linkedFunctions:descriptor.linkedFunctions
                                                    preloadedLibraries:descriptor.preloadedLibraries
                                                                 label:descriptor.label
                                                     localSizeOverride:nullptr
                                                              specOpts:&opts
                                                                 error:error];
    if (!pso || storeFailed) {
        if (error && !*error) {
            *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
                                         code:MTLBinaryArchiveErrorCompilationFailure
                                     userInfo:@{NSLocalizedDescriptionKey: @"failed to add compute pipeline to binary archive"}];
        }
        return NO;
    }
    return YES;
#else
    (void)descriptor;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"MTLBinaryArchive is unsupported");
    return NO;
#endif
}
- (BOOL)addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                           error:(NSError **)error {
#if NM_V2_HAS_AIR_CACHE
    id<MTLDevice> dev = _device;
    if (!dev || !descriptor) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid render pipeline descriptor for binary archive");
        return NO;
    }
    id<MTLRenderPipelineState> pso =
        [(NMV2DeviceMethods *)dev _newRenderPipelineStateWithDescriptor:descriptor
                                                                xrInputs:NMV2XRMasks{}
                                                                options:MTLPipelineOptionNone
                                                         storeToArchive:self
                                                                  error:error];
    return (pso != nil);
#else
    (void)descriptor;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"MTLBinaryArchive is unsupported");
    return NO;
#endif
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error {
#if NM_V2_HAS_AIR_CACHE
    if (!url) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"binary archive URL is nil");
        return NO;
    }
    uint8_t *bytes = nullptr;
    size_t size = 0u;
    NmAirCacheStatus sst = NM_AIR_CACHE_ERR_INVALID;
    NMV2_LOCK(self) {
        if (_archive) {
            sst = nm_air_archive_serialize(_archive, &bytes, &size);
        }
    }
    if (sst != NM_AIR_CACHE_STORED || !bytes || size == 0u) {
        if (bytes) nm_air_archive_free_bytes(bytes);
        if (error) {
            *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
                                         code:MTLBinaryArchiveErrorInternalError
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"binary archive serialize failed (status=%d)", (int)sst]}];
        }
        return NO;
    }
    NSData *data = [NSData dataWithBytes:bytes length:size];
    nm_air_archive_free_bytes(bytes);
    return [data writeToURL:url options:NSDataWritingAtomic error:error];
#else
    (void)url;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"MTLBinaryArchive is unsupported");
    return NO;
#endif
}
- (BOOL)addTileRenderPipelineFunctionsWithDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor error:(NSError **)error {
    (void)descriptor;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"tile pipelines in binary archive are unsupported");
    return NO;
}
- (BOOL)addMeshRenderPipelineFunctionsWithDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor error:(NSError **)error {
    (void)descriptor;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"mesh pipelines in binary archive are unsupported");
    return NO;
}
- (BOOL)addFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor library:(id<MTLLibrary>)library error:(NSError **)error {
    (void)descriptor; (void)library;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"standalone functions in binary archive are unsupported");
    return NO;
}
- (BOOL)addLibraryWithDescriptor:(MTLStitchedLibraryDescriptor *)descriptor error:(NSError **)error {
    (void)descriptor;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"stitched libraries in binary archive are unsupported");
    return NO;
}
@end
@implementation NMV2SamplerState
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLSamplerState"; }
- (id<MTLDevice>)device { return _device; }
- (MTLPixelFormat)pixelFormat { return MTLPixelFormatInvalid; }
- (MTLResourceID)gpuResourceID {
    uint32_t slot = __atomic_load_n(&_tier2SmpSlot, __ATOMIC_ACQUIRE);
    if (slot == 0u) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            const uint32_t newSlot = [st _allocTier2SmpSlotWithDwords:_a740Descriptor];
            if (newSlot != 0u) {
                uint32_t expected = 0u;
                if (__atomic_compare_exchange_n(&_tier2SmpSlot, &expected, newSlot, false,
                                                __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
                    slot = newSlot;
                } else {
                    [st _freeTier2SmpSlot:newSlot];
                    slot = expected;
                }
            }
        }
    }
    return MTLResourceID{slot ? (uint64_t)slot : _globalTraceObjectID};
}
- (uint64_t)gpuHandle { return [self gpuResourceID]._impl; }
- (uint64_t)gpuAddress { return 0; }
- (NSUInteger)resourceIndex { return 0; }
- (uint64_t)uniqueIdentifier { return _globalTraceObjectID; }
- (void)dealloc {
    if (_tier2SmpSlot != 0u) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) [st _freeTier2SmpSlot:_tier2SmpSlot];
        _tier2SmpSlot = 0u;
    }
}
@end

@implementation NMV2DepthStencilState
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLDepthStencilState"; }
- (id<MTLDevice>)device { return _device; }
- (BOOL)readsDepth { return (_depthTestEnable != 0); }
- (BOOL)writesDepth { return (_depthWriteEnable != 0); }
- (BOOL)readsStencil { return (_stencilEnable != 0); }
- (BOOL)writesStencil {
    return (_stencilEnable != 0 && (_stencilFrontWriteMask != 0 || _stencilBackWriteMask != 0));
}
- (MTLResourceID)gpuResourceID { return MTLResourceID{_globalTraceObjectID}; }
- (NSUInteger)resourceIndex { return 0; }
- (uint64_t)uniqueIdentifier { return _globalTraceObjectID; }
@end

#pragma clang diagnostic pop
