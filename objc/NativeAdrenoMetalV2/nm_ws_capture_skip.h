// SPDX-License-Identifier: BSD-2-Clause-Patent AND MIT
// WindowServer capture-wait skip (word nm-capskip, built in; off with nm-capskip=0 or NATIVE_METAL_DISABLE_CAPSKIP=1).
//
// A WindowServer GPU write to a linear, non-swapchain IOSurface is treated as a screen capture: its command buffer
// waits for the GPU before it reports scheduled, because a capture surface goes back over IPC at that point. Core
// Animation's own frame work also writes such surfaces, between -[CAWindowServerDisplay beginExternalUpdate:
// usingSoftwareRenderer:] and -finishExternalUpdate:withFlags:debugInfo: on WindowServer's main thread, and there
// the wait stalls the main thread for the frame's GPU time. Without it the display has to wait for the frame's GPU
// work itself, and by default it waits at most 50 ms: a frame whose GPU work runs longer is shown unfinished. The
// kernel word icegop_fencewait=1 raises that limit to 1 s. So a write recorded on the main thread inside an update
// that began less than 150 ms ago is not a capture; every other write (another thread, no update open, a stale
// update, replayd) keeps the wait. Only the wait for the GPU is dropped, never the wait for the submission: a plain
// -commit of a buffer with a skipped write still returns only after the buffer is submitted, so its work reaches the
// ring before the swap. Method of UniXNU/NativeMetal pull request 95 (first rule only), written fresh. Pure
// functions, shared by the front end and its host test.
#ifndef NM_WS_CAPTURE_SKIP_H
#define NM_WS_CAPTURE_SKIP_H

#include <stdint.h>

// An update older than this is not trusted (a finish that never came, or a stalled main thread).
static constexpr uint64_t kNmWsCaptureSkipWindowNs = 150000000ULL;
// Cadence of the nmv2-wscap counter line.
static constexpr uint64_t kNmWsCaptureLogPeriodNs = 10000000000ULL;

// The decision for one capture-shaped write. Every value but SKIP keeps the wait and names why.
enum NmWsCapDecision : uint8_t {
    NM_WS_CAP_SKIP = 0,
    NM_WS_CAP_KEEP_OFF = 1,           // nm-capskip=0, the hook is not installed, or not WindowServer (replayd)
    NM_WS_CAP_KEEP_OTHER_THREAD = 2,  // recorded on a thread other than WindowServer's main thread
    NM_WS_CAP_KEEP_NO_UPDATE = 3,     // no update open
    NM_WS_CAP_KEEP_STALE = 4,         // the open update began 150 ms ago or more
};

static inline NmWsCapDecision nm_ws_capture_decide(bool capskip_on, bool hooked, bool on_main_thread, bool in_update,
                                                   uint64_t update_start_ns, uint64_t now_ns) {
    if (!capskip_on || !hooked) return NM_WS_CAP_KEEP_OFF;
    if (!on_main_thread) return NM_WS_CAP_KEEP_OTHER_THREAD;
    if (!in_update || update_start_ns == 0ULL) return NM_WS_CAP_KEEP_NO_UPDATE;
    if (now_ns < update_start_ns || now_ns - update_start_ns >= kNmWsCaptureSkipWindowNs) return NM_WS_CAP_KEEP_STALE;
    return NM_WS_CAP_SKIP;
}

// true: this capture-shaped write is frame work and its command buffer does not wait for the GPU.
static inline bool nm_ws_capture_skip(bool capskip_on, bool hooked, bool on_main_thread, bool in_update,
                                      uint64_t update_start_ns, uint64_t now_ns) {
    return nm_ws_capture_decide(capskip_on, hooked, on_main_thread, in_update, update_start_ns, now_ns) ==
           NM_WS_CAP_SKIP;
}

// The reason bit a kept write leaves on its command buffer (0 for a skipped one).
static inline uint8_t nm_ws_capture_keep_bit(NmWsCapDecision d) {
    return d == NM_WS_CAP_SKIP ? (uint8_t)0u : (uint8_t)(1u << (unsigned)d);
}

// -commit of a command buffer: true when it must return only after the buffer is submitted. A real capture write
// keeps the rule it has had (not with a present, not with shadow work); a skipped write waits for the
// submission in every case but a present, which keeps the present path's own ordering. The GPU wait itself happens
// on the submit path, only for real capture writes.
static inline bool nm_ws_commit_waits_for_submission(bool capture_write, bool skipped_write, bool has_present,
                                                     bool has_shadow) {
    if (has_present) return false;
    if (capture_write && !has_shadow) return true;
    return skipped_write;
}

// -commit: a buffer with a capture write or a skipped one never takes an offload path (async commit, nm-ws-offload,
// display hold), so it cannot return before its submission.
static inline bool nm_ws_commit_may_offload(bool capture_write, bool skipped_write) {
    return !capture_write && !skipped_write;
}

// true: a counter line is due (the first call, or a full period after the last line).
static inline bool nm_ws_capture_log_due(uint64_t last_ns, uint64_t now_ns) {
    return last_ns == 0ULL || (now_ns >= last_ns && now_ns - last_ns >= kNmWsCaptureLogPeriodNs);
}

#endif  // NM_WS_CAPTURE_SKIP_H
