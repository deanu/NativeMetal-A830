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
