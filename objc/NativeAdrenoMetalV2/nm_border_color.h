// SPDX-License-Identifier: BSD-2-Clause-Patent
// Border colours of a sampler beyond Metal's three. A sampler descriptor has them without a public name: borderColor (2 bits) is 3, and
// customBorderColorValue_0 to _3 are the bits of red, green, blue and alpha. The hardware takes them from a table of 256 places that are
// handed out for good, so samplers of one colour share a place. Pure, shared by the front end and its host test.
#ifndef NM_BORDER_COLOR_H
#define NM_BORDER_COLOR_H

#include <stdint.h>
#include <string.h>

#include <vector>

struct NmBorderColor {
    uint32_t bits[4];
    void rgba(float out[4]) const { memcpy(out, bits, sizeof(bits)); }
};
static const uint32_t kNmBorderPlaces = 256u;

// 0 transparent black, 1 opaque black, 2 opaque white
static inline bool nm_border_is_custom(uint64_t border_color) { return border_color == 3u; }

// The place of a colour: the one it has, or the next free one (`fresh`), or -1 when all are taken.
static inline int nm_border_place(std::vector<NmBorderColor> &taken, const NmBorderColor &color, bool *fresh) {
    *fresh = false;
    for (size_t i = 0; i < taken.size(); ++i) {
        if (memcmp(taken[i].bits, color.bits, sizeof(color.bits)) == 0) return (int)i;
    }
    if (taken.size() >= kNmBorderPlaces) return -1;
    taken.push_back(color);
    *fresh = true;
    return (int)taken.size() - 1;
}

#endif
