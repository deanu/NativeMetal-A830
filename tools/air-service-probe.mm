// SPDX-License-Identifier: MIT
// Run only on an authorized test installation. No GPU submission. Use a fresh
// seed per cold process and repeat that seed to measure persistent cache hits.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <charconv>
#include <cstdio>
#include <cstring>
#include <time.h>

static double nowMs() {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6;
}

static int fail(const char *step, NSError *error) {
    std::fprintf(stderr, "%s failed: %s\n", step, error.localizedDescription.UTF8String ?: "no diagnostic");
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        std::fprintf(stderr, "usage: air-service-probe unsigned-seed\n");
        return 2;
    }
    unsigned seed = 0;
    const char *end = argv[1] + std::strlen(argv[1]);
    auto parsed = std::from_chars(argv[1], end, seed);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return 2;
    @autoreleasepool {
        const double begin = nowMs();
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const double ready = nowMs();
        if (!device) return fail("device", nil);
        NSString *name = NSStringFromClass(device.class);
        if (![name hasPrefix:@"NMV2MetalDevice"]) {
            std::fprintf(stderr, "Unexpected Metal device class %s\n", name.UTF8String);
            return 3;
        }
        Class service = NSClassFromString(@"NMAirService");
        NSString *path = service ? [NSBundle bundleForClass:service].bundlePath : nil;
        std::printf("class=%s bundle=%s seed=%u device_ms=%.3f\n", name.UTF8String,
                    path.fileSystemRepresentation ?: "(local)", seed, ready-begin);
        NSString *source = [NSString stringWithFormat:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "kernel void testCS(device uint *dst [[buffer(0)]]) { dst[0] = %uu; }\n"
             "vertex float4 testVS(uint i [[vertex_id]]) { return float4(float(i ^ %uu),0,0,1); }\n"
             "fragment float4 testFS(float4 p [[position]]) { return float4(float(uint(p.x) ^ %uu),0,0,1); }\n",
             seed, seed, seed];
        for (int i = 0; i < 2; ++i) {
            NSError *error = nil;
            double t0 = nowMs();
            id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
            double t1 = nowMs();
            if (!library) return fail("library", error);
            id<MTLFunction> kernel = [library newFunctionWithName:@"testCS"];
            double t2 = nowMs();
            if (!kernel) return fail("kernel", nil);
            id<MTLComputePipelineState> compute = [device newComputePipelineStateWithFunction:kernel error:&error];
            double t3 = nowMs();
            if (!compute) return fail("compute", error);
            MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
            desc.vertexFunction = [library newFunctionWithName:@"testVS"];
            desc.fragmentFunction = [library newFunctionWithName:@"testFS"];
            if (!desc.vertexFunction || !desc.fragmentFunction) return fail("graphics functions", nil);
            desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            double t4 = nowMs();
            id<MTLRenderPipelineState> render = [device newRenderPipelineStateWithDescriptor:desc error:&error];
            double t5 = nowMs();
            if (!render) return fail("render", error);
            std::printf("pass=%d library_ms=%.3f kernel_ms=%.3f compute_ms=%.3f first_pso_ms=%.3f "
                        "graphics_functions_ms=%.3f render_ms=%.3f total_ms=%.3f\n",
                        i, t1-t0, t2-t1, t3-t2, t3-(i ? t0 : begin), t4-t3, t5-t4, t5-t0);
        }
    }
    return 0;
}
