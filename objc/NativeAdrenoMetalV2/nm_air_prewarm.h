// SPDX-License-Identifier: MIT
// nm_air_prewarm.h — Eligibility gate and concurrency-safe state machine for
// background MTLCompilerService XPC prewarming on Adreno 830.

#pragma once

#include <atomic>
#include <cstdint>

#include "../../schema/include/native_metal/resource_contract.h"

static constexpr uint32_t kNmAirPrewarmChipA830 = NM_ADRENO830_CHIP_ID;
static constexpr uint32_t kNmAirPrewarmChipA830Kgsl = NM_ADRENO830_CHIP_ID_KGSL;

enum class NmAirPrewarmPhase : uint8_t {
    Idle = 0,
    Scheduled = 1,
    Running = 2,
    Done = 3,
    Skipped = 4,
};

static inline bool nm_air_prewarm_is_a830_chip(uint32_t chip_id) {
    return chip_id == kNmAirPrewarmChipA830 || chip_id == kNmAirPrewarmChipA830Kgsl;
}

static inline bool nm_air_prewarm_should_schedule(bool service_enabled,
                                                  bool config_enabled,
                                                  uint32_t chip_id,
                                                  bool is_host_test) {
    return service_enabled && config_enabled && !is_host_test &&
           nm_air_prewarm_is_a830_chip(chip_id);
}

struct NmAirPrewarmState {
    std::atomic<uint8_t> phase{static_cast<uint8_t>(NmAirPrewarmPhase::Idle)};

    NmAirPrewarmPhase current() const {
        return static_cast<NmAirPrewarmPhase>(phase.load(std::memory_order_acquire));
    }

    // Atomically transition Idle -> Scheduled. Only the first caller succeeds.
    bool try_schedule() {
        uint8_t expected = static_cast<uint8_t>(NmAirPrewarmPhase::Idle);
        return phase.compare_exchange_strong(
            expected, static_cast<uint8_t>(NmAirPrewarmPhase::Scheduled),
            std::memory_order_acq_rel, std::memory_order_acquire);
    }

    // Atomically transition Scheduled -> Running, or Scheduled -> Skipped if a
    // foreground compile already initialized the compiler connection.
    bool try_begin(bool compiler_already_ready) {
        uint8_t expected = static_cast<uint8_t>(NmAirPrewarmPhase::Scheduled);
        const uint8_t target = static_cast<uint8_t>(
            compiler_already_ready ? NmAirPrewarmPhase::Skipped : NmAirPrewarmPhase::Running);
        if (!phase.compare_exchange_strong(
                expected, target, std::memory_order_acq_rel, std::memory_order_acquire)) {
            return false;
        }
        return !compiler_already_ready;
    }

    // Transition Scheduled -> Skipped (e.g., weak device expired before block ran).
    void mark_skipped() {
        uint8_t expected = static_cast<uint8_t>(NmAirPrewarmPhase::Scheduled);
        (void)phase.compare_exchange_strong(
            expected, static_cast<uint8_t>(NmAirPrewarmPhase::Skipped),
            std::memory_order_acq_rel, std::memory_order_acquire);
    }

    // Transition Running -> Done (on successful XPC plugin round-trip) or Skipped.
    void finish(bool warmed) {
        uint8_t expected = static_cast<uint8_t>(NmAirPrewarmPhase::Running);
        const uint8_t target = static_cast<uint8_t>(
            warmed ? NmAirPrewarmPhase::Done : NmAirPrewarmPhase::Skipped);
        (void)phase.compare_exchange_strong(
            expected, target, std::memory_order_acq_rel, std::memory_order_acquire);
    }
};
