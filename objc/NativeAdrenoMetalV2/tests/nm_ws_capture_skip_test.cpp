// SPDX-License-Identifier: BSD-2-Clause-Patent AND MIT
// Host test of the WindowServer capture-wait skip rules (nm_ws_capture_skip.h): only a write on the main thread inside
// an update younger than 150 ms skips the GPU wait, with the word on and the begin / finish hook installed; every
// other case keeps the wait and names why. A buffer with a skipped write still waits for its submission in -commit and
// never takes an offload path. Also the 10 s cadence of the counter line. Nothing runs on a GPU.
#include <cstdio>

#include "../nm_ws_capture_skip.h"

namespace {
int g_fail = 0;
int g_checks = 0;
void check(bool ok, const char *what) {
    ++g_checks;
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", what);
        ++g_fail;
    }
}
}  // namespace

int main() {
    const uint64_t t0 = 5000000000ULL;  // the update began 5 s after boot
    const uint64_t ms = 1000000ULL;
    // The skip: word on, hooked, main thread, inside an update, young.
    check(nm_ws_capture_skip(true, true, true, true, t0, t0), "update just begun: skip");
    check(nm_ws_capture_skip(true, true, true, true, t0, t0 + 2 * ms), "2 ms into the update: skip");
    check(nm_ws_capture_skip(true, true, true, true, t0, t0 + 150 * ms - 1), "149.999999 ms: skip");
    // Real captures and everything not clearly frame work keep the wait.
    check(!nm_ws_capture_skip(true, true, true, true, t0, t0 + 150 * ms), "150 ms: wait");
    check(!nm_ws_capture_skip(true, true, true, true, t0, t0 + 900 * ms), "stale update: wait");
    check(!nm_ws_capture_skip(true, true, true, false, t0, t0 + 2 * ms), "no update open (a capture request): wait");
    check(!nm_ws_capture_skip(true, true, false, true, t0, t0 + 2 * ms), "another thread: wait");
    check(!nm_ws_capture_skip(true, false, true, true, t0, t0 + 2 * ms), "hook not installed: wait");
    check(!nm_ws_capture_skip(false, true, true, true, t0, t0 + 2 * ms), "nm-capskip=0: wait");
    check(!nm_ws_capture_skip(true, true, true, true, 0, 2 * ms), "no begin seen yet: wait");
    check(!nm_ws_capture_skip(true, true, true, true, t0, t0 - 1), "clock before the begin: wait");
    // The reason of each kept wait (counters kept_*).
    check(nm_ws_capture_decide(false, true, true, true, t0, t0) == NM_WS_CAP_KEEP_OFF, "reason: word off");
    check(nm_ws_capture_decide(true, false, true, true, t0, t0) == NM_WS_CAP_KEEP_OFF, "reason: not hooked");
    check(nm_ws_capture_decide(true, true, false, true, t0, t0) == NM_WS_CAP_KEEP_OTHER_THREAD, "reason: other thread");
    check(nm_ws_capture_decide(true, true, false, false, t0, t0) == NM_WS_CAP_KEEP_OTHER_THREAD,
          "reason: other thread wins over no update");
    check(nm_ws_capture_decide(true, true, true, false, t0, t0) == NM_WS_CAP_KEEP_NO_UPDATE, "reason: no update");
    check(nm_ws_capture_decide(true, true, true, true, 0, t0) == NM_WS_CAP_KEEP_NO_UPDATE, "reason: no begin seen");
    check(nm_ws_capture_decide(true, true, true, true, t0, t0 + 150 * ms) == NM_WS_CAP_KEEP_STALE, "reason: stale");
    check(nm_ws_capture_decide(true, true, true, true, t0, t0 - 1) == NM_WS_CAP_KEEP_STALE, "reason: clock backwards");
    check(nm_ws_capture_keep_bit(NM_WS_CAP_SKIP) == 0u, "skip leaves no reason bit");
    check(nm_ws_capture_keep_bit(NM_WS_CAP_KEEP_OTHER_THREAD) == 4u && nm_ws_capture_keep_bit(NM_WS_CAP_KEEP_NO_UPDATE) == 8u &&
              nm_ws_capture_keep_bit(NM_WS_CAP_KEEP_STALE) == 16u && nm_ws_capture_keep_bit(NM_WS_CAP_KEEP_OFF) == 2u,
          "distinct reason bits");
    // -commit: only the GPU wait is dropped, never the wait for the submission (copy_forward flushed by -commit).
    check(nm_ws_commit_waits_for_submission(false, true, false, false), "skipped write: commit waits for submission");
    check(nm_ws_commit_waits_for_submission(false, true, false, true), "skipped write with shadow work: still waits");
    check(!nm_ws_commit_waits_for_submission(false, true, true, false), "skipped write with a present: present order");
    check(nm_ws_commit_waits_for_submission(true, false, false, false), "capture write: waits (unchanged)");
    check(!nm_ws_commit_waits_for_submission(true, false, false, true), "capture write with shadow work: unchanged");
    check(nm_ws_commit_waits_for_submission(true, true, false, true), "capture and skipped write with shadow: waits");
    check(!nm_ws_commit_waits_for_submission(false, false, false, false), "plain buffer: no wait");
    check(!nm_ws_commit_may_offload(false, true), "skipped write: no offload path");
    check(!nm_ws_commit_may_offload(true, false), "capture write: no offload path");
    check(nm_ws_commit_may_offload(false, false), "plain buffer: offload allowed");
    // Counter line cadence.
    check(nm_ws_capture_log_due(0, t0), "first line due at once");
    check(!nm_ws_capture_log_due(t0, t0 + 9999 * ms), "9.999 s: not due");
    check(nm_ws_capture_log_due(t0, t0 + 10000 * ms), "10 s: due");
    check(!nm_ws_capture_log_due(t0, t0 - 1), "clock before the last line: not due");
    if (g_fail) {
        std::fprintf(stderr, "FAIL: %d of %d check(s)\n", g_fail, g_checks);
        return 1;
    }
    std::printf("PASS: WindowServer capture-wait skip: %d checks (main thread inside an update younger than 150 ms "
                "skips the GPU wait; other threads, no update, stale updates, no hook and nm-capskip=0 wait, each with "
                "its reason; a skipped buffer still waits for its submission and is never offloaded; 10 s counter "
                "line)\n",
                g_checks);
    return 0;
}
