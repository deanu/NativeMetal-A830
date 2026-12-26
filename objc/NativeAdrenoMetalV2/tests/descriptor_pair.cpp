// SPDX-License-Identifier: MIT
#include "../DescriptorPair.h"
#include <cassert>
#include <cstdio>
#include <set>
#include "pm4_a740/descriptors_a740.h"

int main() {
    constexpr size_t bytes = (NM_A740_SLOT_INLINE_SAMP_BASE + 1) * NM_A740_BINDLESS_DESC_BYTES;
    for (int passes : {1, 6, 30}) {
        NMV2DescriptorPair pair{};
        size_t cursor = 0;
        int allocations = 0;
        std::set<size_t> seen;
        for (int i = 0; i < passes; ++i) {
            size_t n = pair.request(bytes, 512 * 1024);
            size_t offset = n ? cursor : pair.offset;
            assert(seen.insert(offset).second);
            if (n > bytes) {
                pair.offset = cursor + bytes;
                pair.available = bytes;
            }
            allocations += n != 0;
            cursor += n;
            assert(offset + bytes <= cursor);
        }
        assert(cursor == bytes * passes);
        assert(allocations == (passes == 1 ? 1 : passes / 2 + 1));
        printf("passes=%d shared reservations=%d bytes=%zu\n", passes, allocations, cursor);
    }
    NMV2DescriptorPair pair{};
    for (int i = 0; i < 10; ++i) assert(pair.request(bytes, bytes) == bytes);
    pair.available = bytes;
    assert(pair.request(bytes + 64, 512 * 1024) == bytes + 64);
    assert(pair.request(bytes, 512 * 1024) == 0);
}
