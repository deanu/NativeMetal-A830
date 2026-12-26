#pragma once

// Software GPU-compute tessellation engine for NativeMetal-A830.
// Expands quad and triangle patches (Integer, Pow2, FractionalOdd, FractionalEven)
// into unique domain vertices (bindless slot 30), control-point index table (slot 29),
// UInt32 triangle indices, and MTLDrawIndexedPrimitivesIndirectArguments on the GPU
// so MTLResourceStorageModePrivate factor buffers written by compute kernels work
// with zero CPU readback.

#import <Metal/Metal.h>
#include <cstdint>

static constexpr uint32_t kNMV2TessCpTableSlot = 29u;
static constexpr uint32_t kNMV2TessDomainVertSlot = 30u;
static constexpr uint32_t kNMV2MaxTessellationFactor = 64u;

struct NMV2TessParams {
    uint32_t patchStart;
    uint32_t patchCount;
    uint32_t numControlPoints;
    uint32_t partitionMode;      // 0=Pow2, 1=Integer, 2=FractionalOdd, 3=FractionalEven
    uint32_t windingCCW;         // 0=CW, 1=CCW
    uint32_t cpIndexType;        // 0=None, 1=UInt16, 2=UInt32
    uint32_t factorScaleEnabled; // 0 or 1
    float factorScale;
    uint32_t maxVerts;
    uint32_t maxIndices;
    uint32_t instanceCount;
    uint32_t baseInstance;
};

static NSString *const kNMV2TessellationMslSource = @R"metal(
#include <metal_stdlib>
using namespace metal;

struct TessParams {
    uint patchStart;
    uint patchCount;
    uint numControlPoints;
    uint partitionMode;      // 0=Pow2, 1=Integer, 2=FractionalOdd, 3=FractionalEven
    uint windingCCW;         // 0=CW, 1=CCW
    uint cpIndexType;        // 0=None, 1=UInt16, 2=UInt32
    uint factorScaleEnabled;
    float factorScale;
    uint maxVerts;
    uint maxIndices;
    uint instanceCount;
    uint baseInstance;
};

struct DomainVert {
    float u;
    float v;
    float w;
    uint patchId;
};

struct Counters {
    atomic_uint indexCount;
    uint instanceCount;
    uint indexStart;
    int baseVertex;
    uint baseInstance;
    atomic_uint vertCount;
};

static inline float clamp_factor(float f, uint mode) {
    if (mode == 2u) {
        return clamp(f, 1.0f, 63.0f);
    } else if (mode == 3u) {
        return clamp(f, 2.0f, 64.0f);
    }
    return clamp(f, 1.0f, 64.0f);
}

static inline uint factor_segments(float f, uint mode) {
    f = clamp_factor(f, mode);
    if (mode == 0u) { // Pow2
        uint c = uint(ceil(f));
        uint p = 1u;
        while (p < c && p < 64u) p <<= 1u;
        return p;
    } else if (mode == 1u) { // Integer
        return max(1u, uint(ceil(f)));
    } else if (mode == 2u) { // FractionalOdd
        uint c = uint(ceil(f));
        if ((c & 1u) == 0u) c += 1u;
        return clamp(c, 1u, 63u);
    } else { // FractionalEven
        uint c = uint(ceil(f));
        if ((c & 1u) != 0u) c += 1u;
        return clamp(c, 2u, 64u);
    }
}

// Symmetric partition coordinate in [0, 1] satisfying coord(n - i) == 1.0 - coord(i).
static inline float partition_coord(float rawF, uint mode, uint i, uint n) {
    if (i == 0u) return 0.0f;
    if (i >= n) return 1.0f;
    if (mode == 0u || mode == 1u) {
        return float(i) / float(n);
    }
    float f = clamp_factor(rawF, mode);
    if (mode == 3u) { // FractionalEven (n is even >= 2)
        if (n == 2u) return 0.5f;
        uint halfN = n >> 1u;
        float frac = clamp(f - float(n - 2u), 0.0f, 2.0f);
        // On [0, 0.5]: (halfN - 1) uniform segments of length a, 1 fractional segment of length b = 0.5*frac*a.
        float denom = float(halfN - 1u) + 0.5f * frac;
        float a = 0.5f / max(denom, 1e-6f);
        float b = 0.5f * frac * a;
        if (i <= halfN) {
            if (i == halfN) return 0.5f;
            return b + float(i - 1u) * a;
        }
        uint j = n - i;
        return 1.0f - (b + float(j - 1u) * a);
    } else { // FractionalOdd (n is odd >= 1)
        if (n == 1u) return float(i);
        uint halfN = n >> 1u;
        float frac = clamp(f - float(n - 2u), 0.0f, 2.0f);
        // On [0, 1]: (n - 2) uniform segments of length a, 2 outer fractional segments of length b = 0.5*frac*a.
        float denom = float(n - 2u) + frac;
        float a = 1.0f / max(denom, 1e-6f);
        float b = 0.5f * frac * a;
        if (i <= halfN) {
            return b + float(i - 1u) * a;
        }
        uint j = n - i;
        return 1.0f - (b + float(j - 1u) * a);
    }
}

static inline void emit_tri(device uint *indices, device Counters *ctr, uint maxIndices,
                            uint a, uint b, uint c, uint ccw) {
    if (a == b || b == c || a == c) return;
    uint base = atomic_fetch_add_explicit(&ctr->indexCount, 3u, memory_order_relaxed);
    if (base + 3u > maxIndices) return;
    indices[base] = a;
    if (ccw != 0u) {
        indices[base + 1u] = c;
        indices[base + 2u] = b;
    } else {
        indices[base + 1u] = b;
        indices[base + 2u] = c;
    }
}

static inline uint alloc_vert(device DomainVert *verts, device Counters *ctr, uint maxVerts,
                              float u, float v, float w, uint patchId) {
    uint idx = atomic_fetch_add_explicit(&ctr->vertCount, 1u, memory_order_relaxed);
    if (idx < maxVerts) {
        verts[idx] = {u, v, w, patchId};
    }
    return idx;
}

// Monotone strip stitcher between outer edge a[0..na-1] (param t in [0,1]) and inner edge b[0..nb-1].
// Outer edge traverses clockwise outside inner edge -> triangles (a[i], a[i+1], b[j]) and (a[i], b[j+1], b[j]) are CW.
static inline void stitch_strip(device uint *indices, device Counters *ctr, uint maxIndices, uint ccw,
                                threadgroup const uint *aId, threadgroup const float *aT, uint na,
                                threadgroup const uint *bId, threadgroup const float *bT, uint nb) {
    uint ia = 0u, ib = 0u;
    while (ia + 1u < na || ib + 1u < nb) {
        bool advA;
        if (ia + 1u >= na) {
            advA = false;
        } else if (ib + 1u >= nb) {
            advA = true;
        } else {
            advA = (aT[ia + 1u] <= bT[ib + 1u]);
        }
        if (advA) {
            emit_tri(indices, ctr, maxIndices, aId[ia], aId[ia + 1u], bId[ib], ccw);
            ia += 1u;
        } else {
            emit_tri(indices, ctr, maxIndices, aId[ia], bId[ib + 1u], bId[ib], ccw);
            ib += 1u;
        }
    }
}

static inline void write_cp_table(device uint *cpTable,
                                  device const ushort *cpIdx16,
                                  device const uint *cpIdx32,
                                  uint patchId,
                                  uint numCP, uint cpIndexType) {
    uint base = patchId * numCP;
    for (uint k = 0u; k < numCP; ++k) {
        uint idx = base + k;
        if (cpIndexType == 1u) {
            cpTable[idx] = uint(cpIdx16[idx]);
        } else if (cpIndexType == 2u) {
            cpTable[idx] = cpIdx32[idx];
        } else {
            cpTable[idx] = idx;
        }
    }
}

kernel void nm_tess_quad_expand(
    device const half *factors [[buffer(0)]],
    device DomainVert *verts [[buffer(1)]],
    device uint *indices [[buffer(2)]],
    device Counters *ctr [[buffer(3)]],
    device uint *cpTable [[buffer(4)]],
    device const ushort *cpIdx16 [[buffer(5)]],
    device const uint *cpIdx32 [[buffer(6)]],
    constant TessParams &P [[buffer(7)]],
    uint tid [[thread_position_in_grid]])
{
    if (tid == 0u) {
        ctr->instanceCount = P.instanceCount;
        ctr->indexStart = 0u;
        ctr->baseVertex = 0;
        ctr->baseInstance = P.baseInstance;
    }
    if (tid >= P.patchCount) return;
    uint patchId = P.patchStart + tid;
    write_cp_table(cpTable, cpIdx16, cpIdx32, patchId, P.numControlPoints, P.cpIndexType);

    uint fbase = patchId * 6u;
    float e0 = float(factors[fbase + 0u]); // left   (u=0, v:0->1)
    float e1 = float(factors[fbase + 1u]); // top    (v=0, u:0->1)
    float e2 = float(factors[fbase + 2u]); // right  (u=1, v:0->1)
    float e3 = float(factors[fbase + 3u]); // bottom (v=1, u:0->1)
    float i0 = float(factors[fbase + 4u]); // inside horizontal (u)
    float i1 = float(factors[fbase + 5u]); // inside vertical   (v)

    if (isnan(e0) || isnan(e1) || isnan(e2) || isnan(e3) ||
        e0 <= 0.0f || e1 <= 0.0f || e2 <= 0.0f || e3 <= 0.0f) {
        return;
    }
    float sc = P.factorScaleEnabled ? P.factorScale : 1.0f;
    e0 *= sc; e1 *= sc; e2 *= sc; e3 *= sc; i0 *= sc; i1 *= sc;

    uint n0 = factor_segments(e0, P.partitionMode);
    uint n1 = factor_segments(e1, P.partitionMode);
    uint n2 = factor_segments(e2, P.partitionMode);
    uint n3 = factor_segments(e3, P.partitionMode);
    uint ni0 = factor_segments(i0, P.partitionMode);
    uint ni1 = factor_segments(i1, P.partitionMode);

    // 4 shared corners: c00=(0,0), c10=(1,0), c11=(1,1), c01=(0,1)
    uint c00 = alloc_vert(verts, ctr, P.maxVerts, 0.0f, 0.0f, 0.0f, patchId);
    uint c10 = alloc_vert(verts, ctr, P.maxVerts, 1.0f, 0.0f, 0.0f, patchId);
    uint c11 = alloc_vert(verts, ctr, P.maxVerts, 1.0f, 1.0f, 0.0f, patchId);
    uint c01 = alloc_vert(verts, ctr, P.maxVerts, 0.0f, 1.0f, 0.0f, patchId);

    if (n0 == 1u && n1 == 1u && n2 == 1u && n3 == 1u && ni0 == 1u && ni1 == 1u) {
        emit_tri(indices, ctr, P.maxIndices, c00, c10, c11, P.windingCCW);
        emit_tri(indices, ctr, P.maxIndices, c00, c11, c01, P.windingCCW);
        return;
    }

    // Allocate outer edge vertices (clockwise around quad) in threadgroup memory (0 pvtmem):
    // top: u:0->1 (e1), right: v:0->1 (e2), bottom: u:1->0 (e3), left: v:1->0 (e0)
    threadgroup uint topId[65], rightId[65], botId[65], leftId[65];
    threadgroup float topT[65], rightT[65], botT[65], leftT[65];

    topId[0] = c00; topT[0] = 0.0f;
    for (uint k = 1u; k < n1; ++k) {
        float u = partition_coord(e1, P.partitionMode, k, n1);
        topId[k] = alloc_vert(verts, ctr, P.maxVerts, u, 0.0f, 0.0f, patchId);
        topT[k] = u;
    }
    topId[n1] = c10; topT[n1] = 1.0f;

    rightId[0] = c10; rightT[0] = 0.0f;
    for (uint k = 1u; k < n2; ++k) {
        float v = partition_coord(e2, P.partitionMode, k, n2);
        rightId[k] = alloc_vert(verts, ctr, P.maxVerts, 1.0f, v, 0.0f, patchId);
        rightT[k] = v;
    }
    rightId[n2] = c11; rightT[n2] = 1.0f;

    botId[0] = c11; botT[0] = 0.0f;
    for (uint k = 1u; k < n3; ++k) {
        // Walk u from 1 -> 0 so param t = 1 - u increases 0 -> 1
        float u = partition_coord(e3, P.partitionMode, n3 - k, n3);
        botId[k] = alloc_vert(verts, ctr, P.maxVerts, u, 1.0f, 0.0f, patchId);
        botT[k] = 1.0f - u;
    }
    botId[n3] = c01; botT[n3] = 1.0f;

    leftId[0] = c01; leftT[0] = 0.0f;
    for (uint k = 1u; k < n0; ++k) {
        // Walk v from 1 -> 0 so param t = 1 - v increases 0 -> 1
        float v = partition_coord(e0, P.partitionMode, n0 - k, n0);
        leftId[k] = alloc_vert(verts, ctr, P.maxVerts, 0.0f, v, 0.0f, patchId);
        leftT[k] = 1.0f - v;
    }
    leftId[n0] = c00; leftT[n0] = 1.0f;

    // Ensure at least a 1x1 interior point if either inside factor is 1.
    uint gx = max(ni0, 2u) - 1u; // number of interior columns (>= 1)
    uint gy = max(ni1, 2u) - 1u; // number of interior rows (>= 1)
    threadgroup float uIn[65], vIn[65];
    if (ni0 < 2u) {
        uIn[0] = 0.5f;
    } else {
        for (uint ix = 0u; ix < gx; ++ix) uIn[ix] = partition_coord(i0, P.partitionMode, ix + 1u, ni0);
    }
    if (ni1 < 2u) {
        vIn[0] = 0.5f;
    } else {
        for (uint iy = 0u; iy < gy; ++iy) vIn[iy] = partition_coord(i1, P.partitionMode, iy + 1u, ni1);
    }

    // Allocate interior grid contiguously (gx * gy vertices).
    uint gridBase = atomic_fetch_add_explicit(&ctr->vertCount, gx * gy, memory_order_relaxed);
    for (uint iy = 0u; iy < gy; ++iy) {
        for (uint ix = 0u; ix < gx; ++ix) {
            uint vid = gridBase + iy * gx + ix;
            if (vid < P.maxVerts) {
                verts[vid] = {uIn[ix], vIn[iy], 0.0f, patchId};
            }
        }
    }

    // Interior grid quads (CW).
    for (uint iy = 0u; iy + 1u < gy; ++iy) {
        for (uint ix = 0u; ix + 1u < gx; ++ix) {
            uint v00 = gridBase + iy * gx + ix;
            uint v10 = v00 + 1u;
            uint v01 = v00 + gx;
            uint v11 = v01 + 1u;
            emit_tri(indices, ctr, P.maxIndices, v00, v10, v11, P.windingCCW);
            emit_tri(indices, ctr, P.maxIndices, v00, v11, v01, P.windingCCW);
        }
    }

    // Stitch 4 outer edges to the 4 sides of the interior ring.
    threadgroup uint inId[65];
    threadgroup float inT[65];

    for (uint ix = 0u; ix < gx; ++ix) { inId[ix] = gridBase + ix; inT[ix] = uIn[ix]; }
    stitch_strip(indices, ctr, P.maxIndices, P.windingCCW, topId, topT, n1 + 1u, inId, inT, gx);

    for (uint iy = 0u; iy < gy; ++iy) { inId[iy] = gridBase + iy * gx + (gx - 1u); inT[iy] = vIn[iy]; }
    stitch_strip(indices, ctr, P.maxIndices, P.windingCCW, rightId, rightT, n2 + 1u, inId, inT, gy);

    for (uint k = 0u; k < gx; ++k) {
        uint ix = gx - 1u - k;
        inId[k] = gridBase + (gy - 1u) * gx + ix;
        inT[k] = 1.0f - uIn[ix];
    }
    stitch_strip(indices, ctr, P.maxIndices, P.windingCCW, botId, botT, n3 + 1u, inId, inT, gx);

    for (uint k = 0u; k < gy; ++k) {
        uint iy = gy - 1u - k;
        inId[k] = gridBase + iy * gx;
        inT[k] = 1.0f - vIn[iy];
    }
    stitch_strip(indices, ctr, P.maxIndices, P.windingCCW, leftId, leftT, n0 + 1u, inId, inT, gy);
}

kernel void nm_tess_tri_expand(
    device const half *factors [[buffer(0)]],
    device DomainVert *verts [[buffer(1)]],
    device uint *indices [[buffer(2)]],
    device Counters *ctr [[buffer(3)]],
    device uint *cpTable [[buffer(4)]],
    device const ushort *cpIdx16 [[buffer(5)]],
    device const uint *cpIdx32 [[buffer(6)]],
    constant TessParams &P [[buffer(7)]],
    uint tid [[thread_position_in_grid]])
{
    if (tid == 0u) {
        ctr->instanceCount = P.instanceCount;
        ctr->indexStart = 0u;
        ctr->baseVertex = 0;
        ctr->baseInstance = P.baseInstance;
    }
    if (tid >= P.patchCount) return;
    uint patchId = P.patchStart + tid;
    write_cp_table(cpTable, cpIdx16, cpIdx32, patchId, P.numControlPoints, P.cpIndexType);

    uint fbase = patchId * 4u;
    float e0 = float(factors[fbase + 0u]); // opp V0: V1(0,1,0) -> V2(0,0,1)
    float e1 = float(factors[fbase + 1u]); // opp V1: V2(0,0,1) -> V0(1,0,0)
    float e2 = float(factors[fbase + 2u]); // opp V2: V0(1,0,0) -> V1(0,1,0)
    float fi = float(factors[fbase + 3u]); // inside

    if (isnan(e0) || isnan(e1) || isnan(e2) || e0 <= 0.0f || e1 <= 0.0f || e2 <= 0.0f) {
        return;
    }
    float sc = P.factorScaleEnabled ? P.factorScale : 1.0f;
    e0 *= sc; e1 *= sc; e2 *= sc; fi *= sc;

    uint n0 = factor_segments(e0, P.partitionMode);
    uint n1 = factor_segments(e1, P.partitionMode);
    uint n2 = factor_segments(e2, P.partitionMode);
    uint ni = factor_segments(fi, P.partitionMode);

    uint v0 = alloc_vert(verts, ctr, P.maxVerts, 1.0f, 0.0f, 0.0f, patchId);
    uint v1 = alloc_vert(verts, ctr, P.maxVerts, 0.0f, 1.0f, 0.0f, patchId);
    uint v2 = alloc_vert(verts, ctr, P.maxVerts, 0.0f, 0.0f, 1.0f, patchId);

    if (n0 == 1u && n1 == 1u && n2 == 1u && ni == 1u) {
        emit_tri(indices, ctr, P.maxIndices, v0, v1, v2, P.windingCCW);
        return;
    }

    // Build outer ring 0 clockwise in threadgroup memory (0 pvtmem):
    // side 0 = V0->V1 (e2), side 1 = V1->V2 (e0), side 2 = V2->V0 (e1).
    threadgroup uint outerId[3][65];
    threadgroup float outerT[3][65];
    uint outerN[3] = {n2, n0, n1};

    outerId[0][0] = v0; outerT[0][0] = 0.0f;
    for (uint k = 1u; k < n2; ++k) {
        float t = partition_coord(e2, P.partitionMode, k, n2);
        outerId[0][k] = alloc_vert(verts, ctr, P.maxVerts, 1.0f - t, t, 0.0f, patchId);
        outerT[0][k] = t;
    }
    outerId[0][n2] = v1; outerT[0][n2] = 1.0f;

    outerId[1][0] = v1; outerT[1][0] = 0.0f;
    for (uint k = 1u; k < n0; ++k) {
        float t = partition_coord(e0, P.partitionMode, k, n0);
        outerId[1][k] = alloc_vert(verts, ctr, P.maxVerts, 0.0f, 1.0f - t, t, patchId);
        outerT[1][k] = t;
    }
    outerId[1][n0] = v2; outerT[1][n0] = 1.0f;

    outerId[2][0] = v2; outerT[2][0] = 0.0f;
    for (uint k = 1u; k < n1; ++k) {
        float t = partition_coord(e1, P.partitionMode, k, n1);
        outerId[2][k] = alloc_vert(verts, ctr, P.maxVerts, t, 0.0f, 1.0f - t, patchId);
        outerT[2][k] = t;
    }
    outerId[2][n1] = v0; outerT[2][n1] = 1.0f;

    // If inside == 1 or 2, connect all 3 outer sides directly to a single center point (1/3, 1/3, 1/3).
    if (ni <= 2u) {
        uint vc = alloc_vert(verts, ctr, P.maxVerts, 1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f, patchId);
        for (uint s = 0u; s < 3u; ++s) {
            for (uint k = 0u; k < outerN[s]; ++k) {
                emit_tri(indices, ctr, P.maxIndices, outerId[s][k], outerId[s][k + 1u], vc, P.windingCCW);
            }
        }
        return;
    }

    // Concentric inner rings: ring r = 1 .. floor((ni - 1) / 2), side segments m = ni - 2*r >= 1.
    // Ring r shrinks toward (1/3, 1/3, 1/3) with weight s_r = float(m) / float(ni).
    threadgroup uint prevId[3][65];
    threadgroup float prevT[3][65];
    threadgroup uint curId[3][65];
    threadgroup float curT[3][65];
    uint prevN[3];
    for (uint s = 0u; s < 3u; ++s) {
        prevN[s] = outerN[s];
        for (uint k = 0u; k <= outerN[s]; ++k) {
            prevId[s][k] = outerId[s][k];
            prevT[s][k] = outerT[s][k];
        }
    }

    uint m = ni;
    while (m >= 3u) {
        uint nextM = m - 2u;
        float shrink = float(nextM) / float(ni);
        float cOff = (1.0f - shrink) / 3.0f;
        float3 c0 = float3(shrink + cOff, cOff, cOff);
        float3 c1 = float3(cOff, shrink + cOff, cOff);
        float3 c2 = float3(cOff, cOff, shrink + cOff);

        uint rc0 = alloc_vert(verts, ctr, P.maxVerts, c0.x, c0.y, c0.z, patchId);
        uint rc1 = alloc_vert(verts, ctr, P.maxVerts, c1.x, c1.y, c1.z, patchId);
        uint rc2 = alloc_vert(verts, ctr, P.maxVerts, c2.x, c2.y, c2.z, patchId);

        float3 endsA[3] = {c0, c1, c2};
        float3 endsB[3] = {c1, c2, c0};
        uint endIdA[3] = {rc0, rc1, rc2};
        uint endIdB[3] = {rc1, rc2, rc0};

        for (uint s = 0u; s < 3u; ++s) {
            curId[s][0] = endIdA[s]; curT[s][0] = 0.0f;
            for (uint k = 1u; k < nextM; ++k) {
                float t = float(k) / float(nextM);
                float3 b = mix(endsA[s], endsB[s], t);
                curId[s][k] = alloc_vert(verts, ctr, P.maxVerts, b.x, b.y, b.z, patchId);
                curT[s][k] = t;
            }
            curId[s][nextM] = endIdB[s]; curT[s][nextM] = 1.0f;
            stitch_strip(indices, ctr, P.maxIndices, P.windingCCW,
                         prevId[s], prevT[s], prevN[s] + 1u,
                         curId[s], curT[s], nextM + 1u);
        }

        for (uint s = 0u; s < 3u; ++s) {
            prevN[s] = nextM;
            for (uint k = 0u; k <= nextM; ++k) {
                prevId[s][k] = curId[s][k];
                prevT[s][k] = curT[s][k];
            }
        }
        m = nextM;
    }

    // Close innermost ring: m == 1 -> single triangle; m == 2 -> fan to center.
    if (m == 1u) {
        emit_tri(indices, ctr, P.maxIndices, prevId[0][0], prevId[1][0], prevId[2][0], P.windingCCW);
    } else if (m == 2u) {
        uint vc = alloc_vert(verts, ctr, P.maxVerts, 1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f, patchId);
        for (uint s = 0u; s < 3u; ++s) {
            for (uint k = 0u; k < 2u; ++k) {
                emit_tri(indices, ctr, P.maxIndices, prevId[s][k], prevId[s][k + 1u], vc, P.windingCCW);
            }
        }
    }
}
)metal";
