// SPDX-License-Identifier: MIT
// Link with the A8XX instantiation of the shared pm4-a740 emitter.
#include "pm4_a8xx/a8xx_instance.h"
#include "pm4_a740/ib_writer.hpp"
#include <cstdio>

static bool check(uint32_t chip, bool request_double, bool cs128) {
    using namespace nm::pm4;
    IbLimits limits{};
    limits.chip_id = chip;
    IbWriter w(limits);
    PersistentComputeState state{};
    state.valid = true;
    state.shader_va = 0x100000;
    state.full_regs = 16;
    state.thread128 = request_double;
    state.workitem_rast_tiled = false;
    if (w.ensure_budget(512, 0, 0, 0) != NM_EMIT_OK) return false;
    const auto start = w.word_count();
    if (w.emit_compute_pipeline_state(state) != NM_EMIT_OK) return false;
    const auto end = w.word_count();
    SegmentedBatch batch;
    if (w.finish(batch) != NM_EMIT_OK || end < start + 3 || end > batch.words.size()) return false;

    auto field = [&](uint32_t reg, uint32_t mask, uint32_t expected) {
        for (unsigned i = start + 1; i + 1 < end - 2; i += 2)
            if (batch.words[i] == reg) return (batch.words[i + 1] & mask) == expected;
        return false;
    };
    const auto size = cs128 ? THREAD128 : THREAD64;
    const auto wave = SP_PS_WAVE_CNTL(A8XX, .threadsize = THREAD64);
    const bool ok =
        field(A6XX_SP_CS_CNTL_0(.threadsize = size).reg, A6XX_SP_CS_CNTL_0_THREADSIZE__MASK,
              A6XX_SP_CS_CNTL_0_THREADSIZE(size)) &&
        field(SP_CS_WGE_CNTL(A8XX, .threadsize = size).reg, A7XX_SP_CS_WGE_CNTL_THREADSIZE__MASK,
              A7XX_SP_CS_WGE_CNTL_THREADSIZE(size)) &&
        field(SP_CS_WIE_CNTL_1(A8XX, .threadsize = size).reg,
              A7XX_SP_CS_WIE_CNTL_1_THREADSIZE__MASK | A7XX_SP_CS_WIE_CNTL_1_WORKITEMRASTORDER__MASK,
              A7XX_SP_CS_WIE_CNTL_1_THREADSIZE(size) |
              A7XX_SP_CS_WIE_CNTL_1_WORKITEMRASTORDER(WORKITEMRASTORDER_LINEAR)) &&
        batch.words[end - 2] == pm4_pkt4_hdr(wave.reg, 1) && batch.words[end - 1] == wave.value;
    std::printf("%s chip=%08x request_double=%d CS=%u PS=64 LINEAR\n",
                ok ? "PASS" : "FAIL", chip, request_double, cs128 ? 128 : 64);
    return ok;
}

int main() {
    return check(NM_ADRENO830_CHIP_ID, false, true) &&
           check(NM_ADRENO830_CHIP_ID_KGSL, false, true) &&
           check(NM_ADRENO840_CHIP_ID, false, false) &&
           check(NM_ADRENO840_CHIP_ID, true, true) ? 0 : 1;
}
