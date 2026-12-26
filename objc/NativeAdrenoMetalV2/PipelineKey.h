// SPDX-License-Identifier: MIT
#pragma once
#include <stdint.h>
#include <stddef.h>

// Device-local, never serialized. A stage serial identifies one immutable library
// specialization including function constants, reflection and compiled code.
struct NMV2RenderKey {
    uint64_t vs, fs, packed, words, srgb;
    uint64_t samples, depth, stencil, topology, coverage, alphaOne, raster;
    struct Color {
        uint64_t format, mask, blend, srcRGB, dstRGB, opRGB, srcAlpha, dstAlpha, opAlpha;
    } colors[8];
    uint64_t hasVertexDescriptor;
    struct Vertex {
        uint64_t format, offset, buffer, stride, step, rate;
    } vertex[31];
    size_t size() const {
        return hasVertexDescriptor ? sizeof(*this) : offsetof(NMV2RenderKey, vertex);
    }
};
static_assert(sizeof(NMV2RenderKey) == (12 + 8 * 9 + 1 + 31 * 6) * sizeof(uint64_t));
