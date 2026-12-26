// SPDX-License-Identifier: MIT
#pragma once
#include <stddef.h>
#include <stdint.h>

// A fragment table reaching an inline sampler exceeds the small arena's
// 4 KiB limit. After two equal requests reserve one additional slice.
// The caller holds the CB arena lock and retains each backing BO.
struct NMV2DescriptorPair {
    size_t last = 0, available = 0;
    uint64_t offset = 0;
    bool repeat = false;

    size_t request(size_t bytes, size_t capacity) {
        const bool same = last == bytes;
        last = bytes;
        const bool pair = same && repeat && bytes <= capacity / 2;
        repeat = same;
        if (available == bytes) {
            available = 0;
            return 0;
        }
        return pair ? 2 * bytes : bytes;
    }
};
