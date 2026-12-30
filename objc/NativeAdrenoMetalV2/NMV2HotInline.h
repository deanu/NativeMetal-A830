// SPDX-License-Identifier: MIT
// NMV2HotInline.h — Hot-path static inline functions, SliceCache, and arena fast-paths.
// Layer 3 in header DAG: Layer 0 -> NMV2Config.h -> NMV2Internal.h -> NMV2HotInline.h -> *.mm.
// Strictly preserves MotionMark 4,333+ CPU hot-path inlining (zero cross-TU calls per draw).

#pragma once

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#pragma clang diagnostic ignored "-Wnullability-completeness-on-arrays"
#import "NMV2Internal.h"
#include "native_metal/gl_raster_state.h"

static inline NmEmitStatus nm_v2_pack_texture_descriptor_ex(const NmA740TextureDescParams *p, const uint8_t swz[4],
                                                            float minLodClamp, uint32_t out[16]) {
    return nm_chip_pack_texture_descriptor_ex(nm_v2_desc_chip(), p, swz, minLodClamp, out);
}
static inline NmEmitStatus nm_v2_pack_null_texture_descriptor(uint32_t out[16]) {
    return nm_chip_pack_null_texture_descriptor(nm_v2_desc_chip(), out);
}
static inline NmEmitStatus nm_v2_pack_sampler_descriptor(const NmA740SamplerDescParams *p, uint32_t out[16]) {
    return nm_chip_pack_sampler_descriptor(nm_v2_desc_chip(), p, out);
}
static inline NmEmitStatus nm_v2_pack_ubo_descriptor(uint64_t va, uint64_t size, uint32_t out[16]) {
    return nm_chip_pack_ubo_descriptor(nm_v2_desc_chip(), va, size, out);
}
static inline NmEmitStatus nm_v2_pack_buffer_descriptor(uint64_t va, uint64_t size, uint32_t out[16]) {
    return nm_chip_pack_buffer_descriptor(nm_v2_desc_chip(), va, size, out);
}
static inline BOOL nm_v2_f32_bits_eq(float a, float b) {
    uint32_t ua = 0u, ub = 0u;
    memcpy(&ua, &a, sizeof(ua));
    memcpy(&ub, &b, sizeof(ub));
    return ua == ub;
}
static inline uint32_t nm_v2_map_load_action(MTLLoadAction action) {
    switch (action) {
        case MTLLoadActionLoad:  return NM_LOAD_ACTION_LOAD;
        case MTLLoadActionClear: return NM_LOAD_ACTION_CLEAR;
        default:                 return NM_LOAD_ACTION_DONT_CARE;
    }
}

static inline BOOL nm_v2_map_store_action(MTLStoreAction action, uint32_t *out) {
    switch (action) {
        case MTLStoreActionDontCare:
            *out = NM_STORE_ACTION_DONT_CARE;
            return YES;
        case MTLStoreActionStore:
            *out = NM_STORE_ACTION_STORE;
            return YES;
        case MTLStoreActionMultisampleResolve:
            *out = NM_STORE_ACTION_MULTISAMPLE_RESOLVE;
            return YES;
        case MTLStoreActionStoreAndMultisampleResolve:
            *out = NM_STORE_ACTION_STORE_AND_MULTISAMPLE_RESOLVE;
            return YES;
        default:
            // Contract 7: reject unknown/unsupported store actions honestly.
            return NO;
    }
}

static inline BOOL nm_v2_map_prim_type(MTLPrimitiveType pt, uint32_t *out) {
    switch ((NSUInteger)pt) {
        case MTLPrimitiveTypePoint:         *out = NM_PRIM_POINT_LIST; return YES;
        case MTLPrimitiveTypeLine:          *out = NM_PRIM_LINE_LIST; return YES;
        case MTLPrimitiveTypeLineStrip:     *out = NM_PRIM_LINE_STRIP; return YES;
        case MTLPrimitiveTypeTriangle:      *out = NM_PRIM_TRIANGLE_LIST; return YES;
        case MTLPrimitiveTypeTriangleStrip: *out = NM_PRIM_TRIANGLE_STRIP; return YES;
        case 5:                             *out = NM_PRIM_LINE_LOOP; return YES;    // GLES/OpenGL LineLoop
        case 6:                             *out = NM_PRIM_TRIANGLE_FAN; return YES; // GLES/OpenGL TriangleFan
        default:                            return NO;
    }
}

static inline uint32_t nm_v2_map_cull_mode(MTLCullMode mode) {
    switch (mode) {
        case MTLCullModeFront: return NM_CULL_FRONT;
        case MTLCullModeBack:  return NM_CULL_BACK;
        default:               return NM_CULL_NONE;
    }
}

static inline uint32_t nm_v2_map_compare_func(MTLCompareFunction fn) {
    switch (fn) {
        case MTLCompareFunctionNever:        return NM_COMPARE_NEVER;
        case MTLCompareFunctionLess:         return NM_COMPARE_LESS;
        case MTLCompareFunctionEqual:        return NM_COMPARE_EQUAL;
        case MTLCompareFunctionLessEqual:    return NM_COMPARE_LESS_EQUAL;
        case MTLCompareFunctionGreater:      return NM_COMPARE_GREATER;
        case MTLCompareFunctionNotEqual:     return NM_COMPARE_NOT_EQUAL;
        case MTLCompareFunctionGreaterEqual: return NM_COMPARE_GREATER_EQUAL;
        default:                             return NM_COMPARE_ALWAYS;
    }
}

static inline uint32_t nm_v2_map_blend_factor(MTLBlendFactor f) {
    switch (f) {
        case MTLBlendFactorZero:                     return NM_BLEND_ZERO;
        case MTLBlendFactorOne:                      return NM_BLEND_ONE;
        case MTLBlendFactorSourceColor:              return NM_BLEND_SRC_COLOR;
        case MTLBlendFactorOneMinusSourceColor:      return NM_BLEND_ONE_MINUS_SRC_COLOR;
        case MTLBlendFactorSourceAlpha:              return NM_BLEND_SRC_ALPHA;
        case MTLBlendFactorOneMinusSourceAlpha:      return NM_BLEND_ONE_MINUS_SRC_ALPHA;
        case MTLBlendFactorDestinationColor:         return NM_BLEND_DST_COLOR;
        case MTLBlendFactorOneMinusDestinationColor: return NM_BLEND_ONE_MINUS_DST_COLOR;
        case MTLBlendFactorDestinationAlpha:         return NM_BLEND_DST_ALPHA;
        case MTLBlendFactorOneMinusDestinationAlpha: return NM_BLEND_ONE_MINUS_DST_ALPHA;
        case MTLBlendFactorSourceAlphaSaturated:     return NM_BLEND_SRC_ALPHA_SATURATED;
        case MTLBlendFactorBlendColor:               return NM_BLEND_BLEND_COLOR;
        case MTLBlendFactorOneMinusBlendColor:       return NM_BLEND_ONE_MINUS_BLEND_COLOR;
        case MTLBlendFactorBlendAlpha:               return NM_BLEND_BLEND_ALPHA;
        case MTLBlendFactorOneMinusBlendAlpha:       return NM_BLEND_ONE_MINUS_BLEND_ALPHA;
        case MTLBlendFactorSource1Color:             return NM_BLEND_SRC1_COLOR;
        case MTLBlendFactorOneMinusSource1Color:     return NM_BLEND_ONE_MINUS_SRC1_COLOR;
        case MTLBlendFactorSource1Alpha:             return NM_BLEND_SRC1_ALPHA;
        case MTLBlendFactorOneMinusSource1Alpha:     return NM_BLEND_ONE_MINUS_SRC1_ALPHA;
        default:                                     return NM_BLEND_ONE;
    }
}

static inline uint32_t nm_v2_map_blend_op(MTLBlendOperation op) {
    switch (op) {
        case MTLBlendOperationSubtract:        return NM_BLEND_OP_SUBTRACT;
        case MTLBlendOperationReverseSubtract: return NM_BLEND_OP_REVERSE_SUBTRACT;
        case MTLBlendOperationMin:             return NM_BLEND_OP_MIN;
        case MTLBlendOperationMax:             return NM_BLEND_OP_MAX;
        default:                               return NM_BLEND_OP_ADD;
    }
}

static inline uint32_t nm_v2_map_vertex_format(MTLVertexFormat fmt) {
    switch (fmt) {
        case MTLVertexFormatFloat:                 return NM_VTX_FMT_FLOAT;
        case MTLVertexFormatFloat2:                return NM_VTX_FMT_FLOAT2;
        case MTLVertexFormatFloat3:                return NM_VTX_FMT_FLOAT3;
        case MTLVertexFormatFloat4:                return NM_VTX_FMT_FLOAT4;
        case MTLVertexFormatUChar:                 return NM_VTX_FMT_UCHAR;
        case MTLVertexFormatUCharNormalized:       return NM_VTX_FMT_UCHAR_NORM;
        case MTLVertexFormatUChar2:                return NM_VTX_FMT_UCHAR2;
        case MTLVertexFormatUChar2Normalized:      return NM_VTX_FMT_UCHAR2_NORM;
        case MTLVertexFormatUChar3:                return NM_VTX_FMT_UCHAR3;
        case MTLVertexFormatUChar3Normalized:      return NM_VTX_FMT_UCHAR3_NORM;
        case MTLVertexFormatUChar4:                return NM_VTX_FMT_UCHAR4;
        case MTLVertexFormatUChar4Normalized:      return NM_VTX_FMT_UCHAR4_NORM;
        case MTLVertexFormatUChar4Normalized_BGRA: return NM_VTX_FMT_UCHAR4_NORM_BGRA;
        case MTLVertexFormatChar:                  return NM_VTX_FMT_CHAR;
        case MTLVertexFormatCharNormalized:        return NM_VTX_FMT_CHAR_NORM;
        case MTLVertexFormatChar2:                 return NM_VTX_FMT_CHAR2;
        case MTLVertexFormatChar2Normalized:       return NM_VTX_FMT_CHAR2_NORM;
        case MTLVertexFormatChar3:                 return NM_VTX_FMT_CHAR3;
        case MTLVertexFormatChar3Normalized:       return NM_VTX_FMT_CHAR3_NORM;
        case MTLVertexFormatChar4:                 return NM_VTX_FMT_CHAR4;
        case MTLVertexFormatChar4Normalized:       return NM_VTX_FMT_CHAR4_NORM;
        case MTLVertexFormatUShort:                return NM_VTX_FMT_USHORT;
        case MTLVertexFormatUShortNormalized:      return NM_VTX_FMT_USHORT_NORM;
        case MTLVertexFormatUShort2:               return NM_VTX_FMT_USHORT2;
        case MTLVertexFormatUShort2Normalized:     return NM_VTX_FMT_USHORT2_NORM;
        case MTLVertexFormatUShort3:               return NM_VTX_FMT_USHORT3;
        case MTLVertexFormatUShort3Normalized:     return NM_VTX_FMT_USHORT3_NORM;
        case MTLVertexFormatUShort4:               return NM_VTX_FMT_USHORT4;
        case MTLVertexFormatUShort4Normalized:     return NM_VTX_FMT_USHORT4_NORM;
        case MTLVertexFormatShort:                 return NM_VTX_FMT_SHORT;
        case MTLVertexFormatShortNormalized:       return NM_VTX_FMT_SHORT_NORM;
        case MTLVertexFormatShort2:                return NM_VTX_FMT_SHORT2;
        case MTLVertexFormatShort2Normalized:      return NM_VTX_FMT_SHORT2_NORM;
        case MTLVertexFormatShort3:                return NM_VTX_FMT_SHORT3;
        case MTLVertexFormatShort3Normalized:      return NM_VTX_FMT_SHORT3_NORM;
        case MTLVertexFormatShort4:                return NM_VTX_FMT_SHORT4;
        case MTLVertexFormatShort4Normalized:      return NM_VTX_FMT_SHORT4_NORM;
        case MTLVertexFormatHalf:                  return NM_VTX_FMT_HALF;
        case MTLVertexFormatHalf2:                 return NM_VTX_FMT_HALF2;
        case MTLVertexFormatHalf3:                 return NM_VTX_FMT_HALF3;
        case MTLVertexFormatHalf4:                 return NM_VTX_FMT_HALF4;
        case MTLVertexFormatInt:                   return NM_VTX_FMT_INT;
        case MTLVertexFormatInt2:                  return NM_VTX_FMT_INT2;
        case MTLVertexFormatInt3:                  return NM_VTX_FMT_INT3;
        case MTLVertexFormatInt4:                  return NM_VTX_FMT_INT4;
        case MTLVertexFormatUInt:                  return NM_VTX_FMT_UINT;
        case MTLVertexFormatUInt2:                 return NM_VTX_FMT_UINT2;
        case MTLVertexFormatUInt3:                 return NM_VTX_FMT_UINT3;
        case MTLVertexFormatUInt4:                 return NM_VTX_FMT_UINT4;
        case MTLVertexFormatUInt1010102Normalized: return NM_VTX_FMT_UINT1010102_NORM;
        case MTLVertexFormatInt1010102Normalized:  return NM_VTX_FMT_INT1010102_NORM;
        case MTLVertexFormatFloatRG11B10:          return NM_VTX_FMT_FLOAT_RG11B10;
        default:                                   return NM_VTX_FMT_NONE;
    }
}

static inline uint32_t nm_v2_map_color_write_mask(MTLColorWriteMask mask) {
    uint32_t out = 0;
    if (mask & MTLColorWriteMaskRed)   out |= 1u << 0;
    if (mask & MTLColorWriteMaskGreen) out |= 1u << 1;
    if (mask & MTLColorWriteMaskBlue)  out |= 1u << 2;
    if (mask & MTLColorWriteMaskAlpha) out |= 1u << 3;
    return out;
}

static inline uint32_t nm_v2_map_stencil_op(MTLStencilOperation op) {
    switch (op) {
        case MTLStencilOperationZero:           return 1u;
        case MTLStencilOperationReplace:        return 2u;
        case MTLStencilOperationIncrementClamp: return 3u;
        case MTLStencilOperationDecrementClamp: return 4u;
        case MTLStencilOperationInvert:         return 5u;
        case MTLStencilOperationIncrementWrap:  return 6u;
        case MTLStencilOperationDecrementWrap:  return 7u;
        default:                                return 0u; // STENCIL_KEEP
    }
}

static inline uint32_t nm_v2_pack_stencil_word(MTLStencilDescriptor *sd) {
    if (!sd) return 0u;
    const uint32_t cmp = nm_v2_map_compare_func(sd.stencilCompareFunction) & 0x7u;
    const uint32_t fail = nm_v2_map_stencil_op(sd.stencilFailureOperation) & 0x7u;
    const uint32_t zpass = nm_v2_map_stencil_op(sd.depthStencilPassOperation) & 0x7u;
    const uint32_t zfail = nm_v2_map_stencil_op(sd.depthFailureOperation) & 0x7u;
    return (1u << 16) | cmp | (fail << 4) | (zpass << 8) | (zfail << 12);
}

static inline uint32_t nm_v2_map_tex_type(MTLTextureType tt) {
    switch (tt) {
        case MTLTextureType1D:
        case MTLTextureType1DArray:         return NM_A740_TEX_1D;
        case MTLTextureType2DArray:
        case MTLTextureType2DMultisampleArray: return NM_A740_TEX_2D_ARRAY;
        case MTLTextureType2DMultisample:   return NM_A740_TEX_2D_MS;
        case MTLTextureTypeCube:
        case MTLTextureTypeCubeArray:       return NM_A740_TEX_CUBE;
        case MTLTextureType3D:              return NM_A740_TEX_3D;
        case MTLTextureTypeTextureBuffer:   return NM_A740_TEX_BUFFER;
        default:                            return NM_A740_TEX_2D;
    }
}

// iceland NMUP7 (0052): upstream bd92010 made the purge of Volatile / Empty backing (buffers, textures, empty
// heaps) opt-in for every chip with NATIVE_METAL_ENABLE_VOLATILE_PURGE=1. f884d7e purged without a switch and the
// A840 runs that way, so on gen8 the purge stays built in and NATIVE_METAL_ENABLE_VOLATILE_PURGE=0 turns it off;
static inline uint32_t nm_v2_map_sampler_addr(MTLSamplerAddressMode m) {
    switch (m) {
        case MTLSamplerAddressModeRepeat:            return NM_A740_ADDR_REPEAT;
        case MTLSamplerAddressModeMirrorRepeat:      return NM_A740_ADDR_MIRROR_REPEAT;
        case MTLSamplerAddressModeClampToBorderColor:
        case MTLSamplerAddressModeClampToZero:       return NM_A740_ADDR_CLAMP_TO_BORDER;
        case MTLSamplerAddressModeMirrorClampToEdge: return NM_A740_ADDR_MIRROR_CLAMP;
        default:                                     return NM_A740_ADDR_CLAMP_TO_EDGE;
    }
}

static inline uint32_t nm_v2_map_sampler_border(MTLSamplerBorderColor bc) {
    switch (bc) {
        case MTLSamplerBorderColorOpaqueBlack: return NM_A740_BORDER_OPAQUE_BLACK;
        case MTLSamplerBorderColorOpaqueWhite: return NM_A740_BORDER_OPAQUE_WHITE;
        default:                               return NM_A740_BORDER_TRANSPARENT_BLACK;
    }
}

static inline uint8_t nm_v2_map_tex_swizzle(MTLTextureSwizzle sw, uint8_t defaultSwiz) {
    switch (sw) {
        case MTLTextureSwizzleZero:  return NM_A740_SWIZ_ZERO;
        case MTLTextureSwizzleOne:   return NM_A740_SWIZ_ONE;
        case MTLTextureSwizzleRed:   return NM_A740_SWIZ_RED;
        case MTLTextureSwizzleGreen: return NM_A740_SWIZ_GREEN;
        case MTLTextureSwizzleBlue:  return NM_A740_SWIZ_BLUE;
        case MTLTextureSwizzleAlpha: return NM_A740_SWIZ_ALPHA;
        default:                     return defaultSwiz;
    }
}

static inline MTLTextureSwizzle nm_v2_unmap_tex_swizzle(uint8_t sw, MTLTextureSwizzle defaultSwiz) {
    switch (sw) {
        case NM_A740_SWIZ_ZERO:  return MTLTextureSwizzleZero;
        case NM_A740_SWIZ_ONE:   return MTLTextureSwizzleOne;
        case NM_A740_SWIZ_RED:   return MTLTextureSwizzleRed;
        case NM_A740_SWIZ_GREEN: return MTLTextureSwizzleGreen;
        case NM_A740_SWIZ_BLUE:  return MTLTextureSwizzleBlue;
        case NM_A740_SWIZ_ALPHA: return MTLTextureSwizzleAlpha;
        default:                 return defaultSwiz;
    }
}

static inline uint8_t nm_v2_compose_tex_swizzle(uint8_t childSwiz, const uint8_t parentSwiz[4]) {
    switch (childSwiz) {
        case NM_A740_SWIZ_RED:   return parentSwiz[0];
        case NM_A740_SWIZ_GREEN: return parentSwiz[1];
        case NM_A740_SWIZ_BLUE:  return parentSwiz[2];
        case NM_A740_SWIZ_ALPHA: return parentSwiz[3];
        default:                 return childSwiz;
    }
}

static inline void nm_v2_init_swizzle_from_channels(MTLTextureSwizzleChannels ch, uint8_t out[4]) {
    out[0] = nm_v2_map_tex_swizzle(ch.red, NM_A740_SWIZ_RED);
    out[1] = nm_v2_map_tex_swizzle(ch.green, NM_A740_SWIZ_GREEN);
    out[2] = nm_v2_map_tex_swizzle(ch.blue, NM_A740_SWIZ_BLUE);
    out[3] = nm_v2_map_tex_swizzle(ch.alpha, NM_A740_SWIZ_ALPHA);
}
static inline NMV2DeviceState *nm_v2_state(id device) {
    if (!device) return nil;
    if ((__bridge void *)device == sNMV2PrimaryDevicePtr.load(std::memory_order_acquire)) {
        return (__bridge NMV2DeviceState *)sNMV2PrimaryStatePtr.load(std::memory_order_relaxed);
    }
    return (NMV2DeviceState *)objc_getAssociatedObject(device, &kNMV2DeviceStateKey);
}

// iceland NMUP7 (0053): the chip of a device (0 = unknown, answers as upstream's default chip).
static inline uint32_t nm_v2_device_chip_id(id device) {
    if (!device) return 0u;
    if ((__bridge void *)device == sNMV2PrimaryDevicePtr.load(std::memory_order_acquire)) {
        return sNMV2PrimaryChipId.load(std::memory_order_relaxed);
    }
    NMV2DeviceState *st = nm_v2_state(device);
    return st ? st->_devInfo.chip_id : 0u;
}

// iceland NMUP7 (0052): the purge switch for a resource, by its device's chip.
static inline BOOL nm_v2_volatile_backing_purge_enabled_dev(id device) {
    const int e = nm_v2_volatile_backing_purge_env();
    if (e >= 0) return e ? YES : NO;
    NMV2DeviceState *st = nm_v2_state(device);
    return nm_v2_volatile_backing_purge_enabled(st ? st->_devInfo.chip_id : 0u);
}

static inline NmV2Device *nm_v2_dev_ptr(id device, NMV2BackendBox *box) {
    if (box && box->_dev) return box->_dev;
    NMV2DeviceState *st = nm_v2_state(device);
    return (st && st->_dev) ? st->_dev : nullptr;
}

static inline BOOL nm_v2_zero_full_desc_slice(void) {
    return nm_v2_cfg()->zero_full_desc_slice ? YES : NO;
}

static inline BOOL nm_v2_slot_mask_covers(const uint64_t have[4], const uint64_t need[4]) {
    return ((need[0] & ~have[0]) | (need[1] & ~have[1]) |
            (need[2] & ~have[2]) | (need[3] & ~have[3])) == 0ULL;
}
static inline void nm_v2_tex_ensure_pod(NMV2Texture *tex) {
    if (__builtin_expect(!tex->_descPodValid && tex->_desc != nil, 0)) {
        MTLTextureDescriptor *d = tex->_desc;
        tex->_cachedWidth = (uint32_t)d.width;
        tex->_cachedHeight = (uint32_t)d.height;
        const NSUInteger sc = d.sampleCount;
        tex->_cachedSampleCount = (uint16_t)(sc ? sc : 1u);
        tex->_cachedTexType = (uint16_t)d.textureType;
        tex->_cachedStorageMode = (uint16_t)d.storageMode;
        tex->_descPodValid = 1u;
    }
}

static inline void nm_v2_cb_retain_fast(__unsafe_unretained NMV2CommandBuffer *cb,
                                        __unsafe_unretained id obj) {
    if (!cb || !obj) return;
    const uintptr_t p = (uintptr_t)(__bridge const void *)obj;
    const size_t idx = ((p >> 4) ^ (p >> 12)) & 63u;
    if (__builtin_expect(cb->_retainedRecent[idx] == p, 1)) return;
    cb->_retainedRecent[idx] = p;
    [cb->_retainedObjects addObject:obj];
}

static inline NMV2Buffer *nm_v2_as_buffer(__unsafe_unretained id obj) {
    if (!obj) return nil;
    Class cls = g_nmv2ClsBuffer;
    if (__builtin_expect(!cls, 0)) { cls = [NMV2Buffer class]; g_nmv2ClsBuffer = cls; }
    if (__builtin_expect(object_getClass(obj) == cls, 1)) return (NMV2Buffer *)obj;
    return [obj isKindOfClass:cls] ? (NMV2Buffer *)obj : nil;
}

static inline NMV2Texture *nm_v2_as_texture(__unsafe_unretained id obj) {
    if (!obj) return nil;
    Class cls = g_nmv2ClsTexture;
    if (__builtin_expect(!cls, 0)) { cls = [NMV2Texture class]; g_nmv2ClsTexture = cls; }
    if (__builtin_expect(object_getClass(obj) == cls, 1)) return (NMV2Texture *)obj;
    return [obj isKindOfClass:cls] ? (NMV2Texture *)obj : nil;
}

static inline NMV2SamplerState *nm_v2_as_sampler(__unsafe_unretained id obj) {
    if (!obj) return nil;
    Class cls = g_nmv2ClsSampler;
    if (__builtin_expect(!cls, 0)) { cls = [NMV2SamplerState class]; g_nmv2ClsSampler = cls; }
    if (__builtin_expect(object_getClass(obj) == cls, 1)) return (NMV2SamplerState *)obj;
    return [obj isKindOfClass:cls] ? (NMV2SamplerState *)obj : nil;
}

static inline NMV2DepthStencilState *nm_v2_as_depth_stencil(__unsafe_unretained id obj) {
    if (!obj) return nil;
    Class cls = g_nmv2ClsDepthStencil;
    if (__builtin_expect(!cls, 0)) { cls = [NMV2DepthStencilState class]; g_nmv2ClsDepthStencil = cls; }
    if (__builtin_expect(object_getClass(obj) == cls, 1)) return (NMV2DepthStencilState *)obj;
    return [obj isKindOfClass:cls] ? (NMV2DepthStencilState *)obj : nil;
}

static inline NMV2RenderPipelineState *nm_v2_as_render_pso(__unsafe_unretained id obj) {
    if (!obj) return nil;
    Class cls = g_nmv2ClsRenderPso;
    if (__builtin_expect(!cls, 0)) { cls = [NMV2RenderPipelineState class]; g_nmv2ClsRenderPso = cls; }
    if (__builtin_expect(object_getClass(obj) == cls, 1)) return (NMV2RenderPipelineState *)obj;
    return [obj isKindOfClass:cls] ? (NMV2RenderPipelineState *)obj : nil;
}

// Fast-path arena slice allocators (inline always_inline; slow path in NMV2SyncAndQueue.mm).
static inline __attribute__((always_inline)) BOOL nm_v2_cb_data_arena_slice_fast(
    __unsafe_unretained NMV2CommandBuffer *cb,
    const void *initBytes,
    size_t byteLen,
    size_t allocBytes,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset,
    NMV2RenderBytes *local = nullptr) {
    if (outChunk) *outChunk = nil;
    if (outOffset) *outOffset = 0ULL;
    if (!cb || allocBytes == 0 || allocBytes > SIZE_MAX - 63u || !cb->_device) return NO;
    const size_t sliceBytes = (allocBytes + 63u) & ~((size_t)63u);
    if (__builtin_expect(sliceBytes <= 4096u, 1)) {
        __unsafe_unretained NMV2TransientBO *fastChunk = nil;
        uint64_t fastOff = 0ULL;
        if (local && local->range.take(sliceBytes, fastOff)) {
            fastChunk = local->chunk;
        } else {
            os_unfair_lock_lock(&cb->_cbArenaLocalLock);
            if (cb->_cbDataLocalChunk && cb->_cbDataLocalCur + (uint64_t)sliceBytes <= cb->_cbDataLocalEnd) {
                fastChunk = cb->_cbDataLocalChunk;
                fastOff = cb->_cbDataLocalCur;
                uint64_t reserved = sliceBytes;
                if (local) {
                    local->chunk = fastChunk;
                    reserved = local->range.reserve(fastOff, cb->_cbDataLocalEnd - fastOff, sliceBytes);
                }
                cb->_cbDataLocalCur += reserved;
                cb->_dataArenaOffset += reserved;
            }
            os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        }
        if (__builtin_expect(fastChunk != nil, 1)) {
            uint8_t *dst = (uint8_t *)fastChunk->_res.cpu_ptr + fastOff;
            if (initBytes && byteLen > 0) {
                const size_t n = (byteLen < sliceBytes) ? byteLen : sliceBytes;
                memcpy(dst, initBytes, n);
                if (n < sliceBytes) {
                    memset(dst + n, 0, sliceBytes - n);
                }
            } else {
                memset(dst, 0, sliceBytes);
            }
            if (outChunk) *outChunk = fastChunk;
            if (outOffset) *outOffset = fastOff;
            return YES;
        }
    }
    return nm_v2_cb_data_arena_slice_slow(cb, initBytes, byteLen, sliceBytes, outChunk, outOffset);
}

static inline __attribute__((always_inline)) BOOL nm_v2_cb_desc_arena_slice_fast(
    __unsafe_unretained NMV2CommandBuffer *cb,
    size_t poolBytes,
    BOOL zeroInit,
    __unsafe_unretained NMV2TransientBO **outChunk,
    uint64_t *outOffset) {
    if (outChunk) *outChunk = nil;
    if (outOffset) *outOffset = 0ULL;
    if (!cb || poolBytes == 0 || poolBytes > SIZE_MAX - 63u) return NO;
    const size_t descAlign = nm_v2_desc_page_align_enabled() ? 4096u : 64u;
    if (poolBytes > SIZE_MAX - (descAlign - 1u)) return NO;
    const size_t sliceBytes = (poolBytes + (descAlign - 1u)) & ~(descAlign - 1u);
    if (__builtin_expect(!nm_v2_desc_page_align_enabled() && sliceBytes <= 4096u, 1)) {
        __unsafe_unretained NMV2TransientBO *fastChunk = nil;
        uint64_t fastOff = 0ULL;
        os_unfair_lock_lock(&cb->_cbArenaLocalLock);
        if (cb->_cbDescLocalChunk && cb->_cbDescLocalCur + (uint64_t)sliceBytes <= cb->_cbDescLocalEnd) {
            fastChunk = cb->_cbDescLocalChunk;
            fastOff = cb->_cbDescLocalCur;
            cb->_cbDescLocalCur += (uint64_t)sliceBytes;
            cb->_descArenaOffset += (uint64_t)sliceBytes;
        }
        os_unfair_lock_unlock(&cb->_cbArenaLocalLock);
        if (__builtin_expect(fastChunk != nil, 1)) {
            if (zeroInit) memset((uint8_t *)fastChunk->_res.cpu_ptr + fastOff, 0, poolBytes);
            if (outChunk) *outChunk = fastChunk;
            if (outOffset) *outOffset = fastOff;
            return YES;
        }
    }
    return nm_v2_cb_desc_arena_slice_slow(cb, poolBytes, sliceBytes, zeroInit, outChunk, outOffset);
}

static inline id<MTLSamplerState> nm_v2_sampler_with_lod(id<MTLSamplerState> sampler, float lodMin, float lodMax,
                                                  const float *lodBias) {
    if (!sampler) return nil;
    static Class sSamplerCls = nil;
    if (__builtin_expect(!sSamplerCls, 0)) sSamplerCls = [NMV2SamplerState class];
    if (__builtin_expect(object_getClass(sampler) != sSamplerCls, 0) &&
        ![(id)sampler isKindOfClass:sSamplerCls]) {
        return sampler;
    }
    NMV2SamplerState *src = (NMV2SamplerState *)sampler;
    if (!src->_hasParams) return sampler;
    NmA740SamplerDescParams sp = src->_params;
    const float bias = lodBias ? *lodBias : sp.lod_bias;
    if (nm_v2_f32_bits_eq(sp.lod_min_clamp, lodMin) &&
        nm_v2_f32_bits_eq(sp.lod_max_clamp, lodMax) &&
        nm_v2_f32_bits_eq(sp.lod_bias, bias)) {
        return sampler;
    }
    NMV2_LOCK_RAW(src->_lodCacheLock) {
        const uint32_t n = src->_lodCacheCount;
        for (uint32_t i = 0; i < n; ++i) {
            if (nm_v2_f32_bits_eq(src->_lodCacheMin[i], lodMin) &&
                nm_v2_f32_bits_eq(src->_lodCacheMax[i], lodMax) &&
                nm_v2_f32_bits_eq(src->_lodCacheBias[i], bias)) {
                return src->_lodCacheState[i];
            }
        }
    }
    sp.lod_min_clamp = lodMin;
    sp.lod_max_clamp = lodMax;
    sp.lod_bias = bias;
    NMV2SamplerState *o = [[NMV2SamplerState alloc] init];
    if (nm_v2_pack_sampler_descriptor(&sp, o->_a740Descriptor) != NM_EMIT_OK) return sampler;
    o->_device = src->_device;
    o->_params = sp;
    o->_hasParams = YES;
    o->_label = src->_label;
    NMV2_LOCK_RAW(src->_lodCacheLock) {
        const uint32_t n = src->_lodCacheCount;
        for (uint32_t i = 0; i < n; ++i) {
            if (nm_v2_f32_bits_eq(src->_lodCacheMin[i], lodMin) &&
                nm_v2_f32_bits_eq(src->_lodCacheMax[i], lodMax) &&
                nm_v2_f32_bits_eq(src->_lodCacheBias[i], bias)) {
                return src->_lodCacheState[i];
            }
        }
        const uint32_t slot = (n < kNMV2SamplerLodCacheSize)
                                  ? src->_lodCacheCount++
                                  : (src->_lodCacheNext++ & (kNMV2SamplerLodCacheSize - 1u));
        src->_lodCacheMin[slot] = lodMin;
        src->_lodCacheMax[slot] = lodMax;
        src->_lodCacheBias[slot] = bias;
        src->_lodCacheState[slot] = o;
    }
    return o;
}

static inline void nm_v2_sync_buffer_shadow_tex(NMV2Texture *tex) {
    if (!tex || !tex->_isBufferShadow || !tex->_parentBuffer) return;
    const uint8_t *srcBase = (const uint8_t *)tex->_parentBuffer->_res.cpu_ptr;
    uint8_t *dstBase = (uint8_t *)tex->_res.cpu_ptr;
    if (!srcBase || !dstBase) return;
    const size_t srcLen = (size_t)tex->_parentBuffer->_length;
    const size_t dstLen = (size_t)tex->_res.size_bytes;
    const size_t origBpr = (size_t)tex->_bufShadowOrigBpr;
    const size_t dstBpr = (size_t)tex->_bytesPerRow;
    const size_t h = (size_t)tex->_bufShadowHeight;
    const size_t lastRow = (size_t)tex->_bufShadowLastRowBytes;
    const size_t slices = tex->_bufShadowSlices ? (size_t)tex->_bufShadowSlices : 1u;
    const size_t baseOff = (size_t)tex->_bufferOffset;
    if (origBpr == 0 || dstBpr == 0 || h == 0 || lastRow == 0) return;
    for (size_t s = 0; s < slices; ++s) {
        const size_t sSrcOff = baseOff + s * (size_t)tex->_bufShadowSrcSliceStride;
        const size_t sDstOff = s * (size_t)tex->_bufShadowDstSliceStride;
        for (size_t y = 0; y < h; ++y) {
            const size_t rowCopy = (y + 1u < h) ? origBpr : lastRow;
            const size_t rSrc = sSrcOff + y * origBpr;
            const size_t rDst = sDstOff + y * dstBpr;
            if (rSrc + rowCopy > srcLen || rDst + rowCopy > dstLen) break;
            memcpy(dstBase + rDst, srcBase + rSrc, rowCopy);
        }
    }
    NmV2Device *dev = nm_v2_dev_ptr(tex->_device, tex->_backendBox);
    if (dev && tex->_res.token_id != 0) {
        nm_v2_resource_mark_cpu_written(dev, tex->_res.token_id, tex->_res.token_generation,
                                        tex->_res.token_kind, tex->_res.token_flags);
    }
}

static inline uint32_t nm_v2_a830_color_layouts_for(id device) {
    NMV2DeviceState *st = nm_v2_state(device);
    return st ? st->_a830ColorLayouts : 0u;
}

static inline uint16_t nm_v2_heap_color_layout_for_desc(MTLTextureDescriptor *desc,
                                                        uint16_t fmt,
                                                        NSUInteger sampleCount,
                                                        NSUInteger mips,
                                                        BOOL is3D,
                                                        NSUInteger slices,
                                                        uint32_t chip_id,
                                                        uint32_t a830Layouts) {
    const NMV2RuntimeConfig *cfg = nm_v2_cfg();
    const BOOL sDisableHeapTiled = cfg->disable_heap_tiled ? YES : NO;
    const BOOL sDisableHeapUbwc = (cfg->disable_heap_ubwc || cfg->disable_ubwc) ? YES : NO;
    const BOOL sDisableHeapStorageUbwc = cfg->disable_heap_storage_ubwc ? YES : NO;
    const BOOL sDisableHeapCsOnlyUbwc = cfg->disable_heap_cs_only_ubwc ? YES : NO;
    if (sDisableHeapTiled || is3D || mips != 1 || slices != 1 || sampleCount != 1) {
        return NM_LAYOUT_LINEAR;
    }
    const BOOL sharedRtAllowed =
        nm_v2_a840_shared_ubwc_enabled(chip_id) &&
        desc.storageMode == MTLStorageModeShared &&
        (desc.usage & MTLTextureUsagePixelFormatView) == 0 &&
        (desc.usage & MTLTextureUsageRenderTarget) != 0;
    if ((desc.textureType != MTLTextureType2D &&
         desc.textureType != MTLTextureType2DMultisample &&
         !(desc.textureType == MTLTextureType2DArray && slices == 1) &&
         !(desc.textureType == MTLTextureType2DMultisampleArray && slices == 1)) ||
        ((desc.storageMode != MTLStorageModePrivate && desc.storageMode != MTLStorageModeMemoryless) &&
         !sharedRtAllowed) ||
        desc.width < 16 || desc.height < 16 ||
        nm_v2_is_bc_format(fmt) != 0u) {
        return NM_LAYOUT_LINEAR;
    }
    const MTLTextureUsage usage = desc.usage;
    const BOOL isRt = (usage & MTLTextureUsageRenderTarget) != 0;
    const BOOL isStorage = (usage & MTLTextureUsageShaderWrite) != 0;
    // NM_A840_UBWC_TEX: sampled-only Private heap textures take UBWC on gen8 (the A740 path
    // gives them UBWC; Mesa tu_image.cc:379-389 keeps sampled UBWC, storage gated on
    // supports_uav_ubwc which the A840 chain has, freedreno_devices.py:892 via a7xx_gen3).
    const BOOL isSampledOnly = !isRt && !isStorage &&
        (usage == MTLTextureUsageUnknown || (usage & MTLTextureUsageShaderRead) != 0);
    const BOOL wantSampledUbwc = isSampledOnly && nm_v2_a840_ubwc_tex_enabled(chip_id) &&
                                 nm_v2_chip_uses_ubwc4(chip_id);
    if (usage != MTLTextureUsageUnknown && !isRt && !isStorage && !wantSampledUbwc) {
        return NM_LAYOUT_LINEAR;
    }
    // A830 (gen1) color heap layouts follow the same device policy as owned textures:
    // WindowServer has all bits off (linear); other processes may opt in via a830-direct.
    const BOOL isA830 = chip_id == NM_ADRENO830_CHIP_ID || chip_id == NM_ADRENO830_CHIP_ID_KGSL;
    const BOOL a830Ubwc = isA830 && (a830Layouts & NM_V2_A830_UBWC_COLOR) != 0;
    const BOOL a830Tiled = isA830 && (a830Layouts & NM_V2_A830_TILED_COLOR) != 0;
    const BOOL ubwcChipOk = nm_v2_chip_uses_ubwc4(chip_id) || a830Ubwc;
    // v134/v134b/v135: Enable Adreno 750 UBWC 4.0 lossless bandwidth compression for MTLHeap
    // render targets (usage=0x5/0x7) AND compute-only storage textures (usage=0x3, guarded by
    // NATIVE_METAL_DISABLE_HEAP_CS_ONLY_UBWC=1).
    const BOOL wantUbwc =
        ubwcChipOk && !sDisableHeapUbwc &&
        ((isRt && (!isStorage || !sDisableHeapStorageUbwc)) ||
         (!isRt && isStorage && !sDisableHeapCsOnlyUbwc) ||
         wantSampledUbwc);
    if (wantUbwc) {
        NmA740Ubwc4Layout ubwc{};
        if (nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height,
                                         fmt, 1u, 1u, 1u, &ubwc) == NM_EMIT_OK) {
            return NM_LAYOUT_UBWC_4;
        }
    }
    if (isA830 && !a830Tiled) {
        return NM_LAYOUT_LINEAR;
    }
    NmA740Tiled63Layout tiled{};
    if (nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height,
                                       fmt, 1u, 1u, &tiled) == NM_EMIT_OK) {
        return NM_LAYOUT_TILED_6_3;
    }
    return NM_LAYOUT_LINEAR;
}


static inline void nm_v2_append_texture_accesses(std::vector<NMV2CmdPhysAccess> &out,
                                                 NMV2Texture *tex,
                                                 BOOL isWrite) {
    if (!tex) return;
    if (tex->_isBufferShadow) {
        nm_v2_sync_buffer_shadow_tex(tex);
    }
    const BOOL hasIos = __builtin_expect(tex->_hasIosurfaceBacking, 0);
    const BOOL syncDirect = (hasIos && isWrite) && nm_v2_is_ws_linear_iosurface_write(tex);
    // Plane 0 (shadow OR direct)
    if (hasIos && tex->_iosurfaceShadowRoot) {
        out.push_back(NMV2CmdPhysAccess{
            tex->_iosurfaceShadowRoot, tex->_iosurfaceShadowRoot->_physRange, NmV2ResourceInfo{}, isWrite});
    } else {
        NMV2PhysRange pr{};
        if (nm_v2_texture_effective_phys_range(tex, &pr)) {
            out.push_back(NMV2CmdPhysAccess{nil, pr, tex->_res, isWrite, syncDirect});
        }
    }
    // Plane 1 (bi-planar YCbCr: shadow OR direct, #510 P2 #17)
    if (hasIos && tex->_plane1ShadowRoot) {
        out.push_back(NMV2CmdPhysAccess{
            tex->_plane1ShadowRoot, tex->_plane1ShadowRoot->_physRange, NmV2ResourceInfo{}, isWrite});
    } else if (tex->_plane1Res.token_id != 0) {
        NMV2PhysRange p1Pr{};
        if (nm_v2_texture_effective_plane1_phys_range(tex, &p1Pr)) {
            out.push_back(NMV2CmdPhysAccess{nil, p1Pr, tex->_plane1Res, isWrite, syncDirect});
        }
    }
}

@interface NMV2RenderCommandEncoder : NMV2Object <MTLRenderCommandEncoder> {
@public
    NMV2RenderBytes _renderBytes;
    NMV2CommandBuffer *_cmdBuf;
    NMV2RenderPipelineState *_pipeline;
    NMV2RenderPipelineState *_requestedPipeline;
    uint64_t _xrFragmentSlots;
    NMV2DepthStencilState *_depthStencil;
    // All objects stored in these slot arrays are retained by `_cmdBuf->_retainedObjects`
    // for the full command-buffer lifetime; `__unsafe_unretained` avoids 476 ARC store/release
    // operations per render pass (inspired by ios-on-switch-lmao RenderEncoder slimming).
    __unsafe_unretained NMV2Texture *_colorAttachments[8];
    __unsafe_unretained NMV2Texture *_resolveAttachments[8];
    __unsafe_unretained NMV2Texture *_depthAttachment;
    __unsafe_unretained NMV2Texture *_stencilAttachment;
    NMV2SingleSampleResolveCopy _singleSampleResolveCopies[10];
    uint32_t _singleSampleResolveCount;
    NMV2RenderSlotTable *_slots;
    BOOL _ownsSlots;
    uint32_t _viewportCount;
    uint32_t _scissorCount;
    BOOL _viewportScissorDirty;
    uint32_t _renderWidth;
    uint32_t _renderHeight;
    uint32_t _cullMode;
    uint32_t _frontFacingCw;
    uint32_t _fillMode;
    float _lineWidth;
    float _pointSize;
    uint32_t _sampleMask;
    float _sampleCoverage;
    BOOL _sampleCoverageInvert;
    uint64_t _encPipeFastKeys[8];
    uint32_t _encPipeFastKeyCount;
    void *_encPipeFastBatch;
    uint8_t _stencilFrontRef;
    uint8_t _stencilBackRef;
    float _blendColor[4];
    BOOL _blendColorDirty;
    float _depthBias;
    float _depthSlopeScale;
    float _depthBiasClamp;
    uint32_t _depthClipClamp;
    BOOL _depthBiasDirty;
    BOOL _passOpenGLModeEnabled;
    BOOL _viewportTransformEnabled;
    BOOL _pipelineStateDirty;
    BOOL _depthStencilDirty;
    BOOL _vertexBuffersDirty;
    BOOL _vsBindlessDirty;
    BOOL _fsBindlessDirty;
    BOOL _hasEmittedVsBindless;
    BOOL _hasEmittedFsBindless;
    BOOL _tier2HeapsBound;
    BOOL _inGmemPreloadDraw;
    __unsafe_unretained NMV2RenderPipelineState *_lastVsBindlessPso;
    __unsafe_unretained NMV2RenderPipelineState *_lastFsBindlessPso;
    std::vector<NMV2CmdPhysAccess> _scratchPhysAcc;
    uint32_t _vsBufMask;
    uint32_t _vsDirtyBufMask;
    NMV2SavedPassBegin _savedPass;
    __unsafe_unretained NMV2Buffer *_tessFactorBuffer;
    NSUInteger _tessFactorOffset;
    NSUInteger _tessFactorInstanceStride;
    float _tessFactorScale;
    uint32_t _vsStrideMask;
    uint32_t _vsVftMask;
    uint32_t _fsBufMask;
    // Encoder-local immutable slices. Writable setBytes bindings already
    // copy out to standalone BOs before dispatching GPU writes.
    struct SliceCache {
        struct Entry {
            NMV2TransientBO *bo;
            uint64_t offset;
            size_t length;
            uint64_t slotMask[4];
            bool sparse;
            uint64_t prefix;
        } entries[4]{};
        unsigned next = 0;

        bool lookup(const void *data, size_t length,
                    __unsafe_unretained NMV2TransientBO **bo, uint64_t *offset) const {
            const auto key = nm_slice_prefix(data, length);
            for (const auto &e : entries) {
                if (e.prefix == key && !e.sparse && e.length == length && e.bo &&
                    !memcmp((const uint8_t *)e.bo->_res.cpu_ptr + e.offset, data, length)) {
                    *bo = e.bo;
                    *offset = e.offset;
                    return true;
                }
            }
            return false;
        }
        static inline uint64_t sparseKey(const void *data, const uint64_t mask[4]) {
            // Hash the first 16 bytes (VA + header) of every active slot in L1 stack scratch.
            // Avoids nm_slice_prefix() returning 0 whenever slot 0 is unbound (which forced 4
            // GPU-arena memcmps on every single draw!).
            uint64_t h = 0x9E3779B97F4A7C15ULL ^ mask[0] ^ (mask[1] * 0xBF58476D1CE4E5B9ULL) ^
                         (mask[2] * 0x94D049BB133111EBULL) ^ (mask[3] * 0x517CC1B727220A95ULL);
            const uint8_t *base = (const uint8_t *)data;
            for (uint32_t w = 0u; w < 4u; ++w) {
                uint64_t bits = mask[w];
                while (bits != 0ULL) {
                    const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                    bits &= (bits - 1ULL);
                    const uint64_t *p = (const uint64_t *)(base + (size_t)((w << 6u) | b) * (size_t)NM_A740_BINDLESS_DESC_BYTES);
                    h ^= p[0] + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2);
                    h ^= p[1] + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2);
                }
            }
            return h;
        }
        bool lookupMaskedWithKey(const void *data, size_t length, const uint64_t mask[4],
                                 uint64_t key,
                                 __unsafe_unretained NMV2TransientBO **bo, uint64_t *offset) const {
            const uint8_t *src = (const uint8_t *)data;
            for (unsigned i = 0u; i < 4u; ++i) {
                const auto &e = entries[(next + 3u - i) & 3u];
                if (e.prefix != key || !e.sparse || e.length != length || !e.bo ||
                    memcmp(e.slotMask, mask, sizeof(e.slotMask)) != 0) {
                    continue;
                }
                const uint8_t *dst = (const uint8_t *)e.bo->_res.cpu_ptr + e.offset;
                bool match = true;
                for (uint32_t w = 0u; w < 4u && match; ++w) {
                    uint64_t bits = mask[w];
                    while (bits != 0ULL) {
                        const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                        bits &= (bits - 1ULL);
                        const size_t off = (size_t)((w << 6u) | b) * (size_t)NM_A740_BINDLESS_DESC_BYTES;
                        if (memcmp(dst + off, src + off, NM_A740_BINDLESS_DESC_BYTES) != 0) {
                            match = false;
                            break;
                        }
                    }
                }
                if (match) {
                    *bo = e.bo;
                    *offset = e.offset;
                    return true;
                }
            }
            return false;
        }
        bool lookupMasked(const void *data, size_t length, const uint64_t mask[4],
                          __unsafe_unretained NMV2TransientBO **bo, uint64_t *offset) const {
            return lookupMaskedWithKey(data, length, mask, sparseKey(data, mask), bo, offset);
        }
        void remember(const void *data, NMV2TransientBO *bo, uint64_t offset, size_t length) {
            entries[next] = {bo, offset, length, {}, false, nm_slice_prefix(data, length)};
            next = (next + 1u) & 3u;
        }
        void rememberMaskedWithKey(NMV2TransientBO *bo, uint64_t offset, size_t length,
                                   const uint64_t mask[4], uint64_t key) {
            entries[next] = {bo, offset, length, {mask[0], mask[1], mask[2], mask[3]}, true, key};
            next = (next + 1u) & 3u;
        }
        void rememberMasked(const void *data, NMV2TransientBO *bo, uint64_t offset, size_t length, const uint64_t mask[4]) {
            rememberMaskedWithKey(bo, offset, length, mask, sparseKey(data, mask));
        }
    } _fragmentDataCache, _tableCache[2];
    uint32_t _fsDirtyBufMask;
    uint32_t _fsVftMask;
    uint64_t _vsTexMaskLo;
    uint64_t _vsTexMaskHi;
    uint64_t _fsTexMaskLo;
    uint64_t _fsTexMaskHi;
    uint16_t _vsSampMask;
    uint16_t _fsSampMask;
    BOOL _primitiveRestartEnabled;
    BOOL _hasCustomPrimitiveRestartIndex;
    uint32_t _primitiveRestartIndex;
    uint32_t _msaaDrawStart;
    BOOL _hasDrawnInPass;
    BOOL _ended;
    // nm03 P0-4 (Switch UseMemo): Direct-mapped per-encoder useResource: deduplication cache
    // (strictly for non-faultable owned resources; keyed by ptr + token_id/gen + plane1 token_id/gen).
    struct {
        uintptr_t ptr;
        uint64_t tokenId;
        uint64_t plane1TokenId;
        uint32_t tokenGen;
        uint32_t plane1TokenGen;
        uint32_t usageBits;
    } _useMemo[32];
    // R14-2 + M5-1 (P0-4): Unified 64-slot batch buffer for consecutive pure direct or indexed draws.
    union {
        NmV2DrawIndexedItem indexed[64];
        NmV2DrawDirectItem direct[64];
    } _pendingDraws;
    NmV2ShaderUboBinding _pendingDrawUniform;
    uint64_t _pendingDrawUboSliceSize;
    uint64_t _pendingDrawOffsets[64];
    uint32_t _pendingDrawCount;
    BOOL _pendingDrawIsDirect;
    __unsafe_unretained NMV2Buffer *_lastPendingDrawIb;
    __unsafe_unretained NMV2Buffer *_lastRecordedReadIb;
    uint64_t _lastRecordedReadIbOff;
    uint64_t _lastRecordedReadIbEnd;
    __unsafe_unretained NMV2Buffer *_visibilityResultBuffer; // retained in _cmdBuf->_retainedObjects
    MTLVisibilityResultMode _visibilityMode;
    NSUInteger _visibilityOffset;
}
@property(copy, nullable) NSString *label;
- (BOOL)_flushPendingDraws;
- (void)_flushViewportsAndScissors;
- (void)_resetSubEncoderState;
@end

#include "IndirectCommandBuffer.h"

#pragma clang diagnostic pop
