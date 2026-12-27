// SPDX-License-Identifier: MIT
#pragma once
#include "../include/air_to_nir/air_cache_cabi.h"
#include <span>
#include <vector>
#include <cstring>

namespace nm::service {
// A stage awaiting linked functions is not a failed service call. Preserve
// the typed result even if Metal wraps or localizes plugin diagnostics.
inline std::vector<uint8_t> deferred(const NmAirCacheKey &key) {
    std::vector<uint8_t> result{'N', 'M', 'D', 1};
    result.insert(result.end(), key.bytes, key.bytes + sizeof key.bytes);
    return result;
}
inline bool isDeferred(const NmAirCacheKey &key, std::span<const uint8_t> bytes) {
    return bytes.size() == 4 + sizeof key.bytes && !std::memcmp(bytes.data(), "NMD\1", 4) &&
           !std::memcmp(bytes.data() + 4, key.bytes, sizeof key.bytes);
}

bool pack(const NmAirCacheKey &, const NmAirCompiledShader &, std::vector<uint8_t> &);
bool unpack(uint32_t, const NmAirCacheKey &, std::span<const uint8_t>, NmAirCompiledShader &);
}
