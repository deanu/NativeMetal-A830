// SPDX-License-Identifier: MIT
#pragma once
#include <cstdint>

// One encoder consumes this range. The CB owns the underlying BO.
struct NmRenderByteRange {
    uint64_t next = 0, end = 0;
    bool take(uint64_t size, uint64_t &offset) {
        if (!size || size > end - next) return false;
        offset = next;
        next += size;
        return true;
    }
    // Called under the CB arena lock, only after checking available >= size.
    uint64_t reserve(uint64_t start, uint64_t available, uint64_t size) {
        const uint64_t span = size <= 256 && available >= 512 ? 512 : size;
        next = start + size;
        end = start + span;
        return span;
    }
};
