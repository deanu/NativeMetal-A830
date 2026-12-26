// SPDX-License-Identifier: MIT
#include "../XR10.h"
#include <cassert>
#include <cstdio>

int main() {
    for (unsigned code = 0; code < 1024; ++code)
        for (int curve = 0; curve < 2; ++curve)
            assert(nm_xr_encode(nm_xr_decode(code, curve), curve) == code);
    for (unsigned fmt = 550; fmt <= 555; ++fmt) {
        NMV2XR10Planes p{37, fmt, 0, 320 * 5, 320, 64};
        if (fmt >= 552) p.alphaOffset = p.alphaPitch = 0;
        uint8_t surface[320 * 6];
        memset(surface, 0xa5, sizeof(surface));
        assert(p.fits(sizeof(surface), 5) && !p.fits(100, 5));
        _Float16 pixels[5][160]{};
        const float under[] = {1.1f, -.25f, .5f, .8f};
        const float over[] = {.3f, -.15f, .05f, .25f};
        for (int pass = 0; pass < 2; ++pass) {
            for (auto &row : pixels)
                for (int x = 0; x < 37; ++x)
                    for (int c = 0; c < 4; ++c) {
                        auto &v = row[4*x+c];
                        v = over[c] + (c == 2 ? .005f*x : 0) + .75f * (pass ? (float)v : under[c]);
                    }
            nm_v2_transfer_xr10(p, surface, (uint8_t *)pixels, 320, 5, true);
            memset(pixels, 0, sizeof(pixels));
            nm_v2_transfer_xr10(p, surface, (uint8_t *)pixels, 320, 5, false);
        }
        assert(surface[319] == 0xa5);
        if (fmt == 550) {
            uint32_t rgb;
            memcpy(&rgb, surface, 4);
            assert((rgb & 1023) < ((rgb >> 20) & 1023));
        }
        if (fmt == 552) {
            uint16_t bgra[4];
            memcpy(bgra, surface, 8);
            assert(bgra[0] < bgra[2] && !(bgra[3] & 63));
        }
        for (auto &row : pixels)
            for (int x = 0; x < 37; ++x)
                for (int c = 0; c < 4; ++c) {
                    float want = 1.75f * (over[c] + (c == 2 ? .005f*x : 0)) + .5625f * under[c];
                    if (fmt >= 554 && c == 3) want = 1;
                    assert(fabsf(row[4*x+c] - want) < .006f);
                }
    }
    puts("XR10 six formats, two passes OK");
}
