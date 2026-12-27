// SPDX-License-Identifier: MIT
#include "../service/Request.hpp"
#include <cassert>

using namespace nm::service;
constexpr uint32_t chip = NM_AIR_CHIP_ADRENO_830;
static bool valid(std::span<const uint8_t> bytes, uint32_t target = chip) {
    try {
        Reader reader(bytes);
        (void)decode(target, reader);
        return true;
    } catch (Invalid &) { return false; }
}
int main() {
    uint8_t bits[] = {1, 2, 0, 3};
    NmAirFuncConstValue fc{4, NM_AIR_FC_BOOL, 1, {1}};
    NmAirLinkedFunction link{"f", nullptr, 0, bits, sizeof bits, "entry", &fc, 1};
    NmAirVisibleFunctionTable vft{3, &link, 1};
    NmAirStitchArg input{1, 0};
    NmAirStitchNode node{"f", &input, 1};
    NmAirStitchGraph graph{"g", &node, 1, 0, &link, 1};
    NmAirStageInput stage{};
    stage.attributes[30].stride = 64;
    const char *missing[] = {"m"};
    NmAirCompileRequest req{};
    req.function_name = "g";
    req.stitched_functions = &graph; req.stitched_function_count = 1;
    req.stage_input = &stage;
    req.visible_function_tables = &vft; req.visible_function_table_count = 1;
    req.missing_linked_functions = missing; req.missing_linked_function_count = 1;
    req.xr_srgb_texture_mask = 1ull << 62;
    auto bytes = encode(chip, req);
    Reader reader(bytes);
    auto q = decode(chip, reader);
    assert(q.stage_input != &stage && q.stage_input->attributes[30].stride == 64);
    assert(q.visible_function_tables[0].entries[0].func_constants[0].data[0] == 1);
    assert(q.stitched_functions[0].functions[0].bitcode_bytes != bits);
    assert(!strcmp(q.missing_linked_functions[0], "m"));
    assert(encode(chip, q) == bytes);
    for (size_t n = 0; n < bytes.size(); ++n) assert(!valid({bytes.data(), n}));
    assert(!valid(bytes, chip+1));
    bytes.push_back(0);
    assert(!valid(bytes));
    bytes.pop_back();
    std::memset(bytes.data()+16, 255, 4);
    assert(!valid(bytes));
    input.is_input = 0;
    try { (void)encode(chip, req); assert(false); } catch (Invalid &) {}
}
