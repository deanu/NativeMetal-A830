// SPDX-License-Identifier: MIT
// Run the plugin in a separate process and compare with the in-process IR3 compiler.
#include "../service/Request.hpp"
#include "../service/Reply.hpp"
#include "cleanroom_sibling_mtlb_fixture.hpp"
#include <cassert>
#include <cstdio>
#include <sys/wait.h>
#include <unistd.h>

extern "C" {
void *MTLCompilerCreate(const void *, size_t) noexcept;
void MTLCompilerDelete(void *) noexcept;
void MTLCompilerReleaseReply(void *) noexcept;
int MTLCompilerBuildRequestWithSerializedBitcode(void *, const void *, size_t, uint32_t,
    const void *, size_t, const void **, size_t *, const void **, size_t *,
    const void **, size_t *, const char **) noexcept;
}

static void worker(int fd, uint32_t chip, const std::vector<uint8_t> &bytes) {
    assert(!MTLCompilerCreate(nullptr, 0));
    uint32_t bad = 1;
    assert(!MTLCompilerCreate(&bad, sizeof bad));
    auto *c = MTLCompilerCreate(&chip, sizeof chip);
    assert(c);
    const void *out, *stats, *timing;
    size_t n, sn, tn;
    const char *message;
    auto build = [&](size_t len) {
        auto rc = MTLCompilerBuildRequestWithSerializedBitcode(c, bytes.data(), len, 0, nullptr, 0,
            &out, &n, &stats, &sn, &timing, &tn, &message);
        assert(!stats && !sn && !timing && !tn);
        if (rc) assert(!out && !n && message);
        else assert(out && n && !message);
        return rc;
    };
    assert(build(1));
    assert(!build(bytes.size()));
    auto *first = static_cast<const uint8_t *>(out);
    std::vector<uint8_t> copy(first, first+n);
    assert(build(bytes.size()));
    assert(!memcmp(first, copy.data(), copy.size()));
    MTLCompilerReleaseReply(c);
    assert(!build(bytes.size()));
    assert(n == copy.size() && !memcmp(copy.data(), out, n));
    for (size_t i = 0; i < n;) {
        auto wrote = write(fd, static_cast<const uint8_t *>(out)+i, n-i);
        assert(wrote > 0);
        i += wrote;
    }
    MTLCompilerReleaseReply(c);
    nm::service::Reader reader(bytes);
    auto missing = nm::service::decode(chip, reader);
    const char *symbol = "missing";
    missing.missing_linked_functions = &symbol;
    missing.missing_linked_function_count = 1;
    const auto wire = nm::service::encode(chip, missing);
    assert(!MTLCompilerBuildRequestWithSerializedBitcode(c, wire.data(), wire.size(), 0, nullptr, 0,
            &out, &n, &stats, &sn, &timing, &tn, &message));
    NmAirCacheKey key{};
    assert(nm_air_cache_compute_key(chip, &missing, &key) == NM_AIR_OK);
    std::span<const uint8_t> deferred(static_cast<const uint8_t *>(out), n);
    assert(nm::service::isDeferred(key, deferred));
    key.bytes[0] ^= 1;
    assert(!nm::service::isDeferred(key, deferred));
    MTLCompilerReleaseReply(c);
    MTLCompilerDelete(c);
}

int main() {
    using namespace nm_test_fixture;
    auto lib = build_synthetic_mtlb({
        {"fragment_main", 1, kBcCallerVisRef, sizeof kBcCallerVisRef, true},
        {"ColorConvert_f32", 4, kBcSiblingV1, sizeof kBcSiblingV1, true},
        {"ScaleAlpha", 4, kBcTransitiveHelper, sizeof kBcTransitiveHelper, true},
    });
    NmAirCompileRequest req{};
    req.metallib_bytes = lib.data();
    req.metallib_size = lib.size();
    req.function_name = "fragment_main";
    req.flags = NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_FS_DESC_SET_1 | NM_AIR_FLAG_VERIFY_MTLB_SHA;
    for (auto chip : {NM_AIR_CHIP_ADRENO_830, NM_AIR_CHIP_ADRENO_830_KGSL}) {
        int p[2];
        assert(pipe(p) == 0);
        auto bytes = nm::service::encode(chip, req);
        pid_t pid = fork();
        assert(pid >= 0);
        if (!pid) {
            close(p[0]);
            worker(p[1], chip, bytes);
            _exit(0);
        }
        close(p[1]);
        std::vector<uint8_t> reply;
        uint8_t buf[4096];
        for (;;) {
            auto n = read(p[0], buf, sizeof buf);
            assert(n >= 0);
            if (!n) break;
            reply.insert(reply.end(), buf, buf+n);
        }
        close(p[0]);
        int status;
        assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status));
        NmAirCompiler *compiler = nullptr;
        NmAirCompiledShader oracle{}, result{};
        NmAirCacheKey key{};
        assert(nm_air_cache_compute_key(chip, &req, &key) == NM_AIR_OK);
        assert(nm_air_compiler_create(chip, &compiler) == NM_AIR_OK);
        assert(nm_air_compile(compiler, &req, &oracle) == NM_AIR_OK);
        std::vector<uint8_t> expected;
        assert(nm::service::pack(key, oracle, expected) && expected == reply);
        assert(!nm::service::unpack(chip+1, key, reply, result));
        assert(nm::service::unpack(chip, key, reply, result));
        assert(result.ir3_byte_count == oracle.ir3_byte_count &&
               !memcmp(result.ir3_bytes, oracle.ir3_bytes, result.ir3_byte_count));
        std::printf("PASS chip=%08x request=%zu reply=%zu IR3=%zu\n",
                    chip, bytes.size(), reply.size(), result.ir3_byte_count);
        nm_air_shader_free(&result);
        reply.back() ^= 1;
        assert(!nm::service::unpack(chip, key, reply, result));
        nm_air_shader_free(&oracle);
        nm_air_compiler_destroy(compiler);
    }
}
