// SPDX-License-Identifier: MIT
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>

// Caller validates both spans and uses a separate staging buffer.
inline void nmCopyStageRows(uint8_t *dst, size_t dstPitch, const uint8_t *src,
                            size_t srcPitch, size_t bytes, size_t rows) {
    if (bytes == srcPitch && bytes == dstPitch) {
        std::memcpy(dst, src, bytes * rows);
        return;
    }
    for (size_t y = 0; y < rows; ++y)
        std::memcpy(dst + y * dstPitch, src + y * srcPitch, bytes);
}

// One exclusive idle view per transfer direction. Caller serializes access
// and drains outside the lock (releasing a view can re-enter the allocator).
template<class Buffer>
struct NmStageSlot {
    Buffer idle{};
    size_t size = 0;
    Buffer take(size_t bytes) {
        if (bytes != size) return {};
        Buffer result = idle;
        idle = Buffer{};
        size = 0;
        return result;
    }
    bool put(Buffer view, size_t bytes, size_t limit, uint64_t epoch, uint64_t current,
             bool completed) {
        if (!completed || !view || idle || !bytes || bytes > limit || epoch != current) return false;
        idle = view;
        size = bytes;
        return true;
    }
};
