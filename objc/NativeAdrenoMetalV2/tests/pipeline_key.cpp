// SPDX-License-Identifier: MIT
// Linux proxy for the key + lookup only. Link with libnative_metal_v2_ffi.a.
// Both paths use the same map instead of Foundation. No Metal timings here.
#include "../PipelineKey.h"
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <string>
#include <unordered_map>
#include <vector>

extern "C" int32_t nm_v2_pipeline_cache_key_digest_ex(const char *, uint32_t, const uint8_t *,
    const uint8_t *, const uint16_t *, uint32_t, uint32_t, const uint8_t *, uint32_t,
    const uint8_t *, const uint8_t *, uint64_t, uint32_t, uint8_t *);

static std::string key(const NMV2RenderKey &k) {
    return {reinterpret_cast<const char *>(&k), k.size()};
}

int main() {
    NMV2RenderKey k{};
    k.vs = 1;
    k.samples = 1;
    k.colors[0].format = 80;
    const auto base = key(k);
    auto changed = [&](auto change) {
        auto other = k;
        change(other);
        assert(key(other) != base);
    };
    changed([](auto &v){ v.fs++; });
    changed([](auto &v){ v.samples = 4; });
    changed([](auto &v){ v.colors[7].format = 553; });
    changed([](auto &v){ v.colors[0].dstAlpha++; });
    changed([](auto &v){ v.colors[0].blend++; });
    changed([](auto &v){ v.packed = 1; });
    changed([](auto &v){ v.words = 1ULL << 63; });
    changed([](auto &v){ v.srgb = 1; });
    auto a = k;
    a.hasVertexDescriptor = 1;
    auto b = a;
    b.vertex[30].rate = 2;
    assert(key(a) != key(b) && key(a) != base);

    for (bool fast : {false, true}) {
        auto make = [&](unsigned seed) {
            k.fs = seed + 2;
            if (fast) return key(k);
            uint8_t hash[32]{}, fc[32]{}, digest[16]{};
            fc[0] = seed;
            uint16_t formats[10]{80};
            int rc = nm_v2_pipeline_cache_key_digest_ex("air-to-nir-v33", 2, hash, fc,
                formats, 10, 1, nullptr, 0, hash, hash, 0x144050000ULL, 0, digest);
            assert(rc == 0);
            return std::string(reinterpret_cast<char *>(digest), sizeof(digest));
        };
        std::unordered_map<std::string, unsigned> cache;
        for (unsigned i = 0; i < 20; ++i) cache.emplace(make(i), i);
        using Clock = std::chrono::steady_clock;
        std::vector<double> ns;
        for (unsigned i = 0; i < 20000; ++i) {
            auto start = Clock::now();
            auto value = cache.at(make(i % 20));
            auto end = Clock::now();
            assert(value == i % 20);
            ns.push_back(std::chrono::duration<double, std::nano>(end - start).count());
        }
        std::sort(ns.begin(), ns.end());
        printf("%s hits=20000 p50=%.0f ns p95=%.0f ns\n", fast ? "serial" : "digest", ns[10000], ns[19000]);
    }
}
