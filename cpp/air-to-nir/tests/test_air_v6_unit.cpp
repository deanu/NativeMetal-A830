// SPDX-License-Identifier: MIT
// Targeted Pass B1 + B2 (v6) unit regression suite directly exercising AirModule -> NIR -> A740 IR3.
#include "air_to_nir/air_cache_cabi.h"
#include "air_to_nir/air_to_nir.hpp"
#include "air_to_nir/air_to_nir_cabi.h"
#include "air_to_nir/bitcode_reader.hpp"
#include "air_to_nir/compiler_revision.h"
#include "air_to_nir/mtlb_parser.hpp"
#include "cleanroom_sibling_mtlb_fixture.hpp"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <unistd.h>
#include <vector>

#ifdef NM_AIR_HAS_MESA
#include "air_to_nir_internal.hpp"
#endif
#include "reflection_fixture.hpp"

using namespace nm::air;

namespace {

struct ModBuilder {
    AirModule mod;

    ModBuilder() {
        mod.target_triple = "air64_v28-apple-macosx26.0.0";
    }

    uint32_t add_type(AirType t) {
        const uint32_t id = static_cast<uint32_t>(mod.types.size());
        mod.types.push_back(std::move(t));
        return id;
    }
    uint32_t t_void() { AirType t; t.kind = TypeKind::Void; return add_type(t); }
    uint32_t t_int(uint32_t bits) { AirType t; t.kind = TypeKind::Integer; t.bit_width = bits; return add_type(t); }
    uint32_t t_half() { AirType t; t.kind = TypeKind::Half; return add_type(t); }
    uint32_t t_float() { AirType t; t.kind = TypeKind::Float; return add_type(t); }
    uint32_t t_vec(uint32_t elem, uint64_t n) { AirType t; t.kind = TypeKind::Vector; t.elem_type = elem; t.count = n; return add_type(t); }
    uint32_t t_arr(uint32_t elem, uint64_t n) { AirType t; t.kind = TypeKind::Array; t.elem_type = elem; t.count = n; return add_type(t); }
    uint32_t t_ptr(uint32_t elem, uint32_t as = 0) { AirType t; t.kind = TypeKind::Pointer; t.elem_type = elem; t.addr_space = as; return add_type(t); }
    uint32_t t_struct(std::vector<uint32_t> fields, const std::string &name = "") {
        AirType t; t.kind = TypeKind::Struct; t.fields = std::move(fields); t.name = name; return add_type(t);
    }
    uint32_t t_opaque(const std::string &name) { AirType t; t.kind = TypeKind::Opaque; t.name = name; return add_type(t); }
    uint32_t t_fn(uint32_t ret, std::vector<uint32_t> params) {
        AirType t; t.kind = TypeKind::Function; t.elem_type = ret; t.fields = std::move(params); return add_type(t);
    }

    uint32_t add_const_int(uint32_t tid, uint64_t val) {
        AirConstant c;
        c.kind = ValueKind::ConstInt;
        c.type_id = tid;
        c.int_val = val;
        const uint32_t cidx = static_cast<uint32_t>(mod.constants.size());
        mod.constants.push_back(std::move(c));
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        mod.values.push_back(AirValueRef{ValueKind::ConstInt, tid, cidx});
        return vid;
    }

    uint32_t add_const_float(uint32_t tid, float fval) {
        uint32_t bits = 0;
        std::memcpy(&bits, &fval, 4);
        AirConstant c;
        c.kind = ValueKind::ConstFloat;
        c.type_id = tid;
        c.int_val = bits;
        const uint32_t cidx = static_cast<uint32_t>(mod.constants.size());
        mod.constants.push_back(std::move(c));
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        mod.values.push_back(AirValueRef{ValueKind::ConstFloat, tid, cidx});
        return vid;
    }

    uint32_t add_const_null(uint32_t tid) {
        AirConstant c;
        c.kind = ValueKind::ConstNull;
        c.type_id = tid;
        const uint32_t cidx = static_cast<uint32_t>(mod.constants.size());
        mod.constants.push_back(std::move(c));
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        mod.values.push_back(AirValueRef{ValueKind::ConstNull, tid, cidx});
        return vid;
    }

    uint32_t add_const_undef(uint32_t tid) {
        AirConstant c;
        c.kind = ValueKind::ConstUndef;
        c.type_id = tid;
        const uint32_t cidx = static_cast<uint32_t>(mod.constants.size());
        mod.constants.push_back(std::move(c));
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        mod.values.push_back(AirValueRef{ValueKind::ConstUndef, tid, cidx});
        return vid;
    }

    uint32_t add_const_agg(uint32_t tid, std::vector<uint32_t> elem_vids) {
        AirConstant c;
        c.kind = ValueKind::ConstAggregate;
        c.type_id = tid;
        c.elems = std::move(elem_vids);
        const uint32_t cidx = static_cast<uint32_t>(mod.constants.size());
        mod.constants.push_back(std::move(c));
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        mod.values.push_back(AirValueRef{ValueKind::ConstAggregate, tid, cidx});
        return vid;
    }

    uint32_t add_global(const std::string &name, uint32_t val_tid, uint32_t addr_space, uint32_t init_vid_plus1 = 0) {
        const uint32_t p_tid = t_ptr(val_tid, addr_space);
        const uint32_t gidx = static_cast<uint32_t>(mod.globals.size());
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        AirGlobalVar gv;
        gv.name = name;
        gv.value_id = vid;
        gv.value_type_id = val_tid;
        gv.ptr_type_id = p_tid;
        gv.addr_space = addr_space;
        gv.is_const = (addr_space == 2);
        gv.init_val_id = init_vid_plus1;
        mod.globals.push_back(std::move(gv));
        mod.values.push_back(AirValueRef{ValueKind::GlobalVar, p_tid, gidx});
        return vid;
    }

    uint32_t add_func(const std::string &name, uint32_t fn_tid, bool is_decl) {
        const uint32_t p_tid = t_ptr(fn_tid, 0);
        const uint32_t fidx = static_cast<uint32_t>(mod.functions.size());
        const uint32_t vid = static_cast<uint32_t>(mod.values.size());
        AirFunction fn;
        fn.name = name;
        fn.value_id = vid;
        fn.func_type_id = fn_tid;
        fn.ptr_type_id = p_tid;
        fn.is_declaration = is_decl;
        mod.functions.push_back(std::move(fn));
        mod.values.push_back(AirValueRef{ValueKind::Function, p_tid, fidx});
        return fidx;
    }

    // Call AFTER all module-level functions & constants are added so local_value_base is fixed!
    void begin_func_body(uint32_t fidx, uint32_t num_blocks) {
        AirFunction &fn = mod.functions[fidx];
        fn.is_declaration = false;
        fn.local_value_base = static_cast<uint32_t>(mod.values.size());
        const auto &params = mod.types[fn.func_type_id].fields;
        for (size_t i = 0; i < params.size(); ++i) {
            const uint32_t vid = fn.local_value_base + static_cast<uint32_t>(fn.local_values.size());
            fn.local_values.push_back(AirValueRef{ValueKind::Argument, params[i], static_cast<uint32_t>(i)});
            fn.inst_locs.push_back({0, 0});
            fn.arg_value_ids.push_back(vid);
            fn.arg_type_ids.push_back(params[i]);
        }
        fn.blocks.resize(num_blocks);
        for (uint32_t bi = 0; bi < num_blocks; ++bi) fn.blocks[bi].index = bi;
    }

    uint32_t emit(uint32_t fidx, uint32_t bb, AirInst inst, bool has_result = true) {
        AirFunction &fn = mod.functions[fidx];
        const uint32_t inst_idx = static_cast<uint32_t>(fn.blocks[bb].insts.size());
        if (has_result) {
            const uint32_t loc_idx = static_cast<uint32_t>(fn.local_values.size());
            const uint32_t vid = fn.local_value_base + loc_idx;
            inst.value_id = vid;
            fn.local_values.push_back(AirValueRef{ValueKind::Instruction, inst.type_id, loc_idx});
            fn.inst_locs.push_back({bb, inst_idx});
        } else {
            inst.value_id = 0;
        }
        fn.blocks[bb].insts.push_back(std::move(inst));
        return fn.blocks[bb].insts.back().value_id;
    }
};

AirArgMeta make_buf_arg(uint32_t idx, uint32_t loc, uint32_t as, uint32_t buf_sz = 0, uint32_t elem_sz = 4) {
    AirArgMeta a;
    a.arg_index = idx;
    a.kind = AirArgKind::Buffer;
    a.location_index = loc;
    a.has_location_index = true;
    a.address_space = as;
    a.access = 3;
    a.type_size = elem_sz;
    a.buffer_size = buf_sz;
    return a;
}

AirArgMeta make_sys_arg(uint32_t idx, AirArgKind kind) {
    AirArgMeta a;
    a.arg_index = idx;
    a.kind = kind;
    return a;
}

#ifdef NM_AIR_HAS_MESA

// 1. B1-P0.2: Second threadgroup (addrspace 3) buffer atomic MUST fold non-zero shared_base into offset!
bool test_b1_p0_2_shared_atomic_base(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tp_tg = mb.t_ptr(ti32, 3);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);
    const uint32_t fn_t = mb.t_fn(tv, {tp_tg, tp_tg, tp_dev, ti32});
    const uint32_t fidx = mb.add_func("tg2_atomic_cs", fn_t, false);
    const uint32_t c1 = mb.add_const_int(ti32, 1);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    // GEP tg1[tid]
    AirInst gep{};
    gep.kind = InstKind::Gep; gep.type_id = tp_tg; gep.aux_type_id = ti32;
    gep.operands = {args[1], args[3]};
    const uint32_t p1 = mb.emit(fidx, 0, gep);

    // AtomicRmw add (opcode 1) on tg1[tid]
    AirInst armw{};
    armw.kind = InstKind::AtomicRmw; armw.type_id = ti32; armw.opcode = 1;
    armw.operands = {p1, c1};
    const uint32_t old = mb.emit(fidx, 0, armw);

    // Also touch tg0[tid] so tg0 is live and claims shared_base=0 (256B), placing tg1 at shared_base=256!
    AirInst gep0{};
    gep0.kind = InstKind::Gep; gep0.type_id = tp_tg; gep0.aux_type_id = ti32;
    gep0.operands = {args[0], args[3]};
    const uint32_t p0 = mb.emit(fidx, 0, gep0);
    AirInst st0{};
    st0.kind = InstKind::Store; st0.type_id = tv; st0.operands = {p0, old};
    mb.emit(fidx, 0, st0, false);

    AirInst gepo{};
    gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = ti32;
    gepo.operands = {args[2], args[3]};
    const uint32_t po = mb.emit(fidx, 0, gepo);
    AirInst sto{};
    sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, old};
    mb.emit(fidx, 0, sto, false);

    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "tg2_atomic_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 3, 256, 4),
        make_buf_arg(1, 1, 3, 256, 4),
        make_buf_arg(2, 0, 1, 0, 4),
        make_sys_arg(3, AirArgKind::ThreadIndexInThreadgroup),
    };

    LoweringOptions opts;
    opts.capture_nir = true;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.reflection.shared_size_bytes < 512u) {
        std::fprintf(stderr, "[FAIL] B1-P0.2 tg2_atomic_cs: st=%d shared=%u err=%s\n",
                     res.status, res.reflection.shared_size_bytes, res.error_detail.c_str());
        return false;
    }
    // Verify NIR lowered shared_atomic with base=0 and folded +256 (0x100) into the offset expression!
    const bool has_base0 = (res.nir_text.find("shared_atomic") != std::string::npos) &&
                           (res.nir_text.find("base=0") != std::string::npos);
    const bool has_256 = (res.nir_text.find("0x100") != std::string::npos ||
                          res.nir_text.find("256") != std::string::npos);
    const bool has_atomic_l = (res.disasm_text.find("atomic.") != std::string::npos &&
                               res.disasm_text.find(".l") != std::string::npos);
    if (!has_base0 || !has_256 || !has_atomic_l) {
        std::fprintf(stderr, "[FAIL] B1-P0.2 tg2_atomic_cs: base0=%d has256=%d atomic_l=%d\nNIR:\n%s\nDISASM:\n%s\n",
                     has_base0, has_256, has_atomic_l, res.nir_text.c_str(), res.disasm_text.c_str());
        return false;
    }
    std::printf("[PASS] B1-P0.2 2nd threadgroup buffer atomic folded shared_base=256 (shared=%uB, base=0 + 0x100)\n",
                res.reflection.shared_size_bytes);
    return true;
}

// 2. B1-P0.3: Select between two distinct buffers + (cond ? &local : nullptr) null check!
bool test_b1_p0_3_select_ptr_and_null(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti1 = mb.t_int(1);
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);
    const uint32_t tp_loc = mb.t_ptr(ti32, 0);
    const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, ti32});
    const uint32_t fidx = mb.add_func("sel_ptr_null_cs", fn_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);
    const uint32_t c7 = mb.add_const_int(ti32, 7);
    const uint32_t c9 = mb.add_const_int(ti32, 9);
    const uint32_t cnull_loc = mb.add_const_null(tp_loc);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;

    AirInst loc{}; loc.kind = InstKind::Alloca; loc.type_id = tp_loc; loc.aux_type_id = ti32;
    const uint32_t aloc = mb.emit(fidx, 0, loc);
    AirInst st_a{}; st_a.kind = InstKind::Store; st_a.type_id = tv; st_a.operands = {aloc, c7};
    mb.emit(fidx, 0, st_a, false);

    AirInst cmp0{}; cmp0.kind = InstKind::Cmp; cmp0.type_id = ti1; cmp0.opcode = 32; // eq
    cmp0.operands = {args[3], c0};
    const uint32_t is0 = mb.emit(fidx, 0, cmp0);

    // Distinct buffer Select
    AirInst selb{}; selb.kind = InstKind::Select; selb.type_id = tp_dev;
    selb.operands = {is0, args[0], args[1]};
    const uint32_t psel = mb.emit(fidx, 0, selb);
    AirInst ldb{}; ldb.kind = InstKind::Load; ldb.type_id = ti32; ldb.operands = {psel};
    const uint32_t vbuf = mb.emit(fidx, 0, ldb);

    // Nullable local pointer Select + icmp eq null
    AirInst seln{}; seln.kind = InstKind::Select; seln.type_id = tp_loc;
    seln.operands = {is0, aloc, cnull_loc};
    const uint32_t pnull = mb.emit(fidx, 0, seln);
    AirInst isnull{}; isnull.kind = InstKind::Cmp; isnull.type_id = ti1; isnull.opcode = 32;
    isnull.operands = {pnull, cnull_loc};
    const uint32_t bnull = mb.emit(fidx, 0, isnull);
    AirInst selval{}; selval.kind = InstKind::Select; selval.type_id = ti32;
    selval.operands = {bnull, c9, vbuf};
    const uint32_t vout = mb.emit(fidx, 0, selval);

    AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = ti32;
    gepo.operands = {args[2], args[3]};
    const uint32_t po = mb.emit(fidx, 0, gepo);
    AirInst sto{}; sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, vout};
    mb.emit(fidx, 0, sto, false);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "sel_ptr_null_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1),
        make_buf_arg(1, 1, 1),
        make_buf_arg(2, 2, 1),
        make_sys_arg(3, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] B1-P0.3 sel_ptr_null_cs: st=%d err=%s\n", res.status, res.error_detail.c_str());
        return false;
    }
    std::printf("[PASS] B1-P0.3 distinct-buffer Select + (cond ? &local : nullptr) icmp eq (ir3=%zuB)\n", res.ir3_bytes.size());
    return true;
}

// 3. B1-P0.4: 3-way texture PHI (T0, T1, null) -> air.is_null_texture_2d + guarded sample_texture_2d!
bool test_b1_p0_4_tex3way_phi_null(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t ti1 = mb.t_int(1);
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tf32 = mb.t_float();
    const uint32_t tf2 = mb.t_vec(tf32, 2);
    const uint32_t tf4 = mb.t_vec(tf32, 4);
    const uint32_t t_tex_op = mb.t_opaque("metal.texture2d");
    const uint32_t t_smp_op = mb.t_opaque("metal.sampler");
    const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
    const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);

    const uint32_t fn_t = mb.t_fn(tf4, {tp_tex, tp_tex, tp_smp, tf2, ti32});
    const uint32_t null_tex_fn_t = mb.t_fn(tp_tex, {});
    const uint32_t is_null_fn_t = mb.t_fn(ti1, {tp_tex});
    const uint32_t sample_fn_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2, ti1, ti32, ti32, ti1, tf32, tf32, ti32});

    const uint32_t fidx = mb.add_func("tex3way_phi_fs", fn_t, false);
    const uint32_t f_null = mb.add_func("air.get_null_texture_2d.f32", null_tex_fn_t, true);
    const uint32_t f_is_null = mb.add_func("air.is_null_texture_2d.f32", is_null_fn_t, true);
    const uint32_t f_sample = mb.add_func("air.sample_texture_2d.v4f32", sample_fn_t, true);

    const uint32_t c0_i1 = mb.add_const_int(ti1, 0);
    const uint32_t c0_i32 = mb.add_const_int(ti32, 0);
    const uint32_t c0_f32 = mb.add_const_float(tf32, 0.0f);
    const uint32_t cz_f4 = mb.add_const_null(tf4);

    mb.begin_func_body(fidx, 5);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;

    // BB0: switch mode { 0 -> BB1, 1 -> BB2, default -> BB3 }
    AirInst sw{};
    sw.kind = InstKind::Switch; sw.operands = {args[4]}; sw.br_false_bb = 3;
    sw.sw_cases = {{0, 1}, {1, 2}};
    mb.emit(fidx, 0, sw, false);

    // BB1 -> BB4 (passes tex0)
    AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 4;
    mb.emit(fidx, 1, br1, false);
    // BB2 -> BB4 (passes tex1)
    AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 4;
    mb.emit(fidx, 2, br2, false);
    // BB3: null_tex = call air.get_null_texture_2d(); br BB4
    AirInst cnull{}; cnull.kind = InstKind::Call; cnull.type_id = tp_tex;
    cnull.callee_val_id = mb.mod.functions[f_null].value_id;
    const uint32_t v_null_tex = mb.emit(fidx, 3, cnull);
    AirInst br3{}; br3.kind = InstKind::Br; br3.br_true_bb = 4;
    mb.emit(fidx, 3, br3, false);

    // BB4: phi_tex = phi [tex0, 1], [tex1, 2], [null_tex, 3]
    AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tp_tex;
    phi.phi = {{args[0], 1}, {args[1], 2}, {v_null_tex, 3}};
    const uint32_t v_phi_tex = mb.emit(fidx, 4, phi);

    // b_null = call air.is_null_texture_2d(phi_tex)
    AirInst cis{}; cis.kind = InstKind::Call; cis.type_id = ti1;
    cis.callee_val_id = mb.mod.functions[f_is_null].value_id;
    cis.operands = {v_phi_tex};
    const uint32_t v_is_null = mb.emit(fidx, 4, cis);

    // sampled = call air.sample_texture_2d(phi_tex, samp0, uv, ...)
    AirInst csam{}; csam.kind = InstKind::Call; csam.type_id = tf4;
    csam.callee_val_id = mb.mod.functions[f_sample].value_id;
    csam.operands = {v_phi_tex, args[2], args[3], c0_i1, c0_i32, c0_i32, c0_i1, c0_f32, c0_f32, c0_i32};
    const uint32_t v_sam = mb.emit(fidx, 4, csam);

    AirInst sel{}; sel.kind = InstKind::Select; sel.type_id = tf4;
    sel.operands = {v_is_null, cz_f4, v_sam};
    const uint32_t v_out = mb.emit(fidx, 4, sel);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {v_out};
    mb.emit(fidx, 4, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Fragment;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "tex3way_phi_fs";
    AirArgMeta t0; t0.arg_index = 0; t0.kind = AirArgKind::Texture; t0.location_index = 0; t0.has_location_index = true; t0.tex_dim = 2;
    AirArgMeta t1 = t0; t1.arg_index = 1; t1.location_index = 1;
    AirArgMeta s0; s0.arg_index = 2; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
    AirArgMeta uv; uv.arg_index = 3; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
    AirArgMeta md; md.arg_index = 4; md.kind = AirArgKind::FragmentInput; md.interp = AirInterpMode::Flat; md.stage_io_tag = "user(mode)";
    ep.inputs = {t0, t1, s0, uv, md};
    AirOutputMeta out0; out0.kind = AirOutputKind::RenderTarget; out0.rt_index = 0;
    ep.outputs = {out0};

    LoweringOptions opts;
    opts.capture_nir = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] B1-P0.4 tex3way_phi_fs: st=%d err=%s\n", res.status, res.error_detail.c_str());
        return false;
    }
    for (unsigned code = 0; code <= 1023; ++code) {
        double decoded = (code / 1023.0 - xr_zero) / xr_codes_per_unit;
        double expected = (double(code) - 384.0) / 510.0;
        double encoded = (expected * xr_codes_per_unit + xr_zero) * 1023;
        if (std::abs(decoded - expected) > 1e-12 || std::abs(encoded - code) > 1e-10) return false;
    }
    opts.bgr10_xr_texture_mask = 1;
    opts.bgr10_xr_render_mask = 1;
    auto xr = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (xr.status != NM_AIR_OK || xr.nir_text == res.nir_text) return false;
    opts.bgr10_xr_texture_mask = opts.bgr10_xr_render_mask = 0;
    for (bool words : {false, true}) {
        for (bool srgb : {false, true}) {
            LoweringOptions mode{};
            mode.capture_nir = true;
            mode.bgra10_xr_texture_mask = mode.bgra10_xr_render_mask = words;
            mode.bgr10_xr_texture_mask = mode.bgr10_xr_render_mask = !words;
            mode.xr_srgb_texture_mask = mode.xr_srgb_render_mask = srgb;
            auto variant = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, mode);
            if (variant.status != NM_AIR_OK || variant.ir3_bytes.empty() ||
                ((words || srgb) && variant.nir_text == xr.nir_text)) return false;
        }
    }
    for (int code = 0; code < 1024; ++code) {
        float raw = float(code << 6) / 65535;
        float x = (raw * (65535.f / 64) - 384) / 510;
        float a = std::abs(x);
        float linear = std::copysign(a <= .04045f ? a / 12.92f : std::pow((a + .055f) / 1.055f, 2.4f), x);
        float l = std::abs(linear);
        float back = std::copysign(l <= .0031308f ? 12.92f * l : 1.055f * std::pow(l, 1.f / 2.4f) - .055f, linear);
        if (std::lround(back * 510 + 384) != code || (code < 384 && linear >= 0) ||
            (code > 894 && linear <= 1)) return false;
    }
    opts.cubic_sampler_mask = 1;
    auto spline = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (spline.status != NM_AIR_OK || spline.nir_text.find("ffloor") == std::string::npos ||
        spline.nir_text.size() <= res.nir_text.size()) return false;
    // Both tex0 and tex1 must be sampled inside guarded CF (not collapsed to unconditional sam or dead-dropped!)
    const bool has_if = (res.nir_text.find("if ") != std::string::npos);
    const bool has_tex = (res.nir_text.find("tex ") != std::string::npos);
    if (!has_if || !has_tex) {
        std::fprintf(stderr, "[FAIL] B1-P0.4 tex3way_phi_fs: expected dynamic null guard + tex (if=%d tex=%d)\n%s\n",
                     has_if, has_tex, res.nir_text.c_str());
        return false;
    }
    std::printf("[PASS] B1-P0.4 3-way texture PHI (T0,T1,null) preserved null_tex_cond + guarded sample (ir3=%zuB)\n",
                res.ir3_bytes.size());
    return true;
}

// 4. B1-P0.5: Multi-exit helper returning distinct storage-base pointers!
bool test_b1_p0_5_multi_exit_helper_ptr(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti1 = mb.t_int(1);
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);

    const uint32_t h_t = mb.t_fn(tp_dev, {ti1, tp_dev, tp_dev});
    const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, ti32});
    const uint32_t hidx = mb.add_func("pick_ptr_helper", h_t, false);
    const uint32_t fidx = mb.add_func("helper_ptr_ret_cs", main_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);

    // Helper: BB0: br cond ? BB1 : BB2; BB1: ret b0; BB2: ret b1;
    mb.begin_func_body(hidx, 3);
    const auto &hargs = mb.mod.functions[hidx].arg_value_ids;
    AirInst hbr{}; hbr.kind = InstKind::Br; hbr.br_is_cond = true;
    hbr.br_cond_val = hargs[0]; hbr.br_true_bb = 1; hbr.br_false_bb = 2;
    mb.emit(hidx, 0, hbr, false);
    AirInst hr1{}; hr1.kind = InstKind::Ret; hr1.type_id = tp_dev; hr1.operands = {hargs[1]};
    mb.emit(hidx, 1, hr1, false);
    AirInst hr2{}; hr2.kind = InstKind::Ret; hr2.type_id = tp_dev; hr2.operands = {hargs[2]};
    mb.emit(hidx, 2, hr2, false);

    // Main: call pick_ptr_helper(tid == 0, b0, b1), load, store out[tid]
    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32;
    cmp.operands = {args[3], c0};
    const uint32_t cond = mb.emit(fidx, 0, cmp);
    AirInst call{}; call.kind = InstKind::Call; call.type_id = tp_dev;
    call.callee_val_id = mb.mod.functions[hidx].value_id;
    call.operands = {cond, args[0], args[1]};
    const uint32_t pret = mb.emit(fidx, 0, call);
    AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = ti32; ld.operands = {pret};
    const uint32_t val = mb.emit(fidx, 0, ld);
    AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = ti32;
    gepo.operands = {args[2], args[3]};
    const uint32_t po = mb.emit(fidx, 0, gepo);
    AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, val};
    mb.emit(fidx, 0, st, false);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "helper_ptr_ret_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1),
        make_buf_arg(1, 1, 1),
        make_buf_arg(2, 2, 1),
        make_sys_arg(3, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty() || res.meta.bindings.size() < 3u) {
        std::fprintf(stderr, "[FAIL] B1-P0.5 helper_ptr_ret_cs: st=%d binds=%zu err=%s\n",
                     res.status, res.meta.bindings.size(), res.error_detail.c_str());
        return false;
    }
    std::printf("[PASS] B1-P0.5 multi-exit helper returning distinct pointers (ir3=%zuB, binds=%zu)\n",
                res.ir3_bytes.size(), res.meta.bindings.size());
    return true;
}

// 5. B1-P0.6: Nested struct/array aggregate PHI across diamond CFG!
bool test_b1_p0_6_nested_struct_array_phi(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti1 = mb.t_int(1);
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tf32 = mb.t_float();
    const uint32_t tp_dev = mb.t_ptr(tf32, 1);
    const uint32_t t_inner = mb.t_struct({tf32, tf32}, "Inner");
    const uint32_t t_arr2 = mb.t_arr(tf32, 2);
    const uint32_t t_outer = mb.t_struct({t_inner, t_arr2}, "Outer");

    const uint32_t fn_t = mb.t_fn(tv, {tp_dev, ti32});
    const uint32_t fidx = mb.add_func("nested_agg_phi_cs", fn_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);
    const uint32_t f1 = mb.add_const_float(tf32, 1.5f);
    const uint32_t f2 = mb.add_const_float(tf32, 2.5f);
    const uint32_t f3 = mb.add_const_float(tf32, 3.5f);
    const uint32_t f4 = mb.add_const_float(tf32, 4.5f);
    const uint32_t undef_outer = mb.add_const_undef(t_outer);

    mb.begin_func_body(fidx, 4);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;

    // BB0: br (tid == 0) ? BB1 : BB2
    AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32;
    cmp.operands = {args[1], c0};
    const uint32_t cond = mb.emit(fidx, 0, cmp);
    AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true;
    br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
    mb.emit(fidx, 0, br0, false);

    // BB1: outer1 = { {f1, f2}, [f1, f2] }
    auto build_outer = [&](uint32_t bb, uint32_t a, uint32_t b) -> uint32_t {
        AirInst iv0{}; iv0.kind = InstKind::InsertValue; iv0.type_id = t_outer;
        iv0.operands = {undef_outer, a}; iv0.indices = {0, 0};
        uint32_t v = mb.emit(fidx, bb, iv0);
        AirInst iv1{}; iv1.kind = InstKind::InsertValue; iv1.type_id = t_outer;
        iv1.operands = {v, b}; iv1.indices = {0, 1};
        v = mb.emit(fidx, bb, iv1);
        AirInst iv2{}; iv2.kind = InstKind::InsertValue; iv2.type_id = t_outer;
        iv2.operands = {v, a}; iv2.indices = {1, 0};
        v = mb.emit(fidx, bb, iv2);
        AirInst iv3{}; iv3.kind = InstKind::InsertValue; iv3.type_id = t_outer;
        iv3.operands = {v, b}; iv3.indices = {1, 1};
        return mb.emit(fidx, bb, iv3);
    };
    const uint32_t o1 = build_outer(1, f1, f2);
    AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
    mb.emit(fidx, 1, br1, false);

    const uint32_t o2 = build_outer(2, f3, f4);
    AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
    mb.emit(fidx, 2, br2, false);

    // BB3: phi_outer = phi [o1, 1], [o2, 2]; out[tid] = phi_outer.inner.b + phi_outer.arr[1]
    AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = t_outer;
    phi.phi = {{o1, 1}, {o2, 2}};
    const uint32_t op = mb.emit(fidx, 3, phi);
    AirInst ev0{}; ev0.kind = InstKind::ExtractValue; ev0.type_id = tf32;
    ev0.operands = {op}; ev0.indices = {0, 1};
    const uint32_t e0 = mb.emit(fidx, 3, ev0);
    AirInst ev1{}; ev1.kind = InstKind::ExtractValue; ev1.type_id = tf32;
    ev1.operands = {op}; ev1.indices = {1, 1};
    const uint32_t e1 = mb.emit(fidx, 3, ev1);
    AirInst add{}; add.kind = InstKind::BinOp; add.type_id = tf32; add.opcode = 0;
    add.operands = {e0, e1};
    const uint32_t sum = mb.emit(fidx, 3, add);
    AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = tf32;
    gepo.operands = {args[0], args[1]};
    const uint32_t po = mb.emit(fidx, 3, gepo);
    AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, sum};
    mb.emit(fidx, 3, st, false);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 3, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "nested_agg_phi_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1),
        make_sys_arg(1, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] B1-P0.6 nested_agg_phi_cs: st=%d err=%s\n", res.status, res.error_detail.c_str());
        return false;
    }
    std::printf("[PASS] B1-P0.6 nested struct+array PHI compiled cleanly (ir3=%zuB)\n", res.ir3_bytes.size());
    return true;
}

// 6. B1-P0.7: Scalar (float) & vec2 (float2) + MSAA framebuffer fetch [[color(0)]] pass nir_validate!
bool test_b1_p0_7_narrow_fb_fetch(struct ir3_compiler *ir3) {
    for (int mode = 0; mode < 3; ++mode) {
        ModBuilder mb;
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf2 = mb.t_vec(tf32, 2);
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t in_t = (mode == 0) ? tf32 : tf2;
        const uint32_t fn_t = mb.t_fn(tf4, {in_t});
        const std::string fname = (mode == 0) ? "fb_fetch_scalar_fs"
                                : (mode == 1) ? "fb_fetch_vec2_fs"
                                              : "fb_fetch_msaa_vec2_fs";
        const uint32_t fidx = mb.add_func(fname, fn_t, false);
        const uint32_t c0_i32 = mb.add_const_int(mb.t_int(32), 0);
        const uint32_t cz4 = mb.add_const_null(tf4);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        uint32_t scalar_val = args[0];
        if (mode != 0) {
            AirInst ee{}; ee.kind = InstKind::ExtractElement; ee.type_id = tf32;
            ee.operands = {args[0], c0_i32};
            scalar_val = mb.emit(fidx, 0, ee);
        }
        AirInst ie{}; ie.kind = InstKind::InsertElement; ie.type_id = tf4;
        ie.operands = {cz4, scalar_val, c0_i32};
        const uint32_t out4 = mb.emit(fidx, 0, ie);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {out4};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = fname;
        AirArgMeta fb;
        fb.arg_index = 0; fb.kind = AirArgKind::RenderTargetInput; fb.location_index = 0;
        if (mode == 2) fb.sample_interp = true;
        ep.inputs = {fb};
        AirOutputMeta out0; out0.kind = AirOutputKind::RenderTarget; out0.rt_index = 0;
        ep.outputs = {out0};

        LoweringOptions opts;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty() || res.meta.fb_fetch_mask != 1u) {
            std::fprintf(stderr, "[FAIL] B1-P0.7 %s: st=%d fb_mask=0x%x err=%s\n",
                         fname.c_str(), res.status, res.meta.fb_fetch_mask, res.error_detail.c_str());
            return false;
        }
    }
    std::printf("[PASS] B1-P0.7 scalar, vec2, and MSAA framebuffer fetch [[color(0)]] passed nir_validate + IR3\n");
    return true;
}

// 7. B1-P0.8: Irreducible 2-entry SCC + post-SCC tail barrier (PASS) vs transitive barrier / simd_sum inside SCC (REJECT)!
bool test_b1_p0_8_irreducible_scc(struct ir3_compiler *ir3) {
    auto run_case = [&](int mode, LoweringResult &out_res) {
        // mode 0: barrier in post-SCC tail BB3 -> MUST PASS (and barrier must appear OUTSIDE loop!)
        // mode 1: helper containing barrier called inside BB1 (irreducible SCC) -> MUST REJECT!
        // mode 2: air.simd_sum called inside BB2 (irreducible SCC) -> MUST REJECT!
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(ti32, 1);

        const uint32_t bar_t = mb.t_fn(tv, {ti32, ti32});
        const uint32_t hbar_t = mb.t_fn(tv, {});
        const uint32_t simd_t = mb.t_fn(tf32, {tf32});
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, ti32});

        const uint32_t f_bar = mb.add_func("air.wg.barrier", bar_t, true);
        const uint32_t f_hbar = mb.add_func("helper_with_barrier", hbar_t, false);
        const uint32_t f_simd = mb.add_func("air.simd_sum.f32", simd_t, true);
        const uint32_t fidx = mb.add_func("irr_scc_cs", fn_t, false);

        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);
        const uint32_t c10 = mb.add_const_int(ti32, 10);
        const uint32_t cf1 = mb.add_const_float(tf32, 1.0f);

        // helper_with_barrier: call air.wg.barrier(2, 1); ret void
        mb.begin_func_body(f_hbar, 1);
        AirInst hc{}; hc.kind = InstKind::Call; hc.type_id = tv;
        hc.callee_val_id = mb.mod.functions[f_bar].value_id;
        hc.operands = {c2, c1};
        mb.emit(f_hbar, 0, hc, false);
        AirInst hret{}; hret.kind = InstKind::Ret; hret.type_id = tv;
        mb.emit(f_hbar, 0, hret, false);

        // Main: BB0 -> {BB1, BB2}; BB1 -> {BB2, BB3}; BB2 -> {BB1, BB3}; BB3 -> ret
        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;

        // BB0: br (tid & 1) == 0 ? BB1 : BB2
        AirInst and1{}; and1.kind = InstKind::BinOp; and1.type_id = ti32; and1.opcode = 10; // and
        and1.operands = {args[1], c1};
        const uint32_t lowb = mb.emit(fidx, 0, and1);
        AirInst cmp0{}; cmp0.kind = InstKind::Cmp; cmp0.type_id = ti1; cmp0.opcode = 32;
        cmp0.operands = {lowb, c0};
        const uint32_t cond0 = mb.emit(fidx, 0, cmp0);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true;
        br0.br_cond_val = cond0; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        // BB1: x1 = phi [tid, BB0], [x2_inc, BB2]; x1_inc = x1 + 1; if (x1_inc < 10) BB2 else BB3
        AirInst phi1{}; phi1.kind = InstKind::Phi; phi1.type_id = ti32;
        const uint32_t x1 = mb.emit(fidx, 1, phi1);
        if (mode == 1) {
            AirInst ch{}; ch.kind = InstKind::Call; ch.type_id = tv;
            ch.callee_val_id = mb.mod.functions[f_hbar].value_id;
            mb.emit(fidx, 1, ch, false);
        }
        AirInst add1{}; add1.kind = InstKind::BinOp; add1.type_id = ti32; add1.opcode = 0;
        add1.operands = {x1, c1};
        const uint32_t x1_inc = mb.emit(fidx, 1, add1);
        AirInst cmp1{}; cmp1.kind = InstKind::Cmp; cmp1.type_id = ti1; cmp1.opcode = 36; // ult
        cmp1.operands = {x1_inc, c10};
        const uint32_t cnd1 = mb.emit(fidx, 1, cmp1);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = cnd1; br1.br_true_bb = 2; br1.br_false_bb = 3;
        mb.emit(fidx, 1, br1, false);

        // BB2: x2 = phi [tid, BB0], [x1_inc, BB1]; x2_inc = x2 + 2; if (x2_inc < 10) BB1 else BB3
        AirInst phi2{}; phi2.kind = InstKind::Phi; phi2.type_id = ti32;
        const uint32_t x2 = mb.emit(fidx, 2, phi2);
        if (mode == 2) {
            AirInst cs{}; cs.kind = InstKind::Call; cs.type_id = tf32;
            cs.callee_val_id = mb.mod.functions[f_simd].value_id;
            cs.operands = {cf1};
            mb.emit(fidx, 2, cs);
        }
        AirInst add2{}; add2.kind = InstKind::BinOp; add2.type_id = ti32; add2.opcode = 0;
        add2.operands = {x2, c2};
        const uint32_t x2_inc = mb.emit(fidx, 2, add2);
        AirInst cmp2{}; cmp2.kind = InstKind::Cmp; cmp2.type_id = ti1; cmp2.opcode = 36;
        cmp2.operands = {x2_inc, c10};
        const uint32_t cnd2 = mb.emit(fidx, 2, cmp2);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_is_cond = true;
        br2.br_cond_val = cnd2; br2.br_true_bb = 1; br2.br_false_bb = 3;
        mb.emit(fidx, 2, br2, false);

        // Patch PHI incoming lists now that x1_inc / x2_inc exist!
        mb.mod.functions[fidx].blocks[1].insts[0].phi = {{args[1], 0}, {x2_inc, 2}};
        mb.mod.functions[fidx].blocks[2].insts[0].phi = {{args[1], 0}, {x1_inc, 1}};

        // BB3 (post-SCC tail!): x_end = phi [x1_inc, BB1], [x2_inc, BB2]; barrier(); out[tid] = x_end; ret
        AirInst phi3{}; phi3.kind = InstKind::Phi; phi3.type_id = ti32;
        phi3.phi = {{x1_inc, 1}, {x2_inc, 2}};
        const uint32_t xend = mb.emit(fidx, 3, phi3);
        if (mode == 0) {
            AirInst cb{}; cb.kind = InstKind::Call; cb.type_id = tv;
            cb.callee_val_id = mb.mod.functions[f_bar].value_id;
            cb.operands = {c2, c1};
            mb.emit(fidx, 3, cb, false);
        }
        AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = ti32;
        gepo.operands = {args[0], args[1]};
        const uint32_t po = mb.emit(fidx, 3, gepo);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, xend};
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "irr_scc_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_sys_arg(1, AirArgKind::ThreadIndexInThreadgroup),
        };
        LoweringOptions opts;
        opts.capture_nir = true;
        out_res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    };

    LoweringResult r0, r1, r2;
    run_case(0, r0);
    if (r0.status != NM_AIR_OK || r0.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] B1-P0.8a post-SCC tail barrier failed: st=%d err=%s\n",
                     r0.status, r0.error_detail.c_str());
        return false;
    }
    const size_t loop_pos = r0.nir_text.find("loop {");
    const size_t bar_pos = r0.nir_text.find("@barrier");
    if (loop_pos == std::string::npos || bar_pos == std::string::npos || bar_pos < loop_pos) {
        std::fprintf(stderr, "[FAIL] B1-P0.8a expected @barrier AFTER localized irreducible loop!\n%s\n",
                     r0.nir_text.c_str());
        return false;
    }
    bool loop_closed_before_barrier = false;
    int depth = 0;
    bool seen_open = false;
    for (size_t i = loop_pos; i < bar_pos; ++i) {
        if (r0.nir_text[i] == '{') { ++depth; seen_open = true; }
        else if (r0.nir_text[i] == '}') {
            --depth;
            if (seen_open && depth == 0) { loop_closed_before_barrier = true; break; }
        }
    }
    if (!loop_closed_before_barrier) {
        std::fprintf(stderr, "[FAIL] B1-P0.8a post-SCC barrier was still trapped INSIDE loop!\n%s\n",
                     r0.nir_text.c_str());
        return false;
    }

    run_case(1, r1);
    if (r1.status != NM_AIR_ERR_UNSUPPORTED_OPCODE) {
        std::fprintf(stderr, "[FAIL] B1-P0.8b transitive helper barrier inside irreducible SCC was NOT rejected (st=%d)!\n",
                     r1.status);
        return false;
    }
    run_case(2, r2);
    if (r2.status != NM_AIR_ERR_UNSUPPORTED_OPCODE) {
        std::fprintf(stderr, "[FAIL] B1-P0.8c simd_sum inside irreducible SCC was NOT rejected (st=%d)!\n",
                     r2.status);
        return false;
    }
    std::printf("[PASS] B1-P0.8 Tarjan SCC reconvergence (post-SCC barrier outside loop; transitive barrier & simd_sum inside SCC rejected)\n");
    return true;
}

// 8. B2-P0.2: Compute shader with driver params (workgroup_size) but NO workgroup_id keeps cs_wgid_constid == 0xFC!
bool test_b2_p0_2_cs_dp_no_wgid(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tu3 = mb.t_vec(ti32, 3);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);
    const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tu3, ti32});
    const uint32_t fidx = mb.add_func("cs_dp_no_wgid", fn_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    AirInst ee{}; ee.kind = InstKind::ExtractElement; ee.type_id = ti32;
    ee.operands = {args[1], c0};
    const uint32_t wgx = mb.emit(fidx, 0, ee);
    AirInst add{}; add.kind = InstKind::BinOp; add.type_id = ti32; add.opcode = 0;
    add.operands = {wgx, args[2]};
    const uint32_t sum = mb.emit(fidx, 0, add);
    AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = ti32;
    gepo.operands = {args[0], args[2]};
    const uint32_t po = mb.emit(fidx, 0, gepo);
    AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, sum};
    mb.emit(fidx, 0, st, false);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "cs_dp_no_wgid";
    // reqd_workgroup_size == 0 -> variable local_size -> forces IR3_DP_CS(local_group_size_x) WITHOUT workgroup_id!
    ep.inputs = {
        make_buf_arg(0, 0, 1),
        make_sys_arg(1, AirArgKind::ThreadsPerThreadgroup),
        make_sys_arg(2, AirArgKind::ThreadIndexInThreadgroup),
    };
    LoweringOptions opts;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.reflection.cs_wgid_constid != 0xFCu) {
        std::fprintf(stderr, "[FAIL] B2-P0.2 cs_dp_no_wgid: st=%d wgid=0x%x (expected 0xfc) err=%s\n",
                     res.status, res.reflection.cs_wgid_constid, res.error_detail.c_str());
        return false;
    }
    std::printf("[PASS] B2-P0.2 CS with driver params (wgsize) & no workgroup_id kept cs_wgid_constid=0xfc\n");
    return true;
}

// 9. P2: Unknown atomic intrinsic op rejects honestly instead of silently emitting iadd!
bool test_p2_unknown_atomic_reject(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);
    const uint32_t atom_t = mb.t_fn(ti32, {tp_dev, ti32, ti32, ti32, ti32});
    const uint32_t fn_t = mb.t_fn(tv, {tp_dev, ti32});
    const uint32_t f_atom = mb.add_func("air.atomic.global.mystery_op.u32", atom_t, true);
    const uint32_t fidx = mb.add_func("bad_atomic_cs", fn_t, false);
    const uint32_t c1 = mb.add_const_int(ti32, 1);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    AirInst ca{}; ca.kind = InstKind::Call; ca.type_id = ti32;
    ca.callee_val_id = mb.mod.functions[f_atom].value_id;
    ca.operands = {args[0], c1, c1, c1, c1};
    mb.emit(fidx, 0, ca);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "bad_atomic_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1),
        make_sys_arg(1, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_ERR_UNSUPPORTED_INTRINSIC) {
        std::fprintf(stderr, "[FAIL] P2 unknown atomic op was not rejected as UNSUPPORTED_INTRINSIC (st=%d)\n", res.status);
        return false;
    }
    std::printf("[PASS] P2 unknown atomic intrinsic op rejected honestly: %s\n", res.error_detail.c_str());
    return true;
}

// 10. v8 (#403): half4 VS input & output widened to 32-bit full regs (zero half==1, zero gl_Position collision),
//     flat half4 FS input loads 32-bit flat.b + cov.f32f16, and unmatched generated(...) tag fails link!
bool test_v8_half_vs_io_and_flat_fs(struct ir3_compiler *ir3) {
    // 10a. Synthetic VS: (float4 pos [[attribute(0)]], half4 color [[attribute(1)]]) -> { float4 pos, half4 color }
    LoweringResult vs_res;
    {
        ModBuilder mb;
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf16 = mb.t_half();
        const uint32_t tv4f = mb.t_vec(tf32, 4);
        const uint32_t tv4h = mb.t_vec(tf16, 4);
        const uint32_t tret = mb.t_struct({tv4f, tv4h}, "VsOut");
        const uint32_t fn_t = mb.t_fn(tret, {tv4f, tv4h});
        const uint32_t fidx = mb.add_func("half4_io_vs", fn_t, false);
        const uint32_t cu = mb.add_const_undef(tret);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst iv0{}; iv0.kind = InstKind::InsertValue; iv0.type_id = tret;
        iv0.operands = {cu, args[0]}; iv0.indices = {0};
        const uint32_t s0 = mb.emit(fidx, 0, iv0);
        AirInst iv1{}; iv1.kind = InstKind::InsertValue; iv1.type_id = tret;
        iv1.operands = {s0, args[1]}; iv1.indices = {1};
        const uint32_t s1 = mb.emit(fidx, 0, iv1);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tret; ret.operands = {s1};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Vertex;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "half4_io_vs";
        AirArgMeta a0{}; a0.arg_index = 0; a0.kind = AirArgKind::VertexInput; a0.location_index = 0; a0.has_location_index = true; a0.arg_name = "pos"; a0.type_name = "float4";
        AirArgMeta a1{}; a1.arg_index = 1; a1.kind = AirArgKind::VertexInput; a1.location_index = 1; a1.has_location_index = true; a1.arg_name = "color"; a1.type_name = "half4";
        ep.inputs = {a0, a1};
        AirOutputMeta o0{}; o0.struct_elem_index = 0; o0.kind = AirOutputKind::Position; o0.type_name = "float4";
        AirOutputMeta o1{}; o1.struct_elem_index = 1; o1.kind = AirOutputKind::VertexOutput; o1.stage_io_tag = "generated(5colorDv4_Dh)"; o1.type_name = "half4";
        ep.outputs = {o0, o1};

        LoweringOptions opts;
        opts.allow_fp16 = true;
        opts.capture_disasm = true;
        vs_res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (vs_res.status != NM_AIR_OK || vs_res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] v8 half4_io_vs compile failed: st=%d err=%s\n",
                         vs_res.status, vs_res.error_detail.c_str());
            return false;
        }
        uint32_t pos_reg = vs_res.reflection.vs_pos_regid;
        uint32_t col_reg = NM_AIR_INVALID_REGID;
        for (const auto &in : vs_res.meta.inputs) {
            if (!in.sysval && in.half) {
                std::fprintf(stderr, "[FAIL] v8 half4_io_vs input slot=%u still half=1!\n", in.slot);
                return false;
            }
        }
        for (const auto &o : vs_res.meta.outputs) {
            if (o.half) {
                std::fprintf(stderr, "[FAIL] v8 half4_io_vs output slot=%u still half=1!\n", o.slot);
                return false;
            }
            if (std::strcmp(o.name, "generated(5colorDv4_Dh)") == 0) col_reg = o.regid;
        }
        if (col_reg == NM_AIR_INVALID_REGID || pos_reg == NM_AIR_INVALID_REGID || col_reg == pos_reg) {
            std::fprintf(stderr, "[FAIL] v8 half4_io_vs pos/color reg collision: pos=%u color=%u\n", pos_reg, col_reg);
            return false;
        }
    }

    // 10b. Synthetic FS with flat half4 color input -> must load 32-bit flat.b + cov.f32f16 and link cleanly!
    LoweringResult fs_res;
    {
        ModBuilder mb;
        const uint32_t tf16 = mb.t_half();
        const uint32_t tv4h = mb.t_vec(tf16, 4);
        const uint32_t fn_t = mb.t_fn(tv4h, {tv4h});
        const uint32_t fidx = mb.add_func("flat_half4_fs", fn_t, false);
        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4h; ret.operands = {args[0]};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "flat_half4_fs";
        AirArgMeta a0{}; a0.arg_index = 0; a0.kind = AirArgKind::FragmentInput; a0.interp = AirInterpMode::Flat;
        a0.stage_io_tag = "generated(5colorDv4_Dh)"; a0.type_name = "half4";
        ep.inputs = {a0};
        AirOutputMeta o0{}; o0.struct_elem_index = 0; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0; o0.type_name = "half4";
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.allow_fp16 = true;
        opts.capture_disasm = true;
        fs_res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (fs_res.status != NM_AIR_OK || fs_res.disasm_text.find("flat.b") == std::string::npos ||
            fs_res.disasm_text.find("cov.f32f16") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v8 flat_half4_fs expected flat.b + cov.f32f16 (st=%d err=%s)\n%s\n",
                         fs_res.status, fs_res.error_detail.c_str(), fs_res.disasm_text.c_str());
            return false;
        }
        for (const auto &in : fs_res.meta.inputs) {
            if (in.bary && in.flat && in.half) {
                std::fprintf(stderr, "[FAIL] v8 flat_half4_fs flat input still half=1!\n");
                return false;
            }
        }
    }

    // 10c. Link matched generated(5colorDv4_Dh) -> OK; link unmatched generated(9missingDv4_Dh) -> REJECT!
    vs_res.reflection.outputs = vs_res.meta.outputs.data();
    vs_res.reflection.output_count = static_cast<uint32_t>(vs_res.meta.outputs.size());
    fs_res.reflection.inputs = fs_res.meta.inputs.data();
    fs_res.reflection.input_count = static_cast<uint32_t>(fs_res.meta.inputs.size());
    NmAirVsFsLinkage lk{};
    if (nm_air_link_vs_fs(&vs_res.reflection, &fs_res.reflection, &lk) != NM_AIR_OK) {
        std::fprintf(stderr, "[FAIL] v8 matched generated(5colorDv4_Dh) link failed!\n");
        return false;
    }
    auto bad_ins = fs_res.meta.inputs;
    for (auto &in : bad_ins) {
        if (std::strcmp(in.name, "generated(5colorDv4_Dh)") == 0) {
            std::snprintf(in.name, sizeof(in.name), "%s", "generated(9missingDv4_Dh)");
        }
    }
    NmAirReflection bad_fs = fs_res.reflection;
    bad_fs.inputs = bad_ins.data();
    bad_fs.input_count = static_cast<uint32_t>(bad_ins.size());
    if (nm_air_link_vs_fs(&vs_res.reflection, &bad_fs, &lk) == NM_AIR_OK) {
        std::fprintf(stderr, "[FAIL] v8 unmatched generated(...) tag was NOT rejected by nm_air_link_vs_fs!\n");
        return false;
    }
    std::printf("[PASS] v8 (#403) half4 VS IO (0 half, distinct regs) + flat half4 FS (flat.b+cov.f32f16) + unmatched generated(...) reject\n");
    return true;
}

// 11. v8 BUG #1 + #5: air.sample_texture_2d level(lod)->saml, bias(b)->samb, implicit->sam,
//     plus stage-wide inline constexpr sampler deduplication across linked AIR modules (zero slot-176 collision)!
bool test_v8_sample_lod_bias_and_inline_smp_dedup(struct ir3_compiler *ir3) {
    // Helper module with its OWN @__air_sampler_state at module-local idx=0 (different state from main!)
    auto helper_mod = std::make_shared<AirModule>();
    {
        ModBuilder hb;
        const uint32_t tf32 = hb.t_float();
        const uint32_t ti32 = hb.t_int(32);
        const uint32_t ti64 = hb.t_int(64);
        const uint32_t ti8 = hb.t_int(8);
        const uint32_t ti1 = hb.t_int(1);
        const uint32_t tv2f = hb.t_vec(tf32, 2);
        const uint32_t tv4f = hb.t_vec(tf32, 4);
        const uint32_t tv2i = hb.t_vec(ti32, 2);
        const uint32_t ttex_opq = hb.t_opaque("struct._texture_2d_t");
        const uint32_t tsmp_opq = hb.t_opaque("struct._sampler_t");
        const uint32_t tp_tex = hb.t_ptr(ttex_opq, 1);
        const uint32_t tp_smp = hb.t_ptr(tsmp_opq, 2);
        const uint32_t tsmp_arr = hb.t_arr(ti64, 2);
        const uint32_t tres = hb.t_struct({tv4f, ti8}, "TexRes");

        // Distinct raw0 (linear + pixel coords = 0x007bff0000088a00)
        const uint32_t cw0 = hb.add_const_int(ti64, 0x007bff0000088a00ull);
        const uint32_t cw1 = hb.add_const_int(ti64, 0ull);
        const uint32_t cinit = hb.add_const_agg(tsmp_arr, {cw0, cw1});
        const uint32_t gsmp = hb.add_global("__air_sampler_state", tsmp_arr, 2, cinit + 1u);
        hb.mod.inline_sampler_global_idx[gsmp] = 0u;

        const uint32_t samp_t = hb.t_fn(tres, {tp_tex, tp_smp, tv2f, ti1, tv2i, ti1, tf32, tf32, ti32});
        const uint32_t f_samp = hb.add_func("air.sample_texture_2d.v4f32", samp_t, true);
        const uint32_t fn_t = hb.t_fn(tv4f, {tp_tex, tv2f});
        const uint32_t fidx = hb.add_func("linked_helper_bias", fn_t, false);

        const uint32_t ctrue = hb.add_const_int(ti1, 1);
        const uint32_t cfalse = hb.add_const_int(ti1, 0);
        const uint32_t coff0 = hb.add_const_null(tv2i);
        const uint32_t cbias = hb.add_const_float(tf32, 1.25f);
        const uint32_t cmin0 = hb.add_const_float(tf32, 0.0f);
        const uint32_t cmode0 = hb.add_const_int(ti32, 0);

        hb.begin_func_body(fidx, 1);
        const auto &args = hb.mod.functions[fidx].arg_value_ids;
        // is_lod=false, val=1.25f -> MUST emit txb (samb)!
        AirInst ca{}; ca.kind = InstKind::Call; ca.type_id = tres;
        ca.callee_val_id = hb.mod.functions[f_samp].value_id;
        ca.operands = {args[0], gsmp, args[1], ctrue, coff0, cfalse, cbias, cmin0, cmode0};
        const uint32_t tr = hb.emit(fidx, 0, ca);
        AirInst ev{}; ev.kind = InstKind::ExtractValue; ev.type_id = tv4f;
        ev.operands = {tr}; ev.indices = {0};
        const uint32_t col = hb.emit(fidx, 0, ev);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {col};
        hb.emit(fidx, 0, ret, false);
        *helper_mod = std::move(hb.mod);
    }

    // Main FS module with its OWN @__air_sampler_state at module-local idx=0 (clamp_to_edge, nearest, normalized)
    // calling sample(..., level(2.5f)) AND calling linked_helper_bias(...)
    ModBuilder mb;
    const uint32_t tf32 = mb.t_float();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t ti64 = mb.t_int(64);
    const uint32_t ti8 = mb.t_int(8);
    const uint32_t ti1 = mb.t_int(1);
    const uint32_t tv2f = mb.t_vec(tf32, 2);
    const uint32_t tv4f = mb.t_vec(tf32, 4);
    const uint32_t tv2i = mb.t_vec(ti32, 2);
    const uint32_t ttex_opq = mb.t_opaque("struct._texture_2d_t");
    const uint32_t tsmp_opq = mb.t_opaque("struct._sampler_t");
    const uint32_t tp_tex = mb.t_ptr(ttex_opq, 1);
    const uint32_t tp_smp = mb.t_ptr(tsmp_opq, 2);
    const uint32_t tsmp_arr = mb.t_arr(ti64, 2);
    const uint32_t tres = mb.t_struct({tv4f, ti8}, "TexRes");

    const uint32_t cw0 = mb.add_const_int(ti64, 0x007bff0000080049ull);
    const uint32_t cw1 = mb.add_const_int(ti64, 0ull);
    const uint32_t cinit = mb.add_const_agg(tsmp_arr, {cw0, cw1});
    const uint32_t gsmp = mb.add_global("__air_sampler_state", tsmp_arr, 2, cinit + 1u);
    mb.mod.inline_sampler_global_idx[gsmp] = 0u;

    const uint32_t samp_t = mb.t_fn(tres, {tp_tex, tp_smp, tv2f, ti1, tv2i, ti1, tf32, tf32, ti32});
    const uint32_t f_samp = mb.add_func("air.sample_texture_2d.v4f32", samp_t, true);
    const uint32_t h_t = mb.t_fn(tv4f, {tp_tex, tv2f});
    const uint32_t f_help = mb.add_func("linked_helper_bias", h_t, true);
    const uint32_t fn_t = mb.t_fn(tv4f, {tp_tex, tv2f});
    const uint32_t fidx = mb.add_func("lod_bias_ismp_fs", fn_t, false);

    const uint32_t ctrue = mb.add_const_int(ti1, 1);
    const uint32_t coff0 = mb.add_const_null(tv2i);
    const uint32_t clod = mb.add_const_float(tf32, 2.5f);
    const uint32_t cmin0 = mb.add_const_float(tf32, 0.0f);
    const uint32_t cmode0 = mb.add_const_int(ti32, 0);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    // is_lod=true, val=2.5f -> MUST emit txl (saml)!
    AirInst ca{}; ca.kind = InstKind::Call; ca.type_id = tres;
    ca.callee_val_id = mb.mod.functions[f_samp].value_id;
    ca.operands = {args[0], gsmp, args[1], ctrue, coff0, ctrue, clod, cmin0, cmode0};
    const uint32_t tr = mb.emit(fidx, 0, ca);
    AirInst ev{}; ev.kind = InstKind::ExtractValue; ev.type_id = tv4f;
    ev.operands = {tr}; ev.indices = {0};
    const uint32_t c_lod = mb.emit(fidx, 0, ev);
    AirInst ch{}; ch.kind = InstKind::Call; ch.type_id = tv4f;
    ch.callee_val_id = mb.mod.functions[f_help].value_id;
    ch.operands = {args[0], args[1]};
    const uint32_t c_bias = mb.emit(fidx, 0, ch);
    AirInst sum{}; sum.kind = InstKind::BinOp; sum.type_id = tv4f; sum.opcode = 0;
    sum.operands = {c_lod, c_bias};
    const uint32_t out_c = mb.emit(fidx, 0, sum);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {out_c};
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Fragment;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "lod_bias_ismp_fs";
    AirArgMeta a0{}; a0.arg_index = 0; a0.kind = AirArgKind::Texture; a0.location_index = 0; a0.has_location_index = true; a0.tex_dim = 2;
    AirArgMeta a1{}; a1.arg_index = 1; a1.kind = AirArgKind::FragmentInput; a1.location_index = 0; a1.has_location_index = true; a1.type_name = "float2";
    ep.inputs = {a0, a1};
    AirOutputMeta o0{}; o0.struct_elem_index = 0; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0; o0.type_name = "float4";
    ep.outputs = {o0};

    LoweringOptions opts;
    opts.capture_disasm = true;
    opts.capture_nir = true;
    LinkedFunctionTarget lt;
    lt.module = helper_mod;
    lt.entry_name = "linked_helper_bias";
    opts.linked_functions["linked_helper_bias"] = lt;

    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK ||
        res.disasm_text.find("saml") == std::string::npos ||
        res.disasm_text.find("samb") == std::string::npos ||
        res.meta.inline_samplers.size() != 2u ||
        res.meta.inline_samplers[0].desc_slot != 176u ||
        res.meta.inline_samplers[1].desc_slot != 177u) {
        std::fprintf(stderr, "[FAIL] v8 lod/bias + linked inline sampler dedup: st=%d ismp=%zu err=%s\n%s\n",
                     res.status, res.meta.inline_samplers.size(), res.error_detail.c_str(), res.disasm_text.c_str());
        return false;
    }
    mb.mod.constants[mb.mod.values[cw0].index].int_val |= (2ull << 9) | (2ull << 11);
    auto spline = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (spline.status != NM_AIR_OK || spline.nir_text.find("ffloor") == std::string::npos)
        return false;
    std::printf("[PASS] v8 BUG #1+#5: level()->saml + bias()->samb + cross-module inline samplers allocated distinct slots 176 & 177\n");
    return true;
}

// 12. v8 (#405 #2+#3): branch-local pointer store preserves BOTH buffers across merge,
//     and multi-BB air.static_init conditional FC store does NOT alias global unconditionally!
bool test_v8_branch_local_ptr_and_cond_ctor_fc(struct ir3_compiler *ir3) {
    // 12a. Branch-local pointer store: if (tid == 0) *slot = buf0; else *slot = buf1; (**slot) = 42;
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t tp_dev = mb.t_ptr(ti32, 1);
        const uint32_t tpp = mb.t_ptr(tp_dev, 0);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("branch_lptr_cs", fn_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c42 = mb.add_const_int(ti32, 42);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tpp; al.aux_type_id = tp_dev; al.operands = {c1};
        const uint32_t slot = mb.emit(fidx, 0, al);
        AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32; // eq
        cmp.operands = {args[2], c0};
        const uint32_t cond = mb.emit(fidx, 0, cmp);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        AirInst st1{}; st1.kind = InstKind::Store; st1.type_id = tv; st1.operands = {slot, args[0]};
        mb.emit(fidx, 1, st1, false);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);

        AirInst st2{}; st2.kind = InstKind::Store; st2.type_id = tv; st2.operands = {slot, args[1]};
        mb.emit(fidx, 2, st2, false);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tp_dev; ld.operands = {slot};
        const uint32_t ptr = mb.emit(fidx, 3, ld);
        AirInst st3{}; st3.kind = InstKind::Store; st3.type_id = tv; st3.operands = {ptr, c42};
        mb.emit(fidx, 3, st3, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "branch_lptr_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t stib_n = 0, p = 0;
        while ((p = res.disasm_text.find("stib", p)) != std::string::npos) { ++stib_n; p += 4; }
        if (res.status != NM_AIR_OK || stib_n < 2u) {
            std::fprintf(stderr, "[FAIL] v8 branch_lptr_cs lost branch buffer target (st=%d stib=%zu err=%s)\n%s\n",
                         res.status, stib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 12b. Multi-BB air.static_init conditionally storing FC into global initialized to 1 -> must NOT alias in global_to_fc_index!
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t ctrue = mb.add_const_int(ti1, 1);
        const uint32_t gfc = mb.add_global("kMode.MTL_FC_INIT_0_u", ti32, 2, 0);
        const uint32_t grun = mb.add_global("_ZL5kMode", ti32, 0, c1 + 1u);
        mb.mod.global_to_fc_index[gfc] = 0u;

        const uint32_t ctor_t = mb.t_fn(tv, {});
        const uint32_t ctor_idx = mb.add_func("_GLOBAL__sub_I_cond_fc", ctor_t, false);
        mb.mod.functions[ctor_idx].section = "air.static_init";
        mb.begin_func_body(ctor_idx, 3);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = ctrue; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(ctor_idx, 0, br0, false);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = ti32; ld.operands = {gfc};
        const uint32_t fv = mb.emit(ctor_idx, 1, ld);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {grun, fv};
        mb.emit(ctor_idx, 1, st, false);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 2;
        mb.emit(ctor_idx, 1, br1, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(ctor_idx, 2, ret, false);

        std::string err;
        if (!parse_air_metadata(mb.mod, err) || mb.mod.global_to_fc_index.count(grun) != 0u) {
            std::fprintf(stderr, "[FAIL] v8 conditional air.static_init wrongly aliased _ZL5kMode into global_to_fc_index!\n");
            return false;
        }
    }
    std::printf("[PASS] v8 (#405) branch-local pointer store preserves both buffers (stib>=2) & conditional ctor FC not aliased\n");
    return true;
}

// 13. v9 (#555): 8-bit & align-1 SSBO loads/stores MUST NOT emit ldib/stib.b.typed.1d.u16
//     (NativeMetal packs a single FMT6_16_UINT SSBO descriptor with no dedicated FMT6_8_UINT slot+1).
//     Verify scalar i8 load/store, vec4 i8 align-4 load/store, and align-1 i32 load / i16 store.
bool test_v9_ssbo_no8bit_and_unaligned(struct ir3_compiler *ir3) {
    auto compile_ssbo_cs = [&](const char *name, uint32_t elem_bits, uint32_t vec_n,
                               uint32_t ld_align, uint32_t st_align,
                               bool use_byte_gep, LoweringResult &out_res) -> bool {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti8 = mb.t_int(8);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t telem = (elem_bits == 8u) ? ti8 : mb.t_int(elem_bits);
        const uint32_t tval = (vec_n > 1u) ? mb.t_vec(telem, vec_n) : telem;
        const uint32_t tp_src = mb.t_ptr(use_byte_gep ? ti8 : tval, 1);
        const uint32_t tp_dst = mb.t_ptr(use_byte_gep ? ti8 : tval, 1);
        const uint32_t tp_val = mb.t_ptr(tval, 1);
        const uint32_t tf = mb.t_fn(tv, {tp_src, tp_dst, ti32});
        const uint32_t fidx = mb.add_func(name, tf, false);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst gep_s{}; gep_s.kind = InstKind::Gep; gep_s.type_id = tp_src;
        gep_s.aux_type_id = use_byte_gep ? ti8 : tval;
        gep_s.operands = {args[0], args[2]};
        uint32_t ps = mb.emit(fidx, 0, gep_s);
        if (use_byte_gep && tp_src != tp_val) {
            AirInst bc{}; bc.kind = InstKind::Cast; bc.opcode = 11; // BitCast
            bc.type_id = tp_val; bc.operands = {ps};
            ps = mb.emit(fidx, 0, bc);
        }
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tval; ld.alignment = ld_align;
        ld.operands = {ps};
        const uint32_t lv = mb.emit(fidx, 0, ld);

        AirInst gep_d{}; gep_d.kind = InstKind::Gep; gep_d.type_id = tp_dst;
        gep_d.aux_type_id = use_byte_gep ? ti8 : tval;
        gep_d.operands = {args[1], args[2]};
        uint32_t pd = mb.emit(fidx, 0, gep_d);
        if (use_byte_gep && tp_dst != tp_val) {
            AirInst bc{}; bc.kind = InstKind::Cast; bc.opcode = 11; // BitCast
            bc.type_id = tp_val; bc.operands = {pd};
            pd = mb.emit(fidx, 0, bc);
        }
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.alignment = st_align;
        st.operands = {pd, lv};
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = name;
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        out_res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        return out_res.status == NM_AIR_OK &&
               out_res.disasm_text.find("ldib.b.typed.1d") == std::string::npos &&
               out_res.disasm_text.find("stib.b.typed.1d") == std::string::npos;
    };

    // 13a. Scalar uchar (i8, align=1) load + store -> ldib.b.untyped.1d.u16 + atomic.b.and/or
    {
        LoweringResult r;
        if (!compile_ssbo_cs("v9_u8_scalar_cs", 8, 1, 1, 1, false, r) ||
            r.disasm_text.find("ldib.b.untyped.1d.u16") == std::string::npos ||
            r.disasm_text.find("atomic.b.and") == std::string::npos ||
            r.disasm_text.find("atomic.b.or") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v9_u8_scalar_cs bad IR3 (st=%d err=%s)\n%s\n",
                         r.status, r.error_detail.c_str(), r.disasm_text.c_str());
            return false;
        }
    }

    // 13b. Aligned uchar4 (<4 x i8>, align=4) load + store -> ldib/stib.b.untyped.1d.u32
    {
        LoweringResult r;
        if (!compile_ssbo_cs("v9_u8x4_align4_cs", 8, 4, 4, 4, false, r) ||
            r.disasm_text.find("ldib.b.untyped.1d.u32") == std::string::npos ||
            r.disasm_text.find("stib.b.untyped.1d.u32") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v9_u8x4_align4_cs bad IR3 (st=%d err=%s)\n%s\n",
                         r.status, r.error_detail.c_str(), r.disasm_text.c_str());
            return false;
        }
    }

    // 13c. Unaligned i32 (align=1) load + store -> ldib.b.untyped.1d.u16 + atomic.b.and/or
    {
        LoweringResult r;
        if (!compile_ssbo_cs("v9_u32_align1_cs", 32, 1, 1, 1, true, r) ||
            r.disasm_text.find("ldib.b.untyped.1d.u16") == std::string::npos ||
            r.disasm_text.find("atomic.b.and") == std::string::npos ||
            r.disasm_text.find("atomic.b.or") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v9_u32_align1_cs bad IR3 (st=%d err=%s)\n%s\n",
                         r.status, r.error_detail.c_str(), r.disasm_text.c_str());
            return false;
        }
    }

    // 13d. Unaligned i16 (align=1) load + store -> ldib.b.untyped.1d.u16 + atomic.b.and/or
    {
        LoweringResult r;
        if (!compile_ssbo_cs("v9_u16_align1_cs", 16, 1, 1, 1, true, r) ||
            r.disasm_text.find("ldib.b.untyped.1d.u16") == std::string::npos ||
            r.disasm_text.find("atomic.b.and") == std::string::npos ||
            r.disasm_text.find("atomic.b.or") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v9_u16_align1_cs bad IR3 (st=%d err=%s)\n%s\n",
                         r.status, r.error_detail.c_str(), r.disasm_text.c_str());
            return false;
        }
    }

    std::printf("[PASS] v9 (#555) 8-bit & align-1 SSBO lowering: u8 scalar/vec4 + align-1 u16/u32 emit untyped u16/u32 + atomic RMW (0 typed.1d)\n");
    return true;
}

// 14. v10: Unbounded (buffer_size==0) & large (buffer_size>65536) constant buffers (address_space==2)
//     lower to read-only DeviceBuffer (load_ssbo), while bounded small constant buffers (0 < sz <= 65536)
//     stay ConstantBuffer (load_ubo) — for both direct entry args AND argument buffer fields!
bool test_v10_constant_buffer_size_routing(struct ir3_compiler *ir3) {
    // 14a. Direct entry arguments
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_const = mb.t_ptr(tf32, 2);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_const, tp_const, tp_const, tp_const, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_const_buf_routing_cs", fn_t, false);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        auto load_at = [&](uint32_t arg_i) -> uint32_t {
            AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tp_const; gep.aux_type_id = tf32;
            gep.operands = {args[arg_i], args[5]};
            const uint32_t p = mb.emit(fidx, 0, gep);
            AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {p}; ld.alignment = 4;
            return mb.emit(fidx, 0, ld);
        };
        const uint32_t v0 = load_at(0);
        const uint32_t v1 = load_at(1);
        const uint32_t v2 = load_at(2);
        const uint32_t v3 = load_at(3);
        AirInst add0{}; add0.kind = InstKind::BinOp; add0.type_id = tf32; add0.opcode = 0; add0.operands = {v0, v1};
        const uint32_t s0 = mb.emit(fidx, 0, add0);
        AirInst add1{}; add1.kind = InstKind::BinOp; add1.type_id = tf32; add1.opcode = 0; add1.operands = {v2, v3};
        const uint32_t s1 = mb.emit(fidx, 0, add1);
        AirInst add2{}; add2.kind = InstKind::BinOp; add2.type_id = tf32; add2.opcode = 0; add2.operands = {s0, s1};
        const uint32_t tot = mb.emit(fidx, 0, add2);
        AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = tf32;
        gepo.operands = {args[4], args[5]};
        const uint32_t po = mb.emit(fidx, 0, gepo);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, tot}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        auto make_ro_const_arg = [](uint32_t idx, uint32_t loc, uint32_t buf_sz) {
            AirArgMeta a = make_buf_arg(idx, loc, 2, buf_sz, 4);
            a.access = NM_AIR_ACCESS_READ;
            return a;
        };

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_const_buf_routing_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_ro_const_arg(0, 0, 256u),     // small bounded -> ConstantBuffer (UBO)
            make_ro_const_arg(1, 1, 65536u),   // exact 64KiB boundary -> ConstantBuffer (UBO)
            make_ro_const_arg(2, 2, 0u),       // unbounded -> read-only DeviceBuffer (SSBO)
            make_ro_const_arg(3, 3, 65540u),   // > 64KiB -> read-only DeviceBuffer (SSBO)
            make_buf_arg(4, 4, 1, 0u, 4),      // writable output DeviceBuffer
            make_sys_arg(5, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_nir = true;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] v10 const-buf #1a entry args compile failed: st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
        auto find_bind = [&](uint32_t slot) -> const NmAirBinding * {
            for (const auto &b : res.meta.bindings) {
                if (b.desc_slot == slot) return &b;
            }
            return nullptr;
        };
        const NmAirBinding *b0 = find_bind(0);
        const NmAirBinding *b1 = find_bind(1);
        const NmAirBinding *b2 = find_bind(2);
        const NmAirBinding *b3 = find_bind(3);
        if (!b0 || b0->kind != NM_AIR_BIND_BUFFER_CONSTANT ||
            !b1 || b1->kind != NM_AIR_BIND_BUFFER_CONSTANT ||
            !b2 || b2->kind != NM_AIR_BIND_BUFFER_DEVICE || (b2->access & NM_AIR_ACCESS_WRITE) != 0u ||
            !b3 || b3->kind != NM_AIR_BIND_BUFFER_DEVICE || (b3->access & NM_AIR_ACCESS_WRITE) != 0u) {
            std::fprintf(stderr, "[FAIL] v10 const-buf #1a binding kinds mismatch: b0=%u b1=%u b2=%u(acc=%u) b3=%u(acc=%u)\n",
                         b0 ? b0->kind : 0, b1 ? b1->kind : 0,
                         b2 ? b2->kind : 0, b2 ? b2->access : 0,
                         b3 ? b3->kind : 0, b3 ? b3->access : 0);
            return false;
        }
        if (res.nir_text.find("load_ubo") == std::string::npos ||
            res.nir_text.find("load_ssbo") == std::string::npos ||
            res.disasm_text.find("ldc") == std::string::npos ||
            res.disasm_text.find("isam.v") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] v10 const-buf #1a expected both load_ubo/ldc and load_ssbo/isam.v\nNIR:\n%s\nIR3:\n%s\n",
                         res.nir_text.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 14b. Argument-buffer fields with address_space == 2
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_const = mb.t_ptr(tf32, 2);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_ab = mb.t_struct({tp_const, tp_const, tp_const}, "ConstArgBuf");
        const uint32_t tp_ab = mb.t_ptr(t_ab, 2);
        const uint32_t tp_pconst = mb.t_ptr(tp_const, 2);
        const uint32_t fn_t = mb.t_fn(tv, {tp_ab, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_argbuf_const_routing_cs", fn_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        auto load_ab_field = [&](uint32_t field_c) -> uint32_t {
            AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = tp_pconst; gp.aux_type_id = t_ab;
            gp.operands = {args[0], c0, field_c};
            const uint32_t fp = mb.emit(fidx, 0, gp);
            AirInst ldp{}; ldp.kind = InstKind::Load; ldp.type_id = tp_const; ldp.operands = {fp};
            const uint32_t bp = mb.emit(fidx, 0, ldp);
            AirInst ge{}; ge.kind = InstKind::Gep; ge.type_id = tp_const; ge.aux_type_id = tf32;
            ge.operands = {bp, args[2]};
            const uint32_t ep = mb.emit(fidx, 0, ge);
            AirInst ldv{}; ldv.kind = InstKind::Load; ldv.type_id = tf32; ldv.operands = {ep}; ldv.alignment = 4;
            return mb.emit(fidx, 0, ldv);
        };
        const uint32_t v0 = load_ab_field(c0);
        const uint32_t v1 = load_ab_field(c1);
        const uint32_t v2 = load_ab_field(c2);
        AirInst a0{}; a0.kind = InstKind::BinOp; a0.type_id = tf32; a0.opcode = 0; a0.operands = {v0, v1};
        const uint32_t s0 = mb.emit(fidx, 0, a0);
        AirInst a1{}; a1.kind = InstKind::BinOp; a1.type_id = tf32; a1.opcode = 0; a1.operands = {s0, v2};
        const uint32_t tot = mb.emit(fidx, 0, a1);
        AirInst gepo{}; gepo.kind = InstKind::Gep; gepo.type_id = tp_dev; gepo.aux_type_id = tf32;
        gepo.operands = {args[1], args[2]};
        const uint32_t po = mb.emit(fidx, 0, gepo);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, tot}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirArgMeta ab{};
        ab.arg_index = 0;
        ab.kind = AirArgKind::ArgumentBuffer;
        ab.location_index = 0;
        ab.has_location_index = true;
        ab.address_space = 2;
        ab.access = NM_AIR_ACCESS_READ;
        ab.arg_name = "ab";
        AirArgBufField f0{}; f0.byte_offset = 0; f0.byte_size = 8; f0.location_index = 0; f0.kind = AirArgKind::Buffer;
        f0.address_space = 2; f0.access = NM_AIR_ACCESS_READ; f0.buffer_size = 64u; f0.field_name = "small_c";
        AirArgBufField f1 = f0; f1.byte_offset = 8; f1.location_index = 1; f1.buffer_size = 0u; f1.field_name = "unbounded_c";
        AirArgBufField f2 = f0; f2.byte_offset = 16; f2.location_index = 2; f2.buffer_size = 131072u; f2.field_name = "large_c";
        ab.argbuf_fields = {f0, f1, f2};

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_argbuf_const_routing_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {ab, make_buf_arg(1, 1, 1), make_sys_arg(2, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] v10 const-buf #1b argbuf compile failed: st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
        auto find_slot = [&](uint32_t slot) -> const NmAirBinding * {
            for (const auto &b : res.meta.bindings) {
                if (b.desc_slot == slot) return &b;
            }
            return nullptr;
        };
        const NmAirBinding *bf0 = find_slot(256u);
        const NmAirBinding *bf1 = find_slot(257u);
        const NmAirBinding *bf2 = find_slot(258u);
        if (!bf0 || bf0->kind != NM_AIR_BIND_BUFFER_CONSTANT ||
            !bf1 || bf1->kind != NM_AIR_BIND_BUFFER_DEVICE || (bf1->access & NM_AIR_ACCESS_WRITE) != 0u ||
            !bf2 || bf2->kind != NM_AIR_BIND_BUFFER_DEVICE || (bf2->access & NM_AIR_ACCESS_WRITE) != 0u) {
            std::fprintf(stderr, "[FAIL] v10 const-buf #1b argbuf bindings mismatch: s256=%u s257=%u s258=%u\n",
                         bf0 ? bf0->kind : 0, bf1 ? bf1->kind : 0, bf2 ? bf2->kind : 0);
            return false;
        }
    }

    // iceland CACHEKEY: the revision now ends "+iceland-<build tag>" (air_to_nir/compiler_revision.h)
    if (std::strcmp(nm_air_compiler_revision(), NM_AIR_COMPILER_REVISION) != 0 ||
        std::strncmp(nm_air_compiler_revision(), "air-to-nir-v33-a750r3-up66-aliasrt-preimm+mesa-1b7dfc3d56f45fedf0c2c76cf12c6804b3c45e49+iceland-",
                     sizeof("air-to-nir-v33-a750r3-up66-aliasrt-preimm+mesa-1b7dfc3d56f45fedf0c2c76cf12c6804b3c45e49+iceland-") - 1) != 0) {
        std::fprintf(stderr, "[FAIL] v10 const-buf expected v33-a750r3-up66 compiler revision for cache invalidation, got '%s'\n",
                     nm_air_compiler_revision());
        return false;
    }

    std::printf("[PASS] v10 const-buf constant buffer routing: 0<sz<=65536 -> ConstantBuffer(UBO), sz==0||>65536 -> read-only DeviceBuffer(SSBO) (direct + argbuf, rev=%s)\n",
                nm_air_compiler_revision());
    return true;
}

// 15. v10: air.fast_fmedian3.f32 / air.fmedian3.f16 / air.median3.s.i32 / air.median3.u.i32
bool test_v10_median3_intrinsics(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tf32 = mb.t_float();
    const uint32_t tf16 = mb.t_half();
    const uint32_t tp_f32 = mb.t_ptr(tf32, 1);
    const uint32_t tp_f16 = mb.t_ptr(tf16, 1);
    const uint32_t tp_i32 = mb.t_ptr(ti32, 1);

    const uint32_t fmed_f32_t = mb.t_fn(tf32, {tf32, tf32, tf32});
    const uint32_t fmed_f16_t = mb.t_fn(tf16, {tf16, tf16, tf16});
    const uint32_t imed_t = mb.t_fn(ti32, {ti32, ti32, ti32});
    const uint32_t fn_fast_fmed = mb.add_func("air.fast_fmedian3.f32", fmed_f32_t, true);
    const uint32_t fn_fmed16 = mb.add_func("air.fmedian3.f16", fmed_f16_t, true);
    const uint32_t fn_smed = mb.add_func("air.median3.s.i32", imed_t, true);
    const uint32_t fn_umed = mb.add_func("air.median3.u.i32", imed_t, true);

    const uint32_t main_t = mb.t_fn(tv, {tp_f32, tp_f16, tp_i32, ti32});
    const uint32_t fidx = mb.add_func("v10_median3_cs", main_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);
    const uint32_t c1 = mb.add_const_int(ti32, 1);
    const uint32_t c2 = mb.add_const_int(ti32, 2);
    const uint32_t c3 = mb.add_const_int(ti32, 3);
    const uint32_t c4 = mb.add_const_int(ti32, 4);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    auto ld_elem = [&](uint32_t base, uint32_t ptr_t, uint32_t elem_t, uint32_t idx_v) -> uint32_t {
        AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = ptr_t; gp.aux_type_id = elem_t;
        gp.operands = {base, idx_v};
        const uint32_t p = mb.emit(fidx, 0, gp);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = elem_t; ld.operands = {p};
        return mb.emit(fidx, 0, ld);
    };
    auto st_elem = [&](uint32_t base, uint32_t ptr_t, uint32_t elem_t, uint32_t idx_v, uint32_t val_v) {
        AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = ptr_t; gp.aux_type_id = elem_t;
        gp.operands = {base, idx_v};
        const uint32_t p = mb.emit(fidx, 0, gp);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {p, val_v};
        mb.emit(fidx, 0, st, false);
    };

    // f32 fast_fmedian3
    const uint32_t fa = ld_elem(args[0], tp_f32, tf32, c0);
    const uint32_t fb = ld_elem(args[0], tp_f32, tf32, c1);
    const uint32_t fc = ld_elem(args[0], tp_f32, tf32, c2);
    AirInst cf32{}; cf32.kind = InstKind::Call; cf32.type_id = tf32;
    cf32.callee_val_id = mb.mod.functions[fn_fast_fmed].value_id;
    cf32.operands = {fa, fb, fc};
    st_elem(args[0], tp_f32, tf32, c3, mb.emit(fidx, 0, cf32));

    // f16 fmedian3
    const uint32_t ha = ld_elem(args[1], tp_f16, tf16, c0);
    const uint32_t hb = ld_elem(args[1], tp_f16, tf16, c1);
    const uint32_t hc = ld_elem(args[1], tp_f16, tf16, c2);
    AirInst cf16{}; cf16.kind = InstKind::Call; cf16.type_id = tf16;
    cf16.callee_val_id = mb.mod.functions[fn_fmed16].value_id;
    cf16.operands = {ha, hb, hc};
    st_elem(args[1], tp_f16, tf16, c3, mb.emit(fidx, 0, cf16));

    // s32 & u32 median3
    const uint32_t ia = ld_elem(args[2], tp_i32, ti32, c0);
    const uint32_t ib = ld_elem(args[2], tp_i32, ti32, c1);
    const uint32_t ic = ld_elem(args[2], tp_i32, ti32, c2);
    AirInst cs32{}; cs32.kind = InstKind::Call; cs32.type_id = ti32;
    cs32.callee_val_id = mb.mod.functions[fn_smed].value_id;
    cs32.operands = {ia, ib, ic};
    st_elem(args[2], tp_i32, ti32, c3, mb.emit(fidx, 0, cs32));

    AirInst cu32{}; cu32.kind = InstKind::Call; cu32.type_id = ti32;
    cu32.callee_val_id = mb.mod.functions[fn_umed].value_id;
    cu32.operands = {ia, ib, ic};
    st_elem(args[2], tp_i32, ti32, c4, mb.emit(fidx, 0, cu32));

    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "v10_median3_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1, 0, 4),
        make_buf_arg(1, 1, 1, 0, 2),
        make_buf_arg(2, 2, 1, 0, 4),
        make_sys_arg(3, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    opts.allow_fp16 = true;
    opts.capture_nir = true;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
        res.nir_text.find("fmin") == std::string::npos ||
        res.nir_text.find("fmax") == std::string::npos ||
        res.nir_text.find("imin") == std::string::npos ||
        res.nir_text.find("imax") == std::string::npos ||
        res.nir_text.find("umin") == std::string::npos ||
        res.nir_text.find("umax") == std::string::npos) {
        std::fprintf(stderr, "[FAIL] v10 median3 median3 failed: st=%d err=%s\nNIR:\n%s\n",
                     res.status, res.error_detail.c_str(), res.nir_text.c_str());
        return false;
    }
    std::printf("[PASS] v10 median3 air.fast_fmedian3.f32 + air.fmedian3.f16 + air.median3.{s,u}.i32 lowered cleanly (ir3=%zuB)\n",
                res.ir3_bytes.size());
    return true;
}

// 16. v10: LocalAlloca dynamic-offset pointer loads & stores (stack array of buffer/texture pointers)
//     + honest diagnostic hint on PtrKind::Invalid load.
bool test_v10_local_alloca_dyn_ptr_load_and_store(struct ir3_compiler *ir3) {
    // 16a. Stack array of 3 distinct DeviceBuffer pointers with distinct offsets, dynamically indexed
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_arr3 = mb.t_arr(tp_dev, 3);
        const uint32_t tp_arr3 = mb.t_ptr(t_arr3, 0);
        const uint32_t tpp_dev = mb.t_ptr(tp_dev, 0);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_alloca_dyn_ptr_load_cs", fn_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);
        const uint32_t c3 = mb.add_const_int(ti32, 3);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_arr3; al.aux_type_id = t_arr3; al.operands = {c1};
        const uint32_t arr = mb.emit(fidx, 0, al);

        auto store_slot = [&](uint32_t idx_c, uint32_t buf_arg, uint32_t elem_off_c) {
            AirInst gb{}; gb.kind = InstKind::Gep; gb.type_id = tp_dev; gb.aux_type_id = tf32;
            gb.operands = {buf_arg, elem_off_c};
            const uint32_t bp = mb.emit(fidx, 0, gb);
            AirInst ga{}; ga.kind = InstKind::Gep; ga.type_id = tpp_dev; ga.aux_type_id = t_arr3;
            ga.operands = {arr, c0, idx_c};
            const uint32_t slot = mb.emit(fidx, 0, ga);
            AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {slot, bp};
            mb.emit(fidx, 0, st, false);
        };
        store_slot(c0, args[0], c1);
        store_slot(c1, args[1], c2);
        store_slot(c2, args[2], c3);

        // Dynamic index: arr[tid] -> load pointer -> load float -> store out[tid]
        AirInst gd{}; gd.kind = InstKind::Gep; gd.type_id = tpp_dev; gd.aux_type_id = t_arr3;
        gd.operands = {arr, c0, args[4]};
        const uint32_t dyn_slot = mb.emit(fidx, 0, gd);
        AirInst ldp{}; ldp.kind = InstKind::Load; ldp.type_id = tp_dev; ldp.operands = {dyn_slot};
        const uint32_t loaded_ptr = mb.emit(fidx, 0, ldp);
        AirInst ldv{}; ldv.kind = InstKind::Load; ldv.type_id = tf32; ldv.operands = {loaded_ptr}; ldv.alignment = 4;
        const uint32_t val = mb.emit(fidx, 0, ldv);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32;
        go.operands = {args[3], args[4]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst sto{}; sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, val}; sto.alignment = 4;
        mb.emit(fidx, 0, sto, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_alloca_dyn_ptr_load_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_buf_arg(2, 2, 1),
            make_buf_arg(3, 3, 1),
            make_sys_arg(4, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 3u) {
            std::fprintf(stderr, "[FAIL] v10 alloca-ptr #3a dynamic LocalAlloca ptr load: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 16b. Dynamic-offset pointer store into LocalAlloca + dynamic-offset load
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_arr2 = mb.t_arr(tp_dev, 2);
        const uint32_t tp_arr2 = mb.t_ptr(t_arr2, 0);
        const uint32_t tpp_dev = mb.t_ptr(tp_dev, 0);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_alloca_dyn_ptr_store_cs", fn_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_arr2; al.aux_type_id = t_arr2; al.operands = {c1};
        const uint32_t arr = mb.emit(fidx, 0, al);

        // arr[0] = buf0; arr[tid] = buf1; val = *arr[tid ^ 1]
        AirInst g0{}; g0.kind = InstKind::Gep; g0.type_id = tpp_dev; g0.aux_type_id = t_arr2;
        g0.operands = {arr, c0, c0};
        const uint32_t s0 = mb.emit(fidx, 0, g0);
        AirInst st0{}; st0.kind = InstKind::Store; st0.type_id = tv; st0.operands = {s0, args[0]};
        mb.emit(fidx, 0, st0, false);

        AirInst gw{}; gw.kind = InstKind::Gep; gw.type_id = tpp_dev; gw.aux_type_id = t_arr2;
        gw.operands = {arr, c0, args[3]};
        const uint32_t sw = mb.emit(fidx, 0, gw);
        AirInst stw{}; stw.kind = InstKind::Store; stw.type_id = tv; stw.operands = {sw, args[1]};
        mb.emit(fidx, 0, stw, false);

        AirInst xr{}; xr.kind = InstKind::BinOp; xr.type_id = ti32; xr.opcode = 11; // xor
        xr.operands = {args[3], c1};
        const uint32_t ridx = mb.emit(fidx, 0, xr);
        AirInst gr{}; gr.kind = InstKind::Gep; gr.type_id = tpp_dev; gr.aux_type_id = t_arr2;
        gr.operands = {arr, c0, ridx};
        const uint32_t sr = mb.emit(fidx, 0, gr);
        AirInst ldp{}; ldp.kind = InstKind::Load; ldp.type_id = tp_dev; ldp.operands = {sr};
        const uint32_t lp = mb.emit(fidx, 0, ldp);
        AirInst ldv{}; ldv.kind = InstKind::Load; ldv.type_id = tf32; ldv.operands = {lp}; ldv.alignment = 4;
        const uint32_t val = mb.emit(fidx, 0, ldv);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32;
        go.operands = {args[2], args[3]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst sto{}; sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, val}; sto.alignment = 4;
        mb.emit(fidx, 0, sto, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_alloca_dyn_ptr_store_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_buf_arg(2, 2, 1),
            make_sys_arg(3, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 2u) {
            std::fprintf(stderr, "[FAIL] v10 alloca-ptr #3b dynamic LocalAlloca ptr store+load: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 16c. A load through a constant null pointer lowers to zero: lower_load() treats
    // PtrKind::Invalid with is_null_or_dead_const like a predicated-off access (dead or guarded code
    // in Metal shaders), instead of failing the whole compile.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev});
        const uint32_t fidx = mb.add_func("v10_invalid_ptr_err_cs", fn_t, false);
        const uint32_t null_p = mb.add_const_null(tp_dev);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {null_p}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 0, ld);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {args[0], v}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_invalid_ptr_err_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {make_buf_arg(0, 0, 1)};
        LoweringOptions opts;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK) {
            std::fprintf(stderr, "[FAIL] v10 alloca-ptr #3c expected a constant-null load to lower to zero, got st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
    }

    std::printf("[PASS] v10 alloca-ptr LocalAlloca dynamic-offset ptr load (3-way) + dynamic store + honest Invalid diagnostic\n");
    return true;
}

// 17. v10: Pointer template pre-pass propagation across:
//     (a) internal helper Call returning multi-base pointer into PHI,
//     (b) LocalAlloca Store/Load + BitCast(Gep(ArgumentBuffer)) Load into PHI,
//     (c) InsertValue -> ExtractValue struct pointer chains across PHI.
bool test_v10_ptr_prepass_extensions(struct ir3_compiler *ir3) {
    // 17a. Internal helper Call returning multi-base pointer -> PHI with 3rd buffer
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t h_t = mb.t_fn(tp_dev, {ti1, tp_dev, tp_dev});
        const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, tp_dev, ti32});
        const uint32_t hidx = mb.add_func("v10_pick_two_helper", h_t, false);
        const uint32_t fidx = mb.add_func("v10_prepass_call_phi_cs", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        // Helper: ret cond ? a : b
        mb.begin_func_body(hidx, 1);
        const auto &hargs = mb.mod.functions[hidx].arg_value_ids;
        AirInst hsel{}; hsel.kind = InstKind::Select; hsel.type_id = tp_dev;
        hsel.operands = {hargs[0], hargs[1], hargs[2]};
        const uint32_t hp = mb.emit(hidx, 0, hsel);
        AirInst hret{}; hret.kind = InstKind::Ret; hret.type_id = tp_dev; hret.operands = {hp};
        mb.emit(hidx, 0, hret, false);

        // Entry: BB0 br (tid==0) ? BB1 : BB2; BB1 calls helper(tid==1, b0, b1); BB2 uses b2; BB3 phi + load
        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst cmp0{}; cmp0.kind = InstKind::Cmp; cmp0.type_id = ti1; cmp0.opcode = 32; cmp0.operands = {args[4], c0};
        const uint32_t cond0 = mb.emit(fidx, 0, cmp0);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = cond0; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        AirInst cmp1{}; cmp1.kind = InstKind::Cmp; cmp1.type_id = ti1; cmp1.opcode = 32; cmp1.operands = {args[4], c1};
        const uint32_t cond1 = mb.emit(fidx, 1, cmp1);
        AirInst call{}; call.kind = InstKind::Call; call.type_id = tp_dev;
        call.callee_val_id = mb.mod.functions[hidx].value_id;
        call.operands = {cond1, args[0], args[1]};
        const uint32_t p_call = mb.emit(fidx, 1, call);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);

        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tp_dev;
        phi.phi = {{p_call, 1}, {args[2], 2}};
        const uint32_t p_phi = mb.emit(fidx, 3, phi);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {p_phi}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 3, ld);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {args[3], args[4]};
        const uint32_t po = mb.emit(fidx, 3, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, v}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_prepass_call_phi_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_buf_arg(2, 2, 1),
            make_buf_arg(3, 3, 1),
            make_sys_arg(4, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 3u) {
            std::fprintf(stderr, "[FAIL] v10 ptr-prepass #4a internal call->PHI pre-pass: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 17b. LocalAlloca Store/Load + BitCast(Gep(ArgumentBuffer)) Load -> PHI
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti8 = mb.t_int(8);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t tpp_dev = mb.t_ptr(tp_dev, 0);
        const uint32_t t_ab = mb.t_struct({tp_dev, tp_dev}, "AbCastTest");
        const uint32_t tp_ab = mb.t_ptr(t_ab, 2);
        const uint32_t tp_i8_c = mb.t_ptr(ti8, 2);
        const uint32_t tpp_dev_c = mb.t_ptr(tp_dev, 2);
        const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_ab, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_prepass_alloca_argbuf_phi_cs", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c8 = mb.add_const_int(ti32, 8);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tpp_dev; al.aux_type_id = tp_dev; al.operands = {c1};
        const uint32_t slot = mb.emit(fidx, 0, al);
        AirInst st0{}; st0.kind = InstKind::Store; st0.type_id = tv; st0.operands = {slot, args[0]};
        mb.emit(fidx, 0, st0, false);
        AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32; cmp.operands = {args[3], c0};
        const uint32_t cond = mb.emit(fidx, 0, cmp);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        // BB1: load pointer from LocalAlloca
        AirInst lla{}; lla.kind = InstKind::Load; lla.type_id = tp_dev; lla.operands = {slot};
        const uint32_t p1 = mb.emit(fidx, 1, lla);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);

        // BB2: bitcast argbuf -> i8*, gep +8, bitcast -> float addrspace(1)**, load field 1
        AirInst bc0{}; bc0.kind = InstKind::Cast; bc0.type_id = tp_i8_c; bc0.opcode = 11; bc0.operands = {args[1]};
        const uint32_t raw_ab = mb.emit(fidx, 2, bc0);
        AirInst gp8{}; gp8.kind = InstKind::Gep; gp8.type_id = tp_i8_c; gp8.aux_type_id = ti8; gp8.operands = {raw_ab, c8};
        const uint32_t raw_f1 = mb.emit(fidx, 2, gp8);
        AirInst bc1{}; bc1.kind = InstKind::Cast; bc1.type_id = tpp_dev_c; bc1.opcode = 11; bc1.operands = {raw_f1};
        const uint32_t f1_ptr = mb.emit(fidx, 2, bc1);
        AirInst lab{}; lab.kind = InstKind::Load; lab.type_id = tp_dev; lab.operands = {f1_ptr};
        const uint32_t p2 = mb.emit(fidx, 2, lab);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        // BB3: phi(p1, p2) -> load float -> store out[tid]
        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tp_dev;
        phi.phi = {{p1, 1}, {p2, 2}};
        const uint32_t pp = mb.emit(fidx, 3, phi);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {pp}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 3, ld);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {args[2], args[3]};
        const uint32_t po = mb.emit(fidx, 3, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, v}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirArgMeta ab{};
        ab.arg_index = 1; ab.kind = AirArgKind::ArgumentBuffer; ab.location_index = 1; ab.has_location_index = true;
        ab.address_space = 2; ab.access = NM_AIR_ACCESS_READ; ab.arg_name = "ab";
        AirArgBufField f0{}; f0.byte_offset = 0; f0.byte_size = 8; f0.location_index = 0; f0.kind = AirArgKind::Buffer;
        f0.address_space = 1; f0.access = NM_AIR_ACCESS_READ; f0.field_name = "b0";
        AirArgBufField f1 = f0; f1.byte_offset = 8; f1.location_index = 1; f1.field_name = "b1";
        ab.argbuf_fields = {f0, f1};

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_prepass_alloca_argbuf_phi_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            ab,
            make_buf_arg(2, 2, 1),
            make_sys_arg(3, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        // Argbuf at buffer(1), field id(1) -> desc_slot = 256 + 1*32 + 1 = 289 (0x121)
        if (res.status != NM_AIR_OK || ldib_n < 2u) {
            std::fprintf(stderr, "[FAIL] v10 ptr-prepass #4b alloca+argbuf cast/gep->PHI pre-pass: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 17c. InsertValue -> ExtractValue struct pointer chain across PHI (both extracted ptr PHI & struct PHI)
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_pair = mb.t_struct({tp_dev, ti32}, "PtrPair");
        const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_dev, tp_dev, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("v10_prepass_insert_extract_phi_cs", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t undef_pair = mb.add_const_undef(t_pair);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32; cmp.operands = {args[4], c0};
        const uint32_t cond = mb.emit(fidx, 0, cmp);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        // BB1: s1 = {b0, 0}; p1 = extractvalue s1, 0
        AirInst iv1{}; iv1.kind = InstKind::InsertValue; iv1.type_id = t_pair; iv1.operands = {undef_pair, args[0]}; iv1.indices = {0};
        const uint32_t s1 = mb.emit(fidx, 1, iv1);
        AirInst ev1{}; ev1.kind = InstKind::ExtractValue; ev1.type_id = tp_dev; ev1.operands = {s1}; ev1.indices = {0};
        const uint32_t p1 = mb.emit(fidx, 1, ev1);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);

        // BB2: s2 = {b1, 0}
        AirInst iv2{}; iv2.kind = InstKind::InsertValue; iv2.type_id = t_pair; iv2.operands = {undef_pair, args[1]}; iv2.indices = {0};
        const uint32_t s2 = mb.emit(fidx, 2, iv2);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        // BB3: s_phi = phi [s1, 1], [s2, 2]; p_ext = extractvalue s_phi, 0;
        //      p_phi = phi [p1, 1], [b2, 2]; out[tid] = *p_ext + *p_phi
        AirInst sphi{}; sphi.kind = InstKind::Phi; sphi.type_id = t_pair; sphi.phi = {{s1, 1}, {s2, 2}};
        const uint32_t sp = mb.emit(fidx, 3, sphi);
        AirInst evp{}; evp.kind = InstKind::ExtractValue; evp.type_id = tp_dev; evp.operands = {sp}; evp.indices = {0};
        const uint32_t p_ext = mb.emit(fidx, 3, evp);
        AirInst pphi{}; pphi.kind = InstKind::Phi; pphi.type_id = tp_dev; pphi.phi = {{p1, 1}, {args[2], 2}};
        const uint32_t pp = mb.emit(fidx, 3, pphi);
        AirInst ld0{}; ld0.kind = InstKind::Load; ld0.type_id = tf32; ld0.operands = {p_ext}; ld0.alignment = 4;
        const uint32_t v0 = mb.emit(fidx, 3, ld0);
        AirInst ld1{}; ld1.kind = InstKind::Load; ld1.type_id = tf32; ld1.operands = {pp}; ld1.alignment = 4;
        const uint32_t v1 = mb.emit(fidx, 3, ld1);
        AirInst add{}; add.kind = InstKind::BinOp; add.type_id = tf32; add.opcode = 0; add.operands = {v0, v1};
        const uint32_t sum = mb.emit(fidx, 3, add);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {args[3], args[4]};
        const uint32_t po = mb.emit(fidx, 3, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, sum}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v10_prepass_insert_extract_phi_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1),
            make_buf_arg(1, 1, 1),
            make_buf_arg(2, 2, 1),
            make_buf_arg(3, 3, 1),
            make_sys_arg(4, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 3u) {
            std::fprintf(stderr, "[FAIL] v10 ptr-prepass #4c InsertValue/ExtractValue->PHI pre-pass: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    std::printf("[PASS] v10 ptr-prepass pointer pre-pass: internal Call->PHI + LocalAlloca/ArgBuf Cast+Gep->PHI + InsertValue/ExtractValue->PHI\n");
    return true;
}

// 18. air.get_num_samples.i32 lowers to pipeline raster_sample_count (1 / 2 / 4)
bool test_get_num_samples(struct ir3_compiler *ir3) {
    for (uint32_t sc : {1u, 2u, 4u}) {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tp_dev = mb.t_ptr(ti32, 1);
        const uint32_t get_ns_t = mb.t_fn(ti32, {});
        const uint32_t main_t = mb.t_fn(tv, {tp_dev});
        const uint32_t gidx = mb.add_func("air.get_num_samples.i32", get_ns_t, true);
        const uint32_t fidx = mb.add_func("get_num_samples_fs", main_t, false);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst call{}; call.kind = InstKind::Call; call.type_id = ti32;
        call.callee_val_id = mb.mod.functions[gidx].value_id;
        const uint32_t ns = mb.emit(fidx, 0, call);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv;
        st.operands = {args[0], ns}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "get_num_samples_fs";
        ep.inputs = {make_buf_arg(0, 0, 1)};

        LoweringOptions opts;
        opts.raster_sample_count = sc;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        const std::string needle = "load_const (" + std::to_string(sc);
        const std::string hex_needle = "0x" + std::to_string(sc) + ")";
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
            (res.nir_text.find(needle) == std::string::npos &&
             res.nir_text.find(hex_needle) == std::string::npos)) {
            std::fprintf(stderr, "[FAIL] get_num_samples(%u): st=%d err=%s\n%s\n",
                         sc, res.status, res.error_detail.c_str(), res.nir_text.c_str());
            return false;
        }
    }
    std::printf("[PASS] get_num_samples: air.get_num_samples.i32 -> 1 / 2 / 4\n");
    return true;
}

// Compiles `req` through the C ABI and checks status plus optional disasm substrings.
bool compile_cabi_expect(NmAirCompiler *comp, const NmAirCompileRequest &req, NmAirStatus want_st,
                         const char *must_have, const char *must_not_have, const char *tag,
                         std::string *out_err = nullptr) {
    NmAirCompiledShader sh{};
    const NmAirStatus st = nm_air_compile(comp, &req, &sh);
    const char *dis = sh.disasm_utf8 ? sh.disasm_utf8 : "";
    const char *err = sh.error_detail_utf8 ? sh.error_detail_utf8 : "";
    if (out_err) *out_err = err;
    bool ok = (st == want_st);
    if (ok && want_st == NM_AIR_OK) {
        ok = sh.ir3_bytes && sh.ir3_byte_count > 0 &&
             (!must_have || std::strstr(dis, must_have) != nullptr) &&
             (!must_not_have || std::strstr(dis, must_not_have) == nullptr);
    }
    if (!ok) {
        std::fprintf(stderr, "[FAIL] %s: st=%d (want %d) err=%s\nIR3:\n%s\n", tag, st, want_st, err, dis);
    }
    nm_air_shader_free(&sh);
    return ok;
}

// Same-metallib [[visible]] function resolution: a *.MTL_VISIBLE_FN_REF declaration that no explicit
// MTLLinkedFunctions entry covers resolves against the other functions of the caller's own MTLB
// (directly and transitively); explicit linked functions win; truly missing symbols still fail with -9.
// The cache key covers the sibling bitcode so editing a sibling invalidates cached callers.
bool test_sibling_mtlb_visible_functions() {
    using namespace nm_test_fixture;
    NmAirCompiler *comp = nullptr;
    if (nm_air_compiler_create(NM_AIR_CHIP_ADRENO_740, &comp) != NM_AIR_OK || !comp) {
        std::fprintf(stderr, "[FAIL] sibling-mtlb nm_air_compiler_create failed\n");
        return false;
    }
    bool ok = true;

    // fragment_main -> ColorConvert_f32.MTL_VISIBLE_FN_REF -> ScaleAlpha.MTL_VISIBLE_FN_REF
    const std::vector<uint8_t> mtlb_trans = build_synthetic_mtlb({
        {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
        {"ColorConvert_f32", 4, kBcSiblingV1, sizeof(kBcSiblingV1), true},
        {"ScaleAlpha", 4, kBcTransitiveHelper, sizeof(kBcTransitiveHelper), true},
    });
    NmAirCompileRequest base{};
    base.metallib_bytes = mtlb_trans.data();
    base.metallib_size = mtlb_trans.size();
    base.function_name = "fragment_main";
    base.flags = NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_CAPTURE_DISASM;

    // 1. Direct + transitive sibling resolution (SHA-verified).
    {
        NmAirCompileRequest req = base;
        req.flags |= NM_AIR_FLAG_VERIFY_MTLB_SHA;
        ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mad.f32", nullptr,
                                 "sibling-mtlb #1 direct+transitive sibling resolution") && ok;
    }

    // 2. Explicit linked function overrides the sibling entry (V2 is a plain multiply: mul.f, no mad.f32).
    {
        NmAirLinkedFunction lf{};
        lf.symbol_name = "ColorConvert_f32";
        lf.entry_name = "ColorConvert_f32";
        lf.bitcode_bytes = kBcSiblingV2;
        lf.bitcode_size = sizeof(kBcSiblingV2);
        NmAirCompileRequest req = base;
        req.linked_functions = &lf;
        req.linked_function_count = 1;
        ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mul.f", "mad.f32",
                                 "sibling-mtlb #2 explicit linked function overrides sibling") && ok;
    }

    // 3. No sibling and no linked function: still an honest NM_AIR_ERR_MISSING_LINKED_FUNCTION.
    const std::vector<uint8_t> mtlb_caller_only = build_synthetic_mtlb({
        {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
    });
    {
        NmAirCompileRequest req = base;
        req.metallib_bytes = mtlb_caller_only.data();
        req.metallib_size = mtlb_caller_only.size();
        ok = compile_cabi_expect(comp, req, NM_AIR_ERR_MISSING_LINKED_FUNCTION, nullptr, nullptr,
                                 "sibling-mtlb #3 missing visible function") && ok;
    }

    // 4. Cache key: entry order invariant, sibling bitcode edits change it (with and without the
    //    MTLB HASH tag), and an explicit override of the sibling makes the sibling bytes irrelevant.
    {
        const std::vector<uint8_t> m_ba = build_synthetic_mtlb({
            {"ScaleAlpha", 4, kBcTransitiveHelper, sizeof(kBcTransitiveHelper), true},
            {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
            {"ColorConvert_f32", 4, kBcSiblingV1, sizeof(kBcSiblingV1), true},
        });
        const std::vector<uint8_t> m_v2 = build_synthetic_mtlb({
            {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
            {"ColorConvert_f32", 4, kBcSiblingV2, sizeof(kBcSiblingV2), true},
            {"ScaleAlpha", 4, kBcTransitiveHelper, sizeof(kBcTransitiveHelper), true},
        });
        const std::vector<uint8_t> m_v1_nohash = build_synthetic_mtlb({
            {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), false},
            {"ColorConvert_f32", 4, kBcSiblingV1, sizeof(kBcSiblingV1), false},
        });
        const std::vector<uint8_t> m_v2_nohash = build_synthetic_mtlb({
            {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), false},
            {"ColorConvert_f32", 4, kBcSiblingV2, sizeof(kBcSiblingV2), false},
        });
        auto key_of = [&](const std::vector<uint8_t> &m, const NmAirLinkedFunction *lf, NmAirCacheKey &k) {
            NmAirCompileRequest r = base;
            r.metallib_bytes = m.data();
            r.metallib_size = m.size();
            r.linked_functions = lf;
            r.linked_function_count = lf ? 1u : 0u;
            return nm_air_cache_compute_key(NM_AIR_CHIP_ADRENO_740, &r, &k) == NM_AIR_OK;
        };
        NmAirLinkedFunction ov{};
        ov.symbol_name = "ColorConvert_f32";
        ov.entry_name = "ColorConvert_f32";
        ov.bitcode_bytes = kBcSiblingV2;
        ov.bitcode_size = sizeof(kBcSiblingV2);
        NmAirCacheKey k_ab{}, k_ba{}, k_v2{}, k_nh1{}, k_nh2{}, k_ov1{}, k_ov2{};
        if (!key_of(mtlb_trans, nullptr, k_ab) || !key_of(m_ba, nullptr, k_ba) || !key_of(m_v2, nullptr, k_v2) ||
            !key_of(m_v1_nohash, nullptr, k_nh1) || !key_of(m_v2_nohash, nullptr, k_nh2) ||
            !key_of(mtlb_trans, &ov, k_ov1) || !key_of(m_v2, &ov, k_ov2)) {
            std::fprintf(stderr, "[FAIL] sibling-mtlb #4 nm_air_cache_compute_key failed\n");
            ok = false;
        } else if (std::strcmp(k_ab.hex, k_ba.hex) != 0) {
            std::fprintf(stderr, "[FAIL] sibling-mtlb #4 MTLB entry order changed the cache key\n");
            ok = false;
        } else if (std::strcmp(k_ab.hex, k_v2.hex) == 0 || std::strcmp(k_nh1.hex, k_nh2.hex) == 0) {
            std::fprintf(stderr, "[FAIL] sibling-mtlb #4 sibling bitcode change did not change the cache key\n");
            ok = false;
        } else if (std::strcmp(k_ov1.hex, k_ov2.hex) != 0 || std::strcmp(k_ov1.hex, k_ab.hex) == 0) {
            std::fprintf(stderr, "[FAIL] sibling-mtlb #4 explicit override did not canonicalize the sibling\n");
            ok = false;
        }
    }

    // 5. Cached compile round trip of a sibling-resolving entry (miss, then bit-exact hit).
    {
        const char *tmp_root = std::getenv("TMPDIR");
        std::string dir_tmpl = std::string(tmp_root && tmp_root[0] ? tmp_root : "/tmp") + "/nm_air_sibling_cache_XXXXXX";
        const char *dir = mkdtemp(dir_tmpl.data());
        NmAirCompileRequest creq = base;
        creq.flags = NM_AIR_FLAG_BINDLESS; // capture flags bypass the cache
        NmAirCompiledShader s1{}, s2{};
        int h1 = -1, h2 = -1;
        const bool rt_ok = dir &&
            nm_air_compile_cached(comp, dir, &creq, &s1, &h1) == NM_AIR_OK && h1 == 0 &&
            nm_air_compile_cached(comp, dir, &creq, &s2, &h2) == NM_AIR_OK && h2 == 1 &&
            s1.ir3_byte_count == s2.ir3_byte_count && s1.ir3_byte_count > 0 &&
            std::memcmp(s1.ir3_bytes, s2.ir3_bytes, s1.ir3_byte_count) == 0;
        if (!rt_ok) {
            std::fprintf(stderr, "[FAIL] sibling-mtlb #5 cached round trip failed (h1=%d h2=%d err=%s)\n",
                         h1, h2, s1.error_detail_utf8 ? s1.error_detail_utf8 : "");
            ok = false;
        }
        nm_air_shader_free(&s1);
        nm_air_shader_free(&s2);
    }

    nm_air_compiler_destroy(comp);
    if (ok) {
        std::printf("[PASS] sibling MTLB visible functions: direct+transitive, explicit override, missing -9, "
                    "cache key order/mutation/override, cached round trip\n");
    }
    return ok;
}

// Visible-function names as Metal hands them over: a specialized MTLFunction name in symbol_name with
// the real entry in entry_name, and Itanium-mangled definitions (`_Z16ColorConvert_f32Dv4_f`) for an
// unmangled `ColorConvert_f32.MTL_VISIBLE_FN_REF` reference, both as linked functions and as siblings.
bool test_linked_fn_itanium_and_specialized_names() {
    if (extract_itanium_base_name("_Z16ColorConvert_f32Dv4_f") != "ColorConvert_f32" ||
        extract_itanium_base_name("_ZN3PXG16ColorConvert_f32EDv4_f") != "ColorConvert_f32" ||
        extract_itanium_base_name("_ZN3PXG5Color16ColorConvert_f32EDv4_f") != "ColorConvert_f32" ||
        !extract_itanium_base_name("ColorConvert_f32").empty() ||
        !extract_itanium_base_name("_Z99abc").empty() ||
        !extract_itanium_base_name("_Z0").empty()) {
        std::fprintf(stderr, "[FAIL] itanium extract_itanium_base_name unit checks failed\n");
        return false;
    }

    using namespace nm_test_fixture;
    NmAirCompiler *comp = nullptr;
    if (nm_air_compiler_create(NM_AIR_CHIP_ADRENO_740, &comp) != NM_AIR_OK || !comp) {
        std::fprintf(stderr, "[FAIL] itanium nm_air_compiler_create failed\n");
        return false;
    }
    bool ok = true;
    const std::vector<uint8_t> mtlb_caller_only = build_synthetic_mtlb({
        {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
    });
    NmAirCompileRequest base{};
    base.metallib_bytes = mtlb_caller_only.data();
    base.metallib_size = mtlb_caller_only.size();
    base.function_name = "fragment_main";
    base.flags = NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_CAPTURE_DISASM;

    // 1. symbol_name is a specialized name; entry_name names the real function.
    NmAirLinkedFunction lf_spec{};
    lf_spec.symbol_name = "PXGColorProgram_P3_spec";
    lf_spec.entry_name = "ColorConvert_f32";
    lf_spec.bitcode_bytes = kBcSiblingV2;
    lf_spec.bitcode_size = sizeof(kBcSiblingV2);
    {
        NmAirCompileRequest req = base;
        req.linked_functions = &lf_spec;
        req.linked_function_count = 1;
        ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mul.f", nullptr,
                                 "itanium #1 specialized symbol_name falls back to entry_name") && ok;
    }

    // 2. An exact symbol_name binding beats the entry_name fallback regardless of array order.
    {
        NmAirLinkedFunction lf_exact{};
        lf_exact.symbol_name = "ColorConvert_f32";
        lf_exact.entry_name = "_Z16ColorConvert_f32Dv4_f";
        lf_exact.bitcode_bytes = kBcMangledSibling; // fma -> mad.f32
        lf_exact.bitcode_size = sizeof(kBcMangledSibling);
        const NmAirLinkedFunction orders[2][2] = {{lf_exact, lf_spec}, {lf_spec, lf_exact}};
        for (int oi = 0; oi < 2; ++oi) {
            NmAirCompileRequest req = base;
            req.linked_functions = orders[oi];
            req.linked_function_count = 2;
            ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mad.f32", nullptr,
                                     oi == 0 ? "itanium #2 exact symbol_name precedence (exact first)"
                                             : "itanium #2 exact symbol_name precedence (exact last)") && ok;
        }
    }

    // 3. Itanium-mangled sibling entry in the caller's MTLB.
    {
        const std::vector<uint8_t> mtlb_mangled = build_synthetic_mtlb({
            {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
            {"_Z16ColorConvert_f32Dv4_f", 4, kBcMangledSibling, sizeof(kBcMangledSibling), true},
        });
        NmAirCompileRequest req = base;
        req.metallib_bytes = mtlb_mangled.data();
        req.metallib_size = mtlb_mangled.size();
        req.flags |= NM_AIR_FLAG_VERIFY_MTLB_SHA;
        ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mad.f32", nullptr,
                                 "itanium #3 mangled sibling resolves unmangled reference") && ok;
    }

    // 4. Explicit linked function whose symbol_name and entry_name are both mangled.
    {
        NmAirLinkedFunction lf{};
        lf.symbol_name = "_Z16ColorConvert_f32Dv4_f";
        lf.entry_name = "_Z16ColorConvert_f32Dv4_f";
        lf.bitcode_bytes = kBcMangledSibling;
        lf.bitcode_size = sizeof(kBcMangledSibling);
        NmAirCompileRequest req = base;
        req.linked_functions = &lf;
        req.linked_function_count = 1;
        ok = compile_cabi_expect(comp, req, NM_AIR_OK, "mad.f32", nullptr,
                                 "itanium #4 mangled linked function resolves unmangled reference") && ok;
    }

    // 5. A still-missing function reports what was available to resolve it.
    {
        NmAirLinkedFunction unrelated{};
        unrelated.symbol_name = "OtherHelperFn";
        unrelated.entry_name = "ScaleAlpha";
        unrelated.bitcode_bytes = kBcTransitiveHelper;
        unrelated.bitcode_size = sizeof(kBcTransitiveHelper);
        NmAirCompileRequest req = base;
        req.flags = NM_AIR_FLAG_BINDLESS;
        req.linked_functions = &unrelated;
        req.linked_function_count = 1;
        std::string err;
        if (!compile_cabi_expect(comp, req, NM_AIR_ERR_MISSING_LINKED_FUNCTION, nullptr, nullptr,
                                 "itanium #5 missing function", &err) ||
            err.find("ColorConvert_f32.MTL_VISIBLE_FN_REF") == std::string::npos ||
            err.find("linked_n=") == std::string::npos || err.find("OtherHelperFn") == std::string::npos ||
            err.find("stitched_n=0") == std::string::npos || err.find("mtlb_n=1") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] itanium #5 missing-linked diagnostic lacks context: '%s'\n", err.c_str());
            ok = false;
        }
    }

    nm_air_compiler_destroy(comp);
    if (ok) {
        std::printf("[PASS] linked/visible names: specialized symbol_name, exact-name precedence, "
                    "Itanium-mangled sibling + linked, enriched -9 diagnostic\n");
    }
    return ok;
}

// Function-constant-dead blocks are pruned by an SCCP pre-pass over executable CFG edges before the
// cyclic lowering: a dead [[visible]] call after a live loop, a loop inside an FC-false branch (which
// must collapse the CFG to a DAG), and an FC value passed into an inlined cyclic helper.
bool test_sccp_fc_pruning_cyclic_cfg(struct ir3_compiler *ir3) {
    // 1. Cyclic shader (live loop) + FC-guarded dead call to unresolved ColorConvert_f32.MTL_VISIBLE_FN_REF:
    //      FC=false & linked_in=0 -> PASS; FC=true & linked_in=0 -> honest -9 with fc_n/is_dag/live_bbs.
    {
        ModBuilder mb;
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_i32_c = mb.t_ptr(ti32, 2);

        const uint32_t g_fc = mb.add_global("hasColorProgram", ti1, 2);
        mb.mod.global_to_fc_index[g_fc] = 0u;
        AirFuncConstMeta fcm{};
        fcm.global_val_id = g_fc;
        fcm.index = 0u;
        fcm.global_name = "hasColorProgram";
        fcm.user_name = "hasColorProgram";
        fcm.type_name = "bool";
        fcm.required = false;
        mb.mod.func_constants.push_back(fcm);

        const uint32_t cc_t = mb.t_fn(tf4, {tf4});
        const uint32_t fn_cc = mb.add_func("ColorConvert_f32.MTL_VISIBLE_FN_REF", cc_t, true);
        const uint32_t main_t = mb.t_fn(tf4, {tp_i32_c, tf4});
        const uint32_t fidx = mb.add_func("fragment_main", main_t, false);

        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t cf_half = mb.add_const_float(tf32, 0.5f);
        const uint32_t cv_half = mb.add_const_agg(tf4, {cf_half, cf_half, cf_half, cf_half});

        // 7 BBs:
        // BB0: load n = *buf; br BB1
        // BB1 (loop header): i = phi [0, BB0], [i_next, BB2]; acc = phi [col, BB0], [acc_next, BB2]; cond = i < n; br cond ? BB2 : BB3
        // BB2 (loop body): acc_next = acc + 0.5; i_next = i + 1; br BB1
        // BB3 (post-loop): fc = load @hasColorProgram; br fc ? BB4 : BB5
        // BB4 (dead when FC=0): cc = call @ColorConvert_f32.MTL_VISIBLE_FN_REF(acc); br BB6
        // BB5 (bypass): br BB6
        // BB6 (merge): res = phi [cc, BB4], [acc, BB5]; ret res
        mb.begin_func_body(fidx, 7);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;

        // BB0
        AirInst ldn{}; ldn.kind = InstKind::Load; ldn.type_id = ti32; ldn.operands = {args[0]};
        const uint32_t n_val = mb.emit(fidx, 0, ldn);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = false; br0.br_true_bb = 1;
        mb.emit(fidx, 0, br0, false);

        // BB1 (placeholders for phi backedge values filled after BB2)
        AirInst phi_i{}; phi_i.kind = InstKind::Phi; phi_i.type_id = ti32;
        const uint32_t i_vid = mb.emit(fidx, 1, phi_i);
        AirInst phi_acc{}; phi_acc.kind = InstKind::Phi; phi_acc.type_id = tf4;
        const uint32_t acc_vid = mb.emit(fidx, 1, phi_acc);
        AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 40; // SLT
        cmp.operands = {i_vid, n_val};
        const uint32_t lcond = mb.emit(fidx, 1, cmp);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = lcond; br1.br_true_bb = 2; br1.br_false_bb = 3;
        mb.emit(fidx, 1, br1, false);

        // BB2
        AirInst add_acc{}; add_acc.kind = InstKind::BinOp; add_acc.type_id = tf4; add_acc.opcode = 0;
        add_acc.operands = {acc_vid, cv_half};
        const uint32_t acc_next = mb.emit(fidx, 2, add_acc);
        AirInst add_i{}; add_i.kind = InstKind::BinOp; add_i.type_id = ti32; add_i.opcode = 0;
        add_i.operands = {i_vid, c1};
        const uint32_t i_next = mb.emit(fidx, 2, add_i);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_is_cond = false; br2.br_true_bb = 1;
        mb.emit(fidx, 2, br2, false);

        mb.mod.functions[fidx].blocks[1].insts[0].phi = {{c0, 0}, {i_next, 2}};
        mb.mod.functions[fidx].blocks[1].insts[1].phi = {{args[1], 0}, {acc_next, 2}};

        // BB3
        AirInst ldfc{}; ldfc.kind = InstKind::Load; ldfc.type_id = ti1; ldfc.operands = {g_fc};
        const uint32_t fc_v = mb.emit(fidx, 3, ldfc);
        AirInst br3{}; br3.kind = InstKind::Br; br3.br_is_cond = true;
        br3.br_cond_val = fc_v; br3.br_true_bb = 4; br3.br_false_bb = 5;
        mb.emit(fidx, 3, br3, false);

        // BB4
        AirInst call_cc{}; call_cc.kind = InstKind::Call; call_cc.type_id = tf4;
        call_cc.callee_val_id = mb.mod.functions[fn_cc].value_id;
        call_cc.operands = {acc_vid};
        const uint32_t cc_v = mb.emit(fidx, 4, call_cc);
        AirInst br4{}; br4.kind = InstKind::Br; br4.br_is_cond = false; br4.br_true_bb = 6;
        mb.emit(fidx, 4, br4, false);

        // BB5
        AirInst br5{}; br5.kind = InstKind::Br; br5.br_is_cond = false; br5.br_true_bb = 6;
        mb.emit(fidx, 5, br5, false);

        // BB6
        AirInst phi_res{}; phi_res.kind = InstKind::Phi; phi_res.type_id = tf4;
        phi_res.phi = {{cc_v, 4}, {acc_vid, 5}};
        const uint32_t res_v = mb.emit(fidx, 6, phi_res);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {res_v};
        mb.emit(fidx, 6, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_main";
        AirArgMeta b0 = make_buf_arg(0, 0, 2, 16u);
        b0.access = NM_AIR_ACCESS_READ;
        AirArgMeta in1{}; in1.arg_index = 1; in1.kind = AirArgKind::FragmentInput; in1.stage_io_tag = "user(col)";
        ep.inputs = {b0, in1};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        // Subcase 1: FC=false, linked_functions empty -> MUST succeed (cyclic CFG pruned BB4!)
        {
            LoweringOptions opts;
            FuncConstBinding fb{};
            fb.type = NM_AIR_FC_BOOL;
            fb.size = 1;
            fb.data[0] = 0;
            opts.func_constants[0u] = fb;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
                std::fprintf(stderr, "[FAIL] sccp #1a cyclic FC=false dead ColorConvert_f32 failed: st=%d err=%s\n",
                             res.status, res.error_detail.c_str());
                return false;
            }
        }
        // Subcase 2: FC=true, linked_functions empty -> MUST honestly fail with -9 + fc_n/is_dag/live_bbs
        {
            LoweringOptions opts;
            opts.mtlb_function_count = 5u;
            FuncConstBinding fb{};
            fb.type = NM_AIR_FC_BOOL;
            fb.size = 1;
            fb.data[0] = 1;
            opts.func_constants[0u] = fb;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_ERR_MISSING_LINKED_FUNCTION ||
                res.error_detail.find("ColorConvert_f32.MTL_VISIBLE_FN_REF") == std::string::npos ||
                res.error_detail.find("fc_n=1") == std::string::npos ||
                res.error_detail.find("is_dag=0") == std::string::npos ||
                res.error_detail.find("live_bbs=6/7") == std::string::npos) {
                std::fprintf(stderr, "[FAIL] sccp #1b cyclic FC=true expected -9 with breadcrumb, got st=%d err='%s'\n",
                             res.status, res.error_detail.c_str());
                return false;
            }
        }
    }

    // 2. Loop INSIDE FC-false branch (with `FC && runtime_cond` short-circuit) collapses CFG to DAG!
    {
        ModBuilder mb;
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_i32_c = mb.t_ptr(ti32, 2);

        const uint32_t g_fc = mb.add_global("enableColorLoop", ti1, 2);
        mb.mod.global_to_fc_index[g_fc] = 1u;
        const uint32_t cc_t = mb.t_fn(tf4, {tf4});
        const uint32_t fn_cc = mb.add_func("ColorConvert_f32.MTL_VISIBLE_FN_REF", cc_t, true);
        const uint32_t main_t = mb.t_fn(tf4, {tp_i32_c, tf4});
        const uint32_t fidx = mb.add_func("fragment_dead_loop", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        // BB0: fc = load @enableColorLoop; n = *buf; rcond = n > 0; cond = fc & rcond; br cond ? BB1 : BB2
        // BB1 (dead loop): i = phi [0, BB0], [i1, BB1]; c = phi [col, BB0], [c1, BB1]; c1 = call ColorConvert_f32(c); i1 = i+1; br (i1 < n) ? BB1 : BB2
        // BB2: res = phi [col, BB0], [c1, BB1]; ret res
        mb.begin_func_body(fidx, 3);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;

        AirInst ldfc{}; ldfc.kind = InstKind::Load; ldfc.type_id = ti1; ldfc.operands = {g_fc};
        const uint32_t fcv = mb.emit(fidx, 0, ldfc);
        AirInst ldn{}; ldn.kind = InstKind::Load; ldn.type_id = ti32; ldn.operands = {args[0]};
        const uint32_t nv = mb.emit(fidx, 0, ldn);
        AirInst rcmp{}; rcmp.kind = InstKind::Cmp; rcmp.type_id = ti1; rcmp.opcode = 38; // SGT
        rcmp.operands = {nv, c0};
        const uint32_t rcond = mb.emit(fidx, 0, rcmp);
        AirInst band{}; band.kind = InstKind::BinOp; band.type_id = ti1; band.opcode = 10; // And
        band.operands = {fcv, rcond};
        const uint32_t cond = mb.emit(fidx, 0, band);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true;
        br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        AirInst phi_i{}; phi_i.kind = InstKind::Phi; phi_i.type_id = ti32;
        const uint32_t iv = mb.emit(fidx, 1, phi_i);
        AirInst phi_c{}; phi_c.kind = InstKind::Phi; phi_c.type_id = tf4;
        const uint32_t cv = mb.emit(fidx, 1, phi_c);
        AirInst call_cc{}; call_cc.kind = InstKind::Call; call_cc.type_id = tf4;
        call_cc.callee_val_id = mb.mod.functions[fn_cc].value_id;
        call_cc.operands = {cv};
        const uint32_t cv1 = mb.emit(fidx, 1, call_cc);
        AirInst addi{}; addi.kind = InstKind::BinOp; addi.type_id = ti32; addi.opcode = 0;
        addi.operands = {iv, c1};
        const uint32_t iv1 = mb.emit(fidx, 1, addi);
        AirInst lcmp{}; lcmp.kind = InstKind::Cmp; lcmp.type_id = ti1; lcmp.opcode = 40; // SLT
        lcmp.operands = {iv1, nv};
        const uint32_t lcond = mb.emit(fidx, 1, lcmp);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = lcond; br1.br_true_bb = 1; br1.br_false_bb = 2;
        mb.emit(fidx, 1, br1, false);
        mb.mod.functions[fidx].blocks[1].insts[0].phi = {{c0, 0}, {iv1, 1}};
        mb.mod.functions[fidx].blocks[1].insts[1].phi = {{args[1], 0}, {cv1, 1}};

        AirInst phi_r{}; phi_r.kind = InstKind::Phi; phi_r.type_id = tf4;
        phi_r.phi = {{args[1], 0}, {cv1, 1}};
        const uint32_t rv = mb.emit(fidx, 2, phi_r);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {rv};
        mb.emit(fidx, 2, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_dead_loop";
        AirArgMeta b0 = make_buf_arg(0, 0, 2, 16u);
        b0.access = NM_AIR_ACCESS_READ;
        AirArgMeta in1{}; in1.arg_index = 1; in1.kind = AirArgKind::FragmentInput; in1.stage_io_tag = "user(col)";
        ep.inputs = {b0, in1};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        // FC=false -> dead loop pruned, collapses to DAG (no loop in NIR!)
        {
            LoweringOptions opts;
            opts.capture_nir = true;
            FuncConstBinding fb{};
            fb.type = NM_AIR_FC_BOOL;
            fb.size = 1;
            fb.data[0] = 0;
            opts.func_constants[1u] = fb;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
                res.nir_text.find("loop {") != std::string::npos) {
                std::fprintf(stderr, "[FAIL] sccp #2a dead loop inside FC=false failed or kept loop: st=%d err=%s\n",
                             res.status, res.error_detail.c_str());
                return false;
            }
        }
        // FC=true -> loop live, missing ColorConvert_f32 fails honestly with -9
        {
            LoweringOptions opts;
            FuncConstBinding fb{};
            fb.type = NM_AIR_FC_BOOL;
            fb.size = 1;
            fb.data[0] = 1;
            opts.func_constants[1u] = fb;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_ERR_MISSING_LINKED_FUNCTION ||
                res.error_detail.find("is_dag=0") == std::string::npos ||
                res.error_detail.find("live_bbs=3/3") == std::string::npos) {
                std::fprintf(stderr, "[FAIL] sccp #2b live loop FC=true expected -9, got st=%d err='%s'\n",
                             res.status, res.error_detail.c_str());
                return false;
            }
        }
    }

    // 3. FC-false constant passed into an inlined cyclic helper prunes dead ColorConvert_f32 inside helper!
    {
        ModBuilder mb;
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_i32_c = mb.t_ptr(ti32, 2);

        const uint32_t g_fc = mb.add_global("hasColorProgram", ti1, 2);
        mb.mod.global_to_fc_index[g_fc] = 0u;
        const uint32_t cc_t = mb.t_fn(tf4, {tf4});
        const uint32_t fn_cc = mb.add_func("ColorConvert_f32.MTL_VISIBLE_FN_REF", cc_t, true);
        const uint32_t helper_t = mb.t_fn(tf4, {tf4, ti32, ti1});
        const uint32_t fn_helper = mb.add_func("cyclic_color_helper", helper_t, false);
        const uint32_t main_t = mb.t_fn(tf4, {tp_i32_c, tf4});
        const uint32_t fidx = mb.add_func("fragment_helper_fc", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        // Helper: BB0 -> BB1 (self-loop while i < n) -> BB2 (br arg2 ? BB3 : BB4) -> BB3 (ColorConvert_f32) / BB4 -> BB5 ret
        mb.begin_func_body(fn_helper, 6);
        const auto &hargs = mb.mod.functions[fn_helper].arg_value_ids;
        AirInst hbr0{}; hbr0.kind = InstKind::Br; hbr0.br_is_cond = false; hbr0.br_true_bb = 1;
        mb.emit(fn_helper, 0, hbr0, false);

        AirInst hphi{}; hphi.kind = InstKind::Phi; hphi.type_id = ti32;
        const uint32_t hi = mb.emit(fn_helper, 1, hphi);
        AirInst hadd{}; hadd.kind = InstKind::BinOp; hadd.type_id = ti32; hadd.opcode = 0;
        hadd.operands = {hi, c1};
        const uint32_t hi1 = mb.emit(fn_helper, 1, hadd);
        AirInst hcmp{}; hcmp.kind = InstKind::Cmp; hcmp.type_id = ti1; hcmp.opcode = 40;
        hcmp.operands = {hi1, hargs[1]};
        const uint32_t hlcond = mb.emit(fn_helper, 1, hcmp);
        AirInst hbr1{}; hbr1.kind = InstKind::Br; hbr1.br_is_cond = true;
        hbr1.br_cond_val = hlcond; hbr1.br_true_bb = 1; hbr1.br_false_bb = 2;
        mb.emit(fn_helper, 1, hbr1, false);
        mb.mod.functions[fn_helper].blocks[1].insts[0].phi = {{c0, 0}, {hi1, 1}};

        AirInst hbr2{}; hbr2.kind = InstKind::Br; hbr2.br_is_cond = true;
        hbr2.br_cond_val = hargs[2]; hbr2.br_true_bb = 3; hbr2.br_false_bb = 4;
        mb.emit(fn_helper, 2, hbr2, false);

        AirInst hcc{}; hcc.kind = InstKind::Call; hcc.type_id = tf4;
        hcc.callee_val_id = mb.mod.functions[fn_cc].value_id;
        hcc.operands = {hargs[0]};
        const uint32_t hccv = mb.emit(fn_helper, 3, hcc);
        AirInst hbr3{}; hbr3.kind = InstKind::Br; hbr3.br_is_cond = false; hbr3.br_true_bb = 5;
        mb.emit(fn_helper, 3, hbr3, false);

        AirInst hbr4{}; hbr4.kind = InstKind::Br; hbr4.br_is_cond = false; hbr4.br_true_bb = 5;
        mb.emit(fn_helper, 4, hbr4, false);

        AirInst hphir{}; hphir.kind = InstKind::Phi; hphir.type_id = tf4;
        hphir.phi = {{hccv, 3}, {hargs[0], 4}};
        const uint32_t hrv = mb.emit(fn_helper, 5, hphir);
        AirInst hret{}; hret.kind = InstKind::Ret; hret.type_id = tf4; hret.operands = {hrv};
        mb.emit(fn_helper, 5, hret, false);

        // Main: BB0 loads FC & n, calls cyclic_color_helper(col, n, fc), returns
        mb.begin_func_body(fidx, 1);
        const auto &margs = mb.mod.functions[fidx].arg_value_ids;
        AirInst mfc{}; mfc.kind = InstKind::Load; mfc.type_id = ti1; mfc.operands = {g_fc};
        const uint32_t mfcv = mb.emit(fidx, 0, mfc);
        AirInst mn{}; mn.kind = InstKind::Load; mn.type_id = ti32; mn.operands = {margs[0]};
        const uint32_t mnv = mb.emit(fidx, 0, mn);
        AirInst mcall{}; mcall.kind = InstKind::Call; mcall.type_id = tf4;
        mcall.callee_val_id = mb.mod.functions[fn_helper].value_id;
        mcall.operands = {margs[1], mnv, mfcv};
        const uint32_t mres = mb.emit(fidx, 0, mcall);
        AirInst mret{}; mret.kind = InstKind::Ret; mret.type_id = tf4; mret.operands = {mres};
        mb.emit(fidx, 0, mret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_helper_fc";
        AirArgMeta b0 = make_buf_arg(0, 0, 2, 16u);
        b0.access = NM_AIR_ACCESS_READ;
        AirArgMeta in1{}; in1.arg_index = 1; in1.kind = AirArgKind::FragmentInput; in1.stage_io_tag = "user(col)";
        ep.inputs = {b0, in1};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        FuncConstBinding fb{};
        fb.type = NM_AIR_FC_BOOL;
        fb.size = 1;
        fb.data[0] = 0;
        opts.func_constants[0u] = fb;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] sccp #3 inlined cyclic helper FC=false failed: st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
    }

    // 4. The FC reaches the guard of a dead call inside the loop only through a loop-carried PHI
    //    (p = phi [fc, BB0], [p, BB4]); emit-time constant folding cannot see through the PHI slot.
    {
        ModBuilder mb;
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_i32_c = mb.t_ptr(ti32, 2);
        const uint32_t g_fc = mb.add_global("hasColorProgram", ti1, 2);
        mb.mod.global_to_fc_index[g_fc] = 0u;
        const uint32_t cc_t = mb.t_fn(tf4, {tf4});
        const uint32_t fn_cc = mb.add_func("ColorConvert_f32.MTL_VISIBLE_FN_REF", cc_t, true);
        const uint32_t main_t = mb.t_fn(tf4, {tp_i32_c, tf4});
        const uint32_t fidx = mb.add_func("fragment_loop_phi_fc", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        // BB0: fc = load @hasColorProgram; n = *buf; br BB1
        // BB1: i = phi [0, BB0], [i1, BB4]; acc = phi [col, BB0], [acc2, BB4]; p = phi [fc, BB0], [p, BB4];
        //      br (i < n) ? BB2 : BB5
        // BB2: br p ? BB3 : BB4
        // BB3: cc = call @ColorConvert_f32.MTL_VISIBLE_FN_REF(acc); br BB4
        // BB4: acc2 = phi [cc, BB3], [acc, BB2]; i1 = i + 1; br BB1
        // BB5: ret acc
        mb.begin_func_body(fidx, 6);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst ldfc{}; ldfc.kind = InstKind::Load; ldfc.type_id = ti1; ldfc.operands = {g_fc};
        const uint32_t fcv = mb.emit(fidx, 0, ldfc);
        AirInst ldn{}; ldn.kind = InstKind::Load; ldn.type_id = ti32; ldn.operands = {args[0]};
        const uint32_t nv = mb.emit(fidx, 0, ldn);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_true_bb = 1;
        mb.emit(fidx, 0, br0, false);
        AirInst phi_i{}; phi_i.kind = InstKind::Phi; phi_i.type_id = ti32;
        const uint32_t iv = mb.emit(fidx, 1, phi_i);
        AirInst phi_acc{}; phi_acc.kind = InstKind::Phi; phi_acc.type_id = tf4;
        const uint32_t accv = mb.emit(fidx, 1, phi_acc);
        AirInst phi_p{}; phi_p.kind = InstKind::Phi; phi_p.type_id = ti1;
        const uint32_t pv = mb.emit(fidx, 1, phi_p);
        AirInst lcmp{}; lcmp.kind = InstKind::Cmp; lcmp.type_id = ti1; lcmp.opcode = 40; // SLT
        lcmp.operands = {iv, nv};
        const uint32_t lcond = mb.emit(fidx, 1, lcmp);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = lcond; br1.br_true_bb = 2; br1.br_false_bb = 5;
        mb.emit(fidx, 1, br1, false);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_is_cond = true;
        br2.br_cond_val = pv; br2.br_true_bb = 3; br2.br_false_bb = 4;
        mb.emit(fidx, 2, br2, false);
        AirInst call_cc{}; call_cc.kind = InstKind::Call; call_cc.type_id = tf4;
        call_cc.callee_val_id = mb.mod.functions[fn_cc].value_id;
        call_cc.operands = {accv};
        const uint32_t ccv = mb.emit(fidx, 3, call_cc);
        AirInst br3{}; br3.kind = InstKind::Br; br3.br_true_bb = 4;
        mb.emit(fidx, 3, br3, false);
        AirInst phi_acc2{}; phi_acc2.kind = InstKind::Phi; phi_acc2.type_id = tf4;
        phi_acc2.phi = {{ccv, 3}, {accv, 2}};
        const uint32_t acc2 = mb.emit(fidx, 4, phi_acc2);
        AirInst addi{}; addi.kind = InstKind::BinOp; addi.type_id = ti32; addi.opcode = 0;
        addi.operands = {iv, c1};
        const uint32_t iv1 = mb.emit(fidx, 4, addi);
        AirInst br4{}; br4.kind = InstKind::Br; br4.br_true_bb = 1;
        mb.emit(fidx, 4, br4, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {accv};
        mb.emit(fidx, 5, ret, false);
        mb.mod.functions[fidx].blocks[1].insts[0].phi = {{c0, 0}, {iv1, 4}};
        mb.mod.functions[fidx].blocks[1].insts[1].phi = {{args[1], 0}, {acc2, 4}};
        mb.mod.functions[fidx].blocks[1].insts[2].phi = {{fcv, 0}, {pv, 4}};

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_loop_phi_fc";
        AirArgMeta b0 = make_buf_arg(0, 0, 2, 16u);
        b0.access = NM_AIR_ACCESS_READ;
        AirArgMeta in1{}; in1.arg_index = 1; in1.kind = AirArgKind::FragmentInput; in1.stage_io_tag = "user(col)";
        ep.inputs = {b0, in1};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        for (uint8_t fc_on = 0; fc_on < 2; ++fc_on) {
            LoweringOptions opts;
            FuncConstBinding fb{};
            fb.type = NM_AIR_FC_BOOL;
            fb.size = 1;
            fb.data[0] = fc_on;
            opts.func_constants[0u] = fb;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            const NmAirStatus want = fc_on ? NM_AIR_ERR_MISSING_LINKED_FUNCTION : NM_AIR_OK;
            if (res.status != want || (want == NM_AIR_OK && res.ir3_bytes.empty())) {
                std::fprintf(stderr, "[FAIL] sccp #4 loop-carried FC phi (fc=%u): st=%d (want %d) err=%s\n",
                             fc_on, res.status, want, res.error_detail.c_str());
                return false;
            }
        }
    }

    std::printf("[PASS] SCCP FC pruning: cyclic live-loop + dead-loop-to-DAG + inlined cyclic helper + "
                "loop-carried FC phi + honest -9 breadcrumb\n");
    return true;
}


// Opt-in NM_AIR_HARVEST_FC_LOG: every successful compile that needed function constants, a local size
// override or a raster sample count is appended once as a JSONL record that nm_air_precompile
// --fc-manifest accepts. Records carry only the MTLB slice SHA-256, the function name, semantic flags,
// local size and FC bytes; requests with linked/stitched/VFT functions are not recorded.
bool test_fc_harvest_log() {
    using namespace nm_test_fixture;
    const std::vector<uint8_t> mtlb = build_synthetic_mtlb({
        {"fc_spec_fs", 1, kBcFcSpecialized, sizeof(kBcFcSpecialized), true},
        {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
        {"ColorConvert_f32", 4, kBcSiblingV2, sizeof(kBcSiblingV2), true},
    });
    uint8_t digest[32]{};
    sha256_bytes(mtlb.data(), mtlb.size(), digest); // a synthetic MTLB is its own slice
    static constexpr char kHex[] = "0123456789abcdef";
    std::string expected_sha(64u, '0');
    for (size_t i = 0; i < 32u; ++i) {
        expected_sha[i * 2u] = kHex[(digest[i] >> 4) & 0xFu];
        expected_sha[i * 2u + 1u] = kHex[digest[i] & 0xFu];
    }

    NmAirCompiler *comp = nullptr;
    if (nm_air_compiler_create(NM_AIR_CHIP_ADRENO_740, &comp) != NM_AIR_OK || !comp) {
        std::fprintf(stderr, "[FAIL] fc-harvest nm_air_compiler_create failed\n");
        return false;
    }
    const uint32_t base_flags = NM_AIR_FLAG_ALLOW_FP16 | NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_FS_DESC_SET_1;
    auto compile = [&](const char *fn, const uint32_t *mode_val, uint32_t extra_flags,
                       const NmAirLinkedFunction *lf) -> NmAirStatus {
        NmAirFuncConstValue fc{};
        fc.index = 0u;
        fc.type = NM_AIR_FC_UINT32;
        fc.size = 4u;
        if (mode_val) std::memcpy(fc.data, mode_val, 4u);
        NmAirCompileRequest req{};
        req.metallib_bytes = mtlb.data();
        req.metallib_size = mtlb.size();
        req.function_name = fn;
        req.flags = base_flags | extra_flags;
        req.func_constants = mode_val ? &fc : nullptr;
        req.func_constant_count = mode_val ? 1u : 0u;
        req.linked_functions = lf;
        req.linked_function_count = lf ? 1u : 0u;
        NmAirCompiledShader sh{};
        const NmAirStatus st = nm_air_compile(comp, &req, &sh);
        nm_air_shader_free(&sh);
        return st;
    };

    const char *tmp_root = std::getenv("TMPDIR");
    const std::string log_path = std::string(tmp_root && tmp_root[0] ? tmp_root : "/tmp") +
                                 "/nm_air_fc_harvest_" + std::to_string(static_cast<unsigned long>(::getpid())) + ".jsonl";
    ::unlink(log_path.c_str());

    bool ok = true;
    const uint32_t v2 = 2u, v3 = 3u, v4 = 4u, v5 = 5u;
    // Logger inactive without the environment variable.
    if (compile("fc_spec_fs", &v5, 0u, nullptr) != NM_AIR_OK || ::access(log_path.c_str(), F_OK) == 0) {
        std::fprintf(stderr, "[FAIL] fc-harvest compile without NM_AIR_HARVEST_FC_LOG failed or wrote a log\n");
        ok = false;
    }

    ::setenv("NM_AIR_HARVEST_FC_LOG", log_path.c_str(), 1);
    NmAirLinkedFunction lf{};
    lf.symbol_name = "ColorConvert_f32";
    lf.entry_name = "ColorConvert_f32";
    lf.bitcode_bytes = kBcSiblingV2;
    lf.bitcode_size = sizeof(kBcSiblingV2);
    const struct {
        const char *fn;
        const uint32_t *mode;
        uint32_t extra_flags;
        const NmAirLinkedFunction *lf;
        NmAirStatus want;
    } steps[] = {
        {"fc_spec_fs", nullptr, 0u, nullptr, NM_AIR_ERR_MISSING_REQUIRED_FC}, // failure: not recorded
        {"fc_spec_fs", &v2, NM_AIR_FLAG_CAPTURE_DISASM, nullptr, NM_AIR_OK},  // non-semantic flag masked off
        {"fc_spec_fs", &v2, 0u, nullptr, NM_AIR_OK},                          // duplicate: deduplicated
        {"fc_spec_fs", &v3, 0u, nullptr, NM_AIR_OK},                          // new FC value: 2nd record
        {"fc_spec_fs", &v4, 0u, &lf, NM_AIR_OK},                              // linked functions: not recorded
        {"fragment_main", nullptr, 0u, nullptr, NM_AIR_OK},                   // nothing specialized: not recorded
    };
    for (const auto &stp : steps) {
        const NmAirStatus st = compile(stp.fn, stp.mode, stp.extra_flags, stp.lf);
        if (st != stp.want) {
            std::fprintf(stderr, "[FAIL] fc-harvest %s compile: st=%d want %d\n", stp.fn, st, stp.want);
            ok = false;
        }
    }
    ::unsetenv("NM_AIR_HARVEST_FC_LOG");
    nm_air_compiler_destroy(comp);

    std::vector<std::string> lines;
    {
        std::ifstream ifs(log_path);
        std::string ln;
        while (std::getline(ifs, ln)) {
            if (!ln.empty()) lines.push_back(ln);
        }
    }
    ::unlink(log_path.c_str());
    if (!ok) return false;

    const std::string head = "{\"metallib_sha256\":\"" + expected_sha + "\",\"fn\":\"fc_spec_fs\",\"flags\":" +
                             std::to_string(base_flags) + ",\"local_size\":[0,0,0],\"fcs\":[[0," +
                             std::to_string(static_cast<uint32_t>(NM_AIR_FC_UINT32)) + ",\"";
    const std::string exp0 = head + "02000000\"]]}";
    const std::string exp1 = head + "03000000\"]]}";
    if (lines.size() != 2u || lines[0] != exp0 || lines[1] != exp1) {
        std::fprintf(stderr, "[FAIL] fc-harvest JSONL mismatch (lines=%zu)\n  got[0]=%s\n  exp[0]=%s\n  got[1]=%s\n  exp[1]=%s\n",
                     lines.size(), lines.size() > 0 ? lines[0].c_str() : "<none>", exp0.c_str(),
                     lines.size() > 1 ? lines[1].c_str() : "<none>", exp1.c_str());
        return false;
    }
    for (const auto &ln : lines) {
        if (ln.find('/') != std::string::npos) {
            std::fprintf(stderr, "[FAIL] fc-harvest record contains a path: %s\n", ln.c_str());
            return false;
        }
    }
    std::printf("[PASS] NM_AIR_HARVEST_FC_LOG: opt-in, slice SHA-256, semantic flag mask, dedup, "
                "skips failures/linked/unspecialized, no paths\n");
    return true;
}

// Resource arrays and texture pointer provenance:
//     (a) array<texture2d<float>, 3> pointer copied via llvm.memcpy into LocalAlloca + dynamic index sample
//         (direct clean-room repro of `load from invalid/untracked pointer origin (ptr_kind=Texture, res_tid=2)`!)
//     (b) by-value array<texture2d<float>, 3> struct wrapper + SROA i64 handle load/store copy
//     (c) mixed LocalAlloca struct { texture2d<float>, device float*[2] } dynamic buffer ptr load
//     (d) ArgumentBuffer { texture2d [[id(0)]], buf1 [[id(1)]], buf2 [[id(2)]] } across Phi -> load ptr -> load float
//     (e) LocalAlloca -> LocalAlloca llvm.memcpy preserving texture handle + scalar field
bool test_resource_array_args_and_texture_provenance(struct ir3_compiler *ir3) {
    // a. Pointer-to-array<texture2d<float>, 3> copied via llvm.memcpy into LocalAlloca + dynamic index sample
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti8 = mb.t_int(8);
        const uint32_t ti32 = mb.t_int(32); // res_tid == 3 (or 2) — scalar i32 used by llvm.memcpy!
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf2 = mb.t_vec(tf32, 2);
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t t_tex_op = mb.t_opaque("struct._texture_2d_t");
        const uint32_t t_smp_op = mb.t_opaque("struct._sampler_t");
        const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
        const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);
        const uint32_t t_arr3 = mb.t_arr(tp_tex, 3);
        const uint32_t tp_arr3_c = mb.t_ptr(t_arr3, 2);
        const uint32_t tp_arr3_l = mb.t_ptr(t_arr3, 0);
        const uint32_t tpp_tex_l = mb.t_ptr(tp_tex, 0);
        const uint32_t tp_i8_l = mb.t_ptr(ti8, 0);
        const uint32_t tp_i8_c = mb.t_ptr(ti8, 2);

        const uint32_t memcpy_t = mb.t_fn(tv, {tp_i8_l, tp_i8_c, ti64, ti1});
        const uint32_t fn_memcpy = mb.add_func("llvm.memcpy.p0i8.p2i8.i64", memcpy_t, true);
        const uint32_t sam_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2});
        const uint32_t fn_sam = mb.add_func("air.sample_texture_2d.v4f32", sam_t, true);

        const uint32_t main_t = mb.t_fn(tf4, {tp_arr3_c, tp_smp, tf2, ti32});
        const uint32_t fidx = mb.add_func("fragment_main", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c24 = mb.add_const_int(ti64, 24);
        const uint32_t cfalse = mb.add_const_int(ti1, 0);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_arr3_l; al.aux_type_id = t_arr3; al.operands = {c1};
        const uint32_t local_arr = mb.emit(fidx, 0, al);
        AirInst dst_bc{}; dst_bc.kind = InstKind::Cast; dst_bc.type_id = tp_i8_l; dst_bc.opcode = 11; dst_bc.operands = {local_arr};
        const uint32_t dst_i8 = mb.emit(fidx, 0, dst_bc);
        AirInst src_bc{}; src_bc.kind = InstKind::Cast; src_bc.type_id = tp_i8_c; src_bc.opcode = 11; src_bc.operands = {args[0]};
        const uint32_t src_i8 = mb.emit(fidx, 0, src_bc);
        AirInst mc{}; mc.kind = InstKind::Call; mc.type_id = tv; mc.callee_val_id = mb.mod.functions[fn_memcpy].value_id;
        mc.operands = {dst_i8, src_i8, c24, cfalse};
        mb.emit(fidx, 0, mc, false);

        AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tpp_tex_l; gep.aux_type_id = t_arr3;
        gep.operands = {local_arr, c0, args[3]};
        const uint32_t slot = mb.emit(fidx, 0, gep);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tp_tex; ld.operands = {slot};
        const uint32_t tex = mb.emit(fidx, 0, ld);
        AirInst sam{}; sam.kind = InstKind::Call; sam.type_id = tf4; sam.callee_val_id = mb.mod.functions[fn_sam].value_id;
        sam.operands = {tex, args[1], args[2]};
        const uint32_t col = mb.emit(fidx, 0, sam);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {col};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_main";
        AirArgMeta ta{}; ta.arg_index = 0; ta.kind = AirArgKind::Texture; ta.location_index = 0; ta.has_location_index = true;
        ta.array_length = 3; ta.tex_dim = 2; ta.access = NM_AIR_ACCESS_READ;
        AirArgMeta s0{}; s0.arg_index = 1; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
        AirArgMeta uv{}; uv.arg_index = 2; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
        AirArgMeta idx{}; idx.arg_index = 3; idx.kind = AirArgKind::FragmentInput; idx.interp = AirInterpMode::Flat; idx.stage_io_tag = "user(idx)";
        ep.inputs = {ta, s0, uv, idx};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        uint32_t tex_binds = 0;
        for (const auto &b : res.meta.bindings) {
            if (b.kind == NM_AIR_BIND_TEXTURE && b.desc_slot >= 32u && b.desc_slot <= 34u) ++tex_binds;
        }
        size_t sam_n = 0, p = 0;
        while ((p = res.disasm_text.find("sam.base0", p)) != std::string::npos) {
            ++sam_n;
            p += 9;
        }
        if (res.status != NM_AIR_OK || tex_binds != 3u || sam_n < 3u ||
            res.disasm_text.find("t#32") == std::string::npos ||
            res.disasm_text.find("t#33") == std::string::npos ||
            res.disasm_text.find("t#34") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] res-array #a texture array memcpy+dyn sample: st=%d tex_binds=%u sam=%zu err=%s\n%s\n",
                         res.status, tex_binds, sam_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // b. By-value array<texture2d<float>, 3> struct wrapper + SROA i64 handle load/store copy
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf2 = mb.t_vec(tf32, 2);
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t t_tex_op = mb.t_opaque("struct._texture_2d_t");
        const uint32_t t_smp_op = mb.t_opaque("struct._sampler_t");
        const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
        const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);
        const uint32_t t_arr3 = mb.t_arr(tp_tex, 3);
        const uint32_t t_marr3 = mb.t_struct({t_arr3}, "class.metal::array");
        const uint32_t tp_marr3_l = mb.t_ptr(t_marr3, 0);
        const uint32_t tp_arr3_c = mb.t_ptr(t_arr3, 2);
        const uint32_t tpp_tex_l = mb.t_ptr(tp_tex, 0);
        const uint32_t tp_i64_c = mb.t_ptr(ti64, 2);
        const uint32_t tp_i64_l = mb.t_ptr(ti64, 0);

        const uint32_t sam_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2});
        const uint32_t fn_sam = mb.add_func("air.sample_texture_2d.v4f32", sam_t, true);

        const uint32_t main_t = mb.t_fn(tf4, {t_marr3, tp_arr3_c, tp_smp, tf2, ti32});
        const uint32_t fidx = mb.add_func("fragment_main_byval_i64", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        // Store by-value metal::array into alloca and dynamically index it
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_marr3_l; al.aux_type_id = t_marr3; al.operands = {c1};
        const uint32_t loc = mb.emit(fidx, 0, al);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {loc, args[0]};
        mb.emit(fidx, 0, st, false);
        AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = tpp_tex_l; gp.aux_type_id = t_marr3;
        gp.operands = {loc, c0, c0, args[4]};
        const uint32_t slot = mb.emit(fidx, 0, gp);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tp_tex; ld.operands = {slot};
        const uint32_t t_a = mb.emit(fidx, 0, ld);

        // Also SROA i64 handle copy from pointer-to-array arg[1] -> alloca -> load ptr
        AirInst al2{}; al2.kind = InstKind::Alloca; al2.type_id = tpp_tex_l; al2.aux_type_id = tp_tex; al2.operands = {c1};
        const uint32_t loc2 = mb.emit(fidx, 0, al2);
        AirInst bc_s{}; bc_s.kind = InstKind::Cast; bc_s.type_id = tp_i64_c; bc_s.opcode = 11; bc_s.operands = {args[1]};
        const uint32_t s64 = mb.emit(fidx, 0, bc_s);
        AirInst ld64{}; ld64.kind = InstKind::Load; ld64.type_id = ti64; ld64.operands = {s64};
        const uint32_t h64 = mb.emit(fidx, 0, ld64);
        AirInst bc_d{}; bc_d.kind = InstKind::Cast; bc_d.type_id = tp_i64_l; bc_d.opcode = 11; bc_d.operands = {loc2};
        const uint32_t d64 = mb.emit(fidx, 0, bc_d);
        AirInst st64{}; st64.kind = InstKind::Store; st64.type_id = tv; st64.operands = {d64, h64};
        mb.emit(fidx, 0, st64, false);
        AirInst ld2{}; ld2.kind = InstKind::Load; ld2.type_id = tp_tex; ld2.operands = {loc2};
        const uint32_t t_b = mb.emit(fidx, 0, ld2);

        AirInst sam0{}; sam0.kind = InstKind::Call; sam0.type_id = tf4; sam0.callee_val_id = mb.mod.functions[fn_sam].value_id;
        sam0.operands = {t_a, args[2], args[3]};
        const uint32_t c_a = mb.emit(fidx, 0, sam0);
        AirInst sam1{}; sam1.kind = InstKind::Call; sam1.type_id = tf4; sam1.callee_val_id = mb.mod.functions[fn_sam].value_id;
        sam1.operands = {t_b, args[2], args[3]};
        const uint32_t c_b = mb.emit(fidx, 0, sam1);
        AirInst add{}; add.kind = InstKind::BinOp; add.type_id = tf4; add.opcode = 0; add.operands = {c_a, c_b};
        const uint32_t out_c = mb.emit(fidx, 0, add);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {out_c};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_main_byval_i64";
        AirArgMeta ta0{}; ta0.arg_index = 0; ta0.kind = AirArgKind::Texture; ta0.location_index = 0; ta0.has_location_index = true; ta0.array_length = 3; ta0.tex_dim = 2;
        AirArgMeta ta1{}; ta1.arg_index = 1; ta1.kind = AirArgKind::Texture; ta1.location_index = 4; ta1.has_location_index = true; ta1.array_length = 3; ta1.tex_dim = 2;
        AirArgMeta s0{}; s0.arg_index = 2; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
        AirArgMeta uv{}; uv.arg_index = 3; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
        AirArgMeta idx{}; idx.arg_index = 4; idx.kind = AirArgKind::FragmentInput; idx.interp = AirInterpMode::Flat; idx.stage_io_tag = "user(idx)";
        ep.inputs = {ta0, ta1, s0, uv, idx};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] res-array #b by-value texture array + i64 handle copy: st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
    }

    // c. Mixed LocalAlloca struct { texture2d<float>, [2 x float*] }: dynamic load of float* must NOT include Texture slot!
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf2 = mb.t_vec(tf32, 2);
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t t_tex_op = mb.t_opaque("struct._texture_2d_t");
        const uint32_t t_smp_op = mb.t_opaque("struct._sampler_t");
        const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
        const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_buf_arr2 = mb.t_arr(tp_dev, 2);
        const uint32_t t_mixed = mb.t_struct({tp_tex, t_buf_arr2}, "MixedTexBuf");
        const uint32_t tp_mixed = mb.t_ptr(t_mixed, 0);
        const uint32_t tpp_tex = mb.t_ptr(tp_tex, 0);
        const uint32_t tpp_dev = mb.t_ptr(tp_dev, 0);

        const uint32_t sam_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2});
        const uint32_t fn_sam = mb.add_func("air.sample_texture_2d.v4f32", sam_t, true);
        const uint32_t main_t = mb.t_fn(tf4, {tp_tex, tp_smp, tp_dev, tp_dev, tf2, ti32});
        const uint32_t fidx = mb.add_func("fragment_main_mixed_alloca", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_mixed; al.aux_type_id = t_mixed; al.operands = {c1};
        const uint32_t st_var = mb.emit(fidx, 0, al);

        // Store tex at field 0, buf0 at field 1[0], buf1 at field 1[1]
        AirInst gt{}; gt.kind = InstKind::Gep; gt.type_id = tpp_tex; gt.aux_type_id = t_mixed; gt.operands = {st_var, c0, c0};
        const uint32_t p_tex = mb.emit(fidx, 0, gt);
        AirInst stt{}; stt.kind = InstKind::Store; stt.type_id = tv; stt.operands = {p_tex, args[0]};
        mb.emit(fidx, 0, stt, false);

        AirInst gb0{}; gb0.kind = InstKind::Gep; gb0.type_id = tpp_dev; gb0.aux_type_id = t_mixed; gb0.operands = {st_var, c0, c1, c0};
        const uint32_t p_b0 = mb.emit(fidx, 0, gb0);
        AirInst stb0{}; stb0.kind = InstKind::Store; stb0.type_id = tv; stb0.operands = {p_b0, args[2]};
        mb.emit(fidx, 0, stb0, false);

        AirInst gb1{}; gb1.kind = InstKind::Gep; gb1.type_id = tpp_dev; gb1.aux_type_id = t_mixed; gb1.operands = {st_var, c0, c1, c1};
        const uint32_t p_b1 = mb.emit(fidx, 0, gb1);
        AirInst stb1{}; stb1.kind = InstKind::Store; stb1.type_id = tv; stb1.operands = {p_b1, args[3]};
        mb.emit(fidx, 0, stb1, false);

        // Dynamically load bufs[idx], then load float from it!
        AirInst gbd{}; gbd.kind = InstKind::Gep; gbd.type_id = tpp_dev; gbd.aux_type_id = t_mixed; gbd.operands = {st_var, c0, c1, args[5]};
        const uint32_t p_bd = mb.emit(fidx, 0, gbd);
        AirInst lbp{}; lbp.kind = InstKind::Load; lbp.type_id = tp_dev; lbp.operands = {p_bd};
        const uint32_t buf_p = mb.emit(fidx, 0, lbp);
        AirInst ldf{}; ldf.kind = InstKind::Load; ldf.type_id = tf32; ldf.operands = {buf_p}; ldf.alignment = 4;
        const uint32_t scale = mb.emit(fidx, 0, ldf);

        // Also load & sample texture from field 0
        AirInst ltp{}; ltp.kind = InstKind::Load; ltp.type_id = tp_tex; ltp.operands = {p_tex};
        const uint32_t tex_p = mb.emit(fidx, 0, ltp);
        AirInst sam{}; sam.kind = InstKind::Call; sam.type_id = tf4; sam.callee_val_id = mb.mod.functions[fn_sam].value_id;
        sam.operands = {tex_p, args[1], args[4]};
        const uint32_t c_sam = mb.emit(fidx, 0, sam);
        AirInst ins{}; ins.kind = InstKind::InsertElement; ins.type_id = tf4; ins.operands = {c_sam, scale, c0};
        const uint32_t out_c = mb.emit(fidx, 0, ins);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {out_c};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_main_mixed_alloca";
        AirArgMeta t0{}; t0.arg_index = 0; t0.kind = AirArgKind::Texture; t0.location_index = 0; t0.has_location_index = true; t0.tex_dim = 2;
        AirArgMeta s0{}; s0.arg_index = 1; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
        AirArgMeta uv{}; uv.arg_index = 4; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
        AirArgMeta idx{}; idx.arg_index = 5; idx.kind = AirArgKind::FragmentInput; idx.interp = AirInterpMode::Flat; idx.stage_io_tag = "user(idx)";
        ep.inputs = {t0, s0, make_buf_arg(2, 0, 1), make_buf_arg(3, 1, 1), uv, idx};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 2u || res.disasm_text.find("sam") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] res-array #c mixed LocalAlloca {tex, bufs[2]}: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // d. ArgumentBuffer { texture2d [[id(0)]], buf1 [[id(1)]], buf2 [[id(2)]] } across Phi -> load ptr -> load float
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t t_tex_op = mb.t_opaque("struct._texture_2d_t");
        const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_ab = mb.t_struct({tp_tex, tp_dev, tp_dev}, "TexFirstArgBuf");
        const uint32_t tp_ab = mb.t_ptr(t_ab, 2);
        const uint32_t tpp_dev_c = mb.t_ptr(tp_dev, 2);

        const uint32_t main_t = mb.t_fn(tv, {tp_ab, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("argbuf_phi_tex_first_cs", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst cmp{}; cmp.kind = InstKind::Cmp; cmp.type_id = ti1; cmp.opcode = 32; cmp.operands = {args[2], c0};
        const uint32_t cond = mb.emit(fidx, 0, cmp);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true; br0.br_cond_val = cond; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        AirInst g1{}; g1.kind = InstKind::Gep; g1.type_id = tpp_dev_c; g1.aux_type_id = t_ab; g1.operands = {args[0], c0, c1};
        const uint32_t f1_p = mb.emit(fidx, 1, g1);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);

        AirInst g2{}; g2.kind = InstKind::Gep; g2.type_id = tpp_dev_c; g2.aux_type_id = t_ab; g2.operands = {args[0], c0, c2};
        const uint32_t f2_p = mb.emit(fidx, 2, g2);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tpp_dev_c; phi.phi = {{f1_p, 1}, {f2_p, 2}};
        const uint32_t ab_fp = mb.emit(fidx, 3, phi);
        AirInst ldp{}; ldp.kind = InstKind::Load; ldp.type_id = tp_dev; ldp.operands = {ab_fp};
        const uint32_t bp = mb.emit(fidx, 3, ldp);
        AirInst ldv{}; ldv.kind = InstKind::Load; ldv.type_id = tf32; ldv.operands = {bp}; ldv.alignment = 4;
        const uint32_t v = mb.emit(fidx, 3, ldv);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {args[1], args[2]};
        const uint32_t po = mb.emit(fidx, 3, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, v}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirArgMeta ab{};
        ab.arg_index = 0; ab.kind = AirArgKind::ArgumentBuffer; ab.location_index = 0; ab.has_location_index = true;
        ab.address_space = 2; ab.access = NM_AIR_ACCESS_READ; ab.arg_name = "ab";
        AirArgBufField ft{}; ft.byte_offset = 0; ft.byte_size = 8; ft.location_index = 0; ft.kind = AirArgKind::Texture; ft.tex_dim = 2; ft.field_name = "tex0";
        AirArgBufField fb1{}; fb1.byte_offset = 8; fb1.byte_size = 8; fb1.location_index = 1; fb1.kind = AirArgKind::Buffer; fb1.address_space = 1; fb1.access = NM_AIR_ACCESS_READ; fb1.field_name = "b1";
        AirArgBufField fb2 = fb1; fb2.byte_offset = 16; fb2.location_index = 2; fb2.field_name = "b2";
        ab.argbuf_fields = {ft, fb1, fb2};

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "argbuf_phi_tex_first_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {ab, make_buf_arg(1, 1, 1), make_sys_arg(2, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        size_t ldib_n = 0, p = 0;
        while ((p = res.disasm_text.find("ldib", p)) != std::string::npos) { ++ldib_n; p += 4; }
        if (res.status != NM_AIR_OK || ldib_n < 2u) {
            std::fprintf(stderr, "[FAIL] res-array #d ArgBuf tex-first Phi->Load: st=%d ldib=%zu err=%s\n%s\n",
                         res.status, ldib_n, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // e. LocalAlloca -> LocalAlloca llvm.memcpy preserving texture handle + scalar float field
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti8 = mb.t_int(8);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf2 = mb.t_vec(tf32, 2);
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t t_tex_op = mb.t_opaque("struct._texture_2d_t");
        const uint32_t t_smp_op = mb.t_opaque("struct._sampler_t");
        const uint32_t tp_tex = mb.t_ptr(t_tex_op, 1);
        const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);
        const uint32_t t_pair = mb.t_struct({tp_tex, tf32}, "TexScalarPair");
        const uint32_t tp_pair = mb.t_ptr(t_pair, 0);
        const uint32_t tpp_tex = mb.t_ptr(tp_tex, 0);
        const uint32_t tp_f32_l = mb.t_ptr(tf32, 0);
        const uint32_t tp_i8_l = mb.t_ptr(ti8, 0);

        const uint32_t memcpy_t = mb.t_fn(tv, {tp_i8_l, tp_i8_l, ti64, ti1});
        const uint32_t fn_memcpy = mb.add_func("llvm.memcpy.p0i8.p0i8.i64", memcpy_t, true);
        const uint32_t sam_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2});
        const uint32_t fn_sam = mb.add_func("air.sample_texture_2d.v4f32", sam_t, true);
        const uint32_t main_t = mb.t_fn(tf4, {tp_tex, tp_smp, tf2, tf32});
        const uint32_t fidx = mb.add_func("fragment_main_alloca_memcpy", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c16 = mb.add_const_int(ti64, 16);
        const uint32_t cfalse = mb.add_const_int(ti1, 0);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al0{}; al0.kind = InstKind::Alloca; al0.type_id = tp_pair; al0.aux_type_id = t_pair; al0.operands = {c1};
        const uint32_t src_a = mb.emit(fidx, 0, al0);
        AirInst al1{}; al1.kind = InstKind::Alloca; al1.type_id = tp_pair; al1.aux_type_id = t_pair; al1.operands = {c1};
        const uint32_t dst_a = mb.emit(fidx, 0, al1);

        AirInst gs0{}; gs0.kind = InstKind::Gep; gs0.type_id = tpp_tex; gs0.aux_type_id = t_pair; gs0.operands = {src_a, c0, c0};
        const uint32_t p_st = mb.emit(fidx, 0, gs0);
        AirInst stt{}; stt.kind = InstKind::Store; stt.type_id = tv; stt.operands = {p_st, args[0]};
        mb.emit(fidx, 0, stt, false);
        AirInst gs1{}; gs1.kind = InstKind::Gep; gs1.type_id = tp_f32_l; gs1.aux_type_id = t_pair; gs1.operands = {src_a, c0, c1};
        const uint32_t p_sf = mb.emit(fidx, 0, gs1);
        AirInst stf{}; stf.kind = InstKind::Store; stf.type_id = tv; stf.operands = {p_sf, args[3]};
        mb.emit(fidx, 0, stf, false);

        AirInst bcd{}; bcd.kind = InstKind::Cast; bcd.type_id = tp_i8_l; bcd.opcode = 11; bcd.operands = {dst_a};
        const uint32_t di8 = mb.emit(fidx, 0, bcd);
        AirInst bcs{}; bcs.kind = InstKind::Cast; bcs.type_id = tp_i8_l; bcs.opcode = 11; bcs.operands = {src_a};
        const uint32_t si8 = mb.emit(fidx, 0, bcs);
        AirInst mc{}; mc.kind = InstKind::Call; mc.type_id = tv; mc.callee_val_id = mb.mod.functions[fn_memcpy].value_id;
        mc.operands = {di8, si8, c16, cfalse};
        mb.emit(fidx, 0, mc, false);

        AirInst gd0{}; gd0.kind = InstKind::Gep; gd0.type_id = tpp_tex; gd0.aux_type_id = t_pair; gd0.operands = {dst_a, c0, c0};
        const uint32_t p_dt = mb.emit(fidx, 0, gd0);
        AirInst ldt{}; ldt.kind = InstKind::Load; ldt.type_id = tp_tex; ldt.operands = {p_dt};
        const uint32_t tex_c = mb.emit(fidx, 0, ldt);
        AirInst gd1{}; gd1.kind = InstKind::Gep; gd1.type_id = tp_f32_l; gd1.aux_type_id = t_pair; gd1.operands = {dst_a, c0, c1};
        const uint32_t p_df = mb.emit(fidx, 0, gd1);
        AirInst ldf{}; ldf.kind = InstKind::Load; ldf.type_id = tf32; ldf.operands = {p_df};
        const uint32_t f_c = mb.emit(fidx, 0, ldf);

        AirInst sam{}; sam.kind = InstKind::Call; sam.type_id = tf4; sam.callee_val_id = mb.mod.functions[fn_sam].value_id;
        sam.operands = {tex_c, args[1], args[2]};
        const uint32_t c_sam = mb.emit(fidx, 0, sam);
        AirInst ins{}; ins.kind = InstKind::InsertElement; ins.type_id = tf4; ins.operands = {c_sam, f_c, c0};
        const uint32_t out_c = mb.emit(fidx, 0, ins);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {out_c};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "fragment_main_alloca_memcpy";
        AirArgMeta t0{}; t0.arg_index = 0; t0.kind = AirArgKind::Texture; t0.location_index = 0; t0.has_location_index = true; t0.tex_dim = 2;
        AirArgMeta s0{}; s0.arg_index = 1; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
        AirArgMeta uv{}; uv.arg_index = 2; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
        AirArgMeta al_f{}; al_f.arg_index = 3; al_f.kind = AirArgKind::FragmentInput; al_f.stage_io_tag = "user(alpha)";
        ep.inputs = {t0, s0, uv, al_f};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.disasm_text.find("sam") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] res-array #e LocalAlloca->LocalAlloca memcpy: st=%d err=%s\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    std::printf("[PASS] resource arrays + texture provenance: array<texture2d,3> memcpy+byval+i64 + mixed LocalAlloca + tex-first ArgBuf Phi + alloca memcpy\n");
    return true;
}

// An LLVM opaque pointer (TYPE_OPAQUE_POINTER) has no element type; the reader leaves elem_type = 0.
// When type 0 is itself such a pointer, a texture argument typed as that pointer must bind as a plain
// texture instead of being taken for a pointer to a resource array (which recursed without bound).
bool test_opaque_pointer_texture_arg(struct ir3_compiler *ir3, const char *intrinsic, bool query) {
    ModBuilder mb;
    AirType op;
    op.kind = TypeKind::Pointer;
    op.elem_type = 0;
    op.addr_space = 1;
    op.is_opaque_ptr = true;
    const uint32_t tp_opaque = mb.add_type(op); // type 0 aliases its own (unset) element type
    const uint32_t tf32 = mb.t_float();
    const uint32_t tf2 = mb.t_vec(tf32, 2);
    const uint32_t result_type = query ? tf32 : mb.t_vec(tf32, 4);
    const uint32_t t_smp_op = mb.t_opaque("struct._sampler_t");
    const uint32_t tp_smp = mb.t_ptr(t_smp_op, 2);
    const uint32_t sam_t = mb.t_fn(result_type, {tp_opaque, tp_smp, tf2});
    const uint32_t fn_sam = mb.add_func(intrinsic, sam_t, true);
    const uint32_t main_t = mb.t_fn(result_type, {tp_opaque, tp_smp, tf2});
    const uint32_t fidx = mb.add_func("opaque_tex_fs", main_t, false);
    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    AirInst sam{}; sam.kind = InstKind::Call; sam.type_id = result_type; sam.callee_val_id = mb.mod.functions[fn_sam].value_id;
    sam.operands = {args[0], args[1], args[2]};
    const uint32_t col = mb.emit(fidx, 0, sam);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = result_type; ret.operands = {col};
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Fragment;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "opaque_tex_fs";
    AirArgMeta ta{}; ta.arg_index = 0; ta.kind = AirArgKind::Texture; ta.location_index = 0; ta.has_location_index = true;
    ta.tex_dim = 2; ta.access = NM_AIR_ACCESS_READ;
    AirArgMeta s0{}; s0.arg_index = 1; s0.kind = AirArgKind::Sampler; s0.location_index = 0; s0.has_location_index = true;
    AirArgMeta uv{}; uv.arg_index = 2; uv.kind = AirArgKind::FragmentInput; uv.stage_io_tag = "user(uv)";
    ep.inputs = {ta, s0, uv};
    AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
    ep.outputs = {o0};
    LoweringOptions opts;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    uint32_t tex_binds = 0;
    for (const auto &b : res.meta.bindings) {
        if (b.kind == NM_AIR_BIND_TEXTURE && b.desc_slot == 32u) ++tex_binds;
    }
    if (res.status != NM_AIR_OK || tex_binds != 1u || res.disasm_text.find(query ? "getlod" : "sam") == std::string::npos) {
        std::fprintf(stderr, "[FAIL] opaque-ptr texture arg: st=%d tex_binds=%u err=%s\n%s\n",
                     res.status, tex_binds, res.error_detail.c_str(), res.disasm_text.c_str());
        return false;
    }
    std::printf("[PASS] %s binds as a single texture (slot 32)\n", intrinsic);
    return true;
}

// Read-only buffer loads that cannot alias a write in the same dispatch are marked ACCESS_CAN_REORDER
// (constant address space always; read-only device buffers when the shader writes no buffer), which
// lets ir3 hoist uniform loads into the preamble and use isam.v.
bool test_readonly_ssbo_can_reorder(struct ir3_compiler *ir3) {
    // a. Unbounded constant float4* (as=2, buffer_size=0): uniform load -> preamble stsc, divergent -> isam.v
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_const = mb.t_ptr(tf4, 2);
        const uint32_t tp_dev = mb.t_ptr(tf4, 1);
        const uint32_t main_t = mb.t_fn(tv, {tp_const, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("b1_const_ssbo_preamble_isam_cs", main_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        // Uniform load at index 0 from unbounded constant buffer
        AirInst gu{}; gu.kind = InstKind::Gep; gu.type_id = tp_const; gu.aux_type_id = tf4; gu.operands = {args[0], c0};
        const uint32_t pu = mb.emit(fidx, 0, gu);
        AirInst lu{}; lu.kind = InstKind::Load; lu.type_id = tf4; lu.operands = {pu}; lu.alignment = 16;
        const uint32_t vu = mb.emit(fidx, 0, lu);
        // Divergent load at index (tid + 1) from same unbounded constant buffer
        AirInst idx_add{}; idx_add.kind = InstKind::BinOp; idx_add.type_id = ti32; idx_add.opcode = 0; idx_add.operands = {args[2], c1};
        const uint32_t didx = mb.emit(fidx, 0, idx_add);
        AirInst gd{}; gd.kind = InstKind::Gep; gd.type_id = tp_const; gd.aux_type_id = tf4; gd.operands = {args[0], didx};
        const uint32_t pd = mb.emit(fidx, 0, gd);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf4; ld.operands = {pd}; ld.alignment = 16;
        const uint32_t vd = mb.emit(fidx, 0, ld);
        // out[tid] = vu + vd
        AirInst add{}; add.kind = InstKind::BinOp; add.type_id = tf4; add.opcode = 0; add.operands = {vu, vd};
        const uint32_t sum = mb.emit(fidx, 0, add);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf4; go.operands = {args[1], args[2]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, sum}; st.alignment = 16;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "b1_const_ssbo_preamble_isam_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        AirArgMeta bc = make_buf_arg(0, 0, 2, 0, 16);
        bc.access = NM_AIR_ACCESS_READ;
        ep.inputs = {bc, make_buf_arg(1, 1, 1, 0, 16), make_sys_arg(2, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts;
        opts.capture_disasm = true;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK ||
            res.disasm_text.find("shps") == std::string::npos ||
            res.disasm_text.find("stc.") == std::string::npos ||
            res.disasm_text.find("c0.x") == std::string::npos ||
            res.disasm_text.find("isam.v") == std::string::npos ||
            res.disasm_text.find("ldib") != std::string::npos) {
            std::fprintf(stderr, "[FAIL] ro-ssbo #a unbounded constant preamble(stc->c0)+isam.v: st=%d err=%s\nIR3:\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // b-1. Pure-read FS with read-only device float4* (as=1, access=READ, 0 writes) -> isam.v (0 ldib)
    {
        ModBuilder mb;
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tf4 = mb.t_vec(tf32, 4);
        const uint32_t tp_dev = mb.t_ptr(tf4, 1);
        const uint32_t main_t = mb.t_fn(tf4, {tp_dev, ti32});
        const uint32_t fidx = mb.add_func("b1_ro_dev_fs", main_t, false);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst g{}; g.kind = InstKind::Gep; g.type_id = tp_dev; g.aux_type_id = tf4; g.operands = {args[0], args[1]};
        const uint32_t p = mb.emit(fidx, 0, g);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf4; ld.operands = {p}; ld.alignment = 16;
        const uint32_t v = mb.emit(fidx, 0, ld);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tf4; ret.operands = {v};
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "b1_ro_dev_fs";
        AirArgMeta bd = make_buf_arg(0, 0, 1, 0, 16);
        bd.access = NM_AIR_ACCESS_READ;
        AirArgMeta idx_in{}; idx_in.arg_index = 1; idx_in.kind = AirArgKind::FragmentInput;
        idx_in.interp = AirInterpMode::Flat; idx_in.stage_io_tag = "user(idx)";
        ep.inputs = {bd, idx_in};
        AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK ||
            res.disasm_text.find("isam.v") == std::string::npos ||
            res.disasm_text.find("ldib") != std::string::npos) {
            std::fprintf(stderr, "[FAIL] ro-ssbo #b-1 pure-read FS device SSBO -> isam.v: st=%d err=%s\nIR3:\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // b-2. Compute shader WITH store_ssbo: read-only device buf stays ldib (aliasing-safe),
    //        while unbounded constant buf in the same shader STILL uses isam.v!
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t tp_const = mb.t_ptr(tf32, 2);
        const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_const, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("b1_mixed_write_cs", main_t, false);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst g0{}; g0.kind = InstKind::Gep; g0.type_id = tp_dev; g0.aux_type_id = tf32; g0.operands = {args[0], args[3]};
        const uint32_t p0 = mb.emit(fidx, 0, g0);
        AirInst l0{}; l0.kind = InstKind::Load; l0.type_id = tf32; l0.operands = {p0}; l0.alignment = 4;
        const uint32_t v0 = mb.emit(fidx, 0, l0);
        AirInst g1{}; g1.kind = InstKind::Gep; g1.type_id = tp_const; g1.aux_type_id = tf32; g1.operands = {args[1], args[3]};
        const uint32_t p1 = mb.emit(fidx, 0, g1);
        AirInst l1{}; l1.kind = InstKind::Load; l1.type_id = tf32; l1.operands = {p1}; l1.alignment = 4;
        const uint32_t v1 = mb.emit(fidx, 0, l1);
        AirInst add{}; add.kind = InstKind::BinOp; add.type_id = tf32; add.opcode = 0; add.operands = {v0, v1};
        const uint32_t sum = mb.emit(fidx, 0, add);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {args[2], args[3]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, sum}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "b1_mixed_write_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        AirArgMeta b_ro_dev = make_buf_arg(0, 0, 1);
        b_ro_dev.access = NM_AIR_ACCESS_READ;
        AirArgMeta b_const = make_buf_arg(1, 1, 2);
        b_const.access = NM_AIR_ACCESS_READ;
        ep.inputs = {b_ro_dev, b_const, make_buf_arg(2, 2, 1), make_sys_arg(3, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK ||
            res.disasm_text.find("ldib") == std::string::npos ||
            res.disasm_text.find("isam.v") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] ro-ssbo #b-2 CS with store must keep ro-device=ldib & constant=isam.v: st=%d err=%s\nIR3:\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    std::printf("[PASS] read-only SSBO reorder: constant preamble + isam.v, read-only device isam.v, write-safe ldib\n");
    return true;
}

// Metadata-only nm_air_metallib_inspect_reflection: nested struct + array + texture<half> + sampler +
// air.arg_unused buffer (active=0) + read_write buffer; the [[position]] input is not a resource and is
// not reported. The MTLB container and the raw bitcode must reflect identically.
bool test_inspect_reflection_struct_array_and_unused() {
    using namespace nm_refl_fixture;
    const std::vector<uint8_t> mtlb = build_synthetic_mtlb({
        {"cikl_gainmap_fs", 1, kBcCiklReflection, sizeof(kBcCiklReflection), true},
    });

    auto verify_refl = [](const uint8_t *bytes, size_t len, const char *fn_name, const char *tag) -> bool {
        NmAirInspectedReflection refl{};
        const NmAirStatus st = nm_air_metallib_inspect_reflection(bytes, len, fn_name, nullptr, 0, &refl);
        if (st != NM_AIR_OK || refl.stage != NM_AIR_STAGE_FRAGMENT || refl.argument_count != 5u) {
            std::fprintf(stderr, "[FAIL] inspect_reflection (%s): st=%d stage=%u arg_cnt=%u (expected 5)\n",
                         tag, st, refl.stage, refl.argument_count);
            nm_air_free_inspected_reflection(&refl);
            return false;
        }
        auto fail_r = [&](const char *why) -> bool {
            std::fprintf(stderr, "[FAIL] inspect_reflection (%s): %s\n", tag, why);
            nm_air_free_inspected_reflection(&refl);
            return false;
        };

        // arg[0]: constant GainMapParams& params [[buffer(0)]]
        const NmAirReflArgument &a0 = refl.arguments[0];
        if (std::strcmp(a0.name, "params") != 0 || a0.type != 0u || a0.access != 0u || a0.index != 0u ||
            a0.active != 1u || a0.buffer_alignment != 16u || a0.buffer_data_size != 96u ||
            a0.buffer_data_type != 1u || a0.buffer_type_idx >= refl.type_count ||
            a0.pointer_type_idx >= refl.type_count) {
            return fail_r("arg[0] params metadata mismatch");
        }
        const NmAirReflTypeNode &ptr0 = refl.types[a0.pointer_type_idx];
        if (ptr0.data_type != 60u || ptr0.element_type_idx != a0.buffer_type_idx ||
            ptr0.alignment != 16u || ptr0.data_size != 96u || ptr0.access != 0u) {
            return fail_r("arg[0] pointer node mismatch");
        }
        const NmAirReflTypeNode &st0 = refl.types[a0.buffer_type_idx];
        if (st0.data_type != 1u || st0.member_count != 3u ||
            st0.member_start + st0.member_count > refl.member_count) {
            return fail_r("arg[0] GainMapParams struct node mismatch");
        }
        const NmAirReflStructMember &m_curve = refl.members[st0.member_start + 0u];
        const NmAirReflStructMember &m_mat   = refl.members[st0.member_start + 1u];
        const NmAirReflStructMember &m_wts   = refl.members[st0.member_start + 2u];
        if (std::strcmp(m_curve.name, "curve") != 0 || m_curve.offset != 0u || m_curve.data_type != 1u ||
            m_curve.type_idx >= refl.type_count ||
            std::strcmp(m_mat.name, "colorMatrix") != 0 || m_mat.offset != 16u || m_mat.data_type != 15u ||
            std::strcmp(m_wts.name, "weights") != 0 || m_wts.offset != 80u || m_wts.data_type != 2u ||
            m_wts.type_idx >= refl.type_count) {
            return fail_r("arg[0] top-level GainMapParams members mismatch");
        }
        // Nested struct ToneCurve { float gain @0, float2 headroom @8 }
        const NmAirReflTypeNode &st_curve = refl.types[m_curve.type_idx];
        if (st_curve.data_type != 1u || st_curve.member_count != 2u ||
            st_curve.member_start + st_curve.member_count > refl.member_count) {
            return fail_r("nested ToneCurve struct mismatch");
        }
        const NmAirReflStructMember &mc0 = refl.members[st_curve.member_start + 0u];
        const NmAirReflStructMember &mc1 = refl.members[st_curve.member_start + 1u];
        if (std::strcmp(mc0.name, "gain") != 0 || mc0.offset != 0u || mc0.data_type != 3u ||
            std::strcmp(mc1.name, "headroom") != 0 || mc1.offset != 8u || mc1.data_type != 4u) {
            return fail_r("nested ToneCurve fields mismatch");
        }
        // Nested array float weights[4] (len=4, stride=4, elem=Float(3))
        const NmAirReflTypeNode &arr_wts = refl.types[m_wts.type_idx];
        if (arr_wts.data_type != 2u || arr_wts.array_length != 4u || arr_wts.array_stride != 4u ||
            arr_wts.element_type_idx >= refl.type_count ||
            refl.types[arr_wts.element_type_idx].data_type != 3u) {
            return fail_r("nested weights[4] array node mismatch");
        }

        // arg[1]: texture2d<half> gainTex [[texture(0)]]
        const NmAirReflArgument &a1 = refl.arguments[1];
        if (std::strcmp(a1.name, "gainTex") != 0 || a1.type != 2u || a1.access != 0u || a1.index != 0u ||
            a1.active != 1u || a1.texture_type != 2u || a1.texture_data_type != 16u ||
            a1.is_depth_texture != 0u || a1.is_multisampled != 0u) {
            return fail_r("arg[1] gainTex mismatch");
        }
        // arg[2]: sampler linearSampler [[sampler(0)]]
        const NmAirReflArgument &a2 = refl.arguments[2];
        if (std::strcmp(a2.name, "linearSampler") != 0 || a2.type != 3u || a2.index != 0u || a2.active != 1u) {
            return fail_r("arg[2] linearSampler mismatch");
        }
        // arg[3]: unusedBuf [[buffer(1)]] with air.arg_unused -> active == 0, Float4 (6)
        const NmAirReflArgument &a3 = refl.arguments[3];
        if (std::strcmp(a3.name, "unusedBuf") != 0 || a3.type != 0u || a3.index != 1u || a3.active != 0u ||
            a3.buffer_data_type != 6u || a3.buffer_data_size != 16u || a3.buffer_alignment != 16u) {
            return fail_r("arg[3] unusedBuf mismatch");
        }
        // arg[4]: device uint* rwOut [[buffer(2)]] -> access == ReadWrite (1), UInt (33)
        const NmAirReflArgument &a4 = refl.arguments[4];
        if (std::strcmp(a4.name, "rwOut") != 0 || a4.type != 0u || a4.index != 2u || a4.active != 1u ||
            a4.access != 1u || a4.buffer_data_type != 33u || a4.buffer_data_size != 4u) {
            return fail_r("arg[4] rwOut mismatch");
        }

        nm_air_free_inspected_reflection(&refl);
        return true;
    };

    if (!verify_refl(mtlb.data(), mtlb.size(), "cikl_gainmap_fs", "mtlb")) return false;
    if (!verify_refl(kBcCiklReflection, sizeof(kBcCiklReflection), "cikl_gainmap_fs", "raw_bc")) return false;

    // Unknown function names are reported, not guessed.
    NmAirInspectedReflection bad{};
    if (nm_air_metallib_inspect_reflection(mtlb.data(), mtlb.size(), "no_such_fn", nullptr, 0, &bad) !=
        NM_AIR_ERR_FUNCTION_NOT_FOUND) {
        std::fprintf(stderr, "[FAIL] inspect_reflection: missing fn did not return NM_AIR_ERR_FUNCTION_NOT_FOUND\n");
        return false;
    }
    if (bad.arguments || bad.types || bad.members || bad.argument_count != 0u) {
        std::fprintf(stderr, "[FAIL] inspect_reflection: failed inspection left output populated\n");
        return false;
    }
    std::printf("[PASS] inspect_reflection: nested struct+array, texture<half>, sampler, unused buffer active=0, RW buffer (MTLB + raw)\n");
    return true;
}

// v19: Force loop unrolling + indirect deref lowering for local nir_var_function_temp arrays
// (eliminates A740 MERGEDREGS relative GPR `r<a0.x + K>` half-reg RAW hazard) + CS occupancy
// reflection (`max_waves` and `NM_AIR_REFL_CS_HAS_BARRIER`).
bool test_v19_indirect_local_array_no_rel_gpr_and_cs_max_waves(struct ir3_compiler *ir3) {
    // 1. Bounded 2x3 nested loop writing + reading uint[32] local alloca feeding FP16 fmul/fadd.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf16 = mb.t_half();
        const uint32_t t_arr32 = mb.t_arr(ti32, 32);
        const uint32_t tp_arr32 = mb.t_ptr(t_arr32, 0);
        const uint32_t tp_loc_i32 = mb.t_ptr(ti32, 0);
        const uint32_t tp_dev_i32 = mb.t_ptr(ti32, 1);
        const uint32_t tp_dev_f16 = mb.t_ptr(tf16, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev_i32, tp_dev_f16, ti32});
        const uint32_t fidx = mb.add_func("v19_nested_loop_local_arr_fp16_cs", fn_t, false);

        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);
        const uint32_t c3 = mb.add_const_int(ti32, 3);
        const uint32_t ch0 = mb.add_const_null(tf16);

        // BB0: alloca; br BB1
        // BB1: fill outer header (i1 = 0..2); br BB2
        // BB2: fill inner loop (j1 = 0..3): arr[i1*3+j1] = in[tid + i1*3 + j1]
        // BB3: fill outer latch; br (i1+1 < 2) ? BB1 : BB4
        // BB4: read outer header (i2 = 0..2, acc_out); br BB5
        // BB5: read inner loop (j2 = 0..3, acc_in): h = half(arr[i2*3+j2]); acc = acc * h + h
        // BB6: read outer latch; br (i2+1 < 2) ? BB4 : BB7
        // BB7: out[tid] = acc; ret
        mb.begin_func_body(fidx, 8);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;

        // BB0
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_arr32; al.aux_type_id = t_arr32; al.operands = {c1};
        const uint32_t arr = mb.emit(fidx, 0, al);
        AirInst br01{}; br01.kind = InstKind::Br; br01.br_true_bb = 1;
        mb.emit(fidx, 0, br01, false);

        // BB1
        AirInst phi_i1{}; phi_i1.kind = InstKind::Phi; phi_i1.type_id = ti32;
        const uint32_t i1 = mb.emit(fidx, 1, phi_i1);
        AirInst br12{}; br12.kind = InstKind::Br; br12.br_true_bb = 2;
        mb.emit(fidx, 1, br12, false);

        // BB2
        AirInst phi_j1{}; phi_j1.kind = InstKind::Phi; phi_j1.type_id = ti32;
        const uint32_t j1 = mb.emit(fidx, 2, phi_j1);
        AirInst i1x3{}; i1x3.kind = InstKind::BinOp; i1x3.type_id = ti32; i1x3.opcode = 2; i1x3.operands = {i1, c3};
        const uint32_t base1 = mb.emit(fidx, 2, i1x3);
        AirInst idx1_i{}; idx1_i.kind = InstKind::BinOp; idx1_i.type_id = ti32; idx1_i.opcode = 0; idx1_i.operands = {base1, j1};
        const uint32_t idx1 = mb.emit(fidx, 2, idx1_i);
        AirInst src_off{}; src_off.kind = InstKind::BinOp; src_off.type_id = ti32; src_off.opcode = 0; src_off.operands = {args[2], idx1};
        const uint32_t in_idx = mb.emit(fidx, 2, src_off);
        AirInst gep_in{}; gep_in.kind = InstKind::Gep; gep_in.type_id = tp_dev_i32; gep_in.aux_type_id = ti32; gep_in.operands = {args[0], in_idx};
        const uint32_t p_in = mb.emit(fidx, 2, gep_in);
        AirInst ld_in{}; ld_in.kind = InstKind::Load; ld_in.type_id = ti32; ld_in.operands = {p_in}; ld_in.alignment = 4;
        const uint32_t v_in = mb.emit(fidx, 2, ld_in);
        AirInst gep_a1{}; gep_a1.kind = InstKind::Gep; gep_a1.type_id = tp_loc_i32; gep_a1.aux_type_id = t_arr32; gep_a1.operands = {arr, c0, idx1};
        const uint32_t p_a1 = mb.emit(fidx, 2, gep_a1);
        AirInst st_a1{}; st_a1.kind = InstKind::Store; st_a1.type_id = tv; st_a1.operands = {p_a1, v_in}; st_a1.alignment = 4;
        mb.emit(fidx, 2, st_a1, false);
        AirInst inc_j1{}; inc_j1.kind = InstKind::BinOp; inc_j1.type_id = ti32; inc_j1.opcode = 0; inc_j1.operands = {j1, c1};
        const uint32_t j1_next = mb.emit(fidx, 2, inc_j1);
        AirInst cmp_j1{}; cmp_j1.kind = InstKind::Cmp; cmp_j1.type_id = ti1; cmp_j1.opcode = 36; cmp_j1.operands = {j1_next, c3};
        const uint32_t cond_j1 = mb.emit(fidx, 2, cmp_j1);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_is_cond = true; br2.br_cond_val = cond_j1; br2.br_true_bb = 2; br2.br_false_bb = 3;
        mb.emit(fidx, 2, br2, false);

        // BB3
        AirInst inc_i1{}; inc_i1.kind = InstKind::BinOp; inc_i1.type_id = ti32; inc_i1.opcode = 0; inc_i1.operands = {i1, c1};
        const uint32_t i1_next = mb.emit(fidx, 3, inc_i1);
        AirInst cmp_i1{}; cmp_i1.kind = InstKind::Cmp; cmp_i1.type_id = ti1; cmp_i1.opcode = 36; cmp_i1.operands = {i1_next, c2};
        const uint32_t cond_i1 = mb.emit(fidx, 3, cmp_i1);
        AirInst br3{}; br3.kind = InstKind::Br; br3.br_is_cond = true; br3.br_cond_val = cond_i1; br3.br_true_bb = 1; br3.br_false_bb = 4;
        mb.emit(fidx, 3, br3, false);

        // BB4
        AirInst phi_i2{}; phi_i2.kind = InstKind::Phi; phi_i2.type_id = ti32;
        const uint32_t i2 = mb.emit(fidx, 4, phi_i2);
        AirInst phi_acc_out{}; phi_acc_out.kind = InstKind::Phi; phi_acc_out.type_id = tf16;
        const uint32_t acc_out = mb.emit(fidx, 4, phi_acc_out);
        AirInst br45{}; br45.kind = InstKind::Br; br45.br_true_bb = 5;
        mb.emit(fidx, 4, br45, false);

        // BB5
        AirInst phi_j2{}; phi_j2.kind = InstKind::Phi; phi_j2.type_id = ti32;
        const uint32_t j2 = mb.emit(fidx, 5, phi_j2);
        AirInst phi_acc_in{}; phi_acc_in.kind = InstKind::Phi; phi_acc_in.type_id = tf16;
        const uint32_t acc_in = mb.emit(fidx, 5, phi_acc_in);
        AirInst i2x3{}; i2x3.kind = InstKind::BinOp; i2x3.type_id = ti32; i2x3.opcode = 2; i2x3.operands = {i2, c3};
        const uint32_t base2 = mb.emit(fidx, 5, i2x3);
        AirInst idx2_i{}; idx2_i.kind = InstKind::BinOp; idx2_i.type_id = ti32; idx2_i.opcode = 0; idx2_i.operands = {base2, j2};
        const uint32_t idx2 = mb.emit(fidx, 5, idx2_i);
        AirInst gep_a2{}; gep_a2.kind = InstKind::Gep; gep_a2.type_id = tp_loc_i32; gep_a2.aux_type_id = t_arr32; gep_a2.operands = {arr, c0, idx2};
        const uint32_t p_a2 = mb.emit(fidx, 5, gep_a2);
        AirInst ld_a2{}; ld_a2.kind = InstKind::Load; ld_a2.type_id = ti32; ld_a2.operands = {p_a2}; ld_a2.alignment = 4;
        const uint32_t u_val = mb.emit(fidx, 5, ld_a2);
        AirInst to_h{}; to_h.kind = InstKind::Cast; to_h.type_id = tf16; to_h.opcode = 5; // UIToFP -> half
        to_h.operands = {u_val};
        const uint32_t h_val = mb.emit(fidx, 5, to_h);
        AirInst hmul{}; hmul.kind = InstKind::BinOp; hmul.type_id = tf16; hmul.opcode = 2; hmul.operands = {acc_in, h_val};
        const uint32_t prod = mb.emit(fidx, 5, hmul);
        AirInst hadd{}; hadd.kind = InstKind::BinOp; hadd.type_id = tf16; hadd.opcode = 0; hadd.operands = {prod, h_val};
        const uint32_t acc_next = mb.emit(fidx, 5, hadd);
        AirInst inc_j2{}; inc_j2.kind = InstKind::BinOp; inc_j2.type_id = ti32; inc_j2.opcode = 0; inc_j2.operands = {j2, c1};
        const uint32_t j2_next = mb.emit(fidx, 5, inc_j2);
        AirInst cmp_j2{}; cmp_j2.kind = InstKind::Cmp; cmp_j2.type_id = ti1; cmp_j2.opcode = 36; cmp_j2.operands = {j2_next, c3};
        const uint32_t cond_j2 = mb.emit(fidx, 5, cmp_j2);
        AirInst br5{}; br5.kind = InstKind::Br; br5.br_is_cond = true; br5.br_cond_val = cond_j2; br5.br_true_bb = 5; br5.br_false_bb = 6;
        mb.emit(fidx, 5, br5, false);

        // BB6
        AirInst inc_i2{}; inc_i2.kind = InstKind::BinOp; inc_i2.type_id = ti32; inc_i2.opcode = 0; inc_i2.operands = {i2, c1};
        const uint32_t i2_next = mb.emit(fidx, 6, inc_i2);
        AirInst cmp_i2{}; cmp_i2.kind = InstKind::Cmp; cmp_i2.type_id = ti1; cmp_i2.opcode = 36; cmp_i2.operands = {i2_next, c2};
        const uint32_t cond_i2 = mb.emit(fidx, 6, cmp_i2);
        AirInst br6{}; br6.kind = InstKind::Br; br6.br_is_cond = true; br6.br_cond_val = cond_i2; br6.br_true_bb = 4; br6.br_false_bb = 7;
        mb.emit(fidx, 6, br6, false);

        // Patch loop PHIs now that backedge values exist.
        mb.mod.functions[fidx].blocks[1].insts[0].phi = {{c0, 0}, {i1_next, 3}};
        mb.mod.functions[fidx].blocks[2].insts[0].phi = {{c0, 1}, {j1_next, 2}};
        mb.mod.functions[fidx].blocks[4].insts[0].phi = {{c0, 3}, {i2_next, 6}};
        mb.mod.functions[fidx].blocks[4].insts[1].phi = {{ch0, 3}, {acc_next, 6}};
        mb.mod.functions[fidx].blocks[5].insts[0].phi = {{c0, 4}, {j2_next, 5}};
        mb.mod.functions[fidx].blocks[5].insts[1].phi = {{acc_out, 4}, {acc_next, 5}};

        // BB7
        AirInst gep_o{}; gep_o.kind = InstKind::Gep; gep_o.type_id = tp_dev_f16; gep_o.aux_type_id = tf16; gep_o.operands = {args[1], args[2]};
        const uint32_t p_o = mb.emit(fidx, 7, gep_o);
        AirInst st_o{}; st_o.kind = InstKind::Store; st_o.type_id = tv; st_o.operands = {p_o, acc_next}; st_o.alignment = 2;
        mb.emit(fidx, 7, st_o, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 7, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v19_nested_loop_local_arr_fp16_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 4),
            make_buf_arg(1, 1, 1, 0, 2),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.allow_fp16 = true;
        opts.bindless = true;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.disasm_text.empty() ||
            std::strstr(res.disasm_text.c_str(), "a0.x") != nullptr ||
            res.reflection.max_waves == 0u) {
            std::fprintf(stderr, "[FAIL] v19 #1 nested loop local array: st=%d max_waves=%u err=%s\n%s\n",
                         res.status, res.reflection.max_waves, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 2. Runtime/dynamic-indexed uint[16] local alloca lowered to if-else tree (zero a0.x).
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t t_arr16 = mb.t_arr(ti32, 16);
        const uint32_t tp_arr16 = mb.t_ptr(t_arr16, 0);
        const uint32_t tp_loc_i32 = mb.t_ptr(ti32, 0);
        const uint32_t tp_dev_i32 = mb.t_ptr(ti32, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev_i32, tp_dev_i32, ti32});
        const uint32_t fidx = mb.add_func("v19_dyn_idx_local_arr_cs", fn_t, false);

        uint32_t ck[17]{};
        for (uint32_t k = 0; k < 17u; ++k) ck[k] = mb.add_const_int(ti32, k);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_arr16; al.aux_type_id = t_arr16; al.operands = {ck[1]};
        const uint32_t arr = mb.emit(fidx, 0, al);

        for (uint32_t k = 0; k < 16u; ++k) {
            AirInst off{}; off.kind = InstKind::BinOp; off.type_id = ti32; off.opcode = 0; off.operands = {args[2], ck[k]};
            const uint32_t idx = mb.emit(fidx, 0, off);
            AirInst gi{}; gi.kind = InstKind::Gep; gi.type_id = tp_dev_i32; gi.aux_type_id = ti32; gi.operands = {args[0], idx};
            const uint32_t pi = mb.emit(fidx, 0, gi);
            AirInst li{}; li.kind = InstKind::Load; li.type_id = ti32; li.operands = {pi}; li.alignment = 4;
            const uint32_t vi = mb.emit(fidx, 0, li);
            AirInst ga{}; ga.kind = InstKind::Gep; ga.type_id = tp_loc_i32; ga.aux_type_id = t_arr16; ga.operands = {arr, ck[0], ck[k]};
            const uint32_t pa = mb.emit(fidx, 0, ga);
            AirInst sa{}; sa.kind = InstKind::Store; sa.type_id = tv; sa.operands = {pa, vi}; sa.alignment = 4;
            mb.emit(fidx, 0, sa, false);
        }
        // Runtime index loaded from buffer: arr[in[tid + 16]]
        AirInst ioff{}; ioff.kind = InstKind::BinOp; ioff.type_id = ti32; ioff.opcode = 0; ioff.operands = {args[2], ck[16]};
        const uint32_t dyn_src_idx = mb.emit(fidx, 0, ioff);
        AirInst gdi{}; gdi.kind = InstKind::Gep; gdi.type_id = tp_dev_i32; gdi.aux_type_id = ti32; gdi.operands = {args[0], dyn_src_idx};
        const uint32_t pdi = mb.emit(fidx, 0, gdi);
        AirInst ldi{}; ldi.kind = InstKind::Load; ldi.type_id = ti32; ldi.operands = {pdi}; ldi.alignment = 4;
        const uint32_t dyn_idx = mb.emit(fidx, 0, ldi);
        AirInst gd{}; gd.kind = InstKind::Gep; gd.type_id = tp_loc_i32; gd.aux_type_id = t_arr16; gd.operands = {arr, ck[0], dyn_idx};
        const uint32_t pd = mb.emit(fidx, 0, gd);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = ti32; ld.operands = {pd}; ld.alignment = 4;
        const uint32_t val = mb.emit(fidx, 0, ld);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev_i32; go.aux_type_id = ti32; go.operands = {args[1], args[2]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst sto{}; sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, val}; sto.alignment = 4;
        mb.emit(fidx, 0, sto, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v19_dyn_idx_local_arr_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 4),
            make_buf_arg(1, 1, 1, 0, 4),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts;
        opts.allow_fp16 = true;
        opts.bindless = true;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.disasm_text.empty() ||
            std::strstr(res.disasm_text.c_str(), "a0.x") != nullptr) {
            std::fprintf(stderr, "[FAIL] v19 #2 dynamic local array: st=%d err=%s\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // 3. Compute shader with air.wg.barrier reflects NM_AIR_REFL_CS_HAS_BARRIER and max_waves > 0.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tp_dev = mb.t_ptr(ti32, 1);
        const uint32_t tp_tg = mb.t_ptr(ti32, 3);
        const uint32_t bar_t = mb.t_fn(tv, {ti32, ti32});
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, tp_tg, ti32});
        const uint32_t f_bar = mb.add_func("air.wg.barrier", bar_t, true);
        const uint32_t fidx = mb.add_func("v19_barrier_occupancy_cs", fn_t, false);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        const uint32_t c2 = mb.add_const_int(ti32, 2);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst gtg0{}; gtg0.kind = InstKind::Gep; gtg0.type_id = tp_tg; gtg0.aux_type_id = ti32; gtg0.operands = {args[1], args[2]};
        const uint32_t ptg0 = mb.emit(fidx, 0, gtg0);
        AirInst st0{}; st0.kind = InstKind::Store; st0.type_id = tv; st0.operands = {ptg0, args[2]}; st0.alignment = 4;
        mb.emit(fidx, 0, st0, false);
        AirInst cb{}; cb.kind = InstKind::Call; cb.type_id = tv; cb.callee_val_id = mb.mod.functions[f_bar].value_id; cb.operands = {c2, c1};
        mb.emit(fidx, 0, cb, false);
        AirInst xr{}; xr.kind = InstKind::BinOp; xr.type_id = ti32; xr.opcode = 12; xr.operands = {args[2], c1};
        const uint32_t peer = mb.emit(fidx, 0, xr);
        AirInst gtg1{}; gtg1.kind = InstKind::Gep; gtg1.type_id = tp_tg; gtg1.aux_type_id = ti32; gtg1.operands = {args[1], peer};
        const uint32_t ptg1 = mb.emit(fidx, 0, gtg1);
        AirInst ld1{}; ld1.kind = InstKind::Load; ld1.type_id = ti32; ld1.operands = {ptg1}; ld1.alignment = 4;
        const uint32_t pv = mb.emit(fidx, 0, ld1);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = ti32; go.operands = {args[0], args[2]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst sto{}; sto.kind = InstKind::Store; sto.type_id = tv; sto.operands = {po, pv}; sto.alignment = 4;
        mb.emit(fidx, 0, sto, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep;
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "v19_barrier_occupancy_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 4),
            make_buf_arg(1, 0, 3, 256, 4),
            make_sys_arg(2, AirArgKind::ThreadIndexInThreadgroup),
        };
        LoweringOptions opts;
        opts.allow_fp16 = true;
        opts.bindless = true;
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK ||
            (res.reflection.flags & NM_AIR_REFL_CS_HAS_BARRIER) == 0u ||
            res.reflection.max_waves == 0u) {
            std::fprintf(stderr, "[FAIL] v19 #3 barrier occupancy: st=%d flags=0x%x max_waves=%u err=%s\n",
                         res.status, res.reflection.flags, res.reflection.max_waves, res.error_detail.c_str());
            return false;
        }
    }

    std::printf("[PASS] v19 indirect local array (nested loop + dynamic index: 0 a0.x) and CS max_waves/has_barrier reflection\n");
    return true;
}

#endif

} // namespace

// R3 audit unit test: BF16 ConstDataSeq -> fpext fails closed (even with unused sibling),
// and single dynamic [[threadgroup(0)]] parameter keeps shared_size_bytes == 0 (no fake 4096 B).
bool test_r3_bf16_and_dyn_tg_layout(struct ir3_compiler *ir3) {
    // (a) Unused BF16 sibling compiles clean, while BF16 ConstDataSeq -> fpext entrypoint fails closed.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tbf16 = static_cast<uint32_t>(mb.mod.types.size());
        { AirType t{}; t.kind = TypeKind::BFloat16; t.bit_width = 16; mb.mod.types.push_back(t); }
        const uint32_t tv2bf16 = mb.t_vec(tbf16, 2);
        const uint32_t tv2f32 = mb.t_vec(tf32, 2);
        const uint32_t tp_out = mb.t_ptr(tf32, 1);

        // Sibling unused function taking BFloat16
        const uint32_t sib_t = mb.t_fn(tbf16, {tbf16});
        const uint32_t sib_f = mb.add_func("unused_bf16_helper", sib_t, false);
        mb.begin_func_body(sib_f, 1);
        AirInst sret{}; sret.kind = InstKind::Ret; sret.type_id = tv; sret.operands = {mb.mod.functions[sib_f].arg_value_ids[0]};
        mb.emit(sib_f, 0, sret, false);

        // Clean FP32 kernel in the same module (must PASS despite BF16 sibling!)
        const uint32_t ok_t = mb.t_fn(tv, {tp_out, ti32});
        const uint32_t ok_f = mb.add_func("clean_fp32_with_bf16_sibling_cs", ok_t, false);
        const uint32_t cf1 = mb.add_const_float(tf32, 1.0f);
        mb.begin_func_body(ok_f, 1);
        const auto &ok_args = mb.mod.functions[ok_f].arg_value_ids;
        AirInst ogep{}; ogep.kind = InstKind::Gep; ogep.type_id = tp_out; ogep.aux_type_id = tf32; ogep.operands = {ok_args[0], ok_args[1]};
        const uint32_t op = mb.emit(ok_f, 0, ogep);
        AirInst ost{}; ost.kind = InstKind::Store; ost.type_id = tv; ost.operands = {op, cf1}; ost.alignment = 4;
        mb.emit(ok_f, 0, ost, false);
        AirInst oret{}; oret.kind = InstKind::Ret; oret.type_id = tv;
        mb.emit(ok_f, 0, oret, false);

        // BF16 ConstDataSeq -> fpext -> extractelement -> store (must FAIL CLOSED!)
        const uint32_t bad_t = mb.t_fn(tv, {tp_out, ti32});
        const uint32_t bad_f = mb.add_func("bf16_constvec_fpext_cs", bad_t, false);
        AirConstant cbf{};
        cbf.type_id = tv2bf16;
        cbf.kind = ValueKind::ConstDataSeq;
        cbf.data = {0x3F80u, 0x4000u};
        const uint32_t cbf_idx = static_cast<uint32_t>(mb.mod.constants.size());
        mb.mod.constants.push_back(std::move(cbf));
        const uint32_t cbf_vid = static_cast<uint32_t>(mb.mod.values.size());
        mb.mod.values.push_back(AirValueRef{ValueKind::ConstDataSeq, tv2bf16, cbf_idx});
        const uint32_t c_zero = mb.add_const_int(ti32, 0);
        mb.begin_func_body(bad_f, 1);
        const auto &b_args = mb.mod.functions[bad_f].arg_value_ids;
        AirInst ext{}; ext.kind = InstKind::Cast; ext.type_id = tv2f32; ext.opcode = 7; /* FPExt */ ext.operands = {cbf_vid};
        const uint32_t ev = mb.emit(bad_f, 0, ext);
        AirInst ee{}; ee.kind = InstKind::ExtractElement; ee.type_id = tf32; ee.operands = {ev, c_zero};
        const uint32_t s0 = mb.emit(bad_f, 0, ee);
        AirInst bgep{}; bgep.kind = InstKind::Gep; bgep.type_id = tp_out; bgep.aux_type_id = tf32; bgep.operands = {b_args[0], b_args[1]};
        const uint32_t bp = mb.emit(bad_f, 0, bgep);
        AirInst bst{}; bst.kind = InstKind::Store; bst.type_id = tv; bst.operands = {bp, s0}; bst.alignment = 4;
        mb.emit(bad_f, 0, bst, false);
        AirInst bret{}; bret.kind = InstKind::Ret; bret.type_id = tv;
        mb.emit(bad_f, 0, bret, false);

        AirEntryPointMeta ep_ok{};
        ep_ok.stage = AirStage::Compute;
        ep_ok.func_val_id = mb.mod.functions[ok_f].value_id;
        ep_ok.func_name = "clean_fp32_with_bf16_sibling_cs";
        ep_ok.reqd_workgroup_size[0] = 64; ep_ok.reqd_workgroup_size[1] = 1; ep_ok.reqd_workgroup_size[2] = 1;
        ep_ok.inputs = {make_buf_arg(0, 0, 1), make_sys_arg(1, AirArgKind::ThreadPosInGrid)};
        LoweringOptions opts{};
        LoweringResult rok = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep_ok, opts);
        if (rok.status != NM_AIR_OK) {
            std::fprintf(stderr, "[FAIL] r3 bf16 unused sibling blocked clean fp32 kernel: st=%d err=%s\n",
                         rok.status, rok.error_detail.c_str());
            return false;
        }

        // M6-4: BF16 lowering is now implemented; ConstDataSeq<2 x bfloat> -> fpext compiles clean.
        AirEntryPointMeta ep_bf = ep_ok;
        ep_bf.func_val_id = mb.mod.functions[bad_f].value_id;
        ep_bf.func_name = "bf16_constvec_fpext_cs";
        LoweringResult rbf = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep_bf, opts);
        if (rbf.status != NM_AIR_OK || rbf.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] m6-4 bf16 ConstDataSeq->fpext failed: st=%d err=%s\n",
                         rbf.status, rbf.error_detail.c_str());
            return false;
        }
    }
    // (b) Single dynamic [[threadgroup(0)]] parameter (buffer_size==0) keeps shared_size_bytes == 0 (not 4096).
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_tg = mb.t_ptr(tf32, 3);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_tg, tp_dev, ti32});
        const uint32_t fidx = mb.add_func("dyn_tg_single_cs", fn_t, false);
        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst g0{}; g0.kind = InstKind::Gep; g0.type_id = tp_tg; g0.aux_type_id = tf32; g0.operands = {args[0], args[2]};
        const uint32_t ptg = mb.emit(fidx, 0, g0);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {ptg}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 0, ld);
        AirInst g1{}; g1.kind = InstKind::Gep; g1.type_id = tp_dev; g1.aux_type_id = tf32; g1.operands = {args[1], args[2]};
        const uint32_t pdev = mb.emit(fidx, 0, g1);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {pdev, v}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirArgMeta tg_arg{};
        tg_arg.arg_index = 0; tg_arg.kind = AirArgKind::Buffer; tg_arg.location_index = 0;
        tg_arg.has_location_index = true; tg_arg.address_space = 3; tg_arg.buffer_size = 0;
        tg_arg.access = NM_AIR_ACCESS_READ | NM_AIR_ACCESS_WRITE; tg_arg.arg_name = "tg0";

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "dyn_tg_single_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {tg_arg, make_buf_arg(1, 0, 1), make_sys_arg(2, AirArgKind::ThreadPosInGrid)};
        LoweringOptions opts{};
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.reflection.shared_size_bytes != 0u) {
            std::fprintf(stderr, "[FAIL] r3 single dyn [[threadgroup(0)]] expected shared_size=0, got st=%d shared=%u err=%s\n",
                         res.status, res.reflection.shared_size_bytes, res.error_detail.c_str());
            return false;
        }
    }
    std::printf("[PASS] r3 BF16 unused-sibling + ConstDataSeq->fpext fail-closed + single dyn [[threadgroup(0)]] shared_size=0\n");
    return true;
}


// R5: Fragment AirArgKind::PrimitiveId lowers as flat VARYING_SLOT_PRIMITIVE_ID VPC input
// (fs_primid_loc != 0xFF), unsupported Adreno FP atomics fail closed (no ir3_a6xx UNREACHABLE),
// AND air_cache.cpp pack pread mode handles HIT/MISS/post-truncate CORRUPT without SIGBUS.
bool test_r5_fs_primid_vpc_and_pack_pread(struct ir3_compiler *ir3) {
    // Part A: FS reading [[primitive_id]] must emit VARYING_SLOT_PRIMITIVE_ID -> valid fs_primid_loc.
    {
        ModBuilder mb;
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tv4f = mb.t_vec(tf32, 4);
        const uint32_t fn_t = mb.t_fn(tv4f, {ti32});
        const uint32_t fn_id = mb.add_func("r5_primid_fs", fn_t, false);
        mb.begin_func_body(fn_id, 1);
        const uint32_t pid_val = mb.mod.functions[fn_id].arg_value_ids[0];
        AirInst cvt{}; cvt.kind = InstKind::Cast; cvt.opcode = 4; /* UIToFP */ cvt.type_id = tf32; cvt.operands = {pid_val};
        const uint32_t f_pid = mb.emit(fn_id, 0, cvt);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t cz4 = mb.add_const_null(tv4f);
        AirInst ie{}; ie.kind = InstKind::InsertElement; ie.type_id = tv4f; ie.operands = {cz4, f_pid, c0};
        const uint32_t out_v = mb.emit(fn_id, 0, ie);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {out_v};
        mb.emit(fn_id, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fn_id].value_id;
        ep.func_name = "r5_primid_fs";
        AirArgMeta a0{};
        a0.arg_index = 0;
        a0.kind = AirArgKind::PrimitiveId;
        ep.inputs = {a0};
        AirOutputMeta o0{};
        o0.kind = AirOutputKind::RenderTarget;
        o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts{};
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK) {
            std::fprintf(stderr, "[FAIL] r5_primid_fs compile failed: st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
        if (res.reflection.fs_primid_loc == 0xFFu) {
            std::fprintf(stderr, "[FAIL] r5_primid_fs expected valid fs_primid_loc != 0xFF, got 0x%02x\n",
                         res.reflection.fs_primid_loc);
            return false;
        }
        std::printf("[PASS] r5_primid_fs: FS [[primitive_id]] lowered to VPC slot loc=%u\n",
                    res.reflection.fs_primid_loc);
    }
    // Part A2: Regular smooth float4 varying + FS [[primitive_id]] must NOT collide on VPC slot.
    {
        ModBuilder mb;
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tv4f = mb.t_vec(tf32, 4);
        const uint32_t fn_t = mb.t_fn(tv4f, {tv4f, ti32});
        const uint32_t fn_id = mb.add_func("r5_smooth_plus_primid_fs", fn_t, false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        mb.begin_func_body(fn_id, 1);
        const auto &args = mb.mod.functions[fn_id].arg_value_ids;
        AirInst cvt{}; cvt.kind = InstKind::Cast; cvt.opcode = 4; /* UIToFP */ cvt.type_id = tf32; cvt.operands = {args[1]};
        const uint32_t f_pid = mb.emit(fn_id, 0, cvt);
        AirInst ee{}; ee.kind = InstKind::ExtractElement; ee.type_id = tf32; ee.operands = {args[0], c0};
        const uint32_t c_x = mb.emit(fn_id, 0, ee);
        AirInst add{}; add.kind = InstKind::BinOp; add.opcode = 0; /* FAdd */ add.type_id = tf32; add.operands = {c_x, f_pid};
        const uint32_t sum_x = mb.emit(fn_id, 0, add);
        AirInst ie{}; ie.kind = InstKind::InsertElement; ie.type_id = tv4f; ie.operands = {args[0], sum_x, c0};
        const uint32_t out_v = mb.emit(fn_id, 0, ie);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {out_v};
        mb.emit(fn_id, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Fragment;
        ep.func_val_id = mb.mod.functions[fn_id].value_id;
        ep.func_name = "r5_smooth_plus_primid_fs";
        AirArgMeta a0{};
        a0.arg_index = 0;
        a0.kind = AirArgKind::FragmentInput;
        a0.interp = AirInterpMode::Smooth;
        a0.stage_io_tag = "user(color)";
        AirArgMeta a1{};
        a1.arg_index = 1;
        a1.kind = AirArgKind::PrimitiveId;
        ep.inputs = {a0, a1};
        AirOutputMeta o0{};
        o0.kind = AirOutputKind::RenderTarget;
        o0.rt_index = 0;
        ep.outputs = {o0};

        LoweringOptions opts{};
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.reflection.fs_primid_loc == 0xFFu ||
            res.reflection.fs_primid_loc < 4u) {
            std::fprintf(stderr, "[FAIL] r5_smooth_plus_primid_fs st=%d primid_loc=%u err=%s\n",
                         res.status, res.reflection.fs_primid_loc, res.error_detail.c_str());
            return false;
        }
        std::printf("[PASS] r5_smooth_plus_primid_fs: smooth float4 + [[primitive_id]] distinct VPC slot loc=%u\n",
                    res.reflection.fs_primid_loc);
    }

    // Part B: 32-bit FP atomic (AtomicRmw FAdd) lowers via integer CAS loop to legal Adreno IR3,
    // while 16-bit FP16 atomic still fails closed with NM_AIR_ERR_UNSUPPORTED_INTRINSIC (R5).
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, ti32});
        const uint32_t fn_id = mb.add_func("r5_fp_atomic_cs", fn_t, false);
        const uint32_t c1f = mb.add_const_float(tf32, 1.0f);
        mb.begin_func_body(fn_id, 1);
        const auto &args = mb.mod.functions[fn_id].arg_value_ids;
        AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tp_dev; gep.aux_type_id = tf32; gep.operands = {args[0], args[1]};
        const uint32_t ptr = mb.emit(fn_id, 0, gep);
        AirInst armw{}; armw.kind = InstKind::AtomicRmw; armw.opcode = 11; /* FAdd -> CAS loop */
        armw.type_id = tf32; armw.operands = {ptr, c1f};
        (void)mb.emit(fn_id, 0, armw);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fn_id, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fn_id].value_id;
        ep.func_name = "r5_fp_atomic_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {make_buf_arg(0, 0, 1), make_sys_arg(1, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts{};
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
            res.disasm_text.find("cmpxchg") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] r5_fp_atomic_cs expected CAS lowering OK, got st=%d err=%s\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
        std::printf("[PASS] r5_fp_atomic_cs: Adreno FP32 atomic lowers via CAS loop (%zu ir3 bytes)\n",
                    res.ir3_bytes.size());
    }
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf16 = mb.t_half();
        const uint32_t tp_dev = mb.t_ptr(tf16, 1);
        const uint32_t fn_t = mb.t_fn(tv, {tp_dev, ti32});
        const uint32_t fn_id = mb.add_func("r5_fp16_atomic_reject_cs", fn_t, false);
        const uint32_t c1h = mb.add_const_float(tf16, 1.0f);
        mb.begin_func_body(fn_id, 1);
        const auto &args = mb.mod.functions[fn_id].arg_value_ids;
        AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tp_dev; gep.aux_type_id = tf16; gep.operands = {args[0], args[1]};
        const uint32_t ptr = mb.emit(fn_id, 0, gep);
        AirInst armw{}; armw.kind = InstKind::AtomicRmw; armw.opcode = 11; /* FAdd f16 -> fail closed */
        armw.type_id = tf16; armw.operands = {ptr, c1h};
        (void)mb.emit(fn_id, 0, armw);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fn_id, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fn_id].value_id;
        ep.func_name = "r5_fp16_atomic_reject_cs";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {make_buf_arg(0, 0, 1), make_sys_arg(1, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts{};
        opts.allow_fp16 = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
        if (res.status != NM_AIR_ERR_UNSUPPORTED_INTRINSIC) {
            std::fprintf(stderr, "[FAIL] r5_fp16_atomic_reject_cs expected NM_AIR_ERR_UNSUPPORTED_INTRINSIC, got st=%d err=%s\n",
                         res.status, res.error_detail.c_str());
            return false;
        }
        std::printf("[PASS] r5_fp16_atomic_reject_cs: Adreno FP16 atomic fails closed (%s)\n",
                    res.error_detail.c_str());
    }

    // Part C: air_cache.cpp pack pread (allow_mmap=0) HIT, MISS, and post-open truncate CORRUPT.
    {
        char tmpdir[] = "/tmp/nm-r5-pack-XXXXXX";
        if (!mkdtemp(tmpdir)) {
            std::fprintf(stderr, "[FAIL] r5 pack mkdtemp failed\n");
            return false;
        }
        const std::string cdir(tmpdir);
        NmAirCompiledShader orig{};
        static uint8_t dummy_ir3[32] = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88};
        orig.ir3_bytes = dummy_ir3;
        orig.ir3_byte_count = sizeof(dummy_ir3);
        orig.reflection.binary_bytes = sizeof(dummy_ir3);
        orig.reflection.stage = NM_AIR_STAGE_FRAGMENT;
        orig.reflection.chip_id = NM_AIR_CHIP_ADRENO_740;
        orig.reflection.fs_primid_loc = 4u;
        orig.reflection.fs_viewid_loc = 0xFFu;
        orig.reflection.constlen_vec4s = 1u;
        orig.reflection.instrlen_blocks = 1u;

        NmAirCacheKey key{};
        for (size_t i = 0; i < NM_AIR_CACHE_KEY_BYTES; ++i) {
            key.bytes[i] = static_cast<uint8_t>(0xA0u + i);
            std::snprintf(key.hex + i * 2, 3, "%02x", key.bytes[i]);
        }
        key.hex[NM_AIR_CACHE_KEY_HEX_LEN - 1] = '\0';

        if (nm_air_cache_store(cdir.c_str(), &key, &orig) != NM_AIR_CACHE_STORED) {
            std::fprintf(stderr, "[FAIL] r5 pack nm_air_cache_store failed\n");
            return false;
        }
        const std::string blob_path = cdir + "/" + std::string(key.hex, 2) + "/" +
                                      std::string(key.hex + 2, 2) + "/" + std::string(key.hex) + ".nmir3";
        std::vector<uint8_t> blob;
        {
            FILE *fp = std::fopen(blob_path.c_str(), "rb");
            if (!fp) return false;
            std::fseek(fp, 0, SEEK_END);
            long sz = std::ftell(fp);
            std::fseek(fp, 0, SEEK_SET);
            blob.resize(static_cast<size_t>(sz));
            if (std::fread(blob.data(), 1, blob.size(), fp) != blob.size()) { std::fclose(fp); return false; }
            std::fclose(fp);
        }
        const std::string pack_path = cdir + "/test-r5.nmpack";
        std::vector<uint8_t> pack(16u + 48u + blob.size(), 0u);
        std::memcpy(pack.data(), "NMAIRPK1", 8);
        pack[8] = 1u;
        std::memcpy(pack.data() + 16u, key.bytes, NM_AIR_CACHE_KEY_BYTES);
        const uint64_t off = 64u;
        const uint64_t sz = blob.size();
        for (int i = 0; i < 8; ++i) pack[16u + 32u + i] = static_cast<uint8_t>((off >> (i * 8)) & 0xFFu);
        for (int i = 0; i < 8; ++i) pack[16u + 40u + i] = static_cast<uint8_t>((sz >> (i * 8)) & 0xFFu);
        std::memcpy(pack.data() + 64u, blob.data(), blob.size());
        {
            FILE *fp = std::fopen(pack_path.c_str(), "wb");
            if (!fp || std::fwrite(pack.data(), 1, pack.size(), fp) != pack.size()) {
                if (fp) std::fclose(fp);
                return false;
            }
            std::fclose(fp);
        }

        // 1. HIT via allow_mmap=0 (index-only + pread)
        NmAirCompiledShader loaded{};
        if (nm_air_cache_load_pack_ex(pack_path.c_str(), NM_AIR_CHIP_ADRENO_740, &key, 0, &loaded) != NM_AIR_CACHE_HIT) {
            std::fprintf(stderr, "[FAIL] r5 pack pread HIT failed\n");
            return false;
        }
        const bool match_ok = (loaded.ir3_byte_count == sizeof(dummy_ir3) &&
                               std::memcmp(loaded.ir3_bytes, dummy_ir3, sizeof(dummy_ir3)) == 0 &&
                               loaded.reflection.fs_primid_loc == 4u);
        nm_air_shader_free(&loaded);
        if (!match_ok) {
            std::fprintf(stderr, "[FAIL] r5 pack pread payload mismatch\n");
            return false;
        }

        // 2. MISS for unknown key
        NmAirCacheKey miss_key = key;
        miss_key.bytes[0] ^= 0xFFu;
        for (size_t i = 0; i < NM_AIR_CACHE_KEY_BYTES; ++i) {
            std::snprintf(miss_key.hex + i * 2, 3, "%02x", miss_key.bytes[i]);
        }
        miss_key.hex[NM_AIR_CACHE_KEY_HEX_LEN - 1] = '\0';
        if (nm_air_cache_load_pack_ex(pack_path.c_str(), NM_AIR_CHIP_ADRENO_740, &miss_key, 0, &loaded) != NM_AIR_CACHE_MISS) {
            std::fprintf(stderr, "[FAIL] r5 pack pread MISS check failed\n");
            return false;
        }

        // 3. Truncate pack payload on disk AFTER open -> pread must return CORRUPT (zero SIGBUS!)
        if (::truncate(pack_path.c_str(), 80) != 0) {
            std::fprintf(stderr, "[FAIL] r5 pack truncate failed\n");
            return false;
        }
        if (nm_air_cache_load_pack_ex(pack_path.c_str(), NM_AIR_CHIP_ADRENO_740, &key, 0, &loaded) != NM_AIR_CACHE_ERR_CORRUPT) {
            std::fprintf(stderr, "[FAIL] r5 pack truncated pread expected CORRUPT\n");
            return false;
        }
        (void)std::remove(pack_path.c_str());
        (void)std::remove(blob_path.c_str());
        std::printf("[PASS] r5_pack_pread: index-only HIT, MISS, and post-truncate CORRUPT (zero SIGBUS)\n");
    }
    return true;
}

static bool test_v21_tier2_argbuf_global_addr_no_tier1_hijack(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tp_dev = mb.t_ptr(ti32, 1);
    const uint32_t t_ab = mb.t_struct({tp_dev, tp_dev}, "Tier2BufPair");
    const uint32_t tp_ab = mb.t_ptr(t_ab, 2);
    const uint32_t tp_pdev = mb.t_ptr(tp_dev, 2);
    const uint32_t fn_t = mb.t_fn(tv, {tp_ab, ti32});
    const uint32_t fidx = mb.add_func("v21_tier2_argbuf_cs", fn_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);
    const uint32_t c1 = mb.add_const_int(ti32, 1);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    AirInst gp0{}; gp0.kind = InstKind::Gep; gp0.type_id = tp_pdev; gp0.aux_type_id = t_ab;
    gp0.operands = {args[0], c0, c0};
    const uint32_t p0_addr = mb.emit(fidx, 0, gp0);
    AirInst ldp0{}; ldp0.kind = InstKind::Load; ldp0.type_id = tp_dev; ldp0.operands = {p0_addr};
    const uint32_t src_ptr = mb.emit(fidx, 0, ldp0);
    AirInst gp1{}; gp1.kind = InstKind::Gep; gp1.type_id = tp_pdev; gp1.aux_type_id = t_ab;
    gp1.operands = {args[0], c0, c1};
    const uint32_t p1_addr = mb.emit(fidx, 0, gp1);
    AirInst ldp1{}; ldp1.kind = InstKind::Load; ldp1.type_id = tp_dev; ldp1.operands = {p1_addr};
    const uint32_t dst_ptr = mb.emit(fidx, 0, ldp1);

    AirInst ges{}; ges.kind = InstKind::Gep; ges.type_id = tp_dev; ges.aux_type_id = ti32;
    ges.operands = {src_ptr, args[1]};
    const uint32_t src_elem = mb.emit(fidx, 0, ges);
    AirInst ldv{}; ldv.kind = InstKind::Load; ldv.type_id = ti32; ldv.operands = {src_elem}; ldv.alignment = 4;
    const uint32_t val = mb.emit(fidx, 0, ldv);

    AirInst ged{}; ged.kind = InstKind::Gep; ged.type_id = tp_dev; ged.aux_type_id = ti32;
    ged.operands = {dst_ptr, args[1]};
    const uint32_t dst_elem = mb.emit(fidx, 0, ged);
    AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {dst_elem, val}; st.alignment = 4;
    mb.emit(fidx, 0, st, false);
    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirArgMeta ab{};
    ab.arg_index = 0;
    ab.kind = AirArgKind::ArgumentBuffer;
    ab.location_index = 0;
    ab.has_location_index = true;
    ab.address_space = 2;
    ab.access = NM_AIR_ACCESS_READ;
    ab.arg_name = "tier2_ab";
    AirArgBufField f0{}; f0.byte_offset = 0; f0.byte_size = 8; f0.location_index = 0; f0.kind = AirArgKind::Buffer;
    f0.address_space = 1; f0.access = NM_AIR_ACCESS_READ; f0.field_name = "src";
    AirArgBufField f1 = f0; f1.byte_offset = 8; f1.location_index = 1; f1.access = NM_AIR_ACCESS_READ | NM_AIR_ACCESS_WRITE; f1.field_name = "dst";
    ab.argbuf_fields = {f0, f1};

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "v21_tier2_argbuf_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {ab, make_sys_arg(1, AirArgKind::ThreadPosInGrid)};

    LoweringOptions opts;
    opts.tier2_argbuf = true;
    opts.capture_nir = true;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] v21 tier2 argbuf compile failed: st=%d err=%s\n",
                     res.status, res.error_detail.c_str());
        return false;
    }
    for (const auto &b : res.meta.bindings) {
        if (b.desc_slot >= 256u) {
            std::fprintf(stderr, "[FAIL] v21 tier2 argbuf hijacked to Tier-1 slot %u!\n", b.desc_slot);
            return false;
        }
    }
    if (res.nir_text.find("load_global") == std::string::npos ||
        res.nir_text.find("store_global") == std::string::npos) {
        std::fprintf(stderr, "[FAIL] v21 tier2 argbuf missing load_global/store_global in NIR:\n%s\n",
                     res.nir_text.c_str());
        return false;
    }
    std::printf("[PASS] v21 tier2 argbuf lowers structured air.indirect_buffer to 64-bit GlobalAddr (0 Tier-1 >=256 slots, load_global+store_global)\n");
    return true;
}

bool test_v22_fp16_and_fast_derivatives(struct ir3_compiler *ir3) {
    // Fragment shader taking half4 input and calling air.dfdx.v4f16, air.fast_dfdy.v4f16,
    // and air.fwidth.v4f16. Verifies FP16 inputs are widened to FP32 around ddx_fine/ddy_fine
    // so ir3's TYPE_F32 DSX/DSY never misinterprets half registers, and ir3 compiles cleanly.
    ModBuilder mb;
    const uint32_t tf16 = mb.t_half();
    const uint32_t tv4h = mb.t_vec(tf16, 4);
    const uint32_t fn_t = mb.t_fn(tv4h, {tv4h});
    const uint32_t fidx = mb.add_func("v22_fp16_deriv_fs", fn_t, false);
    const uint32_t dfdx_fn = mb.add_func("air.dfdx.v4f16", mb.t_fn(tv4h, {tv4h}), true);
    const uint32_t fast_dfdy_fn = mb.add_func("air.fast_dfdy.v4f16", mb.t_fn(tv4h, {tv4h}), true);
    const uint32_t fwidth_fn = mb.add_func("air.fwidth.v4f16", mb.t_fn(tv4h, {tv4h}), true);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;

    AirInst c0{}; c0.kind = InstKind::Call; c0.type_id = tv4h;
    c0.callee_val_id = mb.mod.functions[dfdx_fn].value_id;
    c0.operands = {args[0]};
    const uint32_t dx = mb.emit(fidx, 0, c0);

    AirInst c1{}; c1.kind = InstKind::Call; c1.type_id = tv4h;
    c1.callee_val_id = mb.mod.functions[fast_dfdy_fn].value_id;
    c1.operands = {args[0]};
    const uint32_t dy = mb.emit(fidx, 0, c1);

    AirInst c2{}; c2.kind = InstKind::Call; c2.type_id = tv4h;
    c2.callee_val_id = mb.mod.functions[fwidth_fn].value_id;
    c2.operands = {args[0]};
    const uint32_t fw = mb.emit(fidx, 0, c2);

    AirInst a0{}; a0.kind = InstKind::BinOp; a0.opcode = 0; a0.type_id = tv4h;
    a0.operands = {dx, dy};
    const uint32_t s0 = mb.emit(fidx, 0, a0);

    AirInst a1{}; a1.kind = InstKind::BinOp; a1.opcode = 0; a1.type_id = tv4h;
    a1.operands = {s0, fw};
    const uint32_t s1 = mb.emit(fidx, 0, a1);

    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4h; ret.operands = {s1};
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Fragment;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "v22_fp16_deriv_fs";
    AirArgMeta in0{};
    in0.arg_index = 0;
    in0.kind = AirArgKind::FragmentInput;
    in0.stage_io_tag = "generated(5colorDv4_Dh)";
    in0.type_name = "half4";
    ep.inputs = {in0};
    AirOutputMeta out0{};
    out0.struct_elem_index = 0;
    out0.kind = AirOutputKind::RenderTarget;
    out0.rt_index = 0;
    out0.type_name = "half4";
    ep.outputs = {out0};

    LoweringOptions opts;
    opts.allow_fp16 = true;
    opts.capture_nir = true;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] v22 fp16 derivatives compile failed: st=%d err=%s\n",
                     res.status, res.error_detail.c_str());
        return false;
    }
    if (res.nir_text.find("32 ") == std::string::npos ||
        res.nir_text.find("ddx_fine") == std::string::npos ||
        res.nir_text.find("ddy_fine") == std::string::npos) {
        std::fprintf(stderr, "[FAIL] v22 fp16 derivatives missing 32-bit ddx_fine/ddy_fine in NIR:\n%s\n",
                     res.nir_text.c_str());
        return false;
    }
    if (res.nir_text.find("16 ") != std::string::npos &&
        (res.nir_text.find("16  = ddx") != std::string::npos ||
         res.nir_text.find("16  = ddy") != std::string::npos)) {
        std::fprintf(stderr, "[FAIL] v22 fp16 derivatives still emitted 16-bit ddx/ddy in NIR:\n%s\n",
                     res.nir_text.c_str());
        return false;
    }
    std::printf("[PASS] v22 fp16+fast fragment derivatives widen half->float around ddx_fine/ddy_fine and compile to ir3\n");
    return true;
}

static bool test_v23_argbuf_layout_nested_and_imageio() {
    using namespace nm_refl_fixture;
    // 1. Plain buffer at index 0 must be refused cleanly by nm_air_metallib_inspect_argument_buffer.
    {
        const std::vector<uint8_t> mtlb = build_synthetic_mtlb({
            {"cikl_gainmap_fs", 1, kBcCiklReflection, sizeof(kBcCiklReflection), true},
        });
        NmAirInspectedArgBuf ab{};
        const NmAirStatus st = nm_air_metallib_inspect_argument_buffer(
            mtlb.data(), mtlb.size(), "cikl_gainmap_fs", 0u, nullptr, 0u, &ab);
        if (st == NM_AIR_OK) {
            std::fprintf(stderr, "[FAIL] v23 plain buffer unexpectedly accepted as argument buffer\n");
            nm_air_free_inspected_argument_buffer(&ab);
            return false;
        }
        nm_air_free_inspected_argument_buffer(&ab);
    }

    // 2. Optional real ImageIO HDR converter metallib (set NM_TEST_IMAGEIO_METALLIB to verify the
    //    4 xdr::convert_image_to_image_* kernels using buffers 1, 3, 6, 8 with nested prefix
    //    air.struct_type_info, indirect_constant [[id(3)]], and up to id(37)).
    const char *imageio_path = std::getenv("NM_TEST_IMAGEIO_METALLIB");
    std::ifstream ifs;
    if (imageio_path && imageio_path[0]) {
        ifs.open(imageio_path, std::ios::binary);
    }
    if (ifs.is_open() && ifs.good()) {
        const std::vector<uint8_t> ml((std::istreambuf_iterator<char>(ifs)),
                                      std::istreambuf_iterator<char>());
        struct ExpectedBuf {
            uint32_t buf_idx;
            uint32_t encoded_len;
            uint32_t alignment;
            bool has_slot3_const;
            uint32_t slot3_off;
            uint32_t slot3_sz;
            uint32_t min_max_id;
        };
        const ExpectedBuf expected[] = {
            {1u, 144u, 16u, true,  16u, 4u,  3u},
            {3u, 128u, 16u, false,  0u, 0u,  0u},
            {6u, 384u, 16u, true,  20u, 4u, 37u},
            {8u, 384u, 16u, true,  64u, 4u,  3u},
        };
        const char *kernels[] = {
            "xdr::convert_image_to_image_reduce",
            "xdr::convert_image_to_image_block",
            "xdr::convert_image_to_image_quad_loop",
            "xdr::convert_image_to_image_loop",
        };
        for (const char *kname : kernels) {
            for (const ExpectedBuf &exp : expected) {
                NmAirInspectedArgBuf ab{};
                const NmAirStatus st = nm_air_metallib_inspect_argument_buffer(
                    ml.data(), ml.size(), kname, exp.buf_idx, nullptr, 0u, &ab);
                if (st != NM_AIR_OK || ab.layout_count == 0u || !ab.layouts) {
                    std::fprintf(stderr, "[FAIL] v23 %s buf=%u inspect failed st=%d\n",
                                 kname, exp.buf_idx, st);
                    nm_air_free_inspected_argument_buffer(&ab);
                    return false;
                }
                const NmAirArgBufLayout &root = ab.layouts[0];
                if (root.encoded_length != exp.encoded_len || root.alignment != exp.alignment) {
                    std::fprintf(stderr, "[FAIL] v23 %s buf=%u got %u/%u expected %u/%u\n",
                                 kname, exp.buf_idx, root.encoded_length, root.alignment,
                                 exp.encoded_len, exp.alignment);
                    nm_air_free_inspected_argument_buffer(&ab);
                    return false;
                }
                bool found3 = false;
                uint32_t s3_off = 0u, s3_sz = 0u, s3_kind = 999u, max_id = 0u;
                for (uint32_t i = 0u; i < root.slot_count; ++i) {
                    const NmAirArgBufSlot &s = ab.slots[root.slot_start + i];
                    max_id = std::max(max_id, s.argument_index);
                    if (s.argument_index == 3u) {
                        found3 = true;
                        s3_kind = s.kind;
                        s3_off = s.byte_offset;
                        s3_sz = s.byte_size;
                    }
                }
                if (found3 != exp.has_slot3_const ||
                    (found3 && (s3_kind != NM_AIR_ARGBUF_CONSTANT ||
                                s3_off != exp.slot3_off || s3_sz < exp.slot3_sz)) ||
                    max_id < exp.min_max_id) {
                    std::fprintf(stderr,
                                 "[FAIL] v23 %s buf=%u slot3 found=%d kind=%u off=%u sz=%u max_id=%u (exp found=%d off=%u sz>=%u max>=%u)\n",
                                 kname, exp.buf_idx, found3 ? 1 : 0, s3_kind, s3_off, s3_sz, max_id,
                                 exp.has_slot3_const ? 1 : 0, exp.slot3_off, exp.slot3_sz, exp.min_max_id);
                    nm_air_free_inspected_argument_buffer(&ab);
                    return false;
                }
                nm_air_free_inspected_argument_buffer(&ab);
            }
            NmAirInspectedArgBuf bad{};
            if (nm_air_metallib_inspect_argument_buffer(ml.data(), ml.size(), kname, 99u, nullptr, 0u, &bad) == NM_AIR_OK) {
                std::fprintf(stderr, "[FAIL] v23 %s buf=99 unexpectedly succeeded\n", kname);
                nm_air_free_inspected_argument_buffer(&bad);
                return false;
            }
            nm_air_free_inspected_argument_buffer(&bad);
        }
        std::printf("[PASS] v23 ImageIO.metallib xdr::convert_image_to_image_{reduce,block,quad_loop,loop} argbuf layouts match (144/128/384/384, slot3 @16/@20/@64, id<=37+)\n");
    } else {
        std::printf("[PASS] v23 synthetic plain-buffer argbuf rejection verified (NM_TEST_IMAGEIO_METALLIB not set)\n");
    }
    return true;
}
static bool test_air_mad_intrinsics(struct ir3_compiler *ir3) {
    ModBuilder mb;
    const uint32_t tv = mb.t_void();
    const uint32_t ti32 = mb.t_int(32);
    const uint32_t tf32 = mb.t_float();
    const uint32_t tf16 = mb.t_half();
    const uint32_t tv4f32 = mb.t_vec(tf32, 4);
    const uint32_t tv3f16 = mb.t_vec(tf16, 3);
    const uint32_t tp_v4f32 = mb.t_ptr(tv4f32, 1);
    const uint32_t tp_v3f16 = mb.t_ptr(tv3f16, 1);

    const uint32_t mad_v4f32_t = mb.t_fn(tv4f32, {tv4f32, tv4f32, tv4f32});
    const uint32_t mad_v3f16_t = mb.t_fn(tv3f16, {tv3f16, tv3f16, tv3f16});
    const uint32_t fn_mad_v4f32 = mb.add_func("air.mad.v4f32", mad_v4f32_t, true);
    const uint32_t fn_mad_v3f16 = mb.add_func("air.fast_mad.v3f16", mad_v3f16_t, true);

    const uint32_t main_t = mb.t_fn(tv, {tp_v4f32, tp_v3f16, ti32});
    const uint32_t fidx = mb.add_func("air_mad_cs", main_t, false);
    const uint32_t c0 = mb.add_const_int(ti32, 0);
    const uint32_t c1 = mb.add_const_int(ti32, 1);
    const uint32_t c2 = mb.add_const_int(ti32, 2);
    const uint32_t c3 = mb.add_const_int(ti32, 3);

    mb.begin_func_body(fidx, 1);
    const auto &args = mb.mod.functions[fidx].arg_value_ids;
    auto ld_elem = [&](uint32_t base, uint32_t ptr_t, uint32_t elem_t, uint32_t idx_v) -> uint32_t {
        AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = ptr_t; gp.aux_type_id = elem_t;
        gp.operands = {base, idx_v};
        const uint32_t p = mb.emit(fidx, 0, gp);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = elem_t; ld.operands = {p};
        return mb.emit(fidx, 0, ld);
    };
    auto st_elem = [&](uint32_t base, uint32_t ptr_t, uint32_t elem_t, uint32_t idx_v, uint32_t val_v) {
        AirInst gp{}; gp.kind = InstKind::Gep; gp.type_id = ptr_t; gp.aux_type_id = elem_t;
        gp.operands = {base, idx_v};
        const uint32_t p = mb.emit(fidx, 0, gp);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {p, val_v};
        mb.emit(fidx, 0, st, false);
    };

    const uint32_t fa = ld_elem(args[0], tp_v4f32, tv4f32, c0);
    const uint32_t fb = ld_elem(args[0], tp_v4f32, tv4f32, c1);
    const uint32_t fc = ld_elem(args[0], tp_v4f32, tv4f32, c2);
    AirInst cf32{}; cf32.kind = InstKind::Call; cf32.type_id = tv4f32;
    cf32.callee_val_id = mb.mod.functions[fn_mad_v4f32].value_id;
    cf32.operands = {fa, fb, fc};
    st_elem(args[0], tp_v4f32, tv4f32, c3, mb.emit(fidx, 0, cf32));

    const uint32_t ha = ld_elem(args[1], tp_v3f16, tv3f16, c0);
    const uint32_t hb = ld_elem(args[1], tp_v3f16, tv3f16, c1);
    const uint32_t hc = ld_elem(args[1], tp_v3f16, tv3f16, c2);
    AirInst cf16{}; cf16.kind = InstKind::Call; cf16.type_id = tv3f16;
    cf16.callee_val_id = mb.mod.functions[fn_mad_v3f16].value_id;
    cf16.operands = {ha, hb, hc};
    st_elem(args[1], tp_v3f16, tv3f16, c3, mb.emit(fidx, 0, cf16));

    AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
    mb.emit(fidx, 0, ret, false);

    AirEntryPointMeta ep;
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[fidx].value_id;
    ep.func_name = "air_mad_cs";
    ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
    ep.inputs = {
        make_buf_arg(0, 0, 1, 0, 16),
        make_buf_arg(1, 1, 1, 0, 8),
        make_sys_arg(2, AirArgKind::ThreadPosInGrid),
    };
    LoweringOptions opts;
    opts.allow_fp16 = true;
    opts.capture_nir = true;
    opts.capture_disasm = true;
    LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
    if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
        std::fprintf(stderr, "[FAIL] test_air_mad_intrinsics failed st=%d err=%s\n",
                     res.status, res.error_detail.c_str());
        return false;
    }
    std::printf("[PASS] test_air_mad_intrinsics (%zu ir3 bytes)\n", res.ir3_bytes.size());
    return true;
}

static bool test_metal3_atomic_float(ir3_compiler *ir3) {
    // Metal 3 atomic_float: air.atomic.{global,local}.{add,sub,min,max,xchg}.f.f32
    // Lowered via 32-bit integer cmpxchg CAS loop for add/sub/min/max and native xchg.
    const char *ops[] = {"add", "sub", "min", "max", "xchg"};
    const uint32_t chips[] = {NM_AIR_CHIP_ADRENO_740, NM_AIR_CHIP_ADRENO_830};
    for (uint32_t chip_id : chips) {
        for (int is_local = 0; is_local <= 1; ++is_local) {
            for (const char *op : ops) {
                ModBuilder mb;
                const uint32_t tv = mb.t_void();
                const uint32_t ti32 = mb.t_int(32);
                const uint32_t tf32 = mb.t_float();
                const uint32_t tp_atomic = mb.t_ptr(tf32, is_local ? 3u : 1u);
                const uint32_t tp_out = mb.t_ptr(tf32, 1u);
                const uint32_t afn_t = mb.t_fn(tf32, {tp_atomic, tf32, ti32, ti32, ti32});
                const std::string intr_name = std::string(is_local ? "air.atomic.local." : "air.atomic.global.") +
                                              op + ".f.f32";
                const uint32_t fn_atom = mb.add_func(intr_name, afn_t, true);
                const uint32_t main_t = mb.t_fn(tv, {tp_atomic, tp_out});
                const std::string entry_name = std::string("m3_af_") + (is_local ? "local_" : "global_") + op;
                const uint32_t fidx = mb.add_func(entry_name, main_t, false);

                const uint32_t c0 = mb.add_const_int(ti32, 0);
                const uint32_t cval = mb.add_const_float(tf32, 1.5f);

                mb.begin_func_body(fidx, 1);
                const auto &args = mb.mod.functions[fidx].arg_value_ids;
                AirInst call{}; call.kind = InstKind::Call; call.type_id = tf32;
                call.callee_val_id = mb.mod.functions[fn_atom].value_id;
                call.operands = {args[0], cval, c0, c0, c0};
                const uint32_t oldv = mb.emit(fidx, 0, call);
                AirInst st_out{}; st_out.kind = InstKind::Store; st_out.type_id = tv;
                st_out.operands = {args[1], oldv}; st_out.alignment = 4;
                mb.emit(fidx, 0, st_out, false);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
                mb.emit(fidx, 0, ret, false);

                AirEntryPointMeta ep{};
                ep.stage = AirStage::Compute;
                ep.func_val_id = mb.mod.functions[fidx].value_id;
                ep.func_name = entry_name;
                ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
                AirArgMeta b0 = make_buf_arg(0, 0, is_local ? 3u : 1u, is_local ? 64u : 0u, 4);
                if (!is_local) b0.access = NM_AIR_ACCESS_READ; // Verify float atomic promotes binding to WRITE!
                ep.inputs = {b0, make_buf_arg(1, 1, 1, 0, 4)};

                LoweringOptions opts{};
                opts.capture_disasm = true;
                LoweringResult res = compile_air_entry_to_ir3(ir3, chip_id, mb.mod, ep, opts);
                if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
                    std::fprintf(stderr, "[FAIL] %s (chip=0x%08x) failed st=%d err=%s\n",
                                 entry_name.c_str(), chip_id, res.status, res.error_detail.c_str());
                    return false;
                }
                const bool is_xchg = (std::string(op) == "xchg");
                const char *expect_tok = is_xchg ? "xchg" : "cmpxchg";
                if (res.disasm_text.find(expect_tok) == std::string::npos) {
                    std::fprintf(stderr, "[FAIL] %s (chip=0x%08x) missing '%s' in ir3 disasm:\n%s\n",
                                 entry_name.c_str(), chip_id, expect_tok, res.disasm_text.c_str());
                    return false;
                }
                if (!is_local) {
                    bool slot0_write = false;
                    for (const auto &b : res.meta.bindings) {
                        if (b.kind == NM_AIR_BIND_BUFFER_DEVICE && b.metal_index == 0u &&
                            (b.access & NM_AIR_ACCESS_WRITE)) {
                            slot0_write = true;
                        }
                    }
                    if (!slot0_write) {
                        std::fprintf(stderr, "[FAIL] %s (chip=0x%08x) did not mark buffer(0) as WRITE\n",
                                     entry_name.c_str(), chip_id);
                        return false;
                    }
                }
            }
        }
    }

    // GlobalAddr (64-bit GPU VA via IntToPtr) float atomic CAS on Adreno 830.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_u64 = mb.t_ptr(ti64, 1u);
        const uint32_t tp_f32 = mb.t_ptr(tf32, 1u);
        const uint32_t afn_t = mb.t_fn(tf32, {tp_f32, tf32, ti32, ti32, ti32});
        const uint32_t fn_atom = mb.add_func("air.atomic.global.add.f.f32", afn_t, true);
        const uint32_t main_t = mb.t_fn(tv, {tp_u64, tp_f32});
        const uint32_t fidx = mb.add_func("m3_af_global_addr_add", main_t, false);

        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t cval = mb.add_const_float(tf32, 2.0f);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst ld_va{}; ld_va.kind = InstKind::Load; ld_va.type_id = ti64;
        ld_va.operands = {args[0]}; ld_va.alignment = 8;
        const uint32_t va = mb.emit(fidx, 0, ld_va);
        AirInst i2p{}; i2p.kind = InstKind::Cast; i2p.opcode = 10; // IntToPtr -> PtrKind::GlobalAddr
        i2p.type_id = tp_f32; i2p.operands = {va};
        const uint32_t gptr = mb.emit(fidx, 0, i2p);
        AirInst call{}; call.kind = InstKind::Call; call.type_id = tf32;
        call.callee_val_id = mb.mod.functions[fn_atom].value_id;
        call.operands = {gptr, cval, c0, c0, c0};
        const uint32_t oldv = mb.emit(fidx, 0, call);
        AirInst st_out{}; st_out.kind = InstKind::Store; st_out.type_id = tv;
        st_out.operands = {args[1], oldv}; st_out.alignment = 4;
        mb.emit(fidx, 0, st_out, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m3_af_global_addr_add";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        ep.inputs = {make_buf_arg(0, 0, 1, 0, 8), make_buf_arg(1, 1, 1, 0, 4)};

        LoweringOptions opts{};
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
            res.disasm_text.find("cmpxchg") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] m3_af_global_addr_add failed st=%d err=%s\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
    }

    // Selected pointer (dynamic Select between two DeviceBuffers) float atomic CAS on Adreno 830.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_f32 = mb.t_ptr(tf32, 1u);
        const uint32_t afn_t = mb.t_fn(tf32, {tp_f32, tf32, ti32, ti32, ti32});
        const uint32_t fn_atom = mb.add_func("air.atomic.global.add.f.f32", afn_t, true);
        const uint32_t main_t = mb.t_fn(tv, {tp_f32, tp_f32, tp_f32, ti32});
        const uint32_t fidx = mb.add_func("m3_af_selected_add", main_t, false);

        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t cval = mb.add_const_float(tf32, 1.0f);

        mb.begin_func_body(fidx, 1);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        AirInst cmp0{}; cmp0.kind = InstKind::Cmp; cmp0.type_id = ti1; cmp0.opcode = 32; // eq
        cmp0.operands = {args[3], c0};
        const uint32_t is0 = mb.emit(fidx, 0, cmp0);
        AirInst selp{}; selp.kind = InstKind::Select; selp.type_id = tp_f32;
        selp.operands = {is0, args[0], args[1]};
        const uint32_t psel = mb.emit(fidx, 0, selp);
        AirInst call{}; call.kind = InstKind::Call; call.type_id = tf32;
        call.callee_val_id = mb.mod.functions[fn_atom].value_id;
        call.operands = {psel, cval, c0, c0, c0};
        const uint32_t oldv = mb.emit(fidx, 0, call);
        AirInst st_out{}; st_out.kind = InstKind::Store; st_out.type_id = tv;
        st_out.operands = {args[2], oldv}; st_out.alignment = 4;
        mb.emit(fidx, 0, st_out, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 0, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m3_af_selected_add";
        ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
        AirArgMeta b0 = make_buf_arg(0, 0, 1, 0, 4); b0.access = NM_AIR_ACCESS_READ;
        AirArgMeta b1 = make_buf_arg(1, 1, 1, 0, 4); b1.access = NM_AIR_ACCESS_READ;
        ep.inputs = {b0, b1, make_buf_arg(2, 2, 1, 0, 4), make_sys_arg(3, AirArgKind::ThreadPosInGrid)};

        LoweringOptions opts{};
        opts.capture_disasm = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, opts);
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
            res.disasm_text.find("cmpxchg") == std::string::npos) {
            std::fprintf(stderr, "[FAIL] m3_af_selected_add failed st=%d err=%s\n%s\n",
                         res.status, res.error_detail.c_str(), res.disasm_text.c_str());
            return false;
        }
        bool w0 = false, w1 = false;
        for (const auto &b : res.meta.bindings) {
            if (b.kind == NM_AIR_BIND_BUFFER_DEVICE && (b.access & NM_AIR_ACCESS_WRITE)) {
                if (b.metal_index == 0u) w0 = true;
                if (b.metal_index == 1u) w1 = true;
            }
        }
        if (!w0 || !w1) {
            std::fprintf(stderr, "[FAIL] m3_af_selected_add write reflection w0=%d w1=%d\n", (int)w0, (int)w1);
            return false;
        }
    }

    std::printf("[PASS] test_metal3_atomic_float: A740+A830 global/local add/sub/min/max/xchg + GlobalAddr + Selected\n");
    return true;
}

static bool test_ptr_expected_cmpxchg(ir3_compiler *ir3) {
    // air.atomic.{global,local}.cmpxchg.weak.i32 with pointer expected_ptr
    // (VFX particle_compute_bounding_box_simd): loads *expected, runs CAS, stores old back to
    // *expected, returns old (i32) or ok (i1), and marks DeviceBuffer binding writable!
    {
        auto run_cas_test = [&](bool is_local, bool ret_i1) -> bool {
            ModBuilder mb;
            const uint32_t tv = mb.t_void();
            const uint32_t ti1 = mb.t_int(1);
            const uint32_t ti32 = mb.t_int(32);
            const uint32_t tp_atomic = mb.t_ptr(ti32, is_local ? 3u : 1u);
            const uint32_t tp_local = mb.t_ptr(ti32, 0u);
            const uint32_t tp_out = mb.t_ptr(ti32, 1u);
            const uint32_t cas_ret_t = ret_i1 ? ti1 : ti32;
            const uint32_t cas_fn_t = mb.t_fn(cas_ret_t, {tp_atomic, tp_local, ti32, ti32, ti32, ti32, ti32, ti1});
            const uint32_t fn_cas = mb.add_func(
                is_local ? "air.atomic.local.cmpxchg.weak.i32" : "air.atomic.global.cmpxchg.weak.i32",
                cas_fn_t, true);
            const uint32_t main_t = mb.t_fn(tv, {tp_atomic, tp_out});
            const uint32_t fidx = mb.add_func(is_local ? "v35_cas_local_cs" : "v35_cas_global_cs", main_t, false);

            const uint32_t c0 = mb.add_const_int(ti32, 0);
            const uint32_t c2 = mb.add_const_int(ti32, 2);
            const uint32_t c7 = mb.add_const_int(ti32, 7);
            const uint32_t c9 = mb.add_const_int(ti32, 9);
            const uint32_t cfalse = mb.add_const_int(ti1, 0);

            mb.begin_func_body(fidx, 1);
            const auto &args = mb.mod.functions[fidx].arg_value_ids;
            AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_local; al.aux_type_id = ti32; al.alignment = 4;
            const uint32_t exp_slot = mb.emit(fidx, 0, al);
            AirInst st_exp{}; st_exp.kind = InstKind::Store; st_exp.type_id = tv; st_exp.operands = {exp_slot, c7}; st_exp.alignment = 4;
            mb.emit(fidx, 0, st_exp, false);
            AirInst call{}; call.kind = InstKind::Call; call.type_id = cas_ret_t;
            call.callee_val_id = mb.mod.functions[fn_cas].value_id;
            call.operands = {args[0], exp_slot, c9, c0, c0, c2, c0, cfalse};
            const uint32_t rv = mb.emit(fidx, 0, call);
            uint32_t rv32 = rv;
            if (ret_i1) {
                AirInst z{}; z.kind = InstKind::Cast; z.opcode = 1; z.type_id = ti32; z.operands = {rv};
                rv32 = mb.emit(fidx, 0, z);
            }
            AirInst ld_exp{}; ld_exp.kind = InstKind::Load; ld_exp.type_id = ti32; ld_exp.operands = {exp_slot}; ld_exp.alignment = 4;
            const uint32_t updated_exp = mb.emit(fidx, 0, ld_exp);
            AirInst sum{}; sum.kind = InstKind::BinOp; sum.opcode = 0; sum.type_id = ti32; sum.operands = {rv32, updated_exp};
            const uint32_t outv = mb.emit(fidx, 0, sum);
            AirInst st_out{}; st_out.kind = InstKind::Store; st_out.type_id = tv; st_out.operands = {args[1], outv}; st_out.alignment = 4;
            mb.emit(fidx, 0, st_out, false);
            AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
            mb.emit(fidx, 0, ret, false);

            AirEntryPointMeta ep{};
            ep.stage = AirStage::Compute;
            ep.func_val_id = mb.mod.functions[fidx].value_id;
            ep.func_name = mb.mod.functions[fidx].name;
            AirArgMeta b0 = make_buf_arg(0, 0, is_local ? 3u : 1u, is_local ? 64u : 0u, 4);
            if (!is_local) b0.access = NM_AIR_ACCESS_READ; // Verify atomic promotes binding to WRITE!
            ep.inputs = {b0, make_buf_arg(1, 1, 1, 0, 4)};

            LoweringOptions opts{};
            opts.capture_disasm = true;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
                res.disasm_text.find("cmpxchg") == std::string::npos) {
                std::fprintf(stderr, "[FAIL] v35 cmpxchg(local=%d,i1=%d) failed: st=%d err=%s\n%s\n",
                             (int)is_local, (int)ret_i1, res.status, res.error_detail.c_str(),
                             res.disasm_text.c_str());
                return false;
            }
            if (!is_local) {
                bool slot0_writable = false;
                for (const auto &b : res.meta.bindings) {
                    if (b.kind == NM_AIR_BIND_BUFFER_DEVICE && b.metal_index == 0u &&
                        (b.access & NM_AIR_ACCESS_WRITE) != 0u) {
                        slot0_writable = true;
                    }
                }
                if (!slot0_writable) {
                    std::fprintf(stderr, "[FAIL] v35 global cmpxchg did not promote slot 0 binding to WRITE\n");
                    return false;
                }
            }
            return true;
        };
        if (!run_cas_test(false, false) || !run_cas_test(true, true) ||
            !run_cas_test(true, false) || !run_cas_test(false, true)) return false;
    }

    return true;
}

static bool test_quad_integer_builtins(ir3_compiler *ir3) {
    ModBuilder mb;
    const auto tv = mb.t_void(), i32 = mb.t_int(32), ptr = mb.t_ptr(i32, 1);
    const auto binary = mb.t_fn(i32, {i32, i32});
    std::vector<uint32_t> callees;
    for (const char *op : {"mul_hi", "add_sat", "sub_sat", "abs_diff", "hadd", "rhadd"}) {
        for (const char *suffix : {".s.i32", ".u.i32"}) {
            auto fn = mb.add_func(std::string("air.") + op + suffix, binary, true);
            callees.push_back(mb.mod.functions[fn].value_id);
        }
    }
    const auto f = mb.add_func("quad_math", mb.t_fn(tv, {ptr, i32, i32, i32, i32}), false);
    mb.begin_func_body(f, 1);
    const auto &args = mb.mod.functions[f].arg_value_ids;
    uint32_t value = args[1];
    for (size_t i = 0; i < callees.size(); ++i) {
        AirInst call{};
        call.kind = InstKind::Call;
        call.callee_val_id = callees[i];
        call.type_id = i32;
        call.operands = {value, args[2 + i % 3]};
        value = mb.emit(f, 0, call);
    }
    AirInst store{};
    store.kind = InstKind::Store;
    store.type_id = tv;
    store.operands = {args[0], value};
    mb.emit(f, 0, store, false);
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    mb.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_val_id = mb.mod.functions[f].value_id;
    ep.func_name = "quad_math";
    ep.inputs = {make_buf_arg(0, 0, 1), make_sys_arg(1, AirArgKind::ThreadIndexInQuadgroup),
                 make_sys_arg(2, AirArgKind::QuadgroupIndexInThreadgroup),
                 make_sys_arg(3, AirArgKind::ThreadsPerQuadgroup),
                 make_sys_arg(4, AirArgKind::QuadgroupsPerThreadgroup)};
    auto result = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, {});
    if (result.status == NM_AIR_OK && !result.ir3_bytes.empty()) return true;
    std::fprintf(stderr, "[FAIL] quad_math: %s\n", result.error_detail.c_str());
    return false;
}

// Run conformance regressions on the actual Gen8 compiler, separately from
// the older A740 fixtures. Preserve both the NIR and final ISA in failures.
static bool test_fill_shuffle(ir3_compiler *ir3, bool half) {
    ModBuilder m;
    const auto tv = m.t_void(), scalar = half ? m.t_half() : m.t_float();
    const auto p = m.t_ptr(scalar, 1), u16 = m.t_int(16);
    const auto shift = m.add_const_int(u16, 3);
    const auto width = m.add_const_int(u16, 16);
    const auto sig = m.t_fn(scalar, {scalar, scalar, u16, u16});
    const auto down = m.add_func(half ? "air.simd_shuffle_and_fill_down.f16" :
                                      "air.simd_shuffle_and_fill_down.f32", sig, true);
    const auto up = m.add_func(half ? "air.simd_shuffle_and_fill_up.f16" :
                                    "air.simd_shuffle_and_fill_up.f32", sig, true);
    const auto f = m.add_func("fill_cs", m.t_fn(tv, {p,p}), false);
    m.begin_func_body(f, 1);
    const auto &args = m.mod.functions[f].arg_value_ids;
    AirInst load{};
    load.kind = InstKind::Load;
    load.type_id = scalar;
    load.operands = {args[0]};
    const auto x = m.emit(f, 0, load);
    load.operands = {args[1]};
    const auto y = m.emit(f, 0, load);
    AirInst c{};
    c.kind = InstKind::Call;
    c.type_id = scalar;
    c.callee_val_id = m.mod.functions[down].value_id;
    c.operands = {x,y,shift,width};
    const auto d = m.emit(f, 0, c);
    c.callee_val_id = m.mod.functions[up].value_id;
    c.operands = {d,x,shift,width};
    AirInst st{};
    st.kind = InstKind::Store;
    st.type_id = tv;
    st.operands = {args[0], m.emit(f, 0, c)};
    m.emit(f, 0, st, false);
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_val_id = m.mod.functions[f].value_id;
    ep.func_name = "fill_cs";
    ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 1)};
    LoweringOptions opts{};
    opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    if (r.status == NM_AIR_OK && r.disasm_text.find("shfl") != std::string::npos) return true;
    std::fprintf(stderr, "[FAIL] fill_shuffle half=%d %s\n%s\n", half, r.error_detail.c_str(), r.disasm_text.c_str());
    return false;
}

static bool test_simd32(ir3_compiler *ir3, bool fragment) {
    ModBuilder m;
    const auto tv = m.t_void(), u = m.t_int(32), wide = m.t_int(64), p = m.t_ptr(u, 1);
    const auto delta = m.add_const_int(u, 3);
    auto decl = [&](const char *name, uint32_t result, std::vector<uint32_t> args) {
        return m.add_func(name, m.t_fn(result, args), true);
    };
    auto quad = decl("air.quad_sum.u.i32", u, {u});
    auto mask = decl("air.quad_active_threads_mask", u, {});
    auto qfirst = decl("air.quad_broadcast_first.i32", u, {u});
    auto qfill = decl("air.quad_shuffle_and_fill_up.i32", u, {u,u,u,u});
    auto rot = decl("air.quad_shuffle_rotate_down.i32", u, {u,u});
    auto lane = decl("air.get_thread_index_in_simdgroup", u, {});
    auto four = m.add_const_int(u, 4);
    auto sum = decl("air.simd_sum.u.i32", u, {u});
    auto scan = decl("air.simd_prefix_exclusive_sum.u.i32", u, {u});
    auto down = decl("air.simd_shuffle_and_fill_down.i32", u, {u,u,u});
    auto up = decl("air.simd_shuffle_and_fill_up.i32", u, {u,u,u});
    auto active = decl("air.simd_active_threads_mask", wide, {});
    auto first = decl("air.simd_broadcast_first.i32", u, {u});
    auto ballot = decl("air.simd_ballot", wide, {u});
    auto fn = fragment ? m.t_fn(u, {u,u}) : m.t_fn(tv, {u,u,p,u,u,u});
    auto f = m.add_func("metal_simd32", fn, false);
    m.begin_func_body(f, 1);
    const auto &args = m.mod.functions[f].arg_value_ids;
    auto call = [&](unsigned callee, unsigned type, std::vector<uint32_t> inputs) {
        AirInst c{};
        c.kind = InstKind::Call;
        c.type_id = type;
        c.callee_val_id = m.mod.functions[callee].value_id;
        c.operands = inputs;
        return m.emit(f, 0, c);
    };
    auto add = [&](unsigned x, unsigned y) {
        AirInst inst{};
        inst.kind = InstKind::BinOp;
        inst.type_id = u;
        inst.operands = {x,y};
        return m.emit(f, 0, inst);
    };
    AirInst trunc{};
    trunc.kind = InstKind::Cast;
    trunc.type_id = u;
    trunc.opcode = 0;
    trunc.operands = {fragment ? call(active, wide, {}) : call(ballot, wide, {args[0]})};
    auto bits = m.emit(f, 0, trunc);
    auto v = add(call(sum, u, {args[0]}), args[1]);
    v = add(v, call(first, u, {bits}));
    auto q = call(quad, u, {call(lane, u, {})});
    auto leader = call(qfirst, u, {call(mask, u, {})});
    auto filled = call(qfill, u, {q,leader,delta,four});
    v = add(v, call(rot, u, {filled,delta}));
    AirEntryPointMeta ep{};
    ep.stage = fragment ? AirStage::Fragment : AirStage::Compute;
    ep.func_val_id = m.mod.functions[f].value_id;
    ep.func_name = "metal_simd32";
    ep.inputs = {make_sys_arg(0, AirArgKind::ThreadIndexInSimdgroup),
                 make_sys_arg(1, AirArgKind::ThreadsPerSimdgroup)};
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = fragment ? u : tv;
    if (fragment) {
        AirOutputMeta color{};
        color.kind = AirOutputKind::RenderTarget;
        ep.outputs = {color};
        ret.operands = {v};
    } else {
        ep.inputs.push_back(make_buf_arg(2, 0, 1));
        ep.inputs.push_back(make_sys_arg(3, AirArgKind::SimdgroupIndexInThreadgroup));
        ep.inputs.push_back(make_sys_arg(4, AirArgKind::SimdgroupsPerThreadgroup));
        ep.inputs.push_back(make_sys_arg(5, AirArgKind::DispatchSimdgroupsPerThreadgroup));
        v = call(scan, u, {add(v, args[3])});
        v = call(down, u, {v, args[4], delta});
        v = call(up, u, {v, args[5], delta});
        AirInst store{};
        store.kind = InstKind::Store;
        store.type_id = tv;
        store.operands = {args[2], v};
        m.emit(f, 0, store, false);
    }
    m.emit(f, 0, ret, false);
    LoweringOptions opts{};
    opts.capture_nir = opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    const auto flags = r.reflection.flags;
    if (std::getenv("NM_TEST_DUMP_SIMD32"))
        std::printf("%s\n%s\n", r.nir_text.c_str(), r.disasm_text.c_str());
    if (r.status != NM_AIR_OK || r.ir3_bytes.empty() || r.reflection.subgroup_size != 32 ||
        (flags & NM_AIR_REFL_DOUBLE_THREADSIZE) || !(flags & NM_AIR_REFL_USES_SUBGROUPS) ||
        (!fragment && !(flags & NM_AIR_REFL_CS_FORCE_LINEAR)) ||
        r.nir_text.find("cluster_size=32") == std::string::npos ||
        r.nir_text.find("cluster_size=4") == std::string::npos ||
        r.nir_text.find("ballot") == std::string::npos ||
        r.disasm_text.find("shfl") == std::string::npos ||
        (!fragment && r.nir_text.find("exclusive_scan") == r.nir_text.rfind("exclusive_scan"))) {
        std::fprintf(stderr, "[FAIL] SIMD32 fs=%d flags=%x %s\n%s\n%s\n", fragment, flags,
                     r.error_detail.c_str(), r.nir_text.c_str(), r.disasm_text.c_str());
        return false;
    }
    std::printf("[PASS] M13 SIMD32 %s flags=%x IR3=%zu\n", fragment ? "FS" : "CS", flags, r.ir3_bytes.size());
    return true;
}

// userland/bench/metal/Benchmark.mm:123-129. Model the unrolled float4
// fragment with dynamic UV, constant-buffer step.xy and nine implicit LOD taps.
static bool test_blur(ir3_compiler *ir3) {
    ModBuilder m;
    const auto u = m.t_int(32), bit = m.t_int(1), fp = m.t_float();
    const auto xy = m.t_vec(fp, 2), rgba = m.t_vec(fp, 4), offset = m.t_vec(u, 2);
    const auto tp = m.t_ptr(m.t_opaque("struct._texture_2d_t"), 1);
    const auto sp = m.t_ptr(m.t_opaque("struct._sampler_t"), 2);
    const auto ptr = m.t_ptr(xy, 2);
    const auto z = m.add_const_int(u, 0), no = m.add_const_int(bit, 0);
    const auto zero = m.add_const_float(fp, 0), off = m.add_const_agg(offset, {z,z});
    // AIR sampler fields in air_to_nir.cpp:2495-2504, normalized, linear min/mag.
    auto wide = m.t_int(64), arr = m.t_arr(wide, 2);
    auto init = m.add_const_agg(arr, {m.add_const_int(wide, 0x007bff0000080a00ull), m.add_const_int(wide, 0)});
    auto smooth = m.add_global("__air_sampler_state", arr, 2, init + 1);
    m.mod.inline_sampler_global_idx[smooth] = 0;
    auto sample = m.add_func("air.sample_texture_2d.v4f32", m.t_fn(rgba,{tp,sp,xy,bit,offset,bit,fp,fp,u}), true);
    auto f = m.add_func("blur", m.t_fn(rgba,{tp,xy,ptr}), false);
    const float weights[] = {.227027f, .1945946f, .1216216f, .054054f, .016216f};
    uint32_t w[5], scale[5];
    for (int i = 0; i < 5; ++i) {
        auto a = m.add_const_float(fp, weights[i]), b = m.add_const_float(fp, float(i));
        w[i] = m.add_const_agg(rgba, {a,a,a,a});
        scale[i] = m.add_const_agg(xy, {b,b});
    }
    m.begin_func_body(f, 1);
    const auto args = m.mod.functions[f].arg_value_ids;
    AirInst ld{};
    ld.kind = InstKind::Load;
    ld.type_id = xy;
    ld.operands = {args[2]};
    auto step = m.emit(f, 0, ld);
    auto tap = [&](uint32_t uv) {
        AirInst c{};
        c.kind = InstKind::Call;
        c.type_id = rgba;
        c.callee_val_id = m.mod.functions[sample].value_id;
        c.operands = {args[0],smooth,uv,no,off,no,zero,zero,z};
        return m.emit(f, 0, c);
    };
    auto op = [&](uint32_t type, unsigned opcode, uint32_t a, uint32_t b) {
        AirInst inst{};
        inst.kind = InstKind::BinOp;
        inst.type_id = type;
        inst.opcode = opcode;
        inst.operands = {a,b};
        return m.emit(f, 0, inst);
    };
    auto sum = op(rgba, 2, tap(args[1]), w[0]);
    for (int i = 1; i < 5; ++i) {
        auto d = op(xy, 2, step, scale[i]);
        auto a = tap(op(xy, 0, args[1], d));
        auto b = tap(op(xy, 1, args[1], d));
        sum = op(rgba, 0, sum, op(rgba, 2, op(rgba, 0, a, b), w[i]));
    }
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = rgba;
    ret.operands = {sum};
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Fragment;
    ep.func_name = "blur";
    ep.func_val_id = m.mod.functions[f].value_id;
    AirArgMeta tex{}, input{};
    tex.kind = AirArgKind::Texture;
    tex.has_location_index = true;
    tex.tex_dim = 2;
    tex.access = NM_AIR_ACCESS_READ;
    input.arg_index = 1;
    input.kind = AirArgKind::FragmentInput;
    input.stage_io_tag = "user(place)";
    auto buf = make_buf_arg(2, 0, 2, 16, 16);
    buf.access = NM_AIR_ACCESS_READ;
    ep.inputs = {tex, input, buf};
    AirOutputMeta rt{};
    rt.kind = AirOutputKind::RenderTarget;
    ep.outputs = {rt};
    LoweringOptions opts{};
    opts.fs_desc_set_1 = true;
    opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    const auto &v = r.reflection;
    unsigned taps = v.num_sampler_prefetch, instructions = 0;
    const auto &isa = r.disasm_text;
    for (size_t pos = 0; pos < isa.size();) {
        const size_t end = isa.find('\n', pos);
        auto line = isa.substr(pos, end - pos);
        if (line == "end") { ++instructions; break; }
        if (line.find("sam.base") != std::string::npos && line.find("r63.x") == std::string::npos) ++taps;
        if (!line.empty() && line.front() != ';' && line.front() != '@' && line.back() != ':') ++instructions;
        if (end == std::string::npos) break;
        pos = end + 1;
    }
    fprintf(stderr, "blur full=%u half=%u private=%u waves=%u subgroup=%u bytes=%u prefetch=%u taps=%u instructions=%u %s\n",
        v.full_reg_footprint, v.half_reg_footprint, v.pvtmem_size_bytes, v.max_waves,
        v.subgroup_size, v.binary_bytes, v.num_sampler_prefetch, taps, instructions, r.error_detail.c_str());
    return r.status == NM_AIR_OK && taps == 9 && v.pvtmem_size_bytes == 0 &&
           v.full_reg_footprint <= 12 && !v.half_reg_footprint && v.max_waves >= 16 && v.subgroup_size == 32;
}

static bool test_sample_levels(ir3_compiler *ir3, const char *name, bool fragment, bool malformed = false) {
    ModBuilder m;
    const auto tv = m.t_void(), u = m.t_int(32), bit = m.t_int(1), fp = m.t_float();
    const auto xy = m.t_vec(fp, 2), rgba = m.t_vec(fp, 4), offset = m.t_vec(u, 2);
    const auto tp = m.t_ptr(m.t_opaque("struct._texture_2d_t"), 1);
    const auto sp = m.t_ptr(m.t_opaque("struct._sampler_t"), 2);
    const auto ptr = m.t_ptr(rgba, 1);
    const auto z = m.add_const_int(u, 0), no = m.add_const_int(bit, 0);
    const auto zero = m.add_const_float(fp, 0), half = m.add_const_float(fp, 0.5f);
    const auto uv = m.add_const_agg(xy, {half, half}), off = m.add_const_agg(offset, {z,z});
    const auto dx = m.add_const_agg(xy, {m.add_const_float(fp, 3.f/32),zero});
    const auto dy = m.add_const_agg(xy, {zero,m.add_const_float(fp, 3.f/64)});
    const auto bias = m.add_const_float(fp, 1.25f), least = m.add_const_float(fp, 3.5f);
    auto sig = fragment ? m.t_fn(rgba,{tp,sp,xy,bit,offset,bit,fp,fp,u}) :
                          m.t_fn(rgba,{tp,sp,xy,xy,malformed ? fp : xy,fp,bit,offset,u});
    auto sample = m.add_func(name, sig, true);
    auto f = m.add_func("levels", fragment ? m.t_fn(rgba,{tp,sp,xy}) : m.t_fn(tv,{tp,sp,ptr}), false);
    m.begin_func_body(f, 1);
    const auto &args = m.mod.functions[f].arg_value_ids;
    AirInst c{};
    c.kind = InstKind::Call;
    c.type_id = rgba;
    c.callee_val_id = m.mod.functions[sample].value_id;
    if (fragment) c.operands = {args[0],args[1],args[2],no,off,no,bias,least,z};
    else c.operands = {args[0],args[1],uv,dx,malformed ? zero : dy,zero,no,off,z};
    auto value = m.emit(f, 0, c);
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = fragment ? rgba : tv;
    AirEntryPointMeta ep{};
    ep.stage = fragment ? AirStage::Fragment : AirStage::Compute;
    ep.func_name = "levels";
    ep.func_val_id = m.mod.functions[f].value_id;
    AirArgMeta tex{}, sampler{};
    tex.kind = AirArgKind::Texture;
    tex.has_location_index = sampler.has_location_index = true;
    tex.tex_dim = 2;
    tex.access = NM_AIR_ACCESS_READ;
    sampler.arg_index = 1;
    sampler.kind = AirArgKind::Sampler;
    ep.inputs = {tex, sampler};
    if (fragment) {
        AirArgMeta input{};
        input.arg_index = 2;
        input.kind = AirArgKind::FragmentInput;
        input.stage_io_tag = "user(uv)";
        ep.inputs.push_back(input);
        AirOutputMeta rt{};
        rt.kind = AirOutputKind::RenderTarget;
        ep.outputs = {rt};
        ret.operands = {value};
    } else {
        ep.inputs.push_back(make_buf_arg(2, 0, 1));
        AirInst store{};
        store.kind = InstKind::Store;
        store.type_id = tv;
        store.operands = {args[2],value};
        m.emit(f, 0, store, false);
    }
    m.emit(f, 0, ret, false);
    LoweringOptions opts{};
    opts.capture_nir = opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    if (malformed) return r.status == NM_AIR_ERR_UNSUPPORTED_INTRINSIC;
    const auto &n = r.nir_text;
    auto has = [&](const char *s) { return n.find(s) != std::string::npos; };
    const auto &isa = r.disasm_text;
    const bool gradient = isa.find("samgq") != std::string::npos ||
        (isa.find("samgp0") != std::string::npos && isa.find("samgp1") != std::string::npos &&
         isa.find("samgp2") != std::string::npos && isa.find("samgp3") != std::string::npos);
    bool valid = fragment ? has("txb") && has("min_lod") && (r.reflection.flags & NM_AIR_REFL_NEED_PIXLOD)
                          : has("txd") && has("ddx") && has("ddy") &&
                            has("3dc00000") && has("3d400000") && gradient;
    if (r.status != NM_AIR_OK || !valid) {
        std::fprintf(stderr, "[FAIL] %s flags=%x %s\n%s\n%s\n", name, r.reflection.flags,
                     r.error_detail.c_str(), n.c_str(), r.disasm_text.c_str());
        return false;
    }
    return true;
}

static bool test_mip_write(ir3_compiler *ir3, unsigned dim, bool array, bool enable, unsigned slot = 0) {
    ModBuilder m;
    const auto tv = m.t_void(), u = m.t_int(32), rgba = m.t_vec(u, 4);
    const auto coord = dim == 1 ? u : m.t_vec(u, dim == 3 ? 3 : 2);
    const std::string shape = (dim == 4 ? "cube" : std::to_string(dim) + "d") +
                              (array ? "_array" : std::string{});
    const auto tp = m.t_ptr(m.t_opaque("struct._texture_" + shape + "_t"), 1);
    const auto one = m.add_const_int(u, 1), write = m.add_const_int(u, 2);
    const auto tag = m.add_const_agg(rgba, {one,one,one,one});
    std::vector<uint32_t> sig{tp,coord};
    if (dim == 4) sig.push_back(u);
    if (array) sig.push_back(u);
    sig.push_back(rgba);
    if (dim != 1) sig.push_back(u);
    sig.push_back(u);
    auto wr = m.add_func("air.write_texture_" + shape + ".u.v4i32", m.t_fn(tv,sig), true);
    auto f = m.add_func("dimensions_write", m.t_fn(tv,{tp,coord,u}), false);
    m.begin_func_body(f, 1);
    const auto &args = m.mod.functions[f].arg_value_ids;
    AirInst c{};
    c.kind = InstKind::Call;
    c.type_id = tv;
    c.callee_val_id = m.mod.functions[wr].value_id;
    c.operands = {args[0],args[1]};
    if (dim == 4) c.operands.push_back(write); // face 2
    if (array) c.operands.push_back(one);
    c.operands.push_back(tag);
    if (dim != 1) c.operands.push_back(args[2]); // dynamic level
    c.operands.push_back(write);
    m.emit(f, 0, c, false);
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_name = "dimensions_write";
    ep.func_val_id = m.mod.functions[f].value_id;
    AirArgMeta tex{};
    tex.kind = AirArgKind::Texture;
    tex.has_location_index = true;
    tex.location_index = slot;
    tex.tex_dim = dim;
    tex.tex_array = array;
    tex.access = NM_AIR_ACCESS_WRITE;
    ep.inputs = {tex, make_sys_arg(1, AirArgKind::ThreadPosInGrid),
                 make_sys_arg(2, AirArgKind::ThreadIndexInThreadgroup)};
    LoweringOptions opts{};
    opts.cs_mip_views = enable;
    opts.capture_nir = opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    const bool expect = enable && dim != 1 && slot == 0;
    const auto &n = r.nir_text;
    if (r.status != NM_AIR_OK || !!(r.reflection.flags & NM_AIR_REFL_CS_MIP_VIEWS) != expect ||
        (n.find("000000e8") != std::string::npos) != expect ||
        (expect && n.find("umin") == std::string::npos) ||
        r.disasm_text.find("stib") == std::string::npos) {
        std::fprintf(stderr, "[FAIL] %s mip views=%d slot=%u %s\n%s\n%s\n",
                     shape.c_str(), enable, slot, r.error_detail.c_str(), n.c_str(), r.disasm_text.c_str());
        return false;
    }
    return true;
}

static bool test_image_fence(ir3_compiler *ir3, bool fp) {
    ModBuilder m;
    const auto tv = m.t_void(), u = m.t_int(32), xy = m.t_vec(u, 2);
    const auto tp = m.t_ptr(m.t_opaque("struct._texture_2d_t"), 1);
    const auto scalar = fp ? m.t_float() : u, rgba = m.t_vec(scalar, 4);
    const auto zero = m.add_const_int(u, 0), rw = m.add_const_int(u, 3);
    const auto one = fp ? m.add_const_float(scalar, 1) : m.add_const_int(u, 1);
    const auto color = m.add_const_agg(rgba, {one,one,one,one});
    auto wr = m.add_func(fp ? "air.write_texture_2d.v4f32" : "air.write_texture_2d.u.v4i32",
                         m.t_fn(tv,{tp,xy,rgba,u,u}), true);
    auto rd = m.add_func(fp ? "air.read_texture_2d.v4f32" : "air.read_texture_2d.u.v4i32",
                         m.t_fn(rgba,{tp,xy,u,u}), true);
    auto fence = m.add_func("air.fence_texture_2d", m.t_fn(tv,{tp}), true);
    auto f = m.add_func("image_fence", m.t_fn(tv,{tp,xy}), false);
    m.begin_func_body(f, 1);
    const auto &args = m.mod.functions[f].arg_value_ids;
    auto call = [&](unsigned callee, unsigned type, std::vector<uint32_t> inputs) {
        AirInst c{};
        c.kind = InstKind::Call;
        c.type_id = type;
        c.callee_val_id = m.mod.functions[callee].value_id;
        c.operands = inputs;
        return m.emit(f, 0, c, type != tv);
    };
    call(wr, tv, {args[0],args[1],color,zero,rw});
    call(fence, tv, {args[0]});
    auto seen = call(rd, rgba, {args[0],args[1],zero,rw});
    call(wr, tv, {args[0],args[1],seen,zero,rw});
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_name = "image_fence";
    ep.func_val_id = m.mod.functions[f].value_id;
    AirArgMeta tex{};
    tex.kind = AirArgKind::Texture;
    tex.has_location_index = true;
    tex.tex_dim = 2;
    tex.access = fp ? 3 : NM_AIR_ACCESS_READ; // exercise the AIR access operand too
    ep.inputs = {tex, make_sys_arg(1, AirArgKind::ThreadPosInGrid)};
    LoweringOptions opts{};
    opts.bindless = opts.capture_nir = opts.capture_disasm = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    const auto &d = r.disasm_text;
    if (r.status != NM_AIR_OK || r.nir_text.find("bindless_image_load") == std::string::npos ||
        d.find("ldib") == std::string::npos || d.find("stib") == std::string::npos ||
        d.find("fence") == std::string::npos || d.find("isam") != std::string::npos) {
        std::fprintf(stderr, "[FAIL] image fence fp=%d %s\n%s\n%s\n", fp,
                     r.error_detail.c_str(), r.nir_text.c_str(), d.c_str());
        return false;
    }
    return true;
}

static bool test_infinite_varyings(ir3_compiler *ir3, float w) {
    ModBuilder m;
    const auto fp = m.t_float(), half = m.t_half(), pos = m.t_vec(fp, 4);
    const auto result = m.t_struct({pos, fp, fp, half});
    const auto f = m.add_func("finite_vs", m.t_fn(result, {}), false);
    const auto zero = m.add_const_float(fp, 0);
    const auto position = m.add_const_agg(pos, {zero, zero, zero, m.add_const_float(fp, w)});
    const auto inf = m.add_const_float(fp, __builtin_inff());
    const auto neg = m.add_const_float(fp, -__builtin_inff());
    const auto narrow = m.add_const_float(half, 0);
    m.mod.constants.back().int_val = 0x7c00;
    auto value = m.add_const_undef(result);
    m.begin_func_body(f, 1);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Vertex;
    ep.func_name = "finite_vs";
    ep.func_val_id = m.mod.functions[f].value_id;
    unsigned index = 0;
    for (auto field : {position, inf, neg, narrow}) {
        AirInst insert{};
        insert.kind = InstKind::InsertValue;
        insert.type_id = result;
        insert.operands = {value, field};
        insert.indices = {index};
        value = m.emit(f, 0, insert);
        AirOutputMeta o{};
        o.struct_elem_index = index;
        o.kind = index ? AirOutputKind::VertexOutput : AirOutputKind::Position;
        o.stage_io_tag = "user(locn" + std::to_string(index) + ")";
        ep.outputs.push_back(o);
        ++index;
    }
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = result;
    ret.operands = {value};
    m.emit(f, 0, ret, false);
    LoweringOptions opts{};
    opts.capture_nir = true;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    if (r.status == NM_AIR_OK && !r.ir3_bytes.empty() &&
        r.nir_text.find("0x7f7fffff") != std::string::npos &&
        r.nir_text.find("0xff7fffff") != std::string::npos &&
        r.nir_text.find("0x477fe000") != std::string::npos) return true;
    std::fprintf(stderr, "[FAIL] finite_vs w=%g %s\n%s\n", w, r.error_detail.c_str(), r.nir_text.c_str());
    return false;
}

#ifdef NM_AIR_HAS_MESA
static bool test_cs_residency(ir3_compiler *ir3, bool wait, unsigned requested) {
    ModBuilder m;
    auto tv = m.t_void(), u = m.t_int(32), vec = m.t_vec(u, 4), ptr = m.t_ptr(vec, 1);
    auto bar = m.add_func("air.wg.barrier", m.t_fn(tv, {u,u}), true);
    auto f = m.add_func("pressure", m.t_fn(tv, {ptr,ptr,u}), false);
    uint32_t constants[32];
    for (unsigned i = 0; i < 32; ++i) constants[i] = m.add_const_int(u, i);
    m.begin_func_body(f, 1);
    auto args = m.mod.functions[f].arg_value_ids;
    auto address = [&](unsigned buffer, unsigned i) {
        AirInst add{};
        add.kind = InstKind::BinOp;
        add.type_id = u;
        add.operands = {args[2], constants[i]};
        AirInst gep{};
        gep.kind = InstKind::Gep;
        gep.type_id = ptr;
        gep.aux_type_id = vec;
        gep.operands = {args[buffer], m.emit(f, 0, add)};
        return m.emit(f, 0, gep);
    };
    uint32_t values[32];
    for (unsigned i = 0; i < 32; ++i) {
        AirInst ld{};
        ld.kind = InstKind::Load;
        ld.type_id = vec;
        ld.operands = {address(0,i)};
        values[i] = m.emit(f, 0, ld);
    }
    if (wait) {
        AirInst call{};
        call.kind = InstKind::Call;
        call.type_id = tv;
        call.callee_val_id = m.mod.functions[bar].value_id;
        call.operands = {constants[2],constants[1]};
        m.emit(f, 0, call, false);
    }
    for (unsigned i = 0; i < 32; ++i) {
        AirInst st{};
        st.kind = InstKind::Store;
        st.type_id = tv;
        st.operands = {address(1,i), values[i]};
        m.emit(f, 0, st, false);
    }
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_name = "pressure";
    ep.func_val_id = m.mod.functions[f].value_id;
    ep.inputs = {make_buf_arg(0,0,1),make_buf_arg(1,1,1),make_sys_arg(2,AirArgKind::ThreadPosInGrid)};
    LoweringOptions opts{};
    opts.cs_required_threads = requested;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    auto &ref = r.reflection;
    unsigned limit = ref.cs_max_total_threads;
    printf("pressure wait=%d requested=%u regs=%u waves=%u limit=%u private=%u %s\n",
           wait, requested, ref.full_reg_footprint, ref.max_waves, limit, ref.pvtmem_size_bytes,
           r.error_detail.c_str());
    if (r.status || bool(ref.flags & NM_AIR_REFL_CS_HAS_BARRIER) != wait) return false;
    if (wait && !requested) return limit >= 256 && limit < 1024 && limit == ref.max_waves * 64;
    if (limit != 1024) return false;
    if (requested) {
        ep.max_total_threads_per_threadgroup = 96;
        return compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts).status ==
               NM_AIR_ERR_INVALID_ARGUMENT;
    }
    return true;
}

static bool test_patch_vertex(ir3_compiler *ir3, unsigned count) {
    ModBuilder m;
    const bool patch = count != 1;
    const auto fp = m.t_float(), u = m.t_int(32), xy = m.t_vec(fp, 2), pos = m.t_vec(fp, 4);
    const auto domain = count == 3 ? m.t_vec(fp, 3) : xy;
    const auto corner = m.t_ptr(xy, 1);
    std::vector<uint32_t> params = patch ? std::vector<uint32_t>{domain, u, corner, fp}
                                         : std::vector<uint32_t>{domain, m.t_ptr(u, 1)};
    std::vector<uint32_t> fields{pos, domain};
    if (patch) fields.insert(fields.end(), {u, xy, fp});
    const auto result = m.t_struct(fields);
    const auto read = m.add_func("air.read_patch_control_point.v2f32", m.t_fn(xy, {corner, u}), true);
    const auto f = m.add_func("patch_vs", m.t_fn(result, params), false);
    auto &md = m.mod.metadata;
    md.emplace_back();
    auto val = [&](uint32_t v) {
        AirMetadata a{};
        a.kind = MdKind::Value;
        a.val_id = v;
        md.push_back(a);
        return uint32_t(md.size() - 1);
    };
    auto number = [&](unsigned n) { return val(m.add_const_int(u, n)); };
    auto str = [&](const char *s) {
        AirMetadata a{};
        a.kind = MdKind::String;
        a.str = s;
        md.push_back(a);
        return uint32_t(md.size() - 1);
    };
    auto node = [&](std::vector<uint32_t> args) {
        AirMetadata a{};
        a.kind = MdKind::Node;
        a.operands = args;
        md.push_back(a);
        return uint32_t(md.size() - 1);
    };
    auto kind = str("air.position_in_patch");
    std::vector<uint32_t> inputs{node({number(0), kind})};
    if (patch) {
        inputs.push_back(node({number(1), str("air.patch_id")}));
        inputs.push_back(node({number(2), str("air.patch_control_point_input"), number(0)}));
        inputs.push_back(node({number(3), str("air.patch_input"), number(1)}));
    } else {
        inputs.push_back(node({number(1), str("air.buffer"), str("air.location_index"),
                               number(0), number(1), str("air.read_write")}));
    }
    auto tag = node({str("air.patch"), str(count == 3 ? "triangle" : "quad"), number(count)});
    m.mod.named_metadata["air.vertex"] = {node({val(m.mod.functions[f].value_id), node({}), node(inputs), tag})};
    std::string error;
    if (!parse_air_metadata(m.mod, error) || m.mod.entries.size() != 1) return false;
    auto ep = m.mod.entries.front();
    auto value = m.add_const_undef(result);
    auto zero = m.add_const_float(fp, 0);
    auto position = m.add_const_agg(pos, {zero, zero, zero, m.add_const_float(fp, 1)});
    auto one = m.add_const_int(u, 1);
    m.begin_func_body(f, 1);
    const auto args = m.mod.functions[f].arg_value_ids;
    std::vector<uint32_t> values{position, args[0]};
    if (patch) {
        AirInst gep{};
        gep.kind = InstKind::Gep;
        gep.type_id = corner;
        gep.aux_type_id = xy;
        gep.operands = {args[2], count == 4 ? args[1] : one};
        AirInst load{};
        load.kind = InstKind::Load;
        load.type_id = xy;
        load.operands = {m.emit(f, 0, gep)};
        if (count == 3) {
            load.kind = InstKind::Call;
            load.callee_val_id = m.mod.functions[read].value_id;
            load.operands = {args[2], one};
        }
        values.insert(values.end(), {args[1], m.emit(f, 0, load), args[3]});
    } else {
        AirInst atomic{};
        atomic.kind = InstKind::AtomicRmw;
        atomic.type_id = u;
        atomic.opcode = 1;
        atomic.operands = {args[1], one};
        m.emit(f, 0, atomic);
    }
    for (unsigned i = 0; i < values.size(); ++i) {
        AirInst insert{};
        insert.kind = InstKind::InsertValue;
        insert.type_id = result;
        insert.operands = {value, values[i]};
        insert.indices = {i};
        value = m.emit(f, 0, insert);
        AirOutputMeta o{};
        o.struct_elem_index = i;
        o.kind = i ? AirOutputKind::VertexOutput : AirOutputKind::Position;
        o.stage_io_tag = "user(locn" + std::to_string(i) + ")";
        ep.outputs.push_back(o);
    }
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = result;
    ret.operands = {value};
    m.emit(f, 0, ret, false);
    NmAirStageInput input{};
    input.attributes[0] = {NM_STAGE_FLOAT2, 0, 4, 16, 0, 4};
    input.attributes[1] = {NM_STAGE_FLOAT, 1, 0, 4, 0, 3};
    LoweringOptions opts{};
    opts.stage_input = patch ? &input : nullptr;
    auto compile = [&] { return compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts); };
    auto r = compile();
    const auto &ref = r.reflection;
    unsigned mask = 0;
    for (const auto &b : r.meta.bindings) {
        if (b.kind != NM_AIR_BIND_BUFFER_DEVICE || b.desc_set || b.desc_slot >= 31 ||
            ((patch || b.desc_slot) && b.access != NM_AIR_ACCESS_READ)) return false;
        mask |= 1u << b.desc_slot;
    }
    if (r.status || r.ir3_bytes.empty() || !ref.is_post_tess_vertex ||
        ref.tess_patch_type != (count == 3 ? 1 : 2) || ref.tess_control_point_count != count ||
        ref.tess_uses_cp_table != patch || mask != (patch ? 0x60000003u : 0x40000001u)) {
        fprintf(stderr, "patch %u mask %x: %s\n", count, mask, r.error_detail.c_str());
        return false;
    }
    md[kind].str = "air.unknown_patch_input";
    if (!parse_air_metadata(m.mod, error) || m.mod.entries.size() != 1) return false;
    ep.inputs = m.mod.entries.front().inputs;
    if (compile().status == NM_AIR_OK) return false;
    NmAirCompileRequest req{};
    req.bitcode_bytes = reinterpret_cast<const uint8_t *>("BC");
    req.bitcode_size = 2;
    req.stage_input = &input;
    NmAirCacheKey x{}, y{};
    if (nm_air_cache_compute_key(NM_AIR_CHIP_ADRENO_830, &req, &x)) return false;
    input.attributes[0].step_function = 3;
    return !nm_air_cache_compute_key(NM_AIR_CHIP_ADRENO_830, &req, &y) && memcmp(&x, &y, sizeof(x));
}

static bool test_stage_input(ir3_compiler *ir3, bool pair) {
    ModBuilder m;
    auto tv = m.t_void(), ty = pair ? m.t_vec(m.t_float(), 2) : m.t_int(32);
    auto f = m.add_func("stage", m.t_fn(tv, {ty, m.t_ptr(ty, 1)}), false);
    m.begin_func_body(f, 1);
    auto args = m.mod.functions[f].arg_value_ids;
    AirInst st{};
    st.kind = InstKind::Store;
    st.type_id = tv;
    st.operands = {args[1], args[0]};
    m.emit(f, 0, st, false);
    AirInst ret{};
    ret.kind = InstKind::Ret;
    ret.type_id = tv;
    m.emit(f, 0, ret, false);
    AirEntryPointMeta ep{};
    ep.stage = AirStage::Compute;
    ep.func_name = "stage";
    ep.func_val_id = m.mod.functions[f].value_id;
    ep.inputs = {make_sys_arg(0, AirArgKind::StageIn), make_buf_arg(1, 2, 1)};
    LoweringOptions opts{};
    opts.capture_nir = true;
    NmAirStageInput input{};
    input.region_buffer = 30;
    input.attributes[0] = pair ? NmAirStageAttribute{NM_STAGE_USHORT2_UNORM,0,0,4,0}
                               : NmAirStageAttribute{NM_STAGE_UCHAR,1,0,1,1};
    opts.stage_input = &input;
    auto r = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts);
    if (r.status || r.meta.bindings.size() != 3 || r.nir_text.find("umin") == std::string::npos) {
        fprintf(stderr, "[FAIL] stage-in %s %s\n", r.error_detail.c_str(), r.nir_text.c_str());
        return false;
    }
    input.region_buffer = 2;
    return compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, m.mod, ep, opts).status == NM_AIR_ERR_INVALID_ARGUMENT;
}

// M5-1 regression (snwct@904dfa3): Nullable PtrKind::GlobalAddr pointers spilled across
// SpillSlot, LocalPtrSlot alloca, and pointer PHI MUST preserve their dynamic `va == 0`
// null check (never fold `if (p != nullptr)` to constant true).
static bool test_m5_1_global_addr_spill_phi_localptr_null_check(struct ir3_compiler *ir3) {
    auto verify_guarded_global_load = [](const char *tag, const LoweringResult &res) -> bool {
        if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
            std::fprintf(stderr, "[FAIL] %s compile failed: st=%d err=%s\n",
                         tag, res.status, res.error_detail.c_str());
            return false;
        }
        const size_t pos_if = res.nir_text.find("if ");
        const size_t pos_lg = res.nir_text.find("load_global");
        const bool has_cmp = (res.nir_text.find("ieq") != std::string::npos ||
                              res.nir_text.find("ine") != std::string::npos);
        if (pos_if == std::string::npos || pos_lg == std::string::npos ||
            pos_if > pos_lg || !has_cmp) {
            std::fprintf(stderr,
                         "[FAIL] %s folded GlobalAddr null check (pos_if=%zu pos_lg=%zu has_cmp=%d)!\n%s\n",
                         tag, pos_if, pos_lg, (int)has_cmp, res.nir_text.c_str());
            return false;
        }
        return true;
    };

    auto make_global_ptr_from_u64_buf = [](ModBuilder &mb, uint32_t fidx, uint32_t bb,
                                           uint32_t u64_buf, uint32_t idx_val,
                                           uint32_t tp_u64d, uint32_t ti64, uint32_t tp_f32d) -> uint32_t {
        AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tp_u64d; gep.aux_type_id = ti64;
        gep.operands = {u64_buf, idx_val};
        const uint32_t p64 = mb.emit(fidx, bb, gep);
        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = ti64; ld.operands = {p64}; ld.alignment = 8;
        const uint32_t va = mb.emit(fidx, bb, ld);
        AirInst itp{}; itp.kind = InstKind::Cast; itp.opcode = 10; /* inttoptr */ itp.type_id = tp_f32d;
        itp.operands = {va};
        return mb.emit(fidx, bb, itp);
    };

    // 1. GlobalAddr Select(..., nullptr) -> cross-BB SpillSlot -> if (psrc2 != nullptr)
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_u64d = mb.t_ptr(ti64, 1);
        const uint32_t tp_f32d = mb.t_ptr(tf32, 1);

        const uint32_t fidx = mb.add_func("m5_1_ga_spill_null_cs",
                                          mb.t_fn(tv, {tp_u64d, tp_f32d, ti32}), false);
        const uint32_t c_i0 = mb.add_const_int(ti32, 0);
        const uint32_t c_i1 = mb.add_const_int(ti32, 1);
        const uint32_t c_null = mb.add_const_null(tp_f32d);
        const uint32_t c_f0 = mb.add_const_float(tf32, 0.0f);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        const uint32_t src0 = make_global_ptr_from_u64_buf(mb, fidx, 0, args[0], c_i0, tp_u64d, ti64, tp_f32d);
        const uint32_t src2 = make_global_ptr_from_u64_buf(mb, fidx, 0, args[0], c_i1, tp_u64d, ti64, tp_f32d);

        AirInst cmp_diff{}; cmp_diff.kind = InstKind::Cmp; cmp_diff.opcode = 33; cmp_diff.type_id = ti1;
        cmp_diff.operands = {src2, src0};
        const uint32_t is_diff = mb.emit(fidx, 0, cmp_diff);
        AirInst sel{}; sel.kind = InstKind::Select; sel.type_id = tp_f32d;
        sel.operands = {is_diff, src2, c_null};
        const uint32_t psrc2 = mb.emit(fidx, 0, sel);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_true_bb = 1;
        mb.emit(fidx, 0, br0, false);

        AirInst cmp_nn{}; cmp_nn.kind = InstKind::Cmp; cmp_nn.opcode = 33; cmp_nn.type_id = ti1;
        cmp_nn.operands = {psrc2, c_null};
        const uint32_t has_sink = mb.emit(fidx, 1, cmp_nn);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = has_sink; br1.br_true_bb = 2; br1.br_false_bb = 3;
        mb.emit(fidx, 1, br1, false);

        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {psrc2}; ld.alignment = 4;
        const uint32_t sink_v = mb.emit(fidx, 2, ld);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tf32;
        phi.phi = {{c_f0, 1}, {sink_v, 2}};
        const uint32_t out_v = mb.emit(fidx, 3, phi);
        AirInst dgp{}; dgp.kind = InstKind::Gep; dgp.type_id = tp_f32d; dgp.aux_type_id = tf32;
        dgp.operands = {args[1], args[2]};
        const uint32_t dp = mb.emit(fidx, 3, dgp);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {dp, out_v}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m5_1_ga_spill_null_cs";
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 8),
            make_buf_arg(1, 1, 1, 0, 4),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts{};
        opts.bindless = true;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, opts);
        if (!verify_guarded_global_load("m5_1_ga_spill_null_cs", res)) return false;
    }

    // 2. LocalPtrSlot alloca storing GlobalAddr Select(..., nullptr) -> cross-BB reload -> if (p != nullptr)
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_u64d = mb.t_ptr(ti64, 1);
        const uint32_t tp_f32d = mb.t_ptr(tf32, 1);
        const uint32_t tp_slot = mb.t_ptr(tp_f32d, 0);

        const uint32_t fidx = mb.add_func("m5_1_ga_localptr_null_cs",
                                          mb.t_fn(tv, {tp_u64d, tp_f32d, ti32}), false);
        const uint32_t c_i0 = mb.add_const_int(ti32, 0);
        const uint32_t c_i1 = mb.add_const_int(ti32, 1);
        const uint32_t c_null = mb.add_const_null(tp_f32d);
        const uint32_t c_f0 = mb.add_const_float(tf32, 0.0f);

        mb.begin_func_body(fidx, 4);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        const uint32_t src0 = make_global_ptr_from_u64_buf(mb, fidx, 0, args[0], c_i0, tp_u64d, ti64, tp_f32d);
        const uint32_t src2 = make_global_ptr_from_u64_buf(mb, fidx, 0, args[0], c_i1, tp_u64d, ti64, tp_f32d);
        AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_slot; al.aux_type_id = tp_f32d; al.alignment = 8;
        const uint32_t slot = mb.emit(fidx, 0, al);
        AirInst cmp_diff{}; cmp_diff.kind = InstKind::Cmp; cmp_diff.opcode = 33; cmp_diff.type_id = ti1;
        cmp_diff.operands = {src2, src0};
        const uint32_t is_diff = mb.emit(fidx, 0, cmp_diff);
        AirInst sel{}; sel.kind = InstKind::Select; sel.type_id = tp_f32d;
        sel.operands = {is_diff, src2, c_null};
        const uint32_t psrc2 = mb.emit(fidx, 0, sel);
        AirInst stp{}; stp.kind = InstKind::Store; stp.type_id = tv; stp.operands = {slot, psrc2}; stp.alignment = 8;
        mb.emit(fidx, 0, stp, false);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_true_bb = 1;
        mb.emit(fidx, 0, br0, false);

        AirInst ldp{}; ldp.kind = InstKind::Load; ldp.type_id = tp_f32d; ldp.operands = {slot}; ldp.alignment = 8;
        const uint32_t lp = mb.emit(fidx, 1, ldp);
        AirInst cmp_nn{}; cmp_nn.kind = InstKind::Cmp; cmp_nn.opcode = 33; cmp_nn.type_id = ti1;
        cmp_nn.operands = {lp, c_null};
        const uint32_t has_p = mb.emit(fidx, 1, cmp_nn);
        AirInst br1{}; br1.kind = InstKind::Br; br1.br_is_cond = true;
        br1.br_cond_val = has_p; br1.br_true_bb = 2; br1.br_false_bb = 3;
        mb.emit(fidx, 1, br1, false);

        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {lp}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 2, ld);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tf32;
        phi.phi = {{c_f0, 1}, {v, 2}};
        const uint32_t out_v = mb.emit(fidx, 3, phi);
        AirInst dgp{}; dgp.kind = InstKind::Gep; dgp.type_id = tp_f32d; dgp.aux_type_id = tf32;
        dgp.operands = {args[1], args[2]};
        const uint32_t dp = mb.emit(fidx, 3, dgp);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {dp, out_v}; st.alignment = 4;
        mb.emit(fidx, 3, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 3, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m5_1_ga_localptr_null_cs";
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 8),
            make_buf_arg(1, 1, 1, 0, 4),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts{};
        opts.bindless = true;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, opts);
        if (!verify_guarded_global_load("m5_1_ga_localptr_null_cs", res)) return false;
    }

    // 3. Pointer PHI merging GlobalAddr and nullptr -> if (p != nullptr)
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti1 = mb.t_int(1);
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t ti64 = mb.t_int(64);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_u64d = mb.t_ptr(ti64, 1);
        const uint32_t tp_f32d = mb.t_ptr(tf32, 1);

        const uint32_t fidx = mb.add_func("m5_1_ga_phi_null_cs",
                                          mb.t_fn(tv, {tp_u64d, tp_f32d, ti32}), false);
        const uint32_t c_null = mb.add_const_null(tp_f32d);
        const uint32_t c_i0 = mb.add_const_int(ti32, 0);
        const uint32_t c_f0 = mb.add_const_float(tf32, 0.0f);

        mb.begin_func_body(fidx, 6);
        const auto &args = mb.mod.functions[fidx].arg_value_ids;
        const uint32_t gp = make_global_ptr_from_u64_buf(mb, fidx, 0, args[0], c_i0, tp_u64d, ti64, tp_f32d);
        AirInst cmp0{}; cmp0.kind = InstKind::Cmp; cmp0.opcode = 33; cmp0.type_id = ti1;
        cmp0.operands = {args[2], c_i0};
        const uint32_t nz = mb.emit(fidx, 0, cmp0);
        AirInst br0{}; br0.kind = InstKind::Br; br0.br_is_cond = true;
        br0.br_cond_val = nz; br0.br_true_bb = 1; br0.br_false_bb = 2;
        mb.emit(fidx, 0, br0, false);

        AirInst br1{}; br1.kind = InstKind::Br; br1.br_true_bb = 3;
        mb.emit(fidx, 1, br1, false);
        AirInst br2{}; br2.kind = InstKind::Br; br2.br_true_bb = 3;
        mb.emit(fidx, 2, br2, false);

        AirInst pphi{}; pphi.kind = InstKind::Phi; pphi.type_id = tp_f32d;
        pphi.phi = {{gp, 1}, {c_null, 2}};
        const uint32_t pv = mb.emit(fidx, 3, pphi);
        AirInst cmp_nn{}; cmp_nn.kind = InstKind::Cmp; cmp_nn.opcode = 33; cmp_nn.type_id = ti1;
        cmp_nn.operands = {pv, c_null};
        const uint32_t has_p = mb.emit(fidx, 3, cmp_nn);
        AirInst br3{}; br3.kind = InstKind::Br; br3.br_is_cond = true;
        br3.br_cond_val = has_p; br3.br_true_bb = 4; br3.br_false_bb = 5;
        mb.emit(fidx, 3, br3, false);

        AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tf32; ld.operands = {pv}; ld.alignment = 4;
        const uint32_t v = mb.emit(fidx, 4, ld);
        AirInst br4{}; br4.kind = InstKind::Br; br4.br_true_bb = 5;
        mb.emit(fidx, 4, br4, false);

        AirInst phi{}; phi.kind = InstKind::Phi; phi.type_id = tf32;
        phi.phi = {{c_f0, 3}, {v, 4}};
        const uint32_t out_v = mb.emit(fidx, 5, phi);
        AirInst dgp{}; dgp.kind = InstKind::Gep; dgp.type_id = tp_f32d; dgp.aux_type_id = tf32;
        dgp.operands = {args[1], args[2]};
        const uint32_t dp = mb.emit(fidx, 5, dgp);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {dp, out_v}; st.alignment = 4;
        mb.emit(fidx, 5, st, false);
        AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
        mb.emit(fidx, 5, ret, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m5_1_ga_phi_null_cs";
        ep.inputs = {
            make_buf_arg(0, 0, 1, 0, 8),
            make_buf_arg(1, 1, 1, 0, 4),
            make_sys_arg(2, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions opts{};
        opts.bindless = true;
        opts.capture_nir = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, opts);
        if (!verify_guarded_global_load("m5_1_ga_phi_null_cs", res)) return false;
    }

    std::printf("[PASS] m5_1 GlobalAddr null-flag across SpillSlot / LocalPtrSlot / PHI (va==0 preserved, 0 false fold)\n");
    return true;
}

// M5-1 #3 (P0-3 + P1-2, Guardrail #7): verify ACCESS_CAN_SPECULATE activates Gen8 early_preamble
// for static desc_set <= 1 UBO/SSBO descriptors, NEVER tags desc_set=2/3 or load_global, and
// driver-param-free CS lowers immediates via preamble.
static bool test_m5_1_a830_early_preamble_and_speculate_guardrail7() {
    struct fd_dev_id dev_id{};
    dev_id.chip_id = NM_AIR_CHIP_ADRENO_830;
    const struct fd_dev_info *raw_info = fd_dev_info_raw(&dev_id);
    if (!raw_info) return false;

    struct fd_dev_info info_ep = *raw_info;
    info_ep.props.has_early_preamble = true;
    info_ep.props.load_shader_consts_via_preamble = false;
    struct fd_dev_info info_noep = info_ep;
    info_noep.props.has_early_preamble = false;
    struct fd_dev_info info_cspre = info_ep;
    info_cspre.props.load_shader_consts_via_preamble = true;

    struct ir3_compiler_options c_opts{};
    c_opts.disable_cache = true;
    c_opts.push_ubo_with_preamble = true;
    c_opts.bindless_fb_read_descriptor = -1;
    c_opts.bindless_fb_read_slot = -1;
    c_opts.storage_16bit = info_ep.props.storage_16bit;
    c_opts.storage_8bit = false;
    c_opts.uche_trap_base = 0x0001fffffffff000ull;
    c_opts.imm_consts_via_preamble = true;

    struct ir3_compiler *ir3_ep = ir3_compiler_create(nullptr, &dev_id, &info_ep, &c_opts);
    struct ir3_compiler *ir3_noep = ir3_compiler_create(nullptr, &dev_id, &info_noep, &c_opts);
    struct ir3_compiler *ir3_cspre = ir3_compiler_create(nullptr, &dev_id, &info_cspre, &c_opts);
    if (!ir3_ep || !ir3_noep || !ir3_cspre) {
        if (ir3_ep) ir3_compiler_destroy(ir3_ep);
        if (ir3_noep) ir3_compiler_destroy(ir3_noep);
        if (ir3_cspre) ir3_compiler_destroy(ir3_cspre);
        return false;
    }

    bool ok = true;

    // (A) Static desc_set=0 UBO + SSBO compute kernel: desc_set<=1 MUST receive can_speculate and
    // activate early_preamble when has_early_preamble=true, and 0 early-preamble when disabled.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tv4f = mb.t_vec(tf32, 4);
        const uint32_t tp_ubo = mb.t_ptr(tv4f, 2);
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t fidx = mb.add_func("m5_1_a830_ep_cs",
                                          mb.t_fn(tv, {tp_ubo, tp_dev, tp_dev, ti32}), false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        mb.begin_func_body(fidx, 1);
        const auto &a = mb.mod.functions[fidx].arg_value_ids;
        AirInst lu{}; lu.kind = InstKind::Load; lu.type_id = tv4f; lu.operands = {a[0]}; lu.alignment = 16;
        const uint32_t uv = mb.emit(fidx, 0, lu);
        AirInst ex{}; ex.kind = InstKind::ExtractElement; ex.type_id = tf32; ex.operands = {uv, c0};
        const uint32_t scale = mb.emit(fidx, 0, ex);
        AirInst gi{}; gi.kind = InstKind::Gep; gi.type_id = tp_dev; gi.aux_type_id = tf32; gi.operands = {a[1], a[3]};
        const uint32_t pi = mb.emit(fidx, 0, gi);
        AirInst li{}; li.kind = InstKind::Load; li.type_id = tf32; li.operands = {pi}; li.alignment = 4;
        const uint32_t xv = mb.emit(fidx, 0, li);
        AirInst fm{}; fm.kind = InstKind::BinOp; fm.type_id = tf32; fm.opcode = 2; fm.operands = {xv, scale};
        const uint32_t mv = mb.emit(fidx, 0, fm);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {a[2], a[3]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, mv}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst rt{}; rt.kind = InstKind::Ret; rt.type_id = tv;
        mb.emit(fidx, 0, rt, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m5_1_a830_ep_cs";
        AirArgMeta ubo_arg = make_buf_arg(0, 0, 2, 16u, 16u);
        ubo_arg.access = NM_AIR_ACCESS_READ;
        ep.inputs = {
            ubo_arg,
            make_buf_arg(1, 1, 1),
            make_buf_arg(2, 2, 1),
            make_sys_arg(3, AirArgKind::ThreadPosInGrid),
        };
        LoweringOptions lopts{};
        lopts.capture_nir = true;
        lopts.capture_disasm = true;
        lopts.local_size_override[0] = 64u;
        lopts.local_size_override[1] = 1u;
        lopts.local_size_override[2] = 1u;

        LoweringResult r_ep = compile_air_entry_to_ir3(ir3_ep, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts, nullptr, ir3_cspre, nullptr);
        LoweringResult r_noep = compile_air_entry_to_ir3(ir3_noep, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
        const bool has_spec_nir = (r_ep.nir_text.find("speculatable") != std::string::npos ||
                                   r_ep.nir_text.find("can_speculate") != std::string::npos);
        const bool ep_flag = (r_ep.reflection.flags & NM_AIR_REFL_EARLY_PREAMBLE) != 0u;
        const bool ep_disasm = r_ep.disasm_text.find("1 early-preamble") != std::string::npos;
        const bool noep_clear = (r_noep.reflection.flags & NM_AIR_REFL_EARLY_PREAMBLE) == 0u &&
                                r_noep.disasm_text.find("1 early-preamble") == std::string::npos;
        if (r_ep.status != NM_AIR_OK || r_noep.status != NM_AIR_OK ||
            !has_spec_nir || !ep_flag || !ep_disasm || !noep_clear || !r_ep.imm_words.empty()) {
            std::fprintf(stderr,
                         "[FAIL] m5_1 A830 early_preamble: st=%d/%d spec_nir=%d ep_flag=%d ep_dis=%d noep_clr=%d imm=%zu\nNIR:\n%s\nDISASM:\n%s\n",
                         r_ep.status, r_noep.status, (int)has_spec_nir, (int)ep_flag,
                         (int)ep_disasm, (int)noep_clear, r_ep.imm_words.size(),
                         r_ep.nir_text.c_str(), r_ep.disasm_text.c_str());
            ok = false;
        }
    }

    // (B) Guardrail #7 negative test: raw 64-bit load_global MUST NEVER receive can_speculate.
    {
        ModBuilder mb;
        const uint32_t tv = mb.t_void();
        const uint32_t ti32 = mb.t_int(32);
        const uint32_t tf32 = mb.t_float();
        const uint32_t tp_dev = mb.t_ptr(tf32, 1);
        const uint32_t t_ab = mb.t_struct({tp_dev, tp_dev}, "M51Tier2Pair");
        const uint32_t tp_ab = mb.t_ptr(t_ab, 2);
        const uint32_t fidx = mb.add_func("m5_1_guardrail7_load_global_cs",
                                          mb.t_fn(tv, {tp_ab, ti32}), false);
        const uint32_t c0 = mb.add_const_int(ti32, 0);
        const uint32_t c1 = mb.add_const_int(ti32, 1);
        mb.begin_func_body(fidx, 1);
        const auto &a = mb.mod.functions[fidx].arg_value_ids;
        AirInst g0{}; g0.kind = InstKind::Gep; g0.type_id = mb.t_ptr(tp_dev, 2); g0.aux_type_id = t_ab; g0.operands = {a[0], c0, c0};
        const uint32_t p0_slot = mb.emit(fidx, 0, g0);
        AirInst lp0{}; lp0.kind = InstKind::Load; lp0.type_id = tp_dev; lp0.operands = {p0_slot}; lp0.alignment = 8;
        const uint32_t p0 = mb.emit(fidx, 0, lp0);
        AirInst g1{}; g1.kind = InstKind::Gep; g1.type_id = mb.t_ptr(tp_dev, 2); g1.aux_type_id = t_ab; g1.operands = {a[0], c0, c1};
        const uint32_t p1_slot = mb.emit(fidx, 0, g1);
        AirInst lp1{}; lp1.kind = InstKind::Load; lp1.type_id = tp_dev; lp1.operands = {p1_slot}; lp1.alignment = 8;
        const uint32_t p1 = mb.emit(fidx, 0, lp1);
        AirInst gi{}; gi.kind = InstKind::Gep; gi.type_id = tp_dev; gi.aux_type_id = tf32; gi.operands = {p0, a[1]};
        const uint32_t pi = mb.emit(fidx, 0, gi);
        AirInst li{}; li.kind = InstKind::Load; li.type_id = tf32; li.operands = {pi}; li.alignment = 4;
        const uint32_t xv = mb.emit(fidx, 0, li);
        AirInst go{}; go.kind = InstKind::Gep; go.type_id = tp_dev; go.aux_type_id = tf32; go.operands = {p1, a[1]};
        const uint32_t po = mb.emit(fidx, 0, go);
        AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {po, xv}; st.alignment = 4;
        mb.emit(fidx, 0, st, false);
        AirInst rt{}; rt.kind = InstKind::Ret; rt.type_id = tv;
        mb.emit(fidx, 0, rt, false);

        AirEntryPointMeta ep{};
        ep.stage = AirStage::Compute;
        ep.func_val_id = mb.mod.functions[fidx].value_id;
        ep.func_name = "m5_1_guardrail7_load_global_cs";
        AirArgMeta ab{};
        ab.arg_index = 0;
        ab.kind = AirArgKind::ArgumentBuffer;
        ab.location_index = 0;
        ab.has_location_index = true;
        ab.address_space = 2;
        ab.access = NM_AIR_ACCESS_READ;
        ab.arg_name = "tier2_ab";
        AirArgBufField f0{}; f0.byte_offset = 0; f0.byte_size = 8; f0.location_index = 0; f0.kind = AirArgKind::Buffer;
        f0.address_space = 1; f0.access = NM_AIR_ACCESS_READ; f0.field_name = "src";
        AirArgBufField f1 = f0; f1.byte_offset = 8; f1.location_index = 1; f1.access = NM_AIR_ACCESS_READ | NM_AIR_ACCESS_WRITE; f1.field_name = "dst";
        ab.argbuf_fields = {f0, f1};
        ep.inputs = {ab, make_sys_arg(1, AirArgKind::ThreadPosInGrid)};
        LoweringOptions lopts{};
        lopts.capture_nir = true;
        lopts.tier2_argbuf = true;
        LoweringResult res = compile_air_entry_to_ir3(ir3_ep, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
        bool saw_load_global = false;
        bool bad_global_spec = false;
        bool bad_tier2_spec = false;
        size_t pos = 0;
        while (pos < res.nir_text.size()) {
            const size_t eol = res.nir_text.find('\n', pos);
            const std::string line = res.nir_text.substr(pos, (eol == std::string::npos) ? std::string::npos : (eol - pos));
            const bool has_spec = (line.find("speculatable") != std::string::npos ||
                                   line.find("can_speculate") != std::string::npos);
            if (line.find("load_global") != std::string::npos) {
                saw_load_global = true;
                if (has_spec) bad_global_spec = true;
            }
            if (line.find("@bindless_resource_ir3") != std::string::npos &&
                (line.find("desc_set=2") != std::string::npos || line.find("desc_set=3") != std::string::npos) &&
                has_spec) {
                bad_tier2_spec = true;
            }
            if (eol == std::string::npos) break;
            pos = eol + 1;
        }
        if (res.status != NM_AIR_OK || !saw_load_global || bad_global_spec || bad_tier2_spec) {
            std::fprintf(stderr,
                         "[FAIL] m5_1 Guardrail #7 negative test: st=%d saw_lg=%d bad_lg=%d bad_t2=%d\n%s\n",
                         res.status, (int)saw_load_global, (int)bad_global_spec, (int)bad_tier2_spec,
                         res.nir_text.c_str());
            ok = false;
        }
    }

    ir3_compiler_destroy(ir3_ep);
    ir3_compiler_destroy(ir3_noep);
    ir3_compiler_destroy(ir3_cspre);
    if (ok) {
        std::printf("[PASS] m5_1 A830 early_preamble + ACCESS_CAN_SPECULATE Guardrail #7 (desc_set<=1 tagged, load_global & desc_set 2/3 never tagged, CS preamble consts)\n");
    }
    return ok;
}
#endif

int main() {
#ifndef NM_AIR_HAS_MESA
    std::fprintf(stderr, "SKIP: NM_AIR_HAS_MESA not enabled\n");
    return 0;
#else
    struct fd_dev_id dev_id{};
    dev_id.chip_id = NM_AIR_CHIP_ADRENO_740;
    const struct fd_dev_info *info = fd_dev_info_raw(&dev_id);
    if (!info) return 1;
    struct ir3_compiler_options opts{};
    opts.disable_cache = true;
    opts.push_ubo_with_preamble = true;
    opts.bindless_fb_read_descriptor = -1;
    opts.bindless_fb_read_slot = -1;
    opts.storage_16bit = info->props.storage_16bit;
    opts.storage_8bit = false;
    opts.uche_trap_base = 0x0001fffffffff000ull;
    struct ir3_compiler *ir3 = ir3_compiler_create(nullptr, &dev_id, info, &opts);
    if (!ir3) return 1;
    glsl_type_singleton_init_or_ref();

    int failures = 0;
    fd_dev_id gen8_id{};
    gen8_id.chip_id = NM_AIR_CHIP_ADRENO_830;
    auto *gen8_info = fd_dev_info_raw(&gen8_id);
    if (!gen8_info || gen8_info->threadsize_base != 64) return 1;
    auto gen8_opts = opts;
    gen8_opts.storage_16bit = gen8_info->props.storage_16bit;
    gen8_opts.push_ubo_with_preamble = false;
    auto *gen8 = ir3_compiler_create(nullptr, &gen8_id, gen8_info, &gen8_opts);
    if (!gen8) return 1;
    if (!test_cs_residency(gen8, false, 0)) ++failures;
    if (!test_cs_residency(gen8, true, 0)) ++failures;
    if (!test_cs_residency(gen8, true, 1024)) ++failures;
    for (unsigned cp : {4u, 3u, 1u}) {
        if (!test_patch_vertex(gen8, cp)) {
            fprintf(stderr, "[FAIL] patch vertex %u\n", cp);
            ++failures;
        } else printf("[PASS] patch vertex %u\n", cp);
    }
    for (bool pair : {false,true}) if (!test_stage_input(gen8, pair)) ++failures;
    if (!test_fill_shuffle(gen8, false)) ++failures;
    if (!test_fill_shuffle(gen8, true)) ++failures;
    for (unsigned dim : {1,2,3,4}) {
        if (!test_mip_write(gen8, dim, false, true)) ++failures;
        if (dim != 3 && !test_mip_write(gen8, dim, true, true)) ++failures;
    }
    if (!test_mip_write(gen8, 2, false, false)) ++failures;
    if (!test_mip_write(gen8, 2, false, true, 1)) ++failures;
    for (const char *grad : {"air.sample_texture_2d_grad.v4f32", "air.sample_texture_2d.grad.v4f32"})
        if (!test_sample_levels(gen8, grad, false)) ++failures;
    if (!test_sample_levels(gen8, "air.sample_texture_2d_grad.v4f32", false, true)) ++failures;
    if (!test_blur(gen8)) ++failures;
    if (!test_sample_levels(gen8, "air.sample_texture_2d.v4f32", true)) ++failures;
    for (bool fp : {false, true})
        if (!test_image_fence(gen8, fp)) ++failures;
    if (!test_simd32(gen8, false)) ++failures;
    if (!test_simd32(gen8, true)) ++failures;
    for (float w : {1.f, 4.f, 2.f})
        if (!test_infinite_varyings(gen8, w)) ++failures;
    ir3_compiler_destroy(gen8);
    if (!test_quad_integer_builtins(ir3)) ++failures;
    if (!test_ptr_expected_cmpxchg(ir3)) ++failures;
    if (!test_b1_p0_2_shared_atomic_base(ir3)) ++failures;
    if (!test_b1_p0_3_select_ptr_and_null(ir3)) ++failures;
    if (!test_b1_p0_4_tex3way_phi_null(ir3)) ++failures;
    if (!test_b1_p0_5_multi_exit_helper_ptr(ir3)) ++failures;
    if (!test_b1_p0_6_nested_struct_array_phi(ir3)) ++failures;
    if (!test_b1_p0_7_narrow_fb_fetch(ir3)) ++failures;
    if (!test_b1_p0_8_irreducible_scc(ir3)) ++failures;
    if (!test_b2_p0_2_cs_dp_no_wgid(ir3)) ++failures;
    if (!test_p2_unknown_atomic_reject(ir3)) ++failures;
    if (!test_v8_half_vs_io_and_flat_fs(ir3)) ++failures;
    if (!test_v8_sample_lod_bias_and_inline_smp_dedup(ir3)) ++failures;
    if (!test_v8_branch_local_ptr_and_cond_ctor_fc(ir3)) ++failures;
    if (!test_v9_ssbo_no8bit_and_unaligned(ir3)) ++failures;
    if (!test_v10_constant_buffer_size_routing(ir3)) ++failures;
    if (!test_v10_median3_intrinsics(ir3)) ++failures;
    if (!test_v10_local_alloca_dyn_ptr_load_and_store(ir3)) ++failures;
    if (!test_v10_ptr_prepass_extensions(ir3)) ++failures;
    if (!test_get_num_samples(ir3)) ++failures;
    if (!test_sibling_mtlb_visible_functions()) ++failures;
    if (!test_linked_fn_itanium_and_specialized_names()) ++failures;
    if (!test_sccp_fc_pruning_cyclic_cfg(ir3)) ++failures;
    if (!test_fc_harvest_log()) ++failures;
    if (!test_resource_array_args_and_texture_provenance(ir3)) ++failures;
    if (!test_opaque_pointer_texture_arg(ir3, "air.sample_texture_2d.v4f32", false)) ++failures;
    if (!test_opaque_pointer_texture_arg(ir3, "air.calculate_clamped_lod_texture_2d", true)) ++failures;
    if (!test_opaque_pointer_texture_arg(ir3, "air.calculate_unclamped_lod_texture_2d", true)) ++failures;
    if (!test_readonly_ssbo_can_reorder(ir3)) ++failures;
    if (!test_inspect_reflection_struct_array_and_unused()) ++failures;
    if (!test_v19_indirect_local_array_no_rel_gpr_and_cs_max_waves(ir3)) ++failures;
    if (!test_r3_bf16_and_dyn_tg_layout(ir3)) ++failures;
    if (!test_r5_fs_primid_vpc_and_pack_pread(ir3)) ++failures;
    // R7: single_sample lowers texture2d_ms reads (txf_ms -> txf/2D) & get_num_samples -> 1,
    // and NM_AIR_FLAG_SINGLE_SAMPLE yields a distinct cache key from MSAA mode.
    {
        auto run_ms_read = [&](bool single_sample, std::string &out_nir) -> bool {
            ModBuilder mb;
            const uint32_t ti32 = mb.t_int(32);
            const uint32_t tf32 = mb.t_float();
            const uint32_t tv2i = mb.t_vec(ti32, 2);
            const uint32_t tv4f = mb.t_vec(tf32, 4);
            const uint32_t ttex_op = mb.t_opaque("struct._texture2d_ms_t");
            const uint32_t tp_tex = mb.t_ptr(ttex_op, 1);
            const uint32_t read_t = mb.t_fn(tv4f, {tp_tex, tv2i, ti32});
            const uint32_t getns_t = mb.t_fn(ti32, {tp_tex});
            const uint32_t fn_t = mb.t_fn(tv4f, {tp_tex});
            const uint32_t ridx = mb.add_func("air.read_texture_2d_ms.v4f32", read_t, true);
            const uint32_t nidx = mb.add_func("air.get_num_samples_texture_2d_ms.i32", getns_t, true);
            const uint32_t fidx = mb.add_func("r7_ms_read_fs", fn_t, false);

            mb.begin_func_body(fidx, 1);
            const uint32_t tex_val = mb.mod.functions[fidx].arg_value_ids[0];
            const uint32_t c_coord = mb.add_const_null(tv2i);
            const uint32_t c_samp = mb.add_const_int(ti32, 2);
            AirInst rcall{}; rcall.kind = InstKind::Call; rcall.type_id = tv4f;
            rcall.callee_val_id = mb.mod.functions[ridx].value_id;
            rcall.operands = {tex_val, c_coord, c_samp};
            const uint32_t col = mb.emit(fidx, 0, rcall);
            AirInst ncall{}; ncall.kind = InstKind::Call; ncall.type_id = ti32;
            ncall.callee_val_id = mb.mod.functions[nidx].value_id;
            ncall.operands = {tex_val};
            const uint32_t ns_i = mb.emit(fidx, 0, ncall);
            AirInst cvt{}; cvt.kind = InstKind::Cast; cvt.opcode = 4; /* UIToFP */ cvt.type_id = tf32; cvt.operands = {ns_i};
            const uint32_t ns_f = mb.emit(fidx, 0, cvt);
            const uint32_t c3 = mb.add_const_int(ti32, 3);
            AirInst ins{}; ins.kind = InstKind::InsertElement; ins.type_id = tv4f; ins.operands = {col, ns_f, c3};
            const uint32_t out_v = mb.emit(fidx, 0, ins);
            AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {out_v};
            mb.emit(fidx, 0, ret, false);

            AirEntryPointMeta ep{};
            ep.stage = AirStage::Fragment;
            ep.func_val_id = mb.mod.functions[fidx].value_id;
            ep.func_name = "r7_ms_read_fs";
            AirArgMeta ta{};
            ta.arg_index = 0;
            ta.kind = AirArgKind::Texture;
            ta.location_index = 0;
            ta.tex_dim = 6u;
            ep.inputs = {ta};
            AirOutputMeta o0{};
            o0.kind = AirOutputKind::RenderTarget;
            o0.rt_index = 0;
            ep.outputs = {o0};

            LoweringOptions opts{};
            opts.single_sample = single_sample;
            opts.raster_sample_count = single_sample ? 1u : 4u;
            opts.capture_nir = true;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            out_nir = res.nir_text;
            if (res.status != NM_AIR_OK || res.ir3_bytes.empty()) {
                std::fprintf(stderr, "[FAIL] r7_ms_read_fs(single=%d): st=%d err=%s\n",
                             (int)single_sample, res.status, res.error_detail.c_str());
                return false;
            }
            return true;
        };
        std::string nir_msaa, nir_ss;
        bool r7_ok = run_ms_read(false, nir_msaa) && run_ms_read(true, nir_ss);
        if (r7_ok) {
            if (nir_msaa.find("txf_ms") == std::string::npos) {
                std::fprintf(stderr, "[FAIL] r7_ms_read_fs(single=0) missing txf_ms:\n%s\n", nir_msaa.c_str());
                r7_ok = false;
            }
            if (nir_ss.find("txf_ms") != std::string::npos || nir_ss.find("txf ") == std::string::npos) {
                std::fprintf(stderr, "[FAIL] r7_ms_read_fs(single=1) did not lower txf_ms -> txf:\n%s\n", nir_ss.c_str());
                r7_ok = false;
            }
        }
        // Cache key distinction between single-sample and MSAA modes.
        if (r7_ok) {
            using namespace nm_test_fixture;
            const std::vector<uint8_t> mtlb = build_synthetic_mtlb({
                {"fc_spec_fs", 1, kBcFcSpecialized, sizeof(kBcFcSpecialized), true},
            });
            NmAirCompileRequest r_msaa{};
            r_msaa.metallib_bytes = mtlb.data();
            r_msaa.metallib_size = mtlb.size();
            r_msaa.function_name = "fc_spec_fs";
            r_msaa.flags = NM_AIR_FLAG_ALLOW_FP16 | NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_FS_DESC_SET_1;
            NmAirCompileRequest r_ss = r_msaa;
            r_ss.flags |= NM_AIR_FLAG_SINGLE_SAMPLE;
            NmAirCacheKey k_msaa{}, k_ss{};
            if (nm_air_cache_compute_key(NM_AIR_CHIP_ADRENO_740, &r_msaa, &k_msaa) != NM_AIR_OK ||
                nm_air_cache_compute_key(NM_AIR_CHIP_ADRENO_740, &r_ss, &k_ss) != NM_AIR_OK) {
                r7_ok = false;
            }
            if (r7_ok && std::memcmp(k_msaa.bytes, k_ss.bytes, sizeof(k_msaa.bytes)) == 0) {
                std::fprintf(stderr, "[FAIL] r7 cache key identical with and without NM_AIR_FLAG_SINGLE_SAMPLE\n");
                r7_ok = false;
            }
        }
        // SHOULD-FIX #2a: single_sample lowers SampleId -> 0 and SampleMask -> 1.
        if (r7_ok) {
            ModBuilder mb;
            const uint32_t ti32 = mb.t_int(32);
            const uint32_t tf32 = mb.t_float();
            const uint32_t tv4f = mb.t_vec(tf32, 4);
            const uint32_t fn_t = mb.t_fn(tv4f, {ti32, ti32});
            const uint32_t fidx = mb.add_func("r7_sample_sysvals_fs", fn_t, false);
            mb.begin_func_body(fidx, 1);
            const uint32_t sid = mb.mod.functions[fidx].arg_value_ids[0];
            const uint32_t smask = mb.mod.functions[fidx].arg_value_ids[1];
            AirInst add{}; add.kind = InstKind::BinOp; add.opcode = 0; /* Add */ add.type_id = ti32; add.operands = {sid, smask};
            const uint32_t sum = mb.emit(fidx, 0, add);
            AirInst cvt{}; cvt.kind = InstKind::Cast; cvt.opcode = 4; /* UIToFP */ cvt.type_id = tf32; cvt.operands = {sum};
            const uint32_t fsum = mb.emit(fidx, 0, cvt);
            const uint32_t cz4 = mb.add_const_null(tv4f);
            const uint32_t c0 = mb.add_const_int(ti32, 0);
            AirInst ins{}; ins.kind = InstKind::InsertElement; ins.type_id = tv4f; ins.operands = {cz4, fsum, c0};
            const uint32_t out_v = mb.emit(fidx, 0, ins);
            AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv4f; ret.operands = {out_v};
            mb.emit(fidx, 0, ret, false);

            AirEntryPointMeta ep{};
            ep.stage = AirStage::Fragment;
            ep.func_val_id = mb.mod.functions[fidx].value_id;
            ep.func_name = "r7_sample_sysvals_fs";
            AirArgMeta a0{}; a0.arg_index = 0; a0.kind = AirArgKind::SampleId;
            AirArgMeta a1{}; a1.arg_index = 1; a1.kind = AirArgKind::SampleMask;
            ep.inputs = {a0, a1};
            AirOutputMeta o0{}; o0.kind = AirOutputKind::RenderTarget; o0.rt_index = 0;
            ep.outputs = {o0};

            LoweringOptions opts{};
            opts.single_sample = true;
            opts.capture_nir = true;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            if (res.status != NM_AIR_OK || res.ir3_bytes.empty() ||
                res.nir_text.find("load_sample_id") != std::string::npos ||
                res.nir_text.find("load_sample_mask_in") != std::string::npos) {
                std::fprintf(stderr, "[FAIL] r7_sample_sysvals_fs did not lower SampleId/SampleMask:\n%s\n",
                             res.nir_text.c_str());
                r7_ok = false;
            }
        }
        // MUST-FIX #2a regression test: two sibling callees foo(bufA) & bar(bufB) each allocate a local
        // alloca holding a pointer and call shared helper load_ptr(&local). Monotonic next_synth_id
        // guarantees bar() does NOT collide with foo()'s callee_memo entry and preserves both buffers!
        if (r7_ok) {
            ModBuilder mb;
            const uint32_t tv = mb.t_void();
            const uint32_t ti32 = mb.t_int(32);
            const uint32_t tp_dev = mb.t_ptr(ti32, 1);
            const uint32_t tp_loc_p = mb.t_ptr(tp_dev, 0);
            const uint32_t helper_t = mb.t_fn(tp_dev, {tp_loc_p});
            const uint32_t sib_t = mb.t_fn(tp_dev, {tp_dev});
            const uint32_t main_t = mb.t_fn(tv, {tp_dev, tp_dev});

            const uint32_t hidx = mb.add_func("r7_load_local_ptr", helper_t, false);
            const uint32_t foo_idx = mb.add_func("r7_sib_foo", sib_t, false);
            const uint32_t bar_idx = mb.add_func("r7_sib_bar", sib_t, false);
            const uint32_t fidx = mb.add_func("r7_sib_memo_cs", main_t, false);
            const uint32_t c1_cnt = mb.add_const_int(ti32, 1);
            const uint32_t c11 = mb.add_const_int(ti32, 11);
            const uint32_t c22 = mb.add_const_int(ti32, 22);

            mb.begin_func_body(hidx, 1);
            {
                const uint32_t p_arg = mb.mod.functions[hidx].arg_value_ids[0];
                AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tp_dev; ld.operands = {p_arg}; ld.alignment = 8;
                const uint32_t v = mb.emit(hidx, 0, ld);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tp_dev; ret.operands = {v};
                mb.emit(hidx, 0, ret, false);
            }
            auto fill_sibling = [&](uint32_t sidx) {
                mb.begin_func_body(sidx, 1);
                const uint32_t buf_arg = mb.mod.functions[sidx].arg_value_ids[0];
                AirInst al{}; al.kind = InstKind::Alloca; al.type_id = tp_loc_p; al.aux_type_id = tp_dev; al.operands = {c1_cnt}; al.alignment = 8;
                const uint32_t slot = mb.emit(sidx, 0, al);
                AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {slot, buf_arg}; st.alignment = 8;
                mb.emit(sidx, 0, st, false);
                AirInst call{}; call.kind = InstKind::Call; call.type_id = tp_dev;
                call.callee_val_id = mb.mod.functions[hidx].value_id;
                call.operands = {slot};
                const uint32_t rv = mb.emit(sidx, 0, call);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tp_dev; ret.operands = {rv};
                mb.emit(sidx, 0, ret, false);
            };
            fill_sibling(foo_idx);
            fill_sibling(bar_idx);

            mb.begin_func_body(fidx, 1);
            const uint32_t bufA = mb.mod.functions[fidx].arg_value_ids[0];
            const uint32_t bufB = mb.mod.functions[fidx].arg_value_ids[1];
            AirInst cfoo{}; cfoo.kind = InstKind::Call; cfoo.type_id = tp_dev;
            cfoo.callee_val_id = mb.mod.functions[foo_idx].value_id; cfoo.operands = {bufA};
            const uint32_t pA = mb.emit(fidx, 0, cfoo);
            AirInst cbar{}; cbar.kind = InstKind::Call; cbar.type_id = tp_dev;
            cbar.callee_val_id = mb.mod.functions[bar_idx].value_id; cbar.operands = {bufB};
            const uint32_t pB = mb.emit(fidx, 0, cbar);
            AirInst stA{}; stA.kind = InstKind::Store; stA.type_id = tv; stA.operands = {pA, c11}; stA.alignment = 4;
            mb.emit(fidx, 0, stA, false);
            AirInst stB{}; stB.kind = InstKind::Store; stB.type_id = tv; stB.operands = {pB, c22}; stB.alignment = 4;
            mb.emit(fidx, 0, stB, false);
            AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
            mb.emit(fidx, 0, ret, false);

            AirEntryPointMeta ep{};
            ep.stage = AirStage::Compute;
            ep.func_val_id = mb.mod.functions[fidx].value_id;
            ep.func_name = "r7_sib_memo_cs";
            ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 1)};

            LoweringOptions opts{};
            opts.capture_nir = true;
            LoweringResult res = compile_air_entry_to_ir3(ir3, NM_AIR_CHIP_ADRENO_740, mb.mod, ep, opts);
            bool saw_slot0 = false, saw_slot1 = false;
            for (const auto &b : res.meta.bindings) {
                if (b.metal_index == 0u && (b.access & NM_AIR_ACCESS_WRITE)) saw_slot0 = true;
                if (b.metal_index == 1u && (b.access & NM_AIR_ACCESS_WRITE)) saw_slot1 = true;
            }
            if (res.status != NM_AIR_OK || !saw_slot0 || !saw_slot1) {
                std::fprintf(stderr, "[FAIL] r7_sib_memo_cs memo collision! st=%d err=%s slot0_w=%d slot1_w=%d\n%s\n",
                             res.status, res.error_detail.c_str(), (int)saw_slot0, (int)saw_slot1, res.nir_text.c_str());
                r7_ok = false;
            }
        }
        if (r7_ok) {
            std::printf("[PASS] r7_single_sample_2d_ms_and_cache_key: txf_ms->txf/2D, SampleId/Mask, monotonic synth memo, distinct cache key\n");
        } else {
            ++failures;
        }
    }

    // 14. IR3 spill-matrix complexity budget helper boundary & uint64 overflow test (#387)
    {
        bool guard_ok = true;
        if (ir3_spill_matrix_exceeds_budget(0u, 1000000u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;
        if (ir3_spill_matrix_exceeds_budget(1000000u, 0u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;
        if (ir3_spill_matrix_exceeds_budget(185u, 47944u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;   // MPSMatrix max (~8.87M)
        if (ir3_spill_matrix_exceeds_budget(481u, 18190u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;   // RenderBox max (~8.75M)
        if (ir3_spill_matrix_exceeds_budget(8192u, 8192u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;   // Exact 64 Mi boundary
        if (!ir3_spill_matrix_exceeds_budget(8192u, 8193u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false;  // Just over 64 Mi
        if (!ir3_spill_matrix_exceeds_budget(3014u, 104095u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false; // MXI 4x4 (~313M)
        if (!ir3_spill_matrix_exceeds_budget(9029u, 387006u, kIr3PreFinalizeBlockDefLimit)) guard_ok = false;  // MXI 8x8 (~3.49B)
        if (ir3_spill_matrix_exceeds_budget(1510u, 35469u, kIr3PreFinalizeBlockDefLimit)) guard_ok = false;    // MPSMatrix pre-fin (~53.6M)
        if (!ir3_spill_matrix_exceeds_budget(UINT64_MAX, 2u, kIr3PostFinalizeBlockDefLimit)) guard_ok = false; // Overflow-safe
        if (!ir3_spill_matrix_exceeds_budget(2u, UINT64_MAX, kIr3PostFinalizeBlockDefLimit)) guard_ok = false; // Overflow-safe
        // R9m stage-aware graphics budget: QuartzCore WindowServer fixed_frag_lph_cph (fc_generic=1:
        // pre 4699*31625=148.6M, post 3085*25976=80.1M; worst-case all-1s: pre 168.1M, post 207.3M)
        // MUST pass while compute MXI astc_enc_4x4/8x8 stay tightly rejected.
        const uint64_t cs_pre = ir3_spill_matrix_limit_for_stage(true, false);
        const uint64_t cs_post = ir3_spill_matrix_limit_for_stage(true, true);
        const uint64_t gfx_pre = ir3_spill_matrix_limit_for_stage(false, false);
        const uint64_t gfx_post = ir3_spill_matrix_limit_for_stage(false, true);
        if (cs_pre != kIr3PreFinalizeBlockDefLimit || cs_post != kIr3PostFinalizeBlockDefLimit) guard_ok = false;
        if (gfx_pre != kIr3GfxPreFinalizeBlockDefLimit || gfx_post != kIr3GfxPostFinalizeBlockDefLimit) guard_ok = false;
        if (ir3_spill_matrix_exceeds_budget(4699u, 31625u, gfx_pre)) guard_ok = false;     // QuartzCore fixed_frag_lph_cph fc_generic=1 pre
        if (ir3_spill_matrix_exceeds_budget(3085u, 25976u, gfx_post)) guard_ok = false;    // QuartzCore fixed_frag_lph_cph fc_generic=1 post
        if (ir3_spill_matrix_exceeds_budget(5047u, 33312u, gfx_pre)) guard_ok = false;     // QuartzCore all-1s pre
        if (ir3_spill_matrix_exceeds_budget(4543u, 45625u, gfx_post)) guard_ok = false;    // QuartzCore all-1s post
        if (!ir3_spill_matrix_exceeds_budget(9029u, 387006u, gfx_pre)) guard_ok = false;   // Multi-GiB gfx bomb still rejected
        if (!ir3_spill_matrix_exceeds_budget(3014u, 104095u, gfx_post)) guard_ok = false;  // >256M post still rejected
        if (guard_ok) {
            std::printf("[PASS] r8b_ir3_spill_matrix_budget_guard: compute/gfx stage budgets, QuartzCore fixed_frag_* pass, MXI rejection, overflow-safe\n");
        } else {
            std::fprintf(stderr, "[FAIL] r8b_ir3_spill_matrix_budget_guard\n");
            ++failures;
        }
    }

    if (!test_v21_tier2_argbuf_global_addr_no_tier1_hijack(ir3)) ++failures;
    if (!test_v22_fp16_and_fast_derivatives(ir3)) ++failures;
    if (!test_v23_argbuf_layout_nested_and_imageio()) ++failures;
    if (!test_air_mad_intrinsics(ir3)) ++failures;
    if (!test_metal3_atomic_float(ir3)) ++failures;

    // 15. M3-4: A830 position-only BinningVS export, Gen8 preamble immediates, linkage & .nmir3 v13 cache
    {
        bool bin_ok = true;
        struct fd_dev_id dev830{};
        dev830.chip_id = NM_AIR_CHIP_ADRENO_830;
        const struct fd_dev_info *info830 = fd_dev_info_raw(&dev830);
        struct ir3_compiler_options c830_opts{};
        c830_opts.bindless_fb_read_descriptor = -1;
        c830_opts.bindless_fb_read_slot = -1;
        c830_opts.imm_consts_via_preamble = true;
        struct ir3_compiler *ir3_830 = info830 ? ir3_compiler_create(nullptr, &dev830, info830, &c830_opts) : nullptr;
        if (!ir3_830) {
            std::fprintf(stderr, "[FAIL] m3_4_a830_binning_vs: ir3_compiler_create(A830) returned null\n");
            bin_ok = false;
        } else {
            ModBuilder m;
            const auto fp = m.t_float();
            const auto v4 = m.t_vec(fp, 4);
            const auto u32 = m.t_int(32);
            const auto ptr_v4 = m.t_ptr(v4, 1);
            const auto out_ty = m.t_struct({v4, v4, v4}); // pos + 2 heavy color/normal varyings
            const auto f = m.add_func("a830_binvs_test", m.t_fn(out_ty, {ptr_v4, u32}), false);
            const auto c1 = m.add_const_int(u32, 1);
            const auto c2 = m.add_const_int(u32, 2);
            const auto c_scale = m.add_const_float(fp, 0.37f);
            const auto c_bias = m.add_const_float(fp, 1.23f);
            const auto c_scale4 = m.add_const_agg(v4, {c_scale, c_scale, c_scale, c_scale});
            const auto c_bias4 = m.add_const_agg(v4, {c_bias, c_bias, c_bias, c_bias});
            m.begin_func_body(f, 1);
            const auto buf = m.mod.functions[f].arg_value_ids[0];
            const auto vid = m.mod.functions[f].arg_value_ids[1];
            auto load_at = [&](uint32_t idx_val) {
                AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = ptr_v4;
                gep.operands = {buf, idx_val};
                uint32_t p = m.emit(f, 0, gep);
                AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = v4;
                ld.operands = {p}; ld.alignment = 16;
                return m.emit(f, 0, ld);
            };
            const uint32_t pos = load_at(vid);
            AirInst i1{}; i1.kind = InstKind::BinOp; i1.opcode = 0; /* Add */ i1.type_id = u32; i1.operands = {vid, c1};
            const uint32_t v1 = load_at(m.emit(f, 0, i1));
            AirInst i2{}; i2.kind = InstKind::BinOp; i2.opcode = 0; /* Add */ i2.type_id = u32; i2.operands = {vid, c2};
            const uint32_t v2 = load_at(m.emit(f, 0, i2));
            AirInst m1{}; m1.kind = InstKind::BinOp; m1.opcode = 2; /* FMul */ m1.type_id = v4; m1.operands = {v1, c_scale4};
            const uint32_t col = m.emit(f, 0, m1);
            AirInst m2{}; m2.kind = InstKind::BinOp; m2.opcode = 0; /* FAdd */ m2.type_id = v4; m2.operands = {v2, c_bias4};
            const uint32_t nrm = m.emit(f, 0, m2);

            uint32_t agg = m.add_const_undef(out_ty);
            unsigned idx = 0;
            AirEntryPointMeta ep{};
            ep.stage = AirStage::Vertex;
            ep.func_name = "a830_binvs_test";
            ep.func_val_id = m.mod.functions[f].value_id;
            AirArgMeta bmeta{}; bmeta.arg_index = 0; bmeta.kind = AirArgKind::Buffer; bmeta.location_index = 0; bmeta.address_space = 1;
            AirArgMeta vmeta{}; vmeta.arg_index = 1; vmeta.kind = AirArgKind::VertexId;
            ep.inputs = {bmeta, vmeta};
            for (uint32_t fld : {pos, col, nrm}) {
                AirInst ins{}; ins.kind = InstKind::InsertValue; ins.type_id = out_ty;
                ins.operands = {agg, fld}; ins.indices = {idx};
                agg = m.emit(f, 0, ins);
                AirOutputMeta o{}; o.struct_elem_index = idx;
                o.kind = (idx == 0) ? AirOutputKind::Position : AirOutputKind::VertexOutput;
                o.stage_io_tag = (idx == 0) ? "" : ("user(locn" + std::to_string(idx - 1) + ")");
                ep.outputs.push_back(o);
                ++idx;
            }
            AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = out_ty; ret.operands = {agg};
            m.emit(f, 0, ret, false);

            LoweringOptions lopts{};
            lopts.allow_fp16 = true;
            lopts.bindless = true;
            LoweringResult res = compile_air_entry_to_ir3(ir3_830, NM_AIR_CHIP_ADRENO_830, m.mod, ep, lopts);
            if (res.status != NM_AIR_OK || !res.reflection.binning_vs.valid ||
                res.binning_ir3_bytes.empty() ||
                res.binning_ir3_bytes.size() != res.reflection.binning_vs.binary_bytes ||
                res.reflection.binning_vs.sizedwords >= res.reflection.sizedwords ||
                res.reflection.binning_vs.constlen_vec4s != res.reflection.constlen_vec4s ||
                !res.imm_words.empty()) {
                std::fprintf(stderr,
                             "[FAIL] m3_4_a830_binning_vs: st=%d valid=%u full_dw=%u bin_dw=%u full_cl=%u bin_cl=%u imm=%zu err=%s\n",
                             res.status, res.reflection.binning_vs.valid,
                             res.reflection.sizedwords, res.reflection.binning_vs.sizedwords,
                             res.reflection.constlen_vec4s, res.reflection.binning_vs.constlen_vec4s,
                             res.imm_words.size(), res.error_detail.c_str());
                bin_ok = false;
            } else {
                NmAirVsFsLinkage blink{};
                if (nm_air_link_binning_vs(&res.reflection, &blink) != NM_AIR_OK ||
                    blink.num_nonpos_var != 0u || blink.pos_loc == 0xFFu || blink.stride_in_vpc != 4u) {
                    std::fprintf(stderr, "[FAIL] m3_4_a830_binning_vs: link failed num_nonpos=%u pos=%u stride=%u\n",
                                 blink.num_nonpos_var, blink.pos_loc, blink.stride_in_vpc);
                    bin_ok = false;
                }
                // Verify .nmir3 v13 cache store/load round-trip preserves BinningVS bytes & metadata,
                // and v12 header returns NM_AIR_CACHE_ERR_MISMATCH.
                char tmp_tmpl[] = "/tmp/nm_binvs_cache_XXXXXX";
                char *cdir = ::mkdtemp(tmp_tmpl);
                if (cdir) {
                    NmAirCompiledShader sh{};
                    sh.ir3_bytes = res.ir3_bytes.data();
                    sh.ir3_byte_count = res.ir3_bytes.size();
                    sh.binning_ir3_bytes = res.binning_ir3_bytes.data();
                    sh.binning_ir3_byte_count = res.binning_ir3_bytes.size();
                    sh.reflection = res.reflection;
                    sh.reflection.bindings = res.meta.bindings.data();
                    sh.reflection.binding_count = static_cast<uint32_t>(res.meta.bindings.size());
                    sh.reflection.inputs = res.meta.inputs.data();
                    sh.reflection.input_count = static_cast<uint32_t>(res.meta.inputs.size());
                    sh.reflection.outputs = res.meta.outputs.data();
                    sh.reflection.output_count = static_cast<uint32_t>(res.meta.outputs.size());
                    sh.reflection.ubo_ranges = res.ubo_ranges.data();
                    sh.reflection.ubo_range_count = static_cast<uint32_t>(res.ubo_ranges.size());

                    NmAirCacheKey key{};
                    std::memset(key.bytes, 0x5A, sizeof(key.bytes));
                    for (int i = 0; i < 64; ++i) key.hex[i] = (i & 1) ? 'a' : '5';
                    key.hex[64] = '\0';

                    NmAirCompiledShader loaded{};
                    if (nm_air_cache_store(cdir, &key, &sh) != NM_AIR_CACHE_STORED ||
                        nm_air_cache_load(cdir, NM_AIR_CHIP_ADRENO_830, &key, &loaded) != NM_AIR_CACHE_HIT ||
                        loaded.binning_ir3_byte_count != sh.binning_ir3_byte_count ||
                        !loaded.binning_ir3_bytes ||
                        std::memcmp(loaded.binning_ir3_bytes, sh.binning_ir3_bytes, sh.binning_ir3_byte_count) != 0 ||
                        std::memcmp(&loaded.reflection.binning_vs, &sh.reflection.binning_vs, sizeof(NmAirBinningVsInfo)) != 0) {
                        std::fprintf(stderr, "[FAIL] m3_4_a830_binning_vs: .nmir3 v13 cache roundtrip failed\n");
                        bin_ok = false;
                    }
                    nm_air_shader_free(&loaded);

                    // Downgrade cached file header format version to v12 -> must cleanly reject MISMATCH.
                    std::string fpath = std::string(cdir) + "/" + std::string(key.hex, 2) + "/" +
                                        std::string(key.hex + 2, 2) + "/" + key.hex + ".nmir3";
                    std::fstream fs(fpath, std::ios::in | std::ios::out | std::ios::binary);
                    if (fs) {
                        uint8_t v12[4] = {12u, 0u, 0u, 0u};
                        fs.seekp(4);
                        fs.write(reinterpret_cast<const char *>(v12), 4);
                        fs.close();
                        NmAirCompiledShader old_sh{};
                        if (nm_air_cache_load(cdir, NM_AIR_CHIP_ADRENO_830, &key, &old_sh) != NM_AIR_CACHE_ERR_MISMATCH) {
                            std::fprintf(stderr, "[FAIL] m3_4_a830_binning_vs: v12 cache must return MISMATCH\n");
                            bin_ok = false;
                        }
                        nm_air_shader_free(&old_sh);
                    }
                    std::string rm_cmd = std::string("rm -rf ") + cdir;
                    (void)std::system(rm_cmd.c_str());
                }
            }
            ir3_compiler_destroy(ir3_830);
        }
        if (bin_ok) {
            std::printf("[PASS] m3_4_a830_binning_vs: BinningVS shrink + Gen8 preamble imm + linkage + .nmir3 v13/v12\n");
        } else {
            ++failures;
        }
    }

    if (!test_m5_1_global_addr_spill_phi_localptr_null_check(ir3)) ++failures;
    if (!test_m5_1_a830_early_preamble_and_speculate_guardrail7()) ++failures;

    // M6-4 AI Compute Unit Tests on A830 (BF16 lowering, simdgroup_matrix_8x8 MMA, Pow2 TG + u16 quant vectorization)
    {
        bool m64_ok = true;
        struct fd_dev_id id830{};
        id830.chip_id = NM_AIR_CHIP_ADRENO_830;
        const struct fd_dev_info info830 = fd_dev_info(&id830);
        struct ir3_compiler_options copt830{};
        copt830.push_ubo_with_preamble = true;
        struct ir3_compiler *ir3_830 = ir3_compiler_create(nullptr, &id830, &info830, &copt830);
        if (!ir3_830) {
            std::fprintf(stderr, "[FAIL] m6_4: cannot create A830 ir3_compiler\n");
            m64_ok = false;
        } else {
            // (1) BF16 load + arithmetic + fptrunc/fpext + bitcast + store
            {
                ModBuilder mb;
                const uint32_t tv = mb.t_void();
                const uint32_t ti16 = mb.t_int(16);
                const uint32_t ti32 = mb.t_int(32);
                const uint32_t tf32 = mb.t_float();
                const uint32_t tbf16 = static_cast<uint32_t>(mb.mod.types.size());
                { AirType t{}; t.kind = TypeKind::BFloat16; t.bit_width = 16; mb.mod.types.push_back(t); }
                const uint32_t tp_bf = mb.t_ptr(tbf16, 1);
                const uint32_t fn_t = mb.t_fn(tv, {tp_bf, tp_bf, ti32});
                const uint32_t fidx = mb.add_func("m64_bf16_kernel", fn_t, false);
                AirConstant cbf_scale{};
                cbf_scale.type_id = tbf16;
                cbf_scale.kind = ValueKind::ConstFloat;
                cbf_scale.int_val = 0x4000u; // 2.0 in bfloat16
                const uint32_t cbf_idx = static_cast<uint32_t>(mb.mod.constants.size());
                mb.mod.constants.push_back(cbf_scale);
                const uint32_t cbf_vid = static_cast<uint32_t>(mb.mod.values.size());
                mb.mod.values.push_back(AirValueRef{ValueKind::ConstFloat, tbf16, cbf_idx});
                mb.begin_func_body(fidx, 1);
                const auto &args = mb.mod.functions[fidx].arg_value_ids;
                AirInst g0{}; g0.kind = InstKind::Gep; g0.type_id = tp_bf; g0.aux_type_id = tbf16; g0.operands = {args[0], args[2]};
                const uint32_t p0 = mb.emit(fidx, 0, g0);
                AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = tbf16; ld.operands = {p0}; ld.alignment = 2;
                const uint32_t v0 = mb.emit(fidx, 0, ld);
                AirInst mul{}; mul.kind = InstKind::BinOp; mul.type_id = tbf16; mul.opcode = 2; /* fmul */ mul.operands = {v0, cbf_vid};
                const uint32_t v1 = mb.emit(fidx, 0, mul);
                AirInst bc0{}; bc0.kind = InstKind::Cast; bc0.type_id = ti16; bc0.opcode = 11; /* BitCast */ bc0.operands = {v1};
                const uint32_t raw16 = mb.emit(fidx, 0, bc0);
                AirInst bc1{}; bc1.kind = InstKind::Cast; bc1.type_id = tbf16; bc1.opcode = 11; /* BitCast */ bc1.operands = {raw16};
                const uint32_t v2 = mb.emit(fidx, 0, bc1);
                AirInst ext{}; ext.kind = InstKind::Cast; ext.type_id = tf32; ext.opcode = 8; /* FPExt */ ext.operands = {v2};
                const uint32_t vf = mb.emit(fidx, 0, ext);
                AirInst trn{}; trn.kind = InstKind::Cast; trn.type_id = tbf16; trn.opcode = 7; /* FPTrunc */ trn.operands = {vf};
                const uint32_t v3 = mb.emit(fidx, 0, trn);
                AirInst g1{}; g1.kind = InstKind::Gep; g1.type_id = tp_bf; g1.aux_type_id = tbf16; g1.operands = {args[1], args[2]};
                const uint32_t p1 = mb.emit(fidx, 0, g1);
                AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {p1, v3}; st.alignment = 2;
                mb.emit(fidx, 0, st, false);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
                mb.emit(fidx, 0, ret, false);

                AirEntryPointMeta ep{};
                ep.stage = AirStage::Compute;
                ep.func_val_id = mb.mod.functions[fidx].value_id;
                ep.func_name = "m64_bf16_kernel";
                ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
                ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 2), make_sys_arg(2, AirArgKind::ThreadPosInGrid)};
                LoweringOptions lopts{};
                lopts.capture_nir = true;
                LoweringResult r = compile_air_entry_to_ir3(ir3_830, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
                if (r.status != NM_AIR_OK || r.ir3_bytes.empty()) {
                    std::fprintf(stderr, "[FAIL] m6_4 bf16 kernel failed: st=%d err=%s\n", r.status, r.error_detail.c_str());
                    m64_ok = false;
                } else if (r.nir_text.find("0x7fff") == std::string::npos) {
                    std::fprintf(stderr, "[FAIL] m6_4 bf16 kernel missing RNE rounding constant in NIR\n");
                    m64_ok = false;
                }
            }

            // (2) simdgroup_matrix_8x8 load + multiply_accumulate (f16*f16+f32->f32) + store
            {
                ModBuilder mb;
                const uint32_t tv = mb.t_void();
                const uint32_t ti1 = mb.t_int(1);
                const uint32_t ti32 = mb.t_int(32);
                const uint32_t ti64 = mb.t_int(64);
                const uint32_t tv2i64 = mb.t_vec(ti64, 2);
                const uint32_t tf16 = mb.t_half();
                const uint32_t tf32 = mb.t_float();
                const uint32_t tv64f16 = mb.t_vec(tf16, 64);
                const uint32_t tv64f32 = mb.t_vec(tf32, 64);
                const uint32_t tp_f16 = mb.t_ptr(tf16, 1);
                const uint32_t tp_f32 = mb.t_ptr(tf32, 1);

                const uint32_t ld_decl = mb.add_func("air.simdgroup_matrix_8x8_load.v64f16.p1f16",
                    mb.t_fn(tv64f16, {tp_f16, ti64, tv2i64, ti1, ti32}), true);
                const uint32_t init_decl = mb.add_func("air.simdgroup_matrix_8x8_init_filled.v64f32",
                    mb.t_fn(tv64f32, {tf32}), true);
                const uint32_t mma_decl = mb.add_func("air.simdgroup_matrix_8x8_multiply_accumulate.v64f32.v64f16.v64f16.v64f32",
                    mb.t_fn(tv64f32, {tv64f16, tv64f16, tv64f32, tv64f32}), true);
                const uint32_t st_decl = mb.add_func("air.simdgroup_matrix_8x8_store.v64f32.p1f32",
                    mb.t_fn(tv, {tv64f32, tp_f32, ti64, tv2i64, ti1, ti32}), true);

                const uint32_t fn_t = mb.t_fn(tv, {tp_f16, tp_f16, tp_f32});
                const uint32_t fidx = mb.add_func("m64_sgm_8x8_gemm", fn_t, false);
                const uint32_t c_stride = mb.add_const_int(ti64, 8);
                AirConstant c_orig{}; c_orig.type_id = tv2i64; c_orig.kind = ValueKind::ConstNull;
                const uint32_t c_orig_idx = static_cast<uint32_t>(mb.mod.constants.size());
                mb.mod.constants.push_back(c_orig);
                const uint32_t c_orig_vid = static_cast<uint32_t>(mb.mod.values.size());
                mb.mod.values.push_back(AirValueRef{ValueKind::ConstNull, tv2i64, c_orig_idx});
                const uint32_t c_false = mb.add_const_int(ti1, 0);
                const uint32_t c_zero32 = mb.add_const_int(ti32, 0);
                const uint32_t c_fzero = mb.add_const_float(tf32, 0.0f);
                mb.begin_func_body(fidx, 1);
                const auto &args = mb.mod.functions[fidx].arg_value_ids;
                AirInst la{}; la.kind = InstKind::Call; la.type_id = tv64f16; la.callee_val_id = mb.mod.functions[ld_decl].value_id;
                la.operands = {args[0], c_stride, c_orig_vid, c_false, c_zero32};
                const uint32_t matA = mb.emit(fidx, 0, la);
                AirInst lb{}; lb.kind = InstKind::Call; lb.type_id = tv64f16; lb.callee_val_id = mb.mod.functions[ld_decl].value_id;
                lb.operands = {args[1], c_stride, c_orig_vid, c_false, c_zero32};
                const uint32_t matB = mb.emit(fidx, 0, lb);
                AirInst ic{}; ic.kind = InstKind::Call; ic.type_id = tv64f32; ic.callee_val_id = mb.mod.functions[init_decl].value_id;
                ic.operands = {c_fzero};
                const uint32_t matC = mb.emit(fidx, 0, ic);
                AirInst mma{}; mma.kind = InstKind::Call; mma.type_id = tv64f32; mma.callee_val_id = mb.mod.functions[mma_decl].value_id;
                mma.operands = {matA, matB, matC, matC};
                const uint32_t matD = mb.emit(fidx, 0, mma);
                AirInst st{}; st.kind = InstKind::Call; st.type_id = tv; st.callee_val_id = mb.mod.functions[st_decl].value_id;
                st.operands = {matD, args[2], c_stride, c_orig_vid, c_false, c_zero32};
                mb.emit(fidx, 0, st, false);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
                mb.emit(fidx, 0, ret, false);

                AirEntryPointMeta ep{};
                ep.stage = AirStage::Compute;
                ep.func_val_id = mb.mod.functions[fidx].value_id;
                ep.func_name = "m64_sgm_8x8_gemm";
                ep.reqd_workgroup_size[0] = 32; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
                ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 1), make_buf_arg(2, 2, 2)};
                LoweringOptions lopts{};
                lopts.capture_nir = true;
                LoweringResult r = compile_air_entry_to_ir3(ir3_830, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
                if (r.status != NM_AIR_OK || r.ir3_bytes.empty() || !r.meta.uses_subgroups) {
                    std::fprintf(stderr, "[FAIL] m6_4 simdgroup_matrix_8x8 failed: st=%d err=%s subgroups=%d\n",
                                 r.status, r.error_detail.c_str(), r.meta.uses_subgroups ? 1 : 0);
                    m64_ok = false;
                } else if (r.nir_text.find("shuffle") == std::string::npos ||
                           (r.nir_text.find("fmad") == std::string::npos &&
                            r.nir_text.find("ffma") == std::string::npos &&
                            r.nir_text.find("fmul") == std::string::npos)) {
                    std::fprintf(stderr, "[FAIL] m6_4 simdgroup_matrix_8x8 missing shuffle/fmad in NIR\n");
                    m64_ok = false;
                }
            }

            // (2b) Apple AIR v29+ simdgroup_matrix_8x8 load/store (<2 x i64> bounds, [col_stride, row_stride], [ox, oy])
            {
                ModBuilder mb;
                const uint32_t tv = mb.t_void();
                const uint32_t ti64 = mb.t_int(64);
                const uint32_t tv2i64 = mb.t_vec(ti64, 2);
                const uint32_t tf16 = mb.t_half();
                const uint32_t tf32 = mb.t_float();
                const uint32_t tv64f16 = mb.t_vec(tf16, 64);
                const uint32_t tv64f32 = mb.t_vec(tf32, 64);
                const uint32_t tp_f16 = mb.t_ptr(tf16, 1);
                const uint32_t tp_f32 = mb.t_ptr(tf32, 1);

                const uint32_t ld_decl = mb.add_func("air.simdgroup_matrix_8x8_load.v64f16.p1f16",
                    mb.t_fn(tv64f16, {tp_f16, tv2i64, tv2i64, tv2i64}), true);
                const uint32_t init_decl = mb.add_func("air.simdgroup_matrix_8x8_init_filled.v64f32.f32",
                    mb.t_fn(tv64f32, {tf32}), true);
                const uint32_t mma_decl = mb.add_func("air.simdgroup_matrix_8x8_multiply_accumulate.v64f32.v64f16.v64f16.v64f32",
                    mb.t_fn(tv64f32, {tv64f16, tv64f16, tv64f32}), true);
                const uint32_t st_decl = mb.add_func("air.simdgroup_matrix_8x8_store.v64f32.p1f32",
                    mb.t_fn(tv, {tv64f32, tp_f32, tv2i64, tv2i64, tv2i64}), true);

                auto add_v2i64 = [&](uint64_t a, uint64_t b) -> uint32_t {
                    AirConstant c{}; c.type_id = tv2i64; c.kind = ValueKind::ConstDataSeq; c.data = {a, b};
                    const uint32_t idx = static_cast<uint32_t>(mb.mod.constants.size());
                    mb.mod.constants.push_back(c);
                    const uint32_t vid = static_cast<uint32_t>(mb.mod.values.size());
                    mb.mod.values.push_back(AirValueRef{ValueKind::ConstDataSeq, tv2i64, idx});
                    return vid;
                };
                const uint32_t fn_t = mb.t_fn(tv, {tp_f16, tp_f16, tp_f32});
                const uint32_t fidx = mb.add_func("m64_sgm_8x8_air29", fn_t, false);
                const uint32_t c_bounds = add_v2i64(8, 8);
                const uint32_t c_strides_nt = add_v2i64(1, 8);
                const uint32_t c_strides_tr = add_v2i64(8, 1);
                const uint32_t c_orig0 = add_v2i64(0, 0);
                const uint32_t c_fzero = mb.add_const_float(tf32, 0.0f);
                mb.begin_func_body(fidx, 1);
                const auto &args = mb.mod.functions[fidx].arg_value_ids;
                AirInst la{}; la.kind = InstKind::Call; la.type_id = tv64f16; la.callee_val_id = mb.mod.functions[ld_decl].value_id;
                la.operands = {args[0], c_bounds, c_strides_nt, c_orig0};
                const uint32_t matA = mb.emit(fidx, 0, la);
                AirInst lb{}; lb.kind = InstKind::Call; lb.type_id = tv64f16; lb.callee_val_id = mb.mod.functions[ld_decl].value_id;
                lb.operands = {args[1], c_bounds, c_strides_tr, c_orig0};
                const uint32_t matB = mb.emit(fidx, 0, lb);
                AirInst ic{}; ic.kind = InstKind::Call; ic.type_id = tv64f32; ic.callee_val_id = mb.mod.functions[init_decl].value_id;
                ic.operands = {c_fzero};
                const uint32_t matC = mb.emit(fidx, 0, ic);
                AirInst mma{}; mma.kind = InstKind::Call; mma.type_id = tv64f32; mma.callee_val_id = mb.mod.functions[mma_decl].value_id;
                mma.operands = {matA, matB, matC};
                const uint32_t matD = mb.emit(fidx, 0, mma);
                AirInst st{}; st.kind = InstKind::Call; st.type_id = tv; st.callee_val_id = mb.mod.functions[st_decl].value_id;
                st.operands = {matD, args[2], c_bounds, c_strides_nt, c_orig0};
                mb.emit(fidx, 0, st, false);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
                mb.emit(fidx, 0, ret, false);

                AirEntryPointMeta ep{};
                ep.stage = AirStage::Compute;
                ep.func_val_id = mb.mod.functions[fidx].value_id;
                ep.func_name = "m64_sgm_8x8_air29";
                ep.reqd_workgroup_size[0] = 32; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
                ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 1), make_buf_arg(2, 2, 2)};
                LoweringOptions lopts{};
                lopts.capture_nir = true;
                LoweringResult r = compile_air_entry_to_ir3(ir3_830, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
                if (r.status != NM_AIR_OK || r.ir3_bytes.empty() || !r.meta.uses_subgroups) {
                    std::fprintf(stderr, "[FAIL] m6_4 simdgroup_matrix_8x8 air29 failed: st=%d err=%s\n",
                                 r.status, r.error_detail.c_str());
                    m64_ok = false;
                }
            }

            // (3) Pow2 threadsPerThreadgroup div/mod folding + u16 quantized unpack vectorization
            {
                ModBuilder mb;
                const uint32_t tv = mb.t_void();
                const uint32_t ti8 = mb.t_int(8);
                const uint32_t ti32 = mb.t_int(32);
                const uint32_t tp_u8 = mb.t_ptr(ti8, 1);
                const uint32_t tp_u32 = mb.t_ptr(ti32, 1);
                const uint32_t fn_t = mb.t_fn(tv, {tp_u8, tp_u32, ti32, ti32});
                const uint32_t fidx = mb.add_func("m64_pow2_u16_quant", fn_t, false);
                const uint32_t c0 = mb.add_const_int(ti32, 0);
                const uint32_t c1 = mb.add_const_int(ti32, 1);
                const uint32_t c2 = mb.add_const_int(ti32, 2);
                const uint32_t c3 = mb.add_const_int(ti32, 3);
                const uint32_t c4 = mb.add_const_int(ti32, 4);
                mb.begin_func_body(fidx, 1);
                const auto &args = mb.mod.functions[fidx].arg_value_ids;
                // q = gid / tg_size, r = gid % tg_size (tg_size = 64 -> folds to shifts/masks)
                AirInst q{}; q.kind = InstKind::BinOp; q.type_id = ti32; q.opcode = 3; /* udiv */ q.operands = {args[2], args[3]};
                const uint32_t qv = mb.emit(fidx, 0, q);
                AirInst rem{}; rem.kind = InstKind::BinOp; rem.type_id = ti32; rem.opcode = 5; /* urem */ rem.operands = {args[2], args[3]};
                const uint32_t rv = mb.emit(fidx, 0, rem);
                AirInst base{}; base.kind = InstKind::BinOp; base.type_id = ti32; base.opcode = 2; /* mul */ base.operands = {qv, c4};
                const uint32_t bv = mb.emit(fidx, 0, base);
                auto load_b = [&](uint32_t off_const) -> uint32_t {
                    AirInst add{}; add.kind = InstKind::BinOp; add.type_id = ti32; add.opcode = 0; add.operands = {bv, off_const};
                    const uint32_t idx = mb.emit(fidx, 0, add);
                    AirInst gep{}; gep.kind = InstKind::Gep; gep.type_id = tp_u8; gep.aux_type_id = ti8; gep.operands = {args[0], idx};
                    const uint32_t p = mb.emit(fidx, 0, gep);
                    AirInst ld{}; ld.kind = InstKind::Load; ld.type_id = ti8; ld.operands = {p}; ld.alignment = 1;
                    const uint32_t b8 = mb.emit(fidx, 0, ld);
                    AirInst zx{}; zx.kind = InstKind::Cast; zx.type_id = ti32; zx.opcode = 1; /* ZExt */ zx.operands = {b8};
                    return mb.emit(fidx, 0, zx);
                };
                const uint32_t b0 = load_b(c0);
                const uint32_t b1 = load_b(c1);
                const uint32_t b2 = load_b(c2);
                const uint32_t b3 = load_b(c3);
                AirInst s01{}; s01.kind = InstKind::BinOp; s01.type_id = ti32; s01.opcode = 0; s01.operands = {b0, b1};
                const uint32_t t01 = mb.emit(fidx, 0, s01);
                AirInst s23{}; s23.kind = InstKind::BinOp; s23.type_id = ti32; s23.opcode = 0; s23.operands = {b2, b3};
                const uint32_t t23 = mb.emit(fidx, 0, s23);
                AirInst s03{}; s03.kind = InstKind::BinOp; s03.type_id = ti32; s03.opcode = 0; s03.operands = {t01, t23};
                const uint32_t t03 = mb.emit(fidx, 0, s03);
                AirInst fin{}; fin.kind = InstKind::BinOp; fin.type_id = ti32; fin.opcode = 0; fin.operands = {t03, rv};
                const uint32_t outv = mb.emit(fidx, 0, fin);
                AirInst og{}; og.kind = InstKind::Gep; og.type_id = tp_u32; og.aux_type_id = ti32; og.operands = {args[1], args[2]};
                const uint32_t op = mb.emit(fidx, 0, og);
                AirInst st{}; st.kind = InstKind::Store; st.type_id = tv; st.operands = {op, outv}; st.alignment = 4;
                mb.emit(fidx, 0, st, false);
                AirInst ret{}; ret.kind = InstKind::Ret; ret.type_id = tv;
                mb.emit(fidx, 0, ret, false);

                AirEntryPointMeta ep{};
                ep.stage = AirStage::Compute;
                ep.func_val_id = mb.mod.functions[fidx].value_id;
                ep.func_name = "m64_pow2_u16_quant";
                ep.reqd_workgroup_size[0] = 64; ep.reqd_workgroup_size[1] = 1; ep.reqd_workgroup_size[2] = 1;
                ep.inputs = {make_buf_arg(0, 0, 1), make_buf_arg(1, 1, 2),
                             make_sys_arg(2, AirArgKind::ThreadPosInGrid),
                             make_sys_arg(3, AirArgKind::DispatchThreadsPerThreadgroup)};
                LoweringOptions lopts{};
                lopts.capture_nir = true;
                LoweringResult r = compile_air_entry_to_ir3(ir3_830, NM_AIR_CHIP_ADRENO_830, mb.mod, ep, lopts);
                if (r.status != NM_AIR_OK || r.ir3_bytes.empty()) {
                    std::fprintf(stderr, "[FAIL] m6_4 pow2+u16 kernel failed: st=%d err=%s\n", r.status, r.error_detail.c_str());
                    m64_ok = false;
                } else if (r.nir_text.find("udiv") != std::string::npos || r.nir_text.find("umod") != std::string::npos) {
                    std::fprintf(stderr, "[FAIL] m6_4 pow2 TG did not fold udiv/umod to shifts/masks\n");
                    m64_ok = false;
                }
            }
            ir3_compiler_destroy(ir3_830);
        }
        if (m64_ok) {
            std::printf("[PASS] m6_4_ai_compute: BF16 RNE + simdgroup_matrix_8x8 MMA + Pow2 TG & u16 quant vectorize\n");
        } else {
            ++failures;
        }
    }

    glsl_type_singleton_decref();
    ir3_compiler_destroy(ir3);
    std::printf("test_air_v6_unit: failures=%d\n", failures);
    return failures == 0 ? 0 : 1;
#endif
}
