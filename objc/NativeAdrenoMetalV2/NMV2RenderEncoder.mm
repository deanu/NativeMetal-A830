// SPDX-License-Identifier: MIT
// NMV2RenderEncoder.mm — YCbCr GPU converter & Render/Deferred/Parallel Command Encoders.
// Hot-path invariant: entire per-draw submission loop remains in this single translation unit.

#import "NMV2HotInline.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

#include "nm_ycbcr_2p_metallib.h"

// WindowServer two-plane YCbCr IOSurface GPU converter:
// Adreno TPL1 FMT6_R8_G8B8_2PLANE_420_UNORM / FMT6_P010 output raw (Y, Cb, Cr) without hardware
// YCbCr->RGB matrix conversion, and air-ir3 has no YCbCr->RGB shader lowering. WindowServer's
// private Metal YCbCr pixel formats (500/502/503/520/522/523 8-bit RGB, 505/506/507 10-bit RGB,
// and 540..545 raw code channels R=Cr, G=Y, B=Cb) expect converted RGB or Cr/Y/Cb channels and
// draw black if refused. Wrap the IOSurface's Y and UV planes zero-copy (R8/R16 + RG8/RG16) and
// run a 3-vertex fullscreen GPU render pass (~2.5 ms GPU, ~0.1 ms non-blocking CPU on Ring 0)
// into a cached Private UBWC RGBA8 / RGB10A2 target, refreshing on fragment bind whenever the
// IOSurface seed or sparse luma checksum changes (60/120 Hz smooth aerials & video).
// Conversion state lives on each converted NMV2Texture (NMV2YCbCrConvBox) so there is NO
// fixed slot-eviction limit (CAImageQueue + VideoToolbox commonly keep 12-16 surfaces in flight)
// and zero leak when WindowServer releases a texture.
struct NMV2YCbCrGpuPipeline {
    id<MTLRenderPipelineState> pso8;
    id<MTLRenderPipelineState> pso10;
    id<MTLSamplerState> sampler;
    bool initialized;
};

@implementation NMV2YCbCrConvBox
- (void)dealloc {
    if (_source) {
        CFRelease(_source);
        _source = nullptr;
    }
}
@end

struct NMV2YCbCrWeakEntry {
    uint32_t surfaceId;
    uint32_t format;
    __weak NMV2Texture *texture;
};

static std::mutex gNmV2ConvertedYCbCrLock;
static std::vector<NMV2YCbCrWeakEntry> gNmV2YCbCrLive;
static NMV2YCbCrGpuPipeline gNmV2YCbCrPipe{};
static std::atomic<uint64_t> gNmV2YCbCrStatMade{0ULL};
static std::atomic<uint64_t> gNmV2YCbCrStatReused{0ULL};
static std::atomic<uint64_t> gNmV2YCbCrStatSeedRefresh{0ULL};
static std::atomic<uint64_t> gNmV2YCbCrStatSumRefresh{0ULL};
static thread_local bool gNmV2InYCbCrGpuPass = false;

static bool nm_v2_ensure_ycbcr_gpu_pipeline(id<MTLDevice> device,
                                            id<MTLRenderPipelineState> *outPso8,
                                            id<MTLRenderPipelineState> *outPso10,
                                            id<MTLSamplerState> *outSampler) {
    {
        std::lock_guard<std::mutex> lock(gNmV2ConvertedYCbCrLock);
        if (gNmV2YCbCrPipe.initialized) {
            if (!gNmV2YCbCrPipe.pso8 || !gNmV2YCbCrPipe.pso10 || !gNmV2YCbCrPipe.sampler) return false;
            *outPso8 = gNmV2YCbCrPipe.pso8;
            *outPso10 = gNmV2YCbCrPipe.pso10;
            *outSampler = gNmV2YCbCrPipe.sampler;
            return true;
        }
    }
    NSError *err = nil;
    dispatch_data_t dd = dispatch_data_create(kNmV2YCbCr2PMetallib, kNmV2YCbCr2PMetallibSize,
                                              nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> lib = dd ? [device newLibraryWithData:dd error:&err] : nil;
    id<MTLFunction> vs = lib ? [lib newFunctionWithName:@"nm_ycbcr_vs"] : nil;
    id<MTLFunction> fs = lib ? [lib newFunctionWithName:@"nm_ycbcr_fs"] : nil;
    id<MTLRenderPipelineState> pso8 = nil;
    id<MTLRenderPipelineState> pso10 = nil;
    if (vs && fs) {
        MTLRenderPipelineDescriptor *rpd8 = [[MTLRenderPipelineDescriptor alloc] init];
        rpd8.vertexFunction = vs;
        rpd8.fragmentFunction = fs;
        rpd8.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        pso8 = [device newRenderPipelineStateWithDescriptor:rpd8 error:&err];

        MTLRenderPipelineDescriptor *rpd10 = [[MTLRenderPipelineDescriptor alloc] init];
        rpd10.vertexFunction = vs;
        rpd10.fragmentFunction = fs;
        rpd10.colorAttachments[0].pixelFormat = MTLPixelFormatRGB10A2Unorm;
        pso10 = [device newRenderPipelineStateWithDescriptor:rpd10 error:&err];
    }
    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> samp = [device newSamplerStateWithDescriptor:sd];

    std::lock_guard<std::mutex> lock(gNmV2ConvertedYCbCrLock);
    if (!gNmV2YCbCrPipe.initialized) {
        gNmV2YCbCrPipe.pso8 = pso8;
        gNmV2YCbCrPipe.pso10 = pso10;
        gNmV2YCbCrPipe.sampler = samp;
        gNmV2YCbCrPipe.initialized = true;
    }
    if (!gNmV2YCbCrPipe.pso8 || !gNmV2YCbCrPipe.pso10 || !gNmV2YCbCrPipe.sampler) return false;
    *outPso8 = gNmV2YCbCrPipe.pso8;
    *outPso10 = gNmV2YCbCrPipe.pso10;
    *outSampler = gNmV2YCbCrPipe.sampler;
    return true;
}

// 24-word (12 rows x 2 columns x 8 bytes) sparse Y-plane 64-bit FNV-1a content fingerprint.
// Detects hardware video decoder (VtHost / CVPixelBuffer) in-place DMA frame updates that
// recycle pooled IOSurfaces without incrementing IOSurfaceGetSeed().
static uint64_t nm_v2_ycbcr_sparse_y_fingerprint(IOSurfaceRef surface) {
    if (!surface || IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
        return 0ULL;
    }
    const uint8_t *y = (const uint8_t *)IOSurfaceGetBaseAddressOfPlane(surface, 0);
    const size_t bpr = IOSurfaceGetBytesPerRowOfPlane(surface, 0);
    const size_t w = IOSurfaceGetWidthOfPlane(surface, 0);
    const size_t bpe = IOSurfaceGetBytesPerElementOfPlane(surface, 0);
    const size_t h = IOSurfaceGetHeightOfPlane(surface, 0);
    uint64_t hash = 0ULL;
    if (y && bpr > 0u && h > 0u) {
        const size_t rowBytes = (w > 0u && bpe > 0u) ? (w * bpe) : bpr;
        const size_t effRow = (rowBytes <= bpr) ? rowBytes : bpr;
        hash = 14695981039346656037ULL;
        if (effRow >= 16u) {
            const size_t x0 = ((effRow / 3u) & ~(size_t)7u);
            const size_t x1 = (((effRow * 2u) / 3u) & ~(size_t)7u);
            const size_t safeX0 = (x0 + 8u <= effRow) ? x0 : 0u;
            const size_t safeX1 = (x1 + 8u <= effRow) ? x1 : (effRow - 8u);
            for (size_t r = 0u; r < 12u; ++r) {
                const size_t rowIdx = (h * (r + 1u)) / 13u;
                const uint8_t *yr = y + ((rowIdx < h) ? rowIdx : (h - 1u)) * bpr;
                uint64_t w0 = 0ULL, w1 = 0ULL;
                memcpy(&w0, yr + safeX0, sizeof(w0));
                memcpy(&w1, yr + safeX1, sizeof(w1));
                hash ^= w0;
                hash *= 1099511628211ULL;
                hash ^= w1;
                hash *= 1099511628211ULL;
            }
        } else {
            const size_t stepR = (h >= 8u) ? (h / 8u) : 1u;
            for (size_t r = 0u; r < h; r += stepR) {
                const uint8_t *yr = y + r * bpr;
                for (size_t x = 0u; x < effRow; ++x) {
                    hash ^= (uint64_t)yr[x];
                    hash *= 1099511628211ULL;
                }
            }
        }
        if (hash == 0ULL) hash = 1ULL;
    }
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
    return hash;
}

static bool nm_v2_gpu_convert_ycbcr_planes(id<MTLDevice> device,
                                           id<MTLTexture> yTex,
                                           id<MTLTexture> uvTex,
                                           id<MTLTexture> rawTex,
                                           unsigned bits,
                                           const NMV2YCbCrGpuParams &params) {
    if (!device || !yTex || !uvTex || !rawTex || gNmV2InYCbCrGpuPass) return false;
    gNmV2InYCbCrGpuPass = true;
    struct Guard { ~Guard() { gNmV2InYCbCrGpuPass = false; } } guard;
    NMV2DeviceState *st = nm_v2_state(device);
    if (!st) return false;
    id<MTLRenderPipelineState> pso8 = nil, pso10 = nil;
    id<MTLSamplerState> samp = nil;
    if (!nm_v2_ensure_ycbcr_gpu_pipeline(device, &pso8, &pso10, &samp)) return false;
    id<MTLCommandQueue> q = [st _internalUploadQueueForDevice:device];
    if (!q) return false;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (!cb) return false;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rawTex;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (!enc) return false;
    [enc setRenderPipelineState:(bits == 8u ? pso8 : pso10)];
    [enc setFragmentTexture:yTex atIndex:0];
    [enc setFragmentTexture:uvTex atIndex:1];
    [enc setFragmentSamplerState:samp atIndex:0];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    // WindowServer shares Ring 0 (FIFO). `commitAndWaitUntilSubmitted` guarantees kernel Ring 0
    // submission strictly before WindowServer submits its composite CB, without waiting for GPU completion.
    return [(NMV2CommandBuffer *)cb commitAndWaitUntilSubmitted] ? true : false;
}

static void nm_v2_refresh_converted_ycbcr_box(NMV2YCbCrConvBox *conv, NMV2CommandBuffer *curCb) {
    if (!conv || gNmV2InYCbCrGpuPass) return;
    id<MTLDevice> dev = nil;
    id<MTLTexture> yTex = nil;
    id<MTLTexture> uvTex = nil;
    id<MTLTexture> rawTex = nil;
    NMV2YCbCrGpuParams params{};
    unsigned bits = 8u;
    bool needRefresh = false;
    bool fromSeed = false;

    {
        std::lock_guard<std::mutex> lock(conv->_lock);
        if (!conv->_source) return;
        const uintptr_t cbKey = (uintptr_t)(__bridge void *)curCb;
        const uint32_t seed = IOSurfaceGetSeed(conv->_source);
        const bool forced = conv->_forceRefresh;
        if (forced || seed != conv->_seed) {
            conv->_seed = seed;
            conv->_forceRefresh = false;
            const uint64_t fp = nm_v2_ycbcr_sparse_y_fingerprint(conv->_source);
            conv->_fingerprint = fp;
            conv->_sumValid = (fp != 0ULL);
            conv->_lastCheckedCb = cbKey;
            needRefresh = true;
            fromSeed = !forced;
        } else {
            if (cbKey != 0u && conv->_lastCheckedCb == cbKey) return;
            conv->_lastCheckedCb = cbKey;
            const uint64_t fp = nm_v2_ycbcr_sparse_y_fingerprint(conv->_source);
            if (fp == 0ULL) return;
            if (!conv->_sumValid) {
                conv->_fingerprint = fp;
                conv->_sumValid = true;
                return;
            }
            if (fp == conv->_fingerprint) return;
            conv->_fingerprint = fp;
            needRefresh = true;
        }
        dev = conv->_device;
        yTex = conv->_yTex;
        uvTex = conv->_uvTex;
        rawTex = conv->_rawTex;
        params = conv->_params;
        bits = conv->_bits;
    }
    if (needRefresh && dev && yTex && uvTex && rawTex) {
        if (nm_v2_gpu_convert_ycbcr_planes(dev, yTex, uvTex, rawTex, bits, params)) {
            const uint64_t total = fromSeed
                ? gNmV2YCbCrStatSeedRefresh.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL
                : gNmV2YCbCrStatSumRefresh.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
            if (nm_v2_diag_trace_enabled() && (total % 180ULL) == 1ULL) {
                size_t liveCnt = 0;
                {
                    std::lock_guard<std::mutex> gLock(gNmV2ConvertedYCbCrLock);
                    liveCnt = gNmV2YCbCrLive.size();
                }
                nm_v2_tracef("TRC ycbcr_gpu refresh: made=%llu reused=%llu seedRef=%llu sumRef=%llu live=%zu fmt=%u",
                             (unsigned long long)gNmV2YCbCrStatMade.load(std::memory_order_relaxed),
                             (unsigned long long)gNmV2YCbCrStatReused.load(std::memory_order_relaxed),
                             (unsigned long long)gNmV2YCbCrStatSeedRefresh.load(std::memory_order_relaxed),
                             (unsigned long long)gNmV2YCbCrStatSumRefresh.load(std::memory_order_relaxed),
                             liveCnt, conv->_format);
            }
        }
    }
}

NMV2_PRIVATE void nm_v2_refresh_ycbcr_texture(NMV2Texture *tex, NMV2CommandBuffer *curCb) {
    if (!tex || !tex->_hasIosurfaceBacking) return;
    NMV2YCbCrConvBox *conv = tex->_ycbcrConv ?: (tex->_parentTexture ? tex->_parentTexture->_ycbcrConv : nil);
    if (conv) {
        nm_v2_refresh_converted_ycbcr_box(conv, curCb);
    }
}

NMV2_PRIVATE id<MTLTexture> nm_v2_converted_ycbcr_texture(id<MTLDevice> device, MTLTextureDescriptor *desc,
                                                    IOSurfaceRef surface, NSUInteger plane) {
    static const bool isWS = []() {
        const char *prog = getprogname();
        return prog && strcmp(prog, "WindowServer") == 0;
    }();
    if (!isWS || !device || !desc || !surface || plane != 0) return nil;
    const NSUInteger f = (NSUInteger)desc.pixelFormat;
    unsigned sub = 3u, bits = 8u;
    bool codes = false;
    switch (f) {
        case 500: case 520: sub = 2u; break;
        case 502: case 522: sub = 1u; break;
        case 503: case 523: sub = 0u; break;
        case 505: sub = 2u; bits = 10u; break;
        case 506: sub = 1u; bits = 10u; break;
        case 507: sub = 0u; bits = 10u; break;
        case 540: sub = 2u; codes = true; break;
        case 541: sub = 1u; codes = true; break;
        case 542: sub = 0u; codes = true; break;
        case 543: sub = 2u; bits = 10u; codes = true; break;
        case 544: sub = 1u; bits = 10u; codes = true; break;
        case 545: sub = 0u; bits = 10u; codes = true; break;
        default: return nil;
    }
    const bool srgb = (f >= 520u && f <= 523u);
    const size_t unit = (bits == 8u) ? 1u : 2u;
    if (IOSurfaceGetPlaneCount(surface) != 2u || desc.textureType != MTLTextureType2D ||
        (desc.usage & ~(NSUInteger)(MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) != 0u) {
        return nil;
    }
    const size_t w = IOSurfaceGetWidthOfPlane(surface, 0);
    const size_t h = IOSurfaceGetHeightOfPlane(surface, 0);
    const size_t uvW = IOSurfaceGetWidthOfPlane(surface, 1);
    const size_t uvH = IOSurfaceGetHeightOfPlane(surface, 1);
    if (w == 0u || h == 0u || uvW == 0u || uvH == 0u || w != desc.width || h != desc.height ||
        IOSurfaceGetBytesPerElementOfPlane(surface, 0) != unit ||
        IOSurfaceGetBytesPerElementOfPlane(surface, 1) != 2u * unit ||
        uvW < ((w + (sub ? 1u : 0u)) >> (sub ? 1u : 0u)) ||
        uvH < ((h + (sub == 2u ? 1u : 0u)) >> (sub == 2u ? 1u : 0u))) {
        return nil;
    }
    const uint32_t sid = IOSurfaceGetID(surface);
    {
        NMV2Texture *found = nil;
        {
            std::lock_guard<std::mutex> lock(gNmV2ConvertedYCbCrLock);
            size_t writeIdx = 0;
            for (size_t i = 0; i < gNmV2YCbCrLive.size(); ++i) {
                NMV2Texture *liveTex = gNmV2YCbCrLive[i].texture;
                if (!liveTex) continue;
                if (writeIdx != i) gNmV2YCbCrLive[writeIdx] = gNmV2YCbCrLive[i];
                if (!found && gNmV2YCbCrLive[writeIdx].surfaceId == sid &&
                    gNmV2YCbCrLive[writeIdx].format == (uint32_t)f) {
                    found = liveTex;
                }
                ++writeIdx;
            }
            gNmV2YCbCrLive.resize(writeIdx);
        }
        if (found) {
            gNmV2YCbCrStatReused.fetch_add(1ULL, std::memory_order_relaxed);
            if (found->_ycbcrConv) {
                {
                    std::lock_guard<std::mutex> lock(found->_ycbcrConv->_lock);
                    found->_ycbcrConv->_forceRefresh = true;
                }
                nm_v2_refresh_converted_ycbcr_box(found->_ycbcrConv, nil);
            }
            return found;
        }
    }

    const uint32_t seed = IOSurfaceGetSeed(surface);
    const uint32_t ostype = IOSurfaceGetPixelFormat(surface);
    const bool full = ((ostype & 0xffu) == 'f') || (ostype == 0x78663230u /* 'xf20' */);
    double kr = 0.299, kb = 0.114;
    if (CFTypeRef value = IOSurfaceCopyValue(surface, CFSTR("IOSurfaceYCbCrMatrix"))) {
        if (CFGetTypeID(value) == CFStringGetTypeID()) {
            if (CFEqual(value, CFSTR("ITU_R_709_2")) || CFEqual(value, CFSTR("SMPTE_240M_1995")) ||
                CFEqual(value, CFSTR("P3_D65")) || CFEqual(value, CFSTR("DCI_P3"))) {
                kr = 0.2126;
                kb = 0.0722;
            } else if (CFEqual(value, CFSTR("ITU_R_2020"))) {
                kr = 0.2627;
                kb = 0.0593;
            }
        }
        CFRelease(value);
    }
    const double kg = 1.0 - kr - kb;
    const double top = (bits == 8u) ? 255.0 : 1023.0;
    const double yOff = full ? 0.0 : ((bits == 8u) ? (16.0 / 255.0) : (64.0 / 1023.0));
    const double yScale = full ? 1.0 : ((bits == 8u) ? (255.0 / 219.0) : (1023.0 / 876.0));
    const double cMid = (bits == 8u) ? (128.0 / 255.0) : (512.0 / 1023.0);
    const double cScale = full ? 1.0 : ((bits == 8u) ? (255.0 / 224.0) : (1023.0 / 896.0));
    const double normMul = (bits == 8u) ? 1.0 : (65535.0 / (top * 64.0));

    NMV2YCbCrGpuParams params{};
    params.scale[0] = (float)yOff;
    params.scale[1] = (float)yScale;
    params.scale[2] = (float)cMid;
    params.scale[3] = (float)cScale;
    params.mat[0] = (float)(2.0 * (1.0 - kr));
    params.mat[1] = (float)(-2.0 * (1.0 - kb) * kb / kg);
    params.mat[2] = (float)(-2.0 * (1.0 - kr) * kr / kg);
    params.mat[3] = (float)(2.0 * (1.0 - kb));
    params.extra[0] = (float)normMul;
    params.extra[1] = codes ? 1.0f : 0.0f;

    MTLTextureDescriptor *tdY = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:(bits == 8u ? MTLPixelFormatR8Unorm : MTLPixelFormatR16Unorm)
                                     width:w height:h mipmapped:NO];
    tdY.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> yTex = [device newTextureWithDescriptor:tdY iosurface:surface plane:0];

    MTLTextureDescriptor *tdUV = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:(bits == 8u ? MTLPixelFormatRG8Unorm : MTLPixelFormatRG16Unorm)
                                     width:uvW height:uvH mipmapped:NO];
    tdUV.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> uvTex = [device newTextureWithDescriptor:tdUV iosurface:surface plane:1];
    if (!yTex || !uvTex) return nil;

    const MTLPixelFormat rawFmt = (bits == 8u) ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRGB10A2Unorm;
    MTLTextureDescriptor *tdOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rawFmt
                                                                                     width:w height:h mipmapped:NO];
    tdOut.storageMode = MTLStorageModePrivate;
    tdOut.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget |
                  (srgb ? MTLTextureUsagePixelFormatView : 0u);
    id<MTLTexture> rawTex = [device newTextureWithDescriptor:tdOut];
    if (!rawTex) return nil;
    id<MTLTexture> retTex = srgb
        ? [rawTex newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB]
        : rawTex;
    if (!retTex) return nil;

    if (!nm_v2_gpu_convert_ycbcr_planes(device, yTex, uvTex, rawTex, bits, params)) {
        return nil;
    }

    NMV2Texture *rawObj = nm_v2_as_texture(rawTex);
    NMV2Texture *retObj = nm_v2_as_texture(retTex);
    if (rawObj && retObj) {
        NMV2YCbCrConvBox *conv = [[NMV2YCbCrConvBox alloc] init];
        conv->_surfaceId = sid;
        conv->_format = (uint32_t)f;
        conv->_seed = seed;
        conv->_fingerprint = nm_v2_ycbcr_sparse_y_fingerprint(surface);
        conv->_sumValid = (conv->_fingerprint != 0ULL);
        conv->_forceRefresh = false;
        conv->_bits = bits;
        conv->_source = (IOSurfaceRef)CFRetain(surface);
        conv->_params = params;
        conv->_yTex = yTex;
        conv->_uvTex = uvTex;
        conv->_rawTex = rawTex;
        conv->_device = device;
        conv->_lastCheckedCb = 0u;
        rawObj->_ycbcrConv = conv;
        retObj->_ycbcrConv = conv;
        rawObj->_hasIosurfaceBacking = YES;
        retObj->_hasIosurfaceBacking = YES;

        size_t liveCnt = 0;
        {
            std::lock_guard<std::mutex> lock(gNmV2ConvertedYCbCrLock);
            gNmV2YCbCrLive.push_back(NMV2YCbCrWeakEntry{sid, (uint32_t)f, retObj});
            liveCnt = gNmV2YCbCrLive.size();
        }
        const uint64_t made = gNmV2YCbCrStatMade.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
        if (nm_v2_diag_trace_enabled() && (made <= 4ULL || (made % 32ULL) == 0ULL)) {
            nm_v2_tracef("TRC ycbcr_gpu made=%llu reused=%llu live=%zu sid=%#x %c%c%c%c %zux%zu fmt=%lu seed=%u",
                         (unsigned long long)made,
                         (unsigned long long)gNmV2YCbCrStatReused.load(std::memory_order_relaxed),
                         liveCnt, sid,
                         (char)(ostype >> 24), (char)(ostype >> 16),
                         (char)(ostype >> 8), (char)ostype,
                         w, h, (unsigned long)f, seed);
        }
    }
    return retTex;
}

@implementation NMV2RenderCommandEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalRenderCommandEncoder"; }
- (id<MTLDevice>)device { return _cmdBuf ? _cmdBuf->_device : nil; }
- (NSUInteger)tileWidth { return 32; }
- (NSUInteger)tileHeight { return 32; }
- (BOOL)isMemorylessRender { return NO; }
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)useResidencySet:(id<MTLResidencySet>)residencySet {
    if (_cmdBuf) [_cmdBuf useResidencySet:residencySet];
}
- (void)useResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (_cmdBuf) [_cmdBuf useResidencySets:residencySets count:count];
}
- (void)setFragmentTexture:(id<MTLTexture>)texture
            atTextureIndex:(NSUInteger)textureIndex
              samplerState:(id<MTLSamplerState>)sampler
            atSamplerIndex:(NSUInteger)samplerIndex {
    [self setFragmentTexture:texture atIndex:textureIndex];
    [self setFragmentSamplerState:sampler atIndex:samplerIndex];
}
- (void)setDepthClipModeSPI:(NSUInteger)mode {
    [self setDepthClipMode:(MTLDepthClipMode)mode];
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)fillMode {
    if (_ended) return;
    const uint32_t mapped = (fillMode == MTLTriangleFillModeLines) ? 1u : 0u;
    if (_fillMode != mapped) {
        _fillMode = mapped;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            // Re-emitting pipeline state resets VFD_CNTL_0 to {0, 0}; re-bind vertex attributes, as
            // setRenderPipelineState: does.
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setTriangleFrontFillMode:(MTLTriangleFillMode)frontFillMode backFillMode:(MTLTriangleFillMode)backFillMode {
    (void)backFillMode;
    [self setTriangleFillMode:frontFillMode];
}
- (void)setLineWidth:(float)width {
    const float clamped = nm_gl_clamp_line_width(width);
    if (_lineWidth != clamped) {
        _lineWidth = clamped;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setPointSize:(float)size {
    const float clamped = nm_gl_clamp_point_size(size);
    if (_pointSize != clamped) {
        _pointSize = clamped;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch) return;
    if (mode == _visibilityMode &&
        (mode == MTLVisibilityResultModeDisabled || offset == _visibilityOffset)) {
        return;
    }
    uint32_t mappedMode = NM_VISIBILITY_RESULT_DISABLED;
    uint64_t mappedOffset = 0ULL;
    if (mode == MTLVisibilityResultModeDisabled) {
        mappedMode = NM_VISIBILITY_RESULT_DISABLED;
        mappedOffset = 0ULL;
    } else if (mode == MTLVisibilityResultModeBoolean || mode == MTLVisibilityResultModeCounting) {
        if (!_visibilityResultBuffer || _visibilityResultBuffer->_res.token_id == 0) {
            [self _recordError:NM_V2_ERR_INVALID_ARG
                       message:@"setVisibilityResultMode: requires visibilityResultBuffer on render pass"];
            return;
        }
        const uint64_t off64 = (uint64_t)offset;
        const uint64_t bufLen = (uint64_t)_visibilityResultBuffer->_length;
        if ((off64 & 7ULL) != 0ULL || off64 > bufLen || (bufLen - off64) < 8ULL ||
            ((_visibilityResultBuffer->_res.gpu_va + off64) & 7ULL) != 0ULL) {
            [self _recordError:NM_V2_ERR_INVALID_ARG
                       message:@"setVisibilityResultMode: offset must be 8-byte aligned and within visibilityResultBuffer"];
            return;
        }
        mappedMode = (mode == MTLVisibilityResultModeBoolean)
            ? NM_VISIBILITY_RESULT_BOOLEAN
            : NM_VISIBILITY_RESULT_COUNTING;
        mappedOffset = off64;
    } else {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"setVisibilityResultMode: unsupported mode"];
        return;
    }
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return;
    const int32_t rc = nm_v2_batch_set_visibility_result(_cmdBuf->_batch, mappedMode, mappedOffset);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_set_visibility_result failed"];
        return;
    }
    _visibilityMode = mode;
    _visibilityOffset = (mode == MTLVisibilityResultModeDisabled) ? 0u : offset;
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler
                  lodMinClamp:(float)lodMinClamp
                  lodMaxClamp:(float)lodMaxClamp
                      atIndex:(NSUInteger)index {
    [self setVertexSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, nullptr) atIndex:index];
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler
                  lodMinClamp:(float)lodMinClamp
                  lodMaxClamp:(float)lodMaxClamp
                      lodBias:(float)lodBias
                      atIndex:(NSUInteger)index {
    [self setVertexSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, &lodBias) atIndex:index];
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers
                  lodMinClamps:(const float [__nonnull])lodMinClamps
                  lodMaxClamps:(const float [__nonnull])lodMaxClamps
                     withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVertexSamplerState:nm_v2_sampler_with_lod(samplers ? samplers[i] : nil,
                                              lodMinClamps[i], lodMaxClamps[i], nullptr)
                 atIndex:range.location + i];
    }
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler
                    lodMinClamp:(float)lodMinClamp
                    lodMaxClamp:(float)lodMaxClamp
                        atIndex:(NSUInteger)index {
    [self setFragmentSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, nullptr) atIndex:index];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler
                    lodMinClamp:(float)lodMinClamp
                    lodMaxClamp:(float)lodMaxClamp
                        lodBias:(float)lodBias
                        atIndex:(NSUInteger)index {
    [self setFragmentSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, &lodBias) atIndex:index];
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers
                    lodMinClamps:(const float [__nonnull])lodMinClamps
                    lodMaxClamps:(const float [__nonnull])lodMaxClamps
                       withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFragmentSamplerState:nm_v2_sampler_with_lod(samplers ? samplers[i] : nil,
                                              lodMinClamps[i], lodMaxClamps[i], nullptr)
                 atIndex:range.location + i];
    }
}
- (void)setColorStoreAction:(MTLStoreAction)storeAction atIndex:(NSUInteger)colorAttachmentIndex {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch) return;
    if (colorAttachmentIndex >= 8) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"setColorStoreAction:atIndex: index out of range"];
        return;
    }
    NMV2Texture *ctex = _colorAttachments[colorAttachmentIndex];
    if (!ctex || storeAction == MTLStoreActionUnknown) return;
    uint32_t mapped = 0u;
    if (!nm_v2_map_store_action(storeAction, &mapped)) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported deferred color MTLStoreAction"];
        return;
    }
    const BOOL wantsResolve =
        (mapped == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
         mapped == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE);
    BOOL handledSingleSample = NO;
    for (uint32_t ri = 0u; ri < _singleSampleResolveCount; ++ri) {
        if (_singleSampleResolveCopies[ri].slot == (uint8_t)colorAttachmentIndex) {
            _singleSampleResolveCopies[ri].active = wantsResolve;
            if (wantsResolve) {
                mapped = NM_STORE_ACTION_STORE;
            }
            handledSingleSample = YES;
        }
    }
    NmV2RenderAttachmentDesc resolveDesc{};
    const NmV2RenderAttachmentDesc *resolvePtr = nullptr;
    if (!handledSingleSample && wantsResolve) {
        const uint32_t cSamples = ctex->_desc.sampleCount ? (uint32_t)ctex->_desc.sampleCount : 1u;
        NMV2Texture *rtex = _resolveAttachments[colorAttachmentIndex];
        if (cSamples <= 1u || !rtex || rtex->_res.token_id == 0) {
            [self _recordError:NM_V2_ERR_INVALID_ARG
                       message:@"deferred MultisampleResolve requires MSAA color attachment and valid resolveTexture"];
            return;
        }
        resolveDesc.token_id = rtex->_res.token_id;
        resolveDesc.token_generation = rtex->_res.token_generation;
        resolveDesc.token_kind = rtex->_res.token_kind;
        resolveDesc.token_flags = rtex->_res.token_flags;
        resolveDesc.load_action = NM_LOAD_ACTION_DONT_CARE;
        resolveDesc.store_action = NM_STORE_ACTION_STORE;
        resolvePtr = &resolveDesc;

        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, rtex, YES);
        if (mapped == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE) {
            nm_v2_append_texture_accesses(acc, ctex, YES);
        }
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) {
            return;
        }
    } else if (mapped == NM_STORE_ACTION_STORE) {
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, ctex, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) {
            return;
        }
    }
    if (![self _flushPendingDraws]) return;
    const int32_t rc = nm_v2_batch_set_color_store_action(
        _cmdBuf->_batch, (uint32_t)colorAttachmentIndex, mapped, resolvePtr);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_set_color_store_action failed"];
    } else {
        const uint32_t bit = 1u << colorAttachmentIndex;
        _savedPass.rp.colors[colorAttachmentIndex].store_action = mapped;
        _savedPass.resolveColors[colorAttachmentIndex] = resolveDesc;
        _savedPass.resolveMask = (_savedPass.resolveMask & ~bit) | (resolvePtr ? bit : 0u);
    }
}
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)storeActionOptions atIndex:(NSUInteger)colorAttachmentIndex {
    (void)storeActionOptions; (void)colorAttachmentIndex;
}
- (void)setDepthStoreAction:(MTLStoreAction)storeAction {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch || !_depthAttachment) return;
    if (storeAction == MTLStoreActionUnknown) return;
    uint32_t mapped = 0u;
    if (!nm_v2_map_store_action(storeAction, &mapped)) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported deferred depth MTLStoreAction"];
        return;
    }
    const BOOL wantsResolve =
        (mapped == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
         mapped == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE);
    BOOL handledSingleSample = NO;
    for (uint32_t ri = 0u; ri < _singleSampleResolveCount; ++ri) {
        if (_singleSampleResolveCopies[ri].slot == 8u) {
            _singleSampleResolveCopies[ri].active = wantsResolve;
            if (wantsResolve) mapped = NM_STORE_ACTION_STORE;
            handledSingleSample = YES;
        }
    }
    if (!handledSingleSample && wantsResolve) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported deferred depth MTLStoreAction"];
        return;
    }
    if (mapped == NM_STORE_ACTION_STORE &&
        _depthAttachment->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
        _depthAttachment->_layout != NM_LAYOUT_TILED_6_3) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED
                   message:@"Depth32Float_Stencil8 DDR STORE requires TILE6_3 layout"];
        return;
    }
    if (mapped == NM_STORE_ACTION_STORE) {
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, _depthAttachment, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) {
            return;
        }
    }
    if (![self _flushPendingDraws]) return;
    const int32_t rc = nm_v2_batch_set_depth_store_action(_cmdBuf->_batch, mapped);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_set_depth_store_action failed"];
    } else {
        _savedPass.rp.depth_stencil.store_action = mapped;
    }
}
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)storeActionOptions { (void)storeActionOptions; }
- (void)setStencilStoreAction:(MTLStoreAction)storeAction {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch || !_stencilAttachment) return;
    if (storeAction == MTLStoreActionUnknown) return;
    uint32_t mapped = 0u;
    if (!nm_v2_map_store_action(storeAction, &mapped)) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported deferred stencil MTLStoreAction"];
        return;
    }
    const BOOL wantsResolve =
        (mapped == NM_STORE_ACTION_MULTISAMPLE_RESOLVE ||
         mapped == NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE);
    BOOL handledSingleSample = NO;
    for (uint32_t ri = 0u; ri < _singleSampleResolveCount; ++ri) {
        if (_singleSampleResolveCopies[ri].slot == 9u) {
            _singleSampleResolveCopies[ri].active = wantsResolve;
            if (wantsResolve) mapped = NM_STORE_ACTION_STORE;
            handledSingleSample = YES;
        }
    }
    if (!handledSingleSample && wantsResolve) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported deferred stencil MTLStoreAction"];
        return;
    }
    if (mapped == NM_STORE_ACTION_STORE && _stencilAttachment->_layout != NM_LAYOUT_TILED_6_3) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED
                   message:@"stencil attachment DDR STORE requires TILE6_3 layout"];
        return;
    }
    if (mapped == NM_STORE_ACTION_STORE) {
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, _stencilAttachment, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) {
            return;
        }
    }
    if (![self _flushPendingDraws]) return;
    const int32_t rc = nm_v2_batch_set_stencil_store_action(_cmdBuf->_batch, mapped);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_set_stencil_store_action failed"];
    } else {
        auto &flags = _savedPass.rp.stencil_flags;
        flags = (flags & ~(NM_V2_STENCIL_STORE_MASK << NM_V2_STENCIL_STORE_SHIFT)) |
                NM_V2_STENCIL_FLAG_HAS_ACTIONS |
                ((mapped & NM_V2_STENCIL_STORE_MASK) << NM_V2_STENCIL_STORE_SHIFT);
        if (_savedPass.hasSepStencil) _savedPass.sepStencilAtt.store_action = mapped;
    }
}
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)storeActionOptions { (void)storeActionOptions; }
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before {
    if (!_ended && _cmdBuf && _cmdBuf->_batch) {
        // nm03 OPT-NM1: A fragment-only MTLBarrierScopeRenderTargets barrier (or textureBarrier)
        // synchronizes framebuffer-fetch reads inside GMEM without flushing to DDR (flush_cache=2
        // -> fb_fetch_only=true). Any general/vertex/buffer/texture barrier stays full SYSMEM flush.
        const BOOL fbFetchOnly =
            (scope == MTLBarrierScopeRenderTargets) &&
            (after == MTLRenderStageFragment) &&
            (before == MTLRenderStageFragment);
        if (![self _flushPendingDraws]) return;
        // iceland NMX (0039): on the Adreno 840 every render-encoder barrier is a full drain (see
        // nm_v2_rb_drain_enabled). Counted, and logged at the 1st, 8th, 64th, 512th, then every 1024th barrier as
        //   nmv2-rb-drain on=<0|1> barriers=<render-encoder barriers> rt=<of them fragment -> fragment RT barriers>
        bool drain = false;
        if (nm_v2_desc_chip() == NM_ADRENO840_CHIP_ID) {
            drain = nm_v2_rb_drain_enabled();
            const uint64_t nb = g_nmv2RbBarriers.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL;
            const uint64_t nrt = fbFetchOnly ? (g_nmv2RbRtBarriers.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL)
                                             : g_nmv2RbRtBarriers.load(std::memory_order_relaxed);
            if (nb == 1ULL || nb == 8ULL || nb == 64ULL || nb == 512ULL || (nb & 1023ULL) == 0ULL) {
                os_log(nm_v2_os_log(), "nmv2-rb-drain on=%u barriers=%llu rt=%llu", drain ? 1u : 0u,
                       (unsigned long long)nb, (unsigned long long)nrt);
            }
        }
        const int32_t rc = nm_v2_batch_barrier(_cmdBuf->_batch, nm_v2_render_barrier_flush_arg(fbFetchOnly, drain), 1u);
        if (rc != NM_V2_OK) {
            [self _recordError:rc message:@"render memoryBarrier failed"];
            return;
        }
        _cmdBuf->_hasGpuCommands = YES;
    }
}
- (void)memoryBarrierWithResources:(const id<MTLResource> __nonnull [__nonnull])resources
                             count:(NSUInteger)count
                       afterStages:(MTLRenderStages)after
                      beforeStages:(MTLRenderStages)before {
    (void)resources; (void)count;
    [self memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:after beforeStages:before];
}
- (void)textureBarrier {
    [self memoryBarrierWithScope:MTLBarrierScopeRenderTargets
                     afterStages:MTLRenderStageFragment
                    beforeStages:MTLRenderStageFragment];
}
- (void)useResourceGroup:(id)group usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    if (![group isKindOfClass:[NMV2ResourceGroup class]]) return;
    NMV2ResourceGroup *rg = (NMV2ResourceGroup *)group;
    for (id res in rg->_resources) {
        [self useResource:res usage:usage stages:stages];
    }
}
- (void)enableNullBufferBinds:(BOOL)enable { (void)enable; }
- (void)addSplitHandler:(id)handler { (void)handler; }
- (void)setDepthCleared {}
- (void)setStencilCleared {}
- (void)setPrimitiveRestartEnabled:(BOOL)enabled {
    if (_ended) return;
    _primitiveRestartEnabled = enabled;
    _hasCustomPrimitiveRestartIndex = NO;
    _primitiveRestartIndex = 0u;
}
- (void)setPrimitiveRestartEnabled:(BOOL)enabled index:(NSUInteger)index {
    if (_ended) return;
    _primitiveRestartEnabled = enabled;
    _hasCustomPrimitiveRestartIndex = YES;
    _primitiveRestartIndex = (uint32_t)index;
}
- (void)setProvokingVertexMode:(NSUInteger)mode { (void)mode; }
- (void)setViewportTransformEnabled:(BOOL)enabled {
    if (_ended) return;
    const BOOL val = enabled ? YES : NO;
    if (_viewportTransformEnabled != val) {
        _viewportTransformEnabled = val;
        _depthBiasDirty = YES;
    }
}
- (void)setAlphaTestReferenceValue:(float)value { (void)value; }
- (void)setVertexAmplificationCount:(NSUInteger)count viewMappings:(const MTLVertexAmplificationViewMapping *)viewMappings {
    (void)count; (void)viewMappings;
}
- (void)setVertexAmplificationMode:(NSUInteger)mode value:(NSUInteger)value { (void)mode; (void)value; }
- (void)setToolsDispatchBufferSPI:(NSUInteger)buffer atIndex:(NSUInteger)index stages:(MTLRenderStages)stages {
    (void)buffer; (void)index; (void)stages;
}

- (void)_recordError:(int32_t)code message:(NSString *)msg {
    nm_v2_oslog_err("render encoder err=%d msg=%s", code, msg.UTF8String ?: "");
    nm_v2_diag_logf("render encoder err=%d msg=%s", code, msg.UTF8String ?: "");
    if (_cmdBuf) {
        NMV2_LOCK(_cmdBuf) {
            if (!_cmdBuf->_error) {
                _cmdBuf->_error = nm_make_error(code, msg);
            }
        }
    }
}

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipelineState {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch) return;
    __unsafe_unretained NMV2RenderPipelineState *pso = nm_v2_as_render_pso(pipelineState);
    if (!pso) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"invalid render pipeline state"];
        return;
    }
    if (pso->_vsRes.token_id == 0 || pso->_fsRes.token_id == 0) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"render pipeline lacks compiled VS/FS IR3 shader BOs"];
        return;
    }
    _requestedPipeline = pso;
    if (_pipeline == pso) return;
    const BOOL prevEffGl = (_passOpenGLModeEnabled || (_pipeline && _pipeline->_openGLModeEnabled));
    const BOOL newEffGl = (_passOpenGLModeEnabled || pso->_openGLModeEnabled);
    _pipeline = pso;
    nm_v2_cb_retain_fast(_cmdBuf, pso);
    _pipelineStateDirty = YES;
    if (prevEffGl != newEffGl) {
        _viewportScissorDirty = YES;
        _depthBiasDirty = YES;
    }
    // Only dirty VS/FS bindless stages whose descriptor layout, UBO/RW reflection, inline samplers,
    // FB-fetch mask, or desc-set isolation actually differ from the last emitted stage PSO, or whose
    // shader reads a higher slot than the slice emitted for that PSO covers.
    if (!_hasEmittedVsBindless || !_lastVsBindlessPso ||
        _lastVsBindlessPso->_fsUsesDescSet1 != pso->_fsUsesDescSet1 ||
        _lastVsBindlessPso->_vsUsesArgbufSlots != pso->_vsUsesArgbufSlots ||
        _lastVsBindlessPso->_vsUsesBufferVaTable != pso->_vsUsesBufferVaTable ||
        _lastVsBindlessPso->_vsHasBindingReflection != pso->_vsHasBindingReflection ||
        _lastVsBindlessPso->_vsMaxBindlessSlot < pso->_vsMaxBindlessSlot ||
        _lastVsBindlessPso->_vsHasReflectedSlotMask != pso->_vsHasReflectedSlotMask ||
        (pso->_vsHasReflectedSlotMask &&
         !nm_v2_slot_mask_covers(_lastVsBindlessPso->_vsReflectedSlotMask, pso->_vsReflectedSlotMask)) ||
        _lastVsBindlessPso->_vsUsedBufSlotMask != pso->_vsUsedBufSlotMask ||
        _lastVsBindlessPso->_vsUboSlotMask != pso->_vsUboSlotMask ||
        _lastVsBindlessPso->_vsRwBufSlotMask != pso->_vsRwBufSlotMask ||
        _lastVsBindlessPso->_vsRwTexSlotMaskLo != pso->_vsRwTexSlotMaskLo ||
        _lastVsBindlessPso->_vsRwTexSlotMaskHi != pso->_vsRwTexSlotMaskHi ||
        _lastVsBindlessPso->_vsInlineSamplerCount != pso->_vsInlineSamplerCount ||
        (pso->_vsInlineSamplerCount > 0 &&
         memcmp(_lastVsBindlessPso->_vsInlineSamplers, pso->_vsInlineSamplers,
                (size_t)pso->_vsInlineSamplerCount * sizeof(NMV2InlineSamplerSlot)) != 0)) {
        _vsBindlessDirty = YES;
    }
    if (!_hasEmittedFsBindless || !_lastFsBindlessPso ||
        _lastFsBindlessPso->_fsUsesDescSet1 != pso->_fsUsesDescSet1 ||
        _lastFsBindlessPso->_fsUsesArgbufSlots != pso->_fsUsesArgbufSlots ||
        _lastFsBindlessPso->_fsUsesBufferVaTable != pso->_fsUsesBufferVaTable ||
        _lastFsBindlessPso->_fsHasBindingReflection != pso->_fsHasBindingReflection ||
        _lastFsBindlessPso->_fsMaxBindlessSlot < pso->_fsMaxBindlessSlot ||
        _lastFsBindlessPso->_fsHasReflectedSlotMask != pso->_fsHasReflectedSlotMask ||
        (pso->_fsHasReflectedSlotMask &&
         !nm_v2_slot_mask_covers(_lastFsBindlessPso->_fsReflectedSlotMask, pso->_fsReflectedSlotMask)) ||
        _lastFsBindlessPso->_fsUsedBufSlotMask != pso->_fsUsedBufSlotMask ||
        _lastFsBindlessPso->_fsUboSlotMask != pso->_fsUboSlotMask ||
        _lastFsBindlessPso->_fsRwBufSlotMask != pso->_fsRwBufSlotMask ||
        _lastFsBindlessPso->_fsRwTexSlotMaskLo != pso->_fsRwTexSlotMaskLo ||
        _lastFsBindlessPso->_fsRwTexSlotMaskHi != pso->_fsRwTexSlotMaskHi ||
        _lastFsBindlessPso->_fsInlineSamplerCount != pso->_fsInlineSamplerCount ||
        (pso->_fsInlineSamplerCount > 0 &&
         memcmp(_lastFsBindlessPso->_fsInlineSamplers, pso->_fsInlineSamplers,
                (size_t)pso->_fsInlineSamplerCount * sizeof(NMV2InlineSamplerSlot)) != 0)) {
        _fsBindlessDirty = YES;
    }
    if (!pso->_fsUsesDescSet1) {
        _vsBindlessDirty = YES;
        _fsBindlessDirty = YES;
    }
    if (pso->_vertexAttrCount > 0) {
        _vertexBuffersDirty = YES;
    }
}

- (void)_flushViewportsAndScissors {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return;
    const uint32_t vpCount = (_viewportCount > 0 && _viewportCount <= kNMV2MaxViewports) ? _viewportCount : 1u;
    const uint32_t scCount = (_scissorCount > 0 && _scissorCount <= kNMV2MaxViewports) ? _scissorCount : 1u;
    const uint32_t count = (vpCount >= scCount) ? vpCount : scCount;
    const BOOL effectiveOpenGLMode = (_passOpenGLModeEnabled || (_pipeline && _pipeline->_openGLModeEnabled));
    const uint32_t vpFlags = effectiveOpenGLMode ? NM_V2_VIEWPORT_DEPTH_CLIP_NEG1_TO_1 : 0u;
    NmV2ViewportScissorEntry entries[kNMV2MaxViewports]{};
    for (uint32_t i = 0; i < count; ++i) {
        const MTLViewport &vp = _slots->viewports[(i < vpCount) ? i : (vpCount - 1u)];
        const MTLScissorRect &sc = _slots->scissors[(i < scCount) ? i : (scCount - 1u)];
        entries[i].origin_x = (float)vp.originX;
        entries[i].origin_y = (float)vp.originY;
        entries[i].width = (float)vp.width;
        entries[i].height = (float)vp.height;
        entries[i].znear = (float)vp.znear;
        entries[i].zfar = (float)vp.zfar;
        uint64_t sx = (uint64_t)sc.x;
        uint64_t sy = (uint64_t)sc.y;
        uint64_t sw = (uint64_t)sc.width;
        uint64_t sh = (uint64_t)sc.height;
        if (_renderWidth > 0u && _renderHeight > 0u) {
            if (sx >= (uint64_t)_renderWidth || sy >= (uint64_t)_renderHeight || sw == 0u || sh == 0u) {
                sx = 0u;
                sy = 0u;
                sw = 0u;
                sh = 0u;
            } else {
                const uint64_t maxW = (uint64_t)_renderWidth - sx;
                const uint64_t maxH = (uint64_t)_renderHeight - sy;
                if (sw > maxW) sw = maxW;
                if (sh > maxH) sh = maxH;
            }
        }
        entries[i].scissor_x = (uint32_t)sx;
        entries[i].scissor_y = (uint32_t)sy;
        entries[i].scissor_w = (uint32_t)sw;
        entries[i].scissor_h = (uint32_t)sh;
        entries[i].viewport_index = i;
        entries[i].flags = vpFlags;
    }
    if (![self _flushPendingDraws]) return;
    const int32_t rc = nm_v2_batch_set_viewports_scissors(_cmdBuf->_batch, entries, count);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"setViewports/setScissorRects failed"];
    }
    _viewportScissorDirty = NO;
    _cmdBuf->_hasGpuCommands = YES;
}

- (void)setViewport:(MTLViewport)viewport {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return;
    if (_viewportCount == 1u &&
        memcmp(&_slots->viewports[0], &viewport, sizeof(MTLViewport)) == 0) {
        return;
    }
    _slots->viewports[0] = viewport;
    _viewportCount = 1u;
    _viewportScissorDirty = YES;
}

- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return;
    if (!viewports || count == 0 || count > kNMV2MaxViewports) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"setViewports:count: requires count in 1..16"];
        return;
    }
    if (_viewportCount == (uint32_t)count &&
        memcmp(_slots->viewports, viewports, sizeof(MTLViewport) * count) == 0) {
        return;
    }
    memcpy(_slots->viewports, viewports, sizeof(MTLViewport) * count);
    _viewportCount = (uint32_t)count;
    _viewportScissorDirty = YES;
}

- (void)setScissorRect:(MTLScissorRect)rect {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return;
    if (_scissorCount == 1u &&
        memcmp(&_slots->scissors[0], &rect, sizeof(MTLScissorRect)) == 0) {
        return;
    }
    if (nm_v2_diag_trace_enabled() &&
        (rect.x != 0u || rect.y != 0u || rect.width != _renderWidth || rect.height != _renderHeight)) {
        nm_v2_tracef("TRC scissor cmd=%p enc=%p rect=%u,%u %ux%u rt=%ux%u",
                     (__bridge void *)_cmdBuf, (__bridge void *)self,
                     (unsigned)rect.x, (unsigned)rect.y, (unsigned)rect.width, (unsigned)rect.height,
                     _renderWidth, _renderHeight);
    }
    _slots->scissors[0] = rect;
    _scissorCount = 1u;
    _viewportScissorDirty = YES;
}

- (void)setScissorRects:(const MTLScissorRect *)scissorRects count:(NSUInteger)count {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return;
    if (!scissorRects || count == 0 || count > kNMV2MaxViewports) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"setScissorRects:count: requires count in 1..16"];
        return;
    }
    if (_scissorCount == (uint32_t)count &&
        memcmp(_slots->scissors, scissorRects, sizeof(MTLScissorRect) * count) == 0) {
        return;
    }
    memcpy(_slots->scissors, scissorRects, sizeof(MTLScissorRect) * count);
    _scissorCount = (uint32_t)count;
    _viewportScissorDirty = YES;
}

- (void)setCullMode:(MTLCullMode)cullMode {
    if (_ended) return;
    const uint32_t mapped = nm_v2_map_cull_mode(cullMode);
    if (_cullMode != mapped) {
        _cullMode = mapped;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            // Re-emitting pipeline state resets VFD_CNTL_0 to {0, 0}; re-bind vertex attributes, as
            // setRenderPipelineState: does.
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}

- (void)setFrontFacingWinding:(MTLWinding)frontFacingWinding {
    if (_ended) return;
    const uint32_t cw = (frontFacingWinding == MTLWindingClockwise) ? 1u : 0u;
    if (_frontFacingCw != cw) {
        _frontFacingCw = cw;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            // Re-emitting pipeline state resets VFD_CNTL_0 to {0, 0}; re-bind vertex attributes, as
            // setRenderPipelineState: does.
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}

- (void)setDepthBias:(float)depthBias slopeScale:(float)slopeScale clamp:(float)clamp {
    if (_ended) return;
    if (nm_v2_f32_bits_eq(_depthBias, depthBias) &&
        nm_v2_f32_bits_eq(_depthSlopeScale, slopeScale) &&
        nm_v2_f32_bits_eq(_depthBiasClamp, clamp)) {
        return;
    }
    _depthBias = depthBias;
    _depthSlopeScale = slopeScale;
    _depthBiasClamp = clamp;
    _depthBiasDirty = YES;
}

- (void)setDepthClipMode:(MTLDepthClipMode)depthClipMode {
    if (_ended) return;
    const uint32_t clamped = (depthClipMode == MTLDepthClipModeClamp) ? 1u : 0u;
    if (_depthClipClamp == clamped) return;
    _depthClipClamp = clamped;
    _depthBiasDirty = YES;
}

- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState {
    if (_ended) return;
    if (!depthStencilState) {
        if (!_depthStencil) return;
        _depthStencil = nil;
        _depthStencilDirty = YES;
        return;
    }
    __unsafe_unretained NMV2DepthStencilState *ds = nm_v2_as_depth_stencil(depthStencilState);
    if (!ds) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"invalid depth-stencil state"];
        return;
    }
    if (_depthStencil == ds) return;
    _depthStencil = ds;
    nm_v2_cb_retain_fast(_cmdBuf, ds);
    _depthStencilDirty = YES;
}

- (void)setStencilReferenceValue:(uint32_t)referenceValue {
    if (_ended) return;
    const uint8_t r = (uint8_t)(referenceValue & 0xFFu);
    if (_stencilFrontRef == r && _stencilBackRef == r) return;
    _stencilFrontRef = r;
    _stencilBackRef = r;
    _depthStencilDirty = YES;
}

- (void)setStencilFrontReferenceValue:(uint32_t)frontReferenceValue
                   backReferenceValue:(uint32_t)backReferenceValue {
    if (_ended) return;
    const uint8_t fr = (uint8_t)(frontReferenceValue & 0xFFu);
    const uint8_t br = (uint8_t)(backReferenceValue & 0xFFu);
    if (_stencilFrontRef == fr && _stencilBackRef == br) return;
    _stencilFrontRef = fr;
    _stencilBackRef = br;
    _depthStencilDirty = YES;
}

- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha {
    if (_ended || !_cmdBuf || !_cmdBuf->_batch) return;
    if (nm_v2_f32_bits_eq(_blendColor[0], red) &&
        nm_v2_f32_bits_eq(_blendColor[1], green) &&
        nm_v2_f32_bits_eq(_blendColor[2], blue) &&
        nm_v2_f32_bits_eq(_blendColor[3], alpha)) {
        return;
    }
    _blendColor[0] = red;
    _blendColor[1] = green;
    _blendColor[2] = blue;
    _blendColor[3] = alpha;
    _blendColorDirty = YES;
}

- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    if (!buffer) {
        if (!_slots->vertexBuffers[index] && !_slots->vertexTransientBuffers[index]) return;
        _slots->vertexTransientBuffers[index] = nil;
        _slots->vertexBuffers[index] = nil;
        _slots->vertexOffsets[index] = 0;
        _slots->vertexSizes[index] = 0;
        _slots->vertexInlineShadowLen[index] = 0u;
        _vsBufMask &= ~bit;
        _vertexBuffersDirty = YES;
        _vsDirtyBufMask |= bit;
        return;
    }
    __unsafe_unretained NMV2Buffer *b = nm_v2_as_buffer(buffer);
    if (!b) return;
    if (offset > b->_length) return;
    const uint64_t newSize = (uint64_t)(b->_length - offset);
    if (_slots->vertexBuffers[index] == b && !_slots->vertexTransientBuffers[index] &&
        _slots->vertexOffsets[index] == (uint64_t)offset && _slots->vertexSizes[index] == newSize) {
        return;
    }
    _slots->vertexTransientBuffers[index] = nil;
    _slots->vertexBuffers[index] = b;
    _slots->vertexOffsets[index] = (uint64_t)offset;
    _slots->vertexSizes[index] = newSize;
    _slots->vertexInlineShadowLen[index] = 0u;
    _vsBufMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, b);
    _vertexBuffersDirty = YES;
    _vsDirtyBufMask |= bit;
}

- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    __unsafe_unretained NMV2Buffer *b = _slots->vertexBuffers[index];
    if (b && offset <= b->_length) {
        const uint64_t newSize = (uint64_t)(b->_length - offset);
        if (_slots->vertexOffsets[index] == (uint64_t)offset && _slots->vertexSizes[index] == newSize) return;
        _slots->vertexOffsets[index] = (uint64_t)offset;
        _slots->vertexSizes[index] = newSize;
        _slots->vertexInlineShadowLen[index] = 0u;
        _vertexBuffersDirty = YES;
        _vsDirtyBufMask |= bit;
    }
}

- (void)setVertexBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                 offsets:(const NSUInteger [__nonnull])offsets
               withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVertexBuffer:(buffers ? buffers[i] : nil)
                       offset:(offsets ? offsets[i] : 0)
                      atIndex:(range.location + i)];
    }
}

static inline void nm_v2_render_set_stage_bytes(
    __unsafe_unretained NMV2RenderCommandEncoder *enc,
    const void *bytes,
    NSUInteger length,
    NSUInteger index,
    BOOL isVertex) {
    if (enc->_ended || !enc->_slots || !enc->_cmdBuf || !enc->_cmdBuf->_batch ||
        index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    __unsafe_unretained NMV2Buffer **bufs = isVertex ? enc->_slots->vertexBuffers : enc->_slots->fragmentBuffers;
    __unsafe_unretained NMV2TransientBO **tbufs = isVertex ? enc->_slots->vertexTransientBuffers : enc->_slots->fragmentTransientBuffers;
    uint64_t *offs = isVertex ? enc->_slots->vertexOffsets : enc->_slots->fragmentOffsets;
    uint64_t *szs = isVertex ? enc->_slots->vertexSizes : enc->_slots->fragmentSizes;
    uint8_t (*shadow)[NMV2RenderSlotTable::kInlineShadowBytes] =
        isVertex ? enc->_slots->vertexInlineShadow : enc->_slots->fragmentInlineShadow;
    uint8_t *shadowLen = isVertex ? enc->_slots->vertexInlineShadowLen : enc->_slots->fragmentInlineShadowLen;

    // M5-1 (P0-4): L1-cached dedup for <= 64 B uniform payloads (avoids reading uncached
    // Write-Combined dataArena GPU memory back on CPU and preserves 64-draw batching when
    // consecutive draws re-upload identical uniforms).
    if (bytes && length > 0 && length <= NMV2RenderSlotTable::kInlineShadowBytes &&
        !bufs[index] && tbufs[index] && shadowLen[index] == (uint8_t)length &&
        memcmp(shadow[index], bytes, (size_t)length) == 0) {
        return;
    }

    bufs[index] = nil;
    tbufs[index] = nil;
    offs[index] = 0ULL;
    szs[index] = 0ULL;
    shadowLen[index] = 0u;
    if (!bytes || length == 0) {
        if (isVertex) {
            enc->_vsBufMask &= ~bit;
            enc->_vertexBuffersDirty = YES;
            enc->_vsDirtyBufMask |= bit;
        } else {
            enc->_fsBufMask &= ~bit;
            enc->_fsDirtyBufMask |= bit;
        }
        return;
    }
    if (length > 4096) {
        if (isVertex) {
            enc->_vsBufMask &= ~bit;
            [enc _recordError:NM_V2_ERR_INVALID_ARG message:@"setVertexBytes exceeds 4096-byte Metal limit"];
        } else {
            enc->_fsBufMask &= ~bit;
            [enc _recordError:NM_V2_ERR_INVALID_ARG message:@"setFragmentBytes exceeds 4096-byte Metal limit"];
        }
        return;
    }
    // Sub-allocate into CB linear data arena so multiple set*Bytes indices NEVER clobber
    // and desktop frames avoid per-draw BO_ALLOC/BO_MAP/BO_FREE churn (#199.4 + Phase 5).
    const size_t allocLen = ((size_t)length + 63u) & ~63u;
    uint64_t sliceOff = 0ULL;
    __unsafe_unretained NMV2TransientBO *tbo = nil;
    if (!isVertex && length <= 64 && enc->_fragmentDataCache.lookup(bytes, length, &tbo, &sliceOff)) {
        // Hit existing fragment data cache entry.
    } else {
        (void)nm_v2_cb_data_arena_slice_fast(
            enc->_cmdBuf, bytes, (size_t)length, allocLen, &tbo, &sliceOff, &enc->_renderBytes);
        if (!isVertex && tbo && length <= 64) {
            enc->_fragmentDataCache.remember(bytes, tbo, sliceOff, length);
        }
    }
    if (!tbo) {
        if (isVertex) {
            enc->_vsBufMask &= ~bit;
            [enc _recordError:NM_V2_ERR_BACKEND message:@"setVertexBytes transient arena alloc failed"];
        } else {
            enc->_fsBufMask &= ~bit;
            [enc _recordError:NM_V2_ERR_BACKEND message:@"setFragmentBytes transient arena alloc failed"];
        }
        return;
    }
    tbufs[index] = tbo;
    offs[index] = sliceOff;
    szs[index] = (uint64_t)length;
    if (length <= NMV2RenderSlotTable::kInlineShadowBytes) {
        memcpy(shadow[index], bytes, (size_t)length);
        shadowLen[index] = (uint8_t)length;
    }
    if (isVertex) {
        enc->_vsBufMask |= bit;
        enc->_vertexBuffersDirty = YES;
        enc->_vsDirtyBufMask |= bit;
    } else {
        enc->_fsBufMask |= bit;
        enc->_fsDirtyBufMask |= bit;
    }
}

- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    nm_v2_render_set_stage_bytes(self, bytes, length, index, YES);
}

- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxTextureSlots) return;
    if (!texture) {
        if (!_slots->vertexTextures[index]) return;
        _slots->vertexTextures[index] = nil;
        if (index < 64u) _vsTexMaskLo &= ~(1ULL << index);
        else _vsTexMaskHi &= ~(1ULL << (index - 64u));
        _vsBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2Texture *t = nm_v2_as_texture(texture);
    if (!t) return;
    nm_v2_maybe_refresh_ycbcr_texture(t, _cmdBuf);
    if (_slots->vertexTextures[index] == t) return;
    _slots->vertexTextures[index] = t;
    if (index < 64u) _vsTexMaskLo |= (1ULL << index);
    else _vsTexMaskHi |= (1ULL << (index - 64u));
    nm_v2_cb_retain_fast(_cmdBuf, t);
    _vsBindlessDirty = YES;
}

- (void)setVertexTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVertexTexture:(textures ? textures[i] : nil) atIndex:(range.location + i)];
    }
}

- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxSamplerSlots) return;
    const uint16_t bit = (uint16_t)(1u << (uint32_t)index);
    if (!sampler) {
        if (!_slots->vertexSamplers[index]) return;
        _slots->vertexSamplers[index] = nil;
        _vsSampMask &= (uint16_t)~bit;
        _vsBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2SamplerState *s = nm_v2_as_sampler(sampler);
    if (!s) return;
    if (_slots->vertexSamplers[index] == s) return;
    _slots->vertexSamplers[index] = s;
    _vsSampMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, s);
    _vsBindlessDirty = YES;
}

- (void)setVertexSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVertexSamplerState:(samplers ? samplers[i] : nil) atIndex:(range.location + i)];
    }
}

- (void)setVertexVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable
                        atBufferIndex:(NSUInteger)bufferIndex {
    if (_ended || !_slots || bufferIndex >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)bufferIndex;
    if (!functionTable) {
        _slots->vertexVFTs[bufferIndex] = nil;
        _vsVftMask &= ~bit;
        return;
    }
    if (![functionTable isKindOfClass:[NMV2VisibleFunctionTable class]]) return;
    _slots->vertexVFTs[bufferIndex] = (NMV2VisibleFunctionTable *)functionTable;
    _vsVftMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, functionTable);
}

- (void)setVertexVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables
                       withBufferRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVertexVisibleFunctionTable:(functionTables ? functionTables[i] : nil)
                              atBufferIndex:(range.location + i)];
    }
}

- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    if (!buffer) {
        if (!_slots->fragmentBuffers[index] && !_slots->fragmentTransientBuffers[index]) return;
        _slots->fragmentTransientBuffers[index] = nil;
        _slots->fragmentBuffers[index] = nil;
        _slots->fragmentOffsets[index] = 0;
        _slots->fragmentSizes[index] = 0;
        _slots->fragmentInlineShadowLen[index] = 0u;
        _fsBufMask &= ~bit;
        _fsDirtyBufMask |= bit;
        return;
    }
    __unsafe_unretained NMV2Buffer *b = nm_v2_as_buffer(buffer);
    if (!b) return;
    if (offset > b->_length) return;
    const uint64_t newSize = (uint64_t)(b->_length - offset);
    if (_slots->fragmentBuffers[index] == b && !_slots->fragmentTransientBuffers[index] &&
        _slots->fragmentOffsets[index] == (uint64_t)offset && _slots->fragmentSizes[index] == newSize) {
        return;
    }
    _slots->fragmentTransientBuffers[index] = nil;
    _slots->fragmentBuffers[index] = b;
    _slots->fragmentOffsets[index] = (uint64_t)offset;
    _slots->fragmentSizes[index] = newSize;
    _slots->fragmentInlineShadowLen[index] = 0u;
    _fsBufMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, b);
    _fsDirtyBufMask |= bit;
}

- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    __unsafe_unretained NMV2Buffer *b = _slots->fragmentBuffers[index];
    if (b && offset <= b->_length) {
        const uint64_t newSize = (uint64_t)(b->_length - offset);
        if (_slots->fragmentOffsets[index] == (uint64_t)offset && _slots->fragmentSizes[index] == newSize) return;
        _slots->fragmentOffsets[index] = (uint64_t)offset;
        _slots->fragmentSizes[index] = newSize;
        _slots->fragmentInlineShadowLen[index] = 0u;
        _fsDirtyBufMask |= bit;
    }
}

- (void)setFragmentBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                   offsets:(const NSUInteger [__nonnull])offsets
                 withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFragmentBuffer:(buffers ? buffers[i] : nil)
                         offset:(offsets ? offsets[i] : 0)
                        atIndex:(range.location + i)];
    }
}

- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    nm_v2_render_set_stage_bytes(self, bytes, length, index, NO);
}

- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxTextureSlots) return;
    if (!texture) {
        if (!_slots->fragmentTextures[index]) return;
        _slots->fragmentTextures[index] = nil;
        if (index < 64) _xrFragmentSlots &= ~(1ULL << index);
        if (index < 64u) _fsTexMaskLo &= ~(1ULL << index);
        else _fsTexMaskHi &= ~(1ULL << (index - 64u));
        _fsBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2Texture *t = nm_v2_as_texture(texture);
    if (!t) return;
    nm_v2_maybe_refresh_ycbcr_texture(t, _cmdBuf);
    if (_slots->fragmentTextures[index] == t) return;
    _slots->fragmentTextures[index] = t;
    if (index < 64) {
        const uint64_t bit = 1ULL << index;
        if (nm_v2_is_xr10_format(t->_nmPixelFormat)) _xrFragmentSlots |= bit;
        else _xrFragmentSlots &= ~bit;
    }
    if (index < 64u) _fsTexMaskLo |= (1ULL << index);
    else _fsTexMaskHi |= (1ULL << (index - 64u));
    nm_v2_cb_retain_fast(_cmdBuf, t);
    _fsBindlessDirty = YES;
    // Per-draw consumer-side content sample: called every time a tile is bound for
    // fragment sampling, so the sample reflects the exact texture bound to that draw
    // (pass-end only sees the last binding, which misses earlier bands in multi-draw passes).
    if (__builtin_expect(t->_hasIosurfaceBacking, 0) && nm_v2_diag_trace_enabled() && t->_iosurface &&
        !t->_iosurfaceShadowRoot && !t->_plane1ShadowRoot) {
        const uint32_t sw = t->_cachedWidth ? t->_cachedWidth
                                            : (t->_desc ? (uint32_t)t->_desc.width : 0u);
        const uint32_t sh = t->_cachedHeight ? t->_cachedHeight
                                             : (t->_desc ? (uint32_t)t->_desc.height : 0u);
        if (nm_v2_trace_sample_dims(sw, sh)) {
            char sctx[80];
            snprintf(sctx, sizeof(sctx), " cmd=%p enc=%p idx=%u", (__bridge void *)_cmdBuf,
                     (__bridge void *)self, (unsigned)index);
            nm_v2_trace_sample_surface("fsbind", IOSurfaceGetID(t->_iosurface),
                                       t->_iosurface, sw, sh,
                                       (uint32_t)IOSurfaceGetBytesPerRow(t->_iosurface),
                                       (uint32_t)t->_nmPixelFormat, sctx);
        }
    }
}

- (void)setFragmentTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFragmentTexture:(textures ? textures[i] : nil) atIndex:(range.location + i)];
    }
}

- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxSamplerSlots) return;
    const uint16_t bit = (uint16_t)(1u << (uint32_t)index);
    if (!sampler) {
        if (!_slots->fragmentSamplers[index]) return;
        _slots->fragmentSamplers[index] = nil;
        _fsSampMask &= (uint16_t)~bit;
        _fsBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2SamplerState *s = nm_v2_as_sampler(sampler);
    if (!s) return;
    if (_slots->fragmentSamplers[index] == s) return;
    _slots->fragmentSamplers[index] = s;
    _fsSampMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, s);
    _fsBindlessDirty = YES;
}

- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFragmentSamplerState:(samplers ? samplers[i] : nil) atIndex:(range.location + i)];
    }
}

- (void)setFragmentVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable
                          atBufferIndex:(NSUInteger)bufferIndex {
    if (_ended || !_slots || bufferIndex >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)bufferIndex;
    if (!functionTable) {
        _slots->fragmentVFTs[bufferIndex] = nil;
        _fsVftMask &= ~bit;
        return;
    }
    if (![functionTable isKindOfClass:[NMV2VisibleFunctionTable class]]) return;
    _slots->fragmentVFTs[bufferIndex] = (NMV2VisibleFunctionTable *)functionTable;
    _fsVftMask |= bit;
    nm_v2_cb_retain_fast(_cmdBuf, functionTable);
}

- (void)setFragmentVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables
                         withBufferRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFragmentVisibleFunctionTable:(functionTables ? functionTables[i] : nil)
                                atBufferIndex:(range.location + i)];
    }
}

- (BOOL)_flushPendingDraws {
    if (_pendingDrawCount == 0u) return YES;
    const uint32_t n = _pendingDrawCount;
    const BOOL isDirect = _pendingDrawIsDirect;
    const uint64_t sliceSz = _pendingDrawUboSliceSize;
    _pendingDrawCount = 0u;
    _pendingDrawIsDirect = NO;
    _pendingDrawUboSliceSize = 0ULL;
    _lastPendingDrawIb = nil;
    if (!_cmdBuf || !_cmdBuf->_batch) {
        _pendingDrawUniform = {};
        return NO;
    }
    int32_t rc = NM_V2_OK;
    if (isDirect) {
        rc = _pendingDrawUniform.buf_id
            ? nm_v2_batch_draw_primitives_multi_ubo(_cmdBuf->_batch, _pendingDraws.direct, n,
                                                    &_pendingDrawUniform, _pendingDrawOffsets, sliceSz)
            : nm_v2_batch_draw_primitives_multi(_cmdBuf->_batch, _pendingDraws.direct, n);
    } else {
        rc = _pendingDrawUniform.buf_id
            ? nm_v2_batch_draw_indexed_multi_ubo_ex(_cmdBuf->_batch, _pendingDraws.indexed, n,
                                                    &_pendingDrawUniform, _pendingDrawOffsets, sliceSz)
            : nm_v2_batch_draw_indexed_multi(_cmdBuf->_batch, _pendingDraws.indexed, n);
    }
    _pendingDrawUniform = {};
    if (rc != NM_V2_OK) {
        [self _recordError:rc
                   message:(isDirect ? @"nm_v2_batch_draw_primitives_multi failed"
                                     : @"nm_v2_batch_draw_indexed_multi failed")];
        return NO;
    }
    _cmdBuf->_hasGpuCommands = YES;
    return YES;
}

- (BOOL)_flushDrawStateAndCommitDraw:(const NmV2DrawBundle *)drawTail {
    if (_ended || !_slots || !_cmdBuf || !_cmdBuf->_batch) return NO;
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return NO;
    if (!_pipeline || _pipeline->_vsRes.token_id == 0 || _pipeline->_fsRes.token_id == 0) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED
                   message:@"draw issued without valid compiled render pipeline state"];
        return NO;
    }

    if (_requestedPipeline && (_fsBindlessDirty || _pipelineStateDirty) &&
        (_xrFragmentSlots || _requestedPipeline->_xrOutputs || _pipeline != _requestedPipeline)) {
        NMV2XRMasks inputs{};
        for (uint64_t m = _xrFragmentSlots; m; m &= m - 1) {
            const unsigned i = __builtin_ctzll(m);
            if (auto tex = _slots->fragmentTextures[i]) inputs.add(tex->_nmPixelFormat, i);
        }
        auto base = _requestedPipeline;
        auto desc = base->_xrDescriptor;
        unsigned linear = 0;
        for (unsigned i = 0; i < 8; ++i) {
            auto tex = _colorAttachments[i];
            if (tex && tex->_nmPixelFormat == NM_FMT_RGBA16_FLOAT &&
                nm_v2_is_xr10_format(nm_v2_map_mtl_pixel_format(desc.colorAttachments[i].pixelFormat)))
                linear |= 1u << i;
        }
        NMV2RenderPipelineState *selected = base;
        if (linear || !(inputs == base->_xrInputs)) {
            if (linear) {
                desc = [desc copy];
                for (unsigned i = 0; i < 8; ++i)
                    if (linear & (1u << i)) desc.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
            }
            NSError *err = nil;
            selected = (NMV2RenderPipelineState *)[(NMV2DeviceMethods *)base->_device
                _newRenderPipelineStateWithDescriptor:desc xrInputs:inputs options:MTLPipelineOptionNone
                storeToArchive:nil error:&err];
            if (!selected) {
                [self _recordError:NM_V2_ERR_UNSUPPORTED message:err.localizedDescription ?: @"XR variant failed"];
                return NO;
            }
        }
        if (_pipeline != selected) {
            [self setRenderPipelineState:selected];
            _requestedPipeline = base;
        }
    }
    NmV2DrawBundle bnd;
    bnd.flags = 0u;
    NmV2RenderPipelineDesc pipeDesc;
    NmV2ViewportScissorEntry vpEntries[kNMV2MaxViewports];
    NmV2VertexBindingDesc vbBindings[kNMV2MaxVertexBindings];
    uint64_t vbSizes[kNMV2MaxVertexBindings];
    struct NMV2BindlessRefHeap {
        std::vector<uint64_t> ids;
        std::vector<uint32_t> gens;
        std::vector<uint16_t> kinds;
        std::vector<uint16_t> flags;
        std::vector<uint8_t> writes;
    };
    struct NMV2BindlessRefStorage {
        uint64_t stackIds[64];
        uint32_t stackGens[64];
        uint16_t stackKinds[64];
        uint16_t stackFlags[64];
        uint8_t stackWrites[64];
        uint32_t stackCount = 0u;
        std::unique_ptr<NMV2BindlessRefHeap> heap;
    };
    NMV2BindlessRefStorage blRefs[2];
    uint32_t blCount = 0u;

    const BOOL pipelineJustChanged = _pipelineStateDirty;
    BOOL needDepthBias = _depthBiasDirty;
    uint64_t pendingFastPipeKeyToCache = 0ULL;
    NmV2RenderPipelineExt2 glExt2Override{};
    if (_pipelineStateDirty) {
        const uint32_t passSamples =
            (_savedPass.valid && _savedPass.rp.sample_count > 0u) ? _savedPass.rp.sample_count : 1u;
        const uint32_t effSampleMask = nm_gl_effective_sample_mask(
            _sampleMask, _sampleCoverage, _sampleCoverageInvert ? true : false, passSamples);
        uint32_t glPtBits = 0u;
        const uint32_t glRasterPacked = nm_gl_pack_raster_state(
            _lineWidth, _pointSize, effSampleMask, &glPtBits);
        if (_encPipeFastBatch != _cmdBuf->_batch) {
            _encPipeFastBatch = _cmdBuf->_batch;
            _encPipeFastKeyCount = 0u;
        }
        uint64_t fastKey = 0ULL;
        BOOL sdsValid = NO;
        if (glRasterPacked == 0u &&
            _pipeline->_sdsSlab && _pipeline->_sdsVa != 0ULL && _pipeline->_sdsDwords > 0u) {
            __unsafe_unretained NMV2DeviceState *sdsDevSt =
                _cmdBuf->_deviceState ? _cmdBuf->_deviceState : nm_v2_state(_cmdBuf->_device);
            if (sdsDevSt != nil &&
                _pipeline->_sdsEpoch == sdsDevSt->_smallBufEpochAtomic.load(std::memory_order_acquire)) {
                sdsValid = YES;
                if (_pipeline->_psoUid != 0ULL) {
                    fastKey = (_pipeline->_psoUid << 8)
                        | ((uint64_t)(_cullMode & 3u))
                        | ((uint64_t)(_frontFacingCw & 1u) << 2)
                        | ((uint64_t)(_fillMode & 3u) << 3);
                }
            }
        }
        BOOL fastHit = NO;
        if (fastKey != 0ULL) {
            for (uint32_t ki = 0u; ki < _encPipeFastKeyCount; ++ki) {
                if (_encPipeFastKeys[ki] == fastKey) {
                    fastHit = YES;
                    break;
                }
            }
        }
        if (fastHit) {
            bnd.flags |= NM_V2_DRAW_BUNDLE_BIND_PIPELINE_FAST;
            bnd.pipe_fast_key = fastKey;
        } else {
            pipeDesc = _pipeline->_descTemplate;
            pipeDesc.cull_mode = _cullMode;
            pipeDesc.front_facing_cw = _frontFacingCw;
            if (_pipeline->_vsPvtMemBO) nm_v2_cb_retain_fast(_cmdBuf, _pipeline->_vsPvtMemBO);
            if (_pipeline->_fsPvtMemBO) nm_v2_cb_retain_fast(_cmdBuf, _pipeline->_fsPvtMemBO);
            const NmV2ResourceInfo vsPvt = _pipeline->_vsPvtMemBO ? _pipeline->_vsPvtMemBO->_res : NmV2ResourceInfo{};
            const NmV2ResourceInfo fsPvt = _pipeline->_fsPvtMemBO ? _pipeline->_fsPvtMemBO->_res : NmV2ResourceInfo{};
            bnd.flags |= NM_V2_DRAW_BUNDLE_BIND_PIPELINE;
            bnd.fill_mode = _fillMode;
            bnd.pipe_desc = &pipeDesc;
            bnd.mrt_ext = _pipeline->_hasMrtExt ? &_pipeline->_mrtExt : nullptr;
            bnd.linkage_ext = _pipeline->_hasLinkageExt ? &_pipeline->_linkageExt : nullptr;
            if (glRasterPacked != 0u) {
                if (_pipeline->_hasExt2) glExt2Override = _pipeline->_ext2;
                glExt2Override.reserved0 = glRasterPacked;
                glExt2Override.reserved1 = glPtBits;
                bnd.ext2 = &glExt2Override;
            } else {
                bnd.ext2 = _pipeline->_hasExt2 ? &_pipeline->_ext2 : nullptr;
            }
            bnd.vs_pvt_id = vsPvt.token_id;
            bnd.vs_pvt_gen = vsPvt.token_generation;
            bnd.vs_pvt_kind = vsPvt.token_kind;
            bnd.vs_pvt_flags = vsPvt.token_flags;
            bnd.fs_pvt_id = fsPvt.token_id;
            bnd.fs_pvt_gen = fsPvt.token_generation;
            bnd.fs_pvt_kind = fsPvt.token_kind;
            bnd.fs_pvt_flags = fsPvt.token_flags;
            bnd.sds_va = 0ULL;
            bnd.sds_dwords = 0u;
            bnd.sds_bo_id = 0ULL;
            bnd.sds_bo_gen = 0u;
            bnd.sds_bo_kind = 0u;
            bnd.sds_bo_flags = 0u;
            bnd.bin_sds_va = 0ULL;
            bnd.bin_sds_dwords = 0u;
            bnd.bin_sideband_cnt = 0u;
            bnd.bin_sds_bo_id = 0ULL;
            bnd.bin_sds_bo_gen = 0u;
            bnd.bin_sds_bo_kind = 0u;
            bnd.bin_sds_bo_flags = 0u;
            bnd.bin_vs_bo_id = 0ULL;
            bnd.bin_vs_bo_gen = 0u;
            bnd.bin_vs_bo_kind = 0u;
            bnd.bin_vs_bo_flags = 0u;
            bnd.pipe_fast_key = fastKey;
            if (sdsValid) {
                nm_v2_cb_retain_fast(_cmdBuf, _pipeline->_sdsSlab);
                bnd.sds_va = _pipeline->_sdsVa;
                bnd.sds_dwords = _pipeline->_sdsDwords;
                bnd.sds_bo_id = _pipeline->_sdsSlab->_res.token_id;
                bnd.sds_bo_gen = _pipeline->_sdsSlab->_res.token_generation;
                bnd.sds_bo_kind = _pipeline->_sdsSlab->_res.token_kind;
                bnd.sds_bo_flags = _pipeline->_sdsSlab->_res.token_flags;
                if (_pipeline->_binSdsSlab && _pipeline->_binSdsVa != 0ULL && _pipeline->_binSdsDwords > 0u &&
                    _pipeline->_binSdsEpoch == _pipeline->_sdsEpoch && _pipeline->_binVsRes.token_id != 0ULL) {
                    nm_v2_cb_retain_fast(_cmdBuf, _pipeline->_binSdsSlab);
                    if (_pipeline->_binVsShaderSlab) nm_v2_cb_retain_fast(_cmdBuf, _pipeline->_binVsShaderSlab);
                    bnd.bin_sds_va = _pipeline->_binSdsVa;
                    bnd.bin_sds_dwords = _pipeline->_binSdsDwords;
                    bnd.bin_sideband_cnt = _pipeline->_binSidebandEncoded;
                    bnd.bin_sds_bo_id = _pipeline->_binSdsSlab->_res.token_id;
                    bnd.bin_sds_bo_gen = _pipeline->_binSdsSlab->_res.token_generation;
                    bnd.bin_sds_bo_kind = _pipeline->_binSdsSlab->_res.token_kind;
                    bnd.bin_sds_bo_flags = _pipeline->_binSdsSlab->_res.token_flags;
                    bnd.bin_vs_bo_id = _pipeline->_binVsRes.token_id;
                    bnd.bin_vs_bo_gen = _pipeline->_binVsRes.token_generation;
                    bnd.bin_vs_bo_kind = _pipeline->_binVsRes.token_kind;
                    bnd.bin_vs_bo_flags = _pipeline->_binVsRes.token_flags;
                }
                if (fastKey != 0ULL && _encPipeFastKeyCount < 8u) {
                    pendingFastPipeKeyToCache = fastKey;
                }
            }
        }
        if (_pipeline->_fsPrefetch.count > 0 || _pipeline->_fsPrefetch.end_of_quad != 0) {
            bnd.flags |= NM_V2_DRAW_BUNDLE_FS_PREFETCH;
            bnd.fs_prefetch = &_pipeline->_fsPrefetch;
        }
        if (_depthBias != 0.0f || _depthSlopeScale != 0.0f || _depthClipClamp != 0u ||
            _passOpenGLModeEnabled || !_viewportTransformEnabled) {
            needDepthBias = YES;
        }
    }

    const BOOL effectiveOpenGLMode = (_passOpenGLModeEnabled || (_pipeline && _pipeline->_openGLModeEnabled));
    if (_viewportScissorDirty) {
        const uint32_t vpCount = (_viewportCount > 0 && _viewportCount <= kNMV2MaxViewports) ? _viewportCount : 1u;
        const uint32_t scCount = (_scissorCount > 0 && _scissorCount <= kNMV2MaxViewports) ? _scissorCount : 1u;
        const uint32_t count = (vpCount >= scCount) ? vpCount : scCount;
        const uint32_t vpFlags = effectiveOpenGLMode ? NM_V2_VIEWPORT_DEPTH_CLIP_NEG1_TO_1 : 0u;
        for (uint32_t i = 0; i < count; ++i) {
            const MTLViewport &vp = _slots->viewports[(i < vpCount) ? i : (vpCount - 1u)];
            const MTLScissorRect &sc = _slots->scissors[(i < scCount) ? i : (scCount - 1u)];
            vpEntries[i].origin_x = (float)vp.originX;
            vpEntries[i].origin_y = (float)vp.originY;
            vpEntries[i].width = (float)vp.width;
            vpEntries[i].height = (float)vp.height;
            vpEntries[i].znear = (float)vp.znear;
            vpEntries[i].zfar = (float)vp.zfar;
            uint64_t sx = (uint64_t)sc.x;
            uint64_t sy = (uint64_t)sc.y;
            uint64_t sw = (uint64_t)sc.width;
            uint64_t sh = (uint64_t)sc.height;
            if (_renderWidth > 0u && _renderHeight > 0u) {
                if (sx >= (uint64_t)_renderWidth || sy >= (uint64_t)_renderHeight || sw == 0u || sh == 0u) {
                    sx = 0u; sy = 0u; sw = 0u; sh = 0u;
                } else {
                    const uint64_t maxW = (uint64_t)_renderWidth - sx;
                    const uint64_t maxH = (uint64_t)_renderHeight - sy;
                    if (sw > maxW) sw = maxW;
                    if (sh > maxH) sh = maxH;
                }
            }
            vpEntries[i].scissor_x = (uint32_t)sx;
            vpEntries[i].scissor_y = (uint32_t)sy;
            vpEntries[i].scissor_w = (uint32_t)sw;
            vpEntries[i].scissor_h = (uint32_t)sh;
            vpEntries[i].viewport_index = i;
            vpEntries[i].flags = vpFlags;
        }
        bnd.flags |= NM_V2_DRAW_BUNDLE_VIEWPORTS;
        bnd.viewports = vpEntries;
        bnd.viewport_count = count;
    }

    if (_blendColorDirty) {
        bnd.flags |= NM_V2_DRAW_BUNDLE_BLEND_COLOR;
        bnd.blend_color[0] = _blendColor[0];
        bnd.blend_color[1] = _blendColor[1];
        bnd.blend_color[2] = _blendColor[2];
        bnd.blend_color[3] = _blendColor[3];
    }

    if (needDepthBias) {
        uint32_t dbFlags = NM_DEPTH_BIAS_FLAG_APPLY_CLIP_MODE;
        if (_depthBias != 0.0f || _depthSlopeScale != 0.0f) {
            dbFlags |= NM_DEPTH_BIAS_FLAG_POLY_OFFSET_EN;
        }
        if (effectiveOpenGLMode) {
            dbFlags |= NM_V2_DEPTH_BIAS_DEPTH_CLIP_NEG1_TO_1;
        }
        if (!_viewportTransformEnabled) {
            dbFlags |= NM_V2_DEPTH_BIAS_VP_XFORM_DISABLE;
        }
        bnd.flags |= NM_V2_DRAW_BUNDLE_DEPTH_BIAS;
        bnd.depth_bias = _depthBias;
        bnd.depth_slope_scale = _depthSlopeScale;
        bnd.depth_bias_clamp = _depthBiasClamp;
        bnd.depth_clip_clamp = _depthClipClamp;
        bnd.depth_bias_flags = dbFlags;
    }

    if (_depthStencilDirty) {
        bnd.flags |= NM_V2_DRAW_BUNDLE_DEPTH_STENCIL;
        bnd.depth_test_enable = _depthStencil ? _depthStencil->_depthTestEnable : 0u;
        bnd.depth_write_enable = _depthStencil ? _depthStencil->_depthWriteEnable : 0u;
        bnd.depth_compare_func = _depthStencil ? _depthStencil->_depthCompareFunc : NM_COMPARE_ALWAYS;
        bnd.stencil_enable = _depthStencil ? _depthStencil->_stencilEnable : 0u;
        bnd.stencil_front_word = _depthStencil ? _depthStencil->_stencilFrontWord : 0u;
        bnd.stencil_back_word = _depthStencil ? _depthStencil->_stencilBackWord : 0u;
        bnd.stencil_front_read_mask = _depthStencil ? _depthStencil->_stencilFrontReadMask : 0xFFu;
        bnd.stencil_back_read_mask = _depthStencil ? _depthStencil->_stencilBackReadMask : 0xFFu;
        bnd.stencil_front_write_mask = _depthStencil ? _depthStencil->_stencilFrontWriteMask : 0xFFu;
        bnd.stencil_back_write_mask = _depthStencil ? _depthStencil->_stencilBackWriteMask : 0xFFu;
        bnd.stencil_front_ref = _stencilFrontRef;
        bnd.stencil_back_ref = _stencilBackRef;
    }

    const BOOL useAllBufferSlots = nm_v2_disable_bindless_skip() ||
        nm_v2_a830_compositor_uses_all_buffer_slots();
    const uint32_t vsReflBufMask = useAllBufferSlots
        ? 0xFFFFFFFFu : (_pipeline->_fsUsesDescSet1 ? _pipeline->_vsUsedBufSlotMask : _pipeline->_usedBufSlotMask);
    const uint32_t fsReflBufMask = useAllBufferSlots
        ? 0xFFFFFFFFu : (_pipeline->_fsUsesDescSet1 ? _pipeline->_fsUsedBufSlotMask : _pipeline->_usedBufSlotMask);
    // Guardrail #3: _vsZeroBindlessFast / _fsZeroBindlessFast are already forced NO for WindowServer on A830,
    // and additionally gated by !useAllBufferSlots here.
    const BOOL vsZeroBindless = !useAllBufferSlots && _pipeline->_vsZeroBindlessFast;
    const BOOL fsZeroBindless = !useAllBufferSlots && _pipeline->_fsZeroBindlessFast;
    const BOOL needVsBindless = !vsZeroBindless &&
        (nm_v2_disable_bindless_skip() || _vsBindlessDirty || !_hasEmittedVsBindless || ((_vsDirtyBufMask & vsReflBufMask) != 0u));
    const BOOL needFsBindless = !fsZeroBindless &&
        (nm_v2_disable_bindless_skip() || _fsBindlessDirty || !_hasEmittedFsBindless || ((_fsDirtyBufMask & fsReflBufMask) != 0u));
    BOOL preparedVsBindless = NO;
    BOOL preparedFsBindless = NO;
    if (needVsBindless || needFsBindless) {
        auto prepareStageBindless = [&](uint32_t bindlessSlot,
                                        BOOL usesArgbuf,
                                        BOOL usesVaTable,
                                        BOOL hasRefl,
                                        BOOL hasReflSlotMask,
                                        const uint64_t *reflSlotMask,
                                        uint32_t reflectedMaxSlot,
                                        uint32_t uboMask,
                                        uint32_t rwBufMask,
                                        uint64_t rwTexLo,
                                        uint64_t rwTexHi,
                                        uint32_t activeBufMask,
                                        uint64_t activeTexMaskLo,
                                        uint64_t activeTexMaskHi,
                                        uint16_t activeSampMask,
                                        __unsafe_unretained NMV2Buffer *const *bufs,
                                        __unsafe_unretained NMV2TransientBO **tbufs,
                                        uint64_t *offs,
                                        const uint64_t *szs,
                                        __unsafe_unretained NMV2Buffer *const *fallbackBufs,
                                        __unsafe_unretained NMV2TransientBO **fallbackTbufs,
                                        uint64_t *fallbackOffs,
                                        const uint64_t *fallbackSzs,
                                        __unsafe_unretained NMV2Texture *const *texs,
                                        __unsafe_unretained NMV2Texture *const *fallbackTexs,
                                        __unsafe_unretained NMV2SamplerState *const *samps,
                                        __unsafe_unretained NMV2SamplerState *const *fallbackSamps,
                                        const NMV2InlineSamplerSlot *inlineSamps,
                                        uint32_t inlineSampCount,
                                        uint32_t fbFetchMask) -> BOOL {
            if (blCount >= 2u) return NO;
            NMV2BindlessRefStorage &rs = blRefs[blCount];
            // SP_*_BINDLESS_BASE has no bounds register: a shader read of a slot past the slice lands in
            // whatever the arena packed next (usually the next draw's descriptors). Cover every slot the
            // shader's reflection names, bound or not, so an unbound one reads the zeroed slice instead.
            uint32_t maxSlot = reflectedMaxSlot;
            if (useAllBufferSlots) {
                // A830 WindowServer reflection can omit buffer slots; keep all 31 buffer slots
                // inside the zeroed slice so unbound/unreflected buffer reads never hit stale arena data.
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_BUFFER_BASE + 30u);
            }
            if (activeBufMask != 0u) {
                const uint32_t hiBuf = 31u - (uint32_t)__builtin_clz(activeBufMask);
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_BUFFER_BASE + hiBuf);
            }
            if (activeTexMaskHi != 0ULL) {
                const uint32_t hiTex = 64u + (63u - (uint32_t)__builtin_clzll(activeTexMaskHi));
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_TEXTURE_BASE + hiTex);
            } else if (activeTexMaskLo != 0ULL) {
                const uint32_t hiTex = 63u - (uint32_t)__builtin_clzll(activeTexMaskLo);
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_TEXTURE_BASE + hiTex);
            }
            if (activeSampMask != 0u) {
                const uint32_t hiSamp = 31u - (uint32_t)__builtin_clz((uint32_t)activeSampMask);
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_SAMPLER_BASE + hiSamp);
            }
            for (uint32_t i = 0; i < inlineSampCount && i < kNMV2MaxInlineSamplers; ++i) {
                const uint32_t isSlot = inlineSamps[i].slot;
                if (isSlot >= NM_A740_SLOT_INLINE_SAMP_BASE &&
                    isSlot < NM_A740_SLOT_INLINE_SAMP_BASE + NM_A740_SLOT_INLINE_SAMP_MAX) {
                    maxSlot = std::max(maxSlot, isSlot);
                }
            }
            if (usesVaTable) {
                maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_BUF_VA_TABLE);
            }
            (void)fbFetchMask;
            const size_t gfxAlign = nm_v2_desc_page_align_enabled() ? 4096u : 64u;
            size_t poolBytes = usesArgbuf
                ? (size_t)NM_A740_BINDLESS_ARGBUF_TABLE_BYTES
                : ((((size_t)(maxSlot + 1u) * (size_t)NM_A740_BINDLESS_DESC_BYTES) + (gfxAlign - 1u)) & ~(gfxAlign - 1u));
            // Without binding reflection nothing bounds the slots the shader reads: keep the full table.
            if (!usesArgbuf && !hasRefl) poolBytes = (size_t)NM_A740_BINDLESS_TABLE_BYTES;
            if (!usesArgbuf) {
                if (poolBytes < gfxAlign) poolBytes = gfxAlign;
                if (poolBytes > (size_t)NM_A740_BINDLESS_TABLE_BYTES) poolBytes = (size_t)NM_A740_BINDLESS_TABLE_BYTES;
            }
            const BOOL zeroInitFull =
                (!hasRefl || !hasReflSlotMask || !reflSlotMask || usesArgbuf ||
                 useAllBufferSlots || nm_v2_disable_bindless_skip() || nm_v2_zero_full_desc_slice());
            uint64_t descPoolOff = 0ULL;
            __unsafe_unretained NMV2TransientBO *descPool = nil;
            // Pack reflected tables locally (up to full 16 KiB table so textured shaders with
            // slot 160 read-sampler still hit the cache). Compare descriptor contents, never
            // object identities (views and offsets may have changed).
            alignas(64) uint8_t scratch[NM_A740_BINDLESS_TABLE_BYTES];
            const bool cacheable = hasRefl && !usesArgbuf && poolBytes <= sizeof(scratch) &&
                !nm_v2_disable_bindless_skip() && !nm_v2_desc_page_align_enabled();
            const bool sparseCache = cacheable && !zeroInitFull;
            auto allocateTable = [&](BOOL zero) -> uint8_t * {
                (void)nm_v2_cb_desc_arena_slice_fast(_cmdBuf, poolBytes, zero, &descPool, &descPoolOff);
                if (!descPool || !descPool->_res.cpu_ptr) {
                    [self _recordError:NM_V2_ERR_BACKEND message:@"failed to allocate graphics bindless pool"];
                    return nullptr;
                }
                return (uint8_t *)descPool->_res.cpu_ptr + descPoolOff;
            };
            uint8_t *poolBase = cacheable ? scratch : allocateTable(zeroInitFull);
            if (!poolBase) return NO;
            uint64_t zeroedSlotMask[4] = {};
            if (cacheable && !sparseCache) {
                memset(scratch, 0, poolBytes);
            } else if (sparseCache) {
                // Zero every reflected slot in `scratch` up front so unbound optional slots
                // and trailing bytes (16..63) of buffer/sampler descriptors never leak
                // uninitialized stack memory into GPU bindless tables or SliceCache compares.
                const size_t totalSliceSlots = poolBytes / (size_t)NM_A740_BINDLESS_DESC_BYTES;
                for (uint32_t w = 0u; w < 4u; ++w) {
                    uint64_t bits = reflSlotMask[w];
                    const size_t baseSlot = (size_t)(w << 6u);
                    if (baseSlot >= totalSliceSlots) {
                        bits = 0ULL;
                    } else if (baseSlot + 64u > totalSliceSlots) {
                        const uint32_t rem = (uint32_t)(totalSliceSlots - baseSlot);
                        bits &= (rem >= 64u) ? ~0ULL : ((1ULL << rem) - 1ULL);
                    }
                    zeroedSlotMask[w] = bits;
                    while (bits != 0ULL) {
                        const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                        bits &= (bits - 1ULL);
                        memset(scratch + (size_t)((w << 6u) | b) * (size_t)NM_A740_BINDLESS_DESC_BYTES,
                               0, NM_A740_BINDLESS_DESC_BYTES);
                    }
                }
            }
            auto slotPtr = [&](uint32_t slot) -> uint32_t * {
                uint8_t *p = poolBase + (size_t)slot * NM_A740_BINDLESS_DESC_BYTES;
                if (sparseCache && slot < NM_A740_BINDLESS_SLOT_COUNT) {
                    const uint64_t bit = 1ULL << (slot & 63u);
                    if ((zeroedSlotMask[slot >> 6u] & bit) == 0ULL) {
                        zeroedSlotMask[slot >> 6u] |= bit;
                        memset(p, 0, NM_A740_BINDLESS_DESC_BYTES);
                    }
                }
                return reinterpret_cast<uint32_t *>(p);
            };
            uint64_t writtenSlotMask[4] = {};
            auto markWritten = [&](uint32_t slot) {
                if (slot < NM_A740_BINDLESS_SLOT_COUNT) {
                    writtenSlotMask[slot >> 6u] |= (1ULL << (slot & 63u));
                }
            };
            auto pushRef = [&](const NmV2ResourceInfo &r, uint8_t isWrite) {
                if (r.token_id == 0) return;
                if (!rs.heap && rs.stackCount < 64u) {
                    rs.stackIds[rs.stackCount] = r.token_id;
                    rs.stackGens[rs.stackCount] = r.token_generation;
                    rs.stackKinds[rs.stackCount] = r.token_kind;
                    rs.stackFlags[rs.stackCount] = r.token_flags;
                    rs.stackWrites[rs.stackCount] = isWrite;
                    ++rs.stackCount;
                    return;
                }
                if (!rs.heap) {
                    rs.heap = std::make_unique<NMV2BindlessRefHeap>();
                    rs.heap->ids.assign(rs.stackIds, rs.stackIds + rs.stackCount);
                    rs.heap->gens.assign(rs.stackGens, rs.stackGens + rs.stackCount);
                    rs.heap->kinds.assign(rs.stackKinds, rs.stackKinds + rs.stackCount);
                    rs.heap->flags.assign(rs.stackFlags, rs.stackFlags + rs.stackCount);
                    rs.heap->writes.assign(rs.stackWrites, rs.stackWrites + rs.stackCount);
                }
                rs.heap->ids.push_back(r.token_id);
                rs.heap->gens.push_back(r.token_generation);
                rs.heap->kinds.push_back(r.token_kind);
                rs.heap->flags.push_back(r.token_flags);
                rs.heap->writes.push_back(isWrite);
            };
            _scratchPhysAcc.clear();
            uint64_t slotVAs[32] = {};

            uint32_t bm = activeBufMask;
            while (bm != 0u) {
                const uint32_t slot = (uint32_t)__builtin_ctz(bm);
                bm &= (bm - 1u);
                uint64_t va = 0;
                uint64_t sz = 0;
                __unsafe_unretained NMV2Buffer *chosenBuf = nil;
                uint64_t chosenOff = 0;
                NmV2ResourceInfo chosenResVal{};
                BOOL hasChosenRes = NO;
                BOOL isTransient = NO;
                BOOL usedFallbackTbuf = NO;
                __unsafe_unretained NMV2TransientBO *chosenTbuf = nil;
                if (bufs && bufs[slot] && bufs[slot]->_res.gpu_va != 0) {
                    chosenBuf = bufs[slot];
                    chosenOff = offs[slot];
                    va = chosenBuf->_res.gpu_va + chosenOff;
                    sz = szs[slot] ? szs[slot] : (chosenBuf->_length - chosenOff);
                    chosenResVal = chosenBuf->_res;
                    hasChosenRes = YES;
                } else if (tbufs && tbufs[slot] && tbufs[slot]->_res.gpu_va != 0) {
                    chosenTbuf = tbufs[slot];
                    chosenOff = offs ? offs[slot] : 0ULL;
                    va = chosenTbuf->_res.gpu_va + chosenOff;
                    sz = szs[slot] ? szs[slot] : (chosenTbuf->_res.size_bytes - chosenOff);
                    chosenResVal = chosenTbuf->_res;
                    hasChosenRes = YES;
                    isTransient = YES;
                } else if (fallbackBufs && fallbackBufs[slot] && fallbackBufs[slot]->_res.gpu_va != 0) {
                    chosenBuf = fallbackBufs[slot];
                    chosenOff = fallbackOffs[slot];
                    va = chosenBuf->_res.gpu_va + chosenOff;
                    sz = fallbackSzs[slot] ? fallbackSzs[slot] : (chosenBuf->_length - chosenOff);
                    chosenResVal = chosenBuf->_res;
                    hasChosenRes = YES;
                } else if (fallbackTbufs && fallbackTbufs[slot] && fallbackTbufs[slot]->_res.gpu_va != 0) {
                    chosenTbuf = fallbackTbufs[slot];
                    chosenOff = fallbackOffs ? fallbackOffs[slot] : 0ULL;
                    va = chosenTbuf->_res.gpu_va + chosenOff;
                    sz = fallbackSzs[slot] ? fallbackSzs[slot] : (chosenTbuf->_res.size_bytes - chosenOff);
                    chosenResVal = chosenTbuf->_res;
                    hasChosenRes = YES;
                    isTransient = YES;
                    usedFallbackTbuf = YES;
                }
                if (va != 0 && sz > 0) {
                    const BOOL isUbo = (uboMask & (1u << slot)) != 0u;
                    uint8_t slotIsWrite = isUbo
                        ? 0u
                        : ((!hasRefl || (rwBufMask & (1u << slot))) ? 1u : 0u);
                    // nm04a Pillar 3: fail closed on reflected GPU writes to RO buffers. Without
                    // reflection the write is only assumed, so a read-only buffer is bound as read.
                    if (chosenBuf && chosenBuf->_isGpuRo && slotIsWrite != 0u && !hasRefl) slotIsWrite = 0u;
                    if (chosenBuf && chosenBuf->_isGpuRo && slotIsWrite != 0u) {
                        [self _recordError:NM_V2_ERR_INVALID_ARG
                                   message:[NSString stringWithFormat:@"graphics set %u shader attempts GPU write to read-only buffer at slot %u",
                                                                      bindlessSlot, slot]];
                        return NO;
                    }
                    if (isTransient && slotIsWrite != 0u && chosenTbuf) {
                        if (!chosenTbuf->_isStandaloneWritable) {
                            if (sz > (uint64_t)(SIZE_MAX - 63u)) {
                                [self _recordError:NM_V2_ERR_INVALID_ARG
                                           message:@"graphics writable setBytes size overflow"];
                                return NO;
                            }
                            const size_t copyLen = (size_t)sz;
                            const size_t allocLen = (copyLen + 63u) & ~((size_t)63u);
                            const void *srcPtr = (chosenTbuf->_res.cpu_ptr &&
                                                  chosenOff + copyLen <= chosenTbuf->_res.size_bytes)
                                ? ((const uint8_t *)chosenTbuf->_res.cpu_ptr + chosenOff)
                                : nullptr;
                            NMV2TransientBO *rwBo = nm_v2_alloc_pooled_staging_bo(
                                _cmdBuf->_device, srcPtr, copyLen, allocLen ? allocLen : 64u, YES);
                            if (!rwBo || rwBo->_res.token_id == 0 || rwBo->_res.gpu_va == 0ULL) {
                                [self _recordError:NM_V2_ERR_BACKEND
                                           message:@"graphics writable setBytes staging BO alloc failed"];
                                return NO;
                            }
                            rwBo->_isStandaloneWritable = YES;
                            NMV2_LOCK(_cmdBuf) {
                                [_cmdBuf->_retainedObjects addObject:rwBo];
                            }
                            if (usedFallbackTbuf) {
                                fallbackTbufs[slot] = rwBo;
                                if (fallbackOffs) fallbackOffs[slot] = 0ULL;
                                if (fallbackTbufs == _slots->vertexTransientBuffers) _vertexBuffersDirty = YES;
                            } else {
                                tbufs[slot] = rwBo;
                                if (offs) offs[slot] = 0ULL;
                                if (tbufs == _slots->vertexTransientBuffers) _vertexBuffersDirty = YES;
                            }
                            chosenTbuf = rwBo;
                            chosenOff = 0ULL;
                        }
                        chosenResVal = chosenTbuf->_res;
                        va = chosenTbuf->_res.gpu_va + chosenOff;
                    }
                    slotVAs[slot] = va;
                    // Fast path: 16B-aligned UBO skips __weak _cmdBuf->_device load + ARC retains/releases.
                    const NmEmitStatus pst = (isUbo && chosenBuf && (va & 15ULL) != 0ULL)
                        ? nm_v2_pack_ubo_or_stage(_cmdBuf->_device, _cmdBuf, chosenBuf, chosenOff, sz,
                                                  slotPtr(NM_A740_SLOT_BUFFER_BASE + slot), &chosenResVal,
                                                  nullptr, YES)
                        : (isUbo
                            ? nm_v2_pack_ubo_descriptor(va, sz, slotPtr(NM_A740_SLOT_BUFFER_BASE + slot))
                            : nm_v2_pack_buffer_descriptor(va, sz, slotPtr(NM_A740_SLOT_BUFFER_BASE + slot)));
                    if (pst != NM_EMIT_OK) {
                        [self _recordError:NM_V2_ERR_INVALID_ARG
                                   message:[NSString stringWithFormat:@"graphics set %u buffer slot %u descriptor pack failed (status=%d, va=0x%llx, sz=%llu)",
                                                                      bindlessSlot, slot, (int)pst, (unsigned long long)va, (unsigned long long)sz]];
                        return NO;
                    }
                    markWritten(NM_A740_SLOT_BUFFER_BASE + slot);
                    if (hasChosenRes) {
                        if (chosenBuf && chosenBuf->_physRange.byteExtent != 0ULL) {
                            nm_v2_append_buffer_subrange_access(_scratchPhysAcc, chosenBuf, chosenOff, sz, (slotIsWrite != 0u));
                        }
                        if (chosenBuf && slotIsWrite != 0u) {
                            _cmdBuf->_curBatchHasGpuBufferWrite = YES;
                        }
                        pushRef(chosenResVal, slotIsWrite);
                    }
                }
            }
            if (usesVaTable) {
                struct {
                    uint64_t slotVAs[32];
                    uint32_t dynTgBases[32];
                } vaTable = {};
                memcpy(vaTable.slotVAs, slotVAs, sizeof(slotVAs));
                NMV2TransientBO *vaBo = nm_v2_alloc_pooled_staging_bo(
                    _cmdBuf->_device, &vaTable, sizeof(vaTable), sizeof(vaTable), YES);
                if (!vaBo || vaBo->_res.token_id == 0 || vaBo->_res.gpu_va == 0ULL) {
                    [self _recordError:NM_V2_ERR_BACKEND
                               message:@"graphics buffer VA table staging BO alloc failed"];
                    return NO;
                }
                nm_v2_cb_retain_fast(_cmdBuf, vaBo);
                if (nm_v2_pack_ubo_descriptor(vaBo->_res.gpu_va, sizeof(vaTable),
                                              slotPtr(NM_A740_SLOT_BUF_VA_TABLE)) != NM_EMIT_OK) {
                    [self _recordError:NM_V2_ERR_BACKEND
                               message:@"graphics buffer VA table UBO descriptor pack failed"];
                    return NO;
                }
                markWritten(NM_A740_SLOT_BUF_VA_TABLE);
                pushRef(vaBo->_res, 0u);
            }
            auto processTexSlot = [&](uint32_t t) -> BOOL {
                __unsafe_unretained NMV2Texture *tex =
                    (texs && texs[t]) ? texs[t] : ((fallbackTexs && fallbackTexs[t]) ? fallbackTexs[t] : nil);
                if (!tex) return YES;
                if ([tex _packA740Descriptor:slotPtr(NM_A740_SLOT_TEXTURE_BASE + t)]) {
                    markWritten(NM_A740_SLOT_TEXTURE_BASE + t);
                } else {
                    if (!zeroInitFull) {
                        memset(slotPtr(NM_A740_SLOT_TEXTURE_BASE + t), 0, NM_A740_BINDLESS_DESC_BYTES);
                    }
                    nm_v2_oslog_err("gfx.packTexDesc FAIL set=%u slot=%u fmt=%u mtlFmt=%lu type=%lu %lux%lu stride=%lu va=0x%llx lay=%u",
                                    bindlessSlot, t, (unsigned)tex->_nmPixelFormat,
                                    (unsigned long)tex->_desc.pixelFormat, (unsigned long)tex->_desc.textureType,
                                    (unsigned long)tex->_desc.width, (unsigned long)tex->_desc.height,
                                    (unsigned long)tex->_bytesPerRow, (unsigned long long)tex->_res.gpu_va,
                                    (unsigned)tex->_layout);
                    nm_v2_diag_logf("graphics set %u texture slot %u descriptor pack failed fmt=%u %lux%lu stride=%lu layer=%u",
                                    bindlessSlot, t, (unsigned)tex->_nmPixelFormat,
                                    (unsigned long)tex->_desc.width, (unsigned long)tex->_desc.height,
                                    (unsigned long)tex->_bytesPerRow, (unsigned)tex->_layerSizeBytes);
                    if (__builtin_expect(tex->_hasIosurfaceBacking, 0) &&
                        (tex->_iosurfaceShadowRoot || tex->_plane1ShadowRoot)) {
                        [self _recordError:NM_V2_ERR_INVALID_ARG
                                   message:[NSString stringWithFormat:@"graphics set %u shadowed texture slot %u descriptor pack failed",
                                                                      bindlessSlot, t]];
                        return NO;
                    }
                }
                const BOOL texRo = tex->_gpuReadOnly || tex->_isImmutableGpuRo;
                const BOOL texWritable = hasRefl
                    ? ((t < 64u) ? ((rwTexLo & (1ULL << t)) != 0ULL)
                                 : ((rwTexHi & (1ULL << (t - 64u))) != 0ULL))
                    : (!texRo && ((tex->_desc.usage == MTLTextureUsageUnknown) ||
                                  ((tex->_desc.usage & MTLTextureUsageShaderWrite) != 0)));
                if (texWritable && (tex->_gpuReadOnly || tex->_isImmutableGpuRo)) {
                    [self _recordError:NM_V2_ERR_INVALID_ARG
                               message:[NSString stringWithFormat:@"graphics set %u shader attempts GPU write to read-only texture at slot %u",
                                                                  bindlessSlot, t]];
                    return NO;
                }
                if (!_inGmemPreloadDraw &&
                    (__builtin_expect(tex->_hasIosurfaceBacking, 0) ||
                     tex->_isBufferShadow || tex->_parentBuffer || tex->_parentTexture)) {
                    nm_v2_append_texture_accesses(_scratchPhysAcc, tex, texWritable);
                }
                const uint8_t tw = _inGmemPreloadDraw ? 2u : (texWritable ? 1u : 0u);
                pushRef(tex->_res, tw);
                if (tex->_plane1Res.token_id != 0) pushRef(tex->_plane1Res, tw);
                return YES;
            };
            uint64_t tmLo = activeTexMaskLo;
            while (tmLo != 0ULL) {
                const uint32_t t = (uint32_t)__builtin_ctzll(tmLo);
                tmLo &= (tmLo - 1ULL);
                if (!processTexSlot(t)) return NO;
            }
            uint64_t tmHi = activeTexMaskHi;
            while (tmHi != 0ULL) {
                const uint32_t t = 64u + (uint32_t)__builtin_ctzll(tmHi);
                tmHi &= (tmHi - 1ULL);
                if (!processTexSlot(t)) return NO;
            }
            uint32_t sm = (uint32_t)activeSampMask;
            while (sm != 0u) {
                const uint32_t s = (uint32_t)__builtin_ctz(sm);
                sm &= (sm - 1u);
                __unsafe_unretained NMV2SamplerState *samp =
                    (samps && samps[s]) ? samps[s] : ((fallbackSamps && fallbackSamps[s]) ? fallbackSamps[s] : nil);
                if (samp) {
                    memcpy(slotPtr(NM_A740_SLOT_SAMPLER_BASE + s), samp->_a740Descriptor,
                           NM_A740_BINDLESS_DESC_BYTES);
                    markWritten(NM_A740_SLOT_SAMPLER_BASE + s);
                }
            }
            for (uint32_t i = 0; i < inlineSampCount && i < kNMV2MaxInlineSamplers; ++i) {
                const NMV2InlineSamplerSlot &is = inlineSamps[i];
                if (is.slot >= NM_A740_SLOT_INLINE_SAMP_BASE &&
                    is.slot < NM_A740_SLOT_INLINE_SAMP_BASE + NM_A740_SLOT_INLINE_SAMP_MAX) {
                    memcpy(slotPtr(is.slot), is.dwords, NM_A740_BINDLESS_DESC_BYTES);
                    markWritten(is.slot);
                }
            }
            if (!zeroInitFull) {
                const size_t totalSliceSlots = poolBytes / (size_t)NM_A740_BINDLESS_DESC_BYTES;
                for (uint32_t w = 0u; w < 4u; ++w) {
                    uint64_t uninit = reflSlotMask[w] & ~writtenSlotMask[w];
                    while (uninit != 0ULL) {
                        const uint32_t b = (uint32_t)__builtin_ctzll(uninit);
                        uninit &= (uninit - 1ULL);
                        const uint32_t slotIdx = (w << 6u) | b;
                        if ((size_t)slotIdx < totalSliceSlots) {
                            memset(slotPtr(slotIdx), 0, NM_A740_BINDLESS_DESC_BYTES);
                        }
                    }
                }
            }
            (void)fbFetchMask;
            if (!_scratchPhysAcc.empty()) {
                if (![_cmdBuf _recordCommandAccesses:_scratchPhysAcc allowSplit:NO outDidSplit:nullptr]) {
                    return NO;
                }
            }

            if (sparseCache) {
                const size_t totalSliceSlots = poolBytes / (size_t)NM_A740_BINDLESS_DESC_BYTES;
                uint64_t effMask[4] = {};
                for (uint32_t w = 0u; w < 4u; ++w) {
                    uint64_t m = reflSlotMask[w] | writtenSlotMask[w];
                    const size_t baseSlot = (size_t)(w << 6u);
                    if (baseSlot >= totalSliceSlots) {
                        m = 0ULL;
                    } else if (baseSlot + 64u > totalSliceSlots) {
                        const uint32_t rem = (uint32_t)(totalSliceSlots - baseSlot);
                        m &= (rem >= 64u) ? ~0ULL : ((1ULL << rem) - 1ULL);
                    }
                    effMask[w] = m;
                }
                const uint64_t cacheKey = SliceCache::sparseKey(scratch, effMask);
                if (!_tableCache[bindlessSlot].lookupMaskedWithKey(scratch, poolBytes, effMask, cacheKey, &descPool, &descPoolOff)) {
                    // sparseCache guarantees every reflected & written slot in effMask was zeroed
                    // or written in `scratch` and is copied below; skip redundant full-slice memset.
                    uint8_t *dst = allocateTable(NO);
                    if (!dst) return NO;
                    for (uint32_t w = 0u; w < 4u; ++w) {
                        uint64_t bits = effMask[w];
                        while (bits != 0ULL) {
                            const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                            bits &= (bits - 1ULL);
                            const size_t off = (size_t)((w << 6u) | b) * (size_t)NM_A740_BINDLESS_DESC_BYTES;
                            memcpy(dst + off, scratch + off, NM_A740_BINDLESS_DESC_BYTES);
                        }
                    }
                    _tableCache[bindlessSlot].rememberMaskedWithKey(descPool, descPoolOff, poolBytes, effMask, cacheKey);
                }
            } else if (cacheable && !_tableCache[bindlessSlot].lookup(scratch, poolBytes, &descPool, &descPoolOff)) {
                uint8_t *dst = allocateTable(NO);
                if (!dst) return NO;
                memcpy(dst, scratch, poolBytes);
                _tableCache[bindlessSlot].remember(scratch, descPool, descPoolOff, poolBytes);
            }
            const uint32_t finalRefCount = !rs.heap ? rs.stackCount : (uint32_t)rs.heap->ids.size();
            NmV2BindlessBundleSlot &bs = bnd.bindless[blCount];
            bs.slot = bindlessSlot;
            bs.ref_count = finalRefCount;
            bs.pool_id = descPool->_res.token_id;
            bs.pool_gen = descPool->_res.token_generation;
            bs.pool_kind = descPool->_res.token_kind;
            bs.pool_flags = descPool->_res.token_flags;
            bs.pool_offset = descPoolOff;
            bs.pool_slice_bytes = (uint64_t)poolBytes;
            bs.ref_ids = finalRefCount ? (!rs.heap ? rs.stackIds : rs.heap->ids.data()) : nullptr;
            bs.ref_gens = finalRefCount ? (!rs.heap ? rs.stackGens : rs.heap->gens.data()) : nullptr;
            bs.ref_kinds = finalRefCount ? (!rs.heap ? rs.stackKinds : rs.heap->kinds.data()) : nullptr;
            bs.ref_flags = finalRefCount ? (!rs.heap ? rs.stackFlags : rs.heap->flags.data()) : nullptr;
            bs.ref_is_write = finalRefCount ? (!rs.heap ? rs.stackWrites : rs.heap->writes.data()) : nullptr;
            bnd.flags |= (blCount == 0u) ? NM_V2_DRAW_BUNDLE_BINDLESS_0 : NM_V2_DRAW_BUNDLE_BINDLESS_1;
            blCount += 1u;
            return YES;
        };

        if (_pipeline->_fsUsesDescSet1) {
            if (needVsBindless) {
                if (!prepareStageBindless(0u, _pipeline->_vsUsesArgbufSlots,
                                          _pipeline->_vsUsesBufferVaTable, _pipeline->_vsHasBindingReflection,
                                          _pipeline->_vsHasReflectedSlotMask, _pipeline->_vsReflectedSlotMask,
                                          _pipeline->_vsMaxBindlessSlot, _pipeline->_vsUboSlotMask, _pipeline->_vsRwBufSlotMask,
                                          _pipeline->_vsRwTexSlotMaskLo, _pipeline->_vsRwTexSlotMaskHi,
                                          (_vsBufMask & vsReflBufMask), _vsTexMaskLo, _vsTexMaskHi, _vsSampMask,
                                          _slots->vertexBuffers, _slots->vertexTransientBuffers,
                                          _slots->vertexOffsets, _slots->vertexSizes,
                                          nullptr, nullptr, nullptr, nullptr,
                                          _slots->vertexTextures, nullptr,
                                          _slots->vertexSamplers, nullptr,
                                          _pipeline->_vsInlineSamplers, _pipeline->_vsInlineSamplerCount,
                                          0u)) {
                    return NO;
                }
                preparedVsBindless = YES;
            }
            if (needFsBindless) {
                if (!prepareStageBindless(1u, _pipeline->_fsUsesArgbufSlots,
                                          _pipeline->_fsUsesBufferVaTable, _pipeline->_fsHasBindingReflection,
                                          _pipeline->_fsHasReflectedSlotMask, _pipeline->_fsReflectedSlotMask,
                                          _pipeline->_fsMaxBindlessSlot, _pipeline->_fsUboSlotMask, _pipeline->_fsRwBufSlotMask,
                                          _pipeline->_fsRwTexSlotMaskLo, _pipeline->_fsRwTexSlotMaskHi,
                                          (_fsBufMask & fsReflBufMask), _fsTexMaskLo, _fsTexMaskHi, _fsSampMask,
                                          _slots->fragmentBuffers, _slots->fragmentTransientBuffers,
                                          _slots->fragmentOffsets, _slots->fragmentSizes,
                                          nullptr, nullptr, nullptr, nullptr,
                                          _slots->fragmentTextures, nullptr,
                                          _slots->fragmentSamplers, nullptr,
                                          _pipeline->_fsInlineSamplers, _pipeline->_fsInlineSamplerCount,
                                          _pipeline->_fsFbFetchMask)) {
                    return NO;
                }
                preparedFsBindless = YES;
            }
        } else {
            if (!prepareStageBindless(0u, _pipeline->_usesArgbufSlots,
                                      (_pipeline->_vsUsesBufferVaTable || _pipeline->_fsUsesBufferVaTable),
                                      _pipeline->_hasBindingReflection,
                                      _pipeline->_hasReflectedSlotMask, _pipeline->_reflectedSlotMask,
                                      _pipeline->_maxBindlessSlot, _pipeline->_uboSlotMask, _pipeline->_rwBufSlotMask,
                                      _pipeline->_rwTexSlotMaskLo, _pipeline->_rwTexSlotMaskHi,
                                      ((_fsBufMask | _vsBufMask) & vsReflBufMask), (_fsTexMaskLo | _vsTexMaskLo),
                                      (_fsTexMaskHi | _vsTexMaskHi), (uint16_t)(_fsSampMask | _vsSampMask),
                                      _slots->fragmentBuffers, _slots->fragmentTransientBuffers,
                                      _slots->fragmentOffsets, _slots->fragmentSizes,
                                      _slots->vertexBuffers, _slots->vertexTransientBuffers,
                                      _slots->vertexOffsets, _slots->vertexSizes,
                                      _slots->fragmentTextures, _slots->vertexTextures,
                                      _slots->fragmentSamplers, _slots->vertexSamplers,
                                      _pipeline->_inlineSamplers, _pipeline->_inlineSamplerCount,
                                      _pipeline->_fsFbFetchMask)) {
                return NO;
            }
            preparedVsBindless = YES;
            preparedFsBindless = YES;
        }
    }

    BOOL tier2JustBound = NO;
    __unsafe_unretained NMV2DeviceState *cachedDevSt =
        _cmdBuf->_deviceState ? _cmdBuf->_deviceState : nm_v2_state(_cmdBuf->_device);
    if (!_tier2HeapsBound) {
        NmV2ResourceInfo t2Tex{}, t2Smp{};
        if (cachedDevSt && [cachedDevSt _getTier2HeapTokensTex:&t2Tex smp:&t2Smp]) {
            (void)nm_v2_batch_set_graphics_bindless(_cmdBuf->_batch, 2u, t2Tex.token_id,
                                                    t2Tex.token_generation, t2Tex.token_kind, t2Tex.token_flags);
            (void)nm_v2_batch_set_graphics_bindless(_cmdBuf->_batch, 3u, t2Smp.token_id,
                                                    t2Smp.token_generation, t2Smp.token_kind, t2Smp.token_flags);
            tier2JustBound = YES;
            _tier2HeapsBound = YES;
        }
    }

    const BOOL emittedBindless = needVsBindless || needFsBindless || tier2JustBound;
    const BOOL isA750 = emittedBindless && cachedDevSt && nm_v2_chip_has_a7xx_gen3_consts(cachedDevSt->_devInfo.chip_id);
    if (pipelineJustChanged || (isA750 && emittedBindless)) {
        if (_pipeline->_vsConstsUboIdx >= 0 && _pipeline->_vsConstantDataSize > 0) {
            bnd.flags |= NM_V2_DRAW_BUNDLE_VS_UBO;
            bnd.vs_ubo_idx = (uint32_t)_pipeline->_vsConstsUboIdx;
            bnd.vs_ubo_id = _pipeline->_vsRes.token_id;
            bnd.vs_ubo_gen = _pipeline->_vsRes.token_generation;
            bnd.vs_ubo_kind = _pipeline->_vsRes.token_kind;
            bnd.vs_ubo_flags = _pipeline->_vsRes.token_flags;
            bnd.vs_ubo_offset = (uint64_t)_pipeline->_vsConstantDataOffset;
            bnd.vs_ubo_size = (uint64_t)_pipeline->_vsConstantDataSize;
        }
        if (_pipeline->_fsConstsUboIdx >= 0 && _pipeline->_fsConstantDataSize > 0) {
            bnd.flags |= NM_V2_DRAW_BUNDLE_FS_UBO;
            bnd.fs_ubo_idx = (uint32_t)_pipeline->_fsConstsUboIdx;
            bnd.fs_ubo_id = _pipeline->_fsRes.token_id;
            bnd.fs_ubo_gen = _pipeline->_fsRes.token_generation;
            bnd.fs_ubo_kind = _pipeline->_fsRes.token_kind;
            bnd.fs_ubo_flags = _pipeline->_fsRes.token_flags;
            bnd.fs_ubo_offset = (uint64_t)_pipeline->_fsConstantDataOffset;
            bnd.fs_ubo_size = (uint64_t)_pipeline->_fsConstantDataSize;
        }
        if (_pipeline->_vsImmWords.length > 0) {
            bnd.vs_consts_dst_off_vec4s = _pipeline->_vsImmConstOffsetVec4;
            if (!nm_v2_disable_ss6_indirect_consts() &&
                _pipeline->_vsImmWordsVec4s > 0 &&
                _pipeline->_vsRes.token_id != 0) {
                bnd.flags |= NM_V2_DRAW_BUNDLE_VS_CONSTS_INDIRECT;
                bnd.vs_consts_bo_id = _pipeline->_vsRes.token_id;
                bnd.vs_consts_bo_gen = _pipeline->_vsRes.token_generation;
                bnd.vs_consts_bo_kind = _pipeline->_vsRes.token_kind;
                bnd.vs_consts_bo_flags = _pipeline->_vsRes.token_flags;
                bnd.vs_consts_bo_offset = _pipeline->_vsImmWordsOffset;
                bnd.vs_consts_num_vec4s = _pipeline->_vsImmWordsVec4s;
            } else {
                bnd.flags |= NM_V2_DRAW_BUNDLE_VS_CONSTS;
                bnd.vs_consts_byte_len = (uint32_t)_pipeline->_vsImmWords.length;
                bnd.vs_consts_data = (const uint8_t *)_pipeline->_vsImmWords.bytes;
            }
        }
        if (_pipeline->_fsImmWords.length > 0) {
            bnd.fs_consts_dst_off_vec4s = _pipeline->_fsImmConstOffsetVec4;
            if (!nm_v2_disable_ss6_indirect_consts() &&
                _pipeline->_fsImmWordsVec4s > 0 &&
                _pipeline->_fsRes.token_id != 0) {
                bnd.flags |= NM_V2_DRAW_BUNDLE_FS_CONSTS_INDIRECT;
                bnd.fs_consts_bo_id = _pipeline->_fsRes.token_id;
                bnd.fs_consts_bo_gen = _pipeline->_fsRes.token_generation;
                bnd.fs_consts_bo_kind = _pipeline->_fsRes.token_kind;
                bnd.fs_consts_bo_flags = _pipeline->_fsRes.token_flags;
                bnd.fs_consts_bo_offset = _pipeline->_fsImmWordsOffset;
                bnd.fs_consts_num_vec4s = _pipeline->_fsImmWordsVec4s;
            } else {
                bnd.flags |= NM_V2_DRAW_BUNDLE_FS_CONSTS;
                bnd.fs_consts_byte_len = (uint32_t)_pipeline->_fsImmWords.length;
                bnd.fs_consts_data = (const uint8_t *)_pipeline->_fsImmWords.bytes;
            }
        }
    }

    BOOL preparedVertexBuffers = NO;
    if (_vertexBuffersDirty && _pipeline->_vertexAttrCount > 0 && _pipeline->_vertexBindingCount > 0) {
        for (uint32_t i = 0; i < _pipeline->_vertexBindingCount; ++i) {
            const uint32_t slot = _pipeline->_vertexBindingSlotMap[i];
            __unsafe_unretained NMV2Buffer *buf = (slot < kNMV2MaxComputeBufferSlots) ? _slots->vertexBuffers[slot] : nil;
            __unsafe_unretained NMV2TransientBO *tbuf =
                (!buf && slot < kNMV2MaxComputeBufferSlots) ? _slots->vertexTransientBuffers[slot] : nil;
            const NmV2ResourceInfo *res = buf ? &buf->_res : (tbuf ? &tbuf->_res : nullptr);
            if (!res || res->token_id == 0) {
                static const uint8_t kZeroVb[64] = {0};
                NMV2TransientBO *zeroBo = nm_v2_alloc_pooled_staging_bo(
                    _cmdBuf->_device, kZeroVb, sizeof(kZeroVb), 64u, YES);
                if (!zeroBo || zeroBo->_res.token_id == 0) {
                    [self _recordError:NM_V2_ERR_INVALID_ARG
                               message:@"required vertex buffer slot is unbound before draw"];
                    return NO;
                }
                [_cmdBuf->_retainedObjects addObject:zeroBo];
                vbBindings[i].token_id = zeroBo->_res.token_id;
                vbBindings[i].token_generation = zeroBo->_res.token_generation;
                vbBindings[i].token_kind = zeroBo->_res.token_kind;
                vbBindings[i].token_flags = zeroBo->_res.token_flags;
                vbBindings[i].offset = 0u;
                vbBindings[i].stride = 0u;
                vbBindings[i].per_instance = _pipeline->_vertexBindingPerInstance[i];
                vbSizes[i] = 64u;
                continue;
            }
            if (buf && buf->_physRange.byteExtent != 0ULL) {
                _scratchPhysAcc.clear();
                nm_v2_append_buffer_subrange_access(_scratchPhysAcc, buf, _slots->vertexOffsets[slot], _slots->vertexSizes[slot], NO);
                if (![_cmdBuf _recordCommandAccesses:_scratchPhysAcc allowSplit:NO outDidSplit:nullptr]) {
                    return NO;
                }
            }
            vbBindings[i].token_id = res->token_id;
            vbBindings[i].token_generation = res->token_generation;
            vbBindings[i].token_kind = res->token_kind;
            vbBindings[i].token_flags = res->token_flags;
            uint64_t shiftedOff = 0ULL;
            uint64_t shiftedSz = 0ULL;
            nm_v2_apply_vfd_binding_shift((buf || tbuf) ? _slots->vertexOffsets[slot] : 0ULL,
                                          _slots->vertexSizes[slot],
                                          _pipeline->_vertexBindingBaseOffsets[i],
                                          &shiftedOff, &shiftedSz);
            vbBindings[i].offset = shiftedOff;
            vbBindings[i].stride = ((_pipeline->_vertexBindingDynamicStrideMask >> i) & 1u) != 0u
                                     ? _slots->vertexAttributeStrides[slot]
                                     : _pipeline->_vertexBindingStrides[i];
            vbBindings[i].per_instance = _pipeline->_vertexBindingPerInstance[i];
            vbSizes[i] = shiftedSz;
        }
        bnd.flags |= NM_V2_DRAW_BUNDLE_VERTEX_BUFFERS;
        bnd.vertex_bindings = vbBindings;
        bnd.vertex_binding_sizes = vbSizes;
        bnd.vertex_attrs = _pipeline->_vertexAttrs;
        bnd.vertex_binding_count = _pipeline->_vertexBindingCount;
        bnd.vertex_attr_count = _pipeline->_vertexAttrCount;
        preparedVertexBuffers = YES;
    }

    // On Gen8, the first draw of a pass needs no framebuffer-fetch drain because nothing
    // in this pass has written the attachments yet (load/clear is synced by pass-begin).
    if (_pipeline->_fsFbFetchMask != 0u &&
        (!(nm_v2_config()->gen8_fb_skip_first && cachedDevSt && nm_chip_is_gen8(cachedDevSt->_devInfo.chip_id) != 0) ||
         _hasDrawnInPass)) {
        bnd.flags |= NM_V2_DRAW_BUNDLE_FB_FETCH_BARRIER;
    }

    if (drawTail && (drawTail->flags & (NM_V2_DRAW_BUNDLE_DRAW_DIRECT | NM_V2_DRAW_BUNDLE_DRAW_INDEXED))) {
        const uint32_t dflags = drawTail->flags & (NM_V2_DRAW_BUNDLE_DRAW_DIRECT | NM_V2_DRAW_BUNDLE_DRAW_INDEXED);
        bnd.flags |= dflags;
        bnd.draw_prim_type = drawTail->draw_prim_type;
        bnd.draw_count = drawTail->draw_count;
        bnd.draw_instance_count = drawTail->draw_instance_count;
        bnd.draw_base_instance = drawTail->draw_base_instance;
        if (dflags & NM_V2_DRAW_BUNDLE_DRAW_DIRECT) {
            bnd.draw_vertex_start = drawTail->draw_vertex_start;
        } else {
            bnd.draw_vertex_offset = drawTail->draw_vertex_offset;
            bnd.draw_index_type = drawTail->draw_index_type;
            bnd.draw_idx_id = drawTail->draw_idx_id;
            bnd.draw_idx_gen = drawTail->draw_idx_gen;
            bnd.draw_idx_kind = drawTail->draw_idx_kind;
            bnd.draw_idx_flags = drawTail->draw_idx_flags;
            bnd.draw_idx_offset = drawTail->draw_idx_offset;
            bnd.draw_prim_restart_flags = drawTail->draw_prim_restart_flags;
            bnd.draw_prim_restart_index = drawTail->draw_prim_restart_index;
        }
    }

    if (bnd.flags != 0u) {
        const int32_t rc = nm_v2_batch_commit_draw_bundle(_cmdBuf->_batch, &bnd);
        if (rc != NM_V2_OK) {
            [self _recordError:rc message:@"nm_v2_batch_commit_draw_bundle failed"];
            return NO;
        }
        _cmdBuf->_hasGpuCommands = YES;
        if (pendingFastPipeKeyToCache != 0ULL && _encPipeFastKeyCount < 8u) {
            _encPipeFastKeys[_encPipeFastKeyCount++] = pendingFastPipeKeyToCache;
        }
    }
    if (pipelineJustChanged) _pipelineStateDirty = NO;
    if (_viewportScissorDirty) _viewportScissorDirty = NO;
    if (_blendColorDirty) _blendColorDirty = NO;
    if (needDepthBias) _depthBiasDirty = NO;
    if (_depthStencilDirty) _depthStencilDirty = NO;
    if (preparedVsBindless) {
        _vsBindlessDirty = NO;
        _vsDirtyBufMask &= ~vsReflBufMask;
        _hasEmittedVsBindless = YES;
        _lastVsBindlessPso = _pipeline;
    }
    if (preparedFsBindless) {
        _fsBindlessDirty = NO;
        _fsDirtyBufMask &= ~fsReflBufMask;
        _hasEmittedFsBindless = YES;
        _lastFsBindlessPso = _pipeline;
    }
    if (preparedVertexBuffers) _vertexBuffersDirty = NO;
    if (nm_v2_cfg()->log_all_submits) {
        nm_v2_diag_logf("DRAW-STATE vsVa=0x%llx fsVa=0x%llx vsUbo=0x%x fsUbo=0x%x vsRw=0x%x fsRw=0x%x tier2=%d descSet1=%d",
                        (unsigned long long)_pipeline->_vsRes.gpu_va,
                        (unsigned long long)_pipeline->_fsRes.gpu_va,
                        _pipeline->_vsUboSlotMask,
                        _pipeline->_fsUboSlotMask,
                        _pipeline->_vsRwBufSlotMask,
                        _pipeline->_fsRwBufSlotMask,
                        _tier2HeapsBound ? 1 : 0,
                        _pipeline->_fsUsesDescSet1 ? 1 : 0);
    }
    // Draw-time TRC: one line per committed draw with the effective scissor rect, target ios id
    // and the fragment texture slot state (ios ids, dims, fmt, shadow flag; ios=0 = plain/shadow
    // texture without IOSurface). Needed to map each draw to the tile it actually samples, since
    // scissor + setFragmentTexture logs alone are ambiguous (repeat binds are silent).
    if (drawTail && nm_v2_diag_trace_enabled()) {
        MTLScissorRect scRect = (_scissorCount > 0u && _scissorCount <= kNMV2MaxViewports)
                                    ? _slots->scissors[0]
                                    : MTLScissorRect{0u, 0u, (NSUInteger)_renderWidth, (NSUInteger)_renderHeight};
        uint32_t tgtIos = 0u;
        __unsafe_unretained NMV2Texture *ct0 = _colorAttachments[0];
        if (ct0 && ct0->_iosurface) tgtIos = IOSurfaceGetID(ct0->_iosurface);
        char tbuf[768];
        int off = snprintf(tbuf, sizeof(tbuf), "TRC draw cmd=%p enc=%p tgt=%u sc=%u,%u %ux%u",
                           (__bridge void *)_cmdBuf, (__bridge void *)self, tgtIos,
                           (unsigned)scRect.x, (unsigned)scRect.y,
                           (unsigned)scRect.width, (unsigned)scRect.height);
        uint32_t nfs = 0u;
        for (uint32_t pass = 0u; pass < 2u && off < (int)sizeof(tbuf) - 96; ++pass) {
            uint64_t m64 = (pass == 0u) ? _fsTexMaskLo : _fsTexMaskHi;
            while (m64 != 0ULL && nfs < 8u && off < (int)sizeof(tbuf) - 96) {
                const uint32_t i = (pass == 0u) ? (uint32_t)__builtin_ctzll(m64)
                                                : 64u + (uint32_t)__builtin_ctzll(m64);
                m64 &= (m64 - 1ULL);
                if (i >= kNMV2MaxTextureSlots) continue;
                NMV2Texture *ft = _slots->fragmentTextures[i];
                if (!ft) continue;
                const uint32_t fios = ft->_iosurface ? IOSurfaceGetID(ft->_iosurface) : 0u;
                const uint32_t fw = ft->_cachedWidth ? ft->_cachedWidth
                                                     : (ft->_desc ? (uint32_t)ft->_desc.width : 0u);
                const uint32_t fh = ft->_cachedHeight ? ft->_cachedHeight
                                                      : (ft->_desc ? (uint32_t)ft->_desc.height : 0u);
                off += snprintf(tbuf + off, sizeof(tbuf) - (size_t)off,
                                " [%u ios=%u %ux%u f=%u sh=%d]", i, fios, fw, fh,
                                (unsigned)ft->_nmPixelFormat,
                                (ft->_iosurfaceShadowRoot || ft->_plane1ShadowRoot) ? 1 : 0);
                nfs++;
            }
        }
        nm_v2_tracef("%s nfs=%u", tbuf, nfs);
    }
    return YES;
}

- (BOOL)_flushDrawState {
    return [self _flushDrawStateAndCommitDraw:nullptr];
}

// M5-1 (P0-4): Shared 64-draw batch gate for both direct and indexed draws.
// Guardrail #3: WindowServer on A830 forces all 31 buffer slots and disables zero-bindless skip.
static inline BOOL nm_v2_render_try_stage_batch_draw(
    __unsafe_unretained NMV2RenderCommandEncoder *enc,
    BOOL isDirect,
    BOOL *outFatal) {
    *outFatal = NO;
    const bool sLogDrawsFast = nm_v2_cfg()->log_all_submits;
    __unsafe_unretained NMV2RenderPipelineState *pso = enc->_pipeline;
    if (nm_v2_disable_multi_draw() || !enc->_hasDrawnInPass || enc->_ended ||
        !enc->_slots || !enc->_cmdBuf || !enc->_cmdBuf->_batch || !pso ||
        pso->_vsRes.token_id == 0 || pso->_fsRes.token_id == 0 ||
        enc->_pipelineStateDirty || enc->_viewportScissorDirty || enc->_blendColorDirty ||
        enc->_depthBiasDirty || enc->_depthStencilDirty ||
        ((enc->_vsBindlessDirty || !enc->_hasEmittedVsBindless) && !pso->_vsZeroBindlessFast) ||
        ((enc->_fsBindlessDirty || !enc->_hasEmittedFsBindless) && !pso->_fsZeroBindlessFast) ||
        pso->_fsFbFetchMask != 0u ||
        (enc->_vertexBuffersDirty && pso->_vertexAttrCount != 0u && pso->_vertexBindingCount != 0u) ||
        sLogDrawsFast) {
        return NO;
    }
    const BOOL useAllBufferSlots = nm_v2_a830_compositor_uses_all_buffer_slots();
    const uint32_t vsReflMask = useAllBufferSlots
        ? 0xFFFFFFFFu : (pso->_fsUsesDescSet1 ? pso->_vsUsedBufSlotMask : pso->_usedBufSlotMask);
    const uint32_t fsReflMask = useAllBufferSlots
        ? 0xFFFFFFFFu : (pso->_fsUsesDescSet1 ? pso->_fsUsedBufSlotMask : pso->_usedBufSlotMask);
    if (((enc->_vsDirtyBufMask & vsReflMask) != 0u) || ((enc->_fsDirtyBufMask & fsReflMask) != 0u)) {
        return NO;
    }
    if (enc->_pendingDrawCount &&
        (enc->_pendingDrawIsDirect != isDirect || enc->_pendingDrawUniform.buf_id != 0ULL)) {
        if (![enc _flushPendingDraws]) {
            *outFatal = YES;
            return NO;
        }
    }
    if (!enc->_pendingDrawCount) {
        enc->_pendingDrawIsDirect = isDirect;
    }
    return YES;
}

static inline void nm_v2_render_draw_primitives(
    __unsafe_unretained NMV2RenderCommandEncoder *enc,
    MTLPrimitiveType primitiveType,
    NSUInteger vertexStart,
    NSUInteger vertexCount,
    NSUInteger instanceCount,
    NSUInteger baseInstance) {
    if (vertexCount == 0 || instanceCount == 0) return;
    uint32_t pt = NM_PRIM_TRIANGLE_LIST;
    if (!nm_v2_map_prim_type(primitiveType, &pt)) {
        [enc _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported MTLPrimitiveType"];
        return;
    }
    BOOL fatal = NO;
    if (nm_v2_render_try_stage_batch_draw(enc, YES, &fatal)) {
        NmV2DrawDirectItem &item = enc->_pendingDraws.direct[enc->_pendingDrawCount++];
        item.primitive_type = pt;
        item.vertex_start = (uint32_t)vertexStart;
        item.vertex_count = (uint32_t)vertexCount;
        item.instance_count = (uint32_t)instanceCount;
        item.base_instance = (uint32_t)baseInstance;
        enc->_cmdBuf->_diagDrawCount += 1u;
        enc->_cmdBuf->_hasGpuCommands = YES;
        if (enc->_pendingDrawCount == 64u) {
            (void)[enc _flushPendingDraws];
        }
        return;
    }
    if (fatal) return;

    NmV2DrawBundle drawTail;
    drawTail.flags = NM_V2_DRAW_BUNDLE_DRAW_DIRECT;
    drawTail.draw_prim_type = pt;
    drawTail.draw_vertex_start = (uint32_t)vertexStart;
    drawTail.draw_count = (uint32_t)vertexCount;
    drawTail.draw_instance_count = (uint32_t)instanceCount;
    drawTail.draw_base_instance = (uint32_t)baseInstance;
    if (![enc _flushDrawStateAndCommitDraw:&drawTail]) return;
    enc->_hasDrawnInPass = YES;
    enc->_cmdBuf->_diagDrawCount += 1u;
    enc->_cmdBuf->_hasGpuCommands = YES;
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount
          baseInstance:(NSUInteger)baseInstance {
    nm_v2_render_draw_primitives(self, primitiveType, vertexStart, vertexCount, instanceCount, baseInstance);
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount {
    nm_v2_render_draw_primitives(self, primitiveType, vertexStart, vertexCount, instanceCount, 0u);
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount {
    nm_v2_render_draw_primitives(self, primitiveType, vertexStart, vertexCount, 1u, 0u);
}

static inline void nm_v2_render_draw_indexed(
    __unsafe_unretained NMV2RenderCommandEncoder *enc,
    MTLPrimitiveType primitiveType,
    NSUInteger indexCount,
    MTLIndexType indexType,
    id<MTLBuffer> indexBuffer,
    NSUInteger indexBufferOffset,
    NSUInteger instanceCount,
    NSInteger baseVertex,
    NSUInteger baseInstance) {
    if (indexCount == 0 || instanceCount == 0 || enc->_ended || !enc->_slots) return;
    __unsafe_unretained NMV2Buffer *ib =
        (indexBuffer && (__bridge void *)indexBuffer == (__bridge void *)enc->_lastPendingDrawIb)
            ? enc->_lastPendingDrawIb
            : nm_v2_as_buffer(indexBuffer);
    if (!ib) {
        [enc _recordError:NM_V2_ERR_INVALID_ARG message:@"indexBuffer is not a NativeAdrenoMetalV2 buffer"];
        return;
    }
    const uint32_t it = (indexType == MTLIndexTypeUInt32) ? NM_INDEX_TYPE_UINT32 : NM_INDEX_TYPE_UINT16;
    const uint64_t elemBytes = (it == NM_INDEX_TYPE_UINT32) ? 4ULL : 2ULL;
    // Pass D2 P2: Check alignment and multiplication overflow on direct indexed draw!
    if ((indexBufferOffset & (elemBytes - 1ULL)) != 0ULL ||
        (uint64_t)indexCount > (UINT64_MAX / elemBytes)) {
        [enc _recordError:NM_V2_ERR_INVALID_ARG message:@"indexBuffer offset misaligned or indexCount overflow"];
        return;
    }
    const uint64_t reqBytes = (uint64_t)indexCount * elemBytes;
    if (ib->_res.token_id == 0 || indexBufferOffset > ib->_length ||
        reqBytes > (uint64_t)(ib->_length - indexBufferOffset)) {
        [enc _recordError:NM_V2_ERR_INVALID_ARG message:@"indexBuffer range out of bounds"];
        return;
    }
    uint32_t pt = NM_PRIM_TRIANGLE_LIST;
    if (!nm_v2_map_prim_type(primitiveType, &pt)) {
        [enc _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported MTLPrimitiveType"];
        return;
    }
    if (ib->_physRange.byteExtent != 0ULL) {
        const uint64_t reqStart = (uint64_t)indexBufferOffset;
        const uint64_t reqEnd = reqStart + reqBytes;
        const BOOL covered = (ib == enc->_lastRecordedReadIb &&
                              reqStart >= enc->_lastRecordedReadIbOff &&
                              reqEnd <= enc->_lastRecordedReadIbEnd);
        if (!covered) {
            enc->_scratchPhysAcc.clear();
            nm_v2_append_buffer_subrange_access(enc->_scratchPhysAcc, ib, reqStart, reqBytes, NO);
            if (![enc->_cmdBuf _recordCommandAccesses:enc->_scratchPhysAcc allowSplit:NO outDidSplit:nullptr]) return;
            // Merge `_lastRecordedReadIbOff..End` ONLY when overlapping or contiguous; never widen
            // across an unrecorded gap (e.g. if an earlier write entry prevented read coalescing).
            if (ib == enc->_lastRecordedReadIb &&
                reqStart <= enc->_lastRecordedReadIbEnd &&
                reqEnd >= enc->_lastRecordedReadIbOff) {
                if (reqStart < enc->_lastRecordedReadIbOff) enc->_lastRecordedReadIbOff = reqStart;
                if (reqEnd > enc->_lastRecordedReadIbEnd) enc->_lastRecordedReadIbEnd = reqEnd;
            } else {
                enc->_lastRecordedReadIb = ib;
                enc->_lastRecordedReadIbOff = reqStart;
                enc->_lastRecordedReadIbEnd = reqEnd;
            }
        }
    }
    if (ib != enc->_lastPendingDrawIb) {
        nm_v2_cb_retain_fast(enc->_cmdBuf, ib);
    }
    uint32_t prFlags = 0u;
    if (!enc->_primitiveRestartEnabled) prFlags |= NM_PRIM_RESTART_FLAG_DISABLE;
    if (enc->_hasCustomPrimitiveRestartIndex) prFlags |= NM_PRIM_RESTART_FLAG_CUSTOM_INDEX;

    BOOL fatal = NO;
    if (nm_v2_render_try_stage_batch_draw(enc, NO, &fatal)) {
        NmV2DrawIndexedItem &item = enc->_pendingDraws.indexed[enc->_pendingDrawCount++];
        item.primitive_type = pt;
        item.index_count = (uint32_t)indexCount;
        item.index_type = it;
        item.instance_count = (uint32_t)instanceCount;
        item.base_vertex = (int32_t)baseVertex;
        item.base_instance = (uint32_t)baseInstance;
        item.prim_restart_flags = prFlags;
        item.prim_restart_index = enc->_primitiveRestartIndex;
        item.index_buffer_offset = (uint64_t)indexBufferOffset;
        item.index_token_id = ib->_res.token_id;
        item.index_token_gen = ib->_res.token_generation;
        item.index_token_kind = ib->_res.token_kind;
        item.index_token_flags = ib->_res.token_flags;
        enc->_lastPendingDrawIb = ib;
        enc->_cmdBuf->_diagDrawCount += 1u;
        enc->_cmdBuf->_hasGpuCommands = YES;
        if (enc->_pendingDrawCount == 64u) {
            (void)[enc _flushPendingDraws];
        }
        return;
    }
    if (fatal) return;

    NmV2DrawBundle drawTail;
    drawTail.flags = NM_V2_DRAW_BUNDLE_DRAW_INDEXED;
    drawTail.draw_prim_type = pt;
    drawTail.draw_count = (uint32_t)indexCount;
    drawTail.draw_instance_count = (uint32_t)instanceCount;
    drawTail.draw_base_instance = (uint32_t)baseInstance;
    drawTail.draw_vertex_offset = (int32_t)baseVertex;
    drawTail.draw_index_type = it;
    drawTail.draw_idx_id = ib->_res.token_id;
    drawTail.draw_idx_gen = ib->_res.token_generation;
    drawTail.draw_idx_kind = ib->_res.token_kind;
    drawTail.draw_idx_flags = ib->_res.token_flags;
    drawTail.draw_idx_offset = (uint64_t)indexBufferOffset;
    drawTail.draw_prim_restart_flags = prFlags;
    drawTail.draw_prim_restart_index = enc->_primitiveRestartIndex;
    if (![enc _flushDrawStateAndCommitDraw:&drawTail]) return;
    enc->_hasDrawnInPass = YES;
    enc->_cmdBuf->_diagDrawCount += 1u;
    enc->_cmdBuf->_hasGpuCommands = YES;
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                   indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset
                instanceCount:(NSUInteger)instanceCount
                   baseVertex:(NSInteger)baseVertex
                 baseInstance:(NSUInteger)baseInstance {
    nm_v2_render_draw_indexed(self, primitiveType, indexCount, indexType, indexBuffer,
                              indexBufferOffset, instanceCount, baseVertex, baseInstance);
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                   indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset
                instanceCount:(NSUInteger)instanceCount {
    nm_v2_render_draw_indexed(self, primitiveType, indexCount, indexType, indexBuffer,
                              indexBufferOffset, instanceCount, 0, 0u);
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                   indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset {
    [self drawIndexedPrimitives:primitiveType
                     indexCount:indexCount
                      indexType:indexType
                    indexBuffer:indexBuffer
              indexBufferOffset:indexBufferOffset
                  instanceCount:1
                     baseVertex:0
                   baseInstance:0];
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
        indirectBuffer:(id<MTLBuffer>)indirectBuffer
  indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    if (![self _flushDrawState]) return;
    __unsafe_unretained NMV2Buffer *ind = nm_v2_as_buffer(indirectBuffer);
    if (!ind) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"indirectBuffer is not a NativeAdrenoMetalV2 buffer"];
        return;
    }
    if (ind->_res.token_id == 0 || (indirectBufferOffset & 3u) != 0 ||
        indirectBufferOffset > ind->_length || 16u > ind->_length - indirectBufferOffset) {
        [self _recordError:NM_V2_ERR_INVALID_ARG
                   message:@"drawPrimitives indirectBuffer misaligned or out of bounds (requires 4B-aligned 16B)"];
        return;
    }
    uint32_t pt = NM_PRIM_TRIANGLE_LIST;
    if (!nm_v2_map_prim_type(primitiveType, &pt)) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported MTLPrimitiveType"];
        return;
    }
    if (ind->_physRange.byteExtent != 0ULL) {
        _scratchPhysAcc.clear();
        nm_v2_append_buffer_subrange_access(_scratchPhysAcc, ind, (uint64_t)indirectBufferOffset, 16ULL, NO);
        if (![_cmdBuf _recordCommandAccesses:_scratchPhysAcc allowSplit:NO outDidSplit:nullptr]) return;
    }
    nm_v2_cb_retain_fast(_cmdBuf, ind);
    const int32_t rc = nm_v2_batch_draw_primitives_indirect(
        _cmdBuf->_batch, pt,
        ind->_res.token_id, ind->_res.token_generation, ind->_res.token_kind, ind->_res.token_flags,
        (uint64_t)indirectBufferOffset, 1u, 16u);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_draw_primitives_indirect failed"];
        return;
    }
    _hasDrawnInPass = YES;
    _cmdBuf->_diagDrawCount += 1u;
    _cmdBuf->_hasGpuCommands = YES;
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset
               indirectBuffer:(id<MTLBuffer>)indirectBuffer
         indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    if (![self _flushDrawState]) return;
    __unsafe_unretained NMV2Buffer *ib = nm_v2_as_buffer(indexBuffer);
    __unsafe_unretained NMV2Buffer *ind = nm_v2_as_buffer(indirectBuffer);
    if (!ib || !ind) {
        [self _recordError:NM_V2_ERR_INVALID_ARG
                   message:@"indexBuffer or indirectBuffer is not a NativeAdrenoMetalV2 buffer"];
        return;
    }
    const uint32_t it = (indexType == MTLIndexTypeUInt32) ? NM_INDEX_TYPE_UINT32 : NM_INDEX_TYPE_UINT16;
    const uint64_t idxAlignMask = (it == NM_INDEX_TYPE_UINT32) ? 3ULL : 1ULL;
    if (ib->_res.token_id == 0 || (indexBufferOffset & idxAlignMask) != 0 ||
        indexBufferOffset >= ib->_length) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"indirect draw indexBuffer misaligned or out of bounds"];
        return;
    }
    if (ind->_res.token_id == 0 || (indirectBufferOffset & 3u) != 0 ||
        indirectBufferOffset > ind->_length || 20u > ind->_length - indirectBufferOffset) {
        [self _recordError:NM_V2_ERR_INVALID_ARG
                   message:@"drawIndexedPrimitives indirectBuffer misaligned or out of bounds (requires 4B-aligned 20B)"];
        return;
    }
    uint32_t pt = NM_PRIM_TRIANGLE_LIST;
    if (!nm_v2_map_prim_type(primitiveType, &pt)) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"unsupported MTLPrimitiveType"];
        return;
    }
    if (ib->_physRange.byteExtent != 0ULL || ind->_physRange.byteExtent != 0ULL) {
        _scratchPhysAcc.clear();
        if (ib->_physRange.byteExtent != 0ULL) {
            nm_v2_append_buffer_subrange_access(_scratchPhysAcc, ib, (uint64_t)indexBufferOffset, (uint64_t)(ib->_length - indexBufferOffset), NO);
        }
        if (ind->_physRange.byteExtent != 0ULL) {
            nm_v2_append_buffer_subrange_access(_scratchPhysAcc, ind, (uint64_t)indirectBufferOffset, 20ULL, NO);
        }
        if (![_cmdBuf _recordCommandAccesses:_scratchPhysAcc allowSplit:NO outDidSplit:nullptr]) return;
    }
    nm_v2_cb_retain_fast(_cmdBuf, ib);
    nm_v2_cb_retain_fast(_cmdBuf, ind);
    uint32_t prFlags = 0u;
    if (!_primitiveRestartEnabled) prFlags |= NM_PRIM_RESTART_FLAG_DISABLE;
    if (_hasCustomPrimitiveRestartIndex) prFlags |= NM_PRIM_RESTART_FLAG_CUSTOM_INDEX;
    const int32_t rc = nm_v2_batch_draw_indexed_primitives_indirect_ex(
        _cmdBuf->_batch, pt,
        ib->_res.token_id, ib->_res.token_generation, ib->_res.token_kind, ib->_res.token_flags,
        (uint64_t)indexBufferOffset, it,
        ind->_res.token_id, ind->_res.token_generation, ind->_res.token_kind, ind->_res.token_flags,
        (uint64_t)indirectBufferOffset, 1u, 20u,
        prFlags, _primitiveRestartIndex);
    if (rc != NM_V2_OK) {
        [self _recordError:rc message:@"nm_v2_batch_draw_indexed_primitives_indirect failed"];
        return;
    }
    _hasDrawnInPass = YES;
    _cmdBuf->_diagDrawCount += 1u;
    _cmdBuf->_hasGpuCommands = YES;
}

- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    (void)stages;
    if (_ended || !_cmdBuf || !_cmdBuf->_batch || !resource) return;
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return;
    const BOOL reqWrite = ((usage & MTLResourceUsageWrite) != 0);
    const BOOL isWriteBool = reqWrite && !nm_v2_resource_is_gpu_ro(resource);
    const uint32_t isWrite = isWriteBool ? 1u : 0u;
    const uintptr_t rPtr = (uintptr_t)(__bridge const void *)resource;
    const uint32_t reqBit = isWriteBool ? 3u : 1u; // Write subsumes read
    const size_t memoIdx = ((rPtr >> 4) ^ (rPtr >> 12)) & 31u;
    if (NMV2Buffer *b = nm_v2_as_buffer(resource)) {
        if (b->_res.token_id != 0) {
            const BOOL memoSafe = (b->_physRange.byteExtent == 0ULL);
            if (memoSafe && __builtin_expect(
                    _useMemo[memoIdx].ptr == rPtr &&
                    _useMemo[memoIdx].tokenId == b->_res.token_id &&
                    _useMemo[memoIdx].tokenGen == b->_res.token_generation &&
                    _useMemo[memoIdx].plane1TokenId == 0ULL &&
                    (_useMemo[memoIdx].usageBits & reqBit) == reqBit, 1)) {
                return;
            }
            if (!memoSafe) {
                std::vector<NMV2CmdPhysAccess> acc;
                nm_v2_append_buffer_subrange_access(acc, b, 0ULL, (uint64_t)b->_length, isWriteBool);
                if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) return;
            }
            const int32_t rc = nm_v2_batch_use_resource(
                _cmdBuf->_batch, b->_res.token_id, b->_res.token_generation,
                b->_res.token_kind, b->_res.token_flags, isWrite);
            if (rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"render useResource buffer failed");
                }
                return;
            }
            if (isWriteBool) {
                _cmdBuf->_curBatchHasGpuBufferWrite = YES;
            }
            nm_v2_cb_retain_fast(_cmdBuf, b);
            if (memoSafe) {
                const BOOL sameKey = (_useMemo[memoIdx].ptr == rPtr &&
                                      _useMemo[memoIdx].tokenId == b->_res.token_id &&
                                      _useMemo[memoIdx].tokenGen == b->_res.token_generation &&
                                      _useMemo[memoIdx].plane1TokenId == 0ULL);
                _useMemo[memoIdx].ptr = rPtr;
                _useMemo[memoIdx].tokenId = b->_res.token_id;
                _useMemo[memoIdx].tokenGen = b->_res.token_generation;
                _useMemo[memoIdx].plane1TokenId = 0ULL;
                _useMemo[memoIdx].plane1TokenGen = 0u;
                _useMemo[memoIdx].usageBits = (sameKey ? _useMemo[memoIdx].usageBits : 0u) | reqBit;
            }
        }
    } else if (NMV2Texture *t = nm_v2_as_texture(resource)) {
        nm_v2_maybe_refresh_ycbcr_texture(t, _cmdBuf);
        if (t->_res.token_id != 0) {
            const BOOL memoSafe = !(__builtin_expect(t->_hasIosurfaceBacking, 0) ||
                                    t->_isBufferShadow || t->_parentBuffer || t->_parentTexture);
            if (memoSafe && __builtin_expect(
                    _useMemo[memoIdx].ptr == rPtr &&
                    _useMemo[memoIdx].tokenId == t->_res.token_id &&
                    _useMemo[memoIdx].tokenGen == t->_res.token_generation &&
                    _useMemo[memoIdx].plane1TokenId == t->_plane1Res.token_id &&
                    _useMemo[memoIdx].plane1TokenGen == t->_plane1Res.token_generation &&
                    (_useMemo[memoIdx].usageBits & reqBit) == reqBit, 1)) {
                return;
            }
            if (!memoSafe) {
                std::vector<NMV2CmdPhysAccess> acc;
                nm_v2_append_texture_accesses(acc, t, isWriteBool);
                if (![_cmdBuf _recordCommandAccesses:acc allowSplit:NO outDidSplit:nullptr]) return;
            }
            const int32_t rc = nm_v2_batch_use_resource(
                _cmdBuf->_batch, t->_res.token_id, t->_res.token_generation,
                t->_res.token_kind, t->_res.token_flags, isWrite);
            if (rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"render useResource texture failed");
                }
                return;
            }
            if (t->_plane1Res.token_id != 0) {
                const int32_t p1rc = nm_v2_batch_use_resource(
                    _cmdBuf->_batch, t->_plane1Res.token_id, t->_plane1Res.token_generation,
                    t->_plane1Res.token_kind, t->_plane1Res.token_flags, isWrite);
                if (p1rc != NM_V2_OK) {
                    NMV2_LOCK(_cmdBuf) {
                        if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(p1rc, @"render useResource YCbCr plane1 failed");
                    }
                    return;
                }
            }
            nm_v2_cb_retain_fast(_cmdBuf, t);
            if (memoSafe) {
                const BOOL sameKey = (_useMemo[memoIdx].ptr == rPtr &&
                                      _useMemo[memoIdx].tokenId == t->_res.token_id &&
                                      _useMemo[memoIdx].tokenGen == t->_res.token_generation &&
                                      _useMemo[memoIdx].plane1TokenId == t->_plane1Res.token_id &&
                                      _useMemo[memoIdx].plane1TokenGen == t->_plane1Res.token_generation);
                _useMemo[memoIdx].ptr = rPtr;
                _useMemo[memoIdx].tokenId = t->_res.token_id;
                _useMemo[memoIdx].tokenGen = t->_res.token_generation;
                _useMemo[memoIdx].plane1TokenId = t->_plane1Res.token_id;
                _useMemo[memoIdx].plane1TokenGen = t->_plane1Res.token_generation;
                _useMemo[memoIdx].usageBits = (sameKey ? _useMemo[memoIdx].usageBits : 0u) | reqBit;
            }
        }
    }
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
    [self useResource:resource usage:usage stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useResources:(const id<MTLResource> __nonnull [__nonnull])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage
              stages:(MTLRenderStages)stages {
    for (NSUInteger i = 0; i < count; ++i) {
        [self useResource:(resources ? resources[i] : nil) usage:usage stages:stages];
    }
}
- (void)useResources:(const id<MTLResource> __nonnull [__nonnull])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage {
    [self useResources:resources count:count usage:usage
                stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages {
    (void)stages;
    if (_ended || !_cmdBuf || !_cmdBuf->_batch || ![heap isKindOfClass:[NMV2Heap class]]) return;
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return;
    NMV2Heap *h = (NMV2Heap *)heap;
    if (h->_res.token_id != 0) {
        // Metal spec: useHeap: makes heap resources resident for read-only shader access;
        // writable resources must be declared explicitly via useResource:usage:MTLResourceUsageWrite.
        const int32_t rc = nm_v2_batch_use_resource(
            _cmdBuf->_batch, h->_res.token_id, h->_res.token_generation,
            h->_res.token_kind, h->_res.token_flags, 0u);
        if (rc != NM_V2_OK) {
            [self _recordError:rc message:@"render useHeap failed"];
            return;
        }
        [_cmdBuf->_retainedObjects addObject:h];
    }
}
- (void)useHeap:(id<MTLHeap>)heap {
    [self useHeap:heap stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useHeaps:(const id<MTLHeap> __nonnull [__nonnull])heaps
           count:(NSUInteger)count
          stages:(MTLRenderStages)stages {
    for (NSUInteger i = 0; i < count; ++i) {
        [self useHeap:(heaps ? heaps[i] : nil) stages:stages];
    }
}
- (void)useHeaps:(const id<MTLHeap> __nonnull [__nonnull])heaps count:(NSUInteger)count {
    [self useHeaps:heaps count:count stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {
    (void)stages;
    if (_ended || ![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 1u);
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {
    (void)stages;
    if (_ended || ![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    if (_pendingDrawCount > 0u && ![self _flushPendingDraws]) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 0u);
    _cmdBuf->_hasGpuCommands = YES;
}

// Metal 3 dynamic vertex stride: for a pipeline whose layout stride is MTLBufferLayoutStrideDynamic the stride
// passed here is the one the vertex fetch must use (MTLAttributeStrideStatic leaves the slot's stride unset).
- (void)_setVertexAttributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    if (_ended || !_slots || index >= kNMV2MaxComputeBufferSlots) return;
    uint32_t value = 0u;
    if (stride != kNMV2BufferLayoutStrideDynamic) {
        if (stride > kNMV2MaxVertexStride) {
            [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"attributeStride exceeds the 4095-byte vertex fetch stride"];
            return;
        }
        value = (uint32_t)stride;
    }
    if (_slots->vertexAttributeStrides[index] != value) {
        _slots->vertexAttributeStrides[index] = value;
        const uint32_t bit = 1u << (uint32_t)index;
        if (value != 0u) _vsStrideMask |= bit;
        else _vsStrideMask &= ~bit;
        _vertexBuffersDirty = YES;
    }
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer
                 offset:(NSUInteger)offset
        attributeStride:(NSUInteger)stride
                atIndex:(NSUInteger)index {
    [self setVertexBuffer:buffer offset:offset atIndex:index];
    [self _setVertexAttributeStride:stride atIndex:index];
}
- (void)setVertexBufferOffset:(NSUInteger)offset
              attributeStride:(NSUInteger)stride
                      atIndex:(NSUInteger)index {
    [self setVertexBufferOffset:offset atIndex:index];
    [self _setVertexAttributeStride:stride atIndex:index];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                 offsets:(const NSUInteger [__nonnull])offsets
        attributeStrides:(const NSUInteger [__nonnull])strides
               withRange:(NSRange)range {
    [self setVertexBuffers:buffers offsets:offsets withRange:range];
    for (NSUInteger i = 0; strides && i < range.length; ++i) {
        [self _setVertexAttributeStride:strides[i] atIndex:range.location + i];
    }
}
- (void)setVertexBytes:(const void *)bytes
                length:(NSUInteger)length
       attributeStride:(NSUInteger)stride
               atIndex:(NSUInteger)index {
    [self setVertexBytes:bytes length:length atIndex:index];
    [self _setVertexAttributeStride:stride atIndex:index];
}
- (void)endEncoding {
    if (_ended) return;
    _ended = YES;
    if (nm_v2_diag_trace_enabled() && _slots && _cmdBuf) {
        char tbuf[640];
        int off = 0;
        tbuf[0] = '\0';
        uint32_t n = 0u;
        uint64_t m64 = _fsTexMaskLo;
        while (m64 != 0ULL && n < 12u && off < (int)sizeof(tbuf) - 72) {
            const uint32_t i = (uint32_t)__builtin_ctzll(m64);
            m64 &= (m64 - 1ULL);
            NMV2Texture *ft = _slots->fragmentTextures[i];
            if (!ft) continue;
            const uint32_t fios = ft->_iosurface ? IOSurfaceGetID(ft->_iosurface) : 0u;
            const uint32_t fw = ft->_cachedWidth ? ft->_cachedWidth : (ft->_desc ? (uint32_t)ft->_desc.width : 0u);
            const uint32_t fh = ft->_cachedHeight ? ft->_cachedHeight : (ft->_desc ? (uint32_t)ft->_desc.height : 0u);
            off += snprintf(tbuf + off, sizeof(tbuf) - (size_t)off,
                            " [%u ios=%u %ux%u f=%u l=%u sh=%d]",
                            i, fios, fw, fh, (unsigned)ft->_nmPixelFormat, (unsigned)ft->_layout,
                            (ft->_iosurfaceShadowRoot || ft->_plane1ShadowRoot) ? 1 : 0);
            n++;
        }
        m64 = _fsTexMaskHi;
        while (m64 != 0ULL && n < 12u && off < (int)sizeof(tbuf) - 72) {
            const uint32_t i = 64u + (uint32_t)__builtin_ctzll(m64);
            m64 &= (m64 - 1ULL);
            NMV2Texture *ft = _slots->fragmentTextures[i];
            if (!ft) continue;
            const uint32_t fios = ft->_iosurface ? IOSurfaceGetID(ft->_iosurface) : 0u;
            const uint32_t fw = ft->_cachedWidth ? ft->_cachedWidth : (ft->_desc ? (uint32_t)ft->_desc.width : 0u);
            const uint32_t fh = ft->_cachedHeight ? ft->_cachedHeight : (ft->_desc ? (uint32_t)ft->_desc.height : 0u);
            off += snprintf(tbuf + off, sizeof(tbuf) - (size_t)off,
                            " [%u ios=%u %ux%u f=%u l=%u sh=%d]",
                            i, fios, fw, fh, (unsigned)ft->_nmPixelFormat, (unsigned)ft->_layout,
                            (ft->_iosurfaceShadowRoot || ft->_plane1ShadowRoot) ? 1 : 0);
            n++;
        }
        nm_v2_tracef("TRC pass-end cmd=%p enc=%p drew=%d nfs=%u%s", (__bridge void *)_cmdBuf,
                     (__bridge void *)self, _hasDrawnInPass ? 1 : 0, n, tbuf);
    }
    if (_slots) {
        if (_ownsSlots) {
            delete _slots;
        } else {
            // O(popcount) dirty-slot reset so the CB-owned slot table returns 100% zeroed
            // without a 5.2 KiB bzero between render passes.
            NMV2RenderSlotTable *stbl = _slots;
            uint32_t m = _vsBufMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->vertexBuffers[i] = nil;
                stbl->vertexTransientBuffers[i] = nil;
                stbl->vertexOffsets[i] = 0ULL;
                stbl->vertexSizes[i] = 0ULL;
                stbl->vertexInlineShadowLen[i] = 0u;
            }
            m = _vsStrideMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->vertexAttributeStrides[i] = 0u;
            }
            m = _vsVftMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->vertexVFTs[i] = nil;
            }
            uint64_t m64 = _vsTexMaskLo;
            while (m64 != 0ULL) {
                const uint32_t i = (uint32_t)__builtin_ctzll(m64);
                m64 &= (m64 - 1ULL);
                stbl->vertexTextures[i] = nil;
            }
            m64 = _vsTexMaskHi;
            while (m64 != 0ULL) {
                const uint32_t i = 64u + (uint32_t)__builtin_ctzll(m64);
                m64 &= (m64 - 1ULL);
                stbl->vertexTextures[i] = nil;
            }
            m = (uint32_t)_vsSampMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->vertexSamplers[i] = nil;
            }
            m = _fsBufMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->fragmentBuffers[i] = nil;
                stbl->fragmentTransientBuffers[i] = nil;
                stbl->fragmentOffsets[i] = 0ULL;
                stbl->fragmentSizes[i] = 0ULL;
                stbl->fragmentInlineShadowLen[i] = 0u;
            }
            m = _fsVftMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->fragmentVFTs[i] = nil;
            }
            m64 = _fsTexMaskLo;
            while (m64 != 0ULL) {
                const uint32_t i = (uint32_t)__builtin_ctzll(m64);
                m64 &= (m64 - 1ULL);
                stbl->fragmentTextures[i] = nil;
            }
            m64 = _fsTexMaskHi;
            while (m64 != 0ULL) {
                const uint32_t i = 64u + (uint32_t)__builtin_ctzll(m64);
                m64 &= (m64 - 1ULL);
                stbl->fragmentTextures[i] = nil;
            }
            m = (uint32_t)_fsSampMask;
            while (m != 0u) {
                const uint32_t i = (uint32_t)__builtin_ctz(m);
                m &= (m - 1u);
                stbl->fragmentSamplers[i] = nil;
            }
            if (_cmdBuf && _cmdBuf->_renderSlotTable == stbl) {
                _cmdBuf->_renderSlotTableInUse = NO;
            }
        }
        _slots = nullptr;
        _ownsSlots = NO;
    }
    if (_pendingDrawCount > 0u) {
        (void)[self _flushPendingDraws];
    }
    if (_visibilityMode != MTLVisibilityResultModeDisabled) {
        if (_cmdBuf && _cmdBuf->_batch) {
            const int32_t vrc = nm_v2_batch_set_visibility_result(
                _cmdBuf->_batch, NM_VISIBILITY_RESULT_DISABLED, 0ULL);
            if (vrc != NM_V2_OK) {
                [self _recordError:vrc message:@"nm_v2_batch_set_visibility_result(Disabled) failed in endEncoding"];
            }
        }
        _visibilityMode = MTLVisibilityResultModeDisabled;
        _visibilityOffset = 0u;
    }
    _lastRecordedReadIb = nil;
    _lastRecordedReadIbOff = 0ULL;
    _lastRecordedReadIbEnd = 0ULL;
    if (_cmdBuf && _cmdBuf->_batch) {
        const int32_t rc = nm_v2_batch_end_render_pass(_cmdBuf->_batch);
        if (rc != NM_V2_OK) {
            [self _recordError:rc message:@"nm_v2_batch_end_render_pass failed"];
        } else if (_savedPass.rp.sample_count > 1) {
            if (nm_v2_cfg()->log_msaa_pass) {
                const auto &rp = _savedPass.rp;
                auto describe = [](NMV2Texture *t) -> NSString * {
                    if (!t) return @"none";
                    return [NSString stringWithFormat:@"fmt=%u,lay=%u,sm=%u,va=%#llx,sz=%llu,stride=%llu",
                        (unsigned)t->_nmPixelFormat, (unsigned)t->_layout, (unsigned)t->_desc.storageMode,
                        (unsigned long long)t->_res.gpu_va, (unsigned long long)t->_res.size_bytes,
                        (unsigned long long)t->_bytesPerRow];
                };
                auto scratch = [](NMV2TransientBO *bo) -> unsigned long long {
                    return bo ? bo->_res.gpu_va : 0;
                };
                if (!_cmdBuf->_msaaPassLog) _cmdBuf->_msaaPassLog = [NSMutableArray array];
                [_cmdBuf->_msaaPassLog addObject:[NSString stringWithFormat:
                    @"MSAA_PASS cmd=%p sample_count=%u render_mode=%u %ux%u color[0]=(%@,load=%u,store=%u) "
                    @"resolve[0]=(%@) ds=(%@,dload=%u,dstore=%u,sload=%u,sstore=%u) sep_s=(%@) "
                    @"pvt=(vs=%#llx,fs=%#llx) draws=%u",
                    (__bridge void *)_cmdBuf, rp.sample_count, rp.render_mode, rp.render_width, rp.render_height,
                    describe(_colorAttachments[0]), rp.colors[0].load_action, rp.colors[0].store_action,
                    describe((_savedPass.resolveMask & 1u) ? _resolveAttachments[0] : nil),
                    describe(_depthAttachment ?: _stencilAttachment), rp.depth_stencil.load_action,
                    rp.depth_stencil.store_action,
                    (rp.stencil_flags >> NM_V2_STENCIL_LOAD_SHIFT) & NM_V2_STENCIL_LOAD_MASK,
                    (rp.stencil_flags >> NM_V2_STENCIL_STORE_SHIFT) & NM_V2_STENCIL_STORE_MASK,
                    describe(_savedPass.hasSepStencil ? _stencilAttachment : nil),
                    scratch(_pipeline ? _pipeline->_vsPvtMemBO : nil),
                    scratch(_pipeline ? _pipeline->_fsPvtMemBO : nil), _cmdBuf->_diagDrawCount - _msaaDrawStart]];
            }
        }
    }
    memset(_useMemo, 0, sizeof(_useMemo));
    if (_cmdBuf) {
        _cmdBuf->_inRenderPass = NO;
    }
    const uint32_t pendingCopyCount = _singleSampleResolveCount;
    _singleSampleResolveCount = 0u;
    if (pendingCopyCount > 0u && _cmdBuf && _cmdBuf->_batch) {
        NMV2SingleSampleResolveCopy copies[10]{};
        uint32_t activeCount = 0u;
        for (uint32_t i = 0u; i < pendingCopyCount && i < 10u; ++i) {
            const NMV2SingleSampleResolveCopy &c = _singleSampleResolveCopies[i];
            if (!c.active || !c.src || !c.dst || c.width == 0u || c.height == 0u) continue;
            BOOL dup = NO;
            for (uint32_t j = 0u; j < activeCount; ++j) {
                if (copies[j].src == c.src && copies[j].dst == c.dst) {
                    copies[j].aspectMask |= c.aspectMask;
                    dup = YES;
                    break;
                }
            }
            if (!dup) {
                copies[activeCount++] = c;
            }
        }
        if (activeCount > 0u) {
            id<MTLBlitCommandEncoder> blit = nil;
            for (uint32_t i = 0u; i < activeCount; ++i) {
                const NMV2SingleSampleResolveCopy &c = copies[i];
                const NSUInteger srcSlices = nm_v2_total_slices_for_desc(c.src->_desc);
                const NSUInteger dstSlices = nm_v2_total_slices_for_desc(c.dst->_desc);
                const NSUInteger maxSlices = (srcSlices < dstSlices) ? srcSlices : dstSlices;
                const NSUInteger layerCount =
                    (c.layers < maxSlices) ? (NSUInteger)c.layers : (maxSlices ? maxSlices : 1u);
                const uint32_t srcHwSamples = nm_v2_tex_hw_sample_count(c.src);
                if (srcHwSamples > 1u && (c.slot == 8u || c.slot == 9u)) {
                    if (blit) {
                        [blit endEncoding];
                        blit = nil;
                    }
                    auto emitMsaaDsPlaneResolve = [&](NMV2Texture *srcTex, NMV2Texture *dstTex,
                                                      MTLPixelFormat planeFmt, MTLPixelFormat uintFmt) {
                        NMV2Texture *srcPlane = srcTex;
                        NMV2Texture *dstPlane = dstTex;
                        if (planeFmt != MTLPixelFormatInvalid) {
                            id<MTLTexture> sp = [srcTex newTextureViewWithPixelFormat:planeFmt];
                            id<MTLTexture> dp = [dstTex newTextureViewWithPixelFormat:planeFmt];
                            if (![sp isKindOfClass:[NMV2Texture class]] || ![dp isKindOfClass:[NMV2Texture class]]) {
                                [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"MSAA depth/stencil plane view failed"];
                                return;
                            }
                            srcPlane = (NMV2Texture *)sp;
                            dstPlane = (NMV2Texture *)dp;
                        }
                        id<MTLTexture> su = [srcPlane newTextureViewWithPixelFormat:uintFmt];
                        id<MTLTexture> du = [dstPlane newTextureViewWithPixelFormat:uintFmt];
                        if (![su isKindOfClass:[NMV2Texture class]] || ![du isKindOfClass:[NMV2Texture class]]) {
                            [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"MSAA depth/stencil uint resolve view failed"];
                            return;
                        }
                        [_cmdBuf->_retainedObjects addObject:su];
                        [_cmdBuf->_retainedObjects addObject:du];
                        for (NSUInteger layer = 0; layer < layerCount; ++layer) {
                            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                            rpd.colorAttachments[0].texture = su;
                            rpd.colorAttachments[0].slice = layer;
                            rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
                            rpd.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                            rpd.colorAttachments[0].resolveTexture = du;
                            rpd.colorAttachments[0].resolveSlice = layer;
                            id<MTLRenderCommandEncoder> renc = [_cmdBuf renderCommandEncoderWithDescriptor:rpd];
                            if (!renc) {
                                [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"MSAA depth/stencil resolve pass failed"];
                                return;
                            }
                            [renc endEncoding];
                        }
                    };
                    if (c.src->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
                        if (c.aspectMask & 1u) {
                            emitMsaaDsPlaneResolve(c.src, c.dst, MTLPixelFormatDepth32Float, MTLPixelFormatR32Uint);
                        }
                        if (c.aspectMask & 2u) {
                            emitMsaaDsPlaneResolve(c.src, c.dst, MTLPixelFormatX32_Stencil8, MTLPixelFormatR8Uint);
                        }
                    } else if (c.src->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT) {
                        emitMsaaDsPlaneResolve(c.src, c.dst, MTLPixelFormatInvalid, MTLPixelFormatR32Uint);
                    } else if (c.src->_nmPixelFormat == NM_FMT_DEPTH16_UNORM) {
                        emitMsaaDsPlaneResolve(c.src, c.dst, MTLPixelFormatInvalid, MTLPixelFormatR16Uint);
                    } else if (c.src->_nmPixelFormat == NM_FMT_STENCIL8) {
                        emitMsaaDsPlaneResolve(c.src, c.dst, MTLPixelFormatInvalid, MTLPixelFormatR8Uint);
                    }
                    continue;
                }
                const BOOL singlePlaneD32S8 =
                    (c.src->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
                     c.dst->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
                     c.src->_layout == NM_LAYOUT_TILED_6_3 && c.dst->_layout == NM_LAYOUT_TILED_6_3 &&
                     (c.aspectMask == 1u || c.aspectMask == 2u));
                if (singlePlaneD32S8) {
                    if (blit) {
                        [blit endEncoding];
                        blit = nil;
                    }
                    NmA740Tiled63Layout d32L{}, s8L{};
                    if (nm_a740_compute_tiled63_layout(c.width, c.height, NM_FMT_DEPTH32_FLOAT, 1u, 1u, &d32L) != NM_EMIT_OK ||
                        nm_a740_compute_tiled63_layout(c.width, c.height, NM_FMT_STENCIL8, 1u, 1u, &s8L) != NM_EMIT_OK) {
                        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"single-plane D32S8 resolve layout failed"];
                        continue;
                    }
                    const uint64_t planeInSliceOff = (c.aspectMask == 2u) ? (uint64_t)d32L.layer_size : 0ULL;
                    const uint64_t planeBytes = (c.aspectMask == 2u) ? (uint64_t)s8L.layer_size : (uint64_t)d32L.layer_size;
                    const uint64_t srcSliceStride = c.src->_layerSizeBytes
                        ? (uint64_t)c.src->_layerSizeBytes : ((uint64_t)d32L.layer_size + (uint64_t)s8L.layer_size);
                    const uint64_t dstSliceStride = c.dst->_layerSizeBytes
                        ? (uint64_t)c.dst->_layerSizeBytes : ((uint64_t)d32L.layer_size + (uint64_t)s8L.layer_size);
                    std::vector<NMV2CmdPhysAccess> acc;
                    nm_v2_append_texture_accesses(acc, c.src, NO);
                    nm_v2_append_texture_accesses(acc, c.dst, YES);
                    if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) {
                        continue;
                    }
                    [_cmdBuf->_retainedObjects addObject:c.src];
                    [_cmdBuf->_retainedObjects addObject:c.dst];
                    for (NSUInteger layer = 0; layer < layerCount; ++layer) {
                        const uint64_t sOff = (uint64_t)layer * srcSliceStride + planeInSliceOff;
                        const uint64_t dOff = (uint64_t)layer * dstSliceStride + planeInSliceOff;
                        if (planeBytes == 0ULL ||
                            sOff > c.src->_res.size_bytes || planeBytes > c.src->_res.size_bytes - sOff ||
                            dOff > c.dst->_res.size_bytes || planeBytes > c.dst->_res.size_bytes - dOff) {
                            [self _recordError:NM_V2_ERR_INVALID_ARG message:@"single-plane D32S8 resolve range out of bounds"];
                            break;
                        }
                        const int32_t crc = nm_v2_batch_blit_copy_buffer(
                            _cmdBuf->_batch,
                            c.src->_res.token_id, c.src->_res.token_generation,
                            c.src->_res.token_kind, c.src->_res.token_flags, sOff,
                            c.dst->_res.token_id, c.dst->_res.token_generation,
                            c.dst->_res.token_kind, c.dst->_res.token_flags, dOff,
                            planeBytes);
                        if (crc != NM_V2_OK) {
                            [self _recordError:crc message:@"single-plane D32S8 resolve copy failed"];
                            break;
                        }
                        _cmdBuf->_hasGpuCommands = YES;
                    }
                } else {
                    if (!blit) {
                        blit = [_cmdBuf blitCommandEncoder];
                    }
                    if (blit) {
                        for (NSUInteger layer = 0; layer < layerCount; ++layer) {
                            [blit copyFromTexture:c.src
                                      sourceSlice:layer
                                      sourceLevel:0
                                     sourceOrigin:MTLOriginMake(0, 0, 0)
                                       sourceSize:MTLSizeMake(c.width, c.height, 1)
                                        toTexture:c.dst
                                 destinationSlice:layer
                                 destinationLevel:0
                                destinationOrigin:MTLOriginMake(0, 0, 0)];
                        }
                    }
                }
            }
            if (blit) {
                [blit endEncoding];
            }
        }
    }
}

- (void)_resetSubEncoderState {
    if (_ended) return;
    if (_pendingDrawCount > 0u) {
        (void)[self _flushPendingDraws];
    }
    if (_visibilityMode != MTLVisibilityResultModeDisabled) {
        if (_cmdBuf && _cmdBuf->_batch) {
            const int32_t vrc = nm_v2_batch_set_visibility_result(
                _cmdBuf->_batch, NM_VISIBILITY_RESULT_DISABLED, 0ULL);
            if (vrc != NM_V2_OK) {
                [self _recordError:vrc message:@"nm_v2_batch_set_visibility_result(Disabled) failed in _resetSubEncoderState"];
            }
        }
        _visibilityMode = MTLVisibilityResultModeDisabled;
        _visibilityOffset = 0u;
    }
    _lastPendingDrawIb = nil;
    _lastRecordedReadIb = nil;
    _lastRecordedReadIbOff = 0ULL;
    _lastRecordedReadIbEnd = 0ULL;
    memset(_useMemo, 0, sizeof(_useMemo));
    _pipeline = nil;
    _depthStencil = nil;
    if (_slots) {
        memset(_slots, 0, sizeof(*_slots));
        _slots->viewports[0] = MTLViewport{0.0, 0.0, (double)_renderWidth, (double)_renderHeight, 0.0, 1.0};
        _slots->scissors[0] = MTLScissorRect{0, 0, _renderWidth, _renderHeight};
    }
    _viewportCount = 1u;
    _scissorCount = 1u;
    _cullMode = NM_CULL_NONE;
    _frontFacingCw = 1u;
    _fillMode = 0u;
    _lineWidth = 1.0f;
    _pointSize = 1.0f;
    _sampleMask = 0xFFFFu;
    _sampleCoverage = 1.0f;
    _sampleCoverageInvert = NO;
    _encPipeFastKeyCount = 0u;
    _encPipeFastBatch = nullptr;
    _stencilFrontRef = 0;
    _stencilBackRef = 0;
    _depthBias = 0.0f;
    _depthSlopeScale = 0.0f;
    _depthBiasClamp = 0.0f;
    _depthClipClamp = 0u;
    _viewportTransformEnabled = YES;
    _depthBiasDirty = YES;
    if (_passOpenGLModeEnabled) {
        _viewportScissorDirty = YES;
    }
    _pipelineStateDirty = NO;
    _depthStencilDirty = YES;
    _vertexBuffersDirty = YES;
    _vsBindlessDirty = YES;
    _fsBindlessDirty = YES;
    _vsDirtyBufMask = 0u;
    _fsDirtyBufMask = 0u;
    _lastVsBindlessPso = nil;
    _lastFsBindlessPso = nil;
    _vsBufMask = 0u;
    _fsBufMask = 0u;
    _vsTexMaskLo = 0ULL;
    _vsTexMaskHi = 0ULL;
    _fsTexMaskLo = 0ULL;
    _xrFragmentSlots = 0;
    _requestedPipeline = nil;
    _fsTexMaskHi = 0ULL;
    _vsSampMask = 0u;
    _fsSampMask = 0u;
    _primitiveRestartEnabled = YES;
    _hasCustomPrimitiveRestartIndex = NO;
    _primitiveRestartIndex = 0u;
    [self _flushViewportsAndScissors];
}

- (void)dealloc {
    if (!_ended) {
        [self endEncoding];
    }
    if (_slots && _ownsSlots) {
        delete _slots;
        _slots = nullptr;
    }
}
// Tessellation, tile shaders and depth-bounds testing are not supported (supportsTessellation,
// supportsTileShaders and supportsDepthBoundsTesting are NO). State setters are ignored; draws and
// dispatches that need them fail the command buffer instead of drawing something else.
- (void)setDepthTestMinBound:(float)minBound maxBound:(float)maxBound { (void)minBound; (void)maxBound; }
- (void)setTessellationFactorBuffer:(id<MTLBuffer>)buffer
                             offset:(NSUInteger)offset
                     instanceStride:(NSUInteger)instanceStride {
    if (_ended) return;
    __unsafe_unretained NMV2Buffer *b = nm_v2_as_buffer(buffer);
    _tessFactorBuffer = b;
    _tessFactorOffset = offset;
    _tessFactorInstanceStride = instanceStride;
    if (b) nm_v2_cb_retain_fast(_cmdBuf, b);
}
- (void)setTessellationFactorScale:(float)scale {
    if (_ended) return;
    _tessFactorScale = scale;
}
- (BOOL)_ensureTessellatorPipelines:(NMV2DeviceState *)st
                            quadPso:(id<MTLComputePipelineState> *)outQuad
                             triPso:(id<MTLComputePipelineState> *)outTri
                           dummyBuf:(id<MTLBuffer> *)outDummy {
    if (!st || !_cmdBuf || !_cmdBuf->_device) return NO;
    id<MTLComputePipelineState> qp = nil, tp = nil;
    id<MTLBuffer> db = nil;
    NMV2_LOCK(st) {
        qp = st->_tessQuadPso;
        tp = st->_tessTriPso;
        db = st->_tessDummyCpBuf;
    }
    if (!qp || !tp || !db) {
        NSError *err = nil;
        id<MTLLibrary> lib = [_cmdBuf->_device newLibraryWithSource:kNMV2TessellationMslSource options:nil error:&err];
        if (!lib) {
            [self _recordError:NM_V2_ERR_BACKEND message:[NSString stringWithFormat:@"tessellation MSL compile failed: %@", err.localizedDescription ?: @"unknown"]];
            return NO;
        }
        id<MTLFunction> qf = [lib newFunctionWithName:@"nm_tess_quad_expand"];
        id<MTLFunction> tf = [lib newFunctionWithName:@"nm_tess_tri_expand"];
        qp = qf ? [_cmdBuf->_device newComputePipelineStateWithFunction:qf error:&err] : nil;
        tp = tf ? [_cmdBuf->_device newComputePipelineStateWithFunction:tf error:&err] : nil;
        db = [_cmdBuf->_device newBufferWithLength:64 options:MTLResourceStorageModeShared];
        if (!qp || !tp || !db) {
            [self _recordError:NM_V2_ERR_BACKEND message:[NSString stringWithFormat:@"tessellation PSO build failed: %@", err.localizedDescription ?: @"unknown"]];
            return NO;
        }
        NMV2_LOCK(st) {
            if (!st->_tessQuadPso) st->_tessQuadPso = qp;
            if (!st->_tessTriPso) st->_tessTriPso = tp;
            if (!st->_tessDummyCpBuf) st->_tessDummyCpBuf = db;
            qp = st->_tessQuadPso;
            tp = st->_tessTriPso;
            db = st->_tessDummyCpBuf;
        }
    }
    if (outQuad) *outQuad = qp;
    if (outTri) *outTri = tp;
    if (outDummy) *outDummy = db;
    return YES;
}
- (void)_drawPatchesImpl:(NSUInteger)numberOfPatchControlPoints
              patchStart:(NSUInteger)patchStart
              patchCount:(NSUInteger)patchCount
        patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
  patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
 controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset
           instanceCount:(NSUInteger)instanceCount
            baseInstance:(NSUInteger)baseInstance {
    if (_ended || !_cmdBuf || !_slots || patchCount == 0 || instanceCount == 0) return;
    if (patchIndexBuffer != nil) {
        (void)patchIndexBufferOffset;
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"tessellation patchIndexBuffer is unsupported"];
        return;
    }
    if (!_pipeline || !_pipeline->_isPostTessVertex) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"drawPatches requires a post-tessellation render pipeline"];
        return;
    }
    if (!_tessFactorBuffer) {
        [self _recordError:NM_V2_ERR_INVALID_ARG message:@"drawPatches requires setTessellationFactorBuffer:"];
        return;
    }
    if (!_savedPass.valid) {
        [self _recordError:NM_V2_ERR_BACKEND message:@"drawPatches missing saved render pass descriptor"];
        return;
    }
    NMV2DeviceState *st = _cmdBuf->_deviceState ? _cmdBuf->_deviceState : nm_v2_state(_cmdBuf->_device);
    id<MTLComputePipelineState> quadPso = nil, triPso = nil;
    id<MTLBuffer> dummyCp = nil;
    if (![self _ensureTessellatorPipelines:st quadPso:&quadPso triPso:&triPso dummyBuf:&dummyCp]) {
        return;
    }

    const BOOL isQuad = (_pipeline->_tessPatchType == 2u);
    const uint32_t numCP = (uint32_t)(numberOfPatchControlPoints ? numberOfPatchControlPoints : _pipeline->_tessControlPointCount);
    const uint32_t maxVertsPerPatch = isQuad ? (65u * 65u) : 2300u;
    const uint32_t maxIndicesPerPatch = isQuad ? (64u * 64u * 6u) : (4096u * 3u);
    if (patchCount > 1024u) {
        [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"drawPatches exceeds 1024-patch software limit"];
        return;
    }
    const uint32_t maxVerts = (uint32_t)patchCount * maxVertsPerPatch;
    const uint32_t maxIndices = (uint32_t)patchCount * maxIndicesPerPatch;
    const uint32_t cpEntries = std::max<uint32_t>(1u, (uint32_t)(patchStart + patchCount) * std::max<uint32_t>(1u, numCP));

    id<MTLBuffer> domainVertsBuf = [_cmdBuf->_device newBufferWithLength:(NSUInteger)maxVerts * 16u options:MTLResourceStorageModePrivate];
    id<MTLBuffer> indexBuf = [_cmdBuf->_device newBufferWithLength:(NSUInteger)maxIndices * 4u options:MTLResourceStorageModePrivate];
    id<MTLBuffer> cpTableBuf = [_cmdBuf->_device newBufferWithLength:(NSUInteger)cpEntries * 4u options:MTLResourceStorageModePrivate];
    id<MTLBuffer> countersBuf = [_cmdBuf->_device newBufferWithLength:64u options:MTLResourceStorageModeShared];
    if (!domainVertsBuf || !indexBuf || !cpTableBuf || !countersBuf) {
        [self _recordError:NM_V2_ERR_BACKEND message:@"tessellation scratch buffer allocation failed"];
        return;
    }
    memset(countersBuf.contents, 0, 64u);
    nm_v2_cb_retain_fast(_cmdBuf, domainVertsBuf);
    nm_v2_cb_retain_fast(_cmdBuf, indexBuf);
    nm_v2_cb_retain_fast(_cmdBuf, cpTableBuf);
    nm_v2_cb_retain_fast(_cmdBuf, countersBuf);
    if (controlPointIndexBuffer) nm_v2_cb_retain_fast(_cmdBuf, controlPointIndexBuffer);

    // 1. Pause current render pass so GPU compute tessellator runs cleanly before drawing.
    const int32_t endRc = nm_v2_batch_end_render_pass(_cmdBuf->_batch);
    if (endRc != NM_V2_OK) {
        [self _recordError:endRc message:@"tessellation pause end_render_pass failed"];
        return;
    }
    _cmdBuf->_inRenderPass = NO;

    // 2. Dispatch GPU compute tessellator (reads GPU factors directly, incl. StorageModePrivate).
    uint32_t cpIdxType = 0u;
    if (controlPointIndexBuffer != nil) {
        cpIdxType = (_pipeline->_tessCpIndexType == MTLTessellationControlPointIndexTypeUInt32) ? 2u : 1u;
    }
    NMV2TessParams params{};
    params.patchStart = (uint32_t)patchStart;
    params.patchCount = (uint32_t)patchCount;
    params.numControlPoints = numCP;
    params.partitionMode = (uint32_t)_pipeline->_tessPartitionMode;
    params.windingCCW = (_pipeline->_tessOutputWinding == MTLWindingCounterClockwise) ? 1u : 0u;
    params.cpIndexType = cpIdxType;
    params.factorScaleEnabled = _pipeline->_tessFactorScaleEnabled ? 1u : 0u;
    params.factorScale = _tessFactorScale;
    params.maxVerts = maxVerts;
    params.maxIndices = maxIndices;
    params.instanceCount = (uint32_t)instanceCount;
    params.baseInstance = (uint32_t)baseInstance;

    id<MTLComputeCommandEncoder> ce = [_cmdBuf computeCommandEncoder];
    if (!ce) {
        [self _recordError:NM_V2_ERR_BACKEND message:@"tessellation compute encoder creation failed"];
        return;
    }
    [ce setComputePipelineState:(isQuad ? quadPso : triPso)];
    [ce setBuffer:_tessFactorBuffer offset:_tessFactorOffset atIndex:0];
    [ce setBuffer:domainVertsBuf offset:0 atIndex:1];
    [ce setBuffer:indexBuf offset:0 atIndex:2];
    [ce setBuffer:countersBuf offset:0 atIndex:3];
    [ce setBuffer:cpTableBuf offset:0 atIndex:4];
    [ce setBuffer:(controlPointIndexBuffer ? controlPointIndexBuffer : dummyCp)
           offset:(controlPointIndexBuffer ? controlPointIndexBufferOffset : 0)
          atIndex:5];
    [ce setBuffer:(controlPointIndexBuffer ? controlPointIndexBuffer : dummyCp)
           offset:(controlPointIndexBuffer ? controlPointIndexBufferOffset : 0)
          atIndex:6];
    [ce setBytes:&params length:sizeof(params) atIndex:7];
    [ce dispatchThreads:MTLSizeMake(patchCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce endEncoding];

    // 3. Re-open render pass with LOAD on all active attachments so cleared/prior pixels persist.
    NmV2RenderPassDesc resumeRp = _savedPass.rp;
    for (uint32_t i = 0; i < resumeRp.color_count && i < 8u; ++i) {
        if (resumeRp.colors[i].token_id != 0) {
            resumeRp.colors[i].load_action = NM_LOAD_ACTION_LOAD;
        }
    }
    if (resumeRp.has_depth_stencil && resumeRp.depth_stencil.token_id != 0) {
        resumeRp.depth_stencil.load_action = NM_LOAD_ACTION_LOAD;
    }
    NmV2RenderAttachmentDesc resumeSep = _savedPass.sepStencilAtt;
    if (_savedPass.hasSepStencil && resumeSep.token_id != 0) {
        resumeSep.load_action = NM_LOAD_ACTION_LOAD;
    }
    const int32_t begRc = (_savedPass.hasSepStencil || _savedPass.hasVisDesc)
        ? nm_v2_batch_begin_render_pass_mrt_full(
              _cmdBuf->_batch, &resumeRp,
              _savedPass.resolveMask ? _savedPass.resolveColors : nullptr, _savedPass.resolveMask,
              _savedPass.hasSepStencil ? &resumeSep : nullptr, _savedPass.renderArrayLen,
              _savedPass.hasVisDesc ? &_savedPass.visDesc : nullptr)
        : nm_v2_batch_begin_render_pass_mrt_ex(
              _cmdBuf->_batch, &resumeRp,
              _savedPass.resolveMask ? _savedPass.resolveColors : nullptr, _savedPass.resolveMask,
              _savedPass.renderArrayLen);
    if (begRc != NM_V2_OK) {
        [self _recordError:begRc message:@"tessellation resume begin_render_pass failed"];
        return;
    }
    _cmdBuf->_inRenderPass = YES;
    _pipelineStateDirty = YES;
    _viewportScissorDirty = YES;
    _blendColorDirty = YES;
    _depthBiasDirty = YES;
    _depthStencilDirty = YES;
    _vsBindlessDirty = YES;
    _fsBindlessDirty = YES;
    _hasEmittedVsBindless = NO;
    _hasEmittedFsBindless = NO;
    _tier2HeapsBound = NO;

    // 4. Bind internal slots 29 (CP table) & 30 (domain verts), draw indirect indexed triangles, restore.
    __unsafe_unretained NMV2Buffer *savedBuf29 = _slots->vertexBuffers[kNMV2TessCpTableSlot];
    __unsafe_unretained NMV2TransientBO *savedTbo29 = _slots->vertexTransientBuffers[kNMV2TessCpTableSlot];
    uint64_t savedOff29 = _slots->vertexOffsets[kNMV2TessCpTableSlot];
    uint64_t savedSz29 = _slots->vertexSizes[kNMV2TessCpTableSlot];
    __unsafe_unretained NMV2Buffer *savedBuf30 = _slots->vertexBuffers[kNMV2TessDomainVertSlot];
    __unsafe_unretained NMV2TransientBO *savedTbo30 = _slots->vertexTransientBuffers[kNMV2TessDomainVertSlot];
    uint64_t savedOff30 = _slots->vertexOffsets[kNMV2TessDomainVertSlot];
    uint64_t savedSz30 = _slots->vertexSizes[kNMV2TessDomainVertSlot];
    const uint32_t savedMask = _vsBufMask;

    [self setVertexBuffer:cpTableBuf offset:0 atIndex:kNMV2TessCpTableSlot];
    [self setVertexBuffer:domainVertsBuf offset:0 atIndex:kNMV2TessDomainVertSlot];
    [self drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                      indexType:MTLIndexTypeUInt32
                    indexBuffer:indexBuf
              indexBufferOffset:0
                 indirectBuffer:countersBuf
           indirectBufferOffset:0];

    _slots->vertexBuffers[kNMV2TessCpTableSlot] = savedBuf29;
    _slots->vertexTransientBuffers[kNMV2TessCpTableSlot] = savedTbo29;
    _slots->vertexOffsets[kNMV2TessCpTableSlot] = savedOff29;
    _slots->vertexSizes[kNMV2TessCpTableSlot] = savedSz29;
    _slots->vertexBuffers[kNMV2TessDomainVertSlot] = savedBuf30;
    _slots->vertexTransientBuffers[kNMV2TessDomainVertSlot] = savedTbo30;
    _slots->vertexOffsets[kNMV2TessDomainVertSlot] = savedOff30;
    _slots->vertexSizes[kNMV2TessDomainVertSlot] = savedSz30;
    _vsBufMask = savedMask;
    _vsBindlessDirty = YES;
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints
            patchStart:(NSUInteger)patchStart
            patchCount:(NSUInteger)patchCount
      patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
         instanceCount:(NSUInteger)instanceCount
          baseInstance:(NSUInteger)baseInstance {
    [self _drawPatchesImpl:numberOfPatchControlPoints
                patchStart:patchStart
                patchCount:patchCount
          patchIndexBuffer:patchIndexBuffer
    patchIndexBufferOffset:patchIndexBufferOffset
   controlPointIndexBuffer:nil
controlPointIndexBufferOffset:0
             instanceCount:instanceCount
              baseInstance:baseInstance];
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints
      patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
        indirectBuffer:(id<MTLBuffer>)indirectBuffer
  indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    (void)numberOfPatchControlPoints; (void)patchIndexBuffer; (void)patchIndexBufferOffset;
    (void)indirectBuffer; (void)indirectBufferOffset;
    [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"tessellation (indirect drawPatches) is unsupported"];
}
- (void)drawIndexedPatches:(NSUInteger)numberOfPatchControlPoints
                   patchStart:(NSUInteger)patchStart
                   patchCount:(NSUInteger)patchCount
             patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
       patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
      controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset
                instanceCount:(NSUInteger)instanceCount
                 baseInstance:(NSUInteger)baseInstance {
    [self _drawPatchesImpl:numberOfPatchControlPoints
                patchStart:patchStart
                patchCount:patchCount
          patchIndexBuffer:patchIndexBuffer
    patchIndexBufferOffset:patchIndexBufferOffset
   controlPointIndexBuffer:controlPointIndexBuffer
controlPointIndexBufferOffset:controlPointIndexBufferOffset
             instanceCount:instanceCount
              baseInstance:baseInstance];
}
- (void)drawIndexedPatches:(NSUInteger)numberOfPatchControlPoints
             patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
       patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
      controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset
               indirectBuffer:(id<MTLBuffer>)indirectBuffer
         indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    (void)numberOfPatchControlPoints; (void)patchIndexBuffer; (void)patchIndexBufferOffset;
    (void)controlPointIndexBuffer; (void)controlPointIndexBufferOffset; (void)indirectBuffer;
    (void)indirectBufferOffset;
    [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"tessellation (drawIndexedPatches) is unsupported"];
}
- (void)setTileBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    (void)bytes; (void)length; (void)index;
}
- (void)setTileBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    (void)buffer; (void)offset; (void)index;
}
- (void)setTileBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index { (void)offset; (void)index; }
- (void)setTileBuffers:(const id<MTLBuffer> __nullable[__nonnull])buffers
               offsets:(const NSUInteger[__nonnull])offsets
             withRange:(NSRange)range {
    (void)buffers; (void)offsets; (void)range;
}
- (void)setTileTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index { (void)texture; (void)index; }
- (void)setTileTextures:(const id<MTLTexture> __nullable[__nonnull])textures withRange:(NSRange)range {
    (void)textures; (void)range;
}
- (void)setTileSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index { (void)sampler; (void)index; }
- (void)setTileSamplerStates:(const id<MTLSamplerState> __nullable[__nonnull])samplers withRange:(NSRange)range {
    (void)samplers; (void)range;
}
- (void)setTileSamplerState:(id<MTLSamplerState>)sampler
                lodMinClamp:(float)lodMinClamp
                lodMaxClamp:(float)lodMaxClamp
                    atIndex:(NSUInteger)index {
    (void)sampler; (void)lodMinClamp; (void)lodMaxClamp; (void)index;
}
- (void)setTileSamplerStates:(const id<MTLSamplerState> __nullable[__nonnull])samplers
                lodMinClamps:(const float[__nonnull])lodMinClamps
                lodMaxClamps:(const float[__nonnull])lodMaxClamps
                   withRange:(NSRange)range {
    (void)samplers; (void)lodMinClamps; (void)lodMaxClamps; (void)range;
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    (void)length; (void)offset; (void)index;
}
- (void)dispatchThreadsPerTile:(MTLSize)threadsPerTile {
    (void)threadsPerTile;
    [self _recordError:NM_V2_ERR_UNSUPPORTED message:@"tile shaders (dispatchThreadsPerTile) are unsupported"];
}
- (void)setCommandDataCorruptModeSPI:(NSUInteger)mode { (void)mode; }
- (void)setColorResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level atIndex:(NSUInteger)index {
    (void)slice; (void)depthPlane; (void)level; (void)index;
    if (texture) {
        static dispatch_once_t sOnce;
        dispatch_once(&sOnce, ^{
            os_log(nm_v2_os_log(),
                "nmv2-gl-spi: setColorResolveTexture:slice:depthPlane:level:atIndex: called with non-nil texture");
        });
    }
}
- (void)setDepthResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level {
    (void)texture; (void)slice; (void)depthPlane; (void)level;
}
- (void)setStencilResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level {
    (void)texture; (void)slice; (void)depthPlane; (void)level;
}
- (void)setSampleCoverage:(float)coverage {
    if (_sampleCoverage != coverage) {
        _sampleCoverage = coverage;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setSampleCoverageInvert:(BOOL)invert {
    const BOOL inv = invert ? YES : NO;
    if (_sampleCoverageInvert != inv) {
        _sampleCoverageInvert = inv;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setSampleCoverage:(float)coverage invert:(BOOL)invert {
    const BOOL inv = invert ? YES : NO;
    if (_sampleCoverage != coverage || _sampleCoverageInvert != inv) {
        _sampleCoverage = coverage;
        _sampleCoverageInvert = inv;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setSampleMask:(NSUInteger)mask {
    const uint32_t m = (uint32_t)(mask & 0xFFFFu);
    if (_sampleMask != m) {
        _sampleMask = m;
        if (_pipeline) {
            _pipelineStateDirty = YES;
            if (_pipeline->_vertexAttrCount > 0) _vertexBuffersDirty = YES;
        }
    }
}
- (void)setSamplePositions:(const MTLSamplePosition *)positions count:(NSUInteger)count { (void)positions; (void)count; }
- (void)setDepthStencilWriteDisabled:(BOOL)disabled { (void)disabled; }
- (void)setFragmentAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 30u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer indirectBuffer:(id<MTLBuffer>)indirectRangeBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    static volatile uint32_t sSink = 0; (void)indirectCommandBuffer; (void)indirectRangeBuffer; sSink = (uint32_t)indirectBufferOffset + 31u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer withRange:(NSRange)executionRange {
    nm_v2_icb_render(self, nm_v2_icb_snapshot(indirectCommandBuffer, executionRange, NO));
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)sampleBuffer atSampleIndex:(NSUInteger)sampleIndex withBarrier:(BOOL)barrier {
    static volatile uint32_t sSink = 0; (void)sampleBuffer; sSink = (uint32_t)(sampleIndex + (barrier ? 1u : 0u) + 33u);
}
- (void)setTileAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 34u;
}
- (void)setFragmentIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 35u;
}
- (void)setTileVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)functionTables; sSink = (uint32_t)range.length + 36u;
}
- (void)setVertexIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 37u;
}
- (void)setTileIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 38u;
}
- (void)setFragmentIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 39u;
}
- (void)setVertexAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 40u;
}
- (void)setTileVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)functionTable; sSink = (uint32_t)bufferIndex + 41u;
}
- (void)setVertexIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 42u;
}
- (void)setTileIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 43u;
}
- (void)setMeshSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; sSink = (uint32_t)range.length + 44u;
}
- (void)setObjectBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)buffer; sSink = (uint32_t)(offset + index + 45u);
}
- (void)barrierAfterQueueStages:(MTLStages)afterStages beforeStages:(MTLStages)beforeStages {
    (void)afterStages; (void)beforeStages;
    [self memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures
                     afterStages:MTLRenderStageVertex | MTLRenderStageFragment
                    beforeStages:MTLRenderStageVertex | MTLRenderStageFragment];
}
- (void)drawMeshThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(threadgroupsPerGrid.width + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 46u);
}
- (void)drawMeshThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; (void)indirectBuffer; sSink = (uint32_t)(indirectBufferOffset + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 47u);
}
- (void)drawMeshThreads:(MTLSize)threadsPerGrid threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(threadsPerGrid.width + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 48u);
}
- (void)setColorAttachmentMap:(id)mapping {
    static volatile uint32_t sSink = 0; (void)mapping; sSink = 49u;
}
- (void)setMeshBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)buffer; sSink = (uint32_t)(offset + index + 50u);
}
- (void)setMeshBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(offset + index + 51u);
}
- (void)setMeshBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)buffers; (void)offsets; sSink = (uint32_t)range.length + 52u;
}
- (void)setMeshBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)bytes; sSink = (uint32_t)(length + index + 53u);
}
- (void)setMeshSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; sSink = (uint32_t)index + 54u;
}
- (void)setMeshSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; (void)lodMinClamp; (void)lodMaxClamp; sSink = (uint32_t)index + 55u;
}
- (void)setMeshSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers lodMinClamps:(const float [__nonnull])lodMinClamps lodMaxClamps:(const float [__nonnull])lodMaxClamps withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; (void)lodMinClamps; (void)lodMaxClamps; sSink = (uint32_t)range.length + 56u;
}
- (void)setMeshTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)texture; sSink = (uint32_t)index + 57u;
}
- (void)setMeshTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)textures; sSink = (uint32_t)range.length + 58u;
}
- (void)setObjectBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(offset + index + 59u);
}
- (void)setObjectBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)buffers; (void)offsets; sSink = (uint32_t)range.length + 60u;
}
- (void)setObjectBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)bytes; sSink = (uint32_t)(length + index + 61u);
}
- (void)setObjectSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; sSink = (uint32_t)index + 62u;
}
- (void)setObjectSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; (void)lodMinClamp; (void)lodMaxClamp; sSink = (uint32_t)index + 63u;
}
- (void)setObjectSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers lodMinClamps:(const float [__nonnull])lodMinClamps lodMaxClamps:(const float [__nonnull])lodMaxClamps withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; (void)lodMinClamps; (void)lodMaxClamps; sSink = (uint32_t)range.length + 64u;
}
- (void)setObjectSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; sSink = (uint32_t)range.length + 65u;
}
- (void)setObjectTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)texture; sSink = (uint32_t)index + 66u;
}
- (void)setObjectTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)textures; sSink = (uint32_t)range.length + 67u;
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(length + index + 68u);
}
@end

@implementation NMV2DeferredRenderCommandEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalRenderCommandEncoder"; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)tileWidth { return 32; }
- (NSUInteger)tileHeight { return 32; }
- (BOOL)isMemorylessRender { return NO; }
- (void)_push:(void (^)(NMV2RenderCommandEncoder *))op {
    if (_ended || !op) return;
    [_ops addObject:[op copy]];
}
- (void)_replayInto:(NMV2RenderCommandEncoder *)enc {
    if (!enc) return;
    for (void (^op)(NMV2RenderCommandEncoder *) in _ops) {
        op(enc);
    }
    [_ops removeAllObjects];
}
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)setLineWidth:(float)width {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setLineWidth:width]; }];
}
- (void)setPointSize:(float)size {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setPointSize:size]; }];
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVisibilityResultMode:mode offset:offset]; }];
}
- (void)setColorStoreAction:(MTLStoreAction)storeAction atIndex:(NSUInteger)idx { (void)storeAction; (void)idx; }
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)opts atIndex:(NSUInteger)idx { (void)opts; (void)idx; }
- (void)setDepthStoreAction:(MTLStoreAction)storeAction { (void)storeAction; }
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)opts { (void)opts; }
- (void)setStencilStoreAction:(MTLStoreAction)storeAction { (void)storeAction; }
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)opts { (void)opts; }
- (void)enableNullBufferBinds:(BOOL)enable { (void)enable; }
- (void)addSplitHandler:(id)handler { (void)handler; }
- (void)setDepthCleared {}
- (void)setStencilCleared {}
- (void)setProvokingVertexMode:(NSUInteger)mode { (void)mode; }
- (void)setViewportTransformEnabled:(BOOL)enabled {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setViewportTransformEnabled:enabled]; }];
}
- (void)setAlphaTestReferenceValue:(float)value { (void)value; }
- (void)setVertexAmplificationCount:(NSUInteger)count viewMappings:(const MTLVertexAmplificationViewMapping *)viewMappings {
    (void)count; (void)viewMappings;
}
- (void)setVertexAmplificationMode:(NSUInteger)mode value:(NSUInteger)value { (void)mode; (void)value; }
- (void)setToolsDispatchBufferSPI:(NSUInteger)buffer atIndex:(NSUInteger)index stages:(MTLRenderStages)stages {
    (void)buffer; (void)index; (void)stages;
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipelineState {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setRenderPipelineState:pipelineState]; }];
}
- (void)setViewport:(MTLViewport)viewport {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setViewport:viewport]; }];
}
- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count {
    if (!viewports || count == 0) return;
    NSData *data = [NSData dataWithBytes:viewports length:count * sizeof(MTLViewport)];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e setViewports:(const MTLViewport *)data.bytes count:count];
    }];
}
- (void)setScissorRect:(MTLScissorRect)rect {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setScissorRect:rect]; }];
}
- (void)setScissorRects:(const MTLScissorRect *)scissorRects count:(NSUInteger)count {
    if (!scissorRects || count == 0) return;
    NSData *data = [NSData dataWithBytes:scissorRects length:count * sizeof(MTLScissorRect)];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e setScissorRects:(const MTLScissorRect *)data.bytes count:count];
    }];
}
- (void)setCullMode:(MTLCullMode)cullMode {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setCullMode:cullMode]; }];
}
- (void)setFrontFacingWinding:(MTLWinding)frontFacingWinding {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFrontFacingWinding:frontFacingWinding]; }];
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)fillMode {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setTriangleFillMode:fillMode]; }];
}
- (void)setTriangleFrontFillMode:(MTLTriangleFillMode)frontFillMode backFillMode:(MTLTriangleFillMode)backFillMode {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setTriangleFrontFillMode:frontFillMode backFillMode:backFillMode]; }];
}
- (void)setDepthBias:(float)depthBias slopeScale:(float)slopeScale clamp:(float)clamp {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setDepthBias:depthBias slopeScale:slopeScale clamp:clamp]; }];
}
- (void)setDepthClipMode:(MTLDepthClipMode)depthClipMode {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setDepthClipMode:depthClipMode]; }];
}
- (void)setDepthClipModeSPI:(NSUInteger)mode {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setDepthClipModeSPI:mode]; }];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setDepthStencilState:depthStencilState]; }];
}
- (void)setStencilReferenceValue:(uint32_t)referenceValue {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setStencilReferenceValue:referenceValue]; }];
}
- (void)setStencilFrontReferenceValue:(uint32_t)frontReferenceValue backReferenceValue:(uint32_t)backReferenceValue {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e setStencilFrontReferenceValue:frontReferenceValue backReferenceValue:backReferenceValue];
    }];
}
- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setBlendColorRed:red green:green blue:blue alpha:alpha]; }];
}
- (void)setPrimitiveRestartEnabled:(BOOL)enabled {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setPrimitiveRestartEnabled:enabled]; }];
}
- (void)setPrimitiveRestartEnabled:(BOOL)enabled index:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setPrimitiveRestartEnabled:enabled index:index]; }];
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexBuffer:buffer offset:offset atIndex:index]; }];
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexBuffer:buffer offset:offset attributeStride:stride atIndex:index]; }];
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexBufferOffset:offset atIndex:index]; }];
}
- (void)setVertexBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexBufferOffset:offset attributeStride:stride atIndex:index]; }];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                 offsets:(const NSUInteger [__nonnull])offsets
        attributeStrides:(const NSUInteger [__nonnull])strides
               withRange:(NSRange)range {
    if (!buffers || !offsets || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(buffers[i] ? (id)buffers[i] : [NSNull null])];
    NSData *offData = [NSData dataWithBytes:offsets length:range.length * sizeof(NSUInteger)];
    NSData *strData = strides ? [NSData dataWithBytes:strides length:range.length * sizeof(NSUInteger)] : nil;
    [self _push:^(NMV2RenderCommandEncoder *e) {
        const NSUInteger *offs = (const NSUInteger *)offData.bytes;
        const NSUInteger *strs = strData ? (const NSUInteger *)strData.bytes : nullptr;
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setVertexBuffer:(obj == [NSNull null] ? nil : (id<MTLBuffer>)obj)
                        offset:offs[i]
               attributeStride:(strs ? strs[i] : MTLAttributeStrideStatic)
                       atIndex:range.location + i];
        }
    }];
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    NSData *data = (bytes && length > 0) ? [NSData dataWithBytes:bytes length:length] : nil;
    [self _push:^(NMV2RenderCommandEncoder *e) {
        if (data) [e setVertexBytes:data.bytes length:data.length attributeStride:stride atIndex:index];
    }];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                 offsets:(const NSUInteger [__nonnull])offsets
               withRange:(NSRange)range {
    if (!buffers || !offsets || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(buffers[i] ? (id)buffers[i] : [NSNull null])];
    NSData *offData = [NSData dataWithBytes:offsets length:range.length * sizeof(NSUInteger)];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        const NSUInteger *offs = (const NSUInteger *)offData.bytes;
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setVertexBuffer:(obj == [NSNull null] ? nil : (id<MTLBuffer>)obj) offset:offs[i] atIndex:range.location + i];
        }
    }];
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    NSData *data = (bytes && length > 0) ? [NSData dataWithBytes:bytes length:length] : nil;
    [self _push:^(NMV2RenderCommandEncoder *e) {
        if (data) [e setVertexBytes:data.bytes length:data.length atIndex:index];
    }];
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexTexture:texture atIndex:index]; }];
}
- (void)setVertexTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    if (!textures || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(textures[i] ? (id)textures[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setVertexTexture:(obj == [NSNull null] ? nil : (id<MTLTexture>)obj) atIndex:range.location + i];
        }
    }];
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexSamplerState:sampler atIndex:index]; }];
}
// iceland NMF3 (NM_A840_BORDER): on gen8 with the switch on the deferred (parallel) encoder
// routes LOD clamps through nm_v2_sampler_with_lod like the main encoder, instead of dropping
// them; =0 and A7XX keep the dropping behaviour at HEAD.
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device))) {
        [self setVertexSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, nullptr) atIndex:index];
    } else {
        (void)lodMinClamp; (void)lodMaxClamp;
        [self setVertexSamplerState:sampler atIndex:index];
    }
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp lodBias:(float)lodBias atIndex:(NSUInteger)index {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device))) {
        [self setVertexSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, &lodBias) atIndex:index];
    } else {
        (void)lodMinClamp; (void)lodMaxClamp; (void)lodBias;
        [self setVertexSamplerState:sampler atIndex:index];
    }
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    if (!samplers || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(samplers[i] ? (id)samplers[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setVertexSamplerState:(obj == [NSNull null] ? nil : (id<MTLSamplerState>)obj) atIndex:range.location + i];
        }
    }];
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers
                  lodMinClamps:(const float [__nonnull])lodMinClamps
                  lodMaxClamps:(const float [__nonnull])lodMaxClamps
                     withRange:(NSRange)range {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device)) && samplers && lodMinClamps && lodMaxClamps &&
        range.length > 0) {
        NSMutableArray *applied = [NSMutableArray arrayWithCapacity:range.length];
        for (NSUInteger i = 0; i < range.length; ++i) {
            id s = nm_v2_sampler_with_lod(samplers[i], lodMinClamps[i], lodMaxClamps[i], nullptr);
            [applied addObject:(s ? s : [NSNull null])];
        }
        [self _push:^(NMV2RenderCommandEncoder *e) {
            for (NSUInteger i = 0; i < range.length; ++i) {
                id obj = applied[i];
                [e setVertexSamplerState:(obj == [NSNull null] ? nil : (id<MTLSamplerState>)obj) atIndex:range.location + i];
            }
        }];
    } else {
        (void)lodMinClamps; (void)lodMaxClamps;
        [self setVertexSamplerStates:samplers withRange:range];
    }
}
- (void)setVertexVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setVertexVisibleFunctionTable:functionTable atBufferIndex:bufferIndex]; }];
}
- (void)setVertexVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables withBufferRange:(NSRange)range {
    if (!functionTables || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(functionTables[i] ? (id)functionTables[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setVertexVisibleFunctionTable:(obj == [NSNull null] ? nil : (id<MTLVisibleFunctionTable>)obj) atBufferIndex:range.location + i];
        }
    }];
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFragmentBuffer:buffer offset:offset atIndex:index]; }];
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFragmentBufferOffset:offset atIndex:index]; }];
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
                   offsets:(const NSUInteger [__nonnull])offsets
                 withRange:(NSRange)range {
    if (!buffers || !offsets || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(buffers[i] ? (id)buffers[i] : [NSNull null])];
    NSData *offData = [NSData dataWithBytes:offsets length:range.length * sizeof(NSUInteger)];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        const NSUInteger *offs = (const NSUInteger *)offData.bytes;
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setFragmentBuffer:(obj == [NSNull null] ? nil : (id<MTLBuffer>)obj) offset:offs[i] atIndex:range.location + i];
        }
    }];
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    NSData *data = (bytes && length > 0) ? [NSData dataWithBytes:bytes length:length] : nil;
    [self _push:^(NMV2RenderCommandEncoder *e) {
        if (data) [e setFragmentBytes:data.bytes length:data.length atIndex:index];
    }];
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFragmentTexture:texture atIndex:index]; }];
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)textureIndex samplerState:(id<MTLSamplerState>)sampler atSamplerIndex:(NSUInteger)samplerIndex {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e setFragmentTexture:texture atTextureIndex:textureIndex samplerState:sampler atSamplerIndex:samplerIndex];
    }];
}
- (void)setFragmentTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    if (!textures || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(textures[i] ? (id)textures[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setFragmentTexture:(obj == [NSNull null] ? nil : (id<MTLTexture>)obj) atIndex:range.location + i];
        }
    }];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFragmentSamplerState:sampler atIndex:index]; }];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device))) {
        [self setFragmentSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, nullptr) atIndex:index];
    } else {
        (void)lodMinClamp; (void)lodMaxClamp;
        [self setFragmentSamplerState:sampler atIndex:index];
    }
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp lodBias:(float)lodBias atIndex:(NSUInteger)index {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device))) {
        [self setFragmentSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, &lodBias) atIndex:index];
    } else {
        (void)lodMinClamp; (void)lodMaxClamp; (void)lodBias;
        [self setFragmentSamplerState:sampler atIndex:index];
    }
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    if (!samplers || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(samplers[i] ? (id)samplers[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setFragmentSamplerState:(obj == [NSNull null] ? nil : (id<MTLSamplerState>)obj) atIndex:range.location + i];
        }
    }];
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers
                    lodMinClamps:(const float [__nonnull])lodMinClamps
                    lodMaxClamps:(const float [__nonnull])lodMaxClamps
                       withRange:(NSRange)range {
    if (nm_v2_a840_border_enabled(nm_v2_device_chip_id(_device)) && samplers && lodMinClamps && lodMaxClamps &&
        range.length > 0) {
        NSMutableArray *applied = [NSMutableArray arrayWithCapacity:range.length];
        for (NSUInteger i = 0; i < range.length; ++i) {
            id s = nm_v2_sampler_with_lod(samplers[i], lodMinClamps[i], lodMaxClamps[i], nullptr);
            [applied addObject:(s ? s : [NSNull null])];
        }
        [self _push:^(NMV2RenderCommandEncoder *e) {
            for (NSUInteger i = 0; i < range.length; ++i) {
                id obj = applied[i];
                [e setFragmentSamplerState:(obj == [NSNull null] ? nil : (id<MTLSamplerState>)obj) atIndex:range.location + i];
            }
        }];
    } else {
        (void)lodMinClamps; (void)lodMaxClamps;
        [self setFragmentSamplerStates:samplers withRange:range];
    }
}
- (void)setFragmentVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setFragmentVisibleFunctionTable:functionTable atBufferIndex:bufferIndex]; }];
}
- (void)setFragmentVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables withBufferRange:(NSRange)range {
    if (!functionTables || range.length == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:range.length];
    for (NSUInteger i = 0; i < range.length; ++i) [arr addObject:(functionTables[i] ? (id)functionTables[i] : [NSNull null])];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (NSUInteger i = 0; i < range.length; ++i) {
            id obj = arr[i];
            [e setFragmentVisibleFunctionTable:(obj == [NSNull null] ? nil : (id<MTLVisibleFunctionTable>)obj) atBufferIndex:range.location + i];
        }
    }];
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)baseInstance {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount instanceCount:instanceCount baseInstance:baseInstance];
    }];
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount instanceCount:(NSUInteger)instanceCount {
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount instanceCount:instanceCount baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount {
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount instanceCount:1 baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType indirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e drawPrimitives:primitiveType indirectBuffer:indirectBuffer indirectBufferOffset:indirectBufferOffset];
    }];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset instanceCount:(NSUInteger)instanceCount baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset instanceCount:instanceCount baseVertex:baseVertex baseInstance:baseInstance];
    }];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset instanceCount:(NSUInteger)instanceCount {
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset instanceCount:instanceCount baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset {
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset indirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    [self _push:^(NMV2RenderCommandEncoder *e) {
        [e drawIndexedPrimitives:primitiveType indexType:indexType indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset indirectBuffer:indirectBuffer indirectBufferOffset:indirectBufferOffset];
    }];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e useResource:resource usage:usage stages:stages]; }];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
    [self useResource:resource usage:usage stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    if (!resources || count == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; ++i) if (resources[i]) [arr addObject:resources[i]];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (id<MTLResource> r in arr) [e useResource:r usage:usage stages:stages];
    }];
}
- (void)useResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count usage:(MTLResourceUsage)usage {
    [self useResources:resources count:count usage:usage stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useResourceGroup:(id)group usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e useResourceGroup:group usage:usage stages:stages]; }];
}
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e useHeap:heap stages:stages]; }];
}
- (void)useHeap:(id<MTLHeap>)heap {
    [self useHeap:heap stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useHeaps:(const id<MTLHeap> __nonnull [__nonnull])heaps count:(NSUInteger)count stages:(MTLRenderStages)stages {
    if (!heaps || count == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; ++i) if (heaps[i]) [arr addObject:heaps[i]];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (id<MTLHeap> h in arr) [e useHeap:h stages:stages];
    }];
}
- (void)useHeaps:(const id<MTLHeap> __nonnull [__nonnull])heaps count:(NSUInteger)count {
    [self useHeaps:heaps count:count stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useResidencySet:(id<MTLResidencySet>)residencySet {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e useResidencySet:residencySet]; }];
}
- (void)useResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (!residencySets || count == 0) return;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; ++i) if (residencySets[i]) [arr addObject:residencySets[i]];
    [self _push:^(NMV2RenderCommandEncoder *e) {
        for (id<MTLResidencySet> rs in arr) [e useResidencySet:rs];
    }];
}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e updateFence:fence afterStages:stages]; }];
}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e waitForFence:fence beforeStages:stages]; }];
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e memoryBarrierWithScope:scope afterStages:after beforeStages:before]; }];
}
- (void)memoryBarrierWithResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before {
    (void)resources; (void)count;
    [self memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:after beforeStages:before];
}
- (void)textureBarrier {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e textureBarrier]; }];
}
- (void)endEncoding {
    _ended = YES;
}
- (void)setCommandDataCorruptModeSPI:(NSUInteger)mode { (void)mode; }
- (void)setColorResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level atIndex:(NSUInteger)index {
    (void)slice; (void)depthPlane; (void)level; (void)index;
    if (texture) {
        static dispatch_once_t sOnce;
        dispatch_once(&sOnce, ^{
            os_log(nm_v2_os_log(),
                "nmv2-gl-spi: setColorResolveTexture:slice:depthPlane:level:atIndex: called with non-nil texture");
        });
    }
}
- (void)setDepthResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level {
    (void)texture; (void)slice; (void)depthPlane; (void)level;
}
- (void)setStencilResolveTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice depthPlane:(NSUInteger)depthPlane level:(NSUInteger)level {
    (void)texture; (void)slice; (void)depthPlane; (void)level;
}
- (void)setSampleCoverage:(float)coverage {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setSampleCoverage:coverage]; }];
}
- (void)setSampleCoverageInvert:(BOOL)invert {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setSampleCoverageInvert:invert]; }];
}
- (void)setSampleCoverage:(float)coverage invert:(BOOL)invert {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setSampleCoverage:coverage invert:invert]; }];
}
- (void)setSampleMask:(NSUInteger)mask {
    [self _push:^(NMV2RenderCommandEncoder *e) { [e setSampleMask:mask]; }];
}
- (void)setSamplePositions:(const MTLSamplePosition *)positions count:(NSUInteger)count { (void)positions; (void)count; }
- (void)setDepthStencilWriteDisabled:(BOOL)disabled { (void)disabled; }
- (void)setFragmentAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 30u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer indirectBuffer:(id<MTLBuffer>)indirectRangeBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    static volatile uint32_t sSink = 0; (void)indirectCommandBuffer; (void)indirectRangeBuffer; sSink = (uint32_t)indirectBufferOffset + 31u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer withRange:(NSRange)executionRange {
    auto commands = nm_v2_icb_snapshot(indirectCommandBuffer, executionRange, NO);
    [self _push:^(NMV2RenderCommandEncoder *e) { nm_v2_icb_render(e, commands); }];
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)sampleBuffer atSampleIndex:(NSUInteger)sampleIndex withBarrier:(BOOL)barrier {
    static volatile uint32_t sSink = 0; (void)sampleBuffer; sSink = (uint32_t)(sampleIndex + (barrier ? 1u : 0u) + 33u);
}
- (void)setTileAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 34u;
}
- (void)setFragmentIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 35u;
}
- (void)setTileVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])functionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)functionTables; sSink = (uint32_t)range.length + 36u;
}
- (void)setVertexIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 37u;
}
- (void)setTileIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 38u;
}
- (void)setFragmentIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 39u;
}
- (void)setVertexAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 40u;
}
- (void)setTileVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)functionTable; sSink = (uint32_t)bufferIndex + 41u;
}
- (void)setVertexIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 42u;
}
- (void)setTileIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 43u;
}
- (void)setMeshSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; sSink = (uint32_t)range.length + 44u;
}
- (void)setObjectBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)buffer; sSink = (uint32_t)(offset + index + 45u);
}
- (void)barrierAfterQueueStages:(MTLStages)afterStages beforeStages:(MTLStages)beforeStages {
    (void)afterStages; (void)beforeStages;
    [self memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures
                     afterStages:MTLRenderStageVertex | MTLRenderStageFragment
                    beforeStages:MTLRenderStageVertex | MTLRenderStageFragment];
}
- (void)drawMeshThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(threadgroupsPerGrid.width + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 46u);
}
- (void)drawMeshThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; (void)indirectBuffer; sSink = (uint32_t)(indirectBufferOffset + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 47u);
}
- (void)drawMeshThreads:(MTLSize)threadsPerGrid threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(threadsPerGrid.width + threadsPerObjectThreadgroup.width + threadsPerMeshThreadgroup.width + 48u);
}
- (void)setColorAttachmentMap:(id)mapping {
    static volatile uint32_t sSink = 0; (void)mapping; sSink = 49u;
}
- (void)setMeshBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)buffer; sSink = (uint32_t)(offset + index + 50u);
}
- (void)setMeshBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(offset + index + 51u);
}
- (void)setMeshBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)buffers; (void)offsets; sSink = (uint32_t)range.length + 52u;
}
- (void)setMeshBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)bytes; sSink = (uint32_t)(length + index + 53u);
}
- (void)setMeshSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; sSink = (uint32_t)index + 54u;
}
- (void)setMeshSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; (void)lodMinClamp; (void)lodMaxClamp; sSink = (uint32_t)index + 55u;
}
- (void)setMeshSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers lodMinClamps:(const float [__nonnull])lodMinClamps lodMaxClamps:(const float [__nonnull])lodMaxClamps withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; (void)lodMinClamps; (void)lodMaxClamps; sSink = (uint32_t)range.length + 56u;
}
- (void)setMeshTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)texture; sSink = (uint32_t)index + 57u;
}
- (void)setMeshTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)textures; sSink = (uint32_t)range.length + 58u;
}
- (void)setObjectBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(offset + index + 59u);
}
- (void)setObjectBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)buffers; (void)offsets; sSink = (uint32_t)range.length + 60u;
}
- (void)setObjectBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)bytes; sSink = (uint32_t)(length + index + 61u);
}
- (void)setObjectSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; sSink = (uint32_t)index + 62u;
}
- (void)setObjectSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)sampler; (void)lodMinClamp; (void)lodMaxClamp; sSink = (uint32_t)index + 63u;
}
- (void)setObjectSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers lodMinClamps:(const float [__nonnull])lodMinClamps lodMaxClamps:(const float [__nonnull])lodMaxClamps withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; (void)lodMinClamps; (void)lodMaxClamps; sSink = (uint32_t)range.length + 64u;
}
- (void)setObjectSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)samplers; sSink = (uint32_t)range.length + 65u;
}
- (void)setObjectTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)texture; sSink = (uint32_t)index + 66u;
}
- (void)setObjectTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)textures; sSink = (uint32_t)range.length + 67u;
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(length + index + 68u);
}
@end

@implementation NMV2ParallelRenderCommandEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalParallelRenderCommandEncoder"; }
- (id<MTLDevice>)device { return _cmdBuf ? _cmdBuf->_device : nil; }
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (id<MTLRenderCommandEncoder>)renderCommandEncoder {
    NMV2DeferredRenderCommandEncoder *sub = nil;
    NMV2_LOCK_RAW(_lock) {
        if (_ended) return nil;
        sub = [[NMV2DeferredRenderCommandEncoder alloc] init];
        sub->_device = _cmdBuf ? _cmdBuf->_device : nil;
        sub->_ops = [[NSMutableArray alloc] init];
        sub->_ended = NO;
        [_subEncoders addObject:sub];
    }
    return (id<MTLRenderCommandEncoder>)sub;
}
- (void)setColorStoreAction:(MTLStoreAction)storeAction atIndex:(NSUInteger)colorAttachmentIndex {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor && colorAttachmentIndex < 8u) {
            _descriptor.colorAttachments[colorAttachmentIndex].storeAction = storeAction;
        }
    }
}
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)storeActionOptions atIndex:(NSUInteger)colorAttachmentIndex {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor && colorAttachmentIndex < 8u) {
            _descriptor.colorAttachments[colorAttachmentIndex].storeActionOptions = storeActionOptions;
        }
    }
}
- (void)setDepthStoreAction:(MTLStoreAction)storeAction {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor) {
            _descriptor.depthAttachment.storeAction = storeAction;
        }
    }
}
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)storeActionOptions {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor) {
            _descriptor.depthAttachment.storeActionOptions = storeActionOptions;
        }
    }
}
- (void)setStencilStoreAction:(MTLStoreAction)storeAction {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor) {
            _descriptor.stencilAttachment.storeAction = storeAction;
        }
    }
}
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)storeActionOptions {
    NMV2_LOCK_RAW(_lock) {
        if (!_ended && _descriptor) {
            _descriptor.stencilAttachment.storeActionOptions = storeActionOptions;
        }
    }
}
- (void)endEncoding {
    NSArray<NMV2DeferredRenderCommandEncoder *> *subs = nil;
    MTLRenderPassDescriptor *desc = nil;
    NMV2CommandBuffer *cb = nil;
    NMV2_LOCK_RAW(_lock) {
        if (_ended) return;
        _ended = YES;
        subs = [_subEncoders copy];
        [_subEncoders removeAllObjects];
        desc = _descriptor;
        cb = _cmdBuf;
    }
    if (!cb || !desc) return;
    NMV2RenderCommandEncoder *realEnc = (NMV2RenderCommandEncoder *)[cb renderCommandEncoderWithDescriptor:desc];
    if (!realEnc) return;
    NSUInteger idx = 0;
    for (NMV2DeferredRenderCommandEncoder *sub in subs) {
        if (idx > 0) {
            [realEnc _resetSubEncoderState];
        }
        [sub _replayInto:realEnc];
        ++idx;
    }
    [realEnc endEncoding];
}
- (void)dealloc {
    if (!_ended) {
        [self endEncoding];
    }
}
@end

#pragma clang diagnostic pop
