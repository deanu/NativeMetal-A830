// SPDX-License-Identifier: BSD-2-Clause-Patent
// Logic operations of a render pipeline (glLogicOp). They are not in Metal's headers, and the property logicOperation counts them in
// an order of its own; the command batch counts as OpenGL and Vulkan do (GL_CLEAR + n). Pure, shared by the front end and its host test.
#ifndef NM_LOGIC_OP_H
#define NM_LOGIC_OP_H

#include <stdint.h>

// By the number in logicOperation: Clear, Set, Copy, CopyInverted, Noop, Invert, And, Nand, Or, Nor, Xor, Equivalence, AndReverse,
// AndInverted, OrReverse, OrInverted. The order is that of the table in Apple's own driver (AGXMetal13_3).
static const uint8_t kNmLogicOpOfMetal[16] = {0, 15, 3, 12, 5, 10, 1, 14, 7, 8, 6, 9, 2, 4, 11, 13};
static const uint32_t kNmLogicOpCopy = 3u;

static inline uint32_t nm_logic_op_of_metal(uint64_t operation) {
    return operation < 16u ? kNmLogicOpOfMetal[operation] : kNmLogicOpCopy;
}

#endif
