// SPDX-License-Identifier: MIT
// Host unit tests for nm_air_prewarm.h (M6-2).

#include "../nm_air_prewarm.h"

#include <atomic>
#include <cassert>
#include <cstdio>
#include <thread>
#include <vector>

static void test_eligibility_gate() {
    assert(nm_air_prewarm_should_schedule(true, true, kNmAirPrewarmChipA830, false));
    assert(nm_air_prewarm_should_schedule(true, true, kNmAirPrewarmChipA830Kgsl, false));
    // Disabled by service mode or config kill-switch.
    assert(!nm_air_prewarm_should_schedule(false, true, kNmAirPrewarmChipA830, false));
    assert(!nm_air_prewarm_should_schedule(true, false, kNmAirPrewarmChipA830, false));
    // Host mock tests must never spawn XPC prewarm.
    assert(!nm_air_prewarm_should_schedule(true, true, kNmAirPrewarmChipA830, true));
    // Canonical A830 chip IDs match resource_contract.h.
    assert(kNmAirPrewarmChipA830 == 0x44050000u);
    assert(kNmAirPrewarmChipA830Kgsl == 0x44050001u);
    // Non-A830 chips (A740 / A840 / unknown) are excluded.
    assert(!nm_air_prewarm_should_schedule(true, true, 0x43050a01u, false));
    assert(!nm_air_prewarm_should_schedule(true, true, 0x07040001u, false));
    assert(!nm_air_prewarm_should_schedule(true, true, 0x44060000u, false));
    assert(!nm_air_prewarm_should_schedule(true, true, 0u, false));
}

static void test_normal_lifecycle() {
    NmAirPrewarmState st;
    assert(st.current() == NmAirPrewarmPhase::Idle);
    assert(st.try_schedule());
    assert(!st.try_schedule());
    assert(st.current() == NmAirPrewarmPhase::Scheduled);
    assert(st.try_begin(/*compiler_already_ready=*/false));
    assert(!st.try_begin(false));
    assert(st.current() == NmAirPrewarmPhase::Running);
    st.finish(/*warmed=*/true);
    assert(st.current() == NmAirPrewarmPhase::Done);
    // Subsequent calls are no-ops.
    assert(!st.try_schedule());
    st.mark_skipped();
    assert(st.current() == NmAirPrewarmPhase::Done);
}

static void test_skip_when_compiler_ready_or_expired() {
    {
        NmAirPrewarmState st;
        assert(st.try_schedule());
        assert(!st.try_begin(/*compiler_already_ready=*/true));
        assert(st.current() == NmAirPrewarmPhase::Skipped);
    }
    {
        NmAirPrewarmState st;
        assert(st.try_schedule());
        st.mark_skipped();
        assert(st.current() == NmAirPrewarmPhase::Skipped);
        assert(!st.try_begin(false));
    }
    {
        NmAirPrewarmState st;
        assert(st.try_schedule());
        assert(st.try_begin(false));
        st.finish(/*warmed=*/false);
        assert(st.current() == NmAirPrewarmPhase::Skipped);
    }
}

static void test_concurrent_schedule_once() {
    NmAirPrewarmState st;
    std::atomic<int> winners{0};
    std::vector<std::thread> threads;
    for (int i = 0; i < 8; ++i) {
        threads.emplace_back([&]() {
            if (st.try_schedule()) {
                winners.fetch_add(1, std::memory_order_relaxed);
            }
        });
    }
    for (auto &t : threads) t.join();
    assert(winners.load() == 1);
    assert(st.current() == NmAirPrewarmPhase::Scheduled);
}

int main() {
    test_eligibility_gate();
    test_normal_lifecycle();
    test_skip_when_compiler_ready_or_expired();
    test_concurrent_schedule_once();
    std::printf("PASS: nm_air_prewarm_test\n");
    return 0;
}
