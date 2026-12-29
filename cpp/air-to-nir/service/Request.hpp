// SPDX-License-Identifier: MIT
#pragma once
#include "../include/air_to_nir/air_cache_cabi.h"
#include <bit>
#include <cstring>
#include <memory>
#include <span>
#include <vector>
#include <type_traits>
#include <utility>

namespace nm::service {
static_assert(std::endian::native == std::endian::little);
// Apple system MPS default.metallib archives reach 17-83 MiB (MPSImage 17M,
// MPSCore 33M, MPSNDArray 83M); keep headroom above 83 MiB for service requests.
constexpr size_t maxBytes = 128u << 20;
constexpr uint32_t version = 1;
struct Invalid {};

struct Writer {
    std::vector<uint8_t> data;

    void bytes(const void *ptr, size_t n) {
        if (!n) return;
        if (!ptr || n > maxBytes - data.size()) throw Invalid{};
        const auto *p = static_cast<const uint8_t *>(ptr);
        data.insert(data.end(), p, p + n);
    }

    template<class T> void number(T v) {
        static_assert(std::is_same_v<T, uint32_t> || std::is_same_v<T, uint64_t>);
        bytes(&v, sizeof v);
    }

    void blob(const uint8_t *p, size_t n) {
        if (n > maxBytes) throw Invalid{};
        number(uint32_t(n));
        bytes(p, n);
    }

    void text(const char *s) {
        size_t n = s ? strnlen(s, 4096) + 1 : 0;
        if (n > 4096) throw Invalid{};
        blob(reinterpret_cast<const uint8_t *>(s), n);
    }

    template<class T, class F> void list(const T *items, uint32_t count, F visit, uint32_t limit = 4096) {
        if (count > limit || (count && !items)) throw Invalid{};
        number(count);
        for (uint32_t i = 0; i < count; ++i) {
            T copy = items[i];
            visit(copy);
        }
    }
};

// Arrays are aligned, owned by the decoder. Strings and bytecode borrow the
// service input only for the duration of BuildRequest.
struct Reader {
    std::span<const uint8_t> rest;
    std::vector<std::shared_ptr<void>> storage;
    size_t budget = maxBytes;

    explicit Reader(std::span<const uint8_t> input) : rest(input) {
        if (rest.size() > maxBytes) throw Invalid{};
    }
    void bytes(void *ptr, size_t n) {
        if (n > rest.size()) throw Invalid{};
        if (n) std::memcpy(ptr, rest.data(), n);
        rest = rest.subspan(n);
    }
    template<class T> void number(T &v) { bytes(&v, sizeof v); }

    void blob(const uint8_t *&p, size_t &size) {
        uint32_t n;
        number(n);
        if (n > rest.size()) throw Invalid{};
        size = n;
        p = n ? rest.data() : nullptr;
        rest = rest.subspan(n);
    }
    void text(const char *&s) {
        const uint8_t *p;
        size_t n;
        blob(p, n);
        if (n > 4096 || (n && (p[n-1] || std::memchr(p, 0, n-1)))) throw Invalid{};
        s = reinterpret_cast<const char *>(p);
    }
    template<class T, class F> void list(const T *&items, uint32_t &count, F visit, uint32_t limit = 4096) {
        number(count);
        if (!count) { items = nullptr; return; }
        if (count > limit || count > budget / sizeof(T) || storage.size() >= 8192) throw Invalid{};
        budget -= count * sizeof(T);
        std::shared_ptr<T[]> array(new T[count]());
        items = array.get();
        storage.emplace_back(array, array.get());
        for (uint32_t i = 0; i < count; ++i) visit(array[i]);
    }
};

template<class IO>
void transfer(IO &io, uint32_t chip, NmAirCompileRequest &q) {
    uint32_t magic = 0x52414d4e, ver = version, abi = NM_AIR_CABI_VERSION, target = chip;
    io.number(magic); io.number(ver); io.number(abi); io.number(target);
    if (magic != 0x52414d4e || ver != version || abi != NM_AIR_CABI_VERSION || target != chip)
        throw Invalid{};
    auto constants = [&](NmAirFuncConstValue &v) {
        io.number(v.index); io.number(v.type); io.number(v.size);
        if (!v.size || v.size > sizeof v.data) throw Invalid{};
        io.bytes(v.data, v.size);
    };
    auto code = [&](auto &v) {
        io.blob(v.metallib_bytes, v.metallib_size);
        io.blob(v.bitcode_bytes, v.bitcode_size);
        if (v.metallib_size && v.bitcode_size) throw Invalid{};
        io.list(v.func_constants, v.func_constant_count, constants);
    };
    auto linked = [&](NmAirLinkedFunction &v) {
        io.text(v.symbol_name); io.text(v.entry_name);
        if (!v.symbol_name) throw Invalid{};
        code(v);
    };
    code(q);
    io.text(q.function_name);
    io.number(q.flags);
    if ((q.flags & ~0xfffu) || (q.flags & (NM_AIR_FLAG_CAPTURE_NIR | NM_AIR_FLAG_CAPTURE_DISASM)))
        throw Invalid{};
    for (auto &n : q.local_size_override) io.number(n);
    io.list(q.missing_linked_functions, q.missing_linked_function_count, [&](const char *&s) {
        io.text(s);
        if (!s) throw Invalid{};
    });
    io.list(q.linked_functions, q.linked_function_count, linked);
    io.list(q.visible_function_tables, q.visible_function_table_count, [&](NmAirVisibleFunctionTable &v) {
        io.number(v.location_index);
        io.list(v.entries, v.entry_count, linked);
    });
    io.list(q.stitched_functions, q.stitched_function_count, [&](NmAirStitchGraph &g) {
        io.text(g.symbol_name); io.number(g.output_node_index);
        uint32_t index = 0;
        io.list(g.nodes, g.node_count, [&](NmAirStitchNode &node) {
            io.text(node.callee_name);
            if (!node.callee_name) throw Invalid{};
            io.list(node.args, node.arg_count, [&](NmAirStitchArg &arg) {
                io.number(arg.is_input); io.number(arg.index);
                if (arg.is_input > 1 || (!arg.is_input && arg.index >= index)) throw Invalid{};
            });
            ++index;
        });
        if (!g.symbol_name || g.output_node_index >= g.node_count) throw Invalid{};
        io.list(g.functions, g.function_count, linked);
    });
    if (!q.metallib_size && !q.bitcode_size && !q.stitched_function_count) throw Invalid{};
    io.number(q.cubic_sampler_mask);
    uint32_t stages = q.stage_input ? 1 : 0;
    io.list(q.stage_input, stages, [&](NmAirStageInput &s) {
        io.number(s.region_buffer);
        for (auto &a : s.attributes) {
            io.number(a.format); io.number(a.buffer_index); io.number(a.offset);
            io.number(a.stride); io.number(a.axis); io.number(a.step_function);
        }
    }, 1);
    io.number(q.bgr10_xr_texture_mask); io.number(q.bgr10_xr_render_mask);
    io.number(q.cs_required_threads);
    io.number(q.bgra10_xr_texture_mask); io.number(q.bgra10_xr_render_mask);
    io.number(q.xr_srgb_texture_mask); io.number(q.xr_srgb_render_mask);
}

inline std::vector<uint8_t> encode(uint32_t chip, NmAirCompileRequest request) {
    Writer w;
    transfer(w, chip, request);
    return std::move(w.data);
}
inline NmAirCompileRequest decode(uint32_t chip, Reader &reader) {
    NmAirCompileRequest q{};
    transfer(reader, chip, q);
    if (!reader.rest.empty()) throw Invalid{};
    return q;
}
} // namespace nm::service
