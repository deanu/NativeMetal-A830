// SPDX-License-Identifier: MIT
#include "../TransferRows.h"
#include <cassert>
#include <initializer_list>

int main() {
    for (unsigned a : {63u, 64u, 128u}) for (unsigned b : {63u, 64u, 128u}) {
        uint8_t src[384], dst[384]{};
        for (unsigned i = 0; i < sizeof(src); ++i) src[i] = i % 251 + 1;
        nmCopyStageRows(dst, b, src, a, 63, 3);
        for (unsigned i = 0; i < sizeof(dst); ++i)
            assert(dst[i] == (i / b < 3 && i % b < 63 ? src[i / b * a + i % b] : 0));
    }
}
