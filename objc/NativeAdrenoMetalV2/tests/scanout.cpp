// SPDX-License-Identifier: MIT
#include "../Scanout.h"
#include <initializer_list>
#include <cassert>

constexpr uint64_t flags = 256 * 608;
constexpr uint64_t size = flags + 13568 * 2400;

int main() {
    NmA740Ubwc4Layout u{};
    auto view = [&](uint64_t w, uint64_t h, uint16_t fmt, uint64_t offset = 0, uint64_t bytes = size) {
        return scanoutView(3392, 2400, 0, bytes, offset, w, h, fmt, u);
    };
    for (auto fmt : {NM_FMT_BGRA8_UNORM, NM_FMT_BGRA8_UNORM_SRGB, NM_FMT_RGBA8_UNORM,
                     NM_FMT_RGBA8_UNORM_SRGB, NM_FMT_BGR10A2_UNORM, NM_FMT_RGB10A2_UNORM}) {
        assert(view(3392, 2400, fmt, 4096) == ScanoutView::Ubwc);
        assert(u.pixel_pitch == 13568 && u.pixel_offset == flags && u.total_bo_bytes == size);
        NmA740Ubwc4Layout actual{};
        assert(nm_a740_compute_ubwc4_layout(3392, 2400, fmt, 1, 1, 1, &actual) == NM_EMIT_OK);
        assert(actual.total_bo_bytes == size && actual.pixel_offset == flags && actual.pixel_pitch == 13568);
    }
    assert(view(3391, 2400, NM_FMT_BGRA8_UNORM) == ScanoutView::Incompatible);
    assert(view(3392, 2399, NM_FMT_BGRA8_UNORM) == ScanoutView::Incompatible);
    assert(view(3392, 2400, NM_FMT_R8_UNORM) == ScanoutView::Incompatible);
    assert(view(3392, 2400, NM_FMT_BGRA8_UNORM, 64) == ScanoutView::Incompatible);
    assert(view(3392, 2400, NM_FMT_BGRA8_UNORM, 0, size - 1) == ScanoutView::Rows);
    assert(scanoutView(63, 2400, 0, size, 0, 63, 2400, NM_FMT_BGRA8_UNORM, u) == ScanoutView::Rows);
    assert(scanoutView(3392, 2400, 64, size, 64, 3392, 2400, NM_FMT_BGRA8_UNORM, u) == ScanoutView::Rows);
}
