// SPDX-License-Identifier: MIT
#pragma once
#include "../include/air_to_nir/air_cache_cabi.h"
#include <span>
#include <vector>

namespace nm::service {
bool pack(const NmAirCacheKey &, const NmAirCompiledShader &, std::vector<uint8_t> &);
bool unpack(uint32_t, const NmAirCacheKey &, std::span<const uint8_t>, NmAirCompiledShader &);
}
