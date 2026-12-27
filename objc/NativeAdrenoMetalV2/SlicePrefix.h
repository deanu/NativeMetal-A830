// SPDX-License-Identifier: MIT
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

// Reject misses before reading mapped GPU storage. A match still needs
// the full comparison. Sparse scratch has undefined bytes outside its mask.
inline uint64_t nm_slice_prefix(const void *data, size_t length, const uint64_t *mask = nullptr) {
    uint64_t key = 0;
    if (mask && !(mask[0] & 1)) return 0;
    if (length) memcpy(&key, data, length < sizeof(key) ? length : sizeof(key));
    return key;
}
