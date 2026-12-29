// SPDX-License-Identifier: BSD-2-Clause-Patent AND MIT
// Host test of nm_shcache_files.h: where a sandboxed program may keep its shaders, and how a file gets there.
//  1. The question to the sandbox. The stand-in answers like the kernel: it looks the path up first and says "refused"
//     when nothing is there. Rules as in the profiles of macOS 27.3 (app sandbox, WebKit's GPU process, replayd) and of
//     Chromium's GPU process. The cache folder is reached through a symbolic link, as /var is.
//  2. The write. A flush to storage is refused with EPERM, as in WebKit's GPU process: the file must still be kept, and
//     nothing may try to flush at all.
//  3. The library entry. Every cut-off, emptied or damaged file is a miss.
//  4. A damaged module folder is emptied; its folders stay (rmdir is refused, as in WebKit's GPU process).
#include "../nm_shcache_files.h"

#include <climits>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <sys/resource.h>
#include <vector>

static int gFlushes = 0;
extern "C" int fsync(int) {   // the executable's own fsync wins over libc's for everything linked into it
    ++gFlushes;
    errno = EPERM;
    return -1;
}

static int gRmdirs = 0;
extern "C" int rmdir(const char *) {
    ++gRmdirs;
    errno = EPERM;
    return -1;
}

static int gChecks = 0, gFails = 0;
static void check(bool ok, const std::string &what) {
    ++gChecks;
    if (ok) return;
    ++gFails;
    fprintf(stderr, "FAIL: %s\n", what.c_str());
}

namespace {
struct Rule {   // a create is allowed at `path` and below it, or only below it with the folder itself
    std::string path;
    bool foldersOnly;
};
struct Sandbox {
    std::vector<Rule> rules;
    int asked = 0;
    bool allowed(const std::string &p, bool isDir) const {
        for (const Rule &r : rules) {
            if (r.foldersOnly && !isDir) continue;
            if (p == r.path || p.compare(0, r.path.size() + 1u, r.path + "/") == 0) return true;
        }
        return false;
    }
    bool refuses(const char *path) {
        ++asked;
        char real[PATH_MAX];
        struct stat st {};
        if (!realpath(path, real) || stat(real, &st) != 0) return true;
        return !allowed(real, S_ISDIR(st.st_mode));
    }
};
void makeDirs(const std::string &p) {
    for (size_t i = 1; i <= p.size(); ++i)
        if (i == p.size() || p[i] == '/') (void)mkdir(p.substr(0, i).c_str(), 0755);
}
std::string slurp(const std::string &p) {
    std::string s;
    if (FILE *f = fopen(p.c_str(), "rb")) {
        char b[4096];
        for (size_t n; (n = fread(b, 1, sizeof(b), f)) > 0;) s.append(b, n);
        fclose(f);
    }
    return s;
}
bool exists(const std::string &p) {
    struct stat st {};
    return stat(p.c_str(), &st) == 0;
}
// Not SHA-256: the entry only needs a function whose result changes with every byte.
void toyHash(const void *data, size_t len, uint8_t *out) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    uint64_t h[4] = {1469598103934665603ull ^ len, 11400714819323198485ull, 14029467366897019727ull, 1609587929392839161ull};
    for (size_t i = 0; i < len; ++i)
        for (int k = 0; k < 4; ++k) h[k] = (h[k] ^ (p[i] + 257u * static_cast<unsigned>(k))) * 1099511628211ull + (h[(k + 1) & 3] >> 7);
    memcpy(out, h, 32);
}
} // namespace

int main() {
    char tmpl[] = "/tmp/nm_shcache_files_test.XXXXXX";
    char real[PATH_MAX];
    if (!mkdtemp(tmpl) || !realpath(tmpl, real)) return 2;
    const std::string root = real, user = root + "/private/var/folders/_p/u0";
    makeDirs(user + "/C/com.apple.Safari");
    makeDirs(root + "/private/var/tmp");
    if (symlink("private/var", (root + "/var").c_str()) != 0) return 2;
    const std::string shown = root + "/var/folders/_p/u0/C/";   // as confstr(_CS_DARWIN_USER_CACHE_DIR) gives it

    // 1. The question.
    auto refused = [](Sandbox &sb, const std::string &p) {
        return nm_shcache_create_refused(p.c_str(), [&](const char *q) { return sb.refuses(q); });
    };
    Sandbox app{{{user + "/C/com.apple.Safari", false}}};
    const std::string cache = shown + "com.apple.Safari//NativeAdrenoMetalV2-air-cache";   // confstr ends in a slash
    check(app.refuses(cache.c_str()), "asked about a folder still to be made, the sandbox says no although its rules say yes");
    check(!refused(app, cache), "the app's own cache folder may be made");
    makeDirs(user + "/C/com.apple.Safari/NativeAdrenoMetalV2-air-cache");
    check(!refused(app, cache + "/.nm_probe.1.2"), "a new file in it may be made");
    check(!refused(app, cache + "/ab/cd/ef.nmir3"), "folders still missing on the way do not matter");
    check(!refused(app, cache), "the same once the folder is there");
    check(refused(app, shown + "NativeAdrenoMetalV2-air-cache"), "not in the folder all programs share");
    check(refused(app, root + "/var/tmp/NativeAdrenoMetalV2-air-cache-501"), "not in /var/tmp");
    check(refused(app, root + "/Users" "/o/Library/Caches/x"), "not where nothing exists at all");
    check(refused(app, "relative/path"), "a relative path ends at its first part");
    Sandbox none{{}};
    check(refused(none, cache) && refused(none, "/"), "a program without any cache folder is refused everywhere");
    check(none.asked < 40, "and asks once for each folder on the way up");
    // Chromium's GPU process: its folder by name, below it only folders under com.apple.metal and files named by a rule.
    const std::string chrome = user + "/C/com.google.Chrome.helper";
    Sandbox gpu{{{chrome, true}}};
    const std::string metal = shown + "com.google.Chrome.helper/com.apple.metal/NativeAdrenoMetalV2-air-cache";
    check(refused(gpu, metal), "Chromium's folder cannot be asked about before it exists");
    makeDirs(chrome);
    check(!refused(gpu, metal), "once it exists the folders below may be made");
    makeDirs(chrome + "/com.apple.metal/NativeAdrenoMetalV2-air-cache");
    check(!refused(gpu, metal + "/functions10001234.data.tmp"), "and the files in them are tried");
    const std::string longPath(1100u, 'x');
    int longAsked = 0;
    check(!nm_shcache_create_refused(longPath.c_str(), [&](const char *) { return ++longAsked > 0; }) && longAsked == 0,
          "a path too long to ask about is left to the attempt");

    // 2. The write.
    const std::string dir = user + "/C/com.apple.Safari/", fin = dir + "lib.mtlb", tmp = fin + ".tmp";
    const std::string head = "HEAD", body(300000u, 'b');
    auto publish = [&](const std::string &t, const std::string &f, const std::string &h, const std::string &b) {
        return nm_shcache_publish(t.c_str(), f.c_str(), h.data(), h.size(), b.data(), b.size());
    };
    check(publish(tmp, fin, head, body) && slurp(fin) == head + body && !exists(tmp), "a file is written and put in place");
    check(publish(tmp, fin, "", "second") && slurp(fin) == "second", "a later write replaces it whole");
    check(gFlushes == 0, "nothing asks for a flush to storage");
    check(!publish(dir + "missing/x.tmp", dir + "missing/x", head, body) && errno == ENOENT, "no folder: an error, errno kept");
    makeDirs(dir + "isdir");
    check(!publish(tmp, dir + "isdir", head, body) && errno == EISDIR && !exists(tmp), "a failed rename leaves no temporary file");
    // Another writer holds the temporary name (the sandbox's file names allow only one).
    { FILE *f = fopen(tmp.c_str(), "wb"); fputs("other", f); fclose(f); }
    check(!publish(tmp, fin, head, body) && errno == EEXIST && slurp(tmp) == "other" && slurp(fin) == "second",
          "a fresh temporary file belongs to someone else");
    struct timespec old[2] = {{time(nullptr) - 60, 0}, {time(nullptr) - 60, 0}};
    check(utimensat(AT_FDCWD, tmp.c_str(), old, 0) == 0 && publish(tmp, fin, head, body) && slurp(fin) == head + body && !exists(tmp),
          "one left behind 60 s ago is taken over");
    struct rlimit whole {}, small {};   // a write that stops half way, as on a full disk
    getrlimit(RLIMIT_FSIZE, &whole);
    small = whole;
    small.rlim_cur = 1000;
    signal(SIGXFSZ, SIG_IGN);
    setrlimit(RLIMIT_FSIZE, &small);
    const bool half = publish(tmp, fin, "", std::string(200000u, 'c'));
    const int halfErr = errno;
    setrlimit(RLIMIT_FSIZE, &whole);
    check(!half && halfErr == EFBIG && !exists(tmp) && slurp(fin) == head + body, "a write that stops half way leaves the old file");

    // 3. The library entry.
    uint8_t key[32], other[32];
    for (int i = 0; i < 32; ++i) key[i] = static_cast<uint8_t>(i * 5 + 1), other[i] = static_cast<uint8_t>(i);
    std::string lib = "MTLB";
    for (int i = 0; i < 5000; ++i) lib.push_back(static_cast<char>(i * 31 >> 3));
    uint8_t h[kNmMslEntryHead];
    nm_msl_entry_head(h, key, lib.data(), lib.size(), toyHash);
    const std::string entry = std::string(reinterpret_cast<const char *>(h), sizeof(h)) + lib;
    auto ok = [&](const std::string &e, const uint8_t *k) { return nm_msl_entry_ok(e.data(), e.size(), k, toyHash); };
    check(ok(entry, key), "a whole entry is taken");
    check(!ok(entry, other), "not under another key");
    int hits = 0;
    for (size_t n = 0; n < entry.size(); ++n) hits += ok(entry.substr(0, n), key);
    check(hits == 0, "cut off anywhere: a miss");
    for (size_t n = 0; n < entry.size(); n += 7) {   // the right length, the rest never written
        std::string e = entry;
        for (size_t i = n; i < e.size(); ++i) e[i] = 0;
        hits += ok(e, key) && e != entry;
    }
    check(hits == 0, "zeros from any point on: a miss");
    for (size_t n = 0; n < entry.size(); n += 3) {
        std::string e = entry;
        e[n] = static_cast<char>(e[n] ^ 0x10);
        hits += ok(e, key);
    }
    check(hits == 0, "one changed bit: a miss");
    check(!ok(lib, key) && !ok("NMML" + entry.substr(4), key) && !ok("", key), "the formats before are a miss, not an error");

    // 4. The module folder.
    const std::string mods = user + "/C/com.apple.Safari/mods";
    auto touch = [](const std::string &f) { if (FILE *o = fopen(f.c_str(), "wb")) { fputs("x", o); fclose(o); } };
    auto fill = [&]() {
        makeDirs(mods + "/1ABC/deep");
        makeDirs(mods + "/2DEF");
        for (const char *f : {"/modules.timestamp", "/1ABC/base.pcm", "/1ABC/metal.pcm", "/1ABC/deep/x.pcm", "/2DEF/metal.pcm"}) touch(mods + f);
        check(symlink(fin.c_str(), (mods + "/2DEF/metal.pcm.lock").c_str()) == 0, "a link beside the module files");
    };
    fill();
    check(nm_shcache_empty_folder(mods.c_str()) == 0u, "a filled folder is emptied");
    check(!exists(mods + "/modules.timestamp") && !exists(mods + "/1ABC/base.pcm") && !exists(mods + "/1ABC/metal.pcm") &&
              !exists(mods + "/1ABC/deep/x.pcm") && !exists(mods + "/2DEF/metal.pcm"), "every file is gone");
    struct stat ln {};
    check(lstat((mods + "/2DEF/metal.pcm.lock").c_str(), &ln) != 0 && exists(fin), "a link goes, what it points to stays");
    check(exists(mods + "/1ABC/deep") && exists(mods + "/2DEF") && gRmdirs == 0, "the folders stay, no rmdir is tried");
    check(nm_shcache_empty_folder(mods.c_str()) == 0u && nm_shcache_empty_folder((mods + "/none").c_str()) == 0u,
          "an empty or missing folder is fine");
    fill();
    chmod((mods + "/1ABC").c_str(), 0555);
    if (access((mods + "/1ABC").c_str(), W_OK) != 0) {   // not as root
        check(nm_shcache_empty_folder(mods.c_str()) == 2u && exists(mods + "/1ABC/base.pcm") && !exists(mods + "/2DEF/metal.pcm"),
              "files that may not be taken out are counted, the others go");
    }
    chmod((mods + "/1ABC").c_str(), 0755);

    const std::string rm = "rm -rf '" + root + "'";
    if (system(rm.c_str()) != 0) fprintf(stderr, "note: %s not removed\n", root.c_str());
    printf("%s: shader cache files: %d checks, %d failed\n", gFails ? "FAIL" : "PASS", gChecks, gFails);
    return gFails ? 1 : 0;
}
