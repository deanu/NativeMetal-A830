// SPDX-License-Identifier: MIT
// NMV2PipelineCompiler.mm — AIR compilation, AirService.inc, Seed/Disk cache, Library, Function, ArgEnc & PSOs.

#import "NMV2HotInline.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

static inline BOOL nm_v2_validate_llvm_bitcode(const uint8_t *bytes, size_t len) {
    if (!bytes || len < 4u || len > kNMV2MaxAirBitcodeBytes) return NO;
    if (bytes[0] == 'B' && bytes[1] == 'C' && bytes[2] == 0xC0u && bytes[3] == 0xDEu) {
        return YES;
    }
    if (bytes[0] == 0xDEu && bytes[1] == 0xC0u && bytes[2] == 0x17u && bytes[3] == 0x0Bu) {
        if (len < 20u) return NO;
        uint32_t bcOff = 0u, bcLen = 0u;
        memcpy(&bcOff, bytes + 8u, 4u);
        memcpy(&bcLen, bytes + 12u, 4u);
        if (bcOff < 20u || bcLen < 4u || (size_t)bcOff > len || (size_t)bcLen > len - (size_t)bcOff) {
            return NO;
        }
        const uint8_t *inner = bytes + bcOff;
        return (inner[0] == 'B' && inner[1] == 'C' && inner[2] == 0xC0u && inner[3] == 0xDEu);
    }
    return NO;
}

NMV2_PRIVATE NSData *nm_v2_extract_contiguous_data(id obj) {
    if (!obj || ![obj isKindOfClass:[NSData class]]) return nil;
    NSData *d = (NSData *)obj;
    if (d.length == 0u) return [NSData data];
    NSMutableData *out = [NSMutableData dataWithCapacity:d.length];
    [d enumerateByteRangesUsingBlock:^(const void *bytes, NSRange byteRange, BOOL *stop) {
        (void)stop;
        if (bytes && byteRange.length > 0u) {
            [out appendBytes:bytes length:byteRange.length];
        }
    }];
    return out;
}

static BOOL nm_v2_mtlb_fn_type(MTLFunctionType fnType, uint8_t *outType) {
    if (!outType) return NO;
    switch (fnType) {
        case MTLFunctionTypeVertex: *outType = 0u; return YES;
        case MTLFunctionTypeFragment: *outType = 1u; return YES;
        case MTLFunctionTypeKernel: *outType = 2u; return YES;
        case MTLFunctionTypeVisible: *outType = 4u; return YES;
        case MTLFunctionTypeIntersection: *outType = 6u; return YES;
        case MTLFunctionTypeMesh: *outType = 7u; return YES;
        case MTLFunctionTypeObject: *outType = 8u; return YES;
        default: return NO;
    }
}

// Wrap raw LLVM/AIR bitcode (BC\xC0\xDE or validated 0x0B17C0DE wrapper) into a minimal valid
// single-function MTLB container matching cpp/air-to-nir/src/mtlb_parser.cpp (keeps air-to-nir v25 untouched).
NMV2_PRIVATE NSData *nm_v2_wrap_air_bitcode_as_mtlb(const uint8_t *bcBytes,
                                              size_t bcLen,
                                              NSString *fnName,
                                              MTLFunctionType fnType) {
    if (!nm_v2_validate_llvm_bitcode(bcBytes, bcLen)) return nil;
    uint8_t mtype = 0u;
    if (!nm_v2_mtlb_fn_type(fnType, &mtype)) return nil;
    const char *nameUtf8 = (fnName.length > 0u) ? fnName.UTF8String : "__main";
    const size_t nameLen = strnlen(nameUtf8, 4096u);
    if (nameLen == 0u || nameLen >= 4096u) return nil;

    auto pushLe16 = [](std::vector<uint8_t> &v, uint16_t x) {
        v.push_back((uint8_t)(x & 0xFFu));
        v.push_back((uint8_t)((x >> 8) & 0xFFu));
    };
    auto pushLe32 = [](std::vector<uint8_t> &v, uint32_t x) {
        for (int i = 0; i < 4; ++i) v.push_back((uint8_t)((x >> (i * 8)) & 0xFFu));
    };
    auto pushLe64 = [](std::vector<uint8_t> &v, uint64_t x) {
        for (int i = 0; i < 8; ++i) v.push_back((uint8_t)((x >> (i * 8)) & 0xFFu));
    };
    auto pushTag = [&](std::vector<uint8_t> &v, const char tag[4], const void *payload, uint16_t plen) {
        v.insert(v.end(), (const uint8_t *)tag, (const uint8_t *)tag + 4);
        pushLe16(v, plen);
        if (plen > 0u && payload) {
            const uint8_t *p = (const uint8_t *)payload;
            v.insert(v.end(), p, p + plen);
        }
    };

    uint8_t bcSha[32] = {};
    CC_SHA256(bcBytes, (CC_LONG)bcLen, bcSha);

    std::vector<uint8_t> rec;
    rec.reserve(128u + nameLen);
    pushLe32(rec, 0u); // placeholder for rec_size
    {
        std::vector<uint8_t> nameBuf(nameUtf8, nameUtf8 + nameLen);
        nameBuf.push_back(0u);
        pushTag(rec, "NAME", nameBuf.data(), (uint16_t)nameBuf.size());
    }
    pushTag(rec, "TYPE", &mtype, 1u);
    pushTag(rec, "HASH", bcSha, 32u);
    {
        uint8_t mdsz[8];
        const uint64_t sz64 = (uint64_t)bcLen;
        memcpy(mdsz, &sz64, 8u);
        pushTag(rec, "MDSZ", mdsz, 8u);
    }
    {
        uint8_t offt[24] = {};
        pushTag(rec, "OFFT", offt, 24u);
    }
    {
        const uint16_t vers[4] = { 2u, 6u, 3u, 1u };
        pushTag(rec, "VERS", vers, 8u);
    }
    rec.insert(rec.end(), (const uint8_t *)"ENDT", (const uint8_t *)"ENDT" + 4);
    const uint32_t recSize = (uint32_t)rec.size();
    memcpy(rec.data(), &recSize, 4u);

    const uint64_t fnSecOff = 88ULL;
    const uint64_t fnSecLen = (uint64_t)recSize;
    const uint64_t bcSecOff = fnSecOff + 4ULL + fnSecLen;
    const uint64_t bcSecLen = (uint64_t)bcLen;
    if (bcSecOff > UINT64_MAX - bcSecLen) return nil;
    const uint64_t totalSize = bcSecOff + bcSecLen;
    if (totalSize > kNMV2MaxAirBitcodeBytes) return nil;

    std::vector<uint8_t> mtlb;
    mtlb.reserve((size_t)totalSize);
    mtlb.insert(mtlb.end(), (const uint8_t *)"MTLB", (const uint8_t *)"MTLB" + 4);
    pushLe16(mtlb, 0x8001u); // macOS platform
    pushLe16(mtlb, 2u);      // version_major
    pushLe16(mtlb, 7u);      // version_minor
    mtlb.push_back(0u);      // file_type
    mtlb.push_back(0x81u);   // os_id
    pushLe16(mtlb, 15u);     // os_major
    pushLe16(mtlb, 0u);      // os_minor
    pushLe64(mtlb, totalSize);
    pushLe64(mtlb, fnSecOff);
    pushLe64(mtlb, fnSecLen);
    pushLe64(mtlb, 0ULL);
    pushLe64(mtlb, 0ULL);
    pushLe64(mtlb, 0ULL);
    pushLe64(mtlb, 0ULL);
    pushLe64(mtlb, bcSecOff);
    pushLe64(mtlb, bcSecLen);
    pushLe32(mtlb, 1u);
    mtlb.insert(mtlb.end(), rec.begin(), rec.end());
    mtlb.insert(mtlb.end(), bcBytes, bcBytes + bcLen);
    return [NSData dataWithBytes:mtlb.data() length:mtlb.size()];
}

static void *nm_v2_glir_stack_trampoline(void *arg) {
    @autoreleasepool {
        ((__bridge void (^)(void))arg)();
    }
    return nullptr;
}

static void nm_v2_glir_run_large_stack(void (^body)(void)) {
    pthread_attr_t attr;
    pthread_t th;
    if (pthread_attr_init(&attr) != 0) {
        body();
        return;
    }
    const bool made = (pthread_attr_setstacksize(&attr, 16u << 20) == 0) &&
                      (pthread_create(&th, &attr, nm_v2_glir_stack_trampoline, (__bridge void *)body) == 0);
    pthread_attr_destroy(&attr);
    if (made) {
        pthread_join(th, nullptr);
    } else {
        body();
    }
}

struct NMV2GlirCodegenAPI {
    void *(*llvmCtxCreate)(void);
    void *(*llvmWriteBC)(void *mod);
    const char *(*llvmBufStart)(void *mb);
    size_t (*llvmBufSize)(void *mb);
    void (*llvmDispMB)(void *mb);
    void (*llvmDispMod)(void *mod);
    void (*llvmDispCtx)(void *ctx);
    void *(*llvmGetFirstFn)(void *mod);
    void *(*llvmGetNextFn)(void *fn);
    int (*llvmIsDecl)(void *fn);
    const char *(*llvmGetName)(void *val);
    void *(*gldGenPR)(void *ctx, const void *glir, size_t glirLen,
                      const void *plugin, size_t pluginLen,
                      void **outRet, size_t *outRetLen);
    void *(*glesGen)(void *ctx, const void *glir, size_t glirLen);
    BOOL llvmReady;
};

static const NMV2GlirCodegenAPI &nm_v2_glir_codegen_api(void) {
    static NMV2GlirCodegenAPI sApi{};
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        std::vector<std::string> vers;
        char rp[PATH_MAX] = {};
        if (realpath("/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/Current", rp)) {
            const char *slash = strrchr(rp, '/');
            if (slash && slash[1] != '\0') vers.emplace_back(slash + 1);
        }
        for (const char *fb : {"32023", "32024", "32025"}) {
            if (std::find(vers.begin(), vers.end(), fb) == vers.end()) vers.emplace_back(fb);
        }
#if !TARGET_OS_OSX // iceland (macOS only): upstream #67's iPadOS OpenGL ES probe paths stay out of the macOS build
        vers.emplace_back(""); // Unversioned GPUCompiler / OpenGLES.framework fallback (iPadOS)
#endif

        // Pair libLLVM.dylib with libGLDPlugin<ver>.dylib and/or libGLVMPlugin<ver>.dylib using
        // RTLD_NOW | RTLD_LOCAL so Apple's LLVM never pollutes the process namespace.
        std::string matchedVer;
        void *hLlvm = nullptr;
        void *hGld = nullptr;
        void *hGles = nullptr;
        for (const auto &v : vers) {
            std::string llvmPath = v.empty()
                ? "/System/Library/PrivateFrameworks/GPUCompiler.framework/Libraries/libLLVM.dylib"
                : ("/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/" + v + "/Libraries/libLLVM.dylib");
            void *candLlvm = dlopen(llvmPath.c_str(), RTLD_NOW | RTLD_LOCAL);
            if (!candLlvm) continue;
            auto ctxC = (void *(*)(void))dlsym(candLlvm, "LLVMContextCreate");
            auto wBC = (void *(*)(void *))dlsym(candLlvm, "LLVMWriteBitcodeToMemoryBuffer");
            auto bStart = (const char *(*)(void *))dlsym(candLlvm, "LLVMGetBufferStart");
            auto bSize = (size_t (*)(void *))dlsym(candLlvm, "LLVMGetBufferSize");
            auto dMB = (void (*)(void *))dlsym(candLlvm, "LLVMDisposeMemoryBuffer");
            auto dMod = (void (*)(void *))dlsym(candLlvm, "LLVMDisposeModule");
            auto dCtx = (void (*)(void *))dlsym(candLlvm, "LLVMContextDispose");
            if (!ctxC || !wBC || !bStart || !bSize || !dMB || !dMod || !dCtx) continue;

            // Load libGLDPlugin<ver>.dylib directly via dlopen (dyld shared cache; do NOT call access()).
            void *candGld = nullptr;
            void *(*genPR)(void *, const void *, size_t, const void *, size_t, void **, size_t *) = nullptr;
            if (!v.empty()) {
                std::string gldPath = "/System/Library/Extensions/AppleMetalOpenGLRenderer.bundle/Contents/PlugIns/libGLDPlugin" + v + ".dylib";
                candGld = dlopen(gldPath.c_str(), RTLD_NOW | RTLD_LOCAL);
                if (candGld) {
                    auto initFn = (void (*)(void))dlsym(candGld, "oglCodeGenServiceInitialize");
                    genPR = (void *(*)(void *, const void *, size_t, const void *, size_t, void **, size_t *))
                        dlsym(candGld, "oglCodeGenServiceGenerateIRWithPluginDataAndPluginReturnData");
                    if (initFn && genPR) {
                        initFn();
                    } else {
                        candGld = nullptr;
                        genPR = nullptr;
                    }
                }
            }

            // Pair libGLVMPlugin for bitcodeType == 3 (GLESIR), checking both iPadOS OpenGLES.framework
            // and macOS OpenGL.framework paths.
            void *candGles = nullptr;
            void *(*genGles)(void *, const void *, size_t) = nullptr;
            std::vector<std::string> glesCandidates;
            if (!v.empty()) {
#if !TARGET_OS_OSX
                glesCandidates.push_back("/System/Library/Frameworks/OpenGLES.framework/libGLVMPlugin" + v + ".dylib");
#endif
                glesCandidates.push_back("/System/Library/Frameworks/OpenGL.framework/Libraries/libGLVMPlugin" + v + ".dylib");
            }
#if !TARGET_OS_OSX
            glesCandidates.push_back("/System/Library/Frameworks/OpenGLES.framework/libGLVMPlugin.dylib");
#endif
            for (const auto &glesPath : glesCandidates) {
                void *cand = dlopen(glesPath.c_str(), RTLD_NOW | RTLD_LOCAL);
                if (!cand) continue;
                auto initFn = (void (*)(void))dlsym(cand, "oglCodeGenServiceInitialize");
                auto gFn = (void *(*)(void *, const void *, size_t))dlsym(cand, "oglCodeGenServiceGenerateIR");
                if (initFn && gFn) {
                    initFn();
                    candGles = cand;
                    genGles = gFn;
                    break;
                }
            }

            if (genPR || genGles) {
                matchedVer = v;
                hLlvm = candLlvm;
                hGld = candGld;
                hGles = candGles;
                sApi.llvmCtxCreate = ctxC;
                sApi.llvmWriteBC = wBC;
                sApi.llvmBufStart = bStart;
                sApi.llvmBufSize = bSize;
                sApi.llvmDispMB = dMB;
                sApi.llvmDispMod = dMod;
                sApi.llvmDispCtx = dCtx;
                sApi.llvmGetFirstFn = (void *(*)(void *))dlsym(candLlvm, "LLVMGetFirstFunction");
                sApi.llvmGetNextFn = (void *(*)(void *))dlsym(candLlvm, "LLVMGetNextFunction");
                sApi.llvmIsDecl = (int (*)(void *))dlsym(candLlvm, "LLVMIsDeclaration");
                sApi.llvmGetName = (const char *(*)(void *))dlsym(candLlvm, "LLVMGetValueName");
                sApi.gldGenPR = genPR;
                sApi.glesGen = genGles;
                sApi.llvmReady = YES;
                break;
            }
        }

        nm_v2_diag_logf("GLIR codegen init ready=%d ver=%s llvm=%p gld=%p gldPR=%p glesLib=%p gles=%p",
                        (int)sApi.llvmReady, matchedVer.empty() ? "unversioned" : matchedVer.c_str(),
                        hLlvm, hGld, (void *)sApi.gldGenPR, hGles, (void *)sApi.glesGen);
    });
    return sApi;
}

NMV2_PRIVATE NSData *nm_v2_compile_glir_to_air_mtlb(NSData *glirData,
                                              NSData *pluginData,
                                              uint8_t bitcodeType,
                                              NSString *fnName,
                                              MTLFunctionType fnType,
                                              NSString *__autoreleasing *outResolvedName,
                                              NSData *__autoreleasing *outPluginReturnData,
                                              NSString *__autoreleasing *outError) {
    if (outResolvedName) *outResolvedName = nil;
    if (outPluginReturnData) *outPluginReturnData = nil;
    if (outError) *outError = nil;
    if (!glirData || glirData.length < 4u || glirData.length > kNMV2MaxAirBitcodeBytes) {
        if (outError) *outError = @"GLIR buffer empty or oversized";
        return nil;
    }
    // Route strictly by bitcodeType: macOS GL/GLCoreIR (1) pluginData lengths match libGLDPlugin32023's
    // GLD*Shader constructors: VS >= 0x80 (real 128B/132B), FS >= 0x70 (real 116B), Compute >= 0x1c (real 32B).
    if (bitcodeType != 1u && bitcodeType != 3u) {
        if (outError) *outError = [NSString stringWithFormat:@"unsupported GLIR bitcodeType=%u", (unsigned)bitcodeType];
        return nil;
    }
    if (bitcodeType == 1u) {
        size_t minPlug = 0u;
        switch (fnType) {
            case MTLFunctionTypeVertex:   minPlug = 0x80u; break;
            case MTLFunctionTypeFragment: minPlug = 0x70u; break;
            case MTLFunctionTypeKernel:   minPlug = 0x1cu; break;
            default:
                if (outError) {
                    *outError = [NSString stringWithFormat:@"GLIR bitcodeType=1 unsupported functionType=%lu",
                                 (unsigned long)fnType];
                }
                return nil;
        }
        if (!pluginData || pluginData.length < minPlug) {
            if (outError) {
                *outError = [NSString stringWithFormat:@"GLIR bitcodeType=1 requires pluginData >= 0x%zx bytes (got %zu)",
                             minPlug, (size_t)(pluginData ? pluginData.length : 0u)];
            }
            return nil;
        }
    }

    // Validate GLIR/GLCoreIR framing before invoking libGLDPlugin/libGLVMPlugin.
    {
        const uint8_t *gb = (const uint8_t *)glirData.bytes;
        const size_t glen = glirData.length;
        uint32_t kind = 0u;
        memcpy(&kind, gb, 4u);
        BOOL validHeader = NO;
        if (kind == 0u) {
            validHeader = (glen >= 8u && nm_v2_validate_llvm_bitcode(gb + 4u, glen - 4u));
        } else if (kind == 1u || kind == 2u || kind == 4u) {
            validHeader = (glen >= 16u);
        } else if (kind == 3u) {
            // _glpGenerateLLVMIRModule header at gb+4 (24B): { int32 num_ops, c1, c2, c3, uint32 flags, reserved }.
            if (glen >= 28u) {
                int32_t numOps = 0, c1 = 0, c2 = 0, c3 = 0;
                memcpy(&numOps, gb + 4u, 4u);
                memcpy(&c1, gb + 8u, 4u);
                memcpy(&c2, gb + 12u, 4u);
                memcpy(&c3, gb + 16u, 4u);
                static constexpr int32_t kMaxGlCoreCount = 1 << 20;
                validHeader = (numOps >= 0 && numOps <= kMaxGlCoreCount &&
                               c1 >= 1 && c1 <= kMaxGlCoreCount &&
                               c2 >= 1 && c2 <= kMaxGlCoreCount &&
                               c3 >= 1 && c3 <= kMaxGlCoreCount);
            }
        } else if (kind == 0x0b17c0deu) {
            validHeader = nm_v2_validate_llvm_bitcode(gb, glen);
        }
        if (!validHeader) {
            if (outError) {
                *outError = [NSString stringWithFormat:@"GLIR header invalid (kind=0x%x len=%zu)", kind, glen];
            }
            return nil;
        }
    }

    const NMV2GlirCodegenAPI &api = nm_v2_glir_codegen_api();
    if (!api.llvmReady) {
        if (outError) *outError = @"paired libLLVM/libGLDPlugin GLIR codegen unavailable";
        return nil;
    }
    if (bitcodeType == 1u && !api.gldGenPR) {
        if (outError) *outError = @"libGLDPlugin oglCodeGenServiceGenerateIRWithPluginDataAndPluginReturnData unavailable";
        return nil;
    }
    if (bitcodeType == 3u && !api.glesGen) {
        if (outError) *outError = @"libGLVMPlugin GLESIR codegen unavailable";
        return nil;
    }

    static std::mutex sGlirMutex;
    __block NSData *outMtlb = nil;
    __block NSString *resolvedName = (fnName.length > 0) ? fnName : ((bitcodeType == 3u) ? @"#main" : @"__main");
    __block NSData *outRet = nil;
    __block NSString *errMsg = nil;
    {
        std::lock_guard<std::mutex> guard(sGlirMutex);
        nm_v2_glir_run_large_stack(^{
            void *ctx = api.llvmCtxCreate();
            if (!ctx) {
                errMsg = @"LLVMContextCreate failed";
                return;
            }
            void *retPtr = nullptr;
            size_t retLen = 0u;
            void *mod = nullptr;
            const void *glirPtr = glirData.bytes;
            const size_t glirLen = glirData.length;
            const void *plugPtr = (pluginData && pluginData.length > 0u) ? pluginData.bytes : nullptr;
            const size_t plugLen = plugPtr ? pluginData.length : 0u;

            if (bitcodeType == 3u) {
                mod = api.glesGen(ctx, glirPtr, glirLen);
            } else {
                mod = api.gldGenPR(ctx, glirPtr, glirLen, plugPtr, plugLen, &retPtr, &retLen);
            }
            if (retPtr) {
                if (retLen > 0u) {
                    outRet = [NSData dataWithBytes:retPtr length:retLen];
                }
                free(retPtr);
            }
            if (!mod) {
                errMsg = [NSString stringWithFormat:@"GLIR->AIR codegen failed (type=%u len=%zu plug=%zu)",
                          (unsigned)bitcodeType, glirLen, plugLen];
                api.llvmDispCtx(ctx);
                return;
            }
            if (bitcodeType == 3u &&
                api.llvmGetFirstFn && api.llvmGetNextFn && api.llvmIsDecl && api.llvmGetName) {
                NSString *exactMatch = nil;
                NSString *preferred = nil;
                NSString *firstDefined = nil;
                for (void *fn = api.llvmGetFirstFn(mod); fn != nullptr; fn = api.llvmGetNextFn(fn)) {
                    if (api.llvmIsDecl(fn)) continue;
                    const char *raw = api.llvmGetName(fn);
                    if (!raw || raw[0] == '\0') continue;
                    NSString *ns = [NSString stringWithUTF8String:raw];
                    if (!ns) continue;
                    if (!firstDefined) firstDefined = ns;
                    if (fnName.length > 0 && [ns isEqualToString:fnName]) {
                        exactMatch = ns;
                        break;
                    }
                    if (!preferred &&
                        ([ns isEqualToString:@"#main"] || [ns isEqualToString:@"__main"] ||
                         [ns isEqualToString:@"main"])) {
                        preferred = ns;
                    }
                }
                if (exactMatch) resolvedName = exactMatch;
                else if (preferred) resolvedName = preferred;
                else if (firstDefined) resolvedName = firstDefined;
            }
            void *mb = api.llvmWriteBC(mod);
            if (!mb) {
                errMsg = @"LLVMWriteBitcodeToMemoryBuffer failed";
                api.llvmDispMod(mod);
                api.llvmDispCtx(ctx);
                return;
            }
            const uint8_t *bcPtr = (const uint8_t *)api.llvmBufStart(mb);
            const size_t bcLen = api.llvmBufSize(mb);
            outMtlb = nm_v2_wrap_air_bitcode_as_mtlb(bcPtr, bcLen, resolvedName, fnType);
            if (!outMtlb) {
                errMsg = [NSString stringWithFormat:@"MTLB wrap failed for GLIR AIR bitcode (len=%zu)", bcLen];
            }
            api.llvmDispMB(mb);
            api.llvmDispMod(mod);
            api.llvmDispCtx(ctx);
        });
    }
    if (outResolvedName) *outResolvedName = resolvedName;
    if (outPluginReturnData) *outPluginReturnData = outRet;
    if (outError) *outError = errMsg;
    return outMtlb;
}
NMV2_PRIVATE NSArray<NMV2Function *> *nm_v2_collect_linked_functions(
    MTLLinkedFunctions *lf,
    std::vector<uint8_t> *outHashes32,
    uint32_t *outMissingCount,
    NSArray *preloadedLibraries) {
    if (outMissingCount) *outMissingCount = 0u;
    if (!lf && preloadedLibraries.count == 0u) return @[];
    NSMutableArray<NMV2Function *> *resolved = [[NSMutableArray alloc] init];
    NSMutableArray<NSArray *> *lists = [[NSMutableArray alloc] initWithArray:@[
        lf.functions ?: @[],
        lf.binaryFunctions ?: @[],
        lf.privateFunctions ?: @[],
    ]];
    NSDictionary<NSString *, NSArray<id<MTLFunction>> *> *groups = lf.groups;
    for (NSString *key in [groups.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray *group = groups[key];
        if ([group isKindOfClass:[NSArray class]]) [lists addObject:group];
    }
    for (id entry in preloadedLibraries) {
        NMV2Library *lib = [entry isKindOfClass:[NMV2DynamicLibrary class]] ? ((NMV2DynamicLibrary *)entry)->_library
                         : [entry isKindOfClass:[NMV2Library class]]         ? (NMV2Library *)entry
                                                                             : nil;
        if (!lib) {
            // Not created by this device: nothing to link from it (as before preloaded libraries were read).
            NM_V2_NOTE_UNSUPPORTED("foreign preloaded library ignored");
            continue;
        }
        NSMutableArray *libFns = [[NSMutableArray alloc] initWithCapacity:lib->_functions.count];
        for (NSString *name in [lib->_functions.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if (NMV2Function *fn = lib->_functions[name]) [libFns addObject:fn];
        }
        [lists addObject:libFns];
    }
    std::unordered_set<const void *> seen;
    std::unordered_set<std::string> seenBitcode;
    for (NSArray *arr in lists) {
        for (id item in arr) {
            if (!seen.insert((__bridge const void *)item).second) continue;
            if ([item isKindOfClass:[NMV2Function class]]) {
                NMV2Function *fn = (NMV2Function *)item;
                const BOOL hasBitcode = (fn->_metallibData && fn->_metallibData.length > 0);
                const BOOL hasStitch = (fn->_isStitched && fn->_stitchData != nil &&
                                        !fn->_stitchData->_nodes.empty());
                if ((hasBitcode || hasStitch) && fn->_name && fn->_name.length > 0) {
                    uint8_t h[32]{};
                    CC_SHA256_CTX ctx;
                    CC_SHA256_Init(&ctx);
                    NSString *effSym =
                        (fn->_specializedName && fn->_specializedName.length > 0)
                            ? fn->_specializedName
                            : fn->_name;
                    const char *sym = effSym.UTF8String ?: "";
                    const char *nm = fn->_name.UTF8String ?: "";
                    CC_SHA256_Update(&ctx, sym, (CC_LONG)strlen(sym) + 1u);
                    CC_SHA256_Update(&ctx, nm, (CC_LONG)strlen(nm) + 1u);
                    CC_SHA256_Update(&ctx, fn->_bitCodeHash, 32);
                    CC_SHA256_Update(&ctx, fn->_fcHash, 32);
                    CC_SHA256_Final(h, &ctx);
                    // Stitched functions are told apart by object only: their graphs are not hashed here.
                    if (!hasStitch && !seenBitcode.insert(std::string((const char *)h, sizeof(h))).second) {
                        continue;
                    }
                    [resolved addObject:fn];
                    if (outHashes32) outHashes32->insert(outHashes32->end(), h, h + 32);
                    continue;
                }
            }
            if (outMissingCount) *outMissingCount += 1u;
        }
    }
    return resolved;
}

// Libraries whose functions are linked into `fn`: the pipeline descriptor's preloaded libraries
// (compute preloadedLibraries -- insertLibraries is the same property -- or render
// vertex/fragmentPreloadedLibraries) plus the MTLCompileOptions.libraries `fn`'s library was compiled
// against.
NMV2_PRIVATE NSArray *nm_v2_effective_preloaded_libraries(NSArray *descriptorLibraries, NMV2Function *fn) {
    NSArray *deps = fn ? fn->_dependentLibraries : nil;
    if (deps.count == 0u) return descriptorLibraries;
    if (descriptorLibraries.count == 0u) return deps;
    return [descriptorLibraries arrayByAddingObjectsFromArray:deps];
}

#if NM_V2_HAS_AIR_COMPILER
static uint32_t nm_v2_map_air_inline_addr(uint32_t a) {
    switch (a) {
        case 0:  return NM_A740_ADDR_CLAMP_TO_BORDER;
        case 2:  return NM_A740_ADDR_REPEAT;
        case 3:  return NM_A740_ADDR_MIRROR_REPEAT;
        default: return NM_A740_ADDR_CLAMP_TO_EDGE;
    }
}

static uint32_t nm_v2_map_air_inline_cmp(uint32_t c, uint32_t *enableOut) {
    *enableOut = 1u;
    switch (c) {
        case 0: return NM_COMPARE_NEVER;
        case 1: return NM_COMPARE_LESS;
        case 2: return NM_COMPARE_LESS_EQUAL;
        case 3: return NM_COMPARE_GREATER;
        case 4: return NM_COMPARE_GREATER_EQUAL;
        case 5: return NM_COMPARE_EQUAL;
        case 6: return NM_COMPARE_NOT_EQUAL;
        case 7: return NM_COMPARE_ALWAYS;
        default:
            *enableOut = 0u;
            return NM_COMPARE_ALWAYS;
    }
}

static BOOL nm_v2_map_mtl_fc_type(MTLDataType dt, uint32_t *outType, uint32_t *outSize) {
    switch (dt) {
        case MTLDataTypeBool:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BOOL, 1);   *outSize = 1;  return YES;
        case MTLDataTypeBool2:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BOOL, 2);   *outSize = 2;  return YES;
        case MTLDataTypeBool3:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BOOL, 3);   *outSize = 3;  return YES;
        case MTLDataTypeBool4:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BOOL, 4);   *outSize = 4;  return YES;
        case MTLDataTypeChar:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT8, 1);   *outSize = 1;  return YES;
        case MTLDataTypeChar2:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT8, 2);   *outSize = 2;  return YES;
        case MTLDataTypeChar3:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT8, 3);   *outSize = 3;  return YES;
        case MTLDataTypeChar4:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT8, 4);   *outSize = 4;  return YES;
        case MTLDataTypeUChar:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT8, 1);  *outSize = 1;  return YES;
        case MTLDataTypeUChar2:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT8, 2);  *outSize = 2;  return YES;
        case MTLDataTypeUChar3:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT8, 3);  *outSize = 3;  return YES;
        case MTLDataTypeUChar4:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT8, 4);  *outSize = 4;  return YES;
        case MTLDataTypeShort:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT16, 1);  *outSize = 2;  return YES;
        case MTLDataTypeShort2:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT16, 2);  *outSize = 4;  return YES;
        case MTLDataTypeShort3:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT16, 3);  *outSize = 6;  return YES;
        case MTLDataTypeShort4:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT16, 4);  *outSize = 8;  return YES;
        case MTLDataTypeUShort:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT16, 1); *outSize = 2;  return YES;
        case MTLDataTypeUShort2: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT16, 2); *outSize = 4;  return YES;
        case MTLDataTypeUShort3: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT16, 3); *outSize = 6;  return YES;
        case MTLDataTypeUShort4: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT16, 4); *outSize = 8;  return YES;
        case MTLDataTypeInt:     *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT32, 1);  *outSize = 4;  return YES;
        case MTLDataTypeInt2:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT32, 2);  *outSize = 8;  return YES;
        case MTLDataTypeInt3:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT32, 3);  *outSize = 12; return YES;
        case MTLDataTypeInt4:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT32, 4);  *outSize = 16; return YES;
        case MTLDataTypeUInt:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT32, 1); *outSize = 4;  return YES;
        case MTLDataTypeUInt2:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT32, 2); *outSize = 8;  return YES;
        case MTLDataTypeUInt3:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT32, 3); *outSize = 12; return YES;
        case MTLDataTypeUInt4:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT32, 4); *outSize = 16; return YES;
        case MTLDataTypeHalf:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_HALF, 1);   *outSize = 2;  return YES;
        case MTLDataTypeHalf2:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_HALF, 2);   *outSize = 4;  return YES;
        case MTLDataTypeHalf3:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_HALF, 3);   *outSize = 6;  return YES;
        case MTLDataTypeHalf4:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_HALF, 4);   *outSize = 8;  return YES;
        case MTLDataTypeFloat:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_FLOAT, 1);  *outSize = 4;  return YES;
        case MTLDataTypeFloat2:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_FLOAT, 2);  *outSize = 8;  return YES;
        case MTLDataTypeFloat3:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_FLOAT, 3);  *outSize = 12; return YES;
        case MTLDataTypeFloat4:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_FLOAT, 4);  *outSize = 16; return YES;
        case MTLDataTypeLong:    *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT64, 1);  *outSize = 8;  return YES;
        case MTLDataTypeLong2:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT64, 2);  *outSize = 16; return YES;
        case MTLDataTypeLong3:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT64, 3);  *outSize = 24; return YES;
        case MTLDataTypeLong4:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_INT64, 4);  *outSize = 32; return YES;
        case MTLDataTypeULong:   *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT64, 1); *outSize = 8;  return YES;
        case MTLDataTypeULong2:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT64, 2); *outSize = 16; return YES;
        case MTLDataTypeULong3:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT64, 3); *outSize = 24; return YES;
        case MTLDataTypeULong4:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_UINT64, 4); *outSize = 32; return YES;
        case MTLDataTypeBFloat:  *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BFLOAT, 1); *outSize = 2;  return YES;
        case MTLDataTypeBFloat2: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BFLOAT, 2); *outSize = 4;  return YES;
        case MTLDataTypeBFloat3: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BFLOAT, 3); *outSize = 6;  return YES;
        case MTLDataTypeBFloat4: *outType = NM_AIR_FC_MAKE_TYPE(NM_AIR_FC_BFLOAT, 4); *outSize = 8;  return YES;
        default:                 return NO;
    }
}

static MTLDataType nm_v2_unmap_air_fc_type(uint32_t airType) {
    const uint32_t base = NM_AIR_FC_TYPE_BASE(airType);
    const uint32_t comps = NM_AIR_FC_TYPE_COMPONENTS(airType);
    switch (base) {
        case NM_AIR_FC_BOOL:
            switch (comps) {
                case 1: return MTLDataTypeBool;
                case 2: return MTLDataTypeBool2;
                case 3: return MTLDataTypeBool3;
                case 4: return MTLDataTypeBool4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_INT8:
            switch (comps) {
                case 1: return MTLDataTypeChar;
                case 2: return MTLDataTypeChar2;
                case 3: return MTLDataTypeChar3;
                case 4: return MTLDataTypeChar4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_UINT8:
            switch (comps) {
                case 1: return MTLDataTypeUChar;
                case 2: return MTLDataTypeUChar2;
                case 3: return MTLDataTypeUChar3;
                case 4: return MTLDataTypeUChar4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_INT16:
            switch (comps) {
                case 1: return MTLDataTypeShort;
                case 2: return MTLDataTypeShort2;
                case 3: return MTLDataTypeShort3;
                case 4: return MTLDataTypeShort4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_UINT16:
            switch (comps) {
                case 1: return MTLDataTypeUShort;
                case 2: return MTLDataTypeUShort2;
                case 3: return MTLDataTypeUShort3;
                case 4: return MTLDataTypeUShort4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_INT32:
            switch (comps) {
                case 1: return MTLDataTypeInt;
                case 2: return MTLDataTypeInt2;
                case 3: return MTLDataTypeInt3;
                case 4: return MTLDataTypeInt4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_UINT32:
            switch (comps) {
                case 1: return MTLDataTypeUInt;
                case 2: return MTLDataTypeUInt2;
                case 3: return MTLDataTypeUInt3;
                case 4: return MTLDataTypeUInt4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_HALF:
            switch (comps) {
                case 1: return MTLDataTypeHalf;
                case 2: return MTLDataTypeHalf2;
                case 3: return MTLDataTypeHalf3;
                case 4: return MTLDataTypeHalf4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_FLOAT:
            switch (comps) {
                case 1: return MTLDataTypeFloat;
                case 2: return MTLDataTypeFloat2;
                case 3: return MTLDataTypeFloat3;
                case 4: return MTLDataTypeFloat4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_INT64:
            switch (comps) {
                case 1: return MTLDataTypeLong;
                case 2: return MTLDataTypeLong2;
                case 3: return MTLDataTypeLong3;
                case 4: return MTLDataTypeLong4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_UINT64:
            switch (comps) {
                case 1: return MTLDataTypeULong;
                case 2: return MTLDataTypeULong2;
                case 3: return MTLDataTypeULong3;
                case 4: return MTLDataTypeULong4;
                default: return MTLDataTypeNone;
            }
        case NM_AIR_FC_BFLOAT:
            switch (comps) {
                case 1: return MTLDataTypeBFloat;
                case 2: return MTLDataTypeBFloat2;
                case 3: return MTLDataTypeBFloat3;
                case 4: return MTLDataTypeBFloat4;
                default: return MTLDataTypeNone;
            }
        default:
            return MTLDataTypeNone;
    }
}

#if NM_V2_HAS_AIR_CACHE
// Read-only pre-warmed seed cache shipped inside NMAdrenoMetal.bundle/Contents/Resources/air-cache
// (or optional NATIVE_METAL_SEED_CACHE_DIR override). Never written to; serves cold-boot hits cleanly.
static const char *nm_v2_bundle_air_seed_cache_dir(void) {
    static char sSeedDir[1024] = {0};
    static BOOL sSeedEnabled = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *disableSeedEnv = getenv("NATIVE_METAL_DISABLE_SEED_CACHE");
        if (nm_v2_disk_cache_disabled() || (disableSeedEnv && disableSeedEnv[0] == '1')) {
            return;
        }
        NSString *dir = nil;
        const char *seedEnv = getenv("NATIVE_METAL_SEED_CACHE_DIR");
        if (seedEnv && seedEnv[0] != '\0') {
            dir = [NSString stringWithUTF8String:seedEnv];
        } else {
            NSBundle *bundle = [NSBundle bundleForClass:[NMV2Function class]];
            NSString *resPath = bundle ? bundle.resourcePath : nil;
            if (resPath && resPath.length > 0) {
                dir = [resPath stringByAppendingPathComponent:@"air-cache"];
            }
        }
        if (!dir || dir.length == 0) return;
        const char *utf8 = dir.fileSystemRepresentation;
        if (!utf8 || utf8[0] == '\0') return;
        const size_t len = strlen(utf8);
        if (len >= sizeof(sSeedDir)) return;
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
            return;
        }
        if (access(utf8, R_OK | X_OK) != 0) return;
        memcpy(sSeedDir, utf8, len + 1u);
        sSeedEnabled = YES;
    });
    return sSeedEnabled ? sSeedDir : nullptr;
}

// Single-file read-only NMAIRPK1 seed pack shipped in NMAdrenoMetal.bundle/Contents/Resources/air-cache.nmpack
// (or optional NATIVE_METAL_SEED_CACHE_PACK override). Shared read-only mmap across all sandboxed processes.
static const char *nm_v2_bundle_air_seed_pack_path(BOOL *outAllowMmap) {
    static char sPackPath[1024] = {0};
    static BOOL sPackEnabled = NO;
    static BOOL sPackAllowMmap = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (nm_v2_disk_cache_disabled()) {
            return;
        }
        NSString *path = nil;
        BOOL isBundlePack = NO;
        const char *packEnv = getenv("NATIVE_METAL_SEED_CACHE_PACK");
        if (packEnv && packEnv[0] != '\0') {
            path = [NSString stringWithUTF8String:packEnv];
        } else {
            NSBundle *bundle = [NSBundle bundleForClass:[NMV2Function class]];
            NSString *resPath = bundle ? bundle.resourcePath : nil;
            if (resPath && resPath.length > 0) {
                path = [resPath stringByAppendingPathComponent:@"air-cache.nmpack"];
                isBundlePack = YES;
            }
        }
        if (!path || path.length == 0) return;
        const char *utf8 = path.fileSystemRepresentation;
        if (!utf8 || utf8[0] == '\0') return;
        const size_t len = strlen(utf8);
        if (len >= sizeof(sPackPath)) return;
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] || isDir) {
            return;
        }
        if (access(utf8, R_OK) != 0) return;
        memcpy(sPackPath, utf8, len + 1u);
        sPackAllowMmap = isBundlePack;
        sPackEnabled = YES;
    });
    if (outAllowMmap) *outAllowMmap = sPackAllowMmap;
    return sPackEnabled ? sPackPath : nullptr;
}
#endif

// Extract declared Metal function constant values (named first, indexed overrides) + SHA-256 hash.
static BOOL nm_v2_extract_fc_values(NMV2Function *fn,
                                    MTLFunctionConstantValues *effectiveCV,
                                    std::vector<NmAirFuncConstValue> &outFcBuf,
                                    uint8_t outFcHash[32],
                                    NSError **error) {
    outFcBuf.clear();
    CC_SHA256_CTX fcSha;
    CC_SHA256_Init(&fcSha);

    if (effectiveCV && fn) {
        [fn _ensureFunctionConstantMetadata];
        NSDictionary<NSString *, MTLFunctionConstant *> *fcDict = fn->_functionConstantsDictionary;
        NSSet<NSNumber *> *declIndices = fn->_declaredFunctionConstantIndices;
        std::map<uint32_t, NmAirFuncConstValue> fcByIndex;

        SEL sIdx = NSSelectorFromString(@"index");
        SEL sName = NSSelectorFromString(@"name");
        SEL sType = NSSelectorFromString(@"dataType");
        SEL sData = NSSelectorFromString(@"data");

        auto recordFcEntry = [&](uint32_t idx, MTLDataType dt, const void *ptr) -> BOOL {
            uint32_t airType = 0, airSize = 0;
            if (!ptr || !nm_v2_map_mtl_fc_type(dt, &airType, &airSize) || airSize == 0 ||
                airSize > sizeof(((NmAirFuncConstValue *)nullptr)->data)) {
                if (error) {
                    *error = nm_make_error(
                        NM_V2_ERR_UNSUPPORTED,
                        [NSString stringWithFormat:@"unsupported MTLFunctionConstantValues dataType (%lu) at index %u",
                                                   (unsigned long)dt, idx]);
                }
                return NO;
            }
            NmAirFuncConstValue entry{};
            entry.index = idx;
            entry.type = airType;
            entry.size = airSize;
            memcpy(entry.data, ptr, airSize);
            fcByIndex[idx] = entry;
            return YES;
        };

        // Metal spec (Pass D1/D2 P1): named constants are applied FIRST, then indexed constants
        // override named constants at the same index (index wins).
        SEL namSel = NSSelectorFromString(@"newNamedConstantArray");
        if ([effectiveCV respondsToSelector:namSel]) {
            NSArray *arr = CFBridgingRelease(((void *(*)(id, SEL))objc_msgSend)(effectiveCV, namSel));
            for (id item in arr) {
                if (![item respondsToSelector:sName] || ![item respondsToSelector:sType] ||
                    ![item respondsToSelector:sData]) {
                    continue;
                }
                NSString *nm = ((NSString *(*)(id, SEL))objc_msgSend)(item, sName);
                MTLFunctionConstant *decl = (nm && fcDict) ? fcDict[nm] : nil;
                if (!decl) {
                    continue;
                }
                const MTLDataType dt = ((MTLDataType (*)(id, SEL))objc_msgSend)(item, sType);
                const void *ptr = ((const void *(*)(id, SEL))objc_msgSend)(item, sData);
                if (!recordFcEntry((uint32_t)decl.index, dt, ptr)) {
                    return NO;
                }
            }
        }

        SEL idxSel = NSSelectorFromString(@"newIndexedConstantArray");
        if ([effectiveCV respondsToSelector:idxSel]) {
            NSArray *arr = CFBridgingRelease(((void *(*)(id, SEL))objc_msgSend)(effectiveCV, idxSel));
            for (id item in arr) {
                if (![item respondsToSelector:sIdx] || ![item respondsToSelector:sType] ||
                    ![item respondsToSelector:sData]) {
                    continue;
                }
                const NSUInteger idx = ((NSUInteger (*)(id, SEL))objc_msgSend)(item, sIdx);
                // Ignore indexed constants not declared by this function (matches Apple Metal spec
                // and avoids cache-key misses when one MTLFunctionConstantValues is shared across shaders).
                if (declIndices && ![declIndices containsObject:@(idx)]) {
                    continue;
                }
                const MTLDataType dt = ((MTLDataType (*)(id, SEL))objc_msgSend)(item, sType);
                const void *ptr = ((const void *(*)(id, SEL))objc_msgSend)(item, sData);
                if (!recordFcEntry((uint32_t)idx, dt, ptr)) {
                    return NO;
                }
            }
        }

        outFcBuf.reserve(fcByIndex.size());
        for (const auto &kv : fcByIndex) {
            CC_SHA256_Update(&fcSha, &kv.second, sizeof(NmAirFuncConstValue));
            outFcBuf.push_back(kv.second);
        }
    }
    CC_SHA256_Final(outFcHash, &fcSha);
    return YES;
}

// Pointer-stable backing storage for C ABI v3 NmAirLinkedFunction / NmAirStitchGraph arrays.
struct AirLinkedCompileBundle {
    std::deque<std::string> strings;
    std::deque<std::vector<NmAirFuncConstValue>> fcArrays;
    std::deque<std::vector<NmAirStitchArg>> argArrays;
    std::deque<std::vector<NmAirStitchNode>> nodeArrays;
    std::deque<std::vector<NmAirLinkedFunction>> graphFuncArrays;
    std::vector<NmAirLinkedFunction> linkedFuncs;
    std::vector<NmAirStitchGraph> stitchedGraphs;
    std::unordered_set<std::string> visitingStitched;
    std::unordered_set<std::string> emittedStitched;

    const char *intern(const char *s) {
        strings.emplace_back(s ? s : "");
        return strings.back().c_str();
    }

    const char *internNS(NSString *s) {
        return intern((s && s.UTF8String) ? s.UTF8String : "");
    }

    BOOL appendLinkedFunction(NMV2Function *lf,
                              std::vector<NmAirLinkedFunction> &outVec,
                              BOOL allowStitchedRef,
                              NSError **error) {
        if (!lf || !lf->_name || lf->_name.length == 0) {
            if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid linked function");
            return NO;
        }
        NSString *effSym =
            (lf->_specializedName && lf->_specializedName.length > 0) ? lf->_specializedName : lf->_name;
        if (lf->_isStitched && lf->_stitchData != nil && !lf->_stitchData->_nodes.empty()) {
            if (!appendStitchedGraph(lf, effSym, error)) return NO;
            if (allowStitchedRef) {
                NmAirLinkedFunction ref{};
                const char *symPtr = internNS(effSym);
                ref.symbol_name = symPtr;
                ref.entry_name = symPtr;
                outVec.push_back(ref);
            }
            return YES;
        }
        if (!lf->_metallibData || lf->_metallibData.length == 0) {
            if (error) {
                *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                       @"linked function lacks AIR metallib bitcode");
            }
            return NO;
        }
        NmAirLinkedFunction al{};
        al.symbol_name = internNS(effSym);
        const uint8_t *lfBytes = (const uint8_t *)lf->_metallibData.bytes;
        const size_t lfLen = lf->_metallibData.length;
        if (nm_v2_is_raw_llvm_bitcode(lfBytes, lfLen)) {
            al.bitcode_bytes = lfBytes;
            al.bitcode_size = lfLen;
        } else {
            al.metallib_bytes = lfBytes;
            al.metallib_size = lfLen;
        }
        al.entry_name = internNS(lf->_name);
        if (lf->_constantValuesSnapshot) {
            fcArrays.emplace_back();
            uint8_t lfFcHash[32]{};
            if (!nm_v2_extract_fc_values(lf, lf->_constantValuesSnapshot, fcArrays.back(), lfFcHash, error)) {
                return NO;
            }
            if (!fcArrays.back().empty()) {
                al.func_constants = fcArrays.back().data();
                al.func_constant_count = (uint32_t)fcArrays.back().size();
            }
        }
        outVec.push_back(al);
        return YES;
    }

    BOOL appendStitchedGraph(NMV2Function *fn, NSString *overrideSymbol, NSError **error) {
        NMV2StitchGraphData *gd = fn ? fn->_stitchData : nil;
        if (!gd || gd->_nodes.empty() || gd->_outputNodeIndex >= gd->_nodes.size()) {
            if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"invalid stitched function graph");
            return NO;
        }
        NSString *sym = (overrideSymbol && overrideSymbol.length > 0)
            ? overrideSymbol
            : ((gd->_symbolName && gd->_symbolName.length > 0) ? gd->_symbolName : fn->_name);
        const std::string symKey = (sym && sym.UTF8String) ? sym.UTF8String : "";
        if (emittedStitched.count(symKey)) {
            return YES;
        }
        if (visitingStitched.count(symKey)) {
            if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"cyclic nested MTLFunctionStitchingGraph");
            return NO;
        }
        visitingStitched.insert(symKey);

        nodeArrays.emplace_back();
        auto &nodes = nodeArrays.back();
        nodes.reserve(gd->_nodes.size());
        for (const auto &sn : gd->_nodes) {
            NmAirStitchNode cn{};
            cn.callee_name = intern(sn.calleeName.c_str());
            if (!sn.args.empty()) {
                argArrays.emplace_back();
                auto &args = argArrays.back();
                args.reserve(sn.args.size());
                for (const auto &sa : sn.args) {
                    args.push_back(NmAirStitchArg{sa.isInput ? 1u : 0u, sa.index});
                }
                cn.args = args.data();
                cn.arg_count = (uint32_t)args.size();
            }
            nodes.push_back(cn);
        }

        graphFuncArrays.emplace_back();
        auto &gfuncs = graphFuncArrays.back();
        gfuncs.reserve(gd->_functions.count);
        for (NMV2Function *cf in gd->_functions) {
            // Nested stitched graphs emit into stitchedGraphs without adding a bitcode-less entry to gfuncs.
            if (!appendLinkedFunction(cf, gfuncs, NO, error)) {
                visitingStitched.erase(symKey);
                return NO;
            }
        }

        NmAirStitchGraph sg{};
        sg.symbol_name = internNS(sym);
        sg.nodes = nodes.data();
        sg.node_count = (uint32_t)nodes.size();
        sg.output_node_index = gd->_outputNodeIndex;
        sg.functions = gfuncs.empty() ? nullptr : gfuncs.data();
        sg.function_count = (uint32_t)gfuncs.size();
        stitchedGraphs.push_back(sg);
        visitingStitched.erase(symKey);
        emittedStitched.insert(symKey);
        return YES;
    }
};

#if defined(NM_AIR_SERVICE_ONLY) && !(NM_V2_HAS_AIR_CACHE && defined(NM_ENABLE_AIR_SERVICE))
#error "Service-only builds need AIR cache and Metal service support"
#endif
#if NM_V2_HAS_AIR_CACHE && defined(NM_ENABLE_AIR_SERVICE)
#include "AirService.inc"
NMV2_PRIVATE bool nm_v2_air_service_is_enabled(void) { return nm_air_service_enabled(); }
NMV2_PRIVATE Class nm_v2_air_device_callbacks_class(void) { return NMAirDeviceCallbacks.class; }
#endif

// Compile an NMV2Function from its raw AIR metallib bytes (or standalone stitched graph) + optional
// MTLFunctionConstantValues + optional MTLLinkedFunctions into real Adreno 740 IR3 + C ABI v3 reflection.
// P0-2: Synchronized on `fn` (lock order: always `fn` -> `st` / `st->_airCompilerLock`, never back to `fn`)
// with fast-path reuse so concurrent pipeline creations sharing one MTLFunction never race or double-free.
NMV2_PRIVATE BOOL nm_v2_compile_air_function_ex(NMV2DeviceState *st, NMV2Function *fn,
                                          MTLFunctionConstantValues *constantValues,
                                          MTLLinkedFunctions *linkedFunctions,
                                          BOOL allowDeferOnMissingLinked,
                                          BOOL forceFsDescSet1,
                                          BOOL *outDeferred,
                                          NSError **error,
                                          uint32_t rasterSampleCount,
                                          const uint32_t *localSizeOverride,
                                          NSArray *preloadedLibraries,
                                          uint32_t extraAirFlags,
                                          const NmV2AirSpecOpts *specOpts) {
    if (outDeferred) *outDeferred = NO;
    if (fn && ![fn _ensureGlirCompiled:error]) {
        return NO;
    }
    const BOOL hasLocalOverride =
        (localSizeOverride != nullptr) &&
        (localSizeOverride[0] != 0u || localSizeOverride[1] != 0u || localSizeOverride[2] != 0u);
    const BOOL hasBitcode = (fn && fn->_metallibData && fn->_metallibData.length > 0);
    const BOOL hasStitch = (fn && fn->_isStitched && fn->_stitchData != nil &&
                            !fn->_stitchData->_nodes.empty());
    if (!st || !fn || (!hasBitcode && !hasStitch) ||
        !fn->_name || fn->_name.length == 0) {
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"air-to-nir compiler or metallib bitcode unavailable");
        }
        return NO;
    }

    uint32_t missingLinked = 0;
    NSArray<NMV2Function *> *resolvedLinked = nm_v2_collect_linked_functions(
        linkedFunctions, nullptr, &missingLinked, nm_v2_effective_preloaded_libraries(preloadedLibraries, fn));
    if (missingLinked > 0) {
        if (error) {
            *error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                   @"MTLLinkedFunctions contains function without AIR metallib bitcode");
        }
        return NO;
    }

    NMV2_LOCK(fn) {
        // P0-2 fast-path: if another thread already compiled this unspecialized/unlinked MTLFunction,
        // reuse its immutable IR3 + reflection immediately without freeing or rewriting ivars.
        if (!constantValues && resolvedLinked.count == 0 && rasterSampleCount <= 1u && !hasLocalOverride &&
            extraAirFlags == 0u && !specOpts &&
            fn->_hasAirCompiled && fn->_ir3Bytecode && fn->_ir3Bytecode.length > 0) {
            return YES;
        }

        MTLFunctionConstantValues *effectiveCV =
            constantValues ? [constantValues copy] : fn->_constantValuesSnapshot;
        std::vector<NmAirFuncConstValue> fcBuf;
        uint8_t localFcHash[32]{};
        if (hasBitcode) {
            if (!nm_v2_extract_fc_values(fn, effectiveCV, fcBuf, localFcHash, error)) {
                return NO;
            }
        } else {
            CC_SHA256("", 0, localFcHash);
        }

        AirLinkedCompileBundle bundle;
        if (hasStitch) {
            NSString *entrySym =
                (fn->_specializedName && fn->_specializedName.length > 0) ? fn->_specializedName : fn->_name;
            if (!bundle.appendStitchedGraph(fn, entrySym, error)) {
                return NO;
            }
        }
        bundle.linkedFuncs.reserve(resolvedLinked.count);
        for (NMV2Function *lf in resolvedLinked) {
            if (!bundle.appendLinkedFunction(lf, bundle.linkedFuncs, YES, error)) {
                return NO;
            }
        }

        NmAirCompileRequest req{};
        if (hasBitcode) {
            const uint8_t *fnBytes = (const uint8_t *)fn->_metallibData.bytes;
            const size_t fnLen = fn->_metallibData.length;
            if (nm_v2_is_raw_llvm_bitcode(fnBytes, fnLen)) {
                req.bitcode_bytes = fnBytes;
                req.bitcode_size = fnLen;
            } else {
                req.metallib_bytes = fnBytes;
                req.metallib_size = fnLen;
            }
            req.function_name = fn->_name.UTF8String;
        } else {
            NSString *entrySym =
                (fn->_specializedName && fn->_specializedName.length > 0) ? fn->_specializedName : fn->_name;
            req.function_name = bundle.internNS(entrySym);
        }
        req.flags = NM_AIR_FLAG_ALLOW_FP16 | NM_AIR_FLAG_BINDLESS | (extraAirFlags & NM_AIR_FLAG_SAFE_CONSTLEN);
        if (fn->_functionType == MTLFunctionTypeKernel) {
            req.flags |= NM_AIR_FLAG_CS_MIP_VIEWS;
        }
        const BOOL singleSampleMode = nm_v2_single_sample_enabled(st ? st->_devInfo.chip_id : 0u);
        if (singleSampleMode) {
            req.flags |= NM_AIR_FLAG_SINGLE_SAMPLE;
        }
        static const BOOL sTier2ArgbufEnv = []() {
            const char *e = getenv("NATIVE_METAL_TIER2_ARGBUF");
            return (e && e[0] != '\0' && e[0] != '0') ? YES : NO;
        }();
        id<MTLDevice> airDev = fn->_device;
        if (sTier2ArgbufEnv || (airDev && [airDev argumentBuffersSupport] == MTLArgumentBuffersTier2)) {
            req.flags |= NM_AIR_FLAG_TIER2_ARGBUF;
        }
        if (fn->_functionType == MTLFunctionTypeFragment || forceFsDescSet1) {
            // Phase 3 Layer 8A: Isolate Fragment bindless descriptors in desc_set=1 (SP_GFX_BINDLESS_BASE[1])
            // so VS [[buffer(0)]]/[[texture(0)]] and FS [[buffer(0)]]/[[texture(0)]] NEVER collide!
            req.flags |= NM_AIR_FLAG_FS_DESC_SET_1;
            if (!singleSampleMode) {
                if (rasterSampleCount == 2u) {
                    req.flags |= NM_AIR_FLAG_RASTER_SAMPLES_2;
                } else if (rasterSampleCount == 4u) {
                    req.flags |= NM_AIR_FLAG_RASTER_SAMPLES_4;
                }
            }
        }
        if (hasLocalOverride) {
            req.local_size_override[0] = localSizeOverride[0];
            req.local_size_override[1] = localSizeOverride[1];
            req.local_size_override[2] = localSizeOverride[2];
        }
        req.func_constants = fcBuf.empty() ? nullptr : fcBuf.data();
        req.func_constant_count = (uint32_t)fcBuf.size();
        req.linked_functions = bundle.linkedFuncs.empty() ? nullptr : bundle.linkedFuncs.data();
        req.linked_function_count = (uint32_t)bundle.linkedFuncs.size();
        if (specOpts) {
            req.cubic_sampler_mask = specOpts->cubicSamplerMask;
            req.stage_input = specOpts->stageInput;
            req.bgra10_xr_texture_mask = specOpts->bgra10XrTextureMask;
            req.xr_srgb_texture_mask = specOpts->xrSrgbTextureMask;
            req.bgra10_xr_render_mask = specOpts->bgra10XrRenderMask;
            req.xr_srgb_render_mask = specOpts->xrSrgbRenderMask;
            req.bgr10_xr_texture_mask = specOpts->bgr10XrTextureMask;
            req.bgr10_xr_render_mask = specOpts->bgr10XrRenderMask;
            req.cs_required_threads = specOpts->csRequiredThreads;
        }
        req.stitched_functions = bundle.stitchedGraphs.empty() ? nullptr : bundle.stitchedGraphs.data();
        req.stitched_function_count = (uint32_t)bundle.stitchedGraphs.size();

        NmAirCompiledShader compiled{};
        NmAirStatus ast = NM_AIR_ERR_BACKEND_UNAVAILABLE;
#if NM_V2_HAS_AIR_CACHE
        const char *cacheDir = nm_v2_air_cache_dir();
        const char *sysCacheDir = nm_v2_system_air_cache_dir();
        BOOL seedPackAllowMmap = NO;
        const char *seedPack = nm_v2_bundle_air_seed_pack_path(&seedPackAllowMmap);
        const char *seedDir = nm_v2_bundle_air_seed_cache_dir();
        const bool captureDebug =
            ((req.flags & (NM_AIR_FLAG_CAPTURE_DISASM | NM_AIR_FLAG_CAPTURE_NIR)) != 0u);
        static std::atomic<uint32_t> sAirCacheWritableHits{0};
        static std::atomic<uint32_t> sAirCacheSysHits{0};
        static std::atomic<uint32_t> sAirCachePackHits{0};
        static std::atomic<uint32_t> sAirCacheSeedHits{0};
        static std::atomic<uint32_t> sAirCacheColdMisses{0};
        static std::atomic<uint32_t> sAirCacheTotalQueries{0};
        NmAirCacheKey cacheKey{};
        bool haveKey = false;
        bool cacheHit = false;
        const uint32_t cacheChipId = st->_devInfo.chip_id ? st->_devInfo.chip_id : NM_AIR_CHIP_ADRENO_740;
        const BOOL wantArchiveKey = (specOpts != nullptr) &&
            (specOpts->binaryArchives.count > 0 || specOpts->failOnBinaryArchiveMiss || specOpts->storeToArchive != nil);
        bool useService = false;
#if defined(NM_ENABLE_AIR_SERVICE)
        useService = nm_air_service_enabled();
#endif
        if (!captureDebug && (cacheDir || sysCacheDir || seedPack || seedDir || wantArchiveKey || useService)) {
            if (nm_air_cache_compute_key(cacheChipId, &req, &cacheKey) == NM_AIR_OK) {
                haveKey = true;
            }
        }
        if (haveKey && specOpts && specOpts->binaryArchives.count > 0) {
            for (id archObj in specOpts->binaryArchives) {
                if (![archObj isKindOfClass:[NMV2BinaryArchive class]]) continue;
                NMV2BinaryArchive *arch = (NMV2BinaryArchive *)archObj;
                NmAirCacheStatus arSt = NM_AIR_CACHE_MISS;
                NMV2_LOCK(arch) {
                    if (arch->_archive) {
                        arSt = nm_air_archive_lookup(arch->_archive, &cacheKey, &compiled);
                    }
                }
                if (arSt == NM_AIR_CACHE_HIT) {
                    ast = NM_AIR_OK;
                    cacheHit = true;
                    break;
                }
            }
        }
        if (!cacheHit && specOpts && specOpts->failOnBinaryArchiveMiss) {
            if (error) {
                *error = [NSError errorWithDomain:MTLBinaryArchiveDomain
                                             code:MTLBinaryArchiveErrorCompilationFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"Pipeline function not found in binary archive"}];
            }
            return NO;
        }
        if (!cacheHit && haveKey && cacheDir) {
            if (nm_air_cache_load(cacheDir, cacheChipId, &cacheKey, &compiled) == NM_AIR_CACHE_HIT) {
                ast = NM_AIR_OK;
                cacheHit = true;
                sAirCacheWritableHits.fetch_add(1u, std::memory_order_relaxed);
            }
        }
        if (!cacheHit && haveKey && seedPack) {
            if (nm_air_cache_load_pack_ex(seedPack, cacheChipId, &cacheKey,
                                          seedPackAllowMmap ? 1 : 0, &compiled) == NM_AIR_CACHE_HIT) {
                ast = NM_AIR_OK;
                cacheHit = true;
                sAirCachePackHits.fetch_add(1u, std::memory_order_relaxed);
            }
        }
        if (!cacheHit && haveKey && sysCacheDir && (!cacheDir || strcmp(sysCacheDir, cacheDir) != 0)) {
            if (nm_air_cache_load(sysCacheDir, cacheChipId, &cacheKey, &compiled) == NM_AIR_CACHE_HIT) {
                ast = NM_AIR_OK;
                cacheHit = true;
                sAirCacheSysHits.fetch_add(1u, std::memory_order_relaxed);
            }
        }
        if (!cacheHit && haveKey && seedDir && (!cacheDir || strcmp(seedDir, cacheDir) != 0)) {
            if (nm_air_cache_load(seedDir, cacheChipId, &cacheKey, &compiled) == NM_AIR_CACHE_HIT) {
                ast = NM_AIR_OK;
                cacheHit = true;
                sAirCacheSeedHits.fetch_add(1u, std::memory_order_relaxed);
                static const bool sLogSeed = []() {
                    const char *e = getenv("NATIVE_METAL_LOG_SEED_CACHE");
                    return e && e[0] != '\0' && e[0] != '0';
                }();
                if (sLogSeed) {
                    const uint64_t hits = sAirCacheSeedHits.load(std::memory_order_relaxed);
                    if (hits == 1u || (hits % 32u) == 0u) {
                        fprintf(stderr, "[NM-V2 pid=%d] SeedCache hits=%llu dir=%s\n",
                                (int)getpid(), (unsigned long long)hits, seedDir);
                    }
                }
            }
        }
        if (!cacheHit) {
            sAirCacheColdMisses.fetch_add(1u, std::memory_order_relaxed);
        }
        {
            const uint32_t q = sAirCacheTotalQueries.fetch_add(1u, std::memory_order_relaxed) + 1u;
            // iceland CACHEKEY (patch 0032): the build tag in the compiler revision (the cache key and every cache
            // file's header), so a run shows which build compiled and which cache entries it can read
            const char *airRev = nm_air_compiler_revision();
            const char *airTag = airRev ? strstr(airRev, "+iceland-") : nullptr;
            airTag = airTag ? airTag + 9 : "none";
            if (q == 1u) {
                // iceland RENDER (0044) + A830 gen1: proof of the Gen8 preamble-immediates switch.
                os_log(nm_v2_os_log(), "nmv2-imm-preamble on=%d (Gen8; off: nm-imm-preamble=0)",
                       nm_air_a840_imm_preamble_enabled());
            }
            if ((q == 1u || (q & 31u) == 0u) && nm_v2_disk_cache_off_by_boot_word()) {
                // iceland NOCACHE: the boot word nm-disk-cache=0 is seen (the run's proof, every process that compiles)
                os_log(nm_v2_os_log(),
                       "nmv2-air-cache q=%u writable=%u sys=%u pack=%u seed=%u cold=%u diskoff=1 rev=%{public}s",
                       q,
                       sAirCacheWritableHits.load(std::memory_order_relaxed),
                       sAirCacheSysHits.load(std::memory_order_relaxed),
                       sAirCachePackHits.load(std::memory_order_relaxed),
                       sAirCacheSeedHits.load(std::memory_order_relaxed),
                       sAirCacheColdMisses.load(std::memory_order_relaxed), airTag);
            } else if (q == 1u || (q & 31u) == 0u) {
                os_log(nm_v2_os_log(),
                       "nmv2-air-cache q=%u writable=%u sys=%u pack=%u seed=%u cold=%u rev=%{public}s",
                       q,
                       sAirCacheWritableHits.load(std::memory_order_relaxed),
                       sAirCacheSysHits.load(std::memory_order_relaxed),
                       sAirCachePackHits.load(std::memory_order_relaxed),
                       sAirCacheSeedHits.load(std::memory_order_relaxed),
                       sAirCacheColdMisses.load(std::memory_order_relaxed), airTag);
            }
        }
        if (!cacheHit) {
            const char *cacheOnlyEnv = getenv("NATIVE_METAL_AIR_CACHE_ONLY");
            if (cacheOnlyEnv && cacheOnlyEnv[0] == '1') {
                nm_v2_oslog_err("nmv2-air-cache-only MISS fn=%s (refusing cold compile)",
                                req.function_name ? req.function_name : "?");
                ast = NM_AIR_ERR_BACKEND_UNAVAILABLE;
            } else {
                // Single-flight coalescing per NmAirCacheKey while allowing distinct shaders to
                // compile concurrently across all threads via the shared immutable NmAirCompiler.
                std::shared_ptr<NMV2AirInFlightCompile> inFlight;
                std::array<uint8_t, 32> keyArr{};
                BOOL isWaiter = NO;
                if (haveKey) {
                    std::memcpy(keyArr.data(), cacheKey.bytes, sizeof(keyArr));
                    std::lock_guard<std::mutex> lk(st->_airInFlightMu);
                    auto it = st->_airInFlight.find(keyArr);
                    if (it != st->_airInFlight.end()) {
                        inFlight = it->second;
                        inFlight->waiters += 1u;
                        isWaiter = YES;
                    } else {
                        inFlight = std::make_shared<NMV2AirInFlightCompile>();
                        st->_airInFlight.emplace(keyArr, inFlight);
                    }
                }
                if (isWaiter && inFlight) {
                    std::unique_lock<std::mutex> wlk(inFlight->mu);
                    inFlight->cv.wait(wlk, [&]() { return inFlight->done; });
                    ast = inFlight->status;
                    if (ast == NM_AIR_OK) {
                        ast = nm_v2_air_shader_clone(&inFlight->result, &compiled);
                    } else if (inFlight->result.error_detail_utf8) {
                        compiled.error_detail_utf8 = strdup(inFlight->result.error_detail_utf8);
                    }
                } else {
#if defined(NM_ENABLE_AIR_SERVICE)
                    if (useService) {
                        ast = haveKey ? nm_air_remote_compile(fn->_device, cacheChipId, req, cacheKey, compiled)
                                      : NM_AIR_ERR_INVALID_ARGUMENT;
                    }
#endif
#ifndef NM_AIR_SERVICE_ONLY
                    if (!useService) {
                        std::shared_ptr<NmAirCompiler> comp = [st _acquireAirCompiler];
                        if (comp) {
                            ast = nm_air_compile(comp.get(), &req, &compiled);
                            [st _releaseAirCompiler:std::move(comp)];
                        } else {
                            ast = NM_AIR_ERR_BACKEND_UNAVAILABLE;
                        }
                    }
#endif
                    if (ast == NM_AIR_OK && haveKey && cacheDir) {
                        (void)nm_air_cache_store(cacheDir, &cacheKey, &compiled);
                    }
                    if (inFlight) {
                        bool hasWaiters = false;
                        {
                            std::lock_guard<std::mutex> lk(st->_airInFlightMu);
                            auto it = st->_airInFlight.find(keyArr);
                            if (it != st->_airInFlight.end() && it->second == inFlight) {
                                st->_airInFlight.erase(it);
                            }
                            hasWaiters = (inFlight->waiters > 0u);
                        }
                        NmAirStatus publishStatus = ast;
                        if (hasWaiters) {
                            if (ast == NM_AIR_OK) {
                                const NmAirStatus clSt = nm_v2_air_shader_clone(&compiled, &inFlight->result);
                                if (clSt != NM_AIR_OK) publishStatus = clSt;
                            } else if (compiled.error_detail_utf8) {
                                inFlight->result.error_detail_utf8 = strdup(compiled.error_detail_utf8);
                            }
                        }
                        {
                            std::lock_guard<std::mutex> wlk(inFlight->mu);
                            inFlight->status = publishStatus;
                            inFlight->done = true;
                        }
                        inFlight->cv.notify_all();
                    }
                    if (ast == NM_AIR_OK) {
                        [st _scheduleDebouncedMallocRelief];
                    }
                }
            }
        }
        if (ast == NM_AIR_OK && haveKey && specOpts && specOpts->storeToArchive) {
            NMV2BinaryArchive *arch = specOpts->storeToArchive;
            NmAirCacheStatus addSt = NM_AIR_CACHE_ERR_INVALID;
            NMV2_LOCK(arch) {
                if (arch->_archive) {
                    addSt = nm_air_archive_add_compiled(arch->_archive, &cacheKey, &compiled);
                }
            }
            if (addSt != NM_AIR_CACHE_STORED && specOpts->outArchiveStoreFailed) {
                *specOpts->outArchiveStoreFailed = YES;
            }
        }
#else
        const char *cacheOnlyEnv = getenv("NATIVE_METAL_AIR_CACHE_ONLY");
        if (cacheOnlyEnv && cacheOnlyEnv[0] == '1') {
            nm_v2_oslog_err("nmv2-air-cache-only MISS fn=%s (AIR disk cache disabled in build)",
                            req.function_name ? req.function_name : "?");
            ast = NM_AIR_ERR_BACKEND_UNAVAILABLE;
        } else {
            std::shared_ptr<NmAirCompiler> comp = [st _acquireAirCompiler];
            if (comp) {
                ast = nm_air_compile(comp.get(), &req, &compiled);
                [st _releaseAirCompiler:std::move(comp)];
            } else {
                ast = NM_AIR_ERR_BACKEND_UNAVAILABLE;
            }
            if (ast == NM_AIR_OK) {
                [st _scheduleDebouncedMallocRelief];
            }
        }
#endif
        if (ast == NM_AIR_ERR_MISSING_LINKED_FUNCTION && allowDeferOnMissingLinked &&
            resolvedLinked.count == 0) {
            // Stage B Run #8 (#385.1): Functions referencing visible/stitched callees (e.g. RenderBox
            // custom_*_fragment -> custom_fn.MTL_VISIBLE_FN_REF) cannot compile until pipeline creation
            // attaches MTLLinkedFunctions. Retain FCs & defer cleanly without failing or spamming logs!
            nm_air_shader_free(&compiled);
            if (effectiveCV) {
                fn->_constantValuesSnapshot = effectiveCV;
            }
            memcpy(fn->_fcHash, localFcHash, 32);
            if (outDeferred) *outDeferred = YES;
            return YES;
        }
        if (ast != NM_AIR_OK || !compiled.ir3_bytes || compiled.ir3_byte_count == 0) {
            NSString *detail = compiled.error_detail_utf8
                ? [NSString stringWithUTF8String:compiled.error_detail_utf8]
                : [NSString stringWithFormat:@"nm_air_compile failed (status=%d)", (int)ast];
            // linked = functions handed to the linker (MTLLinkedFunctions + preloaded / compile-option
            // libraries): with status -9 (missing linked function) it tells whether any were offered.
            nm_v2_oslog_err("AIR compile failed fn=%s stage=%lu status=%d linked=%lu detail=%s",
                            fn->_name.UTF8String ?: "", (unsigned long)fn->_functionType,
                            (int)ast, (unsigned long)resolvedLinked.count, detail.UTF8String ?: "");
            nm_v2_diag_logf("AIR compile failed fn=%s stage=%lu status=%d linked=%lu detail=%s",
                            fn->_name.UTF8String ?: "", (unsigned long)fn->_functionType,
                            (int)ast, (unsigned long)resolvedLinked.count, detail.UTF8String ?: "");
            nm_air_shader_free(&compiled);
            if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, detail);
            return NO;
        }

        if (fn->_hasAirCompiled) {
            if (!fn->_airCompiledOwner) nm_air_shader_free(&fn->_airCompiled);
            fn->_airCompiledOwner = nil;
            fn->_stageSerial = 0;
            fn->_hasAirCompiled = NO;
        }
        fn->_airCompiled = compiled;
        memcpy(fn->_fcHash, localFcHash, 32);

        const NmAirReflection &r = compiled.reflection;
        memcpy(fn->_bitCodeHash, r.binary_sha256, 32);
        fn->_constlenVec4s = r.constlen_vec4s;
        fn->_instrlenBlocks = r.instrlen_blocks ? r.instrlen_blocks : (uint32_t)((compiled.ir3_byte_count + 127u) / 128u);
        fn->_fullRegs = r.full_reg_footprint;
        fn->_halfRegs = r.half_reg_footprint;
        fn->_branchstack = r.branchstack;
        fn->_sharedSizeBytes = r.shared_size_bytes;
        fn->_pvtmemSizeBytes = r.pvtmem_size_bytes;
        fn->_pvtmemPerWave = ((r.flags & NM_AIR_REFL_PVTMEM_PER_WAVE) != 0u);
        fn->_vsDriverParamOffsetVec4 = r.vs_driver_param_offset_vec4;
        fn->_vsDriverParamDwords = r.vs_driver_param_dwords;
        fn->_vsWritesPsize = ((r.flags & NM_AIR_REFL_WRITES_PSIZE) != 0u);
        fn->_vsClipMask = r.vs_clip_mask & 0xFFu;
        fn->_constsUboIdx = r.consts_ubo_idx;
        fn->_constantDataOffset = r.constant_data_offset;
        fn->_constantDataSize = r.constant_data_size;
        fn->_shaderFlags = 0;
        if (r.flags & NM_AIR_REFL_EARLY_PREAMBLE) fn->_shaderFlags |= 1u << 0;
        if (r.flags & NM_AIR_REFL_DOUBLE_THREADSIZE) fn->_shaderFlags |= 1u << 1;
        if (r.flags & NM_AIR_REFL_CS_ROUND_ROBIN) fn->_shaderFlags |= 1u << 3;
        // Per @verifier-lead (#201) & tu_shader.cc:2570-2572, fs_mrt_regid[0] encodes HALF_REG_ID in bit 0x100.
        if ((r.fs_mrt_half_mask & 1u) ||
            (r.fs_mrt_regid[0] != NM_AIR_INVALID_REGID && (r.fs_mrt_regid[0] & 0x100u))) {
            fn->_shaderFlags |= 1u << 2;
        }

        if (r.imm_words && r.imm_word_count > 0) {
            fn->_immWordsData = [NSData dataWithBytes:r.imm_words length:(size_t)r.imm_word_count * 4u];
            fn->_immConstOffsetVec4 = r.imm_const_offset_vec4;
        } else {
            fn->_immWordsData = nil;
            fn->_immConstOffsetVec4 = 0;
        }

        fn->_csLocalIdRegid = r.cs_local_id_regid;
        fn->_csWgidConstid = r.cs_wgid_constid;
        fn->_csWgsizeConstid = r.cs_wgsize_constid;
        fn->_csNumWorkgroupsConstid = r.cs_num_workgroups_constid;
        fn->_csMaxWaves = r.max_waves;
        fn->_csMaxTotalThreads = r.cs_max_total_threads;
        fn->_csHasBarrier = ((r.flags & NM_AIR_REFL_CS_HAS_BARRIER) != 0u);

        fn->_vfdVertexRegid = r.vs_vertex_id_regid;
        fn->_vfdInstanceRegid = r.vs_instance_id_regid;
        fn->_psIjPerspPixelRegid = r.fs_ij_regid[0];
        // Preserve NM_AIR_INVALID_REGID (0xFC) for depth-only FS rather than turning it into r0.x (#203.6).
        fn->_psOutputRegid = (r.fs_mrt_regid[0] != NM_AIR_INVALID_REGID)
            ? (r.fs_mrt_regid[0] & 0xFFu)
            : NM_AIR_INVALID_REGID;
        for (int i = 0; i < 8; ++i) {
            fn->_fsMrtRegid[i] = r.fs_mrt_regid[i];
        }
        fn->_fsMrtHalfMask = r.fs_mrt_half_mask;
        uint32_t outConstMask = 0u;
        if (r.stage == NM_AIR_STAGE_FRAGMENT && r.outputs && r.output_count > 0u) {
            for (uint32_t oi = 0u; oi < r.output_count; ++oi) {
                const uint32_t ac = r.outputs[oi].aliased_components & 0xFu;
                if (ac != 0u && r.outputs[oi].location < 8u) {
                    outConstMask |= (ac << (r.outputs[oi].location * 4u));
                }
            }
        }
        fn->_fsOutputConstMask = outConstMask;
        fn->_fsDepthRegid = r.fs_depth_regid;
        fn->_fsSmaskOutRegid = r.fs_smask_out_regid;
        // P0-1: Capture full FS sysval / barycentric / reflection flags for A740 PM4 emission.
        fn->_fsFragcoordCompmask = r.fs_fragcoord_compmask & 0xFu;
        fn->_fsFaceRegid = r.fs_face_regid;
        fn->_fsSampleIdRegid = r.fs_sample_id_regid;
        fn->_fsSampleMaskInRegid = r.fs_sample_mask_in_regid;
        fn->_fsCoordXyRegid = r.fs_coord_xy_regid;
        fn->_fsCoordZwRegid = r.fs_coord_zw_regid;
        fn->_fsStencilrefRegid = r.fs_stencilref_regid;
        for (int i = 0; i < 7; ++i) {
            fn->_fsIjRegid[i] = r.fs_ij_regid[i];
        }
        fn->_fsLinkFlags = 0u;
        if (r.flags & NM_AIR_REFL_FRAG_FACE) fn->_fsLinkFlags |= NM_LINK_FLAG_FRAG_FACE;
        if (r.flags & NM_AIR_REFL_SAMPLE_SHADING) fn->_fsLinkFlags |= NM_LINK_FLAG_SAMPLE_SHADING;
        if (r.flags & NM_AIR_REFL_NEED_PIXLOD) fn->_fsLinkFlags |= NM_LINK_FLAG_NEED_PIXLOD;
        if (r.flags & NM_AIR_REFL_NEED_FULL_QUAD) fn->_fsLinkFlags |= NM_LINK_FLAG_NEED_FULL_QUAD;
        if (r.flags & NM_AIR_REFL_DUAL_SRC_BLEND) fn->_fsLinkFlags |= NM_LINK_FLAG_DUAL_SRC_BLEND;
        // Separate discard/kill (disables LRZ write + uses EARLY_Z_LATE_Z, matching Mesa tu_shader.cc:3819)
        // from true late-Z requirements (no_earlyz / writes_depth -> TU_LRZ_FORCE_DISABLE_LRZ).
        if (r.flags & (NM_AIR_REFL_NO_EARLYZ | NM_AIR_REFL_WRITES_DEPTH)) {
            fn->_fsLinkFlags |= NM_LINK_FLAG_FORCE_LATE_Z;
        }
        if (r.flags & (NM_AIR_REFL_HAS_KILL | NM_AIR_REFL_USES_DISCARD)) {
            fn->_fsLinkFlags |= NM_LINK_FLAG_FS_HAS_KILL;
        }
        if (r.prefetch_end_of_quad) {
            fn->_fsLinkFlags |= NM_LINK_FLAG_PREFETCH_END_OF_QUAD;
        }
        fn->_psSysvalRegs = r.fs_sysval_regs_count;
        fn->_numNonposVar = r.total_in;

        // Extract binding reflection masks for UBO vs SSBO descriptor packing (#203.1),
        // read/write hazard tracking (#203.4), FB fetch mask (Layer 2), and #206 argbuf/subgroup metadata.
        fn->_uboSlotMask = 0;
        fn->_usedBufSlotMask = 0;
        fn->_rwBufSlotMask = 0;
        fn->_rwTexSlotMaskLo = 0;
        fn->_rwTexSlotMaskHi = 0;
        fn->_fbFetchMask = r.fb_fetch_mask;
        fn->_subgroupSize = r.subgroup_size;
        fn->_maxReflectedBindlessSlot = 0u;
        memset(fn->_reflectedSlotMask, 0, sizeof(fn->_reflectedSlotMask));
        fn->_hasReflectedSlotMask = YES;
        fn->_usesArgbufSlots = NO;
        fn->_usesBufferVaTable = NO;
        fn->_usesCsMipViews = ((r.flags & NM_AIR_REFL_CS_MIP_VIEWS) != 0u);
        if (fn->_usesCsMipViews && fn->_maxReflectedBindlessSlot < 247u) {
            fn->_maxReflectedBindlessSlot = 247u;
        }
        fn->_dynTgSlotCount = 0u;
        fn->_usesDescSet1 = ((req.flags & NM_AIR_FLAG_FS_DESC_SET_1) != 0u);
        fn->_hasBindingReflection = YES;
        // Highest bindless slot (and exact slot bitmask) the shader can read, bound or not: the graphics
        // FAST_BINDLESS slice covers it and explicitly zeroes any reflected-but-unbound slot without
        // memsetting the full 10-16 KiB table. Framebuffer fetch (OPT-NM1) uses non-bindless SB6_FS_TEX.
        auto noteReflectedSlot = [fn](uint32_t slot) {
            if (slot < NM_A740_BINDLESS_SLOT_COUNT) {
                fn->_reflectedSlotMask[slot >> 6u] |= (1ULL << (slot & 63u));
                if (slot > fn->_maxReflectedBindlessSlot) {
                    fn->_maxReflectedBindlessSlot = slot;
                }
            }
        };
        for (uint32_t i = 0; i < r.binding_count && r.bindings != nullptr; ++i) {
            const NmAirBinding &b = r.bindings[i];
            if (b.desc_set == 1u) {
                fn->_usesDescSet1 = YES;
            }
            if (b.desc_slot >= NM_A740_SLOT_ARGBUF_BASE) {
                fn->_usesArgbufSlots = YES;
            } else {
                noteReflectedSlot(b.desc_slot);
            }
            if (b.desc_slot == NM_A740_SLOT_BUF_VA_TABLE &&
                strcmp(b.name, "__nm_buf_va_table") == 0) {
                fn->_usesBufferVaTable = YES;
            }
            if ((b.kind == NM_AIR_BIND_BUFFER_CONSTANT || b.kind == NM_AIR_BIND_ARGUMENT_BUFFER) &&
                b.metal_index < kNMV2MaxComputeBufferSlots) {
                fn->_uboSlotMask |= (1u << b.metal_index);
                fn->_usedBufSlotMask |= (1u << b.metal_index);
            } else if (b.kind == NM_AIR_BIND_VISIBLE_FN_TABLE && b.metal_index < kNMV2MaxComputeBufferSlots) {
                fn->_usedBufSlotMask |= (1u << b.metal_index);
            } else if (b.kind == NM_AIR_BIND_BUFFER_THREADGROUP && b.buffer_size == 0u &&
                       b.metal_index < kNMV2MaxComputeBufferSlots &&
                       fn->_dynTgSlotCount < kNMV2MaxComputeBufferSlots) {
                fn->_dynTgSlots[fn->_dynTgSlotCount++] = b.metal_index;
            } else if (b.kind == NM_AIR_BIND_BUFFER_DEVICE && b.metal_index < kNMV2MaxComputeBufferSlots) {
                fn->_usedBufSlotMask |= (1u << b.metal_index);
                if (b.access & NM_AIR_ACCESS_WRITE) {
                    fn->_rwBufSlotMask |= (1u << b.metal_index);
                }
            } else if (b.kind == NM_AIR_BIND_TEXTURE && b.metal_index < kNMV2MaxTextureSlots) {
                // texture.read() takes air.get_read_sampler, which air-to-nir places at sampler slot 160
                // without a binding entry of its own.
                noteReflectedSlot(NM_A740_SLOT_SAMPLER_BASE);
                if (b.access & NM_AIR_ACCESS_WRITE) {
                    if (b.metal_index < 64u) fn->_rwTexSlotMaskLo |= (1ULL << b.metal_index);
                    else fn->_rwTexSlotMaskHi |= (1ULL << (b.metal_index - 64u));
                }
            }
        }

        memset(&fn->_fsPrefetch, 0, sizeof(fn->_fsPrefetch));
        // Always populate ij_write_disable & end_of_quad even when num_sampler_prefetch == 0
        // (Mesa tu_shader.cc:2347; QuartzCore fixed_frag_lph_cph sets eoq=1 with count=0, #337).
        // #354 #5: Check the reflected prefetch_bary_type slot (not hardcoded slot 0).
        const uint32_t pb = (r.prefetch_bary_type < 7u) ? r.prefetch_bary_type : 0u;
        fn->_fsPrefetch.ij_write_disable = (r.fs_ij_regid[pb] == NM_AIR_INVALID_REGID) ? 1u : 0u;
        fn->_fsPrefetch.end_of_quad = r.prefetch_end_of_quad ? 1u : 0u;
        if (r.num_sampler_prefetch > 0) {
            const uint32_t cnt = (r.num_sampler_prefetch <= 4u) ? r.num_sampler_prefetch : 4u;
            fn->_fsPrefetch.count = cnt;
            for (uint32_t i = 0; i < cnt; ++i) {
                const NmAirSamplerPrefetch &sp = r.sampler_prefetch[i];
                fn->_fsPrefetch.cmds[i].samp_bindless_id = sp.samp_bindless_id;
                fn->_fsPrefetch.cmds[i].tex_bindless_id = sp.tex_bindless_id;
                if (sp.bindless != 0u) {
                    noteReflectedSlot(sp.tex_bindless_id);
                    noteReflectedSlot(sp.samp_bindless_id);
                }
                fn->_fsPrefetch.cmds[i].src = sp.src;
                fn->_fsPrefetch.cmds[i].samp_id = sp.samp_id;
                fn->_fsPrefetch.cmds[i].tex_id = sp.tex_id;
                fn->_fsPrefetch.cmds[i].dst = sp.dst;
                fn->_fsPrefetch.cmds[i].wrmask = sp.wrmask;
                fn->_fsPrefetch.cmds[i].half_precision = sp.half_precision;
                fn->_fsPrefetch.cmds[i].bindless = sp.bindless;
                // air-to-nir exports 0 for OPC_SAM -> adreno TEX_PREFETCH_SAM = 1.
                fn->_fsPrefetch.cmds[i].cmd = (sp.tex_opc == 0u) ? 1u : sp.tex_opc;
            }
        }

        fn->_inlineSamplerCount = 0;
        for (uint32_t i = 0; i < r.inline_sampler_count && fn->_inlineSamplerCount < kNMV2MaxInlineSamplers; ++i) {
            const NmAirInlineSamplerInfo &is = r.inline_samplers[i];
            if (is.desc_slot < NM_A740_SLOT_INLINE_SAMP_BASE ||
                is.desc_slot >= NM_A740_SLOT_INLINE_SAMP_BASE + NM_A740_SLOT_INLINE_SAMP_MAX) {
                continue;
            }
            noteReflectedSlot(is.desc_slot);
            NmA740SamplerDescParams sp{};
            sp.min_filter = (is.min_filter == 1u) ? NM_A740_FILTER_LINEAR : NM_A740_FILTER_NEAREST;
            sp.mag_filter = (is.mag_filter == 1u) ? NM_A740_FILTER_LINEAR : NM_A740_FILTER_NEAREST;
            sp.mip_filter = is.mip_filter;
            sp.max_anisotropy = is.max_anisotropy ? is.max_anisotropy : 1u;
            sp.addr_s = nm_v2_map_air_inline_addr(is.address_s);
            sp.addr_t = nm_v2_map_air_inline_addr(is.address_t);
            sp.addr_r = nm_v2_map_air_inline_addr(is.address_r);
            sp.compare_func = nm_v2_map_air_inline_cmp(is.compare_func, &sp.compare_enable);
            sp.unnormalized_coords = is.unnormalized_coords ? 1u : 0u;
            sp.border_color = is.border_color;
            sp.lod_min_clamp = is.lod_min;
            sp.lod_max_clamp = is.lod_max;
            NMV2InlineSamplerSlot &outSlot = fn->_inlineSamplers[fn->_inlineSamplerCount];
            outSlot.slot = is.desc_slot;
            if (nm_v2_pack_sampler_descriptor(&sp, outSlot.dwords) == NM_EMIT_OK) {
                fn->_inlineSamplerCount += 1;
            }
        }

        // Publish compiled bytecode & ready flag LAST while holding @synchronized(fn).
        if (effectiveCV) {
            fn->_constantValuesSnapshot = effectiveCV;
        }
        fn->_ir3Bytecode = [NSData dataWithBytes:compiled.ir3_bytes length:compiled.ir3_byte_count];
        fn->_hasAirCompiled = YES;
        return YES;
    }
}

NMV2_PRIVATE BOOL nm_v2_compile_air_function(NMV2DeviceState *st, NMV2Function *fn,
                                       MTLFunctionConstantValues *constantValues,
                                       MTLLinkedFunctions *linkedFunctions,
                                       NSError **error,
                                       NSArray *preloadedLibraries) {
    return nm_v2_compile_air_function_ex(st, fn, constantValues, linkedFunctions, NO, NO, nullptr, error, 1u,
                                         nullptr, preloadedLibraries);
}
#endif
#if NM_V2_HAS_AIR_REFLECTION_TYPES
static NSString *nm_v2_refl_cstr(const char *s, size_t cap) {
    const size_t n = s ? strnlen(s, cap) : 0u;
    if (n == 0u) return @"";
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// Turns the flat argument / type / member tables of NmAirInspectedReflection into Metal reflection objects.
struct NMV2ReflectionObjectBuilder {
    static constexpr uint32_t kNone = UINT32_MAX;
    const NmAirInspectedReflection &refl;
    std::vector<id> built;
    std::vector<uint8_t> visiting;

    explicit NMV2ReflectionObjectBuilder(const NmAirInspectedReflection &r)
        : refl(r), built(r.types ? r.type_count : 0u, nil), visiting(r.types ? r.type_count : 0u, 0u) {}

    id typeNode(uint32_t idx, uint32_t depth) {
        if (idx == kNone || idx >= built.size() || depth >= 16u) return nil;
        if (built[idx] != nil) return built[idx];
        if (visiting[idx] != 0u) return nil;
        visiting[idx] = 1u;
        const NmAirReflTypeNode &node = refl.types[idx];
        id result = nil;
        switch ((MTLDataType)node.data_type) {
            case MTLDataTypeStruct: {
                NMV2StructType *st = [[NMV2StructType alloc] init];
                const uint32_t memberCount = refl.members ? refl.member_count : 0u;
                NSMutableArray<NMV2StructMember *> *mems = [[NSMutableArray alloc] init];
                if (node.member_start <= memberCount && node.member_count <= memberCount - node.member_start) {
                    for (uint32_t i = 0; i < node.member_count; ++i) {
                        const NmAirReflStructMember &sm = refl.members[node.member_start + i];
                        NMV2StructMember *m = [[NMV2StructMember alloc] init];
                        m->_name = nm_v2_refl_cstr(sm.name, sizeof(sm.name));
                        m->_offset = sm.offset;
                        m->_dataType = (MTLDataType)sm.data_type;
                        m->_hasArgumentIndex = (sm.argument_index != kNone);
                        m->_argumentIndex = (sm.argument_index == kNone) ? 0u : sm.argument_index;
                        id child = typeNode(sm.type_idx, depth + 1u);
                        if ([child isKindOfClass:[NMV2StructType class]]) m->_structType = child;
                        else if ([child isKindOfClass:[NMV2ArrayType class]]) m->_arrayType = child;
                        else if ([child isKindOfClass:[NMV2PointerType class]]) m->_pointerType = child;
                        else if ([child isKindOfClass:[NMV2TextureReferenceType class]]) m->_textureReferenceType = child;
                        [mems addObject:m];
                    }
                }
                st->_members = [mems copy];
                result = st;
                break;
            }
            case MTLDataTypeArray: {
                NMV2ArrayType *at = [[NMV2ArrayType alloc] init];
                at->_arrayLength = node.array_length;
                at->_stride = node.array_stride;
                at->_argumentIndexStride = node.arg_index_stride;
                at->_elementType = (node.element_type_idx < built.size())
                    ? (MTLDataType)refl.types[node.element_type_idx].data_type
                    : MTLDataTypeNone;
                id elem = typeNode(node.element_type_idx, depth + 1u);
                if ([elem isKindOfClass:[NMV2StructType class]]) at->_elementStructType = elem;
                else if ([elem isKindOfClass:[NMV2ArrayType class]]) at->_elementArrayType = elem;
                else if ([elem isKindOfClass:[NMV2PointerType class]]) at->_elementPointerType = elem;
                else if ([elem isKindOfClass:[NMV2TextureReferenceType class]]) at->_elementTextureReferenceType = elem;
                result = at;
                break;
            }
            case MTLDataTypePointer: {
                NMV2PointerType *pt = [[NMV2PointerType alloc] init];
                pt->_access = (MTLBindingAccess)node.access;
                pt->_alignment = node.alignment;
                pt->_dataSize = node.data_size;
                pt->_elementIsArgumentBuffer = (node.is_argument_buffer != 0u);
                pt->_elementType = (node.element_type_idx < built.size())
                    ? (MTLDataType)refl.types[node.element_type_idx].data_type
                    : MTLDataTypeNone;
                id elem = typeNode(node.element_type_idx, depth + 1u);
                if ([elem isKindOfClass:[NMV2StructType class]]) pt->_elementStructType = elem;
                else if ([elem isKindOfClass:[NMV2ArrayType class]]) pt->_elementArrayType = elem;
                result = pt;
                break;
            }
            case MTLDataTypeTexture: {
                NMV2TextureReferenceType *tt = [[NMV2TextureReferenceType alloc] init];
                tt->_textureType = (MTLTextureType)node.texture_type;
                tt->_textureDataType = (MTLDataType)node.texture_data_type;
                tt->_access = (MTLBindingAccess)node.access;
                tt->_isDepthTexture = (node.is_depth_texture != 0u);
                result = tt;
                break;
            }
            default:
                break;
        }
        visiting[idx] = 0u;
        built[idx] = result;
        return result;
    }

    NSArray<NMV2Argument *> *arguments() {
        if (refl.argument_count == 0u || !refl.arguments) return @[];
        NSMutableArray<NMV2Argument *> *args = [[NSMutableArray alloc] initWithCapacity:refl.argument_count];
        for (uint32_t i = 0; i < refl.argument_count; ++i) {
            const NmAirReflArgument &ra = refl.arguments[i];
            NMV2Argument *a = [[NMV2Argument alloc] init];
            a->_name = nm_v2_refl_cstr(ra.name, sizeof(ra.name));
            a->_type = (MTLArgumentType)ra.type;
            a->_access = (MTLBindingAccess)ra.access;
            a->_index = ra.index;
            a->_active = (ra.active != 0u);
            a->_arrayLength = ra.array_length;
            a->_bufferAlignment = ra.buffer_alignment;
            a->_bufferDataSize = ra.buffer_data_size;
            a->_bufferDataType = (MTLDataType)ra.buffer_data_type;
            id bt = typeNode(ra.buffer_type_idx, 0u);
            if ([bt isKindOfClass:[NMV2StructType class]]) a->_bufferStructType = bt;
            id pt = typeNode(ra.pointer_type_idx, 0u);
            if ([pt isKindOfClass:[NMV2PointerType class]]) a->_bufferPointerType = pt;
            a->_threadgroupMemoryAlignment = ra.threadgroup_alignment;
            a->_threadgroupMemoryDataSize = ra.threadgroup_data_size;
            a->_textureType = (MTLTextureType)ra.texture_type;
            a->_textureDataType = (MTLDataType)ra.texture_data_type;
            a->_isDepthTexture = (ra.is_depth_texture != 0u);
            [args addObject:a];
        }
        return [args copy];
    }
};

NMV2_PRIVATE NSArray<NMV2Argument *> *nm_v2_build_reflection_arguments(const NmAirInspectedReflection *refl) {
    if (!refl) return @[];
    return NMV2ReflectionObjectBuilder(*refl).arguments();
}
#endif

@implementation NMV2Function
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLFunction"; }
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    // CRITICAL (#199.2): initialize unused regids to 0xFC and VPC locs to 255 so valid r0.x (0)
    // is NEVER treated as unset!
    _constsUboIdx = -1;
    _csLocalIdRegid = 0xFCu;
    _csWgidConstid = 0xFCu;
    _csWgsizeConstid = 0xFCu;
    _csNumWorkgroupsConstid = 0xFCu;
    _psizeLoc = 255u;
    _vfdVertexRegid = 0xFCu;
    _vfdInstanceRegid = 0xFCu;
    _psIjPerspPixelRegid = 0xFCu;
    _psOutputRegid = 0xFCu;
    for (int i = 0; i < 8; ++i) _fsMrtRegid[i] = 0xFCu;
    _fsDepthRegid = 0xFCu;
    _fsSmaskOutRegid = 0xFCu;
    _fsFragcoordCompmask = 0u;
    _fsFaceRegid = 0xFCu;
    _fsSampleIdRegid = 0xFCu;
    _fsSampleMaskInRegid = 0xFCu;
    _fsCoordXyRegid = 0xFCu;
    _fsCoordZwRegid = 0xFCu;
    _fsStencilrefRegid = 0xFCu;
    for (int i = 0; i < 7; ++i) _fsIjRegid[i] = 0xFCu;
    _fsLinkFlags = 0u;
    return self;
}
- (id<MTLDevice>)device { return _device; }
- (NSString *)name { return _specializedName ?: _name; }
- (MTLFunctionType)functionType { return _functionType; }
- (MTLFunctionOptions)options { return _options; }
- (BOOL)needsFunctionConstantValues {
    return (_functionConstantsDictionary.count > 0 || _hasFunctionConstantMetadata) ? YES : NO;
}
- (MTLPatchType)patchType { return MTLPatchTypeNone; }
- (NSInteger)patchControlPointCount { return 0; }
- (NSArray<MTLAttribute *> *)stageInputAttributes { return @[]; }
- (NSArray<MTLVertexAttribute *> *)vertexAttributes { return @[]; }
- (NSData *)_pluginReturnDataLocked {
    NMV2_LOCK(self) {
        return _pluginReturnData;
    }
}
- (BOOL)_ensureGlirCompiled:(NSError **)error {
    NSData *glir = nil;
    NSData *plug = nil;
    NSString *fnName = nil;
    MTLFunctionType fnType = (MTLFunctionType)0;
    uint8_t bcType = 1u;
    NMV2_LOCK(self) {
        if (_glirCompiled || !_glirData || _metallibData.length > 0u) return YES;
        glir = _glirData;
        plug = _glirPluginData;
        fnName = _name;
        fnType = _functionType;
        bcType = _glirBitcodeType ? _glirBitcodeType : 1u;
    }
    NSString *resolvedName = nil;
    NSData *retData = nil;
    NSString *errMsg = nil;
    NSData *mtlb = nm_v2_compile_glir_to_air_mtlb(glir, plug, bcType, fnName, fnType, &resolvedName, &retData, &errMsg);
    if (!mtlb) {
        nm_v2_oslog_err("GLIR compile failed fn=%s type=%u: %s",
                        fnName.UTF8String ?: "?", (unsigned)bcType, errMsg.UTF8String ?: "unknown");
        if (error) {
            *error = nm_make_error(NM_V2_ERR_EMIT, errMsg ?: @"GLIR->AIR compile failed");
        }
        return NO;
    }
    uint8_t digest[32] = {};
    if (mtlb.length <= kNMV2MaxAirBitcodeBytes) {
        CC_SHA256(mtlb.bytes, (CC_LONG)mtlb.length, digest);
    }
    NMV2_LOCK(self) {
        if (!_glirCompiled) {
            if (resolvedName.length > 0) {
                _name = resolvedName;
            }
            _metallibData = mtlb;
            _pluginReturnData = retData;
            memcpy(_bitCodeHash, digest, sizeof(_bitCodeHash));
            _glirCompiled = YES;
        }
    }
    return YES;
}
- (void)_ensureFunctionConstantMetadata {
    [self _ensureGlirCompiled:nil];
    NMV2_LOCK(self) {
        if (_hasFunctionConstantMetadata) return;
        if (!_metallibData || _metallibData.length == 0 || !_name || _name.length == 0) {
            _functionConstantsDictionary = @{};
            _declaredFunctionConstantIndices = [NSSet set];
            _hasFunctionConstantMetadata = YES;
            return;
        }
#if NM_V2_HAS_AIR_COMPILER
        NmAirFuncConstInfo *fcs = nullptr;
        uint32_t count = 0;
        const NmAirStatus st = nm_air_metallib_list_function_constants(
            (const uint8_t *)_metallibData.bytes, _metallibData.length, _name.UTF8String, &fcs, &count);
        if (st == NM_AIR_OK) {
            NSMutableDictionary<NSString *, MTLFunctionConstant *> *dict =
                [[NSMutableDictionary alloc] initWithCapacity:count];
            NSMutableSet<NSNumber *> *indices = [[NSMutableSet alloc] initWithCapacity:count];
            for (uint32_t i = 0; i < count && fcs != nullptr; ++i) {
                [indices addObject:@(fcs[i].index)];
                NSString *fcName = (fcs[i].name[0] != '\0')
                    ? [NSString stringWithUTF8String:fcs[i].name]
                    : @"";
                NMV2FunctionConstant *fc = [[NMV2FunctionConstant alloc] init];
                fc->_name = fcName;
                fc->_type = nm_v2_unmap_air_fc_type(fcs[i].type);
                fc->_index = fcs[i].index;
                fc->_required = (fcs[i].required != 0);
                if (fcName.length > 0) {
                    dict[fcName] = fc;
                }
            }
            if (fcs) nm_air_metallib_free_function_constants(fcs);
            _functionConstantsDictionary = [dict copy];
            _declaredFunctionConstantIndices = [indices copy];
            _hasFunctionConstantMetadata = YES;
            return;
        }
        // Pass D2 P2: Do not permanently cache transient query failure as empty metadata.
        _functionConstantsDictionary = @{};
        _declaredFunctionConstantIndices = nil;
        return;
#endif
        _functionConstantsDictionary = @{};
        _declaredFunctionConstantIndices = nil;
        _hasFunctionConstantMetadata = YES;
    }
}
- (void)_copyFunctionConstantMetadataFrom:(NMV2Function *)proto {
    if (!proto) return;
    [proto _ensureFunctionConstantMetadata];
    NSDictionary<NSString *, MTLFunctionConstant *> *dict = nil;
    NSSet<NSNumber *> *indices = nil;
    BOOL hasMeta = NO;
    NMV2_LOCK(proto) {
        dict = proto->_functionConstantsDictionary;
        indices = proto->_declaredFunctionConstantIndices;
        hasMeta = proto->_hasFunctionConstantMetadata;
    }
    NMV2_LOCK(self) {
        _functionConstantsDictionary = dict;
        _declaredFunctionConstantIndices = indices;
        _hasFunctionConstantMetadata = hasMeta;
    }
}
- (NSDictionary<NSString *, MTLFunctionConstant *> *)functionConstantsDictionary {
    [self _ensureFunctionConstantMetadata];
    NMV2_LOCK(self) {
        return _functionConstantsDictionary ?: @{};
    }
}
- (void)_ensureStitchReflection {
    NMV2_LOCK(self) {
        if (_stitchReflectionParsed) return;
        _stitchReflectionParsed = YES;
        if (_metallibData && _metallibData.length >= 88 && _name && _name.length > 0) {
            NSArray *args = nil;
            id ret = nil;
            nm_v2_parse_airr_function_reflection(_metallibData, _name, &args, &ret);
            _stitchArguments = args;
            _stitchReturnType = ret;
        }
    }
}
- (NSData *)bitcodeData { return _metallibData; }
- (NSUInteger)renderTargetArrayIndexType { return 0; }
- (NSArray *)arguments {
    [self _ensureStitchReflection];
    return _stitchArguments ?: @[];
}
- (NSArray *)bindings { return @[]; }
- (NSArray *)importedLibraries { return @[]; }
- (NSArray *)importedSymbols { return @[]; }
- (NSArray *)relocations { return @[]; }
- (void)setRelocations:(NSArray *)relocations { (void)relocations; }
- (NSString *)filePath { return nil; }
- (NSString *)unpackedFilePath { return nil; }
- (NSInteger)lineNumber { return 0; }
- (id)returnType {
    [self _ensureStitchReflection];
    return _stitchReturnType;
}
// Pipeline reflection arguments for this function, from its AIR argument metadata. Built once per
// function (inspection reads metadata only: no Mesa compile, no shader cache entry). Functions without
// AIR (stitched graphs, driver-internal stubs) report no arguments.
- (NSArray<NMV2Argument *> *)_airReflectionArguments {
    [self _ensureGlirCompiled:nil];
    NSData *mlData = nil;
    NSString *fnName = nil;
    MTLFunctionConstantValues *fcSnap = nil;
    NMV2_LOCK(self) {
        if (_hasAirReflectionArguments) return _airReflectionArguments ?: @[];
        mlData = _metallibData;
        fnName = _name;
        fcSnap = _constantValuesSnapshot;
    }
    NSArray<NMV2Argument *> *built = @[];
#if NM_V2_HAS_AIR_COMPILER
    if (mlData.length > 0 && fnName.length > 0) {
        std::vector<NmAirFuncConstValue> fcBuf;
        uint8_t fcHash[32]{};
        if (fcSnap && !nm_v2_extract_fc_values(self, fcSnap, fcBuf, fcHash, nullptr)) {
            fcBuf.clear();
        }
        NmAirInspectedReflection inspected{};
        const NmAirStatus st = nm_air_metallib_inspect_reflection(
            (const uint8_t *)mlData.bytes, mlData.length, fnName.UTF8String,
            fcBuf.empty() ? nullptr : fcBuf.data(), (uint32_t)fcBuf.size(), &inspected);
        if (st != NM_AIR_OK) {
            // Not cached: a later request retries (e.g. after an allocation failure).
            return @[];
        }
        built = NMV2ReflectionObjectBuilder(inspected).arguments();
        nm_air_free_inspected_reflection(&inspected);
    }
#else
    (void)mlData;
    (void)fnName;
    (void)fcSnap;
#endif
    NMV2_LOCK(self) {
        if (!_hasAirReflectionArguments) {
            _airReflectionArguments = built;
            _hasAirReflectionArguments = YES;
        }
        return _airReflectionArguments ?: @[];
    }
}
- (id)reflectionWithOptions:(MTLPipelineOption)options {
    (void)options;
    NMV2FunctionReflection *refl = [[NMV2FunctionReflection alloc] init];
    refl->_bindings = [self _airReflectionArguments];
    return refl;
}
- (id)reflectionWithOptions:(MTLPipelineOption)options binaryArchives:(NSArray *)binaryArchives {
    (void)binaryArchives;
    return [self reflectionWithOptions:options];
}

- (id<MTLFunction>)newFunctionWithPluginData:(id)pluginData bitcodeType:(uint8_t)bitcodeType {
    NSData *glir = nil;
    uint8_t baseBcType = 0u;
    id appleFn = nil;
    NMV2_LOCK(self) {
        glir = _glirData;
        baseBcType = _glirBitcodeType;
        appleFn = _appleFunction;
    }
    if (glir != nil) {
        NMV2Function *specialized = [[NMV2Function alloc] init];
        specialized->_device = _device;
        specialized->_parentLibrary = _parentLibrary;
        specialized->_name = [_name copy];
        specialized->_functionType = _functionType;
        specialized->_options = _options;
        specialized->_appleFunction = appleFn;
        specialized->_label = [_label copy];
        specialized->_glirData = glir;
        specialized->_glirPluginData = nm_v2_extract_contiguous_data(pluginData);
        specialized->_glirBitcodeType = bitcodeType ? bitcodeType : (baseBcType ? baseBcType : 1u);
        specialized->_glirCompiled = NO;
        if (![specialized _ensureGlirCompiled:nil]) {
            return nil;
        }
        return specialized;
    }
    if (pluginData != nil) {
        SEL sel = @selector(newFunctionWithPluginData:bitcodeType:);
        if (appleFn && [appleFn respondsToSelector:sel]) {
            id specialized = CFBridgingRelease(
                ((void *(*)(id, SEL, id, uint8_t))objc_msgSend)(appleFn, sel, pluginData, bitcodeType));
            id<MTLDevice> devObj = _device;
            SEL wrapSel = sel_registerName("_nmV2WrapAppleFunction:functionType:sourceName:");
            if (specialized && devObj && [devObj respondsToSelector:wrapSel]) {
                return ((id<MTLFunction> (*)(id, SEL, id, MTLFunctionType, const char *))objc_msgSend)(
                    devObj, wrapSel, specialized, _functionType, "newFunctionWithPluginData:bitcodeType:");
            }
        }
        nm_v2_oslog_err("newFunctionWithPluginData: unsupported non-nil pluginData for fn=%s bitcodeType=%u",
                        _name.UTF8String ?: "?", (unsigned)bitcodeType);
        return nil;
    }
    NMV2Function *clone = nm_v2_clone_compiled_function(self);
    if (clone) {
        clone->_label = [_label copy];
    }
    return clone;
}
- (id)reflectionWithOptions:(MTLPipelineOption)options pipelineLibrary:(id)pipelineLibrary {
    (void)pipelineLibrary;
    return [self reflectionWithOptions:options];
}
- (void)reflectionWithOptions:(MTLPipelineOption)options completionHandler:(void (^)(id reflection))completionHandler {
    if (!completionHandler) return;
    dispatch_async(nm_v2_async_compile_queue(), ^{
        completionHandler([self reflectionWithOptions:options]);
    });
}
- (id)debugInstrumentationData { return nil; }
- (const void *)bitCodeHash { return _bitCodeHash; }
- (void)dealloc {
#if NM_V2_HAS_AIR_COMPILER
    if (_hasAirCompiled && !_airCompiledOwner) {
        nm_air_shader_free(&_airCompiled);
    }
    _airCompiledOwner = nil;
    _hasAirCompiled = NO;
#endif
}
// Tier-2 argument buffer encoder creation from the function's AIR !air.struct_type_info metadata.
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex {
    if (bufferIndex > UINT32_MAX) return nil;
    NSData *mlData = nil;
    NSString *fnName = nil;
    MTLFunctionConstantValues *fcSnap = nil;
    id<MTLDevice> dev = nil;
    NMV2_LOCK(self) {
        mlData = _metallibData;
        fnName = _name;
        fcSnap = _constantValuesSnapshot;
        dev = _device;
    }
#if NM_V2_HAS_AIR_COMPILER
    if (mlData.length > 0 && fnName.length > 0) {
        std::vector<NmAirFuncConstValue> fcBuf;
        uint8_t fcHash[32]{};
        if (fcSnap && !nm_v2_extract_fc_values(self, fcSnap, fcBuf, fcHash, nullptr)) {
            fcBuf.clear();
        }
        NmAirInspectedArgBuf inspected{};
        const NmAirStatus st = nm_air_metallib_inspect_argument_buffer(
            (const uint8_t *)mlData.bytes, mlData.length, fnName.UTF8String,
            (uint32_t)bufferIndex,
            fcBuf.empty() ? nullptr : fcBuf.data(), (uint32_t)fcBuf.size(), &inspected);
        if (st != NM_AIR_OK || inspected.layout_count == 0u || !inspected.layouts) {
            nm_air_free_inspected_argument_buffer(&inspected);
            return nil;
        }
        auto table = std::make_shared<NMV2ArgBufTable>();
        table->layouts.reserve(inspected.layout_count);
        for (uint32_t i = 0u; i < inspected.layout_count; ++i) {
            const NmAirArgBufLayout &l = inspected.layouts[i];
            table->layouts.push_back(NMV2ArgBufLayoutEntry{
                l.encoded_length, l.alignment, l.slot_start, l.slot_count,
            });
        }
        table->slots.reserve(inspected.slot_count);
        for (uint32_t i = 0u; i < inspected.slot_count; ++i) {
            const NmAirArgBufSlot &s = inspected.slots[i];
            table->slots.push_back(NMV2ArgBufSlotEntry{
                s.argument_index, s.kind, s.byte_offset, s.byte_size, s.nested_layout,
            });
        }
        nm_air_free_inspected_argument_buffer(&inspected);
        return [NMV2ArgumentEncoder _encoderWithDevice:dev table:std::move(table) layoutIndex:0u];
    }
#else
    (void)mlData;
    (void)fnName;
    (void)fcSnap;
    (void)dev;
#endif
    return nil;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                                 reflection:(MTLAutoreleasedArgument *)reflection {
    id<MTLArgumentEncoder> enc = [self newArgumentEncoderWithBufferIndex:bufferIndex];
    if (reflection) {
        MTLArgument *found = nil;
        if (enc != nil) {
            for (NMV2Argument *arg in [self _airReflectionArguments]) {
                if (arg->_type == MTLArgumentTypeBuffer && arg->_index == bufferIndex) {
                    found = arg;
                    break;
                }
            }
        }
        *reflection = found;
    }
    return enc;
}
@end

static bool nm_v2_argdesc_type_size_align(MTLDataType dt,
                                          uint64_t &outSize,
                                          uint64_t &outAlign,
                                          uint32_t &outKind) {
    auto setHandle = [&](uint32_t kind) -> bool {
        outSize = 8ULL;
        outAlign = 8ULL;
        outKind = kind;
        return true;
    };
    uint64_t scalar = 0ULL, cols = 1ULL, rows = 1ULL;
    switch ((NSUInteger)dt) {
        case MTLDataTypePointer: return setHandle(kNMV2ArgBufBuffer);
        case MTLDataTypeTexture: return setHandle(kNMV2ArgBufTexture);
        case MTLDataTypeSampler: return setHandle(kNMV2ArgBufSampler);
        case 78:  // MTLDataTypeComputePipeline
        case 79:  // MTLDataTypeRenderPipeline
        case 80:  // MTLDataTypeIndirectCommandBuffer
        case 115: // MTLDataTypeVisibleFunctionTable
        case 116: // MTLDataTypeIntersectionFunctionTable
        case 117: // MTLDataTypePrimitiveAccelerationStructure
        case 118: // MTLDataTypeInstanceAccelerationStructure
        case 132: // MTLDataTypeDepthStencilState
            return setHandle(kNMV2ArgBufVft);
        case MTLDataTypeFloat:    scalar = 4; cols = 1; rows = 1; break;
        case MTLDataTypeFloat2:   scalar = 4; cols = 1; rows = 2; break;
        case MTLDataTypeFloat3:   scalar = 4; cols = 1; rows = 3; break;
        case MTLDataTypeFloat4:   scalar = 4; cols = 1; rows = 4; break;
        case MTLDataTypeFloat2x2: scalar = 4; cols = 2; rows = 2; break;
        case MTLDataTypeFloat2x3: scalar = 4; cols = 2; rows = 3; break;
        case MTLDataTypeFloat2x4: scalar = 4; cols = 2; rows = 4; break;
        case MTLDataTypeFloat3x2: scalar = 4; cols = 3; rows = 2; break;
        case MTLDataTypeFloat3x3: scalar = 4; cols = 3; rows = 3; break;
        case MTLDataTypeFloat3x4: scalar = 4; cols = 3; rows = 4; break;
        case MTLDataTypeFloat4x2: scalar = 4; cols = 4; rows = 2; break;
        case MTLDataTypeFloat4x3: scalar = 4; cols = 4; rows = 3; break;
        case MTLDataTypeFloat4x4: scalar = 4; cols = 4; rows = 4; break;
        case MTLDataTypeHalf:     scalar = 2; cols = 1; rows = 1; break;
        case MTLDataTypeHalf2:    scalar = 2; cols = 1; rows = 2; break;
        case MTLDataTypeHalf3:    scalar = 2; cols = 1; rows = 3; break;
        case MTLDataTypeHalf4:    scalar = 2; cols = 1; rows = 4; break;
        case MTLDataTypeHalf2x2:  scalar = 2; cols = 2; rows = 2; break;
        case MTLDataTypeHalf2x3:  scalar = 2; cols = 2; rows = 3; break;
        case MTLDataTypeHalf2x4:  scalar = 2; cols = 2; rows = 4; break;
        case MTLDataTypeHalf3x2:  scalar = 2; cols = 3; rows = 2; break;
        case MTLDataTypeHalf3x3:  scalar = 2; cols = 3; rows = 3; break;
        case MTLDataTypeHalf3x4:  scalar = 2; cols = 3; rows = 4; break;
        case MTLDataTypeHalf4x2:  scalar = 2; cols = 4; rows = 2; break;
        case MTLDataTypeHalf4x3:  scalar = 2; cols = 4; rows = 3; break;
        case MTLDataTypeHalf4x4:  scalar = 2; cols = 4; rows = 4; break;
        case 121: scalar = 2; cols = 1; rows = 1; break; // BFloat
        case 122: scalar = 2; cols = 1; rows = 2; break; // BFloat2
        case 123: scalar = 2; cols = 1; rows = 3; break; // BFloat3
        case 124: scalar = 2; cols = 1; rows = 4; break; // BFloat4
        case MTLDataTypeInt:
        case MTLDataTypeUInt:     scalar = 4; cols = 1; rows = 1; break;
        case MTLDataTypeInt2:
        case MTLDataTypeUInt2:    scalar = 4; cols = 1; rows = 2; break;
        case MTLDataTypeInt3:
        case MTLDataTypeUInt3:    scalar = 4; cols = 1; rows = 3; break;
        case MTLDataTypeInt4:
        case MTLDataTypeUInt4:    scalar = 4; cols = 1; rows = 4; break;
        case MTLDataTypeShort:
        case MTLDataTypeUShort:   scalar = 2; cols = 1; rows = 1; break;
        case MTLDataTypeShort2:
        case MTLDataTypeUShort2:  scalar = 2; cols = 1; rows = 2; break;
        case MTLDataTypeShort3:
        case MTLDataTypeUShort3:  scalar = 2; cols = 1; rows = 3; break;
        case MTLDataTypeShort4:
        case MTLDataTypeUShort4:  scalar = 2; cols = 1; rows = 4; break;
        case MTLDataTypeChar:
        case MTLDataTypeUChar:
        case MTLDataTypeBool:     scalar = 1; cols = 1; rows = 1; break;
        case MTLDataTypeChar2:
        case MTLDataTypeUChar2:
        case MTLDataTypeBool2:    scalar = 1; cols = 1; rows = 2; break;
        case MTLDataTypeChar3:
        case MTLDataTypeUChar3:
        case MTLDataTypeBool3:    scalar = 1; cols = 1; rows = 3; break;
        case MTLDataTypeChar4:
        case MTLDataTypeUChar4:
        case MTLDataTypeBool4:    scalar = 1; cols = 1; rows = 4; break;
        case 103: case 107:       scalar = 8; cols = 1; rows = 1; break; // Long / ULong
        case 104: case 108:       scalar = 8; cols = 1; rows = 2; break; // Long2 / ULong2
        case 105: case 109:       scalar = 8; cols = 1; rows = 3; break; // Long3 / ULong3
        case 106: case 110:       scalar = 8; cols = 1; rows = 4; break; // Long4 / ULong4
        default:
            return false;
    }
    const uint64_t vec = scalar * ((rows == 3ULL) ? 4ULL : rows);
    outSize = vec * cols;
    outAlign = vec;
    outKind = kNMV2ArgBufConstant;
    return true;
}

static uint32_t nm_v2_argbuf_kind_for_mtl_type(MTLDataType dt) {
    switch ((NSUInteger)dt) {
        case MTLDataTypePointer: return kNMV2ArgBufBuffer;
        case MTLDataTypeTexture: return kNMV2ArgBufTexture;
        case MTLDataTypeSampler: return kNMV2ArgBufSampler;
        case 78:  // ComputePipeline
        case 79:  // RenderPipeline
        case 80:  // IndirectCommandBuffer
        case 115: // VisibleFunctionTable
        case 116: // IntersectionFunctionTable
        case 117: // PrimitiveAccelerationStructure
        case 118: // InstanceAccelerationStructure
        case 132: // DepthStencilState
            return kNMV2ArgBufVft;
        default: return UINT32_MAX;
    }
}

static void nm_v2_argbuf_add_struct_slots(MTLStructType *st, uint64_t baseOff,
                                          std::shared_ptr<NMV2ArgBufTable> &table,
                                          uint64_t &maxEnd, uint64_t &maxAlign,
                                          bool &hasResource, int depth) {
    if (!st || depth > 16) return;
    for (MTLStructMember *pm in st.members) {
        if (!pm) continue;
        NMV2StructMember *m = [pm isKindOfClass:[NMV2StructMember class]] ? (NMV2StructMember *)pm : nil;
        const uint64_t off = baseOff + (uint64_t)pm.offset;
        const MTLDataType dt = pm.dataType;
        uint32_t kind = nm_v2_argbuf_kind_for_mtl_type(dt);
        const BOOL hasArg = m ? m->_hasArgumentIndex : YES;
        if (kind != UINT32_MAX) {
            if (!hasArg) continue;
            const uint32_t idx = (uint32_t)pm.argumentIndex;
            table->slots.push_back(NMV2ArgBufSlotEntry{idx, kind, (uint32_t)off, 8u, UINT32_MAX});
            if (off + 8u > maxEnd) maxEnd = off + 8u;
            if (maxAlign < 8u) maxAlign = 8u;
            hasResource = true;
            continue;
        }
        if (dt == MTLDataTypeStruct) {
            nm_v2_argbuf_add_struct_slots(pm.structType, off, table, maxEnd, maxAlign, hasResource, depth + 1);
            continue;
        }
        if (hasArg && dt != MTLDataTypeArray) {
            uint64_t csize = 0ULL, calign = 1ULL;
            uint32_t ckind = kNMV2ArgBufConstant;
            if (nm_v2_argdesc_type_size_align(dt, csize, calign, ckind) && ckind == kNMV2ArgBufConstant &&
                csize > 0ULL && csize <= UINT32_MAX && off + csize <= UINT32_MAX) {
                table->slots.push_back(NMV2ArgBufSlotEntry{
                    (uint32_t)pm.argumentIndex, kNMV2ArgBufConstant, (uint32_t)off, (uint32_t)csize, UINT32_MAX});
                if (off + csize > maxEnd) maxEnd = off + csize;
                if (calign > maxAlign) maxAlign = calign;
                hasResource = true;
            }
            continue;
        }
        if (dt == MTLDataTypeArray) {
            MTLArrayType *at = pm.arrayType;
            if (!at) continue;
            const NSUInteger count = std::min<NSUInteger>(at.arrayLength, 1024u);
            const NSUInteger stride = at.stride;
            const NSUInteger idxStride = at.argumentIndexStride ? at.argumentIndexStride : 1u;
            const MTLDataType et = at.elementType;
            const uint32_t ekind = nm_v2_argbuf_kind_for_mtl_type(et);
            if (ekind != UINT32_MAX) {
                if (!hasArg) continue;
                const uint32_t baseIdx = (uint32_t)pm.argumentIndex;
                for (NSUInteger i = 0; i < count; ++i) {
                    const uint64_t eoff = off + (uint64_t)i * (uint64_t)stride;
                    table->slots.push_back(NMV2ArgBufSlotEntry{
                        (uint32_t)(baseIdx + i * idxStride), ekind, (uint32_t)eoff, 8u, UINT32_MAX});
                    if (eoff + 8u > maxEnd) maxEnd = eoff + 8u;
                    if (maxAlign < 8u) maxAlign = 8u;
                    hasResource = true;
                }
            } else if (et == MTLDataTypeStruct && at.elementStructType) {
                for (NSUInteger i = 0; i < count; ++i) {
                    nm_v2_argbuf_add_struct_slots(at.elementStructType, off + (uint64_t)i * (uint64_t)stride,
                                                  table, maxEnd, maxAlign, hasResource, depth + 1);
                }
            } else if (hasArg) {
                uint64_t csize = 0ULL, calign = 1ULL;
                uint32_t ckind = kNMV2ArgBufConstant;
                if (nm_v2_argdesc_type_size_align(et, csize, calign, ckind) && ckind == kNMV2ArgBufConstant &&
                    csize > 0ULL && csize <= UINT32_MAX) {
                    const uint32_t baseIdx = (uint32_t)pm.argumentIndex;
                    for (NSUInteger i = 0; i < count; ++i) {
                        const uint64_t eoff = off + (uint64_t)i * (uint64_t)stride;
                        if (eoff + csize > UINT32_MAX) break;
                        table->slots.push_back(NMV2ArgBufSlotEntry{
                            (uint32_t)(baseIdx + i * idxStride), kNMV2ArgBufConstant,
                            (uint32_t)eoff, (uint32_t)csize, UINT32_MAX});
                        if (eoff + csize > maxEnd) maxEnd = eoff + csize;
                        if (calign > maxAlign) maxAlign = calign;
                        hasResource = true;
                    }
                }
            }
        }
    }
}

@implementation NMV2ArgumentEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLArgumentEncoder"; }

+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                             table:(std::shared_ptr<NMV2ArgBufTable>)table
                       layoutIndex:(uint32_t)layoutIndex {
    if (!table || layoutIndex >= table->layouts.size()) return nil;
    const NMV2ArgBufLayoutEntry &lay = table->layouts[layoutIndex];
    if (lay.slot_start > table->slots.size() ||
        lay.slot_count > table->slots.size() - lay.slot_start) {
        return nil;
    }
    NMV2ArgumentEncoder *enc = [[NMV2ArgumentEncoder alloc] init];
    if (!enc) return nil;
    enc->_device = device;
    enc->_table = std::move(table);
    enc->_layoutIndex = layoutIndex;
    enc->_encodedLength = (NSUInteger)lay.encoded_length;
    enc->_alignment = (NSUInteger)(lay.alignment ? lay.alignment : 1u);
    enc->_slotMap.reserve(lay.slot_count);
    for (uint32_t i = 0u; i < lay.slot_count; ++i) {
        const NMV2ArgBufSlotEntry &s = enc->_table->slots[lay.slot_start + i];
        enc->_slotMap[s.argument_index] = s;
    }
    return enc;
}

+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                       descriptors:(NSArray<MTLArgumentDescriptor *> *)arguments {
    if (!arguments || arguments.count == 0) return nil;
    auto table = std::make_shared<NMV2ArgBufTable>();
    uint64_t cursor = 0ULL;
    uint64_t maxAlign = 1ULL;
    bool inConstBlock = false;
    for (MTLArgumentDescriptor *d in arguments) {
        if (!d) return nil;
        uint64_t elemSize = 0ULL, natAlign = 1ULL;
        uint32_t kind = kNMV2ArgBufConstant;
        if (!nm_v2_argdesc_type_size_align(d.dataType, elemSize, natAlign, kind)) {
            return nil;
        }
        uint64_t align = natAlign;
        if (kind == kNMV2ArgBufConstant) {
            const uint64_t blkAlign = (uint64_t)d.constantBlockAlignment;
            if (blkAlign != 0ULL) {
                if (inConstBlock) return nil;
                if (blkAlign > align) align = blkAlign;
            }
            inConstBlock = true;
        } else {
            inConstBlock = false;
        }
        const uint64_t count = (d.arrayLength > 0) ? (uint64_t)d.arrayLength : 1ULL;
        const uint64_t mask = (align > 0ULL) ? (align - 1ULL) : 0ULL;
        if (cursor > UINT32_MAX - mask) return nil;
        const uint64_t offset = (cursor + mask) & ~mask;
        if (elemSize > 0ULL && count > (UINT32_MAX - offset) / elemSize) return nil;
        if ((uint64_t)d.index > UINT32_MAX - count) return nil;
        for (uint64_t k = 0ULL; k < count; ++k) {
            table->slots.push_back(NMV2ArgBufSlotEntry{
                (uint32_t)(d.index + k),
                kind,
                (uint32_t)(offset + k * elemSize),
                (uint32_t)elemSize,
                UINT32_MAX,
            });
        }
        cursor = offset + count * elemSize;
        if (natAlign > maxAlign) maxAlign = natAlign;
    }
    const uint64_t finMask = maxAlign - 1ULL;
    if (cursor > UINT32_MAX - finMask) return nil;
    const uint32_t encodedLen = (uint32_t)((cursor + finMask) & ~finMask);
    table->layouts.push_back(NMV2ArgBufLayoutEntry{
        encodedLen, (uint32_t)maxAlign, 0u, (uint32_t)table->slots.size(),
    });
    return [self _encoderWithDevice:device table:std::move(table) layoutIndex:0u];
}

+ (instancetype)_encoderWithDevice:(id<MTLDevice>)device
                     bufferBinding:(id<MTLBufferBinding>)binding {
    if (!binding) return nil;
    auto table = std::make_shared<NMV2ArgBufTable>();
    uint64_t maxEnd = 0ULL, maxAlign = 1ULL;
    bool hasResource = false;
    MTLStructType *bst = [binding bufferStructType];
    if (bst) {
        nm_v2_argbuf_add_struct_slots(bst, 0ULL, table, maxEnd, maxAlign, hasResource, 0);
    }
    const uint64_t bds = (uint64_t)[binding bufferDataSize];
    const uint64_t balign = (uint64_t)[binding bufferAlignment];
    uint64_t encodedLen = maxEnd;
    if (!hasResource) {
        uint64_t size = bds;
        uint32_t kind = kNMV2ArgBufConstant;
        if (size == 0ULL) {
            uint64_t s = 0ULL, a = 1ULL;
            uint32_t k = kNMV2ArgBufConstant;
            if (nm_v2_argdesc_type_size_align([binding bufferDataType], s, a, k)) {
                size = s;
                kind = k;
                if (a > maxAlign) maxAlign = a;
            }
        }
        if ([binding bufferPointerType] != nil && size <= 8ULL) {
            kind = kNMV2ArgBufBuffer;
            size = 8ULL;
        }
        if (size == 0ULL || size > UINT32_MAX) return nil;
        table->slots.clear();
        table->slots.push_back(NMV2ArgBufSlotEntry{0u, kind, 0u, (uint32_t)size, UINT32_MAX});
        encodedLen = size;
    }
    uint64_t align = std::max<uint64_t>(1ULL, std::max<uint64_t>(balign, maxAlign));
    if (bds > encodedLen) encodedLen = bds;
    const uint64_t mask = align - 1ULL;
    if (encodedLen > (uint64_t)UINT32_MAX - mask) return nil;
    const uint32_t enc = (uint32_t)((encodedLen + mask) & ~mask);
    table->layouts.push_back(NMV2ArgBufLayoutEntry{enc, (uint32_t)align, 0u, (uint32_t)table->slots.size()});
    if (nm_v2_config()->log_argenc) {
        const char *nm = [binding.name UTF8String];
        nm_v2_oslog_err("dbg-argenc binding=%s dt=%lu ds=%llu align=%llu struct=%lu slots=%zu enc=%u align=%llu res=%d",
                        nm ? nm : "?", (unsigned long)[binding bufferDataType],
                        (unsigned long long)bds, (unsigned long long)balign,
                        (unsigned long)bst.members.count, table->slots.size(), enc,
                        (unsigned long long)align, hasResource ? 1 : 0);
    }
    return [self _encoderWithDevice:device table:std::move(table) layoutIndex:0u];
}

- (id<MTLDevice>)device { return _device; }
- (NSUInteger)encodedLength { return _encodedLength; }
- (NSUInteger)alignment { return _alignment; }

- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer offset:(NSUInteger)offset {
    if (!argumentBuffer) {
        _argBuffer = nil;
        _argOffset = 0;
        _argBasePtr = nullptr;
        return;
    }
    if (![(id)argumentBuffer isKindOfClass:[NMV2Buffer class]]) {
        _argBuffer = nil;
        _argOffset = 0;
        _argBasePtr = nullptr;
        return;
    }
    NMV2Buffer *buf = (NMV2Buffer *)argumentBuffer;
    uint8_t *base = (uint8_t *)[buf contents];
    if (!base || offset > buf->_length || _encodedLength > buf->_length - offset) {
        if (nm_v2_config()->log_argenc) nm_v2_oslog_err("dbg-argenc setArgumentBuffer invalid len=%llu off=%llu enc=%llu base=%p",
            (unsigned long long)buf->_length, (unsigned long long)offset, (unsigned long long)_encodedLength, base);
        _argBuffer = nil;
        _argOffset = 0;
        _argBasePtr = nullptr;
        return;
    }
    _argBuffer = buf;
    _argOffset = offset;
    _argBasePtr = base + offset;
}

- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer
              startOffset:(NSUInteger)startOffset
             arrayElement:(NSUInteger)arrayElement {
    if (!argumentBuffer) {
        [self setArgumentBuffer:nil offset:0];
        return;
    }
    if (_encodedLength > 0 && arrayElement > (NSUIntegerMax - startOffset) / _encodedLength) {
        [self setArgumentBuffer:nil offset:0];
        return;
    }
    [self setArgumentBuffer:argumentBuffer offset:(startOffset + arrayElement * _encodedLength)];
}

- (void)_writeHandle:(uint64_t)word expectedKind:(uint32_t)kind atIndex:(NSUInteger)index {
    if (!_argBuffer || !_argBasePtr || index > UINT32_MAX) return;
    auto it = _slotMap.find((uint32_t)index);
    if (it == _slotMap.end()) {
        if (nm_v2_config()->log_argenc) nm_v2_oslog_err("dbg-argenc writeHandle missing index=%lu kind=%u enc=%llu slots=%zu",
            (unsigned long)index, kind, (unsigned long long)_encodedLength, _slotMap.size());
        return;
    }
    const NMV2ArgBufSlotEntry &s = it->second;
    if (s.kind != kind || s.byte_size != 8u) {
        if (nm_v2_config()->log_argenc) nm_v2_oslog_err("dbg-argenc writeHandle mismatch index=%lu kind=%u slotkind=%u size=%u",
            (unsigned long)index, kind, s.kind, s.byte_size);
        return;
    }
    if ((NSUInteger)s.byte_offset > _encodedLength || 8u > _encodedLength - (NSUInteger)s.byte_offset) return;
    memcpy(_argBasePtr + s.byte_offset, &word, sizeof(word));
    (void)[_argBuffer contents];
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!buffer) {
        [self _writeHandle:0ULL expectedKind:kNMV2ArgBufBuffer atIndex:index];
        return;
    }
    if (![(id)buffer isKindOfClass:[NMV2Buffer class]]) return;
    NMV2Buffer *nb = (NMV2Buffer *)buffer;
    if (offset > nb->_length) return;
    [self _writeHandle:(nb->_res.gpu_va + (uint64_t)offset) expectedKind:kNMV2ArgBufBuffer atIndex:index];
}

- (void)setBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers
           offsets:(const NSUInteger [__nonnull])offsets
         withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setBuffer:(buffers ? buffers[i] : nil)
                 offset:(offsets ? offsets[i] : 0)
                atIndex:(range.location + i)];
    }
}

- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (!texture) {
        [self _writeHandle:0ULL expectedKind:kNMV2ArgBufTexture atIndex:index];
        return;
    }
    if (![(id)texture isKindOfClass:[NMV2Texture class]]) return;
    const uint64_t rid = [(NMV2Texture *)texture gpuResourceID]._impl;
    [self _writeHandle:rid expectedKind:kNMV2ArgBufTexture atIndex:index];
}

- (void)setTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setTexture:(textures ? textures[i] : nil) atIndex:(range.location + i)];
    }
}

- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (!sampler) {
        [self _writeHandle:0ULL expectedKind:kNMV2ArgBufSampler atIndex:index];
        return;
    }
    if (![(id)sampler isKindOfClass:[NMV2SamplerState class]]) return;
    const uint64_t rid = [(NMV2SamplerState *)sampler gpuResourceID]._impl;
    [self _writeHandle:rid expectedKind:kNMV2ArgBufSampler atIndex:index];
}

- (void)setSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setSamplerState:(samplers ? samplers[i] : nil) atIndex:(range.location + i)];
    }
}

- (void *)constantDataAtIndex:(NSUInteger)index {
    if (!_argBuffer || !_argBasePtr || index > UINT32_MAX) return nullptr;
    auto it = _slotMap.find((uint32_t)index);
    if (it == _slotMap.end()) {
        if (nm_v2_config()->log_argenc) nm_v2_oslog_err("dbg-argenc constantData missing index=%lu enc=%llu slots=%zu",
            (unsigned long)index, (unsigned long long)_encodedLength, _slotMap.size());
        return nullptr;
    }
    const NMV2ArgBufSlotEntry &s = it->second;
    if (s.kind != kNMV2ArgBufConstant) {
        if (nm_v2_config()->log_argenc) nm_v2_oslog_err("dbg-argenc constantData kind mismatch index=%lu slotkind=%u", (unsigned long)index, s.kind);
        return nullptr;
    }
    if ((NSUInteger)s.byte_offset > _encodedLength ||
        (NSUInteger)s.byte_size > _encodedLength - (NSUInteger)s.byte_offset) {
        return nullptr;
    }
    (void)[_argBuffer contents];
    return _argBasePtr + s.byte_offset;
}

- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index {
    if (!_table || index > UINT32_MAX) return nil;
    auto it = _slotMap.find((uint32_t)index);
    if (it == _slotMap.end()) return nil;
    const NMV2ArgBufSlotEntry &s = it->second;
    if (s.nested_layout == UINT32_MAX || s.nested_layout >= _table->layouts.size()) return nil;
    return [NMV2ArgumentEncoder _encoderWithDevice:_device table:_table layoutIndex:s.nested_layout];
}

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline atIndex:(NSUInteger)index {
    (void)pipeline;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setRenderPipelineStates:(const id<MTLRenderPipelineState> __nullable [__nonnull])pipelines withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setRenderPipelineState:(pipelines ? pipelines[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)pipeline atIndex:(NSUInteger)index {
    (void)pipeline;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setComputePipelineStates:(const id<MTLComputePipelineState> __nullable [__nonnull])pipelines withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setComputePipelineState:(pipelines ? pipelines[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer atIndex:(NSUInteger)index {
    (void)indirectCommandBuffer;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setIndirectCommandBuffers:(const id<MTLIndirectCommandBuffer> __nullable [__nonnull])buffers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setIndirectCommandBuffer:(buffers ? buffers[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atIndex:(NSUInteger)index {
    (void)accelerationStructure;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)visibleFunctionTable atIndex:(NSUInteger)index {
    (void)visibleFunctionTable;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])visibleFunctionTables withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVisibleFunctionTable:(visibleFunctionTables ? visibleFunctionTables[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)visibleFunctionTable atBufferIndex:(NSUInteger)index {
    [self setVisibleFunctionTable:visibleFunctionTable atIndex:index];
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])visibleFunctionTables withBufferRange:(NSRange)range {
    [self setVisibleFunctionTables:visibleFunctionTables withRange:range];
}
- (void)setIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atIndex:(NSUInteger)index {
    (void)intersectionFunctionTable;
    [self _writeHandle:0ULL expectedKind:kNMV2ArgBufVft atIndex:index];
}
- (void)setIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setIntersectionFunctionTable:(intersectionFunctionTables ? intersectionFunctionTables[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)index {
    [self setIntersectionFunctionTable:intersectionFunctionTable atIndex:index];
}
- (void)setIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    [self setIntersectionFunctionTables:intersectionFunctionTables withRange:range];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState atIndex:(NSUInteger)index {
    static volatile uint32_t sSink = 0; (void)depthStencilState; sSink = (uint32_t)(index + 1u);
}
- (void)setDepthStencilStates:(const id<MTLDepthStencilState> __nullable [__nonnull])depthStencilStates withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)depthStencilStates; sSink = (uint32_t)(range.length + 2u);
}
@end

// A new NMV2Function with the compiled IR3 and reflection of `src`, for handing out a cached compile:
// callers may set label / specializedName / constant values on it without touching `src`. Every ivar
// except the lock and the label is copied; the compiled AIR shader is borrowed from `src` (kept alive
// through `_airCompiledOwner`) instead of duplicated.
NMV2_PRIVATE NMV2Function *nm_v2_clone_compiled_function(NMV2Function *src) {
    if (!src) return nil;
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = src->_device;
    fn->_parentLibrary = src->_parentLibrary;
    fn->_name = [src->_name copy];
    fn->_specializedName = [src->_specializedName copy];
    fn->_functionType = src->_functionType;
    fn->_options = src->_options;
    fn->_metallibData = src->_metallibData;
    fn->_dependentLibraries = src->_dependentLibraries;
    fn->_isStitched = src->_isStitched;
    fn->_stitchData = src->_stitchData;
    fn->_constantValuesSnapshot = src->_constantValuesSnapshot;
    NMV2_LOCK(src) {
        fn->_appleFunction = src->_appleFunction;
        fn->_glirData = src->_glirData;
        fn->_glirPluginData = src->_glirPluginData;
        fn->_pluginReturnData = src->_pluginReturnData;
        fn->_glirBitcodeType = src->_glirBitcodeType;
        fn->_glirCompiled = src->_glirCompiled;
        fn->_specializedBitcodeData = src->_specializedBitcodeData;
        fn->_functionConstantsDictionary = src->_functionConstantsDictionary;
        fn->_declaredFunctionConstantIndices = src->_declaredFunctionConstantIndices;
        fn->_hasFunctionConstantMetadata = src->_hasFunctionConstantMetadata;
        fn->_stitchReflectionParsed = src->_stitchReflectionParsed;
        fn->_stitchArguments = src->_stitchArguments;
        fn->_stitchReturnType = src->_stitchReturnType;
        fn->_airReflectionArguments = src->_airReflectionArguments;
        fn->_hasAirReflectionArguments = src->_hasAirReflectionArguments;
    }
    fn->_ir3Bytecode = src->_ir3Bytecode;
    fn->_immWordsData = src->_immWordsData;
    fn->_immConstOffsetVec4 = src->_immConstOffsetVec4;
    fn->_constsUboIdx = src->_constsUboIdx;
    fn->_constantDataOffset = src->_constantDataOffset;
    fn->_constantDataSize = src->_constantDataSize;
    fn->_constlenVec4s = src->_constlenVec4s;
    fn->_instrlenBlocks = src->_instrlenBlocks;
    fn->_fullRegs = src->_fullRegs;
    fn->_halfRegs = src->_halfRegs;
    fn->_branchstack = src->_branchstack;
    fn->_sharedSizeBytes = src->_sharedSizeBytes;
    fn->_pvtmemSizeBytes = src->_pvtmemSizeBytes;
    fn->_pvtmemPerWave = src->_pvtmemPerWave;
    fn->_vsDriverParamOffsetVec4 = src->_vsDriverParamOffsetVec4;
    fn->_vsDriverParamDwords = src->_vsDriverParamDwords;
    fn->_vsWritesPsize = src->_vsWritesPsize;
    fn->_vsClipMask = src->_vsClipMask;
    fn->_shaderFlags = src->_shaderFlags;
    fn->_csLocalIdRegid = src->_csLocalIdRegid;
    fn->_csWgidConstid = src->_csWgidConstid;
    fn->_csWgsizeConstid = src->_csWgsizeConstid;
    fn->_csNumWorkgroupsConstid = src->_csNumWorkgroupsConstid;
    fn->_csMaxWaves = src->_csMaxWaves;
    fn->_csMaxTotalThreads = src->_csMaxTotalThreads;
    fn->_csHasBarrier = src->_csHasBarrier;
    fn->_vpcStride = src->_vpcStride;
    fn->_posLoc = src->_posLoc;
    fn->_psizeLoc = src->_psizeLoc;
    fn->_numNonposVar = src->_numNonposVar;
    fn->_vsOutCount = src->_vsOutCount;
    fn->_vfdVertexRegid = src->_vfdVertexRegid;
    fn->_vfdInstanceRegid = src->_vfdInstanceRegid;
    fn->_psIjPerspPixelRegid = src->_psIjPerspPixelRegid;
    fn->_psOutputRegid = src->_psOutputRegid;
    fn->_psSysvalRegs = src->_psSysvalRegs;
    memcpy(fn->_fsMrtRegid, src->_fsMrtRegid, sizeof(fn->_fsMrtRegid));
    fn->_fsMrtHalfMask = src->_fsMrtHalfMask;
    fn->_fsOutputConstMask = src->_fsOutputConstMask;
    fn->_fsDepthRegid = src->_fsDepthRegid;
    fn->_fsSmaskOutRegid = src->_fsSmaskOutRegid;
    fn->_fsFragcoordCompmask = src->_fsFragcoordCompmask;
    fn->_fsFaceRegid = src->_fsFaceRegid;
    fn->_fsSampleIdRegid = src->_fsSampleIdRegid;
    fn->_fsSampleMaskInRegid = src->_fsSampleMaskInRegid;
    fn->_fsCoordXyRegid = src->_fsCoordXyRegid;
    fn->_fsCoordZwRegid = src->_fsCoordZwRegid;
    fn->_fsStencilrefRegid = src->_fsStencilrefRegid;
    memcpy(fn->_fsIjRegid, src->_fsIjRegid, sizeof(fn->_fsIjRegid));
    fn->_fsLinkFlags = src->_fsLinkFlags;
    memcpy(fn->_vsOutReg, src->_vsOutReg, sizeof(fn->_vsOutReg));
    memcpy(fn->_vsVpcDst, src->_vsVpcDst, sizeof(fn->_vsVpcDst));
    fn->_fsPrefetch = src->_fsPrefetch;
    memcpy(fn->_inlineSamplers, src->_inlineSamplers, sizeof(fn->_inlineSamplers));
    fn->_inlineSamplerCount = src->_inlineSamplerCount;
    fn->_uboSlotMask = src->_uboSlotMask;
    fn->_usedBufSlotMask = src->_usedBufSlotMask;
    fn->_rwBufSlotMask = src->_rwBufSlotMask;
    fn->_rwTexSlotMaskLo = src->_rwTexSlotMaskLo;
    fn->_rwTexSlotMaskHi = src->_rwTexSlotMaskHi;
    fn->_fbFetchMask = src->_fbFetchMask;
    fn->_subgroupSize = src->_subgroupSize;
    fn->_maxReflectedBindlessSlot = src->_maxReflectedBindlessSlot;
    memcpy(fn->_reflectedSlotMask, src->_reflectedSlotMask, sizeof(fn->_reflectedSlotMask));
    fn->_hasReflectedSlotMask = src->_hasReflectedSlotMask;
    fn->_usesArgbufSlots = src->_usesArgbufSlots;
    fn->_usesBufferVaTable = src->_usesBufferVaTable;
    fn->_usesCsMipViews = src->_usesCsMipViews;
    fn->_dynTgSlotCount = src->_dynTgSlotCount;
    memcpy(fn->_dynTgSlots, src->_dynTgSlots, sizeof(fn->_dynTgSlots));
    fn->_usesDescSet1 = src->_usesDescSet1;
    fn->_hasBindingReflection = src->_hasBindingReflection;
    memcpy(fn->_bitCodeHash, src->_bitCodeHash, 32);
    memcpy(fn->_fcHash, src->_fcHash, 32);
#if NM_V2_HAS_AIR_COMPILER
    if (src->_hasAirCompiled) {
        fn->_airCompiled = src->_airCompiled;
        fn->_hasAirCompiled = YES;
        fn->_airCompiledOwner = src->_airCompiledOwner ?: src;
    }
#endif
    fn->_stageSerial = src->_stageSerial;
    return fn;
}

[[maybe_unused]] static NSString *nm_v2_library_spec_cache_key(NSString *name, const uint8_t fcHash[32]) {
    if (name.length == 0) return nil;
    static const char kHex[] = "0123456789abcdef";
    char hex[65];
    for (int i = 0; i < 32; ++i) {
        hex[i * 2] = kHex[(fcHash[i] >> 4) & 0xFu];
        hex[i * 2 + 1] = kHex[fcHash[i] & 0xFu];
    }
    hex[64] = '\0';
    return [NSString stringWithFormat:@"%@\x1f%s", name, hex];
}

// Bound on compiled specializations a library keeps; the whole map is dropped when it is full.
static constexpr NSUInteger kNMV2LibraryMaxSpecializedCacheEntries = 512u;

NMV2_PRIVATE NSError *nm_make_library_error(MTLLibraryError code, NSString *msg) {
    nm_v2_note_error_once("library", (NSInteger)code, msg);
    return [NSError errorWithDomain:MTLLibraryErrorDomain
                               code:(NSInteger)code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"MTLLibrary error"}];
}

@implementation NMV2Library
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLLibrary"; }
// A fresh clone of the cached compile for `cacheKey`, or nil.
- (NMV2Function *)_newCachedSpecializedFunctionForKey:(NSString *)cacheKey {
    if (!cacheKey) return nil;
    NMV2Function *cached = nil;
    NMV2_LOCK_RAW(_specCacheLock) {
        cached = _specializedFuncCache[cacheKey];
        if (cached) {
            _diagSpecCacheHits += 1ULL;
        } else {
            _diagSpecCacheMisses += 1ULL;
        }
    }
    return cached ? nm_v2_clone_compiled_function(cached) : nil;
}
// Keep `fn` (a finished compile that is never handed out itself) for later clones.
- (void)_storeCachedSpecializedFunction:(NMV2Function *)fn forKey:(NSString *)cacheKey {
    if (!fn || !cacheKey || fn->_ir3Bytecode.length == 0) return;
    __attribute__((objc_precise_lifetime)) NSMutableDictionary *dropped = nil;
    NMV2_LOCK_RAW(_specCacheLock) {
        if (!_specializedFuncCache) _specializedFuncCache = [[NSMutableDictionary alloc] init];
        if (!_specializedFuncCache[cacheKey]) {
            if (_specializedFuncCache.count >= kNMV2LibraryMaxSpecializedCacheEntries) {
                dropped = _specializedFuncCache; // released after the lock is dropped
                _specializedFuncCache = [[NSMutableDictionary alloc] init];
            }
            static std::atomic<uint64_t> nextSerial{1};
            fn->_stageSerial = nextSerial.fetch_add(1, std::memory_order_relaxed);
            _specializedFuncCache[cacheKey] = fn;
        }
    }
}
- (id<MTLDevice>)device { return _device; }
- (MTLLibraryType)type { return _libraryType; }
- (NSString *)installName { return _installName; }
- (NSArray<NSString *> *)functionNames { return _functions.allKeys ?: @[]; }
- (NSArray<NSString *> *)externFunctionNames {
    if (_externFunctionNames.count > 0) return [_externFunctionNames copy];
    if (_appleLibrary && [_appleLibrary respondsToSelector:@selector(externFunctionNames)]) {
        NSArray<NSString *> *ext = ((NSArray<NSString *> *(*)(id, SEL))objc_msgSend)(
            _appleLibrary, @selector(externFunctionNames));
        if (ext) return ext;
    }
    return @[];
}
- (NSData *)bitcodeData { return _metallibData; }
- (BOOL)shaderValidationEnabled { return _shaderValidationEnabled; }
- (void)setShaderValidationEnabled:(BOOL)enabled { _shaderValidationEnabled = enabled; }
- (NSString *)overrideTriple { return _overrideTriple; }
- (void)setOverrideTriple:(NSString *)triple { _overrideTriple = [triple copy]; }
- (id)libraryIdentifier { return nil; }
- (id)reflectionForFunctionWithName:(NSString *)name {
    id appleLib = nil;
    NMV2_LOCK_RAW(_appleLibLock) {
        appleLib = _appleLibrary;
    }
    if (appleLib && name && [appleLib respondsToSelector:@selector(reflectionForFunctionWithName:)]) {
        return ((id (*)(id, SEL, NSString *))objc_msgSend)(
            appleLib, @selector(reflectionForFunctionWithName:), name);
    }
    return nil;
}
- (id<MTLFunction>)newExternFunctionWithName:(NSString *)name {
    return [self newFunctionWithName:name];
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)functionName {
    // Contract 7 strict honesty: NEVER fabricate dummy functions (#179.4).
    if (!functionName) return nil;
    NMV2Function *proto = _functions[functionName];
    if (!proto) return nil;
    if (proto->_ir3Bytecode.length > 0) return proto;
#if NM_V2_HAS_AIR_COMPILER
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = _device;
    fn->_parentLibrary = self;
    fn->_name = [proto->_name copy];
    fn->_functionType = proto->_functionType;
    fn->_metallibData = _metallibData;
    fn->_dependentLibraries = proto->_dependentLibraries;
    fn->_isStitched = proto->_isStitched;
    fn->_stitchData = proto->_stitchData;
    memcpy(fn->_bitCodeHash, proto->_bitCodeHash, 32);
    [fn _copyFunctionConstantMetadataFrom:proto];
    return fn;
#else
    return proto;
#endif
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)functionName
                        constantValues:(MTLFunctionConstantValues *)constantValues
                                 error:(NSError **)error {
    if (!functionName) {
        if (error) *error = nm_make_library_error(MTLLibraryErrorFunctionNotFound, @"functionName is nil");
        return nil;
    }
    NMV2Function *proto = _functions[functionName];
    if (!proto) {
        if (error) {
            *error = nm_make_library_error(
                MTLLibraryErrorFunctionNotFound,
                [NSString stringWithFormat:@"function '%@' not found in library", functionName]);
        }
        return nil;
    }
#if NM_V2_HAS_AIR_COMPILER
    NMV2DeviceState *st = nm_v2_state(_device);
    NMV2Function *fn = [[NMV2Function alloc] init];
    fn->_device = _device;
    fn->_parentLibrary = self;
    fn->_name = [proto->_name copy];
    fn->_functionType = proto->_functionType;
    fn->_metallibData = _metallibData;
    fn->_dependentLibraries = proto->_dependentLibraries;
    fn->_isStitched = proto->_isStitched;
    fn->_stitchData = proto->_stitchData;
    fn->_constantValuesSnapshot = constantValues ? [constantValues copy] : nil;
    memcpy(fn->_bitCodeHash, proto->_bitCodeHash, 32);
    [fn _copyFunctionConstantMetadataFrom:proto];

    // Stage B Run #8 (#385.1): Visible, intersection, and stitched functions are NOT standalone
    // GPU entry points — validate & snapshot their function constants + fcHash for later inlining
    // via MTLLinkedFunctions / MTLStitchedLibraryDescriptor without invoking standalone IR3 compile!
    if (fn->_isStitched ||
        fn->_functionType == MTLFunctionTypeVisible ||
        fn->_functionType == MTLFunctionTypeIntersection) {
        if (fn->_metallibData && fn->_metallibData.length > 0 && fn->_constantValuesSnapshot) {
            std::vector<NmAirFuncConstValue> fcBuf;
            if (!nm_v2_extract_fc_values(fn, fn->_constantValuesSnapshot, fcBuf, fn->_fcHash, error)) {
                return nil;
            }
        }
        return fn;
    }

    // Entry points (Vertex/Fragment/Kernel): reuse this library's earlier compile of the same function
    // with the same constant values (clients such as RenderBox ask again for every pipeline they build)
    // instead of reloading it from the disk cache or recompiling it.
    NSString *specCacheKey = nil;
    if (fn->_metallibData.length > 0) {
        std::vector<NmAirFuncConstValue> probeFc;
        uint8_t probeFcHash[32]{};
        if (!nm_v2_extract_fc_values(fn, fn->_constantValuesSnapshot, probeFc, probeFcHash, error)) {
            return nil;
        }
        specCacheKey = nm_v2_library_spec_cache_key(fn->_name, probeFcHash);
        NMV2Function *cachedClone = [self _newCachedSpecializedFunctionForKey:specCacheKey];
        if (cachedClone) {
            cachedClone->_constantValuesSnapshot = fn->_constantValuesSnapshot;
            return cachedClone;
        }
    }

    // Allow clean deferral when the shader references linked/visible callees
    // (NM_AIR_ERR_MISSING_LINKED_FUNCTION) that will be supplied at
    // newRenderPipelineStateWithDescriptor: / newComputePipelineStateWithDescriptor: time!
    BOOL deferred = NO;
    if (!nm_v2_compile_air_function_ex(st, fn, constantValues, nil, YES, NO, &deferred, error)) {
        return nil;
    }
    if (!deferred && specCacheKey && fn->_hasAirCompiled && fn->_ir3Bytecode.length > 0) {
        // The cache keeps `fn`; the caller gets a clone it may label or rename freely.
        [self _storeCachedSpecializedFunction:fn forKey:specCacheKey];
        if (NMV2Function *clone = nm_v2_clone_compiled_function(fn)) return clone;
    }
    return fn;
#else
    (void)constantValues;
    if (error) {
        *error = nm_make_library_error(MTLLibraryErrorUnsupported,
                                       @"MTLFunctionConstantValues specialization requires cpp/air-to-nir");
    }
    return nil;
#endif
}
- (void)newFunctionWithName:(NSString *)name
             constantValues:(MTLFunctionConstantValues *)constantValues
          completionHandler:(void (^)(id<MTLFunction> __nullable function, NSError * __nullable error))completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLFunction> fn = constantValues
            ? [self newFunctionWithName:name constantValues:constantValues error:&err]
            : [self newFunctionWithName:name];
        if (!fn && !err) {
            err = nm_make_library_error(
                MTLLibraryErrorFunctionNotFound,
                [NSString stringWithFormat:@"function '%@' not found", name ?: @""]);
        }
        if (completionHandler) completionHandler(fn, err);
    });
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
                        constantValues:(MTLFunctionConstantValues *)constantValues
                       pipelineLibrary:(id)pipelineLibrary
                                 error:(NSError **)error {
    (void)pipelineLibrary;
    if (constantValues) {
        return [self newFunctionWithName:name constantValues:constantValues error:error];
    }
    id<MTLFunction> fn = [self newFunctionWithName:name];
    if (!fn && error) {
        *error = nm_make_library_error(
            MTLLibraryErrorFunctionNotFound,
            [NSString stringWithFormat:@"function '%@' not found", name ?: @""]);
    }
    return fn;
}
- (void)newFunctionWithName:(NSString *)name
             constantValues:(MTLFunctionConstantValues *)constantValues
            pipelineLibrary:(id)pipelineLibrary
          completionHandler:(void (^)(id<MTLFunction> __nullable function, NSError * __nullable error))completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLFunction> fn = [self newFunctionWithName:name
                                        constantValues:constantValues
                                       pipelineLibrary:pipelineLibrary
                                                 error:&err];
        if (completionHandler) completionHandler(fn, err);
    });
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
                        constantValues:(MTLFunctionConstantValues *)constantValues
                         functionCache:(id)functionCache
                                 error:(NSError **)error {
    (void)functionCache;
    return [self newFunctionWithName:name constantValues:constantValues pipelineLibrary:nil error:error];
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                                       error:(NSError **)error {
    if (!descriptor || !descriptor.name) {
        if (error) {
            *error = nm_make_library_error(MTLLibraryErrorFunctionNotFound,
                                           @"MTLFunctionDescriptor missing name");
        }
        return nil;
    }
    id<MTLFunction> fn = nil;
    if (descriptor.constantValues) {
        fn = [self newFunctionWithName:descriptor.name
                        constantValues:descriptor.constantValues
                                 error:error];
    } else {
        fn = [self newFunctionWithName:descriptor.name];
        if (!fn && error) {
            *error = nm_make_library_error(
                MTLLibraryErrorFunctionNotFound,
                [NSString stringWithFormat:@"function '%@' not found", descriptor.name]);
        }
    }
    if (fn && [fn isKindOfClass:[NMV2Function class]]) {
        NMV2Function *nvFn = (NMV2Function *)fn;
        nvFn->_options = descriptor.options;
        if (descriptor.specializedName && descriptor.specializedName.length > 0) {
            nvFn->_specializedName = [descriptor.specializedName copy];
        }
    }
    return fn;
}
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                completionHandler:(void (^)(id<MTLFunction> __nullable function, NSError * __nullable error))completionHandler {
    nm_v2_dispatch_async_compile(^{
        NSError *err = nil;
        id<MTLFunction> fn = [self newFunctionWithDescriptor:descriptor error:&err];
        if (completionHandler) completionHandler(fn, err);
    });
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                          destinationArchive:(id)archive
                                       error:(NSError **)error {
    (void)archive;
    return [self newFunctionWithDescriptor:descriptor error:error];
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error {
    if (!url || !_metallibData) {
        if (error) *error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"serializeToURL: missing URL or metallib data");
        return NO;
    }
    return [_metallibData writeToURL:url options:NSDataWritingAtomic error:error];
}
// No ray tracing (supportsRaytracing == NO): no intersection functions.
- (id<MTLFunction>)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)descriptor
                                                   error:(NSError **)error {
    (void)descriptor;
    if (error) {
        *error = nm_make_library_error(MTLLibraryErrorUnsupported, @"intersection functions are unsupported");
    }
    return nil;
}
- (void)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)descriptor
                            completionHandler:(void (^)(id<MTLFunction> function, NSError *error))completionHandler {
    if (!completionHandler) return;
    dispatch_async(nm_v2_async_compile_queue(), ^{
        NSError *err = nil;
        id<MTLFunction> fn = [self newIntersectionFunctionWithDescriptor:descriptor error:&err];
        completionHandler(fn, err);
    });
}
@end

@implementation NMV2DynamicLibrary
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLDynamicLibrary"; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)installName { return _installName; }
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error {
    NSData *metallib = _library ? _library->_metallibData : nil;
    if (!url || metallib.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:MTLDynamicLibraryDomain
                                         code:MTLDynamicLibraryErrorInvalidFile
                                     userInfo:@{NSLocalizedDescriptionKey: @"dynamic library has no metallib data"}];
        }
        return NO;
    }
    return [metallib writeToURL:url options:NSDataWritingAtomic error:error];
}
@end

// Record what a source library was compiled with: its type and install name, and the dynamic libraries
// it links against (handed to every function so they are linked when it is compiled).
NMV2_PRIVATE void nm_v2_library_adopt_compile_options(NMV2Library *lib, MTLCompileOptions *options) {
    if (!lib || !options) return;
    lib->_libraryType = options.libraryType;
    lib->_installName = options.installName.length > 0 ? [options.installName copy] : nil;
    lib->_dependentLibraries = options.libraries.count > 0 ? [options.libraries copy] : nil;
    for (NMV2Function *proto in lib->_functions.allValues) {
        proto->_dependentLibraries = lib->_dependentLibraries;
    }
}

@implementation NMV2FunctionHandle
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLFunctionHandle"; }
- (id<MTLDevice>)device { return _device; }
- (MTLFunctionType)functionType { return _functionType; }
- (NSString *)name { return _name; }
- (MTLResourceID)gpuResourceID { return MTLResourceID{_globalTraceObjectID}; }
@end

NMV2_PRIVATE NMV2VisibleFunctionTable *nm_v2_new_visible_function_table(id<MTLDevice> device,
                                                                  MTLVisibleFunctionTableDescriptor *descriptor) {
    if (!descriptor) return nil;
    NMV2VisibleFunctionTable *vft = [[NMV2VisibleFunctionTable alloc] init];
    vft->_device = device;
    vft->_functionCount = descriptor.functionCount;
    vft->_entries = [[NSMutableArray alloc] initWithCapacity:descriptor.functionCount];
    for (NSUInteger i = 0; i < descriptor.functionCount; ++i) {
        [vft->_entries addObject:[NSNull null]];
    }
    return vft;
}

@implementation NMV2VisibleFunctionTable
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalVisibleFunctionTable"; }
- (id<MTLDevice>)device { return _device; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (MTLResourceOptions)resourceOptions { return MTLResourceStorageModeShared; }
- (MTLResourceOptions)unfilteredResourceOptions { return MTLResourceStorageModeShared; }
- (NSUInteger)protectionOptions { return 0; }
- (uint64_t)allocationID { return _globalTraceObjectID; }
- (MTLResourceID)gpuResourceID { return MTLResourceID{_globalTraceObjectID}; }
- (NSUInteger)allocatedSize { return _functionCount * 8u; }
- (void)setFunction:(id<MTLFunctionHandle>)function atIndex:(NSUInteger)index {
    if (index >= _functionCount || !_entries) return;
    _entries[index] = function ? (id)function : (id)[NSNull null];
}
- (void)setFunctions:(const id<MTLFunctionHandle> __nullable [__nonnull])functions
           withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setFunction:(functions ? functions[i] : nil) atIndex:(range.location + i)];
    }
}
@end

@implementation NMV2ComputePipelineState
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLComputePipelineState"; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxTotalThreadsPerThreadgroup {
    const NSUInteger physWidth = _threadsizeMode ? 128u : 64u;
    NSUInteger cap = 1024u;
    if (_hasBarrier) {
        if (_maxWaves > 0u) {
            const NSUInteger waveCap = (NSUInteger)_maxWaves * physWidth;
            cap = (waveCap < 1024u) ? ((waveCap >= 64u) ? waveCap : 64u) : 1024u;
        } else {
            // Unknown compiler occupancy for a barrier-using kernel: stay conservative instead of
            // advertising 1024 threads, which can deadlock an A740 SP wave slot barrier.
            cap = 256u;
        }
    }
    if (_maxTotalThreads > 0u && _maxTotalThreads < cap) {
        cap = (NSUInteger)_maxTotalThreads;
    }
    const NSUInteger width = [self threadExecutionWidth];
    if (width > 1u && cap >= width) {
        cap = (cap / width) * width;
    }
    return cap;
}
- (NSUInteger)threadExecutionWidth {
    if (_subgroupSize == 32u) return 32u;
    return _threadsizeMode ? 128u : 64u;
}
- (NSUInteger)staticThreadgroupMemoryLength { return _sharedSizeBytes; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
- (MTLShaderValidation)shaderValidation { return MTLShaderValidationDefault; }
- (NSInteger)shaderValidationState { return 0; }
- (NSInteger)textureWriteRoundingMode { return 0; }
- (NSUInteger)allocatedSize { return (NSUInteger)_shaderRes.size_bytes; }
- (uint64_t)uniqueIdentifier { return _shaderRes.token_id ? _shaderRes.token_id : _globalTraceObjectID; }
- (uint64_t)gpuHandle { return _shaderRes.gpu_va; }
- (uint64_t)gpuAddress { return _shaderRes.gpu_va; }
- (MTLResourceID)gpuResourceID { return MTLResourceID{_shaderRes.gpu_va}; }
- (NSUInteger)resourceIndex { return 0; }
- (id)reflection {
    NMV2ComputePipelineReflection *refl = [[NMV2ComputePipelineReflection alloc] init];
    refl->_arguments = _function ? [_function _airReflectionArguments] : @[];
    refl->_pluginReturnData = _function ? [_function _pluginReturnDataLocked] : nil;
    return refl;
}
- (id)debugInstrumentationData { return nil; }
- (id<MTLFunctionHandle>)functionHandleWithBinaryFunction:(id<MTLFunction>)function {
    return [self functionHandleWithFunction:function];
}
- (id<MTLFunctionHandle>)functionHandleWithName:(NSString *)name {
    if (!name) return nil;
    if (_function && (([_function name] && [[_function name] isEqualToString:name]) ||
                      (_function->_name && [_function->_name isEqualToString:name]))) {
        return [self functionHandleWithFunction:_function];
    }
    for (NMV2Function *lf in _linkedFunctions) {
        if (([lf name] && [[lf name] isEqualToString:name]) ||
            (lf->_name && [lf->_name isEqualToString:name])) {
            return [self functionHandleWithFunction:lf];
        }
    }
    return nil;
}
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function {
    if (![function isKindOfClass:[NMV2Function class]]) return nil;
    NMV2Function *fn = (NMV2Function *)function;
    NSString *fnSym = [fn name];
    BOOL match = (fn == _function) ||
        (_function && fnSym && [_function name] && [fnSym isEqualToString:[_function name]]) ||
        (fn->_name && _function && [fn->_name isEqualToString:_function->_name]);
    if (!match) {
        for (NMV2Function *lf in _linkedFunctions) {
            if (lf == fn ||
                (fnSym && [lf name] && [fnSym isEqualToString:[lf name]]) ||
                (lf->_name && fn->_name && [lf->_name isEqualToString:fn->_name])) {
                match = YES;
                break;
            }
        }
    }
    if (!match) return nil;
    NMV2FunctionHandle *h = [[NMV2FunctionHandle alloc] init];
    h->_device = _device;
    h->_function = fn;
    h->_functionType = fn->_functionType;
    h->_name = [fnSym copy];
    return h;
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor {
    return nm_v2_new_visible_function_table(_device, descriptor);
}
- (NMV2ComputePipelineState *)_specializedPipelineForThreadsPerThreadgroup:(MTLSize)tpg {
    if (_isTpgSpecialized || _pvtmemSizePerItem == 0u || !_hasAirCompiled || !_function) {
        return self;
    }
    static const bool sDisableTpgSpec = []() {
        const char *e = getenv("NATIVE_METAL_DISABLE_CS_TPG_SPEC");
        return e && e[0] != '\0' && e[0] != '0';
    }();
    if (sDisableTpgSpec) return self;
    const NSUInteger w = tpg.width, h = tpg.height, d = tpg.depth;
    if (w == 0 || h == 0 || d == 0 || w > 1024 || h > 1024 || d > 1024 || (w * h * d) > 1024) {
        return self;
    }
    const uint64_t keyVal = ((uint64_t)w) | ((uint64_t)h << 16) | ((uint64_t)d << 32);
    NSNumber *key = @(keyVal);
    NMV2_LOCK(self) {
        id cached = _tpgSpecCache[key];
        if (cached) {
            return [cached isKindOfClass:[NMV2ComputePipelineState class]]
                ? (NMV2ComputePipelineState *)cached
                : self;
        }
        if (_tpgSpecCache.count >= 4u) {
            return self;
        }
    }
    id<MTLDevice> dev = _device;
    if (!dev) return self;
    const uint32_t ls[3] = {(uint32_t)w, (uint32_t)h, (uint32_t)d};
    NSError *specErr = nil;
    id<MTLComputePipelineState> specPso =
        [(NMV2DeviceMethods *)dev _newComputePipelineStateWithFunction:_function
                                                       linkedFunctions:_linkedFunctionsDescriptor
                                                    preloadedLibraries:_preloadedLibraries
                                                                 label:_label
                                                     localSizeOverride:ls
                                                              specOpts:nullptr
                                                                 error:&specErr];
    NMV2ComputePipelineState *result =
        [specPso isKindOfClass:[NMV2ComputePipelineState class]]
            ? (NMV2ComputePipelineState *)specPso
            : nil;
    NMV2_LOCK(self) {
        if (!_tpgSpecCache) {
            _tpgSpecCache = [[NSMutableDictionary alloc] initWithCapacity:4];
        }
        if (result) {
            _tpgSpecCache[key] = result;
        } else {
            _tpgSpecCache[key] = [NSNull null];
        }
    }
    if (result) {
        const char *fnName = (_function && _function->_name) ? _function->_name.UTF8String : "<unnamed>";
        nm_v2_diag_logf("CS-TPG-SPEC fn=%s tpg=(%lu,%lu,%lu) regs=%u->%u pvt=%u->%u instr=%u->%u thr=%u->%u",
                        fnName, (unsigned long)w, (unsigned long)h, (unsigned long)d,
                        _fullRegs, result->_fullRegs,
                        _pvtmemSizePerItem, result->_pvtmemSizePerItem,
                        _instrlenBlocks, result->_instrlenBlocks,
                        _threadsizeMode, result->_threadsizeMode);
        return result;
    }
    return self;
}
- (NMV2ComputePipelineState *)_specializedVariantWithCubicMask:(uint32_t)cubicMask
                                                     xrMasks:(const NMV2XRMasks &)xr
                                               requiredThreads:(uint32_t)reqThreads {
    if (!_hasAirCompiled || !_function) return nil;
    NSString *key = [NSString stringWithFormat:@"c%x:b%llx:w%llx:s%llx:t%u", cubicMask,
        (unsigned long long)xr.packed, (unsigned long long)xr.words, (unsigned long long)xr.srgb, reqThreads];
    NMV2_LOCK(self) {
        id cached = _variantSpecCache[key];
        if (cached) {
            return [cached isKindOfClass:[NMV2ComputePipelineState class]]
                ? (NMV2ComputePipelineState *)cached
                : nil;
        }
        // A full local cache must not turn a valid XR binding into an error.
        // The device cache can still serve the variant.
    }
    id<MTLDevice> dev = _device;
    if (!dev) return nil;
    NmV2AirSpecOpts opts{};
    opts.cubicSamplerMask = cubicMask;
    opts.bgr10XrTextureMask = xr.packed;
    opts.bgra10XrTextureMask = xr.words;
    opts.xrSrgbTextureMask = xr.srgb;
    opts.csRequiredThreads = reqThreads ? reqThreads : _csRequiredThreads;
#if NM_V2_HAS_AIR_COMPILER
    if (_hasStageIn) {
        opts.stageInput = &_stageInLayout;
    }
#endif
    NSError *specErr = nil;
    id<MTLComputePipelineState> specPso =
        [(NMV2DeviceMethods *)dev _newComputePipelineStateWithFunction:_function
                                                       linkedFunctions:_linkedFunctionsDescriptor
                                                    preloadedLibraries:_preloadedLibraries
                                                                 label:_label
                                                     localSizeOverride:nullptr
                                                              specOpts:&opts
                                                                 error:&specErr];
    NMV2ComputePipelineState *result =
        [specPso isKindOfClass:[NMV2ComputePipelineState class]]
            ? (NMV2ComputePipelineState *)specPso
            : nil;
    NMV2_LOCK(self) {
        if (!_variantSpecCache) {
            _variantSpecCache = [[NSMutableDictionary alloc] initWithCapacity:4];
        }
        if (_variantSpecCache.count < 16u && result) _variantSpecCache[key] = result;
    }
    return result;
}
- (void)dealloc {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _shaderRes.token_id != 0) {
        nm_v2_resource_destroy(dev, _shaderRes.token_id, _shaderRes.token_generation,
                               _shaderRes.token_kind, _shaderRes.token_flags);
        _shaderRes.token_id = 0;
    }
    _shaderSlab = nil;
}
- (MTLSize)requiredThreadsPerThreadgroup { return MTLSizeMake(0, 0, 0); }
#if defined(__MAC_27_0)
- (MTLForwardProgressUsage)forwardProgressUsage { return (MTLForwardProgressUsage)0; }
#else
- (NSUInteger)forwardProgressUsage { return 0; }
#endif
- (id<MTLIntersectionFunctionTable>)newIntersectionFunctionTableWithDescriptor:
    (MTLIntersectionFunctionTableDescriptor *)descriptor {
    (void)descriptor;
    return nil;
}
// Binary functions cannot be linked into an existing pipeline (supportsFunctionPointers == NO).
- (id<MTLComputePipelineState>)newComputePipelineStateWithAdditionalBinaryFunctions:(NSArray<id<MTLFunction>> *)functions
                                                                              error:(NSError **)error {
    (void)functions;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"binary function linking is unsupported");
    return nil;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithBinaryFunctions:(NSArray<id<MTLFunction>> *)functions
                                                                    error:(NSError **)error {
    (void)functions;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"binary function linking is unsupported");
    return nil;
}
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)imageblockDimensions {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(imageblockDimensions.width + 3u); return 0;
}
- (NSUInteger)recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    static volatile uint32_t sSink = 0; sSink = (uint32_t)(threadsPerThreadgroup.width + 4u); return 0;
}
@end

@implementation NMV2RenderPipelineState
+ (const char *)nmV2ReferenceIOGPUClassName { return "_MTLRenderPipelineState"; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return 1024; }
- (BOOL)threadgroupSizeMatchesTileSize { return NO; }
- (NSUInteger)imageblockSampleLength { return 0; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)imageblockDimensions {
    (void)imageblockDimensions;
    return 0;
}
- (BOOL)supportIndirectCommandBuffers { return NO; }
- (MTLShaderValidation)shaderValidation { return MTLShaderValidationDefault; }
- (NSInteger)shaderValidationState { return 0; }
- (NSInteger)textureWriteRoundingMode { return 0; }
- (NSUInteger)allocatedSize { return (NSUInteger)(_vsRes.size_bytes + _fsRes.size_bytes); }
- (uint64_t)uniqueIdentifier { return _vsRes.token_id ? _vsRes.token_id : _globalTraceObjectID; }
- (uint64_t)gpuHandle { return _vsRes.gpu_va; }
- (uint64_t)gpuAddress { return _vsRes.gpu_va; }
- (MTLResourceID)gpuResourceID { return MTLResourceID{_vsRes.gpu_va}; }
- (NSUInteger)resourceIndex { return 0; }
- (id)reflection {
    NMV2RenderPipelineReflection *refl = [[NMV2RenderPipelineReflection alloc] init];
    refl->_vertexArguments = _vertexFunction ? [_vertexFunction _airReflectionArguments] : @[];
    refl->_fragmentArguments = _fragmentFunction ? [_fragmentFunction _airReflectionArguments] : @[];
    refl->_vertexPluginReturnData = _vertexFunction ? [_vertexFunction _pluginReturnDataLocked] : nil;
    refl->_fragmentPluginReturnData = _fragmentFunction ? [_fragmentFunction _pluginReturnDataLocked] : nil;
    return refl;
}
- (BOOL)usesMeshShaderEmulation { return NO; }
- (id)vertexDebugInstrumentationData { return nil; }
- (id)fragmentDebugInstrumentationData { return nil; }
- (id<MTLFunctionHandle>)vertexFunctionHandleWithFunction:(id<MTLFunction>)function {
    return [self functionHandleWithFunction:function stage:MTLRenderStageVertex];
}
- (id<MTLFunctionHandle>)fragmentFunctionHandleWithFunction:(id<MTLFunction>)function {
    return [self functionHandleWithFunction:function stage:MTLRenderStageFragment];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromVertexStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor {
    return [self newVisibleFunctionTableWithDescriptor:descriptor stage:MTLRenderStageVertex];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromFragmentStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor {
    return [self newVisibleFunctionTableWithDescriptor:descriptor stage:MTLRenderStageFragment];
}
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function
                                              stage:(MTLRenderStages)stage {
    if (![function isKindOfClass:[NMV2Function class]]) return nil;
    NMV2Function *fn = (NMV2Function *)function;
    NSString *fnSym = [fn name];
    NSArray<NMV2Function *> *list =
        (stage == MTLRenderStageVertex) ? _vertexLinkedFunctions : _fragmentLinkedFunctions;
    NMV2Function *primary = (stage == MTLRenderStageVertex) ? _vertexFunction : _fragmentFunction;
    BOOL match = (fn == primary) ||
        (primary && fnSym && [primary name] && [fnSym isEqualToString:[primary name]]) ||
        (fn->_name && primary && [fn->_name isEqualToString:primary->_name]);
    if (!match) {
        for (NMV2Function *lf in list) {
            if (lf == fn ||
                (fnSym && [lf name] && [fnSym isEqualToString:[lf name]]) ||
                (lf->_name && fn->_name && [lf->_name isEqualToString:fn->_name])) {
                match = YES;
                break;
            }
        }
    }
    if (!match) return nil;
    NMV2FunctionHandle *h = [[NMV2FunctionHandle alloc] init];
    h->_device = _device;
    h->_function = fn;
    h->_functionType = fn->_functionType;
    h->_name = [fnSym copy];
    return h;
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
                                                               stage:(MTLRenderStages)stage {
    (void)stage;
    return nm_v2_new_visible_function_table(_device, descriptor);
}
- (void)dealloc {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev) {
        if (_vsRes.token_id != 0) {
            nm_v2_resource_destroy(dev, _vsRes.token_id, _vsRes.token_generation,
                                   _vsRes.token_kind, _vsRes.token_flags);
            _vsRes.token_id = 0;
        }
        if (_fsRes.token_id != 0) {
            nm_v2_resource_destroy(dev, _fsRes.token_id, _fsRes.token_generation,
                                   _fsRes.token_kind, _fsRes.token_flags);
            _fsRes.token_id = 0;
        }
    }
    _vsShaderSlab = nil;
    _fsShaderSlab = nil;
}
// No tile, object or mesh shaders.
- (MTLSize)requiredThreadsPerTileThreadgroup { return MTLSizeMake(0, 0, 0); }
- (MTLSize)requiredThreadsPerObjectThreadgroup { return MTLSizeMake(0, 0, 0); }
- (MTLSize)requiredThreadsPerMeshThreadgroup { return MTLSizeMake(0, 0, 0); }
- (MTLRenderPipelineDescriptor *)newRenderPipelineDescriptorForSpecialization {
    NM_V2_NOTE_UNSUPPORTED("");
    return nil;
}
- (id<MTLIntersectionFunctionTable>)newIntersectionFunctionTableWithDescriptor:
                                        (MTLIntersectionFunctionTableDescriptor *)descriptor
                                                                         stage:(MTLRenderStages)stage {
    (void)descriptor; (void)stage;
    return nil;
}
// Binary functions cannot be linked into an existing pipeline (supportsFunctionPointersFromRender == NO).
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithAdditionalBinaryFunctions:(id)functions
                                                                            error:(NSError **)error {
    (void)functions;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"binary function linking is unsupported");
    return nil;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithBinaryFunctions:(id)functions error:(NSError **)error {
    (void)functions;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"binary function linking is unsupported");
    return nil;
}
- (id<MTLFunctionHandle>)functionHandleWithName:(NSString *)name stage:(MTLRenderStages)stage {
    static volatile uint32_t sSink = 0; (void)name; sSink = (uint32_t)stage + 5u; return nil;
}
- (id<MTLFunctionHandle>)functionHandleWithBinaryFunction:(id)function stage:(MTLRenderStages)stage {
    static volatile uint32_t sSink = 0; (void)function; sSink = (uint32_t)stage + 6u; return nil;
}
- (NSUInteger)objectThreadExecutionWidth {
    static volatile uint32_t sSink = 0; sSink = 7u; return 0;
}
- (NSUInteger)maxTotalThreadsPerObjectThreadgroup {
    static volatile uint32_t sSink = 0; sSink = 8u; return 0;
}
- (NSUInteger)maxTotalThreadgroupsPerMeshGrid {
    static volatile uint32_t sSink = 0; sSink = 9u; return 0;
}
- (NSUInteger)maxTotalThreadsPerMeshThreadgroup {
    static volatile uint32_t sSink = 0; sSink = 10u; return 0;
}
- (NSUInteger)meshThreadExecutionWidth {
    static volatile uint32_t sSink = 0; sSink = 11u; return 0;
}
@end

#pragma clang diagnostic pop
