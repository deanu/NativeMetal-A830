// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host test of nm_border_color.h. Build and run:
//   c++ -std=c++20 -Wall -Wextra tests/nm_border_color_test.cpp -o /tmp/nm_border_color_test && /tmp/nm_border_color_test
//
// The numbers of the descriptor are those of Apple's own code in 26C5035r: -[MTLSamplerDescriptorInternal setBorderColor:] keeps two
// bits, and AGXMetal13_3 asks for customBorderColorValue_0..3 when both are set. The bits of the colours are IEEE 754 numbers.
#include "../nm_border_color.h"

#include <cstdio>

static int failures = 0;
static void check(bool ok, const char *what) {
    if (!ok) ++failures, std::fprintf(stderr, "FAIL: %s\n", what);
}

int main() {
    check(!nm_border_is_custom(0) && !nm_border_is_custom(1) && !nm_border_is_custom(2), "Metal's three colours stay what they are");
    check(nm_border_is_custom(3), "3 is a colour of its own");

    const NmBorderColor color{{0x3F800000u, 0x3F000000u, 0x00000000u, 0xBF800000u}};
    float rgba[4];
    color.rgba(rgba);
    check(rgba[0] == 1.0f && rgba[1] == 0.5f && rgba[2] == 0.0f && rgba[3] == -1.0f, "the bits of red, green, blue, alpha");

    std::vector<NmBorderColor> taken;
    bool fresh = false;
    check(nm_border_place(taken, color, &fresh) == 0 && fresh, "the first colour takes the first place");
    for (int i = 0; i < 1000; ++i) check(nm_border_place(taken, color, &fresh) == 0 && !fresh, "the same colour shares it");
    for (uint32_t i = 1; i < kNmBorderPlaces; ++i) check(nm_border_place(taken, {{i, 0, 0, 0}}, &fresh) == (int)i && fresh, "the next place");
    check(nm_border_place(taken, {{0, 1, 0, 0}}, &fresh) == -1 && !fresh, "no place left");
    check(nm_border_place(taken, {{5, 0, 0, 0}}, &fresh) == 5 && !fresh, "a known colour is still found");
    if (failures) return 1;
    std::printf("PASS: nm_border_color\n");
}
