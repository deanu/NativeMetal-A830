// SPDX-License-Identifier: MIT
#include "../SlicePrefix.h"
#include <cassert>
int main() {
    uint64_t mask[4]{};
    assert(nm_slice_prefix(nullptr, 64, mask) == 0);
    char one = 7;
    assert(nm_slice_prefix(&one, 1) != 0);
    mask[0] = 1;
    uint64_t buf[2]{};
    for (unsigned i = 1; i <= 4000; ++i) {
        buf[0] = i * 64;
        assert(nm_slice_prefix(buf, sizeof buf, mask) == i * 64);
    }
    auto key = nm_slice_prefix(buf, sizeof buf);
    buf[1]++;
    assert(nm_slice_prefix(buf, sizeof buf) == key);
}
