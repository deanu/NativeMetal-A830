// SPDX-License-Identifier: MIT
#include "../TransferRows.h"
#include <cassert>
#include <initializer_list>

int main() {
    NmStageSlot<int> slot;
    constexpr size_t n = 256 * 50, limit = 65536;
    assert(!slot.put(1, n, limit, 1, 1, false));
    assert(!slot.put(1, n, limit, 1, 2, true));
    assert(!slot.put(1, limit+1, limit, 2, 2, true));
    assert(slot.put(1, n, limit, 2, 2, true));
    assert(!slot.put(2, n, limit, 2, 2, true));
    assert(!slot.take(n-1));
    assert(slot.take(n) == 1 && !slot.take(n));
    for (int i = 1; i <= 4000; ++i) {
        assert(slot.put(i, n, limit, 2, 2, true));
        assert(slot.take(n) == i);
    }
    for (unsigned a : {63u, 64u, 128u}) for (unsigned b : {63u, 64u, 128u}) {
        uint8_t src[384], dst[384]{};
        for (unsigned i = 0; i < sizeof(src); ++i) src[i] = i % 251 + 1;
        nmCopyStageRows(dst, b, src, a, 63, 3);
        for (unsigned i = 0; i < sizeof(dst); ++i)
            assert(dst[i] == (i / b < 3 && i % b < 63 ? src[i / b * a + i % b] : 0));
    }
}
