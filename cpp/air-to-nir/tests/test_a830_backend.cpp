// SPDX-License-Identifier: MIT
// No Apple SDK needed. Synthetic MTLB exercises AIR, sibling linking and the disk cache.
#include "air_to_nir/air_cache_cabi.h"
#include "cleanroom_sibling_mtlb_fixture.hpp"
#include <chrono>
#include <memory>
#include <zlib.h>
#include <cstdio>
#include <cstring>

#ifdef NM_TEST_CACHE_IO
#include <cerrno>
#include <filesystem>
#include <unistd.h>

static unsigned syncs;
static bool denySync, zeroWrite;
extern "C" int __real_fsync(int);
extern "C" ssize_t __real_write(int, const void *, size_t);
extern "C" int __wrap_fsync(int fd) {
    ++syncs;
    if (!denySync) return __real_fsync(fd);
    errno = EPERM;
    return -1;
}
extern "C" ssize_t __wrap_write(int fd, const void *p, size_t n) {
    return zeroWrite ? 0 : __real_write(fd, p, n);
}

static bool sandbox_test(const char *root, uint32_t chip, const NmAirCacheKey &key,
                         const NmAirCompiledShader &cold) {
    namespace fs = std::filesystem;
    const auto dir = fs::path(root) / "com.apple.metal" / std::to_string(chip);
    const auto other = fs::path(root) / "com.apple.metalfe";
    fs::create_directories(dir);
    NmAirCompiledShader hit{};
    syncs = 0;
    denySync = true;
    const auto stored = nm_air_cache_store(dir.c_str(), &key, &cold);
    const auto skipped = syncs == 0;
    const auto denied = nm_air_cache_store(other.c_str(), &key, &cold);
    denySync = false;
    if (!skipped || stored != NM_AIR_CACHE_STORED || syncs != 1 || denied != NM_AIR_CACHE_ERR_IO ||
        nm_air_cache_load(other.c_str(), chip, &key, &hit) != NM_AIR_CACHE_MISS) return false;
    // A failed replacement must not damage an already published shader.
    zeroWrite = true;
    const auto failed = nm_air_cache_store(dir.c_str(), &key, &cold);
    zeroWrite = false;
    if (failed != NM_AIR_CACHE_ERR_IO || !fs::is_empty(other / std::string(key.hex, 2) /
            std::string(key.hex + 2, 2))) return false;
    for (auto &file : fs::directory_iterator(dir))
        if (file.path().extension() != ".data") return false;
    if (nm_air_cache_load(dir.c_str(), chip, &key, &hit) != NM_AIR_CACHE_HIT) return false;
    const bool same = hit.ir3_byte_count == cold.ir3_byte_count &&
                      !std::memcmp(hit.ir3_bytes, cold.ir3_bytes, hit.ir3_byte_count);
    nm_air_shader_free(&hit);
    return same;
}
#endif

static bool archive_test(uint32_t chip, NmAirCompiler *compiler, NmAirCompileRequest req,
                         const NmAirCacheKey &key, const NmAirCompiledShader &cold) {
    using Archive = std::unique_ptr<NmAirArchive, decltype(&nm_air_archive_destroy)>;
    Archive src(nm_air_archive_create(chip), nm_air_archive_destroy);
    Archive dst(nm_air_archive_create(chip), nm_air_archive_destroy);
    Archive wrong(nm_air_archive_create(chip ^ 1), nm_air_archive_destroy);
    NmAirCompiledShader out{};
    if (nm_air_archive_lookup(src.get(), &key, &out) != NM_AIR_CACHE_MISS ||
        nm_air_archive_add_compiled(wrong.get(), &key, &cold) != NM_AIR_CACHE_ERR_MISMATCH ||
        nm_air_archive_add_compiled(src.get(), &key, &cold) != NM_AIR_CACHE_STORED) return false;
    NmAirCacheKey other{};
    req.bgra10_xr_render_mask = 1;
    req.xr_srgb_render_mask = 1;
    NmAirCompiledShader second{};
    std::unique_ptr<NmAirCompiledShader, decltype(&nm_air_shader_free)> cleanup(&second, nm_air_shader_free);
    if (nm_air_cache_compute_key(chip, &req, &other) != NM_AIR_OK ||
        !std::memcmp(key.bytes, other.bytes, sizeof(key.bytes)) ||
        nm_air_compile(compiler, &req, &second) != NM_AIR_OK ||
        nm_air_archive_add_compiled(src.get(), &other, &second) != NM_AIR_CACHE_STORED ||
        nm_air_archive_add_compiled(src.get(), &other, &second) != NM_AIR_CACHE_STORED) return false;
    uint8_t *data = nullptr;
    size_t n = 0;
    if (nm_air_archive_serialize(src.get(), &data, &n) != NM_AIR_CACHE_STORED || n < 128) return false;
    std::unique_ptr<uint8_t, decltype(&nm_air_archive_free_bytes)> owner(data, nm_air_archive_free_bytes);
    src.reset();
    if (nm_air_archive_load_bytes(dst.get(), data, n) != NM_AIR_CACHE_STORED ||
        nm_air_archive_load_bytes(wrong.get(), data, n) != NM_AIR_CACHE_ERR_MISMATCH ||
        nm_air_archive_load_bytes(dst.get(), data, n - 1) != NM_AIR_CACHE_ERR_CORRUPT) return false;
    for (unsigned offset : {0u, 4u, 16u}) {
        data[offset] ^= 1;
        if (nm_air_archive_load_bytes(dst.get(), data, n) !=
            (offset ? NM_AIR_CACHE_ERR_MISMATCH : NM_AIR_CACHE_ERR_CORRUPT)) return false;
        data[offset] ^= 1;
    }
    data[n - 5] ^= 1;
    if (nm_air_archive_load_bytes(dst.get(), data, n) != NM_AIR_CACHE_ERR_CORRUPT) return false;
    // A repaired outer CRC must still fail the per-entry digest.
    uint32_t checksum = crc32(0, data, n - 4);
    for (unsigned i = 0; i < 4; ++i) data[n - 4 + i] = checksum >> (8 * i);
    if (nm_air_archive_load_bytes(dst.get(), data, n) != NM_AIR_CACHE_ERR_CORRUPT) return false;
    owner.reset();
    auto matches = [&](const NmAirCacheKey &id, const NmAirCompiledShader &expected) {
        if (nm_air_archive_lookup(dst.get(), &id, &out) != NM_AIR_CACHE_HIT) return false;
        bool ok = out.ir3_byte_count == expected.ir3_byte_count &&
                  out.reflection.imm_word_count == expected.reflection.imm_word_count &&
                  !std::memcmp(out.ir3_bytes, expected.ir3_bytes, out.ir3_byte_count);
        nm_air_shader_free(&out);
        return ok;
    };
    if (!matches(key, cold) || !matches(other, second)) return false;
    using Clock = std::chrono::steady_clock;
    auto start = Clock::now();
    for (int i = 0; i < 100; ++i)
        if (nm_air_cache_compute_key(chip, &req, &other) != NM_AIR_OK) return false;
    auto split = Clock::now();
    for (int i = 0; i < 100; ++i)
        if (!matches(other, second)) return false;
    using Us = std::chrono::duration<double, std::micro>;
    std::printf("PASS archive chip=%08x bytes=%zu key=%.2fus hit+check+free=%.2fus\n",
                chip, n, Us(split - start).count() / 100, Us(Clock::now() - split).count() / 100);
    return true;
}

static bool check(uint32_t chip, const char *dir) {
    using namespace nm_test_fixture;
    const auto lib = build_synthetic_mtlb({
        {"fragment_main", 1, kBcCallerVisRef, sizeof(kBcCallerVisRef), true},
        {"ColorConvert_f32", 4, kBcSiblingV1, sizeof(kBcSiblingV1), true},
        {"ScaleAlpha", 4, kBcTransitiveHelper, sizeof(kBcTransitiveHelper), true},
    });
    NmAirCompileRequest req{};
    req.metallib_bytes = lib.data();
    req.metallib_size = lib.size();
    req.function_name = "fragment_main";
    req.flags = NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_FS_DESC_SET_1 |
                NM_AIR_FLAG_VERIFY_MTLB_SHA | NM_AIR_FLAG_CAPTURE_DISASM;
    NmAirCompiler *compiler = nullptr;
    NmAirCompiledShader cold{}, warm{};
    NmAirCacheKey key{};
    const bool imm_preamble = nm_air_a840_imm_preamble_enabled() != 0;
    const bool ok =
        nm_air_compiler_create(chip, &compiler) == NM_AIR_OK &&
        nm_air_compiler_has_mesa_backend(compiler) &&
        nm_air_compile(compiler, &req, &cold) == NM_AIR_OK &&
        cold.reflection.chip_id == chip && cold.ir3_bytes && cold.ir3_byte_count &&
        !(cold.reflection.flags & (NM_AIR_REFL_PREAMBLE_CONSTS | NM_AIR_REFL_DOUBLE_THREADSIZE)) &&
        (cold.reflection.flags & NM_AIR_REFL_QCTDD10982019_PVTMEM2X) &&
        (imm_preamble
            ? (!cold.reflection.imm_words && cold.reflection.imm_word_count == 0 &&
               cold.disasm_utf8 &&
               (std::strstr(cold.disasm_utf8, "stc.") || std::strstr(cold.disasm_utf8, "stsc")))
            : (cold.reflection.imm_words && cold.reflection.imm_word_count == 4 &&
               cold.reflection.imm_const_offset_vec4 < cold.reflection.constlen_vec4s)) &&
        cold.disasm_utf8 && std::strstr(cold.disasm_utf8, "mad.f32") &&
        nm_air_cache_compute_key(chip, &req, &key) == NM_AIR_OK &&
        archive_test(chip, compiler, req, key, cold) &&
#ifdef NM_TEST_CACHE_IO
        sandbox_test(dir, chip, key, cold) &&
#endif
        nm_air_cache_load(dir, chip, &key, &warm) == NM_AIR_CACHE_MISS &&
        nm_air_cache_store(dir, &key, &cold) == NM_AIR_CACHE_STORED &&
        nm_air_cache_load(dir, chip, &key, &warm) == NM_AIR_CACHE_HIT &&
        warm.reflection.chip_id == chip && warm.ir3_byte_count == cold.ir3_byte_count &&
        warm.reflection.imm_const_offset_vec4 == cold.reflection.imm_const_offset_vec4 &&
        warm.reflection.imm_word_count == cold.reflection.imm_word_count &&
        (imm_preamble
            ? (!warm.reflection.imm_words)
            : (warm.reflection.imm_words &&
               !std::memcmp(warm.reflection.imm_words, cold.reflection.imm_words, 4 * sizeof(uint32_t)))) &&
        warm.ir3_bytes && !std::memcmp(warm.ir3_bytes, cold.ir3_bytes, cold.ir3_byte_count);
    std::printf("%s chip=%08x backend=%d IR3=%zu cached=%zu\n", ok ? "PASS" : "FAIL", chip,
                compiler ? nm_air_compiler_has_mesa_backend(compiler) : 0,
                cold.ir3_byte_count, warm.ir3_byte_count);
    nm_air_shader_free(&warm);
    nm_air_shader_free(&cold);
    if (compiler) nm_air_compiler_destroy(compiler);
    return ok;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    const bool base = check(NM_AIR_CHIP_ADRENO_830, argv[1]);
    const bool kgsl = check(NM_AIR_CHIP_ADRENO_830_KGSL, argv[1]);
    return base && kgsl ? 0 : 1;
}
