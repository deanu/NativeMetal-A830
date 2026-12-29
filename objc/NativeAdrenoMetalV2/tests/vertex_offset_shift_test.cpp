// SPDX-License-Identifier: MIT
#include "../NMV2VertexOffsetShift.h"

#include <cassert>
#include <cstdio>

int main() {
    // 1. Standard <= 4095 offsets stay unshifted with 1:1 bindings.
    {
        NMV2VertexSlotLayout layouts[31]{};
        layouts[0] = {16u, 0u, false, true};
        NMV2VertexAttrInput attrs[2] = {
            {0u, 0ULL, 1u, 0u},
            {0u, 4095ULL, 2u, 4u},
        };
        NMV2PackedVfdLayout out{};
        assert(nm_v2_pack_vfd_vertex_bindings(attrs, 2u, layouts, 31u, 32u, &out));
        assert(!out.shifted);
        assert(out.binding_count == 1u);
        assert(out.binding_slot_map[0] == 0u);
        assert(out.binding_base_offsets[0] == 0ULL);
        assert(out.attr_binding[0] == 0u && out.attr_offset[0] == 0u);
        assert(out.attr_binding[1] == 0u && out.attr_offset[1] == 4095u);
    }

    // 2. Single large offset (4096 and 591708) shifts base onto binding, relative offset <= 4095.
    {
        NMV2VertexSlotLayout layouts[31]{};
        layouts[0] = {12u, 0u, false, true};
        layouts[1] = {0u, 2u, true, true};
        NMV2VertexAttrInput attrs[4] = {
            {0u, 591708ULL, 10u, 0u},
            {1u, 0ULL, 11u, 4u},
            {1u, 65540ULL, 12u, 8u},
            {1u, 65544ULL, 13u, 12u},
        };
        NMV2PackedVfdLayout out{};
        assert(nm_v2_pack_vfd_vertex_bindings(attrs, 4u, layouts, 31u, 32u, &out));
        assert(out.shifted);
        assert(out.binding_count == 3u);

        // Binding 0: slot 0 shifted by 591708
        assert(out.binding_slot_map[0] == 0u);
        assert(out.binding_base_offsets[0] == 591708ULL);
        assert(out.binding_strides[0] == 12u);
        assert(out.attr_binding[0] == 0u && out.attr_offset[0] == 0u);

        // Binding 1: slot 1 unshifted window at 0 (dynamic stride, per_instance=2)
        assert(out.binding_slot_map[1] == 1u);
        assert(out.binding_base_offsets[1] == 0ULL);
        assert((out.binding_dynamic_stride_mask & (1u << 1u)) != 0u);
        assert(out.binding_per_instance[1] == 2u);
        assert(out.attr_binding[1] == 1u && out.attr_offset[1] == 0u);

        // Binding 2: slot 1 second window shifted by 65540 (attrs at 65540 & 65544 share it)
        assert(out.binding_slot_map[2] == 1u);
        assert(out.binding_base_offsets[2] == 65540ULL);
        assert((out.binding_dynamic_stride_mask & (1u << 2u)) != 0u);
        assert(out.binding_per_instance[2] == 2u);
        assert(out.attr_binding[2] == 2u && out.attr_offset[2] == 0u);
        assert(out.attr_binding[3] == 2u && out.attr_offset[3] == 4u);
    }

    // 3. Window spanning 4096 bytes splits into two bindings; 4095 stays in one.
    {
        NMV2VertexSlotLayout layouts[31]{};
        layouts[0] = {32u, 0u, false, true};
        NMV2VertexAttrInput attrs[2] = {
            {0u, 8192ULL, 1u, 0u},
            {0u, 8192ULL + 4095ULL, 2u, 4u},
        };
        NMV2PackedVfdLayout out{};
        assert(nm_v2_pack_vfd_vertex_bindings(attrs, 2u, layouts, 31u, 32u, &out));
        assert(out.binding_count == 1u);
        assert(out.binding_base_offsets[0] == 8192ULL);
        assert(out.attr_offset[0] == 0u && out.attr_offset[1] == 4095u);

        attrs[1].offset = 8192ULL + 4096ULL;
        assert(nm_v2_pack_vfd_vertex_bindings(attrs, 2u, layouts, 31u, 32u, &out));
        assert(out.binding_count == 2u);
        assert(out.binding_base_offsets[0] == 8192ULL);
        assert(out.binding_base_offsets[1] == 8192ULL + 4096ULL);
        assert(out.attr_binding[0] == 0u && out.attr_offset[0] == 0u);
        assert(out.attr_binding[1] == 1u && out.attr_offset[1] == 0u);
    }

    // 4. Exceeding max_bindings fails cleanly.
    {
        NMV2VertexSlotLayout layouts[31]{};
        layouts[0] = {16u, 0u, false, true};
        NMV2VertexAttrInput attrs[3] = {
            {0u, 0ULL, 1u, 0u},
            {0u, 10000ULL, 1u, 4u},
            {0u, 20000ULL, 1u, 8u},
        };
        NMV2PackedVfdLayout out{};
        assert(!nm_v2_pack_vfd_vertex_bindings(attrs, 3u, layouts, 31u, 2u, &out));
    }

    // 5. Runtime binding shift arithmetic & bounds clamping.
    {
        uint64_t off = 0, sz = 0;
        nm_v2_apply_vfd_binding_shift(16ULL, 100000ULL, 65540ULL, &off, &sz);
        assert(off == 65556ULL);
        assert(sz == 100000ULL - 65540ULL);

        // Shift >= bound size safely clamps size to 0.
        nm_v2_apply_vfd_binding_shift(16ULL, 4096ULL, 4096ULL, &off, &sz);
        assert(sz == 0ULL);

        // Overflowing bound_offset + base_shift safely clamps size to 0.
        nm_v2_apply_vfd_binding_shift(UINT64_MAX - 10ULL, 1000ULL, 100ULL, &off, &sz);
        assert(sz == 0ULL);
    }

    std::printf("PASS: vertex offset shift (>4095 B)\n");
    return 0;
}
