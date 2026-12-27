// SPDX-License-Identifier: MIT
#include "../RenderByteRange.h"
#include <cassert>
int main() {
    NmRenderByteRange a, b;
    uint64_t off = 0;
    assert(!a.take(64, off));
    assert(a.reserve(64, 1024, 64) == 512);
    assert(b.reserve(576, 512, 128) == 512);
    for (unsigned n = 1; n < 8; ++n)
        assert(a.take(64, off) && off == 64 + n * 64);
    assert(!a.take(64, off));
    assert(!b.take(512, off));
    assert(b.take(384, off) && off == 704);
    assert(!b.take(64, off));
    assert(a.reserve(1088, 192, 128) == 128 && !a.take(64, off));
    assert(a.reserve(1216, 4096, 4096) == 4096 && !a.take(64, off));
}
