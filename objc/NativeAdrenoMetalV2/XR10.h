// SPDX-License-Identifier: MIT
#pragma once
#include <stdint.h>
#include <math.h>
#include <string.h>

struct NMV2XR10Planes {
    size_t width, format, rgbOffset, alphaOffset, rgbPitch, alphaPitch;
    bool fits(size_t size, size_t height) const {
        if (!width || !height || width > SIZE_MAX / 8) return false;
        if (format >= 552) {
            const size_t row = width * (format <= 553 ? 8 : 4);
            return rgbOffset <= size && rgbPitch >= row && row <= size - rgbOffset && height - 1 <= (size - rgbOffset - row) / rgbPitch;
        }
        if (rgbPitch < width * 4 || alphaPitch < width ||
            rgbOffset > size || alphaOffset > size ||
            width * 4 > size - rgbOffset || width > size - alphaOffset ||
            height - 1 > (size - rgbOffset - width * 4) / rgbPitch ||
            height - 1 > (size - alphaOffset - width) / alphaPitch) return false;
        return rgbOffset + (height - 1) * rgbPitch + width * 4 <= alphaOffset ||
               alphaOffset + (height - 1) * alphaPitch + width <= rgbOffset;
    }
    bool operator==(const NMV2XR10Planes &) const = default;
};

static uint32_t nm_xr_encode(float v, bool srgb) {
    if (srgb) {
        const float m = fabsf(v);
        v = copysignf(m <= 0.0031308f ? m * 12.92f : 1.055f * powf(m, 1.f / 2.4f) - 0.055f, v);
    }
    return (uint32_t)roundf(fminf(1023.f, fmaxf(0.f, v * 510.f + 384.f)));
}

static float nm_xr_decode(unsigned code, bool srgb) {
    const float v = ((float)code - 384.f) / 510.f;
    if (!srgb) return v;
    const float m = fabsf(v);
    return copysignf(m <= 0.04045f ? m / 12.92f : powf((m + 0.055f) / 1.055f, 2.4f), v);
}

static inline void nm_v2_transfer_xr10(const NMV2XR10Planes &p, uint8_t *surface, uint8_t *shadow,
                               size_t pitch, size_t height, bool write) {
    for (size_t y = 0; y < height; ++y) {
        uint8_t *rgb = surface + p.rgbOffset + y * p.rgbPitch;
        uint8_t *alpha = surface + p.alphaOffset + y * p.alphaPitch;
        _Float16 *rgba = (_Float16 *)(shadow + y * pitch);
        for (size_t x = 0; x < p.width; ++x) {
            const bool words = p.format == 552 || p.format == 553;
            uint32_t packed = 3u << 30;
            uint16_t lanes[4]{};
            if (!write) {
                if (words) memcpy(lanes, rgb + 8 * x, 8);
                else memcpy(&packed, rgb + 4 * x, 4);
            }
            for (unsigned c = 0; c < (words ? 4u : 3u); ++c) {
                const unsigned lane = c == 3 ? 3 : 2 - c;
                const bool srgb = (p.format & 1) && c != 3;
                if (write) {
                    const auto code = nm_xr_encode(rgba[4 * x + c], srgb);
                    if (words) lanes[lane] = code << 6;
                    else packed |= code << (10 * lane);
                } else {
                    const unsigned code = words ? lanes[lane] >> 6 : (packed >> (10 * lane)) & 1023u;
                    rgba[4 * x + c] = (_Float16)nm_xr_decode(code, srgb);
                }
            }
            if (write) {
                if (words) memcpy(rgb + 8 * x, lanes, 8);
                else memcpy(rgb + 4 * x, &packed, 4);
                if (p.format < 552)
                    alpha[x] = (uint8_t)roundf(fminf(1.f, fmaxf(0.f, (float)rgba[4 * x + 3])) * 255.f);
                else if (p.format >= 554)
                    rgba[4 * x + 3] = (_Float16)1;
            } else if (!words) {
                rgba[4 * x + 3] = p.format < 552 ? (_Float16)(alpha[x] / 255.f) : (_Float16)1;
            }
        }
    }
}
