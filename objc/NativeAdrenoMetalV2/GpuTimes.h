// SPDX-License-Identifier: MIT
#pragma once
#include <stdint.h>

struct NmGpuTimes {
    double start = 0, end = 0;
};

// gpu_abi.h: 12 GPU ticks per 625 ns. clock_zero is an unsigned
// mach_absolute_time difference and may wrap if GPU uptime is longer.
inline NmGpuTimes nm_gpu_times(uint64_t first, uint64_t last, uint64_t zero,
                              uint64_t currentZero, uint32_t numer, uint32_t denom,
                              double submitted, double completed) {
    if (!first || last <= first || last == UINT64_MAX || !zero || zero != currentZero ||
        !numer || !denom || !(submitted > 0 && submitted <= completed)) return {};
    auto seconds = [&](uint64_t ticks) {
        const __uint128_t ns = (__uint128_t)ticks * 625 / 12;
        if (ns > UINT64_MAX || ns * denom / numer > UINT64_MAX) return 0.0;
        const uint64_t host = zero + (uint64_t)(ns * denom / numer);
        return (double)host * numer / denom * 1e-9;
    };
    const double start = seconds(first), end = seconds(last);
    if (!(submitted <= start && start < end && end <= completed)) return {};
    return {start, end};
}
