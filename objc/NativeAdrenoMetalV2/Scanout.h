// SPDX-License-Identifier: MIT
#pragma once
#include "pm4_a740/ubwc_a740.h"

enum class ScanoutView { Rows, Ubwc, Incompatible };

// Match SurfacePixels.h before considering the Metal view. A smaller view cannot
// turn the flag plane into row-major pixels or change the metadata pitch.
inline ScanoutView scanoutView(uint64_t width, uint64_t height, uint64_t planeOffset, uint64_t available,
                               uint64_t importOffset, uint64_t viewWidth, uint64_t viewHeight, uint16_t format,
                               NmA740Ubwc4Layout &layout) {
    if (width < 64 || (planeOffset & 4095)) return ScanoutView::Rows;
    if (width > UINT32_MAX || height > UINT32_MAX ||
        nm_a740_compute_ubwc4_layout(uint32_t(width), uint32_t(height), NM_FMT_BGRA8_UNORM,
                                     1, 1, 1, &layout) != NM_EMIT_OK)
        return ScanoutView::Incompatible;
    if (layout.total_bo_bytes > available) return ScanoutView::Rows;
    if (width != viewWidth || height != viewHeight || (importOffset & 4095)) return ScanoutView::Incompatible;
    switch (format) {
        case NM_FMT_BGRA8_UNORM:
        case NM_FMT_BGRA8_UNORM_SRGB:
        case NM_FMT_RGBA8_UNORM:
        case NM_FMT_RGBA8_UNORM_SRGB:
        case NM_FMT_BGR10A2_UNORM:
        case NM_FMT_RGB10A2_UNORM:
            return ScanoutView::Ubwc;
        default:
            return ScanoutView::Incompatible;
    }
}
