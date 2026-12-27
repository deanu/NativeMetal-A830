// SPDX-License-Identifier: MIT
#include "../GpuTimes.h"
#include <cassert>
#include <cmath>
int main() {
    auto sample = [](uint64_t a, uint64_t b, uint64_t z = 24000000) {
        return nm_gpu_times(a, b, 24000000, z, 125, 3, 1.99, 2.01);
    };
    constexpr uint64_t t = 19200000;
    auto v = sample(t, t + 48);
    assert(std::abs(v.start - 2) < 1e-12 && std::abs(v.end - v.start - 2.5e-6) < 1e-12);
    assert(!sample(t, t+48, 24000001).end); // recalibration across sleep
    assert(!sample(t, 1).end && !sample(1, 2).end); // counter reset
    assert(!sample(t, t).end && !sample(0, t).end);
    assert(!sample(t, UINT64_MAX).end && !sample(t, UINT64_MAX-1).end);
    assert(!sample(t, 2*t).end);
    assert(!nm_gpu_times(t, t+48, 1, 1, 125, 0, 0.9, 1.1).end);
    const uint64_t negative = uint64_t(0) - 24000000;
    assert(nm_gpu_times(t*3, t*3+48, negative, negative, 125, 3, 1.99, 2.01).end > 2);
}
