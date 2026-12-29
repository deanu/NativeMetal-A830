// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host test of nm_logic_op.h. Build and run:
//   c++ -std=c++20 -Wall -Wextra tests/nm_logic_op_test.cpp -o /tmp/nm_logic_op_test && /tmp/nm_logic_op_test
//
// Left: the names in the order in which Apple's driver takes logicOperation (AGXMetal13_3 of 26C5035r translates it with a table of 16
// numbers, and has the names of the numbers next to it). Right: what the OpenGL 2.1 specification, table 4.2, says the operation does to
// the bit s of the fragment and the bit d of the buffer, and the value of its GL name. So the numbers are checked by what they do.
#include "../nm_logic_op.h"

#include <cstdio>

struct Operation {
    const char *name;
    uint32_t gl;                         // GL_CLEAR is 0x1500
    unsigned (*result)(unsigned, unsigned);
};
static const Operation kMetalOrder[16] = {
    {"Clear", 0x1500, [](unsigned, unsigned) { return 0u; }},
    {"Set", 0x150F, [](unsigned, unsigned) { return 1u; }},
    {"Copy", 0x1503, [](unsigned s, unsigned) { return s; }},
    {"CopyInverted", 0x150C, [](unsigned s, unsigned) { return s ^ 1u; }},
    {"Noop", 0x1505, [](unsigned, unsigned d) { return d; }},
    {"Invert", 0x150A, [](unsigned, unsigned d) { return d ^ 1u; }},
    {"And", 0x1501, [](unsigned s, unsigned d) { return s & d; }},
    {"Nand", 0x150E, [](unsigned s, unsigned d) { return (s & d) ^ 1u; }},
    {"Or", 0x1507, [](unsigned s, unsigned d) { return s | d; }},
    {"Nor", 0x1508, [](unsigned s, unsigned d) { return (s | d) ^ 1u; }},
    {"Xor", 0x1506, [](unsigned s, unsigned d) { return s ^ d; }},
    {"Equivalence", 0x1509, [](unsigned s, unsigned d) { return s ^ d ^ 1u; }},
    {"AndReverse", 0x1502, [](unsigned s, unsigned d) { return s & (d ^ 1u); }},
    {"AndInverted", 0x1504, [](unsigned s, unsigned d) { return (s ^ 1u) & d; }},
    {"OrReverse", 0x150B, [](unsigned s, unsigned d) { return s | (d ^ 1u); }},
    {"OrInverted", 0x150D, [](unsigned s, unsigned d) { return (s ^ 1u) | d; }},
};
// The operations by their GL number, as the emitter takes them (sysmem_3d_a8xx.cpp, kLogicOpToRop), as truth tables: bit 2 * s + d.
static const unsigned kTruthOfGl[16] = {0x0, 0x8, 0x4, 0xC, 0x2, 0xA, 0x6, 0xE, 0x1, 0x9, 0x5, 0xD, 0x3, 0xB, 0x7, 0xF};

int main() {
    int failures = 0;
    uint32_t seen = 0;
    for (uint32_t i = 0; i < 16u; ++i) {
        const Operation &o = kMetalOrder[i];
        const uint32_t code = nm_logic_op_of_metal(i);
        unsigned truth = 0;
        for (unsigned s = 0; s < 2u; ++s) for (unsigned d = 0; d < 2u; ++d) truth |= o.result(s, d) << (2u * s + d);
        if (code != o.gl - 0x1500u || code > 15u || kTruthOfGl[code] != truth) {
            ++failures;
            std::fprintf(stderr, "FAIL: %s (%u) gives GL operation %u\n", o.name, i, code);
        }
        seen |= 1u << (code & 31u);
    }
    if (seen != 0xFFFFu) ++failures, std::fprintf(stderr, "FAIL: an operation is missing: 0x%x\n", seen);
    if (nm_logic_op_of_metal(16) != 3u || nm_logic_op_of_metal(~0ull) != 3u) ++failures, std::fprintf(stderr, "FAIL: out of range is not Copy\n");
    if (failures) return 1;
    std::printf("PASS: nm_logic_op\n");
}
