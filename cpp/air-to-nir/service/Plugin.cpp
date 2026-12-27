// SPDX-License-Identifier: MIT
// Metal compiler service plugin ABI. One compiler and outstanding reply per connection.
#include "Request.hpp"
#include "Reply.hpp"
#include <mutex>
#include <cstdio>

namespace {
struct Connection {
    uint32_t chip{};
    NmAirCompiler *compiler{};
    std::mutex lock;
    std::vector<uint8_t> reply;
    char message[512]{};
    ~Connection() { if (compiler) nm_air_compiler_destroy(compiler); }
};
}
#define ENTRY extern "C" __attribute__((visibility("default")))

ENTRY void *MTLCompilerCreate(const void *target, size_t size) noexcept try {
    if (!target || size != sizeof(uint32_t)) return nullptr;
    auto c = std::make_unique<Connection>();
    std::memcpy(&c->chip, target, size);
    if (c->chip != NM_AIR_CHIP_ADRENO_830 && c->chip != NM_AIR_CHIP_ADRENO_830_KGSL)
        return nullptr;
    return c.release();
} catch (...) { return nullptr; }

ENTRY void MTLCompilerDelete(void *context) noexcept {
    delete static_cast<Connection *>(context);
}

ENTRY void MTLCompilerReleaseReply(void *context) noexcept try {
    if (!context) return;
    auto &c = *static_cast<Connection *>(context);
    std::lock_guard guard(c.lock);
    std::vector<uint8_t>().swap(c.reply);
} catch (...) {}

ENTRY int MTLCompilerBuildRequestWithSerializedBitcode(
    void *context, const void *key, size_t length, uint32_t, const void *, size_t,
    const void **binary, size_t *size, const void **stats, size_t *statsSize,
    const void **timing, size_t *timingSize, const char **error) noexcept try {
    if (!binary || !size || !stats || !statsSize || !timing || !timingSize || !error) return 1;
    *binary = *stats = *timing = nullptr;
    *size = *statsSize = *timingSize = 0;
    *error = "Invalid NM AIR request";
    if (!context || !key || !length) return 1;
    auto &c = *static_cast<Connection *>(context);
    std::lock_guard guard(c.lock);
    if (!c.reply.empty()) {
        *error = "NM AIR reply still in use";
        return 1;
    }

    // The driver's key carries the whole request, including original metallib siblings.
    // Metal's compute entry is only the transport and is never submitted to a GPU.
    nm::service::Reader reader({static_cast<const uint8_t *>(key), length});
    auto request = nm::service::decode(c.chip, reader);
    NmAirCacheKey id{};
    if (nm_air_cache_compute_key(c.chip, &request, &id) != NM_AIR_OK) return 1;
    if (!c.compiler && nm_air_compiler_create(c.chip, &c.compiler) != NM_AIR_OK) {
        *error = "NM AIR compiler unavailable";
        return 1;
    }
    NmAirCompiledShader shader{};
    std::unique_ptr<NmAirCompiledShader, decltype(&nm_air_shader_free)> cleanup(&shader, nm_air_shader_free);
    const auto status = nm_air_compile(c.compiler, &request, &shader);
    std::vector<uint8_t> result;
    if (status == NM_AIR_ERR_MISSING_LINKED_FUNCTION) {
        result = nm::service::deferred(id);
    } else if (status != NM_AIR_OK) {
        std::snprintf(c.message, sizeof c.message, "NM AIR (%d) %.460s", int(status),
                      shader.error_detail_utf8 ? shader.error_detail_utf8 : "");
        *error = c.message;
        return 1;
    } else if (!nm::service::pack(id, shader, result)) {
        return 1;
    }
    c.reply.swap(result);
    *binary = c.reply.data();
    *size = c.reply.size();
    *error = nullptr;
    return 0;
} catch (...) {
    if (error) *error = "Rejected NM AIR request";
    return 1;
}
