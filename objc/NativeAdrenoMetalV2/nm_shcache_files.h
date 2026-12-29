// SPDX-License-Identifier: BSD-2-Clause-Patent AND MIT
// The driver's shader cache files inside a sandbox: where one may be created, and how one is written so that a program
// that may not flush to storage (WebKit's GPU process) can still keep its shaders. Plain POSIX, tested on the host by
// tests/nm_shcache_files_test.cpp.
#pragma once

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// May a file or folder that does not exist yet be created here? Asked in a way that leaves no line in the sandbox log.
//
// sandbox_check(pid, "file-write-create", SANDBOX_FILTER_PATH, path) cannot answer that for the path itself: the kernel
// first looks the path up (vnode_lookup), and when nothing is there the lookup's error is the answer, which the library
// reports as "refused" (macOS 27.3). A file still to be created is therefore always refused, whatever the rules say. A
// symbolic link on the way (/var for /private/var) is followed and does not matter.
//
// So after the path itself the folder above it is asked, then the one above that, until one says yes. The rules that
// open a cache folder name the folder with all it holds, so the folder's answer counts for a new file in it too. Yes
// means "try it": the attempt is the real test and may still fail. When no folder on the way up says yes, the attempt
// would only be refused and logged, so it is left out.
//
// `refuses(p)`: the sandbox's answer for p; true for "no" and also for "there is nothing at p".
template <typename Refuses>
bool nm_shcache_create_refused(const char *path, Refuses &&refuses) {
    char p[1024];
    const size_t n = strlen(path);
    if (n >= sizeof(p)) return false;   // too long to ask about: the attempt decides
    memcpy(p, path, n + 1u);
    while (p[0] != '\0') {
        if (!refuses(p)) return false;
        char *slash = strrchr(p, '/');
        if (!slash) break;
        *slash = '\0';
    }
    return true;
}

// Write `head` and `body` into a new file and put it in place with a rename. Nothing is flushed: the reader checks the
// content (below). false: errno says why, and nothing is left behind.
inline bool nm_shcache_publish(const char *tmpPath, const char *finalPath, const void *head, size_t headLen,
                               const void *body, size_t bodyLen) {
    const int flags = O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC;
    int fd = open(tmpPath, flags, 0600);
    if (fd < 0 && errno == EEXIST) {
        // A writer is at it now, or one died here: after 30 s the file is nobody's.
        struct stat st {};
        const bool stale = stat(tmpPath, &st) == 0 && time(nullptr) - st.st_mtime > 30;
        if (stale) {
            (void)unlink(tmpPath);
            fd = open(tmpPath, flags, 0600);
        } else {
            errno = EEXIST;
        }
    }
    if (fd < 0) return false;
    auto writeAll = [fd](const void *data, size_t len) {
        const uint8_t *p = static_cast<const uint8_t *>(data);
        while (len > 0) {
            const ssize_t n = write(fd, p, len);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            p += n;
            len -= static_cast<size_t>(n);
        }
        return true;
    };
    bool ok = writeAll(head, headLen) && writeAll(body, bodyLen);
    int err = errno;
    if (close(fd) != 0 && ok) {
        ok = false;
        err = errno;
    }
    if (ok && rename(tmpPath, finalPath) == 0) return true;
    if (ok) err = errno;
    (void)unlink(tmpPath);
    errno = err;
    return false;
}

// Take every file out of `dir` and the folders in it. The folders stay: WebKit's GPU process may unlink() but not rmdir().
// Returns the number of files that could not be taken out.
inline unsigned nm_shcache_empty_folder(const char *dir, int depth = 4) {
    DIR *d = opendir(dir);
    if (!d) return errno == ENOENT ? 0u : 1u;
    unsigned left = 0;
    while (const struct dirent *e = readdir(d)) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        char p[1024];
        const int n = snprintf(p, sizeof(p), "%s/%s", dir, e->d_name);
        struct stat st {};
        if (n <= 0 || static_cast<size_t>(n) >= sizeof(p)) {
            ++left;
        } else if (lstat(p, &st) != 0) {
            left += errno != ENOENT;   // gone: another program empties the folder too
        } else if (S_ISDIR(st.st_mode)) {
            left += depth > 0 ? nm_shcache_empty_folder(p, depth - 1) : 1u;
        } else if (unlink(p) != 0) {
            left += errno != ENOENT;
        }
    }
    closedir(d);
    return left;
}

// A library compiled from source, as the cache keeps it: "NMM3", the key it was stored under, the SHA-256 of the library,
// the library. The hash makes a file cut off or left empty by a power loss, or damaged, a miss: it is built again.
static constexpr size_t kNmMslEntryHead = 4u + 32u + 32u;
// `sha256(data, len, out32)`
template <typename Sha256>
void nm_msl_entry_head(uint8_t out[kNmMslEntryHead], const uint8_t key[32], const void *lib, size_t libLen, Sha256 &&sha256) {
    memcpy(out, "NMM3", 4);
    memcpy(out + 4, key, 32);
    sha256(lib, libLen, out + 36);
}
template <typename Sha256>
bool nm_msl_entry_ok(const void *file, size_t fileLen, const uint8_t key[32], Sha256 &&sha256) {
    const uint8_t *f = static_cast<const uint8_t *>(file);
    if (fileLen < kNmMslEntryHead + 4u || memcmp(f, "NMM3", 4) != 0 || memcmp(f + 4, key, 32) != 0) return false;
    if (memcmp(f + kNmMslEntryHead, "MTLB", 4) != 0) return false;
    uint8_t sum[32];
    sha256(f + kNmMslEntryHead, fileLen - kNmMslEntryHead, sum);
    return memcmp(sum, f + 36, 32) == 0;
}
