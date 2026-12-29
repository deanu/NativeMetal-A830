// SPDX-License-Identifier: MIT
// Host test of the Adreno 840 pass-mode rule, FastSync barriers and LRZ on the live emit route (A8XX instance, live
// config).
//
// Small-pass rule: a 1x pass the planner asked for in GMEM, with fewer than 5 draws and at most 512 x 512 pixels,
// is emitted in sysmem on the A840 and counted (nm_pm4_a8xx_get_a840_small_sysmem). Larger passes, passes with 5
// or more draws, the A830 on the same instance and the A740 on the A7XX instance keep GMEM.
// NATIVE_METAL_A840_SMALL_PASS_PIXELS=0 turns the rule off.
//
// Compositor rule: a 1x colour-only pass the planner asked for in GMEM whose colour targets are all persistent UBWC
// surfaces is emitted in sysmem on the A840, whatever its size and draw count, and counted
// (nm_pm4_a8xx_get_a840_compositor_sysmem); it is checked before the small-pass rule. A pass into a linear target
// keeps its mode. Every pass begun with a UBWC target is counted (nm_pm4_a8xx_get_a840_ubwc_passes).
// NATIVE_METAL_DISABLE_A840_COMPOSITOR_SYSMEM=1 turns the rule off; a small UBWC pass then falls to the small-pass
// rule.
//
// Both rules take only a pass that sets no viewport or scissor (iceland 0033, upstream's rule: every early sysmem
// rule requires !has_scissor_cmd). A scissored pass (a partial repaint: small, UBWC or both) keeps GMEM in every
// mode, where the scissor-union clip limits its tile work. The other cases set no viewport or scissor.
//
// FastSync (built in since iceland 0046, as upstream runs it since its pull request 69): an A840 barrier emits its
// cleans and invalidates back to back and waits once (the UCHE invalidate is followed by CP_WAIT_MEM_WRITES; no CCU
// invalidate follows a wait). The A830 on the same instance, and the A840 with NATIVE_METAL_DISABLE_FAST_SYNC=1
// (also when NATIVE_METAL_ENABLE_FAST_SYNC=1, 0035's opt-in, is set), emit the two-wait sequence (clean, wait,
// invalidate, wait). Checked on a sysmem pass and on a GMEM pass; nm_pm4_a8xx_get_a840_fast_sync_barriers counts and
// nm_pm4_a8xx_a840_fast_sync_enabled says the state.
//
// LRZ: a sysmem pass with a depth target runs with hardware LRZ on the A840, as on the A7XX chips, when the live
// config carries the LRZ scratch and tracker. The LRZ image registers hold the A840's layout (three slices, a
// block of 192 x 128 pixels; the expected numbers are what Mesa's fdl6_lrz_layout_init<A8XX> gives for chip
// 0x44050a31), GRAS_LRZ_BUFFER_SLICE_PITCH is written, the pass clears the LRZ image, its draws enable LRZ test
// and write, and the pass ends with the LRZ cache flush and both control registers at zero. A second pass that
// loads the same depth target reuses the slot without a clear. Counted by nm_pm4_a8xx_get_a840_lrz_passes. A
// depth target whose LRZ image does not fit a tracker slot, a colour-only pass, and the A830 get the stream they
// get without the LRZ config. NATIVE_METAL_DISABLE_LRZ=1 (the upstream switch) gives every chip that stream.
//
// Sysmem clear extent (iceland 0030): on the A840 the A2D clears of a sysmem pass cover its render area, not the
// whole target, so a 31 x 29 pass into 64 x 64 targets (nm-gpubench pass_fusion_matrix) leaves the pixels outside
// the render area alone; the pass_fusion_matrix count is modelled from the emitted clear rectangle and draw window.
// The A830 and the A740 keep the whole-target clear. NATIVE_METAL_DISABLE_A840_SYSMEM_CLEAR_AREA=1 turns it off.
// Scissored passes asked for in sysmem (WindowServer's every pass on the A840 since iceland 0045), linear or UBWC, with
// or without depth, clear the render area too.
//
// GMEM scissor clip (upstream code; iceland 0034): a GMEM pass scissored to a corner replays only the tiles that
// touch the scissor on the A840. NATIVE_METAL_DISABLE_GMEM_SCISSOR_CLIP=1 turns the clip off.
//
// Sysmem-first (iceland 0041): an A840 1x pass the planner asked for in GMEM that neither rule above takes, without
// framebuffer fetch, transient colour or memoryless depth, goes to sysmem when it sets no viewport or scissor (mode
// 1, built in), scissored ones too with NATIVE_METAL_A840_SYSMEM_FIRST=2; =0 is the stream before 0041. Counted by
// nm_pm4_a8xx_get_a840_sysmem_first (passes, and scissored passes it left in GMEM in mode 1).
//
// usage: a8xx_perf_rules_test on|off|comp-off|lrz-off|clear-off|clip-off|fsync-on|fsync-refused|fsync-off|fbd-off|fbd-all
//        |fbd-spm|first-off|first-2 [batch-dir]
//   first-off the caller has set only NATIVE_METAL_A840_SYSMEM_FIRST=0; first-2 only NATIVE_METAL_A840_SYSMEM_FIRST=2
//   (off: the caller has also set NATIVE_METAL_A840_SYSMEM_FIRST=0)
//   batch-dir: the A840 UBWC cases' batches are also written there (<case>.batch), for pm4_batch_to_rd and cffdump
//   on        built-in defaults (no switch in the environment)
//   comp-off  the caller has set only NATIVE_METAL_DISABLE_A840_COMPOSITOR_SYSMEM=1
//   lrz-off   the caller has set only NATIVE_METAL_DISABLE_LRZ=1
//   clear-off the caller has set only NATIVE_METAL_DISABLE_A840_SYSMEM_CLEAR_AREA=1
//   clip-off  the caller has set only NATIVE_METAL_DISABLE_GMEM_SCISSOR_CLIP=1
//   fsync-on  the caller has set only NATIVE_METAL_ENABLE_FAST_SYNC=1 (no effect since 0046: A840 barriers wait once)
//   fsync-refused  the caller has set NATIVE_METAL_ENABLE_FAST_SYNC=1 and NATIVE_METAL_DISABLE_FAST_SYNC=1 (two waits)
//   fsync-off the caller has set only NATIVE_METAL_DISABLE_FAST_SYNC=1 (0046's off switch: two waits)
//   off  the caller has set the six off switches; every pass must keep GMEM, every barrier the two-wait sequence,
//        no pass has LRZ, a sysmem pass asked by the planner clears the whole target, every GMEM tile is replayed
//   fbd-off   the caller has set only NATIVE_METAL_FB_FETCH_DRAIN=0
//   fbd-all   the caller has set only NATIVE_METAL_FB_FETCH_DRAIN=2
//   fbd-spm   the caller has set only NATIVE_METAL_FB_FETCH_SPM=1
// The switches are read once per process, so the states are separate runs.
//
// Framebuffer-fetch drain (iceland 0038; lenzhang/UniXNU-xiaomipad8pro Turnip patch 0007, MIT): in an A840 sysmem
// pass whose second pipeline reads colour attachment 0, the drain (CCU_CLEAN_COLOR, CCU_CLEAN_DEPTH,
// CACHE_INVALIDATE7, CCU_RESOLVE_CLEAN, CP_WAIT_MEM_WRITES, CP_WAIT_FOR_IDLE, CP_WAIT_FOR_ME) precedes exactly that
// pipeline's two draws by default, all four draws with NATIVE_METAL_FB_FETCH_DRAIN=2 and none with =0; never in a
// GMEM pass, a pass without a reading pipeline or on the A830. GRAS_SC_CNTL keeps FLUSH_PER_OVERLAP_AND_OVERWRITE
// unless NATIVE_METAL_FB_FETCH_SPM=1 (FLUSH_PER_OVERLAP). Every other mode runs it with the default (mode 1).

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "native_metal/command_batch.h"
#include "native_metal/resource_contract.h"
#include "pm4_a740/gmem_a740.h"
#include "pm4_a740/mesa_a740_regs.hpp"  // packet and event numbers (adreno_pm4.xml.h)
#include "pm4_a740/pm4_a740_cabi.h"
#include "pm4_a740/ubwc_a740.h"
#include "pm4_a8xx/pm4_a8xx_cabi.h"

// Defined by the A7XX instance (emitter.cpp); pm4_a740_cabi.h does not declare it.
extern "C" const char *nm_pm4_a740_last_error_detail(void);

namespace {

int g_fail = 0;
#define CHECK(cond, ...)                                                  \
    do {                                                                  \
        if (!(cond)) {                                                    \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);     \
            std::fprintf(stderr, __VA_ARGS__);                            \
            std::fprintf(stderr, "\n");                                   \
            ++g_fail;                                                     \
        }                                                                 \
    } while (0)

constexpr uint64_t kAsGen = 7;
constexpr uint64_t kColorVa = 0x0000000110000000ULL;
constexpr uint64_t kResolveVa = 0x000000011C000000ULL;
constexpr uint64_t kDepthVa = 0x0000000114000000ULL;
constexpr uint64_t kLrzVa = 0x0000000119000000ULL;
constexpr uint64_t kVsVa = 0x0000000118000000ULL;
constexpr uint64_t kFsVa = 0x0000000118100000ULL;

NmResourceDescriptor make_res(uint64_t id, uint16_t kind, uint64_t va, uint64_t size, uint16_t fmt = NM_FMT_NONE,
                              uint32_t w = 0, uint32_t h = 0, uint32_t stride = 0) {
    NmResourceDescriptor d{};
    d.token.id = id;
    d.token.generation = 1;
    d.token.kind = kind;
    d.gpu_addr.va = va;
    d.gpu_addr.address_space_generation = kAsGen;
    d.gpu_addr.size_bytes = size;
    d.gpu_addr.align_bytes = 4096;
    d.visibility.coherency_mode = NM_COHERENCY_OWNED_COHERENT;
    d.visibility.cpu_access_mask = 3;
    d.visibility.gpu_access_mask = 3;
    d.layout = NM_LAYOUT_LINEAR;
    d.pixel_format = fmt;
    d.width = w;
    d.height = h;
    d.stride_bytes = stride;
    return d;
}

std::vector<uint8_t> build_batch(const std::vector<NmCommandRecord> &cmds, const std::vector<NmResourceDescriptor> &ress,
                                 const std::vector<NmRelocEntry> &rels, const std::vector<uint8_t> &payload) {
    NmCommandBatchHeader hdr{};
    hdr.magic = NM_COMMAND_BATCH_MAGIC;
    hdr.abi_major = NM_COMMAND_BATCH_ABI_MAJOR;
    hdr.abi_minor = NM_COMMAND_BATCH_ABI_MINOR;
    hdr.header_bytes = sizeof(NmCommandBatchHeader);
    hdr.feature_bits = 1;
    hdr.backend_kind = NM_BACKEND_LINUX_MSM;
    hdr.flags = NM_BATCH_FLAG_RELEASE_NO_SAMPLING | NM_BATCH_FLAG_ALLOW_UBWC;
    hdr.address_space_generation = kAsGen;
    hdr.batch_id = 25;
    hdr.command_count = static_cast<uint32_t>(cmds.size());
    hdr.resource_count = static_cast<uint32_t>(ress.size());
    hdr.reloc_count = static_cast<uint32_t>(rels.size());
    uint32_t off = sizeof(NmCommandBatchHeader);
    hdr.commands_offset = off;
    hdr.commands_bytes = hdr.command_count * static_cast<uint32_t>(sizeof(NmCommandRecord));
    off += hdr.commands_bytes;
    hdr.resources_offset = off;
    hdr.resources_bytes = hdr.resource_count * static_cast<uint32_t>(sizeof(NmResourceDescriptor));
    off += hdr.resources_bytes;
    hdr.relocs_offset = off;
    hdr.relocs_bytes = hdr.reloc_count * static_cast<uint32_t>(sizeof(NmRelocEntry));
    off += hdr.relocs_bytes;
    hdr.fences_offset = off;
    hdr.fences_bytes = 0;
    hdr.payload_offset = off;
    hdr.payload_bytes = static_cast<uint32_t>(payload.size());
    off += hdr.payload_bytes;
    hdr.total_bytes = off;
    std::vector<uint8_t> out(off, 0);
    std::memcpy(out.data(), &hdr, sizeof(hdr));
    std::memcpy(out.data() + hdr.commands_offset, cmds.data(), hdr.commands_bytes);
    std::memcpy(out.data() + hdr.resources_offset, ress.data(), hdr.resources_bytes);
    if (!rels.empty()) std::memcpy(out.data() + hdr.relocs_offset, rels.data(), hdr.relocs_bytes);
    if (!payload.empty()) std::memcpy(out.data() + hdr.payload_offset, payload.data(), hdr.payload_bytes);
    const uint32_t crc = nm_command_batch_compute_checksum(out.data(), out.size());
    std::memcpy(out.data() + offsetof(NmCommandBatchHeader, checksum), &crc, sizeof(crc));
    return out;
}

struct Pipe {
    NmRenderPipelinePayload pl{};
    NmRenderPipelineMrtExtPayload mrt{};
    NmRenderPipelineLinkageExtPayload link{};
    NmRenderPipelineExt2Payload ext2{};
};

// A plain blended BGRA8 pipeline (the shape a8xx_pipe_limits_test uses, with a small fragment shader).
Pipe blend_pipe() {
    Pipe p;
    auto &pl = p.pl;
    pl.vs_va = kVsVa;
    pl.vs_constlen_vec4s = 20;
    pl.vs_instrlen = 19;
    pl.vs_full_regs = 15;
    pl.vs_branchstack = 2;
    pl.fs_va = kFsVa;
    pl.fs_constlen_vec4s = 16;
    pl.fs_instrlen = 8;
    pl.fs_full_regs = 8;
    pl.fs_branchstack = 2;
    pl.vpc_stride = 27;
    pl.pos_loc = 22;
    pl.psize_loc = 26;
    pl.num_nonpos_var = 22;
    pl.vs_out_count = 7;
    pl.vfd_vertex_regid = 0;
    pl.vfd_instance_regid = 0xFC;
    pl.ps_ij_persp_pixel_regid = 0;
    const uint32_t out_reg[4] = {0x03240322u, 0x03330331u, 0x0f2d0f35u, 0x00000104u};
    const uint32_t vpc_dst[2] = {0x0c080400u, 0x001a1610u};
    for (int i = 0; i < 4; ++i) pl.vs_out_reg[i] = out_reg[i];
    pl.vs_vpc_dst[0] = vpc_dst[0];
    pl.vs_vpc_dst[1] = vpc_dst[1];
    pl.cull_mode = NM_CULL_NONE;
    pl.front_facing_cw = 1;
    pl.sample_count = 1;
    pl.color_write_mask = 0xF;
    pl.blend_enable = 1;
    pl.src_rgb_factor = NM_BLEND_ONE;
    pl.dst_rgb_factor = NM_BLEND_ONE_MINUS_SRC_ALPHA;
    pl.rgb_blend_op = NM_BLEND_OP_ADD;
    pl.src_alpha_factor = NM_BLEND_ONE;
    pl.dst_alpha_factor = NM_BLEND_ONE_MINUS_SRC_ALPHA;
    pl.alpha_blend_op = NM_BLEND_OP_ADD;
    pl.mrt0_format = NM_FMT_BGRA8_UNORM;
    pl.ps_output_regid = 0x21;
    pl.ps_sysval_regs = 6;
    pl.fs_flags = (1u << 2); // half-precision MRT0 output

    p.mrt.mrt_count = 1;
    p.mrt.fs_depth_regid = 0xFC;
    p.mrt.fs_smask_regid = 0xFC;
    for (auto &m : p.mrt.mrts) m.ps_output_regid = 0xFC;
    p.mrt.mrts[0].pixel_format = NM_FMT_BGRA8_UNORM;
    p.mrt.mrts[0].color_write_mask = 0xF;
    p.mrt.mrts[0].blend_enable = 1;
    p.mrt.mrts[0].src_rgb_factor = NM_BLEND_ONE;
    p.mrt.mrts[0].dst_rgb_factor = NM_BLEND_ONE_MINUS_SRC_ALPHA;
    p.mrt.mrts[0].rgb_blend_op = NM_BLEND_OP_ADD;
    p.mrt.mrts[0].src_alpha_factor = NM_BLEND_ONE;
    p.mrt.mrts[0].dst_alpha_factor = NM_BLEND_ONE_MINUS_SRC_ALPHA;
    p.mrt.mrts[0].alpha_blend_op = NM_BLEND_OP_ADD;
    p.mrt.mrts[0].ps_output_regid = 0x21;
    p.mrt.mrts[0].ps_output_half = 1;

    auto &lk = p.link;
    lk.flags = NM_LINK_FLAG_HAS_VARMASK;
    lk.sp_out_reg_count = 4;
    lk.sp_vpc_dst_count = 2;
    lk.layer_loc = lk.viewport_loc = lk.primid_loc = lk.viewid_loc = 255;
    lk.fs_fragcoord_compmask = 0x3;
    lk.fs_face_regid = lk.fs_sample_id_regid = lk.fs_sample_mask_in_regid = 0xFC;
    lk.fs_coord_xy_regid = 0x2;
    lk.fs_coord_zw_regid = 0x4;
    lk.fs_stencilref_regid = 0xFC;
    for (auto &r : lk.fs_ij_regid) r = 0xFC;
    lk.fs_ij_regid[0] = 0;
    for (int i = 0; i < 4; ++i) lk.vs_out_reg[i] = out_reg[i];
    lk.vs_vpc_dst[0] = vpc_dst[0];
    lk.vs_vpc_dst[1] = vpc_dst[1];
    lk.vpc_ps_repl_mode[1] = 0x00000900u; // point coord
    lk.varmask[0] = 0x003f3333u;

    p.ext2.clip_dist_03_loc = 255;
    p.ext2.clip_dist_47_loc = 255;
    p.ext2.ext2_flags = NM_EXT2_FLAG_HAS_PSIZE;
    return p;
}

struct Pass {
    uint32_t mode;   // NmRenderMode the planner asked for
    uint32_t w, h;
    uint32_t draws;
    uint32_t load;   // NmLoadAction
    bool ubwc = false; // the colour target is a UBWC surface (flag plane first)
    bool depth = false;      // a stored Depth32Float target (TILED_6_3), cleared to 1.0; opaque draws test LESS and write
    bool depth_load = false; // the depth target is loaded instead of cleared
    uint32_t tw = 0, th = 0; // size of the targets when it differs from the render area w x h (0: w x h)
    uint32_t depth_fmt = NM_FMT_DEPTH32_FLOAT; // depth attachment format when depth is set
    bool depth_ubwc = false;                  // the depth target is a UBWC surface (NM_A840_UBWC_DEPTH shape)
    bool msaa = false;
    bool truncated_ds = false;
};

// BEGIN_PASS, BIND_RENDER_PIPELINE, SET_VIEWPORT_SCISSOR (only with `scissor`: viewport w x h, scissor `sc` or, when
// `sc` is null, w x h at 0,0), with a depth target SET_DEPTH_STENCIL_STATE, `draws` x DRAW (triangle strip, 4
// vertices), END_PASS. Without `scissor` the pass sets no viewport or scissor (Metal's defaults: the render area).
struct ScissorRect {
    uint32_t x, y, w, h;
};
std::vector<uint8_t> make_batch(const Pass &k, bool scissor = true, const ScissorRect *sc = nullptr) {
    Pipe p = blend_pipe();
    if (k.depth) { // opaque: a blending draw that writes depth turns LRZ write off for the pass
        p.pl.blend_enable = 0;
        p.mrt.mrts[0].blend_enable = 0;
    }
    const uint32_t tw = k.tw ? k.tw : k.w, th = k.th ? k.th : k.h;
    uint32_t stride = tw * 4u;
    uint64_t color_bytes = static_cast<uint64_t>(stride) * th;
    uint64_t layer_bytes = color_bytes;
    if (k.msaa) {
        NmA740Tiled63Layout layout{};
        CHECK(nm_a740_compute_tiled63_layout(tw, th, NM_FMT_BGRA8_UNORM, 4, 1, &layout) == NM_EMIT_OK, "4x layout");
        stride = layout.pixel_pitch;
        color_bytes = layout.total_bo_bytes;
        layer_bytes = layout.layer_size;
        p.pl.sample_count = 4;
    }
    if (k.ubwc) {
        NmA740Ubwc4Layout u{};
        CHECK(nm_a740_compute_ubwc4_layout(tw, th, NM_FMT_BGRA8_UNORM, 1, 1, 1, &u) == NM_EMIT_OK, "UBWC layout");
        stride = u.pixel_pitch;
        color_bytes = u.total_bo_bytes;
        layer_bytes = u.pixel_layer_size;
    }
    std::vector<NmResourceDescriptor> ress = {
        make_res(1, NM_RES_TEXTURE_2D, kColorVa, color_bytes, NM_FMT_BGRA8_UNORM, tw, th, stride),
    };
    if (k.ubwc) {
        ress[0].layout = NM_LAYOUT_UBWC_4;
        ress[0].visibility.capability_flags |= NM_VIS_UBWC_APPROVED_BY_BACKEND;
    }
    NmA740Tiled63Layout dl{};
    NmA740Ubwc4Layout du{};
    const uint16_t depth_fmt = static_cast<uint16_t>(k.depth_fmt);
    if (k.depth) {
        if (k.depth_ubwc) {
            CHECK(nm_a740_compute_ubwc4_layout(tw, th, depth_fmt, 1, 1, 1, &du) == NM_EMIT_OK, "UBWC depth layout");
            ress.push_back(make_res(4, NM_RES_TEXTURE_2D, kDepthVa, du.total_bo_bytes, depth_fmt, tw, th,
                                    du.pixel_pitch));
            ress.back().layout = NM_LAYOUT_UBWC_4;
            ress.back().visibility.capability_flags |= NM_VIS_UBWC_APPROVED_BY_BACKEND;
        } else {
            CHECK(nm_a740_compute_tiled63_layout(tw, th, depth_fmt, k.msaa ? 4 : 1, 1, &dl) == NM_EMIT_OK, "depth layout");
            ress.push_back(make_res(4, NM_RES_TEXTURE_2D, kDepthVa, dl.total_bo_bytes, depth_fmt, tw, th,
                                    dl.pixel_pitch));
            ress.back().layout = NM_LAYOUT_TILED_6_3;
        }
    }
    if (k.msaa) {
        ress.front().layout = NM_LAYOUT_TILED_6_3;
        ress.push_back(make_res(5, NM_RES_TEXTURE_2D, kResolveVa, tw * th * 4u, NM_FMT_BGRA8_UNORM, tw, th, tw * 4u));
    }
    const uint32_t vs_res = static_cast<uint32_t>(ress.size());
    ress.push_back(make_res(2, NM_RES_SHADER_BINARY, kVsVa, 4096));
    ress.push_back(make_res(3, NM_RES_SHADER_BINARY, kFsVa, 4096));
    std::vector<uint8_t> payload;
    auto push = [&](const void *v, size_t n) -> uint32_t {
        const uint32_t off = static_cast<uint32_t>(payload.size());
        payload.resize(off + n);
        std::memcpy(payload.data() + off, v, n);
        return off;
    };
    NmRenderPassBeginPayload rp{};
    rp.render_mode = k.mode;
    rp.color_count = 1;
    rp.sample_count = 1;
    rp.render_width = k.w;
    rp.render_height = k.h;
    rp.colors[0].va = kColorVa;
    rp.colors[0].size_bytes = ress[0].gpu_addr.size_bytes;
    rp.colors[0].width = tw;
    rp.colors[0].height = th;
    rp.colors[0].stride_bytes = stride;
    rp.colors[0].array_pitch_bytes = layer_bytes;
    rp.colors[0].pixel_format = NM_FMT_BGRA8_UNORM;
    rp.colors[0].layout = k.ubwc ? NM_LAYOUT_UBWC_4 : NM_LAYOUT_LINEAR;
    rp.colors[0].load_action = k.load;
    rp.colors[0].store_action = NM_STORE_ACTION_STORE;
    if (k.depth) {
        rp.has_depth_stencil = 1;
        rp.depth_stencil.va = kDepthVa;
        rp.depth_stencil.size_bytes = k.depth_ubwc ? du.total_bo_bytes : dl.total_bo_bytes;
        rp.depth_stencil.width = tw;
        rp.depth_stencil.height = th;
        rp.depth_stencil.stride_bytes = k.depth_ubwc ? du.pixel_pitch : dl.pixel_pitch;
        rp.depth_stencil.array_pitch_bytes = k.depth_ubwc ? du.pixel_layer_size : dl.layer_size;
        rp.depth_stencil.pixel_format = depth_fmt;
        rp.depth_stencil.layout = k.depth_ubwc ? NM_LAYOUT_UBWC_4 : NM_LAYOUT_TILED_6_3;
        rp.depth_stencil.load_action = k.depth_load ? NM_LOAD_ACTION_LOAD : NM_LOAD_ACTION_CLEAR;
        rp.depth_stencil.store_action = NM_STORE_ACTION_STORE;
        rp.depth_stencil.clear_value[0] = 0x3F800000u; // 1.0
        if (k.msaa) rp.depth_stencil.sample_count = 4;
        if ((depth_fmt == NM_FMT_DEPTH24_STENCIL8 || depth_fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8 ||
             depth_fmt == NM_FMT_STENCIL8) && !k.depth_load) {
            // Explicit stencil actions for packed and separate planes.
            rp.depth_stencil.flags = NM_ATT_FLAG_HAS_STENCIL_ACTIONS |
                ((static_cast<uint32_t>(NM_LOAD_ACTION_CLEAR) & NM_ATT_FLAG_STENCIL_LOAD_MASK)
                 << NM_ATT_FLAG_STENCIL_LOAD_SHIFT) |
                ((static_cast<uint32_t>(NM_STORE_ACTION_STORE) & NM_ATT_FLAG_STENCIL_STORE_MASK)
                 << NM_ATT_FLAG_STENCIL_STORE_SHIFT);
            rp.stencil_clear_value = 0x5Au;
        }
    }
    if (k.truncated_ds) {
        // Bound D32S8 with only the depth plane backed. The color clear still
        // runs the GMEM prepass when the caller requested SYSMEM.
        rp.depth_stencil.flags = NM_ATT_FLAG_HAS_STENCIL_ACTIONS;
        rp.depth_stencil.load_action = NM_LOAD_ACTION_DONT_CARE;
        rp.depth_stencil.store_action = NM_STORE_ACTION_DONT_CARE;
        rp.depth_stencil.size_bytes = ress[1].gpu_addr.size_bytes = uint64_t(dl.pixel_pitch) * th;
    }
    NmRenderPassAttachmentDesc dst{};
    if (k.msaa) {
        dst = rp.colors[0];
        dst.va = kResolveVa;
        dst.size_bytes = dst.array_pitch_bytes = tw * th * 4u;
        dst.stride_bytes = tw * 4u;
        dst.load_action = NM_LOAD_ACTION_DONT_CARE;
        dst.sample_count = 1;
        rp.sample_count = rp.colors[0].sample_count = 4;
        rp.colors[0].layout = NM_LAYOUT_TILED_6_3;
        rp.colors[0].flags = NM_ATT_FLAG_HAS_RESOLVE_TARGET;
        rp.colors[0].store_action = NM_STORE_ACTION_MULTISAMPLE_RESOLVE;
    }
    const uint32_t rp_off = push(&rp, sizeof(rp));
    if (k.msaa) push(&dst, sizeof(dst));
    const uint32_t pipe_off = push(&p.pl, sizeof(p.pl));
    push(&p.mrt, sizeof(p.mrt));
    push(&p.link, sizeof(p.link));
    push(&p.ext2, sizeof(p.ext2));
    const uint32_t pipe_bytes = static_cast<uint32_t>(payload.size()) - pipe_off;
    NmViewportScissorPayload vp{};
    vp.width = static_cast<float>(k.w);
    vp.height = static_cast<float>(k.h);
    vp.zfar = 1.0f;
    vp.scissor_x = sc ? sc->x : 0u;
    vp.scissor_y = sc ? sc->y : 0u;
    vp.scissor_w = sc ? sc->w : k.w;
    vp.scissor_h = sc ? sc->h : k.h;
    vp.viewport_count = 1;
    vp.guardband_horz = 511;
    vp.guardband_vert = 511;
    const uint32_t vp_off = push(&vp, sizeof(vp));
    NmDepthStencilPayload dss{};
    dss.depth_test_enable = 1;
    dss.depth_write_enable = 1;
    dss.depth_compare_func = NM_COMPARE_LESS;
    if (k.depth_fmt == NM_FMT_STENCIL8) {
        dss.depth_test_enable = dss.depth_write_enable = 0;
        dss.stencil_enable = 1;
    }
    const uint32_t dss_off = k.depth ? push(&dss, sizeof(dss)) : 0u;

    std::vector<NmCommandRecord> cmds;
    std::vector<NmRelocEntry> rels;
    {
        NmCommandRecord c{};
        c.opcode = NM_CMD_BEGIN_PASS;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        c.resource_start = 0;
        c.resource_count = vs_res;
        c.payload_offset = rp_off;
        c.payload_bytes = sizeof(rp) + (k.msaa ? sizeof(dst) : 0u);
        c.inline_args[0] = 1;
        c.inline_args[1] = 1;
        cmds.push_back(c);
        rels.push_back(NmRelocEntry{0, 0, 0, kColorVa, 2, 0});
        if (k.depth) rels.push_back(NmRelocEntry{0, 1, 0, kDepthVa, 2, 0});
        if (k.msaa) rels.push_back(NmRelocEntry{0, vs_res - 1u, 0, kResolveVa, 2, 0});
    }
    {
        NmCommandRecord c{};
        c.opcode = NM_CMD_BIND_RENDER_PIPELINE;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        c.resource_start = vs_res;
        c.resource_count = 2;
        c.payload_offset = pipe_off;
        c.payload_bytes = pipe_bytes;
        const uint32_t bind_ci = static_cast<uint32_t>(cmds.size());
        cmds.push_back(c);
        rels.push_back(NmRelocEntry{bind_ci, vs_res, 0, kVsVa, 4, 0});
        rels.push_back(NmRelocEntry{bind_ci, vs_res + 1u, 0, kFsVa, 4, 0});
    }
    if (scissor) {
        NmCommandRecord c{};
        c.opcode = NM_CMD_SET_VIEWPORT_SCISSOR;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        c.payload_offset = vp_off;
        c.payload_bytes = sizeof(vp);
        cmds.push_back(c);
    }
    if (k.depth) {
        NmCommandRecord c{};
        c.opcode = NM_CMD_SET_DEPTH_STENCIL_STATE;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        c.payload_offset = dss_off;
        c.payload_bytes = sizeof(dss);
        cmds.push_back(c);
    }
    for (uint32_t d = 0; d < k.draws; ++d) {
        NmCommandRecord c{};
        c.opcode = NM_CMD_DRAW_PRIMITIVES;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        c.inline_args[0] = NM_PRIM_TRIANGLE_STRIP;
        c.inline_args[1] = 0ULL | (4ULL << 32);
        c.inline_args[2] = 1ULL;
        cmds.push_back(c);
    }
    {
        NmCommandRecord c{};
        c.opcode = NM_CMD_END_PASS;
        c.flags = NM_CMD_FLAG_SAFE_SPLIT_POINT;
        c.pass_id = 1;
        c.inline_args[0] = 1;
        cmds.push_back(c);
    }
    return build_batch(cmds, ress, rels, payload);
}

NmPm4EmitConfig live_cfg(uint32_t chip) {
    NmPm4EmitConfig cfg{};
    cfg.max_dwords_per_ib = 1000000u; // rust/native-metal-v2-ffi DESKTOP_MAX_*
    cfg.max_bo_refs_per_ib = 65536u;
    cfg.max_relocs_per_ib = 1048576u;
    cfg.max_segments = 128u;
    cfg.chip_id = chip;
    cfg.flags = NM_PM4_EMIT_FLAG_GMEM_IB2 | NM_PM4_EMIT_FLAG_NO_RELOC_TABLES;
    return cfg;
}

// The LRZ part of the live config, as native-metal-v2-ffi builds it: a scratch BO cut into four tracker slots.
struct LrzScratch {
    uint32_t bytes;
    NmPm4LrzTracker tracker{};
    explicit LrzScratch(uint32_t scratch_bytes) : bytes(scratch_bytes) {
        tracker.slot_bytes = (bytes / NM_PM4_LRZ_MAX_SLOTS) & ~0xFFFu;
        for (uint32_t i = 0; i < NM_PM4_LRZ_MAX_SLOTS; ++i) {
            tracker.slots[i].lrz_buf_va = kLrzVa + static_cast<uint64_t>(i) * tracker.slot_bytes;
        }
    }
};

// Emits one batch on the instance of `chip`; the IB1 words are copied out before the borrowed result is released.
NmEmitStatus emit(uint32_t chip, bool gen8, const std::vector<uint8_t> &b, std::vector<uint32_t> *words,
                  LrzScratch *lrz = nullptr) {
    NmPm4EmitConfig cfg = live_cfg(chip);
    if (lrz) {
        cfg.lrz_scratch_va = kLrzVa;
        cfg.lrz_scratch_bytes = lrz->bytes;
        cfg.lrz_tracker = &lrz->tracker;
    }
    NmPm4SegmentedResult r{};
    const NmEmitStatus st = gen8 ? nm_pm4_a8xx_emit_batch_inprocess_borrowed(b.data(), b.size(), kAsGen, &cfg, &r)
                                 : nm_pm4_a740_emit_batch_inprocess_borrowed(b.data(), b.size(), kAsGen, &cfg, &r);
    if (words && st == NM_EMIT_OK && r.words) words->assign(r.words, r.words + r.word_count);
    if (gen8) nm_pm4_a8xx_release_borrowed(); else nm_pm4_a740_release_borrowed();
    return st;
}

struct ModeCase {
    const char *name;
    uint32_t chip;
    bool gen8;
    Pass pass;
    bool small_when_on;
    bool comp_when_on = false;       // taken by the compositor rule with the defaults
    bool small_when_comp_off = false; // with only the compositor switch set, the small-pass rule takes it
    bool scissored = false;           // the pass sets a viewport and scissor (a partial repaint): never an A840 rule's
};

// on: no switch set. comp_off: only NATIVE_METAL_DISABLE_A840_COMPOSITOR_SYSMEM=1 is set. sf_mode: the sysmem-first
// mode of this run (iceland 0041: 1 built in, 0 with NATIVE_METAL_A840_SYSMEM_FIRST=0 or in "off", 2 with =2): an
// A840 pass neither rule above takes goes to sysmem by it, unscissored in mode 1, every one in mode 2.
void test_pass_mode_rules(bool on, bool comp_off, uint32_t sf_mode, const char *batch_dir) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID, kA740 = 0x43050a01u;
    const ModeCase cases[] = {
        {"A840 256x256 1 draw load", kA840, true, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD}, true},
        {"A840 256x256 0 draws clear", kA840, true, {NM_RENDER_MODE_GMEM, 256, 256, 0, NM_LOAD_ACTION_CLEAR}, true},
        {"A840 512x512 4 draws load", kA840, true, {NM_RENDER_MODE_GMEM, 512, 512, 4, NM_LOAD_ACTION_LOAD}, true},
        {"A840 512x512 5 draws load", kA840, true, {NM_RENDER_MODE_GMEM, 512, 512, 5, NM_LOAD_ACTION_LOAD}, false},
        {"A840 528x512 1 draw load", kA840, true, {NM_RENDER_MODE_GMEM, 528, 512, 1, NM_LOAD_ACTION_LOAD}, false},
        {"A840 1024x768 1 draw clear", kA840, true, {NM_RENDER_MODE_GMEM, 1024, 768, 1, NM_LOAD_ACTION_CLEAR}, false},
        {"A830 256x256 1 draw load", kA830, true, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD}, true},
        {"A740 256x256 1 draw load", kA740, false, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD}, false},
        {"A840 UBWC 3392x2400 9 draws", kA840, true, {NM_RENDER_MODE_GMEM, 3392, 2400, 9, NM_LOAD_ACTION_LOAD, true},
         false, true, false},
        {"A840 UBWC 1024x768 1 clear", kA840, true, {NM_RENDER_MODE_GMEM, 1024, 768, 1, NM_LOAD_ACTION_CLEAR, true},
         false, true, false},
        {"A840 UBWC 256x256 1 draw", kA840, true, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD, true},
         false, true, true},
        {"A840 linear 3392x2400 9 draws", kA840, true, {NM_RENDER_MODE_GMEM, 3392, 2400, 9, NM_LOAD_ACTION_LOAD},
         false},
        // A740 linear (upstream bd92010 sends multi-tile persistent UBWC passes on the A7XX to sysmem).
        {"A740 linear 1024x768 9 draws", kA740, false, {NM_RENDER_MODE_GMEM, 1024, 768, 9, NM_LOAD_ACTION_LOAD},
         false},
        // Scissored passes (SET_VIEWPORT_SCISSOR in the pass): upstream's rule, both A840 rules leave them in GMEM.
        {"A840 256x256 1 draw scissored", kA840, true, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD},
         false, false, false, true},
        {"A840 512x512 4 draws scissored", kA840, true, {NM_RENDER_MODE_GMEM, 512, 512, 4, NM_LOAD_ACTION_LOAD},
         false, false, false, true},
        {"A840 UBWC 256x256 scissored", kA840, true, {NM_RENDER_MODE_GMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD, true},
         false, false, false, true},
        {"A840 UBWC 1024x768 scissored", kA840, true, {NM_RENDER_MODE_GMEM, 1024, 768, 1, NM_LOAD_ACTION_CLEAR, true},
         false, false, false, true},
        {"A840 UBWC 3392x2400 scissored", kA840, true, {NM_RENDER_MODE_GMEM, 3392, 2400, 9, NM_LOAD_ACTION_LOAD, true},
         false, false, false, true},
    };
    for (const auto &k : cases) {
        nm_pm4_a8xx_reset_pass_emit_stats();
        nm_pm4_a740_reset_pass_emit_stats();
        const std::vector<uint8_t> batch = make_batch(k.pass, k.scissored);
        const NmEmitStatus st = emit(k.chip, k.gen8, batch, nullptr);
        CHECK(st == NM_EMIT_OK, "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              k.gen8 ? nm_pm4_a8xx_last_error_detail() : nm_pm4_a740_last_error_detail());
        if (batch_dir && k.pass.ubwc && k.chip == kA840) {
            const std::string path = std::string(batch_dir) + "/ubwc_" + std::to_string(k.pass.w) + "x" +
                                     std::to_string(k.pass.h) + ".batch";
            std::FILE *f = std::fopen(path.c_str(), "wb");
            CHECK(f && std::fwrite(batch.data(), 1, batch.size(), f) == batch.size(), "write %s", path.c_str());
            if (f) std::fclose(f);
        }
        NmPm4PassEmitStats ps{};
        if (k.gen8) nm_pm4_a8xx_get_pass_emit_stats(&ps); else nm_pm4_a740_get_pass_emit_stats(&ps);
        const uint64_t small = nm_pm4_a8xx_get_a840_small_sysmem();
        const uint64_t comp = nm_pm4_a8xx_get_a840_compositor_sysmem();
        const uint64_t ubwc = nm_pm4_a8xx_get_a840_ubwc_passes();
        const bool want_comp = on && k.comp_when_on;
        const bool want_small = (on && k.small_when_on) || (comp_off && (k.small_when_on || k.small_when_comp_off));
        const bool first_cand = k.chip == kA840 && sf_mode != 0u && !want_comp && !want_small;
        const bool want_first = first_cand && (!k.scissored || sf_mode == 2u);
        const bool want_scis = first_cand && k.scissored && sf_mode == 1u;
        const bool want_sysmem = want_comp || want_small || want_first;
        const bool want_ubwc = k.pass.ubwc && k.chip == kA840;
        NmPm4A840SysmemFirstStats sf{};
        nm_pm4_a8xx_get_a840_sysmem_first(&sf);
        CHECK(ps.gmem_emitted == (want_sysmem ? 0u : 1u) && ps.sysmem_emitted == (want_sysmem ? 1u : 0u) &&
                  small == (want_small ? 1u : 0u) && comp == (want_comp ? 1u : 0u) && ubwc == (want_ubwc ? 1u : 0u) &&
                  sf.mode == sf_mode && sf.passes == (want_first ? 1u : 0u) && sf.scissor_gmem == (want_scis ? 1u : 0u),
              "%s: gmem=%llu sysmem=%llu a840_small=%llu a840_comp=%llu a840_ubwc=%llu sysmem_first mode=%u passes=%llu "
              "scissor_gmem=%llu, want %s (mode %u)", k.name,
              static_cast<unsigned long long>(ps.gmem_emitted), static_cast<unsigned long long>(ps.sysmem_emitted),
              static_cast<unsigned long long>(small), static_cast<unsigned long long>(comp),
              static_cast<unsigned long long>(ubwc), sf.mode, static_cast<unsigned long long>(sf.passes),
              static_cast<unsigned long long>(sf.scissor_gmem),
              want_comp ? "sysmem by the compositor rule" : want_small ? "sysmem by the small-pass rule"
              : want_first ? "sysmem by the sysmem-first rule" : "GMEM", sf_mode);
        std::printf("%-30s gmem=%llu sysmem=%llu a840_small=%llu a840_comp=%llu a840_ubwc=%llu first=%llu scis=%llu\n",
                    k.name, static_cast<unsigned long long>(ps.gmem_emitted),
                    static_cast<unsigned long long>(ps.sysmem_emitted), static_cast<unsigned long long>(small),
                    static_cast<unsigned long long>(comp), static_cast<unsigned long long>(ubwc),
                    static_cast<unsigned long long>(sf.passes), static_cast<unsigned long long>(sf.scissor_gmem));
    }
}

// One entry per type-7 packet of an IB1 stream: the opcode, and for CP_EVENT_WRITE7 the event.
struct Op {
    uint32_t opcode;
    uint32_t event;
};

std::vector<Op> decode_pkt7(const std::vector<uint32_t> &words) {
    std::vector<Op> ops;
    for (size_t i = 0; i < words.size();) {
        const uint32_t w = words[i];
        if ((w >> 28) == 7u) {
            const uint32_t count = w & 0x7FFFu;
            Op op{(w >> 16) & 0x7Fu, 0u};
            if (op.opcode == CP_EVENT_WRITE7 && count > 0u && i + 1u < words.size()) {
                op.event = (words[i + 1u] & CP_EVENT_WRITE7_0_EVENT__MASK) >> CP_EVENT_WRITE7_0_EVENT__SHIFT;
            }
            ops.push_back(op);
            i += 1u + count;
        } else if ((w >> 28) == 4u) {
            i += 1u + (w & 0x7Fu);
        } else {
            i += 1u;
        }
    }
    return ops;
}

void test_fast_sync(bool on) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID;
    CHECK(nm_pm4_a8xx_a840_fast_sync_enabled() == (on ? 1 : 0), "nm_pm4_a8xx_a840_fast_sync_enabled()=%d, want %d",
          nm_pm4_a8xx_a840_fast_sync_enabled(), on ? 1 : 0);
    struct {
        const char *name;
        uint32_t chip;
        Pass pass;
    } const cases[] = {
        {"A840 sysmem 256x256", kA840, {NM_RENDER_MODE_SYSMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD}},
        {"A840 GMEM 1024x768", kA840, {NM_RENDER_MODE_GMEM, 1024, 768, 5, NM_LOAD_ACTION_CLEAR}},
        {"A830 sysmem 256x256", kA830, {NM_RENDER_MODE_SYSMEM, 256, 256, 1, NM_LOAD_ACTION_LOAD}},
        {"A830 GMEM 1024x768", kA830, {NM_RENDER_MODE_GMEM, 1024, 768, 5, NM_LOAD_ACTION_CLEAR}},
    };
    for (const auto &k : cases) {
        nm_pm4_a8xx_reset_pass_emit_stats();
        std::vector<uint32_t> words;
        const NmEmitStatus st = emit(k.chip, true, make_batch(k.pass), &words);
        CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              nm_pm4_a8xx_last_error_detail());
        const std::vector<Op> ops = decode_pkt7(words);
        unsigned one_wait = 0, two_wait = 0, wfi = 0;
        for (size_t i = 0; i < ops.size(); ++i) {
            if (ops[i].opcode == CP_WAIT_FOR_IDLE) ++wfi;
            // One wait: the UCHE invalidate, then (after the blit cache clean, if any) CP_WAIT_MEM_WRITES.
            if (ops[i].opcode == CP_EVENT_WRITE7 && ops[i].event == CACHE_INVALIDATE7) {
                size_t j = i + 1u;
                if (j < ops.size() && ops[j].opcode == CP_EVENT_WRITE7 && ops[j].event == CCU_RESOLVE_CLEAN) ++j;
                if (j < ops.size() && ops[j].opcode == CP_WAIT_MEM_WRITES) ++one_wait;
            }
            // Two waits: CP_WAIT_MEM_WRITES, CP_WAIT_FOR_IDLE, then the CCU colour invalidate.
            if (ops[i].opcode == CP_WAIT_FOR_IDLE && i > 0u && ops[i - 1u].opcode == CP_WAIT_MEM_WRITES &&
                i + 1u < ops.size() && ops[i + 1u].opcode == CP_EVENT_WRITE7 &&
                ops[i + 1u].event == CCU_INVALIDATE_COLOR) {
                ++two_wait;
            }
        }
        const uint64_t counted = nm_pm4_a8xx_get_a840_fast_sync_barriers();
        const bool fast = on && (k.chip == kA840 || k.chip == kA830);
        CHECK(fast ? (one_wait >= 1u && two_wait == 0u && counted >= 1u)
                   : (one_wait == 0u && two_wait >= 1u && counted == 0u),
              "%s: one-wait barriers=%u two-wait barriers=%u counted=%llu, want %s", k.name, one_wait, two_wait,
              static_cast<unsigned long long>(counted), fast ? "FastSync" : "the two-wait sequence");
        std::printf("%-28s words=%u wait_for_idle=%u one-wait=%u two-wait=%u a840_fsync=%llu\n", k.name,
                    static_cast<unsigned>(words.size()), wfi, one_wait, two_wait,
                    static_cast<unsigned long long>(counted));
    }
}

// Register writes of an IB1 stream, in order: type-4 packets and CP_CONTEXT_REG_BUNCH pairs.
std::vector<std::pair<uint32_t, uint32_t>> reg_writes(const std::vector<uint32_t> &words) {
    std::vector<std::pair<uint32_t, uint32_t>> regs;
    for (size_t i = 0; i < words.size();) {
        const uint32_t w = words[i];
        if ((w >> 28) == 7u) {
            const uint32_t count = w & 0x7FFFu;
            if (((w >> 16) & 0x7Fu) == CP_CONTEXT_REG_BUNCH) {
                for (uint32_t j = 0; j + 1u < count && i + 2u + j < words.size(); j += 2u) {
                    regs.emplace_back(words[i + 1u + j], words[i + 2u + j]);
                }
            }
            i += 1u + count;
        } else if ((w >> 28) == 4u) {
            const uint32_t count = w & 0x7Fu;
            for (uint32_t j = 0; j < count && i + 1u + j < words.size(); ++j) {
                regs.emplace_back(((w >> 8) & 0x7FFFFu) + j, words[i + 1u + j]);
            }
            i += 1u + count;
        } else {
            i += 1u;
        }
    }
    return regs;
}

// A8XX offsets of the LRZ registers (a6xx.xml, variants A8XX-), written out so the check does not use the packers.
constexpr uint32_t kRegLrzCbCntl = 0x8101u, kRegLrzBase = 0x8104u, kRegLrzFcBase = 0x8106u, kRegLrzPitch = 0x8108u,
                   kRegLrzCntl2 = 0x810bu, kRegLrzDepthClear = 0x810du, kRegLrzDepthInfo = 0x810fu,
                   kRegLrzSlicePitch = 0x8110u, kRegLrzCntl = 0x8212u;

struct LrzStream {
    std::vector<std::pair<uint32_t, uint32_t>> regs;
    unsigned clears = 0, flushes = 0;
    explicit LrzStream(const std::vector<uint32_t> &words) : regs(reg_writes(words)) {
        for (const Op &op : decode_pkt7(words)) {
            if (op.opcode != CP_EVENT_WRITE7) continue;
            if (op.event == LRZ_CLEAR) ++clears;
            if (op.event == LRZ_FLUSH_INVALIDATE) ++flushes; // 0x26, the LRZ cache flush on A7XX and later
        }
    }
    bool wrote(uint32_t reg, uint32_t val) const {
        for (const auto &r : regs) {
            if (r.first == reg && r.second == val) return true;
        }
        return false;
    }
    bool wrote_bits(uint32_t reg, uint32_t bits) const {
        for (const auto &r : regs) {
            if (r.first == reg && (r.second & bits) == bits) return true;
        }
        return false;
    }
    // The last value written to `reg`; ~0 if it was never written.
    uint32_t last(uint32_t reg) const {
        uint32_t v = ~0u;
        for (const auto &r : regs) {
            if (r.first == reg) v = r.second;
        }
        return v;
    }
    // The LRZ image of a slot at `va`: base, pitch register, slice pitch, double-buffer pitch, fast-clear base.
    bool has_image(uint64_t va, uint32_t pitch_reg, uint32_t slice_pitch, uint32_t layer_bytes) const {
        const uint64_t fc = va + 2ULL * layer_bytes;
        return wrote(kRegLrzBase, static_cast<uint32_t>(va)) && wrote(kRegLrzBase + 1u, static_cast<uint32_t>(va >> 32)) &&
               wrote(kRegLrzPitch, pitch_reg) && wrote(kRegLrzSlicePitch, slice_pitch) &&
               wrote(kRegLrzCbCntl, layer_bytes) && wrote(kRegLrzFcBase, static_cast<uint32_t>(fc)) &&
               wrote(kRegLrzFcBase + 1u, static_cast<uint32_t>(fc >> 32));
    }
};

void test_lrz(bool lrz_on) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID, kA740 = 0x43050a01u;
    constexpr uint32_t kA840Scratch = 4u << 20, kUpstreamScratch = 2u << 20; // ffi lrz_scratch_bytes_for_chip
    constexpr uint32_t kLrzOn = A8XX_GRAS_LRZ_CNTL_ENABLE | A8XX_GRAS_LRZ_CNTL_LRZ_WRITE;
    struct {
        const char *name;
        uint32_t chip;
        bool gen8;
        Pass pass;
        uint32_t scratch;
        bool lrz; // LRZ runs with the built-in defaults
        // A840: GRAS_LRZ_BUFFER_PITCH value (PITCH in 64-byte units, ARRAY_PITCH in 256-byte units from bit 10),
        // slice pitch and layer size in bytes, from Mesa's fdl6_lrz_layout_init<A8XX> for chip 0x44050a31.
        uint32_t pitch_reg = 0, slice_pitch = 0, layer_bytes = 0;
    } const cases[] = {
        {"A840 depth 1024x768", kA840, true, {NM_RENDER_MODE_SYSMEM, 1024, 768, 3, NM_LOAD_ACTION_CLEAR, false, true},
         kA840Scratch, true, 0x00024002u, 12288u, 36864u},
        {"A840 depth 1008x600", kA840, true, {NM_RENDER_MODE_SYSMEM, 1008, 600, 3, NM_LOAD_ACTION_CLEAR, false, true},
         kA840Scratch, true, 0x0001e002u, 10240u, 30720u},
        {"A840 depth 3392x2400", kA840, true, {NM_RENDER_MODE_SYSMEM, 3392, 2400, 3, NM_LOAD_ACTION_CLEAR, false, true},
         kA840Scratch, true, 0x0011d005u, 97280u, 291840u},
        {"A840 depth 3392x2400 2 MiB", kA840, true,
         {NM_RENDER_MODE_SYSMEM, 3392, 2400, 3, NM_LOAD_ACTION_CLEAR, false, true}, kUpstreamScratch, false},
        {"A840 colour only 1024x768", kA840, true, {NM_RENDER_MODE_SYSMEM, 1024, 768, 3, NM_LOAD_ACTION_CLEAR},
         kA840Scratch, false},
        {"A830 depth 1024x768", kA830, true, {NM_RENDER_MODE_SYSMEM, 1024, 768, 3, NM_LOAD_ACTION_CLEAR, false, true},
         kA840Scratch, true, 0x00024002u, 12288u, 36864u},
        {"A740 depth 1024x768", kA740, false, {NM_RENDER_MODE_SYSMEM, 1024, 768, 3, NM_LOAD_ACTION_CLEAR, false, true},
         kUpstreamScratch, true},
    };
    for (const auto &k : cases) {
        const std::vector<uint8_t> batch = make_batch(k.pass);
        std::vector<uint32_t> plain, words;
        NmEmitStatus st = emit(k.chip, k.gen8, batch, &plain);
        CHECK(st == NM_EMIT_OK && !plain.empty(), "%s: emit without LRZ config rc=%d", k.name, static_cast<int>(st));
        nm_pm4_a8xx_reset_pass_emit_stats();
        LrzScratch lrz(k.scratch);
        st = emit(k.chip, k.gen8, batch, &words, &lrz);
        CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              k.gen8 ? nm_pm4_a8xx_last_error_detail() : nm_pm4_a740_last_error_detail());
        const uint64_t counted = nm_pm4_a8xx_get_a840_lrz_passes();
        const bool want = lrz_on && k.lrz;
        const LrzStream s(words);
        if (!want) {
            CHECK(words == plain && counted == 0u, "%s: stream %s the one without LRZ config, a840_lrz=%llu; want it "
                  "equal and 0", k.name, words == plain ? "equals" : "differs from",
                  static_cast<unsigned long long>(counted));
        } else if (k.chip == kA840 || k.chip == kA830) {
            CHECK(s.has_image(kLrzVa, k.pitch_reg, k.slice_pitch, k.layer_bytes),
                  "%s: LRZ image registers: pitch=0x%08x slice_pitch=%u cb_cntl=%u base=0x%08x fc=0x%08x", k.name,
                  s.last(kRegLrzPitch), s.last(kRegLrzSlicePitch), s.last(kRegLrzCbCntl), s.last(kRegLrzBase),
                  s.last(kRegLrzFcBase));
            CHECK(s.last(kRegLrzDepthInfo) != ~0u && s.wrote(kRegLrzDepthClear, 0x3F800000u) && s.clears == 1u,
                  "%s: depth info / clear value 1.0 / one LRZ_CLEAR (clears=%u)", k.name, s.clears);
            CHECK(s.wrote_bits(kRegLrzCntl, kLrzOn) && s.flushes >= 1u && s.last(kRegLrzCntl) == 0u &&
                      s.last(kRegLrzCntl2) == 0u,
                  "%s: draws with LRZ test and write, then flush and both controls 0 (flushes=%u cntl=0x%x "
                  "cntl2=0x%x)", k.name, s.flushes, s.last(kRegLrzCntl), s.last(kRegLrzCntl2));
            CHECK(counted == 1u, "%s: a840_lrz=%llu, want 1", k.name, static_cast<unsigned long long>(counted));
        } else {
            CHECK(words != plain && s.clears == 1u && counted == 0u, "%s: the A7XX instance keeps its LRZ and is not "
                  "counted as A840 (clears=%u a840_lrz=%llu)", k.name, s.clears,
                  static_cast<unsigned long long>(counted));
        }
        std::printf("%-30s words=%u (no LRZ config %u) lrz_clear=%u lrz_flush=%u a840_lrz=%llu\n", k.name,
                    static_cast<unsigned>(words.size()), static_cast<unsigned>(plain.size()), s.clears, s.flushes,
                    static_cast<unsigned long long>(counted));
    }
    if (!lrz_on) return;
    // Cross-pass reuse: the pass above again, then a pass that loads the same depth target, on one tracker.
    LrzScratch lrz(kA840Scratch);
    Pass p{NM_RENDER_MODE_SYSMEM, 1024, 768, 3, NM_LOAD_ACTION_CLEAR, false, true};
    NmEmitStatus st = emit(kA840, true, make_batch(p), nullptr, &lrz);
    CHECK(st == NM_EMIT_OK && lrz.tracker.slots[0].valid == 1u && lrz.tracker.slots[0].depth_va == kDepthVa,
          "reuse: first pass rc=%d leaves slot 0 valid=%u", static_cast<int>(st), lrz.tracker.slots[0].valid);
    nm_pm4_a8xx_reset_pass_emit_stats();
    p.load = NM_LOAD_ACTION_LOAD;
    p.depth_load = true;
    std::vector<uint32_t> words;
    st = emit(kA840, true, make_batch(p), &words, &lrz);
    const LrzStream s(words);
    CHECK(st == NM_EMIT_OK && s.has_image(kLrzVa, 0x00024002u, 12288u, 36864u) && s.clears == 0u &&
              s.wrote(kRegLrzDepthClear, 0x3F800000u) && s.wrote_bits(kRegLrzCntl, A8XX_GRAS_LRZ_CNTL_ENABLE) &&
              s.flushes >= 1u && s.last(kRegLrzCntl) == 0u && s.last(kRegLrzCntl2) == 0u &&
              nm_pm4_a8xx_get_a840_lrz_passes() == 1u,
          "reuse: second pass rc=%d clears=%u flushes=%u a840_lrz=%llu; want slot 0 reused without a clear",
          static_cast<int>(st), s.clears, s.flushes,
          static_cast<unsigned long long>(nm_pm4_a8xx_get_a840_lrz_passes()));
    std::printf("%-30s lrz_clear=%u lrz_flush=%u a840_lrz=%llu\n", "A840 depth load, slot reused", s.clears,
                s.flushes, static_cast<unsigned long long>(nm_pm4_a8xx_get_a840_lrz_passes()));
}

// Clear extent of a sysmem pass whose render area is smaller than its targets (iceland 0030). nm-gpubench's
// pass_fusion_matrix renders a 31 x 29 area (renderTargetWidth/Height, viewport and scissor) of 64 x 64 targets:
// pass 1 Clear + Store, pass 2 Load + Store, over a sentinel. Pixels outside the 32 x 32 tile "halo" must keep the
// sentinel; halo pixels may hold the sentinel or the clear colour. The checks below read the A2D clear rectangles
// (GRAS_A2D_DEST_BR) and the draw window (GRAS_SC_WINDOW_SCISSOR_BR) out of the emitted stream, mark the pixels of
// the 64 x 64 target the pass writes, and count them the way the scenario does. On the tablet (case ubpx1,
// 6 Dec) the A840 sysmem passes cleared the whole target: 3072 wrong pixels and 125 halo clear-colour pixels per
// combo, 24576 and 1000 over the 8 combos.
struct HaloCount {
    unsigned far = 0, halo_clear = 0;
};

HaloCount model_halo(uint32_t clr_x1, uint32_t clr_y1, uint32_t win_x1, uint32_t win_y1) {
    constexpr uint32_t S = 64, RW = 31, RH = 29, HALO = 32;
    HaloCount c;
    for (uint32_t y = 0; y < S; ++y) {
        for (uint32_t x = 0; x < S; ++x) {
            const bool cleared = x <= clr_x1 && y <= clr_y1;
            const bool drawn = x <= win_x1 && y <= win_y1 && x < RW && y < RH; // full-screen draw, viewport/scissor RW x RH
            if (x < RW && y < RH) continue;                                     // inside: the blend result
            if (!(cleared || drawn)) continue;                                  // keeps the sentinel
            if (x < HALO && y < HALO) ++c.halo_clear; else ++c.far;
        }
    }
    return c;
}

// rules_on: the small-pass and compositor rules are on (a GMEM pass of this size goes to sysmem on the A840).
// area_on: NATIVE_METAL_DISABLE_A840_SYSMEM_CLEAR_AREA is not set.
void test_clear_area(bool rules_on, bool area_on) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID, kA740 = 0x43050a01u;
    constexpr uint32_t G = NM_RENDER_MODE_GMEM, Y = NM_RENDER_MODE_SYSMEM, C = NM_LOAD_ACTION_CLEAR;
    // GMEM asked: the pass sets no viewport or scissor (render area 31 x 29 of 64 x 64 targets), so the A840 rules
    // may take it; the scissored one (pass_fusion_matrix's own shape) stays in GMEM (iceland 0033).
    struct {
        const char *name;
        uint32_t chip;
        bool gen8;
        Pass pass;
        bool scissored;
    } const cases[] = {
        {"A840 linear, GMEM asked", kA840, true, {G, 31, 29, 1, C, false, false, false, 64, 64}, false},
        {"A840 UBWC, GMEM asked", kA840, true, {G, 31, 29, 1, C, true, false, false, 64, 64}, false},
        {"A840 linear+depth, GMEM asked", kA840, true, {G, 31, 29, 1, C, false, true, false, 64, 64}, false},
        {"A840 UBWC+depth, GMEM asked", kA840, true, {G, 31, 29, 1, C, true, true, false, 64, 64}, false},
        {"A840 scissored, GMEM asked", kA840, true, {G, 31, 29, 1, C, false, false, false, 64, 64}, true},
        {"A840 linear, sysmem asked", kA840, true, {Y, 31, 29, 1, C, false, false, false, 64, 64}, true},
        {"A840 linear+depth, sysmem asked", kA840, true, {Y, 31, 29, 1, C, false, true, false, 64, 64}, true},
        // iceland I76S (0045): WindowServer on the A840 asks every pass in sysmem (NATIVE_METAL_FORCE_SYSMEM's
        // shape), scissored UBWC compositor passes included: they keep the render-area clear of 0030.
        {"A840 UBWC, sysmem asked", kA840, true, {Y, 31, 29, 1, C, true, false, false, 64, 64}, true},
        {"A840 UBWC+depth, sysmem asked", kA840, true, {Y, 31, 29, 1, C, true, true, false, 64, 64}, true},
        // NM_A840_D24S8 / NM_A840_UBWC_DEPTH shapes: packed D24S8 (combined stencil clear) and
        // UBWC D32F depth must emit cleanly in both modes (the "off" run exercises the GMEM path).
        {"A840 D24S8 depth, sysmem asked", kA840, true, {Y, 31, 29, 1, C, false, true, false, 64, 64, NM_FMT_DEPTH24_STENCIL8, false}, true},
        {"A840 D24S8 depth, GMEM asked", kA840, true, {G, 31, 29, 1, C, false, true, false, 64, 64, NM_FMT_DEPTH24_STENCIL8, false}, false},
        {"A840 UBWC depth, sysmem asked", kA840, true, {Y, 31, 29, 1, C, false, true, false, 64, 64, NM_FMT_DEPTH32_FLOAT, true}, true},
        {"A840 UBWC depth, GMEM asked", kA840, true, {G, 31, 29, 1, C, false, true, false, 64, 64, NM_FMT_DEPTH32_FLOAT, true}, false},
        {"A840 64x64 full area", kA840, true, {Y, 64, 64, 1, C}, true},
        {"A830 linear, sysmem asked", kA830, true, {Y, 31, 29, 1, C, false, false, false, 64, 64}, true},
        {"A740 linear, sysmem asked", kA740, false, {Y, 31, 29, 1, C, false, false, false, 64, 64}, true},
    };
    for (const auto &k : cases) {
        nm_pm4_a8xx_reset_pass_emit_stats();
        nm_pm4_a740_reset_pass_emit_stats();
        std::vector<uint32_t> words;
        const NmEmitStatus st = emit(k.chip, k.gen8, make_batch(k.pass, k.scissored), &words);
        CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              k.gen8 ? nm_pm4_a8xx_last_error_detail() : nm_pm4_a740_last_error_detail());
        NmPm4PassEmitStats ps{};
        if (k.gen8) nm_pm4_a8xx_get_pass_emit_stats(&ps); else nm_pm4_a740_get_pass_emit_stats(&ps);
        // The 31x29 depth pass with a UBWC colour target is not a compositor pass (it has depth); the small-pass
        // rule takes it.
        const bool sysmem = k.pass.mode == Y || (rules_on && k.chip == kA840 && !k.scissored);
        CHECK(ps.sysmem_emitted == (sysmem ? 1u : 0u) && ps.gmem_emitted == (sysmem ? 0u : 1u),
              "%s: gmem=%llu sysmem=%llu, want %s", k.name, static_cast<unsigned long long>(ps.gmem_emitted),
              static_cast<unsigned long long>(ps.sysmem_emitted), sysmem ? "sysmem" : "GMEM");
        if (!sysmem) {
            std::printf("%-34s GMEM (%s)\n", k.name, k.scissored ? "scissored" : "the rules are off");
            continue;
        }
        // A8XX: GRAS_A2D_DEST_BR 0x8506, GRAS_SC_WINDOW_SCISSOR_BR 0x8236; A7XX: 0x8406, 0x80f1 (a6xx.xml).
        const uint32_t reg_dest_br = k.gen8 ? 0x8506u : 0x8406u, reg_win_br = k.gen8 ? 0x8236u : 0x80f1u;
        const auto regs = reg_writes(words);
        std::vector<uint32_t> clears;
        size_t last_clear = 0;
        for (size_t i = 0; i < regs.size(); ++i) {
            if (regs[i].first == reg_dest_br) {
                clears.push_back(regs[i].second);
                last_clear = i;
            }
        }
        uint32_t win = ~0u;
        for (size_t i = last_clear; i < regs.size() && win == ~0u; ++i) {
            if (regs[i].first == reg_win_br) win = regs[i].second;
        }
        const uint32_t tw = k.pass.tw ? k.pass.tw : k.pass.w, th = k.pass.th ? k.pass.th : k.pass.h;
        // gen8: the render-area clear of 0030 applies to the A830 as well now that its FBF passes take sysmem.
        const bool clipped = area_on && (k.chip == kA840 || k.chip == kA830);
        const uint32_t want_x1 = (clipped ? std::min(k.pass.w, tw) : tw) - 1u;
        const uint32_t want_y1 = (clipped ? std::min(k.pass.h, th) : th) - 1u;
        const uint32_t want_br = want_x1 | (want_y1 << 16);
        bool rects_ok = clears.size() == (k.pass.depth ? 2u : 1u);
        for (uint32_t v : clears) rects_ok = rects_ok && v == want_br;
        const uint32_t win_want = (k.pass.w - 1u) | ((k.pass.h - 1u) << 16);
        CHECK(rects_ok && win == win_want,
              "%s: %zu A2D clear(s), first DEST_BR=0x%08x, window BR=0x%08x; want %u clear(s) to 0x%08x (%s), window "
              "0x%08x", k.name, clears.size(), clears.empty() ? 0u : clears[0], win, k.pass.depth ? 2u : 1u, want_br,
              clipped ? "the render area" : "the whole target", win_want);
        if (tw == 64u && th == 64u && k.pass.w == 31u && k.pass.h == 29u && !clears.empty() && win != ~0u) {
            const HaloCount h = model_halo(clears[0] & 0x3FFFu, (clears[0] >> 16) & 0x3FFFu, win & 0x3FFFu,
                                           (win >> 16) & 0x3FFFu);
            const unsigned want_far = clipped ? 0u : 3072u, want_halo = clipped ? 0u : 125u;
            CHECK(h.far == want_far && h.halo_clear == want_halo,
                  "%s: pass_fusion_matrix model: wrong %u px beyond the halo, %u halo clear-colour px; want %u, %u",
                  k.name, h.far, h.halo_clear, want_far, want_halo);
            std::printf("%-34s sysmem clear BR=(%u,%u) window BR=(%u,%u): beyond-halo wrong=%u halo_clear=%u%s\n",
                        k.name, clears[0] & 0x3FFFu, (clears[0] >> 16) & 0x3FFFu, win & 0x3FFFu, (win >> 16) & 0x3FFFu,
                        h.far, h.halo_clear, clipped ? "" : " (whole target cleared: the ubpx1 failure)");
        } else {
            std::printf("%-34s sysmem clear BR=0x%08x window BR=0x%08x\n", k.name, clears.empty() ? 0u : clears[0],
                        win);
        }
    }
    if (!g_fail) std::printf("PASS: A840 D24S8 + UBWC-depth pass modes and combined clears (batch 1)\n");
}

// GMEM scissor-union clip (upstream; iceland 0034 adds NATIVE_METAL_DISABLE_GMEM_SCISSOR_CLIP=1): a Load + Store
// GMEM pass whose draw is scissored to a 64 x 64 corner replays only the tiles that touch the scissor, so it writes
// GRAS_SC_WINDOW_SCISSOR_BR (one per replayed tile) fewer times than the same pass scissored to the whole target. With
// the switch both replay every tile. Checked on the A840, linear and UBWC (the clip widens to the UBWC block).
void test_gmem_scissor_clip(bool clip_on) {
    constexpr uint32_t kA840 = 0x44050a31u;
    struct {
        const char *name;
        uint32_t chip;
        bool gen8;
        Pass pass;
    } const cases[] = {
        {"A840 linear 3392x2400", kA840, true, {NM_RENDER_MODE_GMEM, 3392, 2400, 1, NM_LOAD_ACTION_LOAD}},
        {"A840 UBWC 3392x2400", kA840, true, {NM_RENDER_MODE_GMEM, 3392, 2400, 1, NM_LOAD_ACTION_LOAD, true}},
    };
    const ScissorRect corner{0u, 0u, 64u, 64u};
    for (const auto &k : cases) {
        const uint32_t reg_win_br = k.gen8 ? 0x8236u : 0x80f1u;
        unsigned tiles[2] = {0u, 0u}; // [0] scissor = whole target, [1] scissor = 64 x 64 corner
        for (int i = 0; i < 2; ++i) {
            nm_pm4_a8xx_reset_pass_emit_stats();
            nm_pm4_a740_reset_pass_emit_stats();
            std::vector<uint32_t> words;
            const NmEmitStatus st = emit(k.chip, k.gen8, make_batch(k.pass, true, i ? &corner : nullptr), &words);
            CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
                  k.gen8 ? nm_pm4_a8xx_last_error_detail() : nm_pm4_a740_last_error_detail());
            NmPm4PassEmitStats ps{};
            if (k.gen8) nm_pm4_a8xx_get_pass_emit_stats(&ps); else nm_pm4_a740_get_pass_emit_stats(&ps);
            CHECK(ps.gmem_emitted == 1u && ps.sysmem_emitted == 0u, "%s: gmem=%llu sysmem=%llu, want GMEM", k.name,
                  static_cast<unsigned long long>(ps.gmem_emitted), static_cast<unsigned long long>(ps.sysmem_emitted));
            for (const auto &r : reg_writes(words)) {
                if (r.first == reg_win_br) ++tiles[i];
            }
        }
        CHECK(tiles[0] > 1u && (clip_on ? tiles[1] < tiles[0] : tiles[1] == tiles[0]),
              "%s: window writes whole-target scissor=%u, corner scissor=%u; want %s", k.name, tiles[0], tiles[1],
              clip_on ? "fewer with the corner scissor" : "the same (clip off)");
        std::printf("%-30s tiles replayed: whole-target scissor %u, 64x64 corner scissor %u\n", k.name, tiles[0],
                    tiles[1]);
    }
}

// iceland FBF (0038): a 256 x 256 pass into a linear BGRA8 target: BEGIN_PASS, BIND plain, [viewport + scissor],
// DRAW, BIND B, DRAW, DRAW, BIND plain, DRAW, END_PASS. B reads colour attachment 0 (framebuffer fetch: fs_flags
// bits 8-15 = the colour mask) when `fetch`, else B is the plain pipeline again.
std::vector<uint8_t> make_fbf_batch(uint32_t render_mode, bool fetch, bool scissor, bool eight_draws = false,
                                    uint32_t ubwc_flags = 0, bool raster_order = false) {
    const uint32_t w = (eight_draws || ubwc_flags) ? 3392u : 256u, h = (eight_draws || ubwc_flags) ? 2400u : 256u;
    Pipe plain = blend_pipe();
    Pipe reader = blend_pipe();
    if (fetch) reader.pl.fs_flags |= (1u << 8);
    std::vector<NmResourceDescriptor> ress = {
        make_res(1, NM_RES_TEXTURE_2D, kColorVa, static_cast<uint64_t>(w) * h * 4u, NM_FMT_BGRA8_UNORM, w, h, w * 4u),
        make_res(2, NM_RES_SHADER_BINARY, kVsVa, 4096),
        make_res(3, NM_RES_SHADER_BINARY, kFsVa, 4096),
    };
    std::vector<uint8_t> payload;
    auto push = [&](const void *v, size_t n) -> uint32_t {
        const uint32_t off = static_cast<uint32_t>(payload.size());
        payload.resize(off + n);
        std::memcpy(payload.data() + off, v, n);
        return off;
    };
    NmRenderPassBeginPayload rp{};
    rp.render_mode = render_mode;
    rp.color_count = 1;
    rp.sample_count = 1;
    rp.render_width = w;
    rp.render_height = h;
    rp.colors[0].va = kColorVa;
    rp.colors[0].size_bytes = ress[0].gpu_addr.size_bytes;
    rp.colors[0].width = w;
    rp.colors[0].height = h;
    rp.colors[0].stride_bytes = w * 4u;
    rp.colors[0].array_pitch_bytes = static_cast<uint64_t>(w) * h * 4u;
    rp.colors[0].pixel_format = NM_FMT_BGRA8_UNORM;
    rp.colors[0].layout = NM_LAYOUT_LINEAR;
    rp.colors[0].load_action = eight_draws ? NM_LOAD_ACTION_CLEAR : NM_LOAD_ACTION_LOAD;
    rp.colors[0].store_action = NM_STORE_ACTION_STORE;
    if (ubwc_flags) {
        NmA740Ubwc4Layout u{};
        CHECK(nm_a740_compute_ubwc4_layout(w, h, NM_FMT_BGRA8_UNORM, 1, 1, 1, &u) == NM_EMIT_OK, "scanout layout");
        if (ubwc_flags & NM_VIS_EXTERNAL_SHARED) ress[0].token.kind = NM_RES_EXTERNAL_IOSURFACE;
        ress[0].visibility.capability_flags = ubwc_flags;
        rp.colors[0].layout = ress[0].layout = NM_LAYOUT_UBWC_4;
        rp.colors[0].stride_bytes = ress[0].stride_bytes = u.pixel_pitch;
        rp.colors[0].size_bytes = ress[0].gpu_addr.size_bytes = u.total_bo_bytes;
        rp.colors[0].array_pitch_bytes = u.pixel_layer_size;
    }
    const uint32_t rp_off = push(&rp, sizeof(rp));
    auto push_pipe = [&](const Pipe &p, uint32_t *bytes) -> uint32_t {
        const uint32_t off = push(&p.pl, sizeof(p.pl));
        push(&p.mrt, sizeof(p.mrt));
        push(&p.link, sizeof(p.link));
        push(&p.ext2, sizeof(p.ext2));
        *bytes = static_cast<uint32_t>(payload.size()) - off;
        return off;
    };
    uint32_t plain_bytes = 0u, reader_bytes = 0u;
    const uint32_t plain_off = push_pipe(plain, &plain_bytes);
    const uint32_t reader_off = push_pipe(reader, &reader_bytes);
    NmViewportScissorPayload vp{};
    vp.width = static_cast<float>(w);
    vp.height = static_cast<float>(h);
    vp.zfar = 1.0f;
    vp.scissor_w = w;
    vp.scissor_h = h;
    vp.viewport_count = 1;
    vp.guardband_horz = 511;
    vp.guardband_vert = 511;
    const uint32_t vp_off = push(&vp, sizeof(vp));

    std::vector<NmCommandRecord> cmds;
    std::vector<NmRelocEntry> rels;
    auto base = [](uint16_t opcode) {
        NmCommandRecord c{};
        c.opcode = opcode;
        c.flags = NM_CMD_FLAG_IN_UNSPLITTABLE_PASS;
        c.pass_id = 1;
        return c;
    };
    {
        NmCommandRecord c = base(NM_CMD_BEGIN_PASS);
        c.resource_start = 0;
        c.resource_count = 1;
        c.payload_offset = rp_off;
        c.payload_bytes = sizeof(rp);
        c.inline_args[0] = 1;
        c.inline_args[1] = 1;
        if (raster_order) c.inline_args[2] = NM_BEGIN_PASS_FLAG_RASTER_ORDER_FEEDBACK;
        cmds.push_back(c);
        rels.push_back(NmRelocEntry{0, 0, 0, kColorVa, 2, 0});
    }
    auto bind = [&](uint32_t off, uint32_t bytes) {
        NmCommandRecord c = base(NM_CMD_BIND_RENDER_PIPELINE);
        c.resource_start = 1;
        c.resource_count = 2;
        c.payload_offset = off;
        c.payload_bytes = bytes;
        const uint32_t ci = static_cast<uint32_t>(cmds.size());
        cmds.push_back(c);
        rels.push_back(NmRelocEntry{ci, 1, 0, kVsVa, 4, 0});
        rels.push_back(NmRelocEntry{ci, 2, 0, kFsVa, 4, 0});
    };
    auto draw = [&]() {
        NmCommandRecord c = base(NM_CMD_DRAW_PRIMITIVES);
        c.inline_args[0] = eight_draws ? NM_PRIM_TRIANGLE_LIST : NM_PRIM_TRIANGLE_STRIP;
        c.inline_args[1] = (eight_draws ? 3ULL : 4ULL) << 32;
        c.inline_args[2] = 1ULL;
        cmds.push_back(c);
    };
    if (eight_draws) {
        bind(reader_off, reader_bytes);
        constexpr uint64_t table = 0x120000000ULL;
        ress.push_back(make_res(4, NM_RES_BUFFER, table, 4096));
        NmCommandRecord bl = base(NM_CMD_SET_GRAPHICS_BINDLESS);
        bl.resource_start = 3;
        bl.resource_count = 1;
        bl.inline_args[0] = 1;
        bl.inline_args[1] = table;
        rels.push_back(NmRelocEntry{static_cast<uint32_t>(cmds.size()), 3, 0, table, 1, 0});
        cmds.push_back(bl);
        for (unsigned i = 0; i < 8; ++i) {
            if (i) {
                NmCommandRecord barrier = base(NM_CMD_BARRIER);
                barrier.inline_args[0] = 1;
                cmds.push_back(barrier);
            }
            draw();
        }
    } else {
        bind(plain_off, plain_bytes);
        if (scissor) {
            NmCommandRecord c = base(NM_CMD_SET_VIEWPORT_SCISSOR);
            c.payload_offset = vp_off;
            c.payload_bytes = sizeof(vp);
            cmds.push_back(c);
        }
        draw();
        bind(reader_off, reader_bytes);
        draw();
        draw();
        bind(plain_off, plain_bytes);
        draw();
    }
    {
        NmCommandRecord c{};
        c.opcode = NM_CMD_END_PASS;
        c.flags = NM_CMD_FLAG_SAFE_SPLIT_POINT;
        c.pass_id = 1;
        c.inline_args[0] = 1;
        cmds.push_back(c);
    }
    return build_batch(cmds, ress, rels, payload);
}


// The sampled image uses a bindless table alongside the non-bindless attachment.
void test_a830_fbf_table() {
    for (uint32_t mode : {NM_RENDER_MODE_GMEM, NM_RENDER_MODE_SYSMEM}) {
        const auto batch = make_fbf_batch(mode, true, false, true);
        auto cfg = live_cfg(NM_ADRENO830_CHIP_ID);
        NmPm4SegmentedResult r{};
        nm_pm4_a8xx_reset_pass_emit_stats();
        const auto rc = nm_pm4_a8xx_emit_batch_inprocess_borrowed(batch.data(), batch.size(), kAsGen, &cfg, &r);
        CHECK(rc == NM_EMIT_OK && r.segment_count == 1, "FBF emit: %d %s", rc, nm_pm4_a8xx_last_error_detail());
        if (rc != NM_EMIT_OK || r.segment_count != 1) {
            nm_pm4_a8xx_release_borrowed();
            continue;
        }
        NmPm4PassEmitStats ps{};
        nm_pm4_a8xx_get_pass_emit_stats(&ps);
        CHECK(ps.gmem_emitted == (mode == NM_RENDER_MODE_GMEM), "unexpected FBF pass mode");
        // Expand executable IB2 calls only. The other patches point at texture data.
        std::vector<uint32_t> words;
        unsigned descriptors = 0;
        uint32_t cursor = 0;
        for (uint32_t i = 0; i < r.ib2_patch_count; ++i) {
            const auto &patch = r.ib2_patches[i];
            if (!patch.ib1_word_offset || patch.ib1_word_offset >= r.word_count ||
                uint64_t(patch.ib2_word_offset) + patch.ib2_word_count > r.ib2_word_count) {
                CHECK(false, "out-of-range FBF patch");
                continue;
            }
            const auto at = patch.ib1_word_offset - 1;
            if ((r.words[at] >> 28) == 4 && ((r.words[at] >> 8) & 0x7ffff) == REG_A6XX_SP_PS_TEXMEMOBJ_BASE) {
                if (patch.ib2_word_count != 16) {
                    CHECK(false, "expected one color descriptor");
                    continue;
                }
                ++descriptors;
                const auto *tex = r.ib2_words + patch.ib2_word_offset;
                const uint64_t va = tex[0] | (uint64_t(tex[1] & A8XX_TEX_MEMOBJ_1_BASE_HI__MASK) << 32);
                const auto tile = tex[4] & A8XX_TEX_MEMOBJ_4_TILE_MODE__MASK;
                if (mode == NM_RENDER_MODE_GMEM) {
                    CHECK(tile == TILE6_2 && va == 0, "expected tile-local color 0");
                    CHECK(tex[6] & A8XX_TEX_MEMOBJ_6_TEX_LINE_OFFSET__MASK, "empty tile pitch");
                } else {
                    CHECK(tile == TILE6_LINEAR && va == kColorVa, "expected linear attachment VA");
                }
            }
            if ((r.words[at] >> 28) != 7 || ((r.words[at] >> 16) & 127) != CP_INDIRECT_BUFFER) continue;
            if (at < cursor || r.word_count - at < 4) {
                CHECK(false, "unordered or truncated IB2 call");
                continue;
            }
            words.insert(words.end(), r.words + cursor, r.words + at);
            auto body = r.ib2_words + patch.ib2_word_offset;
            words.insert(words.end(), body, body + patch.ib2_word_count);
            cursor = at + 4;
        }
        words.insert(words.end(), r.words + cursor, r.words + r.word_count);
        nm_pm4_a8xx_release_borrowed();
        unsigned updates = 0;
        unsigned tables = 0;
        for (auto [reg, value] : reg_writes(words)) {
            if (reg == REG_A7XX_SP_GFX_BINDLESS_BASE(1)) ++tables;
            if (reg == REG_A6XX_SP_GFX_BINDLESS_INVALIDATE && value == 1u) {
                ++updates;
                CHECK(updates == tables, "invalidate must follow the table bind");
            }
        }
        std::printf("8 draws: GMEM=%llu SYSMEM=%llu updates=%u\n",
                    (unsigned long long)ps.gmem_emitted, (unsigned long long)ps.sysmem_emitted, updates);
        CHECK(descriptors == (mode == NM_RENDER_MODE_GMEM ? 4u : 1u), "unexpected descriptor replay count");
        CHECK(descriptors == tables && updates == tables, "missing A830 graphics bindless invalidate");
    }
}

// The drain of 0038, packet for packet (IbWriter::emit_a840_sysmem_fb_feedback_drain).
bool is_fbf_drain_at(const std::vector<Op> &ops, size_t i) {
    if (i + 7u > ops.size()) return false;
    const auto ev = [&](size_t k, uint32_t e) { return ops[k].opcode == CP_EVENT_WRITE7 && ops[k].event == e; };
    return ev(i, CCU_CLEAN_COLOR) && ev(i + 1u, CCU_CLEAN_DEPTH) && ev(i + 2u, CACHE_INVALIDATE7) &&
           ev(i + 3u, CCU_RESOLVE_CLEAN) && ops[i + 4u].opcode == CP_WAIT_MEM_WRITES &&
           ops[i + 5u].opcode == CP_WAIT_FOR_IDLE && ops[i + 6u].opcode == CP_WAIT_FOR_ME;
}

bool is_draw_op(uint32_t opcode) {
    return opcode == CP_DRAW_INDX_OFFSET || opcode == CP_DRAW_INDIRECT || opcode == CP_DRAW_INDX_INDIRECT ||
           opcode == CP_DRAW_INDIRECT_MULTI || opcode == CP_DRAW_AUTO;
}

void test_a830_scanout_fetch() {
    constexpr uint32_t scanout = NM_VIS_EXTERNAL_SHARED | NM_VIS_SCANOUT_COMPATIBLE | NM_VIS_UBWC_APPROVED_BY_BACKEND;
    for (uint32_t chip : {NM_ADRENO830_CHIP_ID, NM_ADRENO830_CHIP_ID_KGSL}) {
        for (bool raster : {false, true}) {
            for (uint32_t flags : {scanout, scanout & ~NM_VIS_SCANOUT_COMPATIBLE, uint32_t(NM_VIS_UBWC_APPROVED_BY_BACKEND)}) {
                for (bool heavy : {false, true}) {
                    const auto batch = make_fbf_batch(NM_RENDER_MODE_GMEM, true, false, heavy, flags, raster);
                    auto cfg = live_cfg(chip);
                    NmPm4SegmentedResult r{};
                    nm_pm4_a8xx_reset_pass_emit_stats();
                    const auto rc = nm_pm4_a8xx_emit_batch_inprocess_borrowed(batch.data(), batch.size(), kAsGen, &cfg, &r);
                    CHECK(rc == NM_EMIT_OK, "scanout emit %d %s", rc, nm_pm4_a8xx_last_error_detail());
                    NmPm4PassEmitStats ps{};
                    nm_pm4_a8xx_get_pass_emit_stats(&ps);
                    const bool sys = flags == scanout && !heavy;
                    CHECK(ps.sysmem_emitted == sys && ps.gmem_emitted == !sys,
                          "scanout mode chip=%x flags=%x raster=%d heavy=%d", chip, flags, raster, heavy);
                    if (sys && rc == NM_EMIT_OK) {
                        const auto ops = decode_pkt7(std::vector<uint32_t>(r.words, r.words + r.word_count));
                        unsigned drains = 0;
                        for (size_t i = 0; i < ops.size(); ++i) drains += is_fbf_drain_at(ops, i);
                        CHECK(drains == 2, "two reading draws need two drains, got %u", drains);
                        NmA740Ubwc4Layout u{};
                        nm_a740_compute_ubwc4_layout(3392, 2400, NM_FMT_BGRA8_UNORM, 1, 1, 1, &u);
                        bool found = false;
                        for (uint32_t i = 0; i < r.ib2_patch_count; ++i) {
                            const auto &p = r.ib2_patches[i];
                            if (p.ib2_word_count != 16 || uint64_t(p.ib2_word_offset) + 16 > r.ib2_word_count) continue;
                            const auto *tex = r.ib2_words + p.ib2_word_offset;
                            const uint64_t pixels = tex[0] | (uint64_t(tex[1] & A8XX_TEX_MEMOBJ_1_BASE_HI__MASK) << 32);
                            const uint64_t meta = (tex[4] & A8XX_TEX_MEMOBJ_4_FLAG_LO__MASK) |
                                                  (uint64_t(tex[5] & A8XX_TEX_MEMOBJ_5_FLAG_HI__MASK) << 32);
                            found |= pixels == kColorVa + u.pixel_offset && meta == kColorVa &&
                                     (tex[4] & A8XX_TEX_MEMOBJ_4_FLAG) && (tex[4] & A8XX_TEX_MEMOBJ_4_TILE_MODE__MASK) == TILE6_3;
                        }
                        CHECK(found, "missing UBWC feedback descriptor");
                    }
                    nm_pm4_a8xx_release_borrowed();
                }
            }
        }
    }
}

// iceland FBF (0038). want_mode: the drain mode this run's environment asks for (0 off, 1 reading draws, 2 every draw
// of a reading pass); spm: NATIVE_METAL_FB_FETCH_SPM=1 is set. For each case: which IB1 draws the drain precedes
// (a drain counts for the first draw after it; each drain must be followed by a draw before the next drain), the
// counters, and the A840 sysmem pass's GRAS_SC_CNTL single-prim mode.
void test_fb_fetch_drain(uint32_t want_mode, bool spm) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID;
    constexpr uint32_t kRegGrasScCntl = 0x8230u; // A8XX GRAS_SC_CNTL (a6xx.xml, variants A8XX-)
    struct {
        const char *name;
        uint32_t chip;
        uint32_t mode;
        bool fetch;
        bool scissor;
        bool want_sysmem;
        unsigned drained[3]; // drained draws in modes 0, 1, 2 (of 4)
    } const cases[] = {
        {"A840 sysmem fetch pass", kA840, NM_RENDER_MODE_SYSMEM, true, false, true, {0u, 2u, 4u}},
        {"A840 sysmem fetch scissored", kA840, NM_RENDER_MODE_SYSMEM, true, true, true, {0u, 2u, 4u}},
        {"A840 sysmem plain pass", kA840, NM_RENDER_MODE_SYSMEM, false, false, true, {0u, 0u, 0u}},
        {"A840 GMEM fetch pass", kA840, NM_RENDER_MODE_GMEM, true, true, false, {0u, 0u, 0u}},
        {"A830 sysmem fetch pass", kA830, NM_RENDER_MODE_SYSMEM, true, false, true, {0u, 2u, 4u}},
        {"A830 GMEM fetch pass", kA830, NM_RENDER_MODE_GMEM, true, false, false, {0u, 0u, 0u}},
    };
    for (const auto &k : cases) {
        nm_pm4_a8xx_reset_pass_emit_stats();
        std::vector<uint32_t> words;
        const NmEmitStatus st = emit(k.chip, true, make_fbf_batch(k.mode, k.fetch, k.scissor), &words);
        CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              nm_pm4_a8xx_last_error_detail());
        NmPm4PassEmitStats ps{};
        nm_pm4_a8xx_get_pass_emit_stats(&ps);
        CHECK(ps.sysmem_emitted == (k.want_sysmem ? 1u : 0u) && ps.gmem_emitted == (k.want_sysmem ? 0u : 1u),
              "%s: gmem=%llu sysmem=%llu, want %s", k.name, static_cast<unsigned long long>(ps.gmem_emitted),
              static_cast<unsigned long long>(ps.sysmem_emitted), k.want_sysmem ? "sysmem" : "GMEM");
        const std::vector<Op> ops = decode_pkt7(words);
        unsigned drains = 0u, draws = 0u, drained = 0u, orphan = 0u;
        bool pending = false;
        for (size_t i = 0; i < ops.size(); ++i) {
            if (is_fbf_drain_at(ops, i)) {
                if (pending) ++orphan;
                pending = true;
                ++drains;
                i += 6u;
                continue;
            }
            if (is_draw_op(ops[i].opcode)) {
                ++draws;
                if (pending) ++drained;
                pending = false;
            }
        }
        if (pending) ++orphan;
        NmPm4A840FbFetchDrainStats fs{};
        nm_pm4_a8xx_get_a840_fb_fetch_drain(&fs);
        const unsigned want = k.drained[want_mode];
        const bool gen8_sys = (k.chip == kA840 || k.chip == kA830) && k.want_sysmem;
        const uint64_t want_fetch = (gen8_sys && k.fetch) ? 2u : 0u;
        const uint64_t want_passes = (gen8_sys && k.fetch) ? 1u : 0u;
        CHECK(fs.mode == want_mode && fs.spm_overlap == (spm ? 1u : 0u), "%s: mode=%u spm=%u, want mode=%u spm=%u",
              k.name, fs.mode, fs.spm_overlap, want_mode, spm ? 1u : 0u);
        CHECK(drained == want && drains == want && orphan == 0u && (!k.want_sysmem || draws == 4u) &&
                  fs.drained_draws == want && fs.fetch_draws == want_fetch && fs.passes == want_passes,
              "%s: IB1 draws=%u drains=%u drained draws=%u orphan drains=%u counted drained=%llu fetch=%llu "
              "passes=%llu; want %u drained, fetch=%llu passes=%llu",
              k.name, draws, drains, drained, orphan, static_cast<unsigned long long>(fs.drained_draws),
              static_cast<unsigned long long>(fs.fetch_draws), static_cast<unsigned long long>(fs.passes), want,
              static_cast<unsigned long long>(want_fetch), static_cast<unsigned long long>(want_passes));
        if (want_mode == 1u && want == 2u) {
            // Mode 1: the drains precede exactly the two draws of the reading pipeline (the 2nd and 3rd).
            unsigned n = 0u, mask = 0u;
            bool p = false;
            for (size_t i = 0; i < ops.size(); ++i) {
                if (is_fbf_drain_at(ops, i)) {
                    p = true;
                    i += 6u;
                    continue;
                }
                if (is_draw_op(ops[i].opcode)) {
                    if (p) mask |= 1u << n;
                    p = false;
                    ++n;
                }
            }
            CHECK(mask == 0x6u, "%s: drained draw mask=0x%x, want 0x6 (the reading pipeline's two draws)", k.name,
                  mask);
        }
        uint32_t spm_field = ~0u;
        if (k.chip == kA840 && k.want_sysmem) {
            for (const auto &r : reg_writes(words)) {
                if (r.first == kRegGrasScCntl) spm_field = (r.second & A8XX_GRAS_SC_CNTL_SINGLE_PRIM_MODE__MASK) >>
                                                           A8XX_GRAS_SC_CNTL_SINGLE_PRIM_MODE__SHIFT;
            }
            const uint32_t want_spm = !k.fetch ? static_cast<uint32_t>(NO_FLUSH)
                                      : spm   ? static_cast<uint32_t>(FLUSH_PER_OVERLAP)
                                              : static_cast<uint32_t>(FLUSH_PER_OVERLAP_AND_OVERWRITE);
            CHECK(spm_field == want_spm, "%s: GRAS_SC_CNTL single_prim_mode=%u, want %u", k.name, spm_field, want_spm);
        }
        std::printf("%-30s draws=%u drains=%u drained=%u fbd=%llu fetch_draws=%llu passes=%llu spm=%d\n", k.name, draws,
                    drains, drained, static_cast<unsigned long long>(fs.drained_draws),
                    static_cast<unsigned long long>(fs.fetch_draws), static_cast<unsigned long long>(fs.passes),
                    spm_field == ~0u ? -1 : static_cast<int>(spm_field));
    }
}

// iceland NMPERF (0041): the A840 sysmem-first rule beyond the pass-mode table: a large linear pass and a depth pass
// the planner asked for in GMEM go to sysmem (mode 1 and 2), a scissored one only in mode 2 (counted as scissor_gmem
// in mode 1), a framebuffer-fetch pass keeps GMEM in every mode, the A830 on the same instance keeps GMEM, a pass the
// planner asked for in sysmem is not counted. sf_mode: this run's mode (0, 1, 2).
void test_sysmem_first(uint32_t sf_mode) {
    constexpr uint32_t kA840 = 0x44050a31u, kA830 = NM_ADRENO830_CHIP_ID;
    constexpr uint32_t G = NM_RENDER_MODE_GMEM, Y = NM_RENDER_MODE_SYSMEM, L = NM_LOAD_ACTION_LOAD;
    struct {
        const char *name;
        uint32_t chip;
        int kind; // 0 make_batch, 1 make_fbf_batch with a reading pipeline
        Pass pass;
        bool scissored;
        bool want_first[3]; // taken by the rule in modes 0, 1, 2
        bool want_scis[3];  // counted as a scissored pass kept in GMEM in modes 0, 1, 2
        bool asked_sysmem;
    } const cases[] = {
        {"A840 linear 3392x2400 9 draws", kA840, 0, {G, 3392, 2400, 9, L}, false, {false, true, true},
         {false, false, false}, false},
        {"A840 linear 3392x2400 scissored", kA840, 0, {G, 3392, 2400, 9, L}, true, {false, false, true},
         {false, true, false}, false},
        {"A840 depth 1024x768 6 draws", kA840, 0, {G, 1024, 768, 6, NM_LOAD_ACTION_CLEAR, false, true}, false,
         {false, true, true}, {false, false, false}, false},
        {"A840 fetch pass unscissored", kA840, 1, {G, 0, 0, 0, L}, false, {false, false, false}, {false, false, false},
         false},
        {"A840 fetch pass scissored", kA840, 1, {G, 0, 0, 0, L}, true, {false, false, false}, {false, false, false},
         false},
        {"A840 sysmem asked 3392x2400", kA840, 0, {Y, 3392, 2400, 9, L}, false, {false, false, false},
         {false, false, false}, true},
        {"A830 linear 3392x2400 9 blended draws", kA830, 0, {G, 3392, 2400, 9, L}, false, {false, false, false},
         {false, false, false}, false},
    };
    for (const auto &k : cases) {
        nm_pm4_a8xx_reset_pass_emit_stats();
        std::vector<uint32_t> words;
        const std::vector<uint8_t> batch =
            k.kind == 1 ? make_fbf_batch(k.pass.mode, true, k.scissored) : make_batch(k.pass, k.scissored);
        const NmEmitStatus st = emit(k.chip, true, batch, &words);
        CHECK(st == NM_EMIT_OK && !words.empty(), "%s: emit rc=%d [%s]", k.name, static_cast<int>(st),
              nm_pm4_a8xx_last_error_detail());
        NmPm4PassEmitStats ps{};
        nm_pm4_a8xx_get_pass_emit_stats(&ps);
        NmPm4A840SysmemFirstStats sf{};
        nm_pm4_a8xx_get_a840_sysmem_first(&sf);
        const bool first = k.want_first[sf_mode];
        const bool scis = k.want_scis[sf_mode];
        const bool sysmem = first || k.asked_sysmem;
        CHECK(sf.mode == sf_mode && sf.passes == (first ? 1u : 0u) && sf.scissor_gmem == (scis ? 1u : 0u) &&
                  ps.sysmem_emitted == (sysmem ? 1u : 0u) && ps.gmem_emitted == (sysmem ? 0u : 1u),
              "%s: mode=%u passes=%llu scissor_gmem=%llu gmem=%llu sysmem=%llu; want mode %u, %s%s", k.name, sf.mode,
              static_cast<unsigned long long>(sf.passes), static_cast<unsigned long long>(sf.scissor_gmem),
              static_cast<unsigned long long>(ps.gmem_emitted), static_cast<unsigned long long>(ps.sysmem_emitted),
              sf_mode, sysmem ? "sysmem" : "GMEM", first ? " by the rule" : scis ? ", counted scissored" : "");
        std::printf("%-34s mode=%u first=%llu scis=%llu gmem=%llu sysmem=%llu words=%u\n", k.name, sf.mode,
                    static_cast<unsigned long long>(sf.passes), static_cast<unsigned long long>(sf.scissor_gmem),
                    static_cast<unsigned long long>(ps.gmem_emitted), static_cast<unsigned long long>(ps.sysmem_emitted),
                    static_cast<unsigned>(words.size()));
    }
}

void test_a830_msaa() {
    for (auto mode : {NM_RENDER_MODE_GMEM, NM_RENDER_MODE_SYSMEM}) {
        for (auto fmt : {NM_FMT_NONE, NM_FMT_STENCIL8, NM_FMT_DEPTH32_FLOAT_STENCIL8}) {
            Pass pass{mode, 2880, 480, 18, NM_LOAD_ACTION_CLEAR};
            pass.msaa = true;
            pass.depth = fmt != NM_FMT_NONE;
            pass.depth_fmt = fmt;
            std::vector<uint32_t> words;
            const auto st = emit(NM_ADRENO830_CHIP_ID, true, make_batch(pass), &words);
            CHECK(st == NM_EMIT_OK && !words.empty(), "4x resolve mode=%u status=%d", mode, st);
            // Independent A8XX offsets from a6xx.xml. SYSMEM clears via a GMEM store
            // to the 4x source before resolving through A2D to the 1x destination.
            const auto regs = reg_writes(words);
            auto seen = [&](uint32_t reg, uint32_t value) {
                for (auto [r, v] : regs) if (r == reg && v == value) return true;
                return false;
            };
            for (auto [r, v] : regs) {
                CHECK(r != 0, "Gen7 placeholder leaked");
                if (r == 0x8822) CHECK(!(v & (1u << 11)), "unexpected MRT compression");
            }
            for (auto r : {0x8232, 0x8233, 0x8802, 0x8803, 0xb300, 0xb301})
                CHECK(seen(r, 2), "missing 4x register %x", r);
            auto address = [&](uint32_t reg, uint64_t va) {
                bool found = false;
                for (size_t i = 0; i < regs.size(); ++i) {
                    if (regs[i].first != reg) continue;
                    found = true;
                    CHECK(i + 1 < regs.size() && regs[i + 1].first == reg + 1 &&
                          (regs[i].second | (uint64_t(regs[i + 1].second) << 32)) == va,
                          "bad write target %x", reg);
                }
                CHECK(found, "missing write target %x", reg);
            };
            address(0x8825, kColorVa);
            CHECK(seen(0x8823, 46080 / 64) && seen(0x8824, 22118400 / 64), "4x pitch/layer");
            if (pass.depth) {
                address(0x8875, kDepthVa);
                address(0x8884, kDepthVa + (fmt == NM_FMT_STENCIL8 ? 0u : 22118400u));
            }
            if (!pass.depth) address(0x88d8, mode == NM_RENDER_MODE_GMEM ? kResolveVa : kColorVa);
            if (mode == NM_RENDER_MODE_SYSMEM) address(0x8c18, kResolveVa);
            if (fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
                pass.truncated_ds = true;
                words.clear();
                auto bad = emit(NM_ADRENO830_CHIP_ID, true, make_batch(pass), &words);
                CHECK(bad != NM_EMIT_OK, "truncated 4x D32S8 accepted mode=%u", mode);
            }

            // A830 L1 SKIP_SAVE_RESTORE preemption: both GMEM passes and SYSMEM 4x MSAA GMEM clear
            // prepasses MUST install a valid CP_SET_AMBLE(BIN_PREAMBLE_AMBLE_TYPE) IB2 restoring
            // GMEM CCU/VPC + RB_BUFFER_CNTL(0) + RB_CLEAR_TARGET(GMEM) + pass MRT state (without
            // CP_THREAD_CONTROL / CP_SET_MARKER / CP_INDIRECT_BUFFER / WFI), and disarm it at epilogue.
            {
                pass.truncated_ds = false;
                const auto b = make_batch(pass);
                auto cfg = live_cfg(NM_ADRENO830_CHIP_ID);
                NmPm4SegmentedResult r{};
                const auto rc = nm_pm4_a8xx_emit_batch_inprocess_borrowed(b.data(), b.size(), kAsGen, &cfg, &r);
                CHECK(rc == NM_EMIT_OK && r.segment_count == 1u, "amble check emit failed mode=%u fmt=%u", mode, fmt);
                if (rc == NM_EMIT_OK && r.segment_count == 1u) {
                    const uint32_t amble_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_SET_AMBLE), 3u);
                    unsigned bin_set_count = 0u;
                    unsigned bin_clear_after_set = 0u;
                    for (uint32_t i = 0; i < r.ib2_patch_count; ++i) {
                        const auto &p = r.ib2_patches[i];
                        if (p.ib1_word_offset == 0u || p.ib1_word_offset + 2u >= r.word_count) continue;
                        if (r.words[p.ib1_word_offset - 1u] != amble_hdr) continue;
                        const uint32_t meta = r.words[p.ib1_word_offset + 2u];
                        const uint32_t atype = (meta >> 20u) & 0x3u;
                        const uint32_t adw = meta & 0xFFFFFu;
                        CHECK(atype == BIN_PREAMBLE_AMBLE_TYPE && adw == p.ib2_word_count,
                              "bad CP_SET_AMBLE metadata 0x%x vs count %u", meta, p.ib2_word_count);
                        CHECK(uint64_t(p.ib2_word_offset) + p.ib2_word_count <= r.ib2_word_count,
                              "CP_SET_AMBLE IB2 slice OOB");
                        ++bin_set_count;
                        // Inspect the BIN_PREAMBLE IB2 contents.
                        std::vector<uint32_t> amble_words(
                            r.ib2_words + p.ib2_word_offset,
                            r.ib2_words + p.ib2_word_offset + p.ib2_word_count);
                        const auto aregs = reg_writes(amble_words);
                        const auto want_buf = RB_BUFFER_CNTL(A8XX, .dword = 0u);
                        const auto want_clr = RB_CLEAR_TARGET(A8XX, .clear_mode = CLEAR_MODE_GMEM);
                        const auto want_ccu = RB_CCU_CACHE_CNTL(A8XX, .dword = 0u);
                        bool has_buf_cntl_0 = false;
                        bool has_clear_gmem = false;
                        bool has_ccu_cache = false;
                        bool has_mrt0 = false;
                        for (auto [ar, av] : aregs) {
                            if (ar == want_buf.reg && av == static_cast<uint32_t>(want_buf.value)) has_buf_cntl_0 = true;
                            if (ar == want_clr.reg && av == static_cast<uint32_t>(want_clr.value)) has_clear_gmem = true;
                            if (ar == want_ccu.reg) has_ccu_cache = true;
                            if (ar == 0x8822u) has_mrt0 = true;
                        }
                        CHECK(has_buf_cntl_0, "BIN_PREAMBLE missing RB_BUFFER_CNTL(0)");
                        CHECK(has_clear_gmem, "BIN_PREAMBLE missing RB_CLEAR_TARGET(GMEM)");
                        CHECK(has_ccu_cache, "BIN_PREAMBLE missing RB_CCU_CACHE_CNTL");
                        CHECK(has_mrt0, "BIN_PREAMBLE missing RB_MRT[0]_BUF_INFO");
                        // Ensure no illegal nested IB2 / thread control / marker / WFI inside amble IB2.
                        size_t k = 0;
                        while (k < amble_words.size()) {
                            const uint32_t hw = amble_words[k];
                            const uint32_t ht = hw >> 28u;
                            if (ht == 7u) {
                                const uint32_t op = (hw >> 16u) & 0x7fu;
                                const uint32_t cnt = hw & 0x7fffu;
                                CHECK(op != CP_THREAD_CONTROL && op != CP_SET_MARKER &&
                                          op != CP_INDIRECT_BUFFER && op != CP_SET_AMBLE &&
                                          op != CP_WAIT_FOR_IDLE,
                                      "illegal PKT7 opcode 0x%x inside BIN_PREAMBLE IB2", op);
                                k += 1u + cnt;
                            } else if (ht == 4u) {
                                k += 1u + (hw & 0x7fu);
                            } else {
                                CHECK(false, "unexpected packet type %u in BIN_PREAMBLE IB2", ht);
                                break;
                            }
                        }
                        // Confirm BIN_PREAMBLE is disarmed after this point in IB1.
                        for (uint32_t j = p.ib1_word_offset + 3u; j + 3u < r.word_count; ++j) {
                            if (r.words[j] == amble_hdr &&
                                r.words[j + 1u] == 0u &&
                                r.words[j + 2u] == 0u &&
                                r.words[j + 3u] == CP_SET_AMBLE_2_TYPE(BIN_PREAMBLE_AMBLE_TYPE)) {
                                ++bin_clear_after_set;
                                break;
                            }
                        }
                    }
                    CHECK(bin_set_count == 1u, "expected 1 BIN_PREAMBLE install, got %u (mode=%u fmt=%u)",
                          bin_set_count, mode, fmt);
                    CHECK(bin_clear_after_set == 1u, "expected BIN_PREAMBLE clear after epilogue (mode=%u fmt=%u)",
                          mode, fmt);
                }
                nm_pm4_a8xx_release_borrowed();
            }
        }
    }

    // A830 HW VSC + L1 SKIP_SAVE_RESTORE preemption: BIN_PREAMBLE must restore all 3 VSC
    // CP_SET_PSEUDO_REG bases and VPC_SO_OVERRIDE(disable=true) so a Ring 0 preemption between
    // GMEM tiles cannot clobber CP_SET_BIN_DATA5_OFFSET on subsequent tiles.
    {
        Pass vsc_pass{NM_RENDER_MODE_GMEM, 2880u, 1440u, 18u, NM_LOAD_ACTION_CLEAR};
        vsc_pass.msaa = true;
        const auto b = make_batch(vsc_pass);
        auto cfg = live_cfg(NM_ADRENO830_CHIP_ID);
        constexpr uint64_t kVscVa = 0x38000000ULL;
        cfg.vsc_bo_va = kVscVa;
        cfg.vsc_bo_bytes = 8u * 1024u * 1024u;
        NmPm4SegmentedResult r{};
        const auto rc = nm_pm4_a8xx_emit_batch_inprocess_borrowed(b.data(), b.size(), kAsGen, &cfg, &r);
        CHECK(rc == NM_EMIT_OK && r.segment_count == 1u, "HW VSC BIN_PREAMBLE emit failed");
        if (rc == NM_EMIT_OK && r.segment_count == 1u) {
            const uint32_t amble_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_SET_AMBLE), 3u);
            const uint32_t pseudo_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_SET_PSEUDO_REG), 9u);
            const auto want_so = VPC_SO_OVERRIDE(A8XX, .disable = true);
            bool found_vsc_amble = false;
            bool has_pseudo = false;
            bool has_so_disable = false;
            for (uint32_t i = 0; i < r.ib2_patch_count; ++i) {
                const auto &p = r.ib2_patches[i];
                if (p.ib1_word_offset == 0u || p.ib1_word_offset + 2u >= r.word_count) continue;
                if (r.words[p.ib1_word_offset - 1u] != amble_hdr) continue;
                found_vsc_amble = true;
                std::vector<uint32_t> amble_words(
                    r.ib2_words + p.ib2_word_offset,
                    r.ib2_words + p.ib2_word_offset + p.ib2_word_count);
                for (size_t k = 0; k + 9u < amble_words.size(); ++k) {
                    if (amble_words[k] == pseudo_hdr &&
                        amble_words[k + 1u] == A6XX_CP_SET_PSEUDO_REG__0_PSEUDO_REG(VSC_PIPE_DATA_DRAW_BASE) &&
                        amble_words[k + 2u] == static_cast<uint32_t>((kVscVa + NM_A740_VSC_DRAW_OFFSET) & 0xFFFFFFFFu) &&
                        amble_words[k + 4u] == A6XX_CP_SET_PSEUDO_REG__0_PSEUDO_REG(VSC_SIZE_BASE) &&
                        amble_words[k + 5u] == static_cast<uint32_t>((kVscVa + NM_A740_VSC_SIZE_OFFSET) & 0xFFFFFFFFu) &&
                        amble_words[k + 7u] == A6XX_CP_SET_PSEUDO_REG__0_PSEUDO_REG(VSC_PIPE_DATA_PRIM_BASE) &&
                        amble_words[k + 8u] == static_cast<uint32_t>((kVscVa + NM_A740_VSC_PRIM_OFFSET) & 0xFFFFFFFFu)) {
                        has_pseudo = true;
                        break;
                    }
                }
                for (auto [ar, av] : reg_writes(amble_words)) {
                    if (ar == want_so.reg && av == static_cast<uint32_t>(want_so.value)) has_so_disable = true;
                }
            }
            CHECK(found_vsc_amble, "HW VSC GMEM pass missing BIN_PREAMBLE");
            CHECK(has_pseudo, "HW VSC BIN_PREAMBLE missing CP_SET_PSEUDO_REG VSC base restore");
            CHECK(has_so_disable, "HW VSC BIN_PREAMBLE missing VPC_SO_OVERRIDE(disable=true)");

            // Verify preemption-safe binning ordering in IB1:
            //   CP_SET_AMBLE(BIN_PREAMBLE) < CP_SET_MARKER(RM6_BIN_VISIBILITY) <
            //   CP_SET_PSEUDO_REG(VSC bases) < VSC_BINNING_END < CP_WAIT_MEM_WRITES.
            const uint32_t marker_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_SET_MARKER), 1u);
            const uint32_t vis_word = A8XX_CP_SET_MARKER_0_MODE(RM6_BIN_VISIBILITY);
            const uint32_t ev7_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_EVENT_WRITE7), 1u);
            const uint32_t wmw_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_WAIT_MEM_WRITES), 0u);
            size_t amble_pos = SIZE_MAX, vis_pos = SIZE_MAX, pseudo_pos = SIZE_MAX;
            size_t bin_end_pos = SIZE_MAX, wmw_after_bin_end_pos = SIZE_MAX;
            for (size_t k = 0; k < r.word_count; ++k) {
                const uint32_t w = r.words[k];
                if (amble_pos == SIZE_MAX && w == amble_hdr && k + 3u < r.word_count &&
                    (r.words[k + 3u] & CP_SET_AMBLE_2_TYPE__MASK) == CP_SET_AMBLE_2_TYPE(BIN_PREAMBLE_AMBLE_TYPE) &&
                    (r.words[k + 3u] & CP_SET_AMBLE_2_DWORDS__MASK) != 0u) {
                    amble_pos = k;
                }
                if (vis_pos == SIZE_MAX && w == marker_hdr && k + 1u < r.word_count &&
                    r.words[k + 1u] == vis_word) {
                    vis_pos = k;
                }
                if (pseudo_pos == SIZE_MAX && w == pseudo_hdr && k + 1u < r.word_count &&
                    r.words[k + 1u] == A6XX_CP_SET_PSEUDO_REG__0_PSEUDO_REG(VSC_PIPE_DATA_DRAW_BASE)) {
                    pseudo_pos = k;
                }
                if (bin_end_pos == SIZE_MAX && w == ev7_hdr && k + 1u < r.word_count &&
                    (r.words[k + 1u] & 0xFFu) == static_cast<uint32_t>(VSC_BINNING_END)) {
                    bin_end_pos = k;
                }
                if (bin_end_pos != SIZE_MAX && wmw_after_bin_end_pos == SIZE_MAX && w == wmw_hdr) {
                    wmw_after_bin_end_pos = k;
                }
            }
            CHECK(amble_pos != SIZE_MAX && vis_pos != SIZE_MAX && amble_pos < vis_pos,
                  "BIN_PREAMBLE must be installed before CP_SET_MARKER(RM6_BIN_VISIBILITY)");
            CHECK(pseudo_pos != SIZE_MAX && vis_pos < pseudo_pos,
                  "CP_SET_MARKER(RM6_BIN_VISIBILITY) must precede VSC CP_SET_PSEUDO_REG setup");
            CHECK(bin_end_pos != SIZE_MAX && wmw_after_bin_end_pos != SIZE_MAX &&
                  bin_end_pos < wmw_after_bin_end_pos,
                  "VSC_BINNING_END must be followed by CP_WAIT_MEM_WRITES before tile replay");
        }
        nm_pm4_a8xx_release_borrowed();
    }

    // A830 M3-4 independent BinningVS SDS routing:
    // - BINNING_PASS body IB2 must bind bin_sds_va (inline_args[4]) + bin_sds_dwords (inline_args[3][31:16])
    //   and override Gen8 PC_VS_INPUT_CNTL.sideband_cnt when bin_sideband_valid (bit 36) is set.
    // - Tile body IB2 must bind full sds_va (inline_args[2]) + full sds_dwords (inline_args[3][15:0]).
    // - CP_SET_DRAW_STATE(disable_all_groups=true) must clear binning SDS before Tile #0.
    {
        Pass bin_pass{NM_RENDER_MODE_GMEM, 2880u, 1440u, 18u, NM_LOAD_ACTION_CLEAR};
        bin_pass.msaa = true;
        auto b = make_batch(bin_pass);
        constexpr uint64_t kFullSdsVa = 0x0000000118200000ULL;
        constexpr uint32_t kFullSdsDw = 48u;
        constexpr uint64_t kBinSdsVa  = 0x0000000118210000ULL;
        constexpr uint32_t kBinSdsDw  = 28u;
        constexpr uint32_t kBinSideband = 1u;
        // Patch the NM_CMD_BIND_RENDER_PIPELINE record inside `b`:
        // give full VS 2 sidebands (vertex_id + instance_id) and BinningVS 1 sideband.
        NmCommandBatchHeader hdr{};
        std::memcpy(&hdr, b.data(), sizeof(hdr));
        bool patched = false;
        for (uint32_t ci = 0; ci < hdr.command_count; ++ci) {
            const size_t coff = hdr.commands_offset + static_cast<size_t>(ci) * sizeof(NmCommandRecord);
            NmCommandRecord rec{};
            std::memcpy(&rec, b.data() + coff, sizeof(rec));
            if (rec.opcode == NM_CMD_BIND_RENDER_PIPELINE) {
                rec.inline_args[2] = kFullSdsVa;
                rec.inline_args[3] = static_cast<uint64_t>(kFullSdsDw) |
                                     (static_cast<uint64_t>(kBinSdsDw) << 16u) |
                                     (static_cast<uint64_t>(kBinSideband) << 32u) |
                                     (1ULL << 36u);
                rec.inline_args[4] = kBinSdsVa;
                std::memcpy(b.data() + coff, &rec, sizeof(rec));
                NmRenderPipelinePayload rp_pl{};
                std::memcpy(&rp_pl, b.data() + hdr.payload_offset + rec.payload_offset, sizeof(rp_pl));
                rp_pl.vfd_vertex_regid = 0u;
                rp_pl.vfd_instance_regid = 1u; // full VS sideband_cnt = 2
                std::memcpy(b.data() + hdr.payload_offset + rec.payload_offset, &rp_pl, sizeof(rp_pl));
                patched = true;
                break;
            }
        }
        CHECK(patched, "failed to locate NM_CMD_BIND_RENDER_PIPELINE in test batch");
        const uint32_t crc = nm_command_batch_compute_checksum(b.data(), b.size());
        std::memcpy(b.data() + offsetof(NmCommandBatchHeader, checksum), &crc, sizeof(crc));

        auto cfg = live_cfg(NM_ADRENO830_CHIP_ID);
        cfg.vsc_bo_va = 0x38000000ULL;
        cfg.vsc_bo_bytes = 8u * 1024u * 1024u;
        NmPm4SegmentedResult r{};
        const auto rc = nm_pm4_a8xx_emit_batch_inprocess_borrowed(b.data(), b.size(), kAsGen, &cfg, &r);
        CHECK(rc == NM_EMIT_OK && r.segment_count == 1u, "BinningVS SDS emit failed rc=%d", int(rc));
        if (rc == NM_EMIT_OK && r.segment_count == 1u) {
            const uint32_t sds_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_SET_DRAW_STATE), 3u);
            const auto want_bin_pc = PC_VS_INPUT_CNTL(A8XX, .instr_cnt = 0u, .sideband_cnt = kBinSideband);
            const auto want_full_pc = PC_VS_INPUT_CNTL(A8XX, .instr_cnt = 0u, .sideband_cnt = 2u);
            bool saw_bin_sds_ib2 = false;
            bool saw_full_sds_ib2 = false;
            bool saw_bin_sideband = false;
            bool saw_full_sideband = false;
            bool saw_mixed_ib2 = false;
            for (uint32_t i = 0; i < r.ib2_patch_count; ++i) {
                const auto &p = r.ib2_patches[i];
                std::vector<uint32_t> w(
                    r.ib2_words + p.ib2_word_offset,
                    r.ib2_words + p.ib2_word_offset + p.ib2_word_count);
                bool has_bin = false, has_full = false;
                for (size_t k = 0; k + 3u < w.size(); ++k) {
                    if (w[k] != sds_hdr) continue;
                    const uint32_t cnt = w[k + 1u] & 0xFFFFu;
                    const uint64_t va = static_cast<uint64_t>(w[k + 2u]) | (static_cast<uint64_t>(w[k + 3u]) << 32u);
                    if (va == kBinSdsVa && cnt == kBinSdsDw) has_bin = true;
                    if (va == kFullSdsVa && cnt == kFullSdsDw) has_full = true;
                }
                if (has_bin && has_full) saw_mixed_ib2 = true;
                if (has_bin) {
                    saw_bin_sds_ib2 = true;
                    for (auto [ar, av] : reg_writes(w)) {
                        if (ar == want_bin_pc.reg && av == static_cast<uint32_t>(want_bin_pc.value)) {
                            saw_bin_sideband = true;
                        }
                    }
                }
                if (has_full) {
                    saw_full_sds_ib2 = true;
                    for (auto [ar, av] : reg_writes(w)) {
                        if (ar == want_full_pc.reg && av == static_cast<uint32_t>(want_full_pc.value)) {
                            saw_full_sideband = true;
                        }
                    }
                }
            }
            // Also verify CP_SET_DRAW_STATE(disable_all_groups=true) appears in IB1 after VSC_BINNING_END.
            const uint32_t ev7_hdr = pm4_pkt7_hdr(static_cast<uint8_t>(CP_EVENT_WRITE7), 1u);
            bool past_bin_end = false;
            bool saw_disable_all = false;
            for (size_t k = 0; k + 3u < r.word_count; ++k) {
                if (r.words[k] == ev7_hdr && (r.words[k + 1u] & 0xFFu) == static_cast<uint32_t>(VSC_BINNING_END)) {
                    past_bin_end = true;
                }
                if (past_bin_end && r.words[k] == sds_hdr &&
                    (r.words[k + 1u] & CP_SET_DRAW_STATE__0_DISABLE_ALL_GROUPS) != 0u) {
                    saw_disable_all = true;
                    break;
                }
            }
            CHECK(saw_bin_sds_ib2, "binning body IB2 must bind bin_sds_va (kBinSdsVa)");
            CHECK(saw_full_sds_ib2, "tile body IB2 must bind full sds_va (kFullSdsVa)");
            CHECK(!saw_mixed_ib2, "a single IB2 must never mix BinningVS SDS and full SDS");
            CHECK(saw_bin_sideband, "binning body IB2 must override Gen8 PC_VS_INPUT_CNTL.sideband_cnt to 1");
            CHECK(saw_full_sideband, "tile body IB2 must keep Gen8 PC_VS_INPUT_CNTL.sideband_cnt at 2");
            CHECK(saw_disable_all, "IB1 must emit CP_SET_DRAW_STATE(disable_all_groups) after VSC_BINNING_END");
        }
        nm_pm4_a8xx_release_borrowed();
    }
}

} // namespace

int main(int argc, char **argv) {
    if (argc == 2 && std::strcmp(argv[1], "a830-msaa") == 0) {
        test_a830_msaa();
        return g_fail != 0;
    }
    if (argc == 2 && std::strcmp(argv[1], "a830-fbf") == 0) {
        test_a830_msaa();
        for (unsigned width : {1920u, 3392u}) for (bool ubwc : {false, true}) {
            for (unsigned draws : {1u, 7u, 8u, 16u, 17u}) {
                for (int view : {0, 1, 2}) {
                    nm_pm4_a8xx_reset_pass_emit_stats();
                    std::vector<uint32_t> words;
                    const Pass p{NM_RENDER_MODE_GMEM, width, width == 1920 ? 1080u : 2400u, draws, NM_LOAD_ACTION_CLEAR, ubwc};
                    const ScissorRect dirty{0, 0, 64, 64};
                    const auto rc = emit(NM_ADRENO830_CHIP_ID, true, make_batch(p, view != 0, view == 1 ? &dirty : nullptr), &words);
                    NmPm4PassEmitStats stats{};
                    nm_pm4_a8xx_get_pass_emit_stats(&stats);
                    const bool tiled = view != 1 && draws >= 8 && draws <= 16;
                    CHECK(rc == NM_EMIT_OK && stats.gmem_emitted == tiled && stats.sysmem_emitted == !tiled,
                          "stack ubwc=%d draws=%u dirty=%d rc=%d", ubwc, draws, view, int(rc));
                }
            }
        }
        test_a830_fbf_table();
        test_a830_scanout_fetch();
        return g_fail != 0;
    }
    static const char *const kModes[] = {"on",       "off",          "comp-off",  "lrz-off", "clear-off", "clip-off",
                                         "fsync-on", "fsync-refused", "fsync-off", "fbd-off", "fbd-all",   "fbd-spm",
                                         "first-off", "first-2"};
    bool known = false;
    for (const char *m : kModes) known = known || (argc >= 2 && std::strcmp(argv[1], m) == 0);
    if (argc < 2 || argc > 3 || !known) {
        std::fprintf(stderr,
                     "usage: %s a830-msaa|a830-fbf|on|off|comp-off|lrz-off|clear-off|clip-off|fsync-on|fsync-refused|fsync-off|fbd-off|"
                     "fbd-all|fbd-spm|first-off|first-2 [batch-dir]\n",
                     argv[0]);
        return 2;
    }
    // iceland NMPERF (0041). first-off: the caller has set only NATIVE_METAL_A840_SYSMEM_FIRST=0 (every other test
    // as "on", the stream before 0041); first-2: only NATIVE_METAL_A840_SYSMEM_FIRST=2 (the pass-mode table and the
    // sysmem-first cases only: scissored passes go to sysmem, which the clip / FastSync / clear cases do not model).
    const bool first_off = std::strcmp(argv[1], "first-off") == 0;
    const bool first_2 = std::strcmp(argv[1], "first-2") == 0;
    const uint32_t sf_mode = (first_off || std::strcmp(argv[1], "off") == 0) ? 0u : first_2 ? 2u : 1u;
    if (first_2) {
        test_pass_mode_rules(true, false, sf_mode, nullptr);
        test_sysmem_first(sf_mode);
        if (g_fail) {
            std::fprintf(stderr, "FAIL: %d check(s)\n", g_fail);
            return 1;
        }
        std::printf("PASS: A840 sysmem-first first-2: every A840 pass no other rule takes goes to sysmem, scissored "
                    "ones too; fetch passes and the A830 keep GMEM\n");
        return 0;
    }
    const bool comp_off = std::strcmp(argv[1], "comp-off") == 0;
    const bool lrz_off = std::strcmp(argv[1], "lrz-off") == 0;
    const bool clear_off = std::strcmp(argv[1], "clear-off") == 0;
    const bool clip_off = std::strcmp(argv[1], "clip-off") == 0;
    const bool fsync_on = std::strcmp(argv[1], "fsync-on") == 0;
    const bool fsync_refused = std::strcmp(argv[1], "fsync-refused") == 0;
    const bool fsync_off = std::strcmp(argv[1], "fsync-off") == 0;
    const bool fbd_off = std::strcmp(argv[1], "fbd-off") == 0;
    const bool fbd_all = std::strcmp(argv[1], "fbd-all") == 0;
    const bool fbd_spm = std::strcmp(argv[1], "fbd-spm") == 0;
    const bool on = std::strcmp(argv[1], "on") == 0 || lrz_off || clear_off || clip_off || fsync_on || fsync_refused ||
                    fsync_off || fbd_off || fbd_all || fbd_spm || first_off;
    // iceland I76S (0046): FastSync is built in; "off" (NATIVE_METAL_DISABLE_FAST_SYNC=1 among the off switches),
    // fsync-refused and fsync-off set the off switch.
    const bool fsync = !(std::strcmp(argv[1], "off") == 0 || fsync_refused || fsync_off);
    (void)fsync_on;
    test_pass_mode_rules(on, comp_off, sf_mode, argc == 3 ? argv[2] : nullptr);
    test_sysmem_first(sf_mode);
    test_fast_sync(fsync);
    test_lrz((on || comp_off) && !lrz_off);
    test_clear_area(on || comp_off, (on || comp_off) && !clear_off);
    test_gmem_scissor_clip((on || comp_off) && !clip_off);
    const uint32_t fbd_mode = fbd_off ? 0u : fbd_all ? 2u : 1u;
    test_fb_fetch_drain(fbd_mode, fbd_spm);
    if (g_fail) {
        std::fprintf(stderr, "FAIL: %d check(s)\n", g_fail);
        return 1;
    }
    std::printf("PASS: A840 framebuffer-fetch drain %s: %s%s\n", argv[1],
                fbd_mode == 0u   ? "no draw is drained (NATIVE_METAL_FB_FETCH_DRAIN=0, the stream before 0038)"
                : fbd_mode == 2u ? "every draw of an A840 sysmem pass with a reading pipeline is drained"
                                 : "each A840 sysmem draw of a reading pipeline is drained, no other",
                fbd_spm ? "; sysmem feedback passes use FLUSH_PER_OVERLAP"
                        : "; GMEM and plain passes never; A830 sysmem FBF passes now drain like the A840; "
                          "FLUSH_PER_OVERLAP_AND_OVERWRITE kept");
    std::printf("PASS: A840 sysmem-first %s: %s\n", argv[1],
                sf_mode == 1u ? "unscissored A840 passes no other rule takes go to sysmem (large, depth, 5-draw), "
                                "scissored ones keep GMEM and are counted; fetch passes and the A830 keep GMEM"
                              : "off: no pass is taken by it (NATIVE_METAL_A840_SYSMEM_FIRST=0, the stream before 0041)");
    std::printf("PASS: GMEM scissor clip %s: %s\n", argv[1],
                ((on || comp_off) && !clip_off) ? "a corner-scissored A840 GMEM pass replays fewer tiles"
                                                : "every GMEM pass replays every tile");
    std::printf("PASS: A840 sysmem clear extent %s: %s\n", argv[1],
                ((on || comp_off) && !clear_off)
                    ? "A840 sysmem passes clear the render area only (pass_fusion_matrix model: 0 wrong, 0 halo); "
                      "the A740 clears the whole target; the A830 clips like the A840"
                    : "every sysmem pass clears the whole target (the upstream stream)");
    std::printf("PASS: A840 pass-mode rules %s: %s; FastSync: %s; LRZ: %s\n", argv[1],
                on ? "unscissored UBWC colour passes go to sysmem by the compositor rule, unscissored small few-draw "
                     "passes by the small-pass rule, both counted; the other unscissored A840 passes by sysmem-first "
                     "unless it is off; scissored and A740 passes keep GMEM; A830 FBF passes go to sysmem"
                   : comp_off ? "no pass is taken by the compositor rule; unscissored small few-draw passes (UBWC "
                                "too) go to sysmem; scissored passes keep GMEM"
                              : "no pass is taken by an A840 rule",
                fsync ? "A840 barriers wait once, A830 barriers twice (built in)"
                      : "every barrier waits twice (NATIVE_METAL_DISABLE_FAST_SYNC=1)",
                ((on || comp_off) && !lrz_off)
                    ? "A840 sysmem depth passes run with LRZ in the 3-slice layout and are counted, a loaded depth "
                      "target reuses its slot; the A830, colour-only passes and targets too large for a slot do not"
                    : "no stream differs from the one without LRZ config");
    return 0;
}
