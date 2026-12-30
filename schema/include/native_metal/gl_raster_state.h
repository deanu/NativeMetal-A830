// SPDX-License-Identifier: MIT
// gl_raster_state.h — OpenGL rasterization state helpers (line width, point size,
// sample mask, sample coverage) packed into NmRenderPipelineExt2Payload.reserved0/1
// with zero-initialized default compatibility (0 => lineWidth=1.0, pointSize=1.0,
// sampleMask=0xFFFF).

#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

// Adreno GRAS_SU_CNTL.LINEHALFWIDTH is 8-bit 6.2 unsigned fixed-point (max half-width 63.75 px,
// max full width 127.5 px). Expose 64.0 px to OpenGL via -[MTLDeviceSPI maxLineWidth].
#define NM_GL_MAX_LINE_WIDTH            64.0f
#define NM_GL_HW_MAX_LINE_WIDTH         127.5f
#define NM_GL_MIN_LINE_WIDTH            0.5f
#define NM_GL_MIN_POINT_SIZE            0.0625f
#define NM_GL_MAX_POINT_SIZE            4092.0f

// Bit layout of NmRenderPipelineExt2Payload.reserved0 (`gl_raster_packed`):
//   bits  0..15 : sample_mask ^ 0xFFFFu (0 => default 0xFFFF)
//   bits 16..23 : line_half_width in 6.2 fixed-point quarter-pixels (0 => default 0.5f)
//   bit  24     : NM_GL_RASTER_FLAG_HAS_POINT_SIZE (0 => default 1.0f; 1 => reserved1 is float bits)
#define NM_GL_RASTER_SAMPLE_MASK_MASK   0x0000FFFFu
#define NM_GL_RASTER_LINE_HW_SHIFT      16u
#define NM_GL_RASTER_LINE_HW_MASK       0x00FF0000u
#define NM_GL_RASTER_FLAG_HAS_PT_SIZE   (1u << 24)

static inline float nm_gl_clamp_line_width(float width) {
    if (!(width > NM_GL_MIN_LINE_WIDTH)) return NM_GL_MIN_LINE_WIDTH;
    if (width > NM_GL_HW_MAX_LINE_WIDTH) return NM_GL_HW_MAX_LINE_WIDTH;
    return width;
}

static inline uint32_t nm_gl_line_half_width_q(float width) {
    const float clamped = nm_gl_clamp_line_width(width);
    // half-width = clamped * 0.5f; 6.2 fixed-point quarter-pixels = half-width * 4.0f = clamped * 2.0f.
    int32_t q = (int32_t)(clamped * 2.0f + 0.5f);
    if (q < 1) q = 1;
    if (q > 255) q = 255;
    return (uint32_t)q;
}

static inline float nm_gl_clamp_point_size(float size) {
    if (!(size > NM_GL_MIN_POINT_SIZE)) return NM_GL_MIN_POINT_SIZE;
    if (size > NM_GL_MAX_POINT_SIZE) return NM_GL_MAX_POINT_SIZE;
    return size;
}

static inline uint32_t nm_gl_coverage_to_mask(float coverage, bool invert, uint32_t sample_count) {
    uint32_t sc = sample_count;
    if (sc == 0u) sc = 1u;
    if (sc > 16u) sc = 16u;
    const uint32_t full = (sc == 16u) ? 0xFFFFu : ((1u << sc) - 1u);
    float c = coverage;
    if (c != c) {
        c = 1.0f; // NaN -> full coverage
    } else if (c < 0.0f) {
        c = 0.0f;
    } else if (c > 1.0f) {
        c = 1.0f;
    }
    uint32_t n = (uint32_t)(c * (float)sc + 0.5f);
    if (n > sc) n = sc;
    uint32_t mask = (n == 0u) ? 0u : ((n >= sc) ? full : ((1u << n) - 1u));
    if (invert) {
        mask = (~mask) & full;
    }
    return mask;
}

static inline uint32_t nm_gl_effective_sample_mask(uint32_t sample_mask,
                                                   float coverage,
                                                   bool invert,
                                                   uint32_t sample_count) {
    const uint32_t m = sample_mask & 0xFFFFu;
    if (!invert && (coverage >= 1.0f || coverage != coverage)) {
        return m;
    }
    return m & nm_gl_coverage_to_mask(coverage, invert, sample_count);
}

static inline uint32_t nm_gl_pack_raster_state(float line_width,
                                               float point_size,
                                               uint32_t effective_sample_mask,
                                               uint32_t *out_point_size_bits) {
    const uint32_t mask16 = effective_sample_mask & 0xFFFFu;
    const float lw = nm_gl_clamp_line_width(line_width);
    const float ps = nm_gl_clamp_point_size(point_size);
    const uint32_t q = nm_gl_line_half_width_q(lw);
    const bool custom_line = (q != 2u); // 2 quarter-pixels == 0.5f half-width (line width 1.0)
    const bool custom_pt = (ps != 1.0f);
    uint32_t packed = (mask16 ^ 0xFFFFu) & NM_GL_RASTER_SAMPLE_MASK_MASK;
    if (custom_line) {
        packed |= (q & 0xFFu) << NM_GL_RASTER_LINE_HW_SHIFT;
    }
    uint32_t pt_bits = 0u;
    if (custom_pt) {
        packed |= NM_GL_RASTER_FLAG_HAS_PT_SIZE;
        memcpy(&pt_bits, &ps, sizeof(pt_bits));
    }
    if (out_point_size_bits) {
        *out_point_size_bits = pt_bits;
    }
    return packed;
}

static inline uint32_t nm_gl_unpack_sample_mask(uint32_t packed) {
    return ((packed & NM_GL_RASTER_SAMPLE_MASK_MASK) ^ 0xFFFFu) & 0xFFFFu;
}

static inline float nm_gl_unpack_line_half_width(uint32_t packed) {
    const uint32_t q = (packed & NM_GL_RASTER_LINE_HW_MASK) >> NM_GL_RASTER_LINE_HW_SHIFT;
    return (q == 0u) ? 0.5f : ((float)q * 0.25f);
}

static inline float nm_gl_unpack_point_size(uint32_t packed, uint32_t point_size_bits) {
    if ((packed & NM_GL_RASTER_FLAG_HAS_PT_SIZE) == 0u) {
        return 1.0f;
    }
    float ps = 1.0f;
    memcpy(&ps, &point_size_bits, sizeof(ps));
    return nm_gl_clamp_point_size(ps);
}

#ifdef __cplusplus
}
#endif
