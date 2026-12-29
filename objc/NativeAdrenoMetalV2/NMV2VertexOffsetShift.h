// SPDX-License-Identifier: MIT
// Pure C++ helper for packing Metal vertex attributes into Adreno VFD bindings.
// Adreno's VFD_FETCH_INSTR_INSTR.OFFSET field is 12 bits (max 4095 bytes). Attributes
// with offsets > 4095 bytes are grouped per Metal buffer slot into <= 4095-byte offset
// windows; each window shifts its base offset onto the VFD vertex buffer binding base,
// splitting far-apart windows of the same Metal buffer onto separate VFD bindings.
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <vector>

static constexpr uint32_t kNMV2MaxVfdAttrOffset = 4095u;
static constexpr uint32_t kNMV2VfdMaxBindings = 32u;
static constexpr uint32_t kNMV2VfdMaxAttrs = 32u;
static constexpr uint32_t kNMV2VfdMaxMetalSlots = 31u;

struct NMV2VertexAttrInput {
    uint32_t buffer_slot;
    uint64_t offset;
    uint32_t vertex_format;
    uint32_t dst_regid;
};

struct NMV2VertexSlotLayout {
    uint32_t stride;
    uint32_t per_instance;
    bool dynamic_stride;
    bool valid;
};

struct NMV2PackedVfdLayout {
    uint32_t binding_count;
    uint32_t binding_slot_map[kNMV2VfdMaxBindings];
    uint32_t binding_strides[kNMV2VfdMaxBindings];
    uint32_t binding_per_instance[kNMV2VfdMaxBindings];
    uint32_t binding_dynamic_stride_mask;
    uint64_t binding_base_offsets[kNMV2VfdMaxBindings];
    uint32_t attr_count;
    uint32_t attr_binding[kNMV2VfdMaxAttrs];
    uint32_t attr_offset[kNMV2VfdMaxAttrs];
    uint32_t attr_format[kNMV2VfdMaxAttrs];
    uint32_t attr_dst_regid[kNMV2VfdMaxAttrs];
    bool shifted;
};

static inline bool nm_v2_pack_vfd_vertex_bindings(
    const NMV2VertexAttrInput *attrs,
    uint32_t attr_count,
    const NMV2VertexSlotLayout *slot_layouts,
    uint32_t max_slots,
    uint32_t max_bindings,
    NMV2PackedVfdLayout *out) {
    if (!out) return false;
    *out = NMV2PackedVfdLayout{};
    if (attr_count > kNMV2VfdMaxAttrs) return false;
    if (max_bindings > kNMV2VfdMaxBindings) max_bindings = kNMV2VfdMaxBindings;
    if (attr_count == 0u) return true;
    if (!attrs || !slot_layouts) return false;

    struct AttrRef {
        uint32_t orig_idx;
        uint64_t offset;
    };
    std::vector<uint32_t> slot_order;
    std::vector<std::vector<AttrRef>> by_slot(max_slots);
    for (uint32_t i = 0u; i < attr_count; ++i) {
        const uint32_t slot = attrs[i].buffer_slot;
        if (slot >= max_slots) return false;
        if (by_slot[slot].empty()) {
            slot_order.push_back(slot);
        }
        by_slot[slot].push_back(AttrRef{i, attrs[i].offset});
        out->attr_format[i] = attrs[i].vertex_format;
        out->attr_dst_regid[i] = attrs[i].dst_regid;
    }
    out->attr_count = attr_count;

    uint32_t binding_count = 0u;
    for (uint32_t slot : slot_order) {
        auto &list = by_slot[slot];
        std::stable_sort(list.begin(), list.end(),
                         [](const AttrRef &a, const AttrRef &b) { return a.offset < b.offset; });
        const NMV2VertexSlotLayout &ly = slot_layouts[slot];
        for (size_t i = 0u; i < list.size();) {
            size_t end = i + 1u;
            while (end < list.size() && (list[end].offset - list[i].offset) <= (uint64_t)kNMV2MaxVfdAttrOffset) {
                ++end;
            }
            if (binding_count >= max_bindings) {
                return false;
            }
            const uint64_t base = (list[end - 1u].offset > (uint64_t)kNMV2MaxVfdAttrOffset)
                                      ? list[i].offset
                                      : 0ULL;
            const uint32_t b = binding_count++;
            out->binding_slot_map[b] = slot;
            out->binding_strides[b] = ly.valid ? ly.stride : 0u;
            out->binding_per_instance[b] = ly.valid ? ly.per_instance : 0u;
            if (ly.valid && ly.dynamic_stride) {
                out->binding_dynamic_stride_mask |= (1u << b);
            }
            out->binding_base_offsets[b] = base;
            if (base != 0ULL) {
                out->shifted = true;
            }
            for (size_t k = i; k < end; ++k) {
                const uint32_t orig = list[k].orig_idx;
                out->attr_binding[orig] = b;
                out->attr_offset[orig] = static_cast<uint32_t>(list[k].offset - base);
            }
            i = end;
        }
    }
    out->binding_count = binding_count;
    return true;
}

static inline void nm_v2_apply_vfd_binding_shift(
    uint64_t bound_offset,
    uint64_t bound_size,
    uint64_t base_shift,
    uint64_t *out_offset,
    uint64_t *out_size) {
    if (base_shift == 0ULL) {
        if (out_offset) *out_offset = bound_offset;
        if (out_size) *out_size = bound_size;
        return;
    }
    if (bound_offset > UINT64_MAX - base_shift || bound_size <= base_shift) {
        if (out_offset) *out_offset = bound_offset;
        if (out_size) *out_size = 0ULL;
        return;
    }
    if (out_offset) *out_offset = bound_offset + base_shift;
    if (out_size) *out_size = bound_size - base_shift;
}
