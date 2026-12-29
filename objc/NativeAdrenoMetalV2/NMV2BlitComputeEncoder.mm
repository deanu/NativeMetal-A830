// SPDX-License-Identifier: MIT
// NMV2BlitComputeEncoder.mm — BlitCommandEncoder & ComputeCommandEncoder (incl. IndirectCommandBuffer).

#import "NMV2HotInline.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

// #510 P2 #14: Collect ONLY a texture's OWN explicit shadow roots at encode time!
// Never snapshot unrelated overlapping shadow roots via `_findLiveShadowRootsOverlappingRange:` at
// encode time (if a sibling wrapper is released before commit, dynamic resolution via
// `_cpuReadPhysRange`/`_cpuWritePhysRange` at submit time handles all STILL-live sibling roots!).
static NSMutableArray<NMV2IoSurfaceShadowRoot *> *nm_v2_collect_cpu_blit_shadow_roots_one(id res) {
    if (!res || ![res isKindOfClass:[NMV2Texture class]]) return nil;
    NMV2Texture *t = (NMV2Texture *)res;
    if (!__builtin_expect(t->_hasIosurfaceBacking, 0)) return nil;
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *out = nil;
    auto addRoot = [&](NMV2IoSurfaceShadowRoot *sr) {
        if (!sr) return;
        if (!out) out = [[NSMutableArray alloc] init];
        if ([out indexOfObjectIdenticalTo:sr] == NSNotFound) [out addObject:sr];
    };
    if (t->_iosurfaceShadowRoot) addRoot(t->_iosurfaceShadowRoot);
    if (t->_plane1ShadowRoot) addRoot(t->_plane1ShadowRoot);
    return out;
}

@implementation NMV2BlitCommandEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalBlitCommandEncoder"; }
- (id<MTLDevice>)device { return _cmdBuf ? _cmdBuf->_device : nil; }
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)useResidencySet:(id<MTLResidencySet>)residencySet {
    if (_cmdBuf) [_cmdBuf useResidencySet:residencySet];
}
- (void)useResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (_cmdBuf) [_cmdBuf useResidencySets:residencySets count:count];
}
- (void)synchronizeResource:(id<MTLResource>)resource {
    // Pass D1/D2 P1 + #510 P1 #5 / P2 #17: Emit barrier even when _hasGpuCommands == NO to sync prior CBs,
    // and seal any pending shadow write for `resource` (checking BOTH plane 0 and plane 1!) so CPU access sees published data.
    if (_cmdBuf && _cmdBuf->_batch) {
        BOOL needSealForShadow = NO;
        if (resource && _cmdBuf->_curBatchShadowSyncs.count > 0) {
            NMV2PhysRange resRange{}, resP1Range{};
            BOOL hasRange = NO;
            BOOL hasP1Range = NO;
            NMV2IoSurfaceShadowRoot *texSr = nil;
            NMV2IoSurfaceShadowRoot *texP1Sr = nil;
            if ([resource isKindOfClass:[NMV2Texture class]]) {
                NMV2Texture *t = (NMV2Texture *)resource;
                texSr = t->_iosurfaceShadowRoot;
                texP1Sr = t->_plane1ShadowRoot;
                hasRange = nm_v2_texture_effective_phys_range(t, &resRange);
                hasP1Range = nm_v2_texture_effective_plane1_phys_range(t, &resP1Range);
            } else if ([resource isKindOfClass:[NMV2Buffer class]]) {
                NMV2Buffer *b = (NMV2Buffer *)resource;
                resRange = b->_physRange;
                hasRange = (resRange.byteExtent > 0ULL);
            }
            NMV2_LOCK(_cmdBuf) {
                for (NMV2ShadowSyncEntry *e in _cmdBuf->_curBatchShadowSyncs) {
                    if (!e || !e->_root) continue;
                    if ((e->_accessFlags & kNMV2ShadowAccessShadowWrite) == 0u) continue;
                    if (e->_root == texSr || e->_root == texP1Sr ||
                        (hasRange && nm_v2_phys_ranges_may_overlap(e->_root->_physRange, resRange)) ||
                        (hasP1Range && nm_v2_phys_ranges_may_overlap(e->_root->_physRange, resP1Range))) {
                        needSealForShadow = YES;
                        break;
                    }
                }
            }
        }
        const bool sDisableSyncResNoInv = nm_v2_cfg()->disable_sync_res_no_inv;
        // GPU -> CPU synchronization only needs dirty GPU writes cleaned to DRAM (flush=1, inv=0);
        // avoid wiping 2 MiB L2 UCHE unless NATIVE_METAL_DISABLE_SYNC_RES_NO_INV=1 is set.
        const int32_t rc = nm_v2_batch_barrier(_cmdBuf->_batch, 1u, sDisableSyncResNoInv ? 1u : 0u);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"synchronizeResource barrier failed");
            }
            return;
        }
        _cmdBuf->_hasGpuCommands = YES;
        if (needSealForShadow) {
            (void)[_cmdBuf _sealCurrentBatchSegment];
        }
    }
}
- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    (void)slice; (void)level;
    [self synchronizeResource:texture];
}
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)texture { (void)texture; }
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    (void)texture; (void)slice; (void)level;
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)texture {
    [self synchronizeResource:texture];
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    [self synchronizeTexture:texture slice:slice level:level];
}
- (void)optimizeContentsForTexture:(id<MTLTexture>)texture readAccessPattern:(NSInteger)pattern readAccessor:(NSInteger)accessor {
    (void)texture; (void)pattern; (void)accessor;
}
- (void)optimizeContentsForTexture:(id<MTLTexture>)texture readAccessPattern:(NSInteger)pattern readAccessor:(NSInteger)accessor slice:(NSUInteger)slice level:(NSUInteger)level {
    (void)texture; (void)pattern; (void)accessor; (void)slice; (void)level;
}
- (void)invalidateCompressedTexture:(id<MTLTexture>)texture { (void)texture; }
- (void)invalidateCompressedTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    (void)texture; (void)slice; (void)level;
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range pattern4:(uint32_t)pattern4 {
    if (![buffer isKindOfClass:[NMV2Buffer class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    NMV2Buffer *b = (NMV2Buffer *)buffer;
    if (b->_isGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"fillBuffer:pattern4: cannot write GPU read-only buffer");
        }
        return;
    }
    if (range.length == 0 || range.location > b->_length ||
        range.length > b->_length - range.location) {
        return;
    }
    if (((range.location & 3u) != 0) || ((range.length & 3u) != 0)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"fillBuffer:pattern4: requires 4-byte aligned range");
        }
        return;
    }
    std::vector<NMV2CmdPhysAccess> acc;
    nm_v2_append_buffer_subrange_access(acc, b, (uint64_t)range.location, (uint64_t)range.length, YES);
    if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
    [_cmdBuf->_retainedObjects addObject:b];
    const int32_t frc = nm_v2_batch_blit_fill_buffer(
        _cmdBuf->_batch, b->_res.token_id, b->_res.token_generation,
        b->_res.token_kind, b->_res.token_flags,
        (uint64_t)range.location, (uint64_t)range.length, pattern4);
    if (frc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(frc, @"nm_v2_batch_blit_fill_buffer failed");
        }
        return;
    }
    _cmdBuf->_hasGpuCommands = YES;
    _cmdBuf->_curBatchHasGpuBufferWrite = YES;
}
static id<MTLTexture> nm_v2_resolve_blit_plane_texture(id<MTLTexture> tex, MTLBlitOption options, BOOL *outUnsupported) {
    if (outUnsupported) *outUnsupported = NO;
    if (![tex isKindOfClass:[NMV2Texture class]]) return tex;
    NMV2Texture *nt = (NMV2Texture *)tex;
    const BOOL wantDepth = (options & MTLBlitOptionDepthFromDepthStencil) != 0;
    const BOOL wantStencil = (options & MTLBlitOptionStencilFromDepthStencil) != 0;
    const MTLBlitOption allowedMask = MTLBlitOptionDepthFromDepthStencil | MTLBlitOptionStencilFromDepthStencil;
    if ((options & ~allowedMask) != 0 || (wantDepth && wantStencil)) {
        if (outUnsupported) *outUnsupported = YES;
        return nil;
    }
    if (nt->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        if (!wantDepth && !wantStencil) return tex;
        const MTLPixelFormat viewFmt = wantDepth ? MTLPixelFormatDepth32Float : MTLPixelFormatX32_Stencil8;
        id<MTLTexture> view = [nt newTextureViewWithPixelFormat:viewFmt];
        if (!view && outUnsupported) *outUnsupported = YES;
        return view;
    }
    if (wantDepth && (nt->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT || nt->_nmPixelFormat == NM_FMT_DEPTH16_UNORM ||
                      nt->_nmPixelFormat == NM_FMT_DEPTH24_STENCIL8)) {
        return tex;
    }
    if (wantStencil && nt->_nmPixelFormat == NM_FMT_DEPTH24_STENCIL8) {
        id<MTLTexture> view = [nt newTextureViewWithPixelFormat:(MTLPixelFormat)262 /* MTLPixelFormatX24_Stencil8 */];
        if (!view && outUnsupported) *outUnsupported = YES;
        return view;
    }
    if (wantStencil && nt->_nmPixelFormat == NM_FMT_STENCIL8) {
        return tex;
    }
    if (options != MTLBlitOptionNone) {
        if (outUnsupported) *outUnsupported = YES;
        return nil;
    }
    return tex;
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
              toTexture:(id<MTLTexture>)destinationTexture
       destinationSlice:(NSUInteger)destinationSlice
       destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin
                options:(MTLBlitOption)options {
    if (options == MTLBlitOptionNone &&
        [sourceTexture isKindOfClass:[NMV2Texture class]] &&
        [destinationTexture isKindOfClass:[NMV2Texture class]] &&
        ((NMV2Texture *)sourceTexture)->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
        ((NMV2Texture *)destinationTexture)->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        [self copyFromTexture:sourceTexture sourceSlice:sourceSlice sourceLevel:sourceLevel
                 sourceOrigin:sourceOrigin sourceSize:sourceSize toTexture:destinationTexture
             destinationSlice:destinationSlice destinationLevel:destinationLevel
            destinationOrigin:destinationOrigin options:MTLBlitOptionDepthFromDepthStencil];
        [self copyFromTexture:sourceTexture sourceSlice:sourceSlice sourceLevel:sourceLevel
                 sourceOrigin:sourceOrigin sourceSize:sourceSize toTexture:destinationTexture
             destinationSlice:destinationSlice destinationLevel:destinationLevel
            destinationOrigin:destinationOrigin options:MTLBlitOptionStencilFromDepthStencil];
        return;
    }
    id<MTLTexture> effSrc = sourceTexture;
    id<MTLTexture> effDst = destinationTexture;
    if (options != MTLBlitOptionNone) {
        BOOL badS = NO, badD = NO;
        effSrc = nm_v2_resolve_blit_plane_texture(sourceTexture, options, &badS);
        effDst = nm_v2_resolve_blit_plane_texture(destinationTexture, options, &badD);
        if (badS || badD || !effSrc || !effDst) {
            if (_cmdBuf) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                    @"copyFromTexture:toTexture: unsupported MTLBlitOption for texture format");
                }
            }
            return;
        }
    }
    [self copyFromTexture:effSrc sourceSlice:sourceSlice sourceLevel:sourceLevel
             sourceOrigin:sourceOrigin sourceSize:sourceSize toTexture:effDst
         destinationSlice:destinationSlice destinationLevel:destinationLevel
        destinationOrigin:destinationOrigin];
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
              toTexture:(id<MTLTexture>)destinationTexture
       destinationSlice:(NSUInteger)destinationSlice
       destinationLevel:(NSUInteger)destinationLevel
             sliceCount:(NSUInteger)sliceCount
             levelCount:(NSUInteger)levelCount {
    if (!sourceTexture || !destinationTexture || sliceCount == 0 || levelCount == 0) return;
    for (NSUInteger s = 0; s < sliceCount; ++s) {
        for (NSUInteger l = 0; l < levelCount; ++l) {
            const NSUInteger srcLvl = sourceLevel + l;
            const NSUInteger dstLvl = destinationLevel + l;
            const NSUInteger lw = (sourceTexture.width >> srcLvl) ? (sourceTexture.width >> srcLvl) : 1;
            const NSUInteger lh = (sourceTexture.height >> srcLvl) ? (sourceTexture.height >> srcLvl) : 1;
            const NSUInteger ld = (sourceTexture.textureType == MTLTextureType3D)
                ? ((sourceTexture.depth >> srcLvl) ? (sourceTexture.depth >> srcLvl) : 1)
                : 1;
            [self copyFromTexture:sourceTexture
                      sourceSlice:(sourceSlice + s)
                      sourceLevel:srcLvl
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(lw, lh, ld)
                        toTexture:destinationTexture
                 destinationSlice:(destinationSlice + s)
                 destinationLevel:dstLvl
                destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    }
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture toTexture:(id<MTLTexture>)destinationTexture {
    if (!sourceTexture || !destinationTexture) return;
    const NSUInteger sLevels = sourceTexture.mipmapLevelCount ? sourceTexture.mipmapLevelCount : 1;
    const NSUInteger dLevels = destinationTexture.mipmapLevelCount ? destinationTexture.mipmapLevelCount : 1;
    const NSUInteger levels = (sLevels < dLevels) ? sLevels : dLevels;
    // D2-P0.5: Cube / CubeArray textures have 6 * arrayLength slices, not arrayLength!
    const NSUInteger sFaces =
        (sourceTexture.textureType == MTLTextureTypeCube || sourceTexture.textureType == MTLTextureTypeCubeArray) ? 6 : 1;
    const NSUInteger dFaces =
        (destinationTexture.textureType == MTLTextureTypeCube || destinationTexture.textureType == MTLTextureTypeCubeArray) ? 6 : 1;
    const NSUInteger sSlices = (sourceTexture.arrayLength ? sourceTexture.arrayLength : 1) * sFaces;
    const NSUInteger dSlices = (destinationTexture.arrayLength ? destinationTexture.arrayLength : 1) * dFaces;
    const NSUInteger slices = (sSlices < dSlices) ? sSlices : dSlices;
    [self copyFromTexture:sourceTexture sourceSlice:0 sourceLevel:0
                toTexture:destinationTexture destinationSlice:0 destinationLevel:0
               sliceCount:slices levelCount:levels];
}
- (void)endEncoding {}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value {
    if (![buffer isKindOfClass:[NMV2Buffer class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    NMV2Buffer *b = (NMV2Buffer *)buffer;
    if (b->_isGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"fillBuffer:value: cannot write GPU read-only buffer");
        }
        return;
    }
    if (range.length == 0 || range.location > b->_length ||
        range.length > b->_length - range.location) {
        return;
    }
    [_cmdBuf->_retainedObjects addObject:b];

    // Exact 4-byte aligned range: pure GPU CP_MEM_WRITE with ZERO over-rounding (#179.4).
    if (((range.location & 3u) == 0) && ((range.length & 3u) == 0)) {
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_buffer_subrange_access(acc, b, (uint64_t)range.location, (uint64_t)range.length, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
        const uint32_t dw = (uint32_t)value * 0x01010101u;
        const int32_t frc = nm_v2_batch_blit_fill_buffer(
            _cmdBuf->_batch, b->_res.token_id, b->_res.token_generation,
            b->_res.token_kind, b->_res.token_flags,
            (uint64_t)range.location, (uint64_t)range.length, dw);
        if (frc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(frc, @"nm_v2_batch_blit_fill_buffer failed");
            }
            return;
        }
        _cmdBuf->_hasGpuCommands = YES;
        _cmdBuf->_curBatchHasGpuBufferWrite = YES;
        return;
    }

    // D2-P0.4: Unaligned byte fill is DEFERRED into an ordered commit segment so an uncommitted
    // command buffer NEVER mutates the destination buffer or flushes GPU work on the encode thread!
    if (!b->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"unaligned fillBuffer on non-CPU-mapped buffer");
        }
        return;
    }
    NMV2PhysRange bSubRange{};
    const BOOL hasBSub = nm_v2_buffer_sub_phys_range(b, (uint64_t)range.location, (uint64_t)range.length, &bSubRange);
    [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_buffer_root_token(b)
                                   iosurfaceId:(b->_iosurface ? IOSurfaceGetID(b->_iosurface) : 0u)
                                  srcPhysRange:nullptr
                                  dstPhysRange:(hasBSub ? &bSubRange : nullptr)
                               readShadowRoots:nil
                              writeShadowRoots:nil
                                         block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
        if (!st || !st->_dev || !b->_res.cpu_ptr) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred fillBuffer device unavailable");
            return NO;
        }
        std::vector<NMV2PhysRange> scopeRanges;
        if (hasBSub) scopeRanges.push_back(bSubRange);
        std::vector<NmV2ResourceInfo> scopeTokens;
        if (b->_res.token_id != 0) scopeTokens.push_back(b->_res);
        NMV2DirectRootCpuScope cpuScope{};
        const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:scopeRanges
                                                          extraTokens:scopeTokens
                                                          skipLeaseId:selfLeaseId
                                                           isCpuWrite:YES
                                                     doPrepareCpuRead:YES
                                                             outScope:&cpuScope
                                                          outHasAlias:nullptr];
        if (prepRc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on deferred fillBuffer");
            return NO;
        }
        if (b->_iosurface && IOSurfaceLock(b->_iosurface, 0, nullptr) != kIOReturnSuccess) {
            [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on deferred fillBuffer");
            return NO;
        }
        memset((uint8_t *)b->_res.cpu_ptr + range.location, value, range.length);
        if (b->_iosurface) IOSurfaceUnlock(b->_iosurface, 0, nullptr);
        if (hasBSub) {
            [st _invalidateShadowRootsOverlappingRange:bSubRange];
        }
        [st _endDirectCpuCacheScope:cpuScope writeRanges:scopeRanges writeExtraTokens:scopeTokens];
        return YES;
    }];
}
- (void)copyFromBuffer:(id<MTLBuffer>)sourceBuffer
          sourceOffset:(NSUInteger)sourceOffset
              toBuffer:(id<MTLBuffer>)destinationBuffer
     destinationOffset:(NSUInteger)destinationOffset
                  size:(NSUInteger)size {
    if (![sourceBuffer isKindOfClass:[NMV2Buffer class]] ||
        ![destinationBuffer isKindOfClass:[NMV2Buffer class]] ||
        !_cmdBuf || !_cmdBuf->_batch || size == 0) {
        return;
    }
    NMV2Buffer *s = (NMV2Buffer *)sourceBuffer;
    NMV2Buffer *d = (NMV2Buffer *)destinationBuffer;
    if (d->_isGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toBuffer: cannot write GPU read-only destination buffer");
        }
        return;
    }
    if (sourceOffset > s->_length || size > s->_length - sourceOffset ||
        destinationOffset > d->_length || size > d->_length - destinationOffset) {
        return;
    }
    if ((((uint64_t)sourceOffset | (uint64_t)destinationOffset | (uint64_t)size) & 3ULL) != 0ULL) {
        if (!s->_res.cpu_ptr || !d->_res.cpu_ptr) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"unaligned copyFromBuffer on non-CPU-mapped buffer");
            }
            return;
        }
        NMV2PhysRange sSub{}, dSub{};
        const BOOL hasSSub = nm_v2_buffer_sub_phys_range(s, (uint64_t)sourceOffset, (uint64_t)size, &sSub);
        const BOOL hasDSub = nm_v2_buffer_sub_phys_range(d, (uint64_t)destinationOffset, (uint64_t)size, &dSub);
        [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_buffer_root_token(d)
                                       iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                      srcPhysRange:(hasSSub ? &sSub : nullptr)
                                      dstPhysRange:(hasDSub ? &dSub : nullptr)
                                   readShadowRoots:nil
                                  writeShadowRoots:nil
                                             block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
            if (!st || !st->_dev || !s->_res.cpu_ptr || !d->_res.cpu_ptr) {
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred copyFromBuffer device unavailable");
                return NO;
            }
            std::vector<NMV2PhysRange> scopeRanges;
            if (hasSSub) scopeRanges.push_back(sSub);
            if (hasDSub) scopeRanges.push_back(dSub);
            std::vector<NmV2ResourceInfo> scopeTokens;
            if (s->_res.token_id != 0) scopeTokens.push_back(s->_res);
            if (d->_res.token_id != 0) scopeTokens.push_back(d->_res);
            NMV2DirectRootCpuScope cpuScope{};
            const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:scopeRanges
                                                              extraTokens:scopeTokens
                                                              skipLeaseId:selfLeaseId
                                                               isCpuWrite:YES
                                                         doPrepareCpuRead:YES
                                                                 outScope:&cpuScope
                                                              outHasAlias:nullptr];
            if (prepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on deferred copyFromBuffer");
                return NO;
            }
            memmove((uint8_t *)d->_res.cpu_ptr + destinationOffset,
                    (const uint8_t *)s->_res.cpu_ptr + sourceOffset,
                    (size_t)size);
            if (hasDSub) [st _invalidateShadowRootsOverlappingRange:dSub];
            [st _endDirectCpuCacheScope:cpuScope writeRanges:scopeRanges writeExtraTokens:scopeTokens];
            return YES;
        }];
        return;
    }
    std::vector<NMV2CmdPhysAccess> acc;
    nm_v2_append_buffer_subrange_access(acc, s, (uint64_t)sourceOffset, (uint64_t)size, NO);
    nm_v2_append_buffer_subrange_access(acc, d, (uint64_t)destinationOffset, (uint64_t)size, YES);
    if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
    [_cmdBuf->_retainedObjects addObject:s];
    [_cmdBuf->_retainedObjects addObject:d];
    const int32_t crc = nm_v2_batch_blit_copy_buffer(
        _cmdBuf->_batch, s->_res.token_id, s->_res.token_generation,
        s->_res.token_kind, s->_res.token_flags, (uint64_t)sourceOffset,
        d->_res.token_id, d->_res.token_generation, d->_res.token_kind,
        d->_res.token_flags, (uint64_t)destinationOffset, (uint64_t)size);
    if (crc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(crc, @"nm_v2_batch_blit_copy_buffer failed");
        }
        return;
    }
    _cmdBuf->_hasGpuCommands = YES;
    _cmdBuf->_curBatchHasGpuBufferWrite = YES;
}
// Geometry of one 2D level/slice of `t` as the A2D texture<->buffer blits address it. Tiled/UBWC textures
// are handled at level 0 (slices by layer stride for sources, slice 0 for destinations) like the
// copyFromBuffer:toTexture: upload path; linear levels must have the 64B pitch the blit engine needs.
static BOOL nm_v2_blit_level_geometry(NMV2Texture *t, NSUInteger level, NSUInteger slice, BOOL isDestination,
                                      uint64_t *outOff, NSUInteger *outPitch, NSUInteger *outW, NSUInteger *outH) {
    if (!t || !t->_desc) return NO;
    if (t->_layout == NM_LAYOUT_UBWC_4 || t->_layout == NM_LAYOUT_TILED_6_3) {
        if (level != 0 || (isDestination && slice != 0) || (slice != 0 && t->_layerSizeBytes == 0u)) return NO;
        const uint64_t off = (uint64_t)slice * (uint64_t)t->_layerSizeBytes;
        if (off >= t->_res.size_bytes) return NO;
        *outOff = off;
        *outPitch = t->_bytesPerRow;
        *outW = t->_desc.width;
        *outH = t->_desc.height;
        return (*outPitch != 0);
    }
    if (t->_layout != NM_LAYOUT_LINEAR || t->_iosurfaceShadowRoot) return NO;
    if (![t _resolveMipLevel:level slice:slice outOffset:outOff outPitch:outPitch outWidth:outW outHeight:outH]) return NO;
    return (((uint64_t)*outPitch & 63ULL) == 0ULL) && (((t->_res.gpu_va + *outOff) & 63ULL) == 0ULL);
}
- (BOOL)_stagedTiledCopyFromTexture:(NMV2Texture *)s
                        sourceSlice:(NSUInteger)sourceSlice
                        sourceLevel:(NSUInteger)sourceLevel
                       sourceOrigin:(MTLOrigin)sourceOrigin
                         sourceSize:(MTLSize)sourceSize
                          toTexture:(NMV2Texture *)d
                   destinationSlice:(NSUInteger)destinationSlice
                   destinationLevel:(NSUInteger)destinationLevel
                  destinationOrigin:(MTLOrigin)destinationOrigin {
    if (d->_gpuReadOnly || sourceSize.depth != 1 || sourceOrigin.z != 0 || destinationOrigin.z != 0 ||
        (s->_desc && (s->_desc.sampleCount > 1 || s->_desc.textureType == MTLTextureType3D)) ||
        (d->_desc && (d->_desc.sampleCount > 1 || d->_desc.textureType == MTLTextureType3D))) {
        return NO;
    }
    const uint16_t sFmt = s->_nmPixelFormat ? s->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)s->_desc.pixelFormat);
    const uint16_t dFmt = d->_nmPixelFormat ? d->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)d->_desc.pixelFormat);
    const uint32_t bpp = nm_v2_bytes_per_pixel(sFmt);
    if (bpp == 0 || bpp != nm_v2_bytes_per_pixel(dFmt) ||
        sFmt == NM_FMT_DEPTH32_FLOAT_STENCIL8 || dFmt == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        return NO;
    }
    uint64_t srcOff = 0, dstOff = 0;
    NSUInteger srcPitch = 0, sw = 0, sh = 0, dstPitch = 0, dw = 0, dh = 0;
    if (!nm_v2_blit_level_geometry(s, sourceLevel, sourceSlice, NO, &srcOff, &srcPitch, &sw, &sh) ||
        !nm_v2_blit_level_geometry(d, destinationLevel, destinationSlice, YES, &dstOff, &dstPitch, &dw, &dh)) {
        return NO;
    }
    if (sourceOrigin.x > sw || sourceSize.width > sw - sourceOrigin.x ||
        sourceOrigin.y > sh || sourceSize.height > sh - sourceOrigin.y ||
        destinationOrigin.x > dw || sourceSize.width > dw - destinationOrigin.x ||
        destinationOrigin.y > dh || sourceSize.height > dh - destinationOrigin.y) {
        NMV2_LOCK(_cmdBuf) { _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture source or destination region out of bounds"); }
        return YES;
    }
    if ((uint64_t)sourceSize.width > (UINT64_MAX - 63ULL) / (uint64_t)bpp) return NO;
    const uint64_t rowBytes = (uint64_t)sourceSize.width * (uint64_t)bpp;
    const uint64_t stagePitch = (rowBytes + 63ULL) & ~63ULL;
    if (stagePitch == 0 || stagePitch > UINT32_MAX ||
        (uint64_t)sourceSize.height > (UINT64_MAX - 4095ULL) / stagePitch) {
        return NO;
    }
    const uint64_t stageBytes = ((stagePitch * (uint64_t)sourceSize.height) + 4095ULL) & ~4095ULL;
    NMV2TransientBO *stage = nm_v2_alloc_pooled_staging_bo(_cmdBuf->_device,
                                                           nullptr, 0, (size_t)stageBytes, NO);
    if (!stage || stage->_res.token_id == 0) {
        NMV2_LOCK(_cmdBuf) { _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate staging BO for tiled texture copy"); }
        return YES;
    }
    {
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, s, NO);
        nm_v2_append_texture_accesses(acc, d, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return YES;
    }
    [_cmdBuf->_retainedObjects addObject:s];
    [_cmdBuf->_retainedObjects addObject:d];
    [_cmdBuf->_retainedObjects addObject:stage];
    int32_t rc = nm_v2_batch_blit_copy_texture_to_buffer(
        _cmdBuf->_batch,
        s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
        srcOff, (uint32_t)sw, (uint32_t)sh, (uint32_t)srcPitch,
        (uint32_t)sourceOrigin.x, (uint32_t)sourceOrigin.y,
        (uint32_t)sourceSize.width, (uint32_t)sourceSize.height,
        stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
        0ULL, (uint32_t)stagePitch);
    if (rc == NM_V2_OK) {
        rc = nm_v2_batch_blit_copy_buffer_to_texture(
            _cmdBuf->_batch,
            stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
            0ULL, (uint32_t)stagePitch,
            d->_res.token_id, d->_res.token_generation, d->_res.token_kind, d->_res.token_flags,
            dstOff, (uint32_t)dw, (uint32_t)dh, (uint32_t)dstPitch,
            (uint32_t)destinationOrigin.x, (uint32_t)destinationOrigin.y,
            (uint32_t)sourceSize.width, (uint32_t)sourceSize.height);
    }
    if (rc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) { _cmdBuf->_error = nm_make_error(rc, @"staged tiled copyFromTexture blit failed"); }
        return YES;
    }
    _cmdBuf->_hasGpuCommands = YES;
    return YES;
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
              toTexture:(id<MTLTexture>)destinationTexture
       destinationSlice:(NSUInteger)destinationSlice
       destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin {
    if (![sourceTexture isKindOfClass:[NMV2Texture class]] ||
        ![destinationTexture isKindOfClass:[NMV2Texture class]] ||
        !_cmdBuf || !_cmdBuf->_batch || sourceSize.width == 0 || sourceSize.height == 0 ||
        sourceSize.depth == 0) {
        return;
    }
    NMV2Texture *s = (NMV2Texture *)sourceTexture;
    NMV2Texture *d = (NMV2Texture *)destinationTexture;
    nm_v2_maybe_refresh_ycbcr_texture(s, _cmdBuf);
    if (d->_isImmutableGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                            @"copyFromTexture:toTexture: cannot write immutable read-only destination texture");
        }
        return;
    }
    if (s->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
        d->_nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        [self copyFromTexture:sourceTexture sourceSlice:sourceSlice sourceLevel:sourceLevel
                 sourceOrigin:sourceOrigin sourceSize:sourceSize toTexture:destinationTexture
             destinationSlice:destinationSlice destinationLevel:destinationLevel
            destinationOrigin:destinationOrigin options:MTLBlitOptionDepthFromDepthStencil];
        [self copyFromTexture:sourceTexture sourceSlice:sourceSlice sourceLevel:sourceLevel
                 sourceOrigin:sourceOrigin sourceSize:sourceSize toTexture:destinationTexture
             destinationSlice:destinationSlice destinationLevel:destinationLevel
            destinationOrigin:destinationOrigin options:MTLBlitOptionStencilFromDepthStencil];
        return;
    }
    if (s->_plane1Res.token_id != 0 || d->_plane1Res.token_id != 0) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromTexture on combined bi-planar YCbCr texture is unsupported");
        }
        return;
    }
    const BOOL isFullLevel0Slice0 =
        (sourceSlice == 0 && sourceLevel == 0 && destinationSlice == 0 && destinationLevel == 0 &&
         sourceOrigin.x == 0 && sourceOrigin.y == 0 && sourceOrigin.z == 0 &&
         destinationOrigin.x == 0 && destinationOrigin.y == 0 && destinationOrigin.z == 0 &&
         sourceSize.depth == 1 &&
         sourceSize.width == s->_desc.width && sourceSize.height == s->_desc.height &&
         sourceSize.width == d->_desc.width && sourceSize.height == d->_desc.height);

    const NSUInteger sSamples = nm_v2_tex_hw_sample_count(s);
    const NSUInteger dSamples = nm_v2_tex_hw_sample_count(d);
    const uint16_t sFmtFast = s->_nmPixelFormat ? s->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)s->_desc.pixelFormat);
    const uint16_t dFmtFast = d->_nmPixelFormat ? d->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)d->_desc.pixelFormat);
    const BOOL isMsaaOrDsCopy =
        (sSamples > 1u || dSamples > 1u ||
         sFmtFast == NM_FMT_DEPTH32_FLOAT_STENCIL8 || dFmtFast == NM_FMT_DEPTH32_FLOAT_STENCIL8 ||
         nm_v2_is_bc_format(sFmtFast) != 0u || nm_v2_is_bc_format(dFmtFast) != 0u);

    if (isMsaaOrDsCopy && !d->_gpuReadOnly &&
        sourceLevel == 0 && destinationLevel == 0 &&
        sourceOrigin.x == 0 && sourceOrigin.y == 0 && sourceOrigin.z == 0 &&
        destinationOrigin.x == 0 && destinationOrigin.y == 0 && destinationOrigin.z == 0 &&
        sourceSize.depth == 1 &&
        sourceSize.width == s->_desc.width && sourceSize.height == s->_desc.height &&
        sourceSize.width == d->_desc.width && sourceSize.height == d->_desc.height &&
        s->_layout == d->_layout && sFmtFast == dFmtFast && sSamples == dSamples &&
        s->_bytesPerRow == d->_bytesPerRow && s->_res.size_bytes > 0 && d->_res.size_bytes > 0) {
        const uint64_t sliceBytes = s->_layerSizeBytes ? (uint64_t)s->_layerSizeBytes : s->_res.size_bytes;
        const uint64_t dSliceBytes = d->_layerSizeBytes ? (uint64_t)d->_layerSizeBytes : d->_res.size_bytes;
        const uint64_t sOff = (uint64_t)sourceSlice * sliceBytes;
        const uint64_t dOff = (uint64_t)destinationSlice * dSliceBytes;
        if (sliceBytes == dSliceBytes && sliceBytes > 0 &&
            sOff <= s->_res.size_bytes && sliceBytes <= s->_res.size_bytes - sOff &&
            dOff <= d->_res.size_bytes && sliceBytes <= d->_res.size_bytes - dOff) {
            std::vector<NMV2CmdPhysAccess> acc;
            nm_v2_append_texture_accesses(acc, s, NO);
            nm_v2_append_texture_accesses(acc, d, YES);
            if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
            [_cmdBuf->_retainedObjects addObject:s];
            [_cmdBuf->_retainedObjects addObject:d];
            const int32_t crc = nm_v2_batch_blit_copy_buffer(
                _cmdBuf->_batch, s->_res.token_id, s->_res.token_generation,
                s->_res.token_kind, s->_res.token_flags, sOff,
                d->_res.token_id, d->_res.token_generation,
                d->_res.token_kind, d->_res.token_flags, dOff,
                sliceBytes);
            if (crc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(crc, @"nm_v2_batch_blit_copy_buffer (MSAA/DS texture) failed");
                }
                return;
            }
            _cmdBuf->_hasGpuCommands = YES;
            return;
        }
    }

    if (isFullLevel0Slice0 && !d->_gpuReadOnly && !s->_parentTexture && !d->_parentTexture) {
        if (isMsaaOrDsCopy) {
            nm_v2_diag_logf("copyFromTexture DS/MSAA mismatch s=(fmt=%u lay=%u %lux%lu samp=%lu sz=%llu) d=(fmt=%u lay=%u %lux%lu samp=%lu sz=%llu)",
                            sFmtFast, s->_layout, (unsigned long)s->_desc.width, (unsigned long)s->_desc.height, (unsigned long)sSamples, (unsigned long long)s->_res.size_bytes,
                            dFmtFast, d->_layout, (unsigned long)d->_desc.width, (unsigned long)d->_desc.height, (unsigned long)dSamples, (unsigned long long)d->_res.size_bytes);
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture on mismatched MSAA or depth/stencil texture is unsupported");
            }
            return;
        }
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, s, NO);
        nm_v2_append_texture_accesses(acc, d, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
        [_cmdBuf->_retainedObjects addObject:s];
        [_cmdBuf->_retainedObjects addObject:d];
        const int32_t crc = nm_v2_batch_blit_copy_texture(
            _cmdBuf->_batch, s->_res.token_id, s->_res.token_generation,
            s->_res.token_kind, s->_res.token_flags,
            d->_res.token_id, d->_res.token_generation,
            d->_res.token_kind, d->_res.token_flags,
            (uint32_t)sourceSize.width, (uint32_t)sourceSize.height);
        if (crc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(crc, @"nm_v2_batch_blit_copy_texture failed");
            }
            return;
        }
        _cmdBuf->_hasGpuCommands = YES;
        return;
    }

    // Phase 5 `import ro` safety: GPU-detile tiled/UBWC source -> staging BO, then deferred CPU
    // memcpy into a GPU-read-only Linear IOSurface destination (zero SMMU write fault!).
    if (d->_gpuReadOnly && d->_layout == NM_LAYOUT_LINEAR && d->_res.cpu_ptr &&
        (s->_layout == NM_LAYOUT_UBWC_4 || s->_layout == NM_LAYOUT_TILED_6_3) &&
        nm_v2_tex_hw_sample_count(s) == 1u && nm_v2_tex_hw_sample_count(d) == 1u) {
        if (sourceLevel != 0 || sourceOrigin.z != 0 || sourceSize.depth != 1 || destinationOrigin.z != 0 ||
            (sourceSlice > 0 && s->_layerSizeBytes == 0u)) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"tiled/UBWC -> read-only IOSurface copy requires level=0 depth=1");
            }
            return;
        }
        const uint64_t srcSliceOff = (uint64_t)sourceSlice * (uint64_t)s->_layerSizeBytes;
        if (srcSliceOff >= s->_res.size_bytes) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture tiled source slice out of bounds");
            }
            return;
        }
        uint64_t dstBase = 0;
        NSUInteger dstPitch = 0, dw = 0, dh = 0;
        if (![d _resolveMipLevel:destinationLevel slice:destinationSlice outOffset:&dstBase outPitch:&dstPitch
                        outWidth:&dw outHeight:&dh]) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture dst mip/slice out of range");
            }
            return;
        }
        const NSUInteger sw = s->_desc.width, sh = s->_desc.height;
        if (sourceOrigin.x > sw || sourceSize.width > sw - sourceOrigin.x ||
            sourceOrigin.y > sh || sourceSize.height > sh - sourceOrigin.y ||
            destinationOrigin.x > dw || sourceSize.width > dw - destinationOrigin.x ||
            destinationOrigin.y > dh || sourceSize.height > dh - destinationOrigin.y) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture region out of bounds");
            }
            return;
        }
        const uint16_t sFmt = s->_nmPixelFormat ? s->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)s->_desc.pixelFormat);
        const uint16_t dFmt = d->_nmPixelFormat ? d->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)d->_desc.pixelFormat);
        const uint32_t bpp = nm_v2_bytes_per_pixel(sFmt);
        if (bpp == 0 || bpp != nm_v2_bytes_per_pixel(dFmt)) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"copyFromTexture mismatched or unsupported pixelFormat");
            }
            return;
        }
        const uint64_t rowBytes = (uint64_t)sourceSize.width * (uint64_t)bpp;
        const uint64_t lastDstRowOff =
            dstBase +
            (uint64_t)(destinationOrigin.y + sourceSize.height - 1u) * (uint64_t)dstPitch +
            (uint64_t)destinationOrigin.x * (uint64_t)bpp;
        if (lastDstRowOff > d->_res.size_bytes || rowBytes > d->_res.size_bytes - lastDstRowOff) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture destination range exceeds backing view");
            }
            return;
        }
        const uint64_t stagePitch = (rowBytes + 63ULL) & ~63ULL;
        const uint64_t stageBytes = ((stagePitch * (uint64_t)sourceSize.height) + 4095ULL) & ~4095ULL;
        NMV2TransientBO *stage = nm_v2_alloc_pooled_staging_bo(_cmdBuf->_device,
                                                               nullptr, 0, (size_t)stageBytes, NO);
        if (!stage || !stage->_res.cpu_ptr) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate staging BO for tiled->RO texture copy");
            }
            return;
        }
        {
            std::vector<NMV2CmdPhysAccess> sAcc;
            nm_v2_append_texture_accesses(sAcc, s, NO);
            if (![_cmdBuf _recordCommandAccesses:sAcc allowSplit:YES outDidSplit:nullptr]) return;
        }
        [_cmdBuf->_retainedObjects addObject:s];
        [_cmdBuf->_retainedObjects addObject:d];
        [_cmdBuf->_retainedObjects addObject:stage];
        const int32_t rc = nm_v2_batch_blit_copy_texture_to_buffer(
            _cmdBuf->_batch,
            s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
            srcSliceOff, (uint32_t)sw, (uint32_t)sh, (uint32_t)s->_bytesPerRow,
            (uint32_t)sourceOrigin.x, (uint32_t)sourceOrigin.y,
            (uint32_t)sourceSize.width, (uint32_t)sourceSize.height,
            stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
            0ULL, (uint32_t)stagePitch);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(rc, @"staged tiled->RO copyFromTexture detile failed");
            }
            return;
        }
        _cmdBuf->_hasGpuCommands = YES;
        NMV2PhysRange dPr{};
        const BOOL hasDPr = nm_v2_texture_effective_phys_range(d, &dPr);
        NSMutableArray<NMV2IoSurfaceShadowRoot *> *writeShadows =
            nm_v2_collect_cpu_blit_shadow_roots_one(d);
        [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_texture_root_token(d)
                                       iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                      srcPhysRange:nullptr
                                      dstPhysRange:(hasDPr ? &dPr : nullptr)
                                   readShadowRoots:nil
                                  writeShadowRoots:writeShadows
                                             block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
            if (!st || !st->_dev || !stage->_res.cpu_ptr || !d->_res.cpu_ptr) {
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred staged tiled->RO copy unavailable");
                return NO;
            }
            const int32_t prepRc = nm_v2_resource_prepare_cpu_read(
                st->_dev, stage->_res.token_id, stage->_res.token_generation,
                stage->_res.token_kind, stage->_res.token_flags);
            if (prepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on staged tiled->RO blit");
                return NO;
            }
            std::vector<NMV2PhysRange> dstRanges;
            if (hasDPr) dstRanges.push_back(dPr);
            std::vector<NmV2ResourceInfo> dstTokens;
            if (d->_res.token_id != 0) dstTokens.push_back(d->_res);
            NMV2DirectRootCpuScope cpuScope{};
            const int32_t dstPrepRc = [st _beginDirectCpuCacheScopeForRanges:dstRanges
                                                                 extraTokens:dstTokens
                                                                 skipLeaseId:selfLeaseId
                                                                  isCpuWrite:YES
                                                            doPrepareCpuRead:YES
                                                                    outScope:&cpuScope
                                                                 outHasAlias:nullptr];
            if (dstPrepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(dstPrepRc, @"prepare_cpu_read failed on staged tiled->RO blit dst");
                return NO;
            }
            if (d->_iosurface && IOSurfaceLock(d->_iosurface, 0, nullptr) != kIOReturnSuccess) {
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on RO blit destination");
                return NO;
            }
            const uint8_t *sp = (const uint8_t *)stage->_res.cpu_ptr;
            uint8_t *dp = (uint8_t *)d->_res.cpu_ptr + dstBase;
            for (NSUInteger y = 0; y < sourceSize.height; ++y) {
                const uint64_t dOff = (uint64_t)(destinationOrigin.y + y) * (uint64_t)dstPitch +
                                      (uint64_t)destinationOrigin.x * (uint64_t)bpp;
                memcpy(dp + dOff, sp + y * stagePitch, (size_t)rowBytes);
            }
            if (d->_iosurface) IOSurfaceUnlock(d->_iosurface, 0, nullptr);
            if (hasDPr) {
                [st _invalidateShadowRootsOverlappingRange:dPr];
            }
            [st _endDirectCpuCacheScope:cpuScope writeRanges:dstRanges writeExtraTokens:dstTokens];
            return YES;
        }];
        return;
    }

    // D2-P0.5b: Sub-rect / dynamic-resolution-scaling copy between 1x D32FS8 TILE6_3 surfaces
    // (opt-in via NATIVE_METAL_ENABLE_D32FS8_COPY=1 for safe A/B testing).
    const BOOL sEnableD32FS8Copy = nm_v2_cfg()->enable_d32fs8_copy ? YES : NO;
    if (sEnableD32FS8Copy &&
        sFmtFast == NM_FMT_DEPTH32_FLOAT_STENCIL8 && dFmtFast == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
        s->_layout == NM_LAYOUT_TILED_6_3 && d->_layout == NM_LAYOUT_TILED_6_3 &&
        sSamples == 1u && dSamples == 1u && !d->_gpuReadOnly &&
        sourceLevel == 0 && destinationLevel == 0 &&
        sourceOrigin.z == 0 && destinationOrigin.z == 0 && sourceSize.depth == 1) {
        id<MTLTexture> sD32 = [s newTextureViewWithPixelFormat:MTLPixelFormatDepth32Float
                                                   textureType:MTLTextureType2D
                                                        levels:NSMakeRange(0, 1)
                                                        slices:NSMakeRange(sourceSlice, 1)];
        id<MTLTexture> dD32 = [d newTextureViewWithPixelFormat:MTLPixelFormatDepth32Float
                                                   textureType:MTLTextureType2D
                                                        levels:NSMakeRange(0, 1)
                                                        slices:NSMakeRange(destinationSlice, 1)];
        id<MTLTexture> sS8 = [s newTextureViewWithPixelFormat:(MTLPixelFormat)261 /* MTLPixelFormatX32_Stencil8 */
                                                  textureType:MTLTextureType2D
                                                       levels:NSMakeRange(0, 1)
                                                       slices:NSMakeRange(sourceSlice, 1)];
        id<MTLTexture> dS8 = [d newTextureViewWithPixelFormat:(MTLPixelFormat)261 /* MTLPixelFormatX32_Stencil8 */
                                                  textureType:MTLTextureType2D
                                                       levels:NSMakeRange(0, 1)
                                                       slices:NSMakeRange(destinationSlice, 1)];
        if (sD32 && dD32 && sS8 && dS8) {
            [self copyFromTexture:sD32 sourceSlice:0 sourceLevel:0 sourceOrigin:sourceOrigin sourceSize:sourceSize
                        toTexture:dD32 destinationSlice:0 destinationLevel:0 destinationOrigin:destinationOrigin];
            [self copyFromTexture:sS8 sourceSlice:0 sourceLevel:0 sourceOrigin:sourceOrigin sourceSize:sourceSize
                        toTexture:dS8 destinationSlice:0 destinationLevel:0 destinationOrigin:destinationOrigin];
            return;
        }
    }

    // Sub-rect copy where either side is tiled/UBWC (glyph/image atlas updates, canvas blits): detile the
    // source region into a 64B-pitched staging BO with the A2D blit, then blit the staging BO into the
    // destination region. The planner orders the two blits through the staging BO's write->read hazard.
    if ((s->_layout != NM_LAYOUT_LINEAR || d->_layout != NM_LAYOUT_LINEAR) &&
        [self _stagedTiledCopyFromTexture:s sourceSlice:sourceSlice sourceLevel:sourceLevel
                             sourceOrigin:sourceOrigin sourceSize:sourceSize
                                toTexture:d destinationSlice:destinationSlice
                         destinationLevel:destinationLevel destinationOrigin:destinationOrigin]) {
        return;
    }

    // D2-P0.5: Non-zero origin / mip / slice / 3D depth / sub-rect copy.
    // Stage 1x non-D32FS8 tiled/UBWC sub-rect/slice/view copies through a 64B-aligned transient BO
    // using A2D detile (T2B) -> A2D tile (B2T) so UBWC/TILE6_3/Linear mixes all work seamlessly!
    if ((s->_layout != NM_LAYOUT_LINEAR || d->_layout != NM_LAYOUT_LINEAR) &&
        !d->_gpuReadOnly && !isMsaaOrDsCopy && sourceSize.depth == 1 &&
        sourceOrigin.z == 0 && destinationOrigin.z == 0 &&
        (s->_layout == NM_LAYOUT_LINEAR || sourceLevel == 0) &&
        (d->_layout == NM_LAYOUT_LINEAR || destinationLevel == 0)) {
        uint64_t srcOff = 0, dstOff = 0;
        NSUInteger sPitch = s->_bytesPerRow, sw = s->_desc.width, sh = s->_desc.height;
        NSUInteger dPitch = d->_bytesPerRow, dw = d->_desc.width, dh = d->_desc.height;
        BOOL srcOk = YES, dstOk = YES;
        if (s->_layout == NM_LAYOUT_LINEAR) {
            srcOk = [s _resolveMipLevel:sourceLevel slice:sourceSlice outOffset:&srcOff outPitch:&sPitch outWidth:&sw outHeight:&sh];
        } else {
            srcOff = (uint64_t)sourceSlice * (uint64_t)s->_layerSizeBytes;
            if (sourceSlice > 0 && s->_layerSizeBytes == 0u) srcOk = NO;
        }
        if (d->_layout == NM_LAYOUT_LINEAR) {
            dstOk = [d _resolveMipLevel:destinationLevel slice:destinationSlice outOffset:&dstOff outPitch:&dPitch outWidth:&dw outHeight:&dh];
        } else {
            dstOff = (uint64_t)destinationSlice * (uint64_t)d->_layerSizeBytes;
            if (destinationSlice > 0 && d->_layerSizeBytes == 0u) dstOk = NO;
        }
        const uint32_t bpp = nm_v2_block_size_bytes(sFmtFast);
        const uint32_t bw = nm_v2_block_width(sFmtFast);
        const uint32_t bh = nm_v2_block_height(sFmtFast);
        if (srcOk && dstOk && bpp > 0 && bpp == nm_v2_block_size_bytes(dFmtFast) &&
            srcOff < s->_res.size_bytes && dstOff < d->_res.size_bytes) {
            const uint64_t copyBx = ((uint64_t)sourceSize.width + bw - 1u) / bw;
            const uint64_t copyBy = ((uint64_t)sourceSize.height + bh - 1u) / bh;
            const uint64_t rowBytes = copyBx * (uint64_t)bpp;
            const uint64_t stagePitch = (rowBytes + 63ULL) & ~63ULL;
            const uint64_t stageBytes = ((stagePitch * copyBy) + 4095ULL) & ~4095ULL;
            NMV2TransientBO *stage = nm_v2_alloc_pooled_staging_bo(_cmdBuf->_device,
                                                                   nullptr, 0, (size_t)stageBytes, NO);
            if (stage && stage->_res.token_id != 0) {
                std::vector<NMV2CmdPhysAccess> acc;
                nm_v2_append_texture_accesses(acc, s, NO);
                nm_v2_append_texture_accesses(acc, d, YES);
                if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
                [_cmdBuf->_retainedObjects addObject:s];
                [_cmdBuf->_retainedObjects addObject:d];
                [_cmdBuf->_retainedObjects addObject:stage];
                const int32_t rc1 = nm_v2_batch_blit_copy_texture_to_buffer(
                    _cmdBuf->_batch,
                    s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
                    srcOff, (uint32_t)sw, (uint32_t)sh, (uint32_t)sPitch,
                    (uint32_t)sourceOrigin.x, (uint32_t)sourceOrigin.y,
                    (uint32_t)sourceSize.width, (uint32_t)sourceSize.height,
                    stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
                    0ULL, (uint32_t)stagePitch);
                if (rc1 == NM_V2_OK) {
                    const int32_t rc2 = nm_v2_batch_blit_copy_buffer_to_texture(
                        _cmdBuf->_batch,
                        stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
                        0ULL, (uint32_t)stagePitch,
                        d->_res.token_id, d->_res.token_generation, d->_res.token_kind, d->_res.token_flags,
                        dstOff, (uint32_t)dw, (uint32_t)dh, (uint32_t)dPitch,
                        (uint32_t)destinationOrigin.x, (uint32_t)destinationOrigin.y,
                        (uint32_t)sourceSize.width, (uint32_t)sourceSize.height);
                    if (rc2 == NM_V2_OK) {
                        _cmdBuf->_hasGpuCommands = YES;
                        return;
                    }
                }
            }
        }
    }
    if (s->_layout != NM_LAYOUT_LINEAR || d->_layout != NM_LAYOUT_LINEAR ||
        (s->_desc && s->_desc.sampleCount > 1) || (d->_desc && d->_desc.sampleCount > 1)) {
        nm_v2_diag_logf("copyFromTexture unsupported s=(fmt=%u lay=%u %lux%lu mip=%lu sl=%lu orig=%lu,%lu,%lu) d=(fmt=%u lay=%u %lux%lu mip=%lu sl=%lu orig=%lu,%lu,%lu) sz=%lux%lux%lu",
                        sFmtFast, s->_layout, (unsigned long)s->_desc.width, (unsigned long)s->_desc.height, (unsigned long)sourceLevel, (unsigned long)sourceSlice,
                        (unsigned long)sourceOrigin.x, (unsigned long)sourceOrigin.y, (unsigned long)sourceOrigin.z,
                        dFmtFast, d->_layout, (unsigned long)d->_desc.width, (unsigned long)d->_desc.height, (unsigned long)destinationLevel, (unsigned long)destinationSlice,
                        (unsigned long)destinationOrigin.x, (unsigned long)destinationOrigin.y, (unsigned long)destinationOrigin.z,
                        (unsigned long)sourceSize.width, (unsigned long)sourceSize.height, (unsigned long)sourceSize.depth);
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"sub-rect/mip/slice copyFromTexture on tiled/UBWC/MSAA texture is unsupported");
        }
        return;
    }
    uint64_t srcBase = 0, dstBase = 0;
    NSUInteger srcPitch = 0, sw = 0, sh = 0, dstPitch = 0, dw = 0, dh = 0;
    if (![s _resolveMipLevel:sourceLevel slice:sourceSlice outOffset:&srcBase outPitch:&srcPitch
                    outWidth:&sw outHeight:&sh] ||
        ![d _resolveMipLevel:destinationLevel slice:destinationSlice outOffset:&dstBase outPitch:&dstPitch
                    outWidth:&dw outHeight:&dh]) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture mip level or slice out of range");
        }
        return;
    }
    const NSUInteger sd = (s->_desc && s->_desc.textureType == MTLTextureType3D)
        ? ((s->_desc.depth >> sourceLevel) ? (s->_desc.depth >> sourceLevel) : 1) : 1;
    const NSUInteger dd = (d->_desc && d->_desc.textureType == MTLTextureType3D)
        ? ((d->_desc.depth >> destinationLevel) ? (d->_desc.depth >> destinationLevel) : 1) : 1;
    if (sourceOrigin.x > sw || sourceSize.width > sw - sourceOrigin.x ||
        sourceOrigin.y > sh || sourceSize.height > sh - sourceOrigin.y ||
        sourceOrigin.z > sd || sourceSize.depth > sd - sourceOrigin.z ||
        destinationOrigin.x > dw || sourceSize.width > dw - destinationOrigin.x ||
        destinationOrigin.y > dh || sourceSize.height > dh - destinationOrigin.y ||
        destinationOrigin.z > dd || sourceSize.depth > dd - destinationOrigin.z) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture source or destination region out of bounds");
        }
        return;
    }
    const uint16_t sFmt = s->_nmPixelFormat ? s->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)s->_desc.pixelFormat);
    const uint16_t dFmt = d->_nmPixelFormat ? d->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)d->_desc.pixelFormat);
    const uint32_t bw = nm_v2_block_width(sFmt);
    const uint32_t bh = nm_v2_block_height(sFmt);
    const uint32_t bpp = nm_v2_block_size_bytes(sFmt);
    if (bpp == 0 || bpp != nm_v2_block_size_bytes(dFmt) ||
        nm_v2_is_bc_format(sFmt) != nm_v2_is_bc_format(dFmt)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"copyFromTexture mismatched or unsupported pixelFormat");
        }
        return;
    }
    if ((bw > 1u && ((sourceOrigin.x % bw) != 0u || (destinationOrigin.x % bw) != 0u)) ||
        (bh > 1u && ((sourceOrigin.y % bh) != 0u || (destinationOrigin.y % bh) != 0u))) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture BC origin must be 4x4 aligned");
        }
        return;
    }
    if (!s->_res.cpu_ptr || !d->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"sub-rect linear copyFromTexture requires CPU-mapped textures");
        }
        return;
    }
    const uint64_t copyBx = ((uint64_t)sourceSize.width + (uint64_t)bw - 1ULL) / (uint64_t)bw;
    const uint64_t copyBy = ((uint64_t)sourceSize.height + (uint64_t)bh - 1ULL) / (uint64_t)bh;
    const uint64_t rowBytes = copyBx * (uint64_t)bpp;
    const uint64_t srcSliceStride = [s _sliceStrideForMipLevel:sourceLevel pitch:srcPitch height:sh];
    const uint64_t dstSliceStride = [d _sliceStrideForMipLevel:destinationLevel pitch:dstPitch height:dh];
    [_cmdBuf->_retainedObjects addObject:s];
    [_cmdBuf->_retainedObjects addObject:d];
    NMV2PhysRange sPr{}, dPr{};
    const BOOL hasSPr = nm_v2_texture_effective_phys_range(s, &sPr);
    const BOOL hasDPr = nm_v2_texture_effective_phys_range(d, &dPr);
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *readShadows =
        nm_v2_collect_cpu_blit_shadow_roots_one(s);
    NSMutableArray<NMV2IoSurfaceShadowRoot *> *writeShadows =
        nm_v2_collect_cpu_blit_shadow_roots_one(d);
    [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_texture_root_token(d)
                                   iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                  srcPhysRange:(hasSPr ? &sPr : nullptr)
                                  dstPhysRange:(hasDPr ? &dPr : nullptr)
                               readShadowRoots:readShadows
                              writeShadowRoots:writeShadows
                                         block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
        if (!st || !st->_dev) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred copyFromTexture unavailable");
            return NO;
        }
        NMV2IoSurfaceShadowRoot *sSr = s->_iosurfaceShadowRoot;
        NMV2IoSurfaceShadowRoot *dSr = d->_iosurfaceShadowRoot;
        if ((sSr && sSr->_xr10Planes.format) || (dSr && dSr->_xr10Planes.format)) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"XR10A8 subregion CPU blit unsupported");
            return NO;
        }
        if ((!sSr && !s->_res.cpu_ptr) || (!dSr && !d->_res.cpu_ptr)) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred copyFromTexture cpu_ptr unavailable");
            return NO;
        }
        std::vector<NMV2PhysRange> allRanges;
        std::vector<NMV2PhysRange> dstRanges;
        std::vector<NmV2ResourceInfo> prepTokens;
        std::vector<NmV2ResourceInfo> dstTokens;
        if (sSr) {
            allRanges.push_back(sSr->_physRange);
        } else {
            if (hasSPr) allRanges.push_back(sPr);
            if (s->_res.token_id != 0) prepTokens.push_back(s->_res);
        }
        if (dSr) {
            allRanges.push_back(dSr->_physRange);
            dstRanges.push_back(dSr->_physRange);
        } else {
            if (hasDPr) {
                allRanges.push_back(dPr);
                dstRanges.push_back(dPr);
            }
            if (d->_res.token_id != 0) {
                prepTokens.push_back(d->_res);
                dstTokens.push_back(d->_res);
            }
        }
        NMV2DirectRootCpuScope cpuScope{};
        const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:allRanges
                                                          extraTokens:prepTokens
                                                          skipLeaseId:selfLeaseId
                                                           isCpuWrite:YES
                                                     doPrepareCpuRead:YES
                                                             outScope:&cpuScope
                                                          outHasAlias:nullptr];
        if (prepRc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on copyFromTexture");
            return NO;
        }
        IOSurfaceRef sSurf = sSr ? sSr->_iosurface : [s _effectiveIoSurface];
        IOSurfaceRef dSurf = dSr ? dSr->_iosurface : [d _effectiveIoSurface];
        NMV2IoSurfaceLockPair lockPair{};
        if (!nm_v2_lock_iosurface_pair(sSurf, dSurf, &lockPair)) {
            [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on copyFromTexture");
            return NO;
        }
        const uint8_t *sp = nullptr;
        uint64_t sLimit = 0ULL;
        uint64_t sEffBase = srcBase;
        NSUInteger sEffPitch = srcPitch;
        uint64_t sEffSliceStride = srcSliceStride;
        if (sSr) {
            void *sb = IOSurfaceGetBaseAddress(sSurf);
            const size_t sa = IOSurfaceGetAllocSize(sSurf);
            if (!sb || sSr->_physRange.relOffset > (uint64_t)sa ||
                sSr->_physRange.byteExtent > (uint64_t)sa - sSr->_physRange.relOffset) {
                nm_v2_unlock_iosurface_pair(lockPair);
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"shadowed IOSurface source bounds invalid");
                return NO;
            }
            sp = (const uint8_t *)sb + sSr->_physRange.relOffset;
            sLimit = sSr->_physRange.byteExtent;
            sEffBase = 0ULL;
            sEffPitch = sSr->_origBpr;
            sEffSliceStride = (uint64_t)sSr->_origBpr * (uint64_t)sSr->_planeHeight;
        } else {
            sp = (const uint8_t *)s->_res.cpu_ptr;
            sLimit = s->_res.size_bytes;
        }
        uint8_t *dp = nullptr;
        uint64_t dLimit = 0ULL;
        uint64_t dEffBase = dstBase;
        NSUInteger dEffPitch = dstPitch;
        uint64_t dEffSliceStride = dstSliceStride;
        if (dSr) {
            void *db = IOSurfaceGetBaseAddress(dSurf);
            const size_t da = IOSurfaceGetAllocSize(dSurf);
            if (!db || dSr->_physRange.relOffset > (uint64_t)da ||
                dSr->_physRange.byteExtent > (uint64_t)da - dSr->_physRange.relOffset) {
                nm_v2_unlock_iosurface_pair(lockPair);
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"shadowed IOSurface destination bounds invalid");
                return NO;
            }
            dp = (uint8_t *)db + dSr->_physRange.relOffset;
            dLimit = dSr->_physRange.byteExtent;
            dEffBase = 0ULL;
            dEffPitch = dSr->_origBpr;
            dEffSliceStride = (uint64_t)dSr->_origBpr * (uint64_t)dSr->_planeHeight;
        } else {
            dp = (uint8_t *)d->_res.cpu_ptr;
            dLimit = d->_res.size_bytes;
        }
        // #510 P1 #10 / P2 #18 / F8: Exception-safe row copy using verified physical identity
        // (IOSurfaceID + vm_object_id) and forced bounce copy on unverified host provenance.
        const uint64_t sStartOff = sEffBase + (uint64_t)sourceOrigin.z * sEffSliceStride +
            (uint64_t)(sourceOrigin.y / bh) * (uint64_t)sEffPitch + (uint64_t)(sourceOrigin.x / bw) * (uint64_t)bpp;
        const uint64_t dStartOff = dEffBase + (uint64_t)destinationOrigin.z * dEffSliceStride +
            (uint64_t)(destinationOrigin.y / bh) * (uint64_t)dEffPitch + (uint64_t)(destinationOrigin.x / bw) * (uint64_t)bpp;
        const NMV2PhysRange effSPr = sSr ? sSr->_physRange : sPr;
        const NMV2PhysRange effDPr = dSr ? dSr->_physRange : dPr;
        BOOL samePhysSurf = NO;
        BOOL forceBounce = NO;
        uint64_t sPhysStart = 0ULL, dPhysStart = 0ULL;
        nm_v2_resolve_copy_phys_backing(
            lockPair.samePhysicalSurface, (sSr != nil || hasSPr), effSPr, sStartOff,
            (dSr != nil || hasDPr), effDPr, dStartOff,
            &samePhysSurf, &sPhysStart, &dPhysStart, &forceBounce);
        const BOOL copyOk = nm_v2_copy_2d_rows_safe(
            dp, dLimit, dStartOff, (uint64_t)dEffPitch, dEffSliceStride, dPhysStart,
            sp, sLimit, sStartOff, (uint64_t)sEffPitch, sEffSliceStride, sPhysStart,
            samePhysSurf, (size_t)rowBytes, (size_t)copyBy, (size_t)sourceSize.depth,
            forceBounce);
        nm_v2_unlock_iosurface_pair(lockPair);
        if (!copyOk) {
            [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"copyFromTexture row copy failed or out of bounds");
            return NO;
        }
        if (dSr) {
            [st->_shadowCond lock];
            dSr->_shadowHasValidData = NO;
            dSr->_directNeedsCpuClean = YES;
            [st->_shadowCond unlock];
        } else if (hasDPr) {
            [st _invalidateShadowRootsOverlappingRange:dPr];
        }
        [st _endDirectCpuCacheScope:cpuScope writeRanges:dstRanges writeExtraTokens:dstTokens];
        return YES;
    }];
}
- (void)copyFromBuffer:(id<MTLBuffer>)sourceBuffer
          sourceOffset:(NSUInteger)sourceOffset
     sourceBytesPerRow:(NSUInteger)sourceBytesPerRow
   sourceBytesPerImage:(NSUInteger)sourceBytesPerImage
            sourceSize:(MTLSize)sourceSize
             toTexture:(id<MTLTexture>)destinationTexture
      destinationSlice:(NSUInteger)destinationSlice
      destinationLevel:(NSUInteger)destinationLevel
     destinationOrigin:(MTLOrigin)destinationOrigin
               options:(MTLBlitOption)options {
    if (![sourceBuffer isKindOfClass:[NMV2Buffer class]] ||
        ![destinationTexture isKindOfClass:[NMV2Texture class]] ||
        !_cmdBuf || !_cmdBuf->_batch || sourceSize.width == 0 || sourceSize.height == 0 ||
        sourceSize.depth == 0) {
        if (options != MTLBlitOptionNone && _cmdBuf) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromBuffer:toTexture: non-default MTLBlitOption is unsupported");
            }
        }
        return;
    }
    NMV2Buffer *s = (NMV2Buffer *)sourceBuffer;
    NMV2Texture *d = (NMV2Texture *)destinationTexture;
    if (s->_res.token_id == 0 || d->_res.token_id == 0) return;
    if (d->_isImmutableGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                            @"copyFromBuffer:toTexture: cannot write immutable read-only destination texture");
        }
        return;
    }
    if (d->_desc && d->_desc.sampleCount > 1) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromBuffer:toTexture: MSAA textures are unsupported");
        }
        return;
    }
    const uint16_t fmt = d->_nmPixelFormat ? d->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)d->_desc.pixelFormat);
    if (fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        const BOOL wantDepth = (options == MTLBlitOptionDepthFromDepthStencil);
        const BOOL wantStencil = (options == MTLBlitOptionStencilFromDepthStencil);
        if ((wantDepth || wantStencil) &&
            d->_layout == NM_LAYOUT_TILED_6_3 &&
            destinationLevel == 0 && destinationOrigin.z == 0 && sourceSize.depth == 1) {
            const MTLPixelFormat viewMtlFmt = wantDepth
                ? MTLPixelFormatDepth32Float
                : (MTLPixelFormat)261 /* MTLPixelFormatX32_Stencil8 */;
            id<MTLTexture> planeView = [d newTextureViewWithPixelFormat:viewMtlFmt
                                                            textureType:MTLTextureType2D
                                                                 levels:NSMakeRange(0, 1)
                                                                 slices:NSMakeRange(destinationSlice, 1)];
            if (planeView) {
                [self copyFromBuffer:sourceBuffer sourceOffset:sourceOffset
                   sourceBytesPerRow:sourceBytesPerRow sourceBytesPerImage:sourceBytesPerImage
                          sourceSize:sourceSize toTexture:planeView
                    destinationSlice:0 destinationLevel:0 destinationOrigin:destinationOrigin
                             options:MTLBlitOptionNone];
                return;
            }
        }
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromBuffer:toTexture: combined Depth32Float_Stencil8 requires TILE6_3 level 0 with DepthFromDepthStencil or StencilFromDepthStencil");
        }
        return;
    }
    if (fmt == NM_FMT_DEPTH16_UNORM || fmt == NM_FMT_DEPTH32_FLOAT) {
        if (options != MTLBlitOptionNone && options != MTLBlitOptionDepthFromDepthStencil) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromBuffer:toTexture: unsupported MTLBlitOption for depth texture");
            }
            return;
        }
    } else if (fmt == NM_FMT_STENCIL8) {
        if (options != MTLBlitOptionNone && options != MTLBlitOptionStencilFromDepthStencil) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromBuffer:toTexture: unsupported MTLBlitOption for stencil texture");
            }
            return;
        }
    } else if (fmt == NM_FMT_DEPTH24_STENCIL8) {
        // Packed Z24+S8 words copy whole (options == None); aspect-selective buffer copies are
        // not defined for this format here (use an X24_Stencil8 view texture copy instead).
        if (options != MTLBlitOptionNone) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromBuffer:toTexture: MTLBlitOption is unsupported for Depth24Stencil8");
            }
            return;
        }
    } else if (options != MTLBlitOptionNone) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromBuffer:toTexture: non-default MTLBlitOption is unsupported");
        }
        return;
    }
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    if (bpp == 0) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"copyFromBuffer:toTexture: unsupported pixelFormat");
        }
        return;
    }
    if ((bw > 1u && (destinationOrigin.x % bw) != 0u) || (bh > 1u && (destinationOrigin.y % bh) != 0u)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: BC destination origin must be 4x4 aligned");
        }
        return;
    }
    uint64_t mipOff = 0;
    NSUInteger texPitch = 0, lw = 0, lh = 0;
    if (d->_layout == NM_LAYOUT_UBWC_4 || d->_layout == NM_LAYOUT_TILED_6_3) {
        const BOOL allowTiledSlice =
            (d->_layout == NM_LAYOUT_TILED_6_3 && destinationSlice > 0 && d->_layerSizeBytes > 0u &&
             destinationSlice < nm_v2_total_slices_for_desc(d->_desc));
        if (destinationLevel != 0 || (destinationSlice != 0 && !allowTiledSlice) ||
            destinationOrigin.z != 0 || sourceSize.depth != 1) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromBuffer:toTexture: non-zero mip/slice/3D on tiled/UBWC texture unsupported");
            }
            return;
        }
        mipOff = allowTiledSlice ? ((uint64_t)destinationSlice * (uint64_t)d->_layerSizeBytes) : 0ULL;
        if (mipOff >= d->_res.size_bytes) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                @"copyFromBuffer:toTexture: tiled slice offset out of range");
            }
            return;
        }
        texPitch = d->_bytesPerRow;
        lw = d->_desc.width;
        lh = d->_desc.height;
    } else if (![d _resolveMipLevel:destinationLevel slice:destinationSlice outOffset:&mipOff
                           outPitch:&texPitch outWidth:&lw outHeight:&lh]) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: mip level or slice out of range");
        }
        return;
    }
    const NSUInteger ld = (d->_desc && d->_desc.textureType == MTLTextureType3D)
        ? ((d->_desc.depth >> destinationLevel) ? (d->_desc.depth >> destinationLevel) : 1)
        : 1;
    if (destinationOrigin.x > lw || sourceSize.width > lw - destinationOrigin.x ||
        destinationOrigin.y > lh || sourceSize.height > lh - destinationOrigin.y ||
        destinationOrigin.z > ld || sourceSize.depth > ld - destinationOrigin.z) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: destination rect out of bounds");
        }
        return;
    }
    const uint64_t copyBx = ((uint64_t)sourceSize.width + (uint64_t)bw - 1ULL) / (uint64_t)bw;
    const uint64_t copyBy = ((uint64_t)sourceSize.height + (uint64_t)bh - 1ULL) / (uint64_t)bh;
    const uint64_t dstBx = (uint64_t)(destinationOrigin.x / bw);
    const uint64_t dstBy = (uint64_t)(destinationOrigin.y / bh);
    const uint64_t rowBytes = copyBx * (uint64_t)bpp;
    const uint64_t effBpr = sourceBytesPerRow ? (uint64_t)sourceBytesPerRow : rowBytes;
    if (effBpr < rowBytes || effBpr > UINT32_MAX || sourceOffset > s->_length) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: invalid sourceBytesPerRow or offset");
        }
        return;
    }
    const uint64_t sliceSpan = (copyBy > 1)
        ? ((copyBy - 1u) * effBpr + rowBytes)
        : rowBytes;
    const uint64_t effBpi = sourceBytesPerImage
        ? (uint64_t)sourceBytesPerImage
        : (effBpr * copyBy);
    if (sourceSize.depth > 1 && effBpi < sliceSpan) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: invalid sourceBytesPerImage");
        }
        return;
    }
    const uint64_t totalSrcSpan = (sourceSize.depth > 1)
        ? ((uint64_t)(sourceSize.depth - 1u) * effBpi + sliceSpan)
        : sliceSpan;
    if (totalSrcSpan > (uint64_t)(s->_length - sourceOffset)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromBuffer:toTexture: source buffer range out of bounds");
        }
        return;
    }
    const uint64_t texSliceStride = [d _sliceStrideForMipLevel:destinationLevel pitch:texPitch height:lh];
    [_cmdBuf->_retainedObjects addObject:s];
    [_cmdBuf->_retainedObjects addObject:d];

    // Check if ALL Z-slices satisfy GPU alignment.
    BOOL allGpuAligned = YES;
    for (NSUInteger z = 0; z < sourceSize.depth; ++z) {
        const uint64_t zSrcOff = (uint64_t)sourceOffset + (uint64_t)z * effBpi;
        const uint64_t zTexOff = mipOff + (uint64_t)(destinationOrigin.z + z) * texSliceStride;
        const BOOL a2dAligned =
            (((s->_res.gpu_va + zSrcOff) & 63ULL) == 0ULL) &&
            ((effBpr & 63ULL) == 0ULL) &&
            (((d->_res.gpu_va + zTexOff) & 63ULL) == 0ULL) &&
            (((uint64_t)texPitch & 63ULL) == 0ULL);
        const BOOL m2mAligned =
            (d->_layout == NM_LAYOUT_LINEAR) &&
            (((s->_res.gpu_va + zSrcOff) & 3ULL) == 0ULL) &&
            ((effBpr & 3ULL) == 0ULL) &&
            (((d->_res.gpu_va + zTexOff) & 3ULL) == 0ULL) &&
            (((uint64_t)texPitch & 3ULL) == 0ULL) &&
            (((dstBx * (uint64_t)bpp) & 3ULL) == 0ULL) &&
            ((rowBytes & 3ULL) == 0ULL);
        if (!a2dAligned && !m2mAligned) {
            allGpuAligned = NO;
            break;
        }
    }

    if (allGpuAligned && !d->_gpuReadOnly) {
        // #510 P1 #2 / P2 #14: Use exact accessed buffer sub-range `[sourceOffset, totalSrcSpan)`
        // and record source + destination atomically in one `_recordCommandAccesses:` call!
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_buffer_subrange_access(acc, s, (uint64_t)sourceOffset, totalSrcSpan, NO);
        nm_v2_append_texture_accesses(acc, d, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
        for (NSUInteger z = 0; z < sourceSize.depth; ++z) {
            const uint64_t zSrcOff = (uint64_t)sourceOffset + (uint64_t)z * effBpi;
            const uint64_t zTexOff = mipOff + (uint64_t)(destinationOrigin.z + z) * texSliceStride;
            if (zTexOff >= d->_res.size_bytes) {
                nm_v2_diag_logf("B2T-OOB zTexOff=%llu boSz=%llu mipOff=%llu z=%lu+%lu stride=%llu lvl=%lu sl=%lu desc=(%lux%lux%lu arr=%lu mips=%lu type=%lu) baseMip=%lu hasMip=%d laySz=%u",
                                (unsigned long long)zTexOff, (unsigned long long)d->_res.size_bytes,
                                (unsigned long long)mipOff, (unsigned long)destinationOrigin.z, (unsigned long)z,
                                (unsigned long long)texSliceStride, (unsigned long)destinationLevel, (unsigned long)destinationSlice,
                                (unsigned long)d->_desc.width, (unsigned long)d->_desc.height, (unsigned long)d->_desc.depth,
                                (unsigned long)d->_desc.arrayLength, (unsigned long)d->_desc.mipmapLevelCount,
                                (unsigned long)d->_desc.textureType, (unsigned long)d->_baseMipLevel,
                                (int)d->_hasMipLayout, (unsigned)d->_layerSizeBytes);
            }
            const int32_t rc = nm_v2_batch_blit_copy_buffer_to_texture(
                _cmdBuf->_batch,
                s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
                zSrcOff, (uint32_t)effBpr,
                d->_res.token_id, d->_res.token_generation, d->_res.token_kind, d->_res.token_flags,
                zTexOff, (uint32_t)lw, (uint32_t)lh, (uint32_t)texPitch,
                (uint32_t)destinationOrigin.x, (uint32_t)destinationOrigin.y,
                (uint32_t)sourceSize.width, (uint32_t)sourceSize.height);
            if (rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(rc, @"nm_v2_batch_blit_copy_buffer_to_texture failed");
                }
                return;
            }
        }
        _cmdBuf->_hasGpuCommands = YES;
        return;
    }

    if (!s->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"unaligned copyFromBuffer:toTexture: requires CPU-mapped source buffer");
        }
        return;
    }

    // D2-P0.4 + #510: Defer CPU copy into ordered commit segment (never mutate before commit!).
    if (d->_layout == NM_LAYOUT_LINEAR && (d->_iosurfaceShadowRoot || d->_res.cpu_ptr) &&
        (!d->_iosurfaceShadowRoot || !d->_iosurfaceShadowRoot->_xr10Planes.format)) {
        if (!d->_iosurfaceShadowRoot) {
            const uint64_t lastDstOff =
                mipOff +
                (uint64_t)(destinationOrigin.z + sourceSize.depth - 1u) * texSliceStride +
                (dstBy + copyBy - 1u) * (uint64_t)texPitch +
                dstBx * (uint64_t)bpp;
            if (lastDstOff > d->_res.size_bytes || rowBytes > d->_res.size_bytes - lastDstOff) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                    @"copyFromBuffer:toTexture: destination range exceeds backing view");
                }
                return;
            }
        }
        NMV2PhysRange sSubPr{}, dPr{};
        const BOOL hasSSubPr = nm_v2_buffer_sub_phys_range(s, (uint64_t)sourceOffset, totalSrcSpan, &sSubPr);
        const BOOL hasDPr = nm_v2_texture_effective_phys_range(d, &dPr);
        NSMutableArray<NMV2IoSurfaceShadowRoot *> *writeShadows =
            nm_v2_collect_cpu_blit_shadow_roots_one(d);
        [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_texture_root_token(d)
                                       iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                      srcPhysRange:(hasSSubPr ? &sSubPr : nullptr)
                                      dstPhysRange:(hasDPr ? &dPr : nullptr)
                                   readShadowRoots:nil
                                  writeShadowRoots:writeShadows
                                             block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
            NMV2IoSurfaceShadowRoot *dSr = d->_iosurfaceShadowRoot;
            if (!st || !st->_dev || !s->_res.cpu_ptr || (!dSr && !d->_res.cpu_ptr)) {
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred buffer->texture unavailable");
                return NO;
            }
            std::vector<NMV2PhysRange> allRanges;
            std::vector<NMV2PhysRange> dstRanges;
            std::vector<NmV2ResourceInfo> prepTokens;
            std::vector<NmV2ResourceInfo> dstTokens;
            if (hasSSubPr) allRanges.push_back(sSubPr);
            if (s->_res.token_id != 0) prepTokens.push_back(s->_res);
            if (dSr) {
                allRanges.push_back(dSr->_physRange);
                dstRanges.push_back(dSr->_physRange);
            } else {
                if (hasDPr) {
                    allRanges.push_back(dPr);
                    dstRanges.push_back(dPr);
                }
                if (d->_res.token_id != 0) {
                    prepTokens.push_back(d->_res);
                    dstTokens.push_back(d->_res);
                }
            }
            NMV2DirectRootCpuScope cpuScope{};
            const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:allRanges
                                                              extraTokens:prepTokens
                                                              skipLeaseId:selfLeaseId
                                                               isCpuWrite:YES
                                                         doPrepareCpuRead:YES
                                                                 outScope:&cpuScope
                                                              outHasAlias:nullptr];
            if (prepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on copyFromBuffer:toTexture:");
                return NO;
            }
            IOSurfaceRef sSurf = s->_iosurface;
            IOSurfaceRef dSurf = dSr ? dSr->_iosurface : [d _effectiveIoSurface];
            NMV2IoSurfaceLockPair lockPair{};
            if (!nm_v2_lock_iosurface_pair(sSurf, dSurf, &lockPair)) {
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on copyFromBuffer:toTexture:");
                return NO;
            }
            BOOL copyOk = NO;
            if (dSr) {
                void *db = IOSurfaceGetBaseAddress(dSurf);
                const size_t da = IOSurfaceGetAllocSize(dSurf);
                const size_t lastDstY = (size_t)(destinationOrigin.y + sourceSize.height - 1u);
                const uint64_t xOff = (uint64_t)destinationOrigin.x * (uint64_t)bpp;
                const size_t lastRowLim = (lastDstY + 1u < dSr->_planeHeight) ? dSr->_origBpr : dSr->_lastRowCopyBytes;
                if (db && dSr->_physRange.relOffset <= (uint64_t)da &&
                    dSr->_physRange.byteExtent <= (uint64_t)da - dSr->_physRange.relOffset &&
                    destinationOrigin.z == 0 && sourceSize.depth == 1 &&
                    lastDstY < dSr->_planeHeight && xOff <= (uint64_t)lastRowLim &&
                    rowBytes <= (uint64_t)lastRowLim - xOff) {
                    uint8_t *dstPlane = (uint8_t *)db + dSr->_physRange.relOffset;
                    const uint64_t dStartOff = (uint64_t)destinationOrigin.y * (uint64_t)dSr->_origBpr + xOff;
                    BOOL samePhysSurf = NO;
                    BOOL forceBounce = NO;
                    uint64_t sPhysStart = 0ULL, dPhysStart = 0ULL;
                    nm_v2_resolve_copy_phys_backing(
                        lockPair.samePhysicalSurface, hasSSubPr, sSubPr, 0ULL,
                        YES, dSr->_physRange, dStartOff,
                        &samePhysSurf, &sPhysStart, &dPhysStart, &forceBounce);
                    copyOk = nm_v2_copy_2d_rows_safe(
                        dstPlane, dSr->_physRange.byteExtent, dStartOff, (uint64_t)dSr->_origBpr, 0ULL, dPhysStart,
                        (const uint8_t *)s->_res.cpu_ptr, (uint64_t)s->_length, (uint64_t)sourceOffset,
                        effBpr, effBpi, sPhysStart, samePhysSurf,
                        (size_t)rowBytes, (size_t)sourceSize.height, 1u, forceBounce);
                }
            } else {
                const uint64_t dStartOff = mipOff + (uint64_t)destinationOrigin.z * texSliceStride +
                    dstBy * (uint64_t)texPitch + dstBx * (uint64_t)bpp;
                BOOL samePhysSurf = NO;
                BOOL forceBounce = NO;
                uint64_t sPhysStart = 0ULL, dPhysStart = 0ULL;
                nm_v2_resolve_copy_phys_backing(
                    lockPair.samePhysicalSurface, hasSSubPr, sSubPr, 0ULL,
                    hasDPr, dPr, dStartOff,
                    &samePhysSurf, &sPhysStart, &dPhysStart, &forceBounce);
                copyOk = nm_v2_copy_2d_rows_safe(
                    (uint8_t *)d->_res.cpu_ptr, d->_res.size_bytes, dStartOff, (uint64_t)texPitch, texSliceStride, dPhysStart,
                    (const uint8_t *)s->_res.cpu_ptr, (uint64_t)s->_length, (uint64_t)sourceOffset,
                    effBpr, effBpi, sPhysStart, samePhysSurf,
                    (size_t)rowBytes, (size_t)copyBy, (size_t)sourceSize.depth, forceBounce);
            }
            nm_v2_unlock_iosurface_pair(lockPair);
            if (!copyOk) {
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"copyFromBuffer:toTexture: row copy failed or out of bounds");
                return NO;
            }
            if (dSr) {
                [st->_shadowCond lock];
                dSr->_shadowHasValidData = NO;
                dSr->_directNeedsCpuClean = YES;
                [st->_shadowCond unlock];
            } else if (hasDPr) {
                [st _invalidateShadowRootsOverlappingRange:dPr];
            }
            [st _endDirectCpuCacheScope:cpuScope writeRanges:dstRanges writeExtraTokens:dstTokens];
            return YES;
        }];
        return;
    }

    // Unaligned upload into UBWC_4 / TILED_6_3 texture: defer packing s -> 64B-aligned staging BO
    // until commit, then issue hardware A2D CP_BLIT stage -> tiled/UBWC texture in the next segment!
    const uint64_t stagePitch = (rowBytes + 63ULL) & ~63ULL;
    const uint64_t stageBytes = ((stagePitch * (uint64_t)sourceSize.height) + 4095ULL) & ~4095ULL;
    NMV2TransientBO *stage = nm_v2_alloc_pooled_staging_bo(_cmdBuf->_device,
                                                           nullptr, 0, (size_t)stageBytes, NO);
    if (!stage || !stage->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate staging BO for buffer->texture copy");
        }
        return;
    }
    [_cmdBuf->_retainedObjects addObject:stage];
    NMV2PhysRange sSubStage{};
    const BOOL hasSSubStage = nm_v2_buffer_sub_phys_range(s, (uint64_t)sourceOffset, totalSrcSpan, &sSubStage);
    if (![_cmdBuf _appendDeferredCpuBlitToRootToken:stage->_res.token_id
                                        iosurfaceId:0u
                                       srcPhysRange:(hasSSubStage ? &sSubStage : nullptr)
                                       dstPhysRange:nullptr
                                    readShadowRoots:nil
                                   writeShadowRoots:nil
                                              block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
        if (!st || !st->_dev || !s->_res.cpu_ptr || !stage->_res.cpu_ptr) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred staging pack unavailable");
            return NO;
        }
        std::vector<NMV2PhysRange> srcRanges;
        if (hasSSubStage) srcRanges.push_back(sSubStage);
        std::vector<NmV2ResourceInfo> srcTokens;
        if (s->_res.token_id != 0) srcTokens.push_back(s->_res);
        NMV2DirectRootCpuScope cpuScope{};
        const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:srcRanges
                                                          extraTokens:srcTokens
                                                          skipLeaseId:selfLeaseId
                                                           isCpuWrite:NO
                                                     doPrepareCpuRead:YES
                                                             outScope:&cpuScope
                                                          outHasAlias:nullptr];
        if (prepRc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on deferred staging pack");
            return NO;
        }
        if (s->_iosurface && IOSurfaceLock(s->_iosurface, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
            [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock(RO) failed on deferred staging pack");
            return NO;
        }
        const uint8_t *srcBase = (const uint8_t *)s->_res.cpu_ptr + sourceOffset;
        uint8_t *stageBase = (uint8_t *)stage->_res.cpu_ptr;
        for (NSUInteger y = 0; y < sourceSize.height; ++y) {
            memcpy(stageBase + y * stagePitch, srcBase + y * effBpr, (size_t)rowBytes);
        }
        if (s->_iosurface) IOSurfaceUnlock(s->_iosurface, kIOSurfaceLockReadOnly, nullptr);
        [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
        nm_v2_resource_mark_cpu_written(st->_dev, stage->_res.token_id, stage->_res.token_generation,
                                        stage->_res.token_kind, stage->_res.token_flags);
        return YES;
    }]) {
        return;
    }
    {
        std::vector<NMV2CmdPhysAccess> dAcc;
        nm_v2_append_texture_accesses(dAcc, d, YES);
        if (![_cmdBuf _recordCommandAccesses:dAcc allowSplit:YES outDidSplit:nullptr]) return;
    }
    const int32_t rc = nm_v2_batch_blit_copy_buffer_to_texture(
        _cmdBuf->_batch,
        stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
        0ULL, (uint32_t)stagePitch,
        d->_res.token_id, d->_res.token_generation, d->_res.token_kind, d->_res.token_flags,
        mipOff, (uint32_t)lw, (uint32_t)lh, (uint32_t)texPitch,
        (uint32_t)destinationOrigin.x, (uint32_t)destinationOrigin.y,
        (uint32_t)sourceSize.width, (uint32_t)sourceSize.height);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(rc, @"staged nm_v2_batch_blit_copy_buffer_to_texture failed");
        }
        return;
    }
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)copyFromBuffer:(id<MTLBuffer>)sourceBuffer
          sourceOffset:(NSUInteger)sourceOffset
     sourceBytesPerRow:(NSUInteger)sourceBytesPerRow
   sourceBytesPerImage:(NSUInteger)sourceBytesPerImage
            sourceSize:(MTLSize)sourceSize
             toTexture:(id<MTLTexture>)destinationTexture
      destinationSlice:(NSUInteger)destinationSlice
      destinationLevel:(NSUInteger)destinationLevel
     destinationOrigin:(MTLOrigin)destinationOrigin {
    [self copyFromBuffer:sourceBuffer sourceOffset:sourceOffset
       sourceBytesPerRow:sourceBytesPerRow sourceBytesPerImage:sourceBytesPerImage
              sourceSize:sourceSize toTexture:destinationTexture
        destinationSlice:destinationSlice destinationLevel:destinationLevel
       destinationOrigin:destinationOrigin options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
               toBuffer:(id<MTLBuffer>)destinationBuffer
      destinationOffset:(NSUInteger)destinationOffset
 destinationBytesPerRow:(NSUInteger)destinationBytesPerRow
destinationBytesPerImage:(NSUInteger)destinationBytesPerImage
                options:(MTLBlitOption)options {
    if (![sourceTexture isKindOfClass:[NMV2Texture class]] ||
        ![destinationBuffer isKindOfClass:[NMV2Buffer class]] ||
        !_cmdBuf || !_cmdBuf->_batch || sourceSize.width == 0 || sourceSize.height == 0 ||
        sourceSize.depth == 0) {
        if (options != MTLBlitOptionNone && _cmdBuf) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture:toBuffer: non-default MTLBlitOption is unsupported");
            }
        }
        return;
    }
    NMV2Texture *s = (NMV2Texture *)sourceTexture;
    NMV2Buffer *d = (NMV2Buffer *)destinationBuffer;
    nm_v2_maybe_refresh_ycbcr_texture(s, _cmdBuf);
    if (d->_isGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: cannot write GPU read-only destination buffer");
        }
        return;
    }
    if (s->_res.token_id == 0 || d->_res.token_id == 0) return;
    if (s->_desc && s->_desc.sampleCount > 1) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromTexture:toBuffer: MSAA textures are unsupported");
        }
        return;
    }
    const uint16_t fmt = s->_nmPixelFormat ? s->_nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)s->_desc.pixelFormat);
    if (fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        const BOOL wantDepth = (options == MTLBlitOptionDepthFromDepthStencil);
        const BOOL wantStencil = (options == MTLBlitOptionStencilFromDepthStencil);
        if ((wantDepth || wantStencil) &&
            s->_layout == NM_LAYOUT_TILED_6_3 &&
            sourceLevel == 0 && sourceOrigin.z == 0 && sourceSize.depth == 1) {
            const MTLPixelFormat viewMtlFmt = wantDepth
                ? MTLPixelFormatDepth32Float
                : (MTLPixelFormat)261 /* MTLPixelFormatX32_Stencil8 */;
            id<MTLTexture> planeView = [s newTextureViewWithPixelFormat:viewMtlFmt
                                                            textureType:MTLTextureType2D
                                                                 levels:NSMakeRange(0, 1)
                                                                 slices:NSMakeRange(sourceSlice, 1)];
            if (planeView) {
                [self copyFromTexture:planeView sourceSlice:0 sourceLevel:0
                         sourceOrigin:sourceOrigin sourceSize:sourceSize
                             toBuffer:destinationBuffer destinationOffset:destinationOffset
               destinationBytesPerRow:destinationBytesPerRow destinationBytesPerImage:destinationBytesPerImage
                              options:MTLBlitOptionNone];
                return;
            }
        }
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromTexture:toBuffer: combined Depth32Float_Stencil8 requires TILE6_3 level 0 with DepthFromDepthStencil or StencilFromDepthStencil");
        }
        return;
    }
    if (fmt == NM_FMT_DEPTH16_UNORM || fmt == NM_FMT_DEPTH32_FLOAT) {
        if (options != MTLBlitOptionNone && options != MTLBlitOptionDepthFromDepthStencil) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture:toBuffer: unsupported MTLBlitOption for depth texture");
            }
            return;
        }
    } else if (fmt == NM_FMT_STENCIL8) {
        if (options != MTLBlitOptionNone && options != MTLBlitOptionStencilFromDepthStencil) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture:toBuffer: unsupported MTLBlitOption for stencil texture");
            }
            return;
        }
    } else if (fmt == NM_FMT_DEPTH24_STENCIL8) {
        // Packed Z24+S8 words copy whole (options == None); see copyFromBuffer:toTexture:.
        if (options != MTLBlitOptionNone) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture:toBuffer: MTLBlitOption is unsupported for Depth24Stencil8");
            }
            return;
        }
    } else if (options != MTLBlitOptionNone) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"copyFromTexture:toBuffer: non-default MTLBlitOption is unsupported");
        }
        return;
    }
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    if (bpp == 0) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"copyFromTexture:toBuffer: unsupported pixelFormat");
        }
        return;
    }
    if ((bw > 1u && (sourceOrigin.x % bw) != 0u) || (bh > 1u && (sourceOrigin.y % bh) != 0u)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: BC source origin must be 4x4 aligned");
        }
        return;
    }
    uint64_t mipOff = 0;
    NSUInteger texPitch = 0, lw = 0, lh = 0;
    if (s->_layout == NM_LAYOUT_TILED_6_3 && s->_hasMipLayout &&
        (sourceLevel != 0 || sourceSlice != 0) &&
        sourceOrigin.z == 0 && sourceSize.depth == 1) {
        id<MTLTexture> subSrc = [s newTextureViewWithPixelFormat:s.pixelFormat
                                                     textureType:MTLTextureType2D
                                                          levels:NSMakeRange(sourceLevel, 1)
                                                          slices:NSMakeRange(sourceSlice, 1)];
        if ([subSrc isKindOfClass:[NMV2Texture class]]) {
            s = (NMV2Texture *)subSrc;
            sourceLevel = 0;
            sourceSlice = 0;
        }
    }
    if (s->_layout == NM_LAYOUT_UBWC_4 || s->_layout == NM_LAYOUT_TILED_6_3) {
        const BOOL allowTiledSlice =
            (s->_layout == NM_LAYOUT_TILED_6_3 && sourceSlice > 0 && s->_layerSizeBytes > 0u &&
             sourceSlice < nm_v2_total_slices_for_desc(s->_desc));
        if (sourceLevel != 0 || (sourceSlice != 0 && !allowTiledSlice) ||
            sourceOrigin.z != 0 || sourceSize.depth != 1) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                                @"copyFromTexture:toBuffer: non-zero mip/slice/3D on tiled/UBWC texture unsupported");
            }
            return;
        }
        mipOff = allowTiledSlice ? ((uint64_t)sourceSlice * (uint64_t)s->_layerSizeBytes) : 0ULL;
        if (mipOff >= s->_res.size_bytes) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                @"copyFromTexture:toBuffer: tiled slice offset out of range");
            }
            return;
        }
        texPitch = s->_bytesPerRow;
        lw = s->_desc.width;
        lh = s->_desc.height;
    } else if (![s _resolveMipLevel:sourceLevel slice:sourceSlice outOffset:&mipOff
                           outPitch:&texPitch outWidth:&lw outHeight:&lh]) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: mip level or slice out of range");
        }
        return;
    }
    const NSUInteger ld = (s->_desc && s->_desc.textureType == MTLTextureType3D)
        ? ((s->_desc.depth >> sourceLevel) ? (s->_desc.depth >> sourceLevel) : 1)
        : 1;
    if (sourceOrigin.x > lw || sourceSize.width > lw - sourceOrigin.x ||
        sourceOrigin.y > lh || sourceSize.height > lh - sourceOrigin.y ||
        sourceOrigin.z > ld || sourceSize.depth > ld - sourceOrigin.z) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: source rect out of bounds");
        }
        return;
    }
    const uint64_t copyBx = ((uint64_t)sourceSize.width + (uint64_t)bw - 1ULL) / (uint64_t)bw;
    const uint64_t copyBy = ((uint64_t)sourceSize.height + (uint64_t)bh - 1ULL) / (uint64_t)bh;
    const uint64_t srcBx = (uint64_t)(sourceOrigin.x / bw);
    const uint64_t srcBy = (uint64_t)(sourceOrigin.y / bh);
    const uint64_t rowBytes = copyBx * (uint64_t)bpp;
    const uint64_t effBpr = destinationBytesPerRow ? (uint64_t)destinationBytesPerRow : rowBytes;
    if (effBpr < rowBytes || effBpr > UINT32_MAX || destinationOffset > d->_length) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: invalid destinationBytesPerRow or offset");
        }
        return;
    }
    const uint64_t sliceSpan = (copyBy > 1)
        ? ((copyBy - 1u) * effBpr + rowBytes)
        : rowBytes;
    const uint64_t effBpi = destinationBytesPerImage
        ? (uint64_t)destinationBytesPerImage
        : (effBpr * copyBy);
    if (sourceSize.depth > 1 && effBpi < sliceSpan) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: invalid destinationBytesPerImage");
        }
        return;
    }
    const uint64_t totalDstSpan = (sourceSize.depth > 1)
        ? ((uint64_t)(sourceSize.depth - 1u) * effBpi + sliceSpan)
        : sliceSpan;
    if (totalDstSpan > (uint64_t)(d->_length - destinationOffset)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG, @"copyFromTexture:toBuffer: destination buffer range out of bounds");
        }
        return;
    }
    const uint64_t texSliceStride = [s _sliceStrideForMipLevel:sourceLevel pitch:texPitch height:lh];
    [_cmdBuf->_retainedObjects addObject:s];
    [_cmdBuf->_retainedObjects addObject:d];

    BOOL allGpuAligned = YES;
    for (NSUInteger z = 0; z < sourceSize.depth; ++z) {
        const uint64_t zDstOff = (uint64_t)destinationOffset + (uint64_t)z * effBpi;
        const uint64_t zTexOff = mipOff + (uint64_t)(sourceOrigin.z + z) * texSliceStride;
        const BOOL a2dAligned =
            (((d->_res.gpu_va + zDstOff) & 63ULL) == 0ULL) &&
            ((effBpr & 63ULL) == 0ULL) &&
            (((s->_res.gpu_va + zTexOff) & 63ULL) == 0ULL) &&
            (((uint64_t)texPitch & 63ULL) == 0ULL);
        const BOOL m2mAligned =
            (s->_layout == NM_LAYOUT_LINEAR) &&
            (((d->_res.gpu_va + zDstOff) & 3ULL) == 0ULL) &&
            ((effBpr & 3ULL) == 0ULL) &&
            (((s->_res.gpu_va + zTexOff) & 3ULL) == 0ULL) &&
            (((uint64_t)texPitch & 3ULL) == 0ULL) &&
            (((srcBx * (uint64_t)bpp) & 3ULL) == 0ULL) &&
            ((rowBytes & 3ULL) == 0ULL);
        if (!a2dAligned && !m2mAligned) {
            allGpuAligned = NO;
            break;
        }
    }

    if (allGpuAligned) {
        // #510 P1 #2 / P2 #14: Use exact accessed buffer sub-range `[destinationOffset, totalDstSpan)`
        // and record source + destination atomically in one `_recordCommandAccesses:` call!
        std::vector<NMV2CmdPhysAccess> acc;
        nm_v2_append_texture_accesses(acc, s, NO);
        nm_v2_append_buffer_subrange_access(acc, d, (uint64_t)destinationOffset, totalDstSpan, YES);
        if (![_cmdBuf _recordCommandAccesses:acc allowSplit:YES outDidSplit:nullptr]) return;
        for (NSUInteger z = 0; z < sourceSize.depth; ++z) {
            const uint64_t zDstOff = (uint64_t)destinationOffset + (uint64_t)z * effBpi;
            const uint64_t zTexOff = mipOff + (uint64_t)(sourceOrigin.z + z) * texSliceStride;
            const int32_t rc = nm_v2_batch_blit_copy_texture_to_buffer(
                _cmdBuf->_batch,
                s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
                zTexOff, (uint32_t)lw, (uint32_t)lh, (uint32_t)texPitch,
                (uint32_t)sourceOrigin.x, (uint32_t)sourceOrigin.y,
                (uint32_t)sourceSize.width, (uint32_t)sourceSize.height,
                d->_res.token_id, d->_res.token_generation, d->_res.token_kind, d->_res.token_flags,
                zDstOff, (uint32_t)effBpr);
            if (rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(rc, @"nm_v2_batch_blit_copy_texture_to_buffer failed");
                }
                return;
            }
        }
        _cmdBuf->_hasGpuCommands = YES;
        _cmdBuf->_curBatchHasGpuBufferWrite = YES;
        return;
    }

    if (!d->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"unaligned copyFromTexture:toBuffer: requires CPU-mapped destination buffer");
        }
        return;
    }

    // D2-P0.4 + #510: Defer CPU readback into an ordered commit segment!
    if (s->_layout == NM_LAYOUT_LINEAR && (s->_iosurfaceShadowRoot || s->_res.cpu_ptr) &&
        (!s->_iosurfaceShadowRoot || !s->_iosurfaceShadowRoot->_xr10Planes.format)) {
        NMV2PhysRange sPr{}, dSubPr{};
        const BOOL hasSPr = nm_v2_texture_effective_phys_range(s, &sPr);
        const BOOL hasDSubPr = nm_v2_buffer_sub_phys_range(d, (uint64_t)destinationOffset, totalDstSpan, &dSubPr);
        NSMutableArray<NMV2IoSurfaceShadowRoot *> *readShadows =
            nm_v2_collect_cpu_blit_shadow_roots_one(s);
        [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_buffer_root_token(d)
                                       iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                      srcPhysRange:(hasSPr ? &sPr : nullptr)
                                      dstPhysRange:(hasDSubPr ? &dSubPr : nullptr)
                                   readShadowRoots:readShadows
                                  writeShadowRoots:nil
                                             block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
            NMV2IoSurfaceShadowRoot *sSr = s->_iosurfaceShadowRoot;
            if (!st || !st->_dev || (!sSr && !s->_res.cpu_ptr) || !d->_res.cpu_ptr) {
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred texture->buffer unavailable");
                return NO;
            }
            std::vector<NMV2PhysRange> allRanges;
            std::vector<NMV2PhysRange> dstRanges;
            std::vector<NmV2ResourceInfo> prepTokens;
            std::vector<NmV2ResourceInfo> dstTokens;
            if (sSr) {
                allRanges.push_back(sSr->_physRange);
            } else {
                if (hasSPr) allRanges.push_back(sPr);
                if (s->_res.token_id != 0) prepTokens.push_back(s->_res);
            }
            if (hasDSubPr) {
                allRanges.push_back(dSubPr);
                dstRanges.push_back(dSubPr);
            }
            if (d->_res.token_id != 0) {
                prepTokens.push_back(d->_res);
                dstTokens.push_back(d->_res);
            }
            NMV2DirectRootCpuScope cpuScope{};
            const int32_t prepRc = [st _beginDirectCpuCacheScopeForRanges:allRanges
                                                              extraTokens:prepTokens
                                                              skipLeaseId:selfLeaseId
                                                               isCpuWrite:YES
                                                         doPrepareCpuRead:YES
                                                                 outScope:&cpuScope
                                                              outHasAlias:nullptr];
            if (prepRc != NM_V2_OK) {
                if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on copyFromTexture:toBuffer:");
                return NO;
            }
            IOSurfaceRef sSurf = sSr ? sSr->_iosurface : [s _effectiveIoSurface];
            IOSurfaceRef dSurf = d->_iosurface;
            NMV2IoSurfaceLockPair lockPair{};
            if (!nm_v2_lock_iosurface_pair(sSurf, dSurf, &lockPair)) {
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on copyFromTexture:toBuffer:");
                return NO;
            }
            BOOL copyOk = NO;
            if (sSr) {
                void *sb = IOSurfaceGetBaseAddress(sSurf);
                const size_t sa = IOSurfaceGetAllocSize(sSurf);
                const size_t lastSrcY = (size_t)(sourceOrigin.y + sourceSize.height - 1u);
                const uint64_t xOff = (uint64_t)sourceOrigin.x * (uint64_t)bpp;
                const size_t lastRowLim = (lastSrcY + 1u < sSr->_planeHeight) ? sSr->_origBpr : sSr->_lastRowCopyBytes;
                if (sb && sSr->_physRange.relOffset <= (uint64_t)sa &&
                    sSr->_physRange.byteExtent <= (uint64_t)sa - sSr->_physRange.relOffset &&
                    sourceOrigin.z == 0 && sourceSize.depth == 1 &&
                    lastSrcY < sSr->_planeHeight && xOff <= (uint64_t)lastRowLim &&
                    rowBytes <= (uint64_t)lastRowLim - xOff) {
                    const uint8_t *srcPlane = (const uint8_t *)sb + sSr->_physRange.relOffset;
                    const uint64_t sStartOff = (uint64_t)sourceOrigin.y * (uint64_t)sSr->_origBpr + xOff;
                    BOOL samePhysSurf = NO;
                    BOOL forceBounce = NO;
                    uint64_t sPhysStart = 0ULL, dPhysStart = 0ULL;
                    nm_v2_resolve_copy_phys_backing(
                        lockPair.samePhysicalSurface, YES, sSr->_physRange, sStartOff,
                        hasDSubPr, dSubPr, 0ULL,
                        &samePhysSurf, &sPhysStart, &dPhysStart, &forceBounce);
                    copyOk = nm_v2_copy_2d_rows_safe(
                        (uint8_t *)d->_res.cpu_ptr, (uint64_t)d->_length, (uint64_t)destinationOffset,
                        effBpr, effBpi, dPhysStart,
                        srcPlane, sSr->_physRange.byteExtent, sStartOff, (uint64_t)sSr->_origBpr, 0ULL, sPhysStart,
                        samePhysSurf, (size_t)rowBytes, (size_t)sourceSize.height, 1u, forceBounce);
                }
            } else {
                const uint64_t sStartOff = mipOff + (uint64_t)sourceOrigin.z * texSliceStride +
                    srcBy * (uint64_t)texPitch + srcBx * (uint64_t)bpp;
                BOOL samePhysSurf = NO;
                BOOL forceBounce = NO;
                uint64_t sPhysStart = 0ULL, dPhysStart = 0ULL;
                nm_v2_resolve_copy_phys_backing(
                    lockPair.samePhysicalSurface, hasSPr, sPr, sStartOff,
                    hasDSubPr, dSubPr, 0ULL,
                    &samePhysSurf, &sPhysStart, &dPhysStart, &forceBounce);
                copyOk = nm_v2_copy_2d_rows_safe(
                    (uint8_t *)d->_res.cpu_ptr, (uint64_t)d->_length, (uint64_t)destinationOffset,
                    effBpr, effBpi, dPhysStart,
                    (const uint8_t *)s->_res.cpu_ptr, s->_res.size_bytes, sStartOff,
                    (uint64_t)texPitch, texSliceStride, sPhysStart,
                    samePhysSurf, (size_t)rowBytes, (size_t)copyBy, (size_t)sourceSize.depth, forceBounce);
            }
            nm_v2_unlock_iosurface_pair(lockPair);
            if (!copyOk) {
                [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
                if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"copyFromTexture:toBuffer: row copy failed or out of bounds");
                return NO;
            }
            if (hasDSubPr) {
                [st _invalidateShadowRootsOverlappingRange:dSubPr];
            }
            [st _endDirectCpuCacheScope:cpuScope writeRanges:dstRanges writeExtraTokens:dstTokens];
            return YES;
        }];
        return;
    }

    // Unaligned readback from UBWC_4 / TILED_6_3 texture: emit GPU A2D detile into 64B-aligned
    // staging BO, then defer copying stage -> destination buffer until after GPU A2D completes on commit!
    {
        std::vector<NMV2CmdPhysAccess> sAcc;
        nm_v2_append_texture_accesses(sAcc, s, NO);
        if (![_cmdBuf _recordCommandAccesses:sAcc allowSplit:YES outDidSplit:nullptr]) return;
    }
    const uint64_t stagePitch = (rowBytes + 63ULL) & ~63ULL;
    const uint64_t stageBytes = ((stagePitch * (uint64_t)sourceSize.height) + 4095ULL) & ~4095ULL;
    NMV2TransientBO *stage = nm_v2_alloc_pooled_staging_bo(_cmdBuf->_device,
                                                           nullptr, 0, (size_t)stageBytes, NO);
    if (!stage || !stage->_res.cpu_ptr) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate staging BO for texture->buffer copy");
        }
        return;
    }
    [_cmdBuf->_retainedObjects addObject:stage];
    const int32_t rc = nm_v2_batch_blit_copy_texture_to_buffer(
        _cmdBuf->_batch,
        s->_res.token_id, s->_res.token_generation, s->_res.token_kind, s->_res.token_flags,
        mipOff, (uint32_t)lw, (uint32_t)lh, (uint32_t)texPitch,
        (uint32_t)sourceOrigin.x, (uint32_t)sourceOrigin.y,
        (uint32_t)sourceSize.width, (uint32_t)sourceSize.height,
        stage->_res.token_id, stage->_res.token_generation, stage->_res.token_kind, stage->_res.token_flags,
        0ULL, (uint32_t)stagePitch);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(rc, @"staged nm_v2_batch_blit_copy_texture_to_buffer failed");
        }
        return;
    }
    _cmdBuf->_hasGpuCommands = YES;
    NMV2PhysRange dSubStage{};
    const BOOL hasDSubStage = nm_v2_buffer_sub_phys_range(d, (uint64_t)destinationOffset, totalDstSpan, &dSubStage);
    [_cmdBuf _appendDeferredCpuBlitToRootToken:nm_v2_buffer_root_token(d)
                                   iosurfaceId:(d->_iosurface ? IOSurfaceGetID(d->_iosurface) : 0u)
                                  srcPhysRange:nullptr
                                  dstPhysRange:(hasDSubStage ? &dSubStage : nullptr)
                               readShadowRoots:nil
                              writeShadowRoots:nil
                                         block:^BOOL(NMV2DeviceState *st, uint64_t selfLeaseId, NSError **outErr) {
        if (!st || !st->_dev || !stage->_res.cpu_ptr || !d->_res.cpu_ptr) {
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"deferred staged readback unavailable");
            return NO;
        }
        const int32_t prepRc = nm_v2_resource_prepare_cpu_read(
            st->_dev, stage->_res.token_id, stage->_res.token_generation,
            stage->_res.token_kind, stage->_res.token_flags);
        if (prepRc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(prepRc, @"prepare_cpu_read failed on deferred staged readback");
            return NO;
        }
        std::vector<NMV2PhysRange> dstRanges;
        if (hasDSubStage) dstRanges.push_back(dSubStage);
        std::vector<NmV2ResourceInfo> dstTokens;
        if (d->_res.token_id != 0) dstTokens.push_back(d->_res);
        NMV2DirectRootCpuScope cpuScope{};
        const int32_t dstPrepRc = [st _beginDirectCpuCacheScopeForRanges:dstRanges
                                                             extraTokens:dstTokens
                                                             skipLeaseId:selfLeaseId
                                                              isCpuWrite:YES
                                                        doPrepareCpuRead:YES
                                                                outScope:&cpuScope
                                                             outHasAlias:nullptr];
        if (dstPrepRc != NM_V2_OK) {
            if (outErr) *outErr = nm_make_error(dstPrepRc, @"prepare_cpu_read failed on deferred staged readback dst");
            return NO;
        }
        if (d->_iosurface && IOSurfaceLock(d->_iosurface, 0, nullptr) != kIOReturnSuccess) {
            [st _endDirectCpuCacheScope:cpuScope writeRanges:{} writeExtraTokens:{}];
            if (outErr) *outErr = nm_make_error(NM_V2_ERR_BACKEND, @"IOSurfaceLock failed on deferred staged readback dst");
            return NO;
        }
        const uint8_t *stageBase = (const uint8_t *)stage->_res.cpu_ptr;
        uint8_t *dstBase = (uint8_t *)d->_res.cpu_ptr + destinationOffset;
        for (NSUInteger y = 0; y < sourceSize.height; ++y) {
            memcpy(dstBase + y * effBpr, stageBase + y * stagePitch, (size_t)rowBytes);
        }
        if (d->_iosurface) IOSurfaceUnlock(d->_iosurface, 0, nullptr);
        if (hasDSubStage) {
            [st _invalidateShadowRootsOverlappingRange:dSubStage];
        }
        [st _endDirectCpuCacheScope:cpuScope writeRanges:dstRanges writeExtraTokens:dstTokens];
        return YES;
    }];
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
               toBuffer:(id<MTLBuffer>)destinationBuffer
      destinationOffset:(NSUInteger)destinationOffset
 destinationBytesPerRow:(NSUInteger)destinationBytesPerRow
destinationBytesPerImage:(NSUInteger)destinationBytesPerImage {
    [self copyFromTexture:sourceTexture sourceSlice:sourceSlice sourceLevel:sourceLevel
             sourceOrigin:sourceOrigin sourceSize:sourceSize toBuffer:destinationBuffer
        destinationOffset:destinationOffset destinationBytesPerRow:destinationBytesPerRow
 destinationBytesPerImage:destinationBytesPerImage options:MTLBlitOptionNone];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)texture {
    if (![texture isKindOfClass:[NMV2Texture class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    NMV2Texture *tex = (NMV2Texture *)texture;
    if (tex->_gpuReadOnly || tex->_isImmutableGpuRo) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                            @"generateMipmapsForTexture: cannot write GPU read-only texture");
        }
        return;
    }
    const NSUInteger mips = tex->_desc ? (tex->_desc.mipmapLevelCount ? tex->_desc.mipmapLevelCount : 1) : 1;
    if (mips <= 1) return;
    const BOOL isDepth = nm_v2_is_depth_stencil_format(tex->_nmPixelFormat);
    const BOOL isBc = (nm_v2_is_bc_format(tex->_nmPixelFormat) != 0u);
    // Contract 7 strict honesty: reject UBWC/tiled/MSAA/depth/BC mipmap generation honestly.
    if (tex->_res.token_id == 0 || tex->_layout != NM_LAYOUT_LINEAR || !tex->_hasMipLayout ||
        isDepth || isBc || (tex->_desc && tex->_desc.sampleCount > 1)) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(
                NM_V2_ERR_UNSUPPORTED,
                @"generateMipmapsForTexture requires a 1x Linear color texture with mipmapLevelCount > 1");
        }
        return;
    }
    const uint32_t slices = (uint32_t)nm_v2_total_slices_for_desc(tex->_desc);
    {
        std::vector<NMV2CmdPhysAccess> texAcc;
        nm_v2_append_texture_accesses(texAcc, tex, YES);
        if (![_cmdBuf _recordCommandAccesses:texAcc allowSplit:YES outDidSplit:nullptr]) return;
    }
    [_cmdBuf->_retainedObjects addObject:tex];
    const int32_t rc = nm_v2_batch_blit_generate_mipmaps(
        _cmdBuf->_batch, tex->_res.token_id, tex->_res.token_generation,
        tex->_res.token_kind, tex->_res.token_flags, (uint32_t)mips, slices);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(rc, @"nm_v2_batch_blit_generate_mipmaps failed");
        }
        return;
    }
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)updateFence:(id<MTLFence>)fence {
    if (![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 1u);
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)waitForFence:(id<MTLFence>)fence {
    if (![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 0u);
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)resetCommandsInBuffer:(id<MTLIndirectCommandBuffer>)buffer withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)buffer; sSink = (uint32_t)range.length + 12u;
}
- (void)resolveCounters:(id<MTLCounterSampleBuffer>)sampleBuffer inRange:(NSRange)range destinationBuffer:(id<MTLBuffer>)destinationBuffer destinationOffset:(NSUInteger)destinationOffset {
    static volatile uint32_t sSink = 0; (void)sampleBuffer; (void)destinationBuffer; sSink = (uint32_t)(range.length + destinationOffset + 13u);
}
- (void)optimizeIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer withRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)indirectCommandBuffer; sSink = (uint32_t)range.length + 14u;
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)sampleBuffer atSampleIndex:(NSUInteger)sampleIndex withBarrier:(BOOL)barrier {
    static volatile uint32_t sSink = 0; (void)sampleBuffer; sSink = (uint32_t)(sampleIndex + (barrier ? 1u : 0u) + 15u);
}
- (void)copyIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)source sourceRange:(NSRange)sourceRange destination:(id<MTLIndirectCommandBuffer>)destination destinationIndex:(NSUInteger)destinationIndex {
    static volatile uint32_t sSink = 0; (void)source; (void)destination; sSink = (uint32_t)(sourceRange.length + destinationIndex + 16u);
}
- (void)barrierAfterQueueStages:(MTLStages)afterStages beforeStages:(MTLStages)beforeStages {
    (void)afterStages; (void)beforeStages;
    if (_cmdBuf && _cmdBuf->_batch) {
        nm_v2_batch_fence_sync(_cmdBuf->_batch, 0u);
        _cmdBuf->_hasGpuCommands = YES;
    }
}
- (void)copyFromTensor:(id<MTLTensor>)sourceTensor
          sourceOrigin:(MTLTensorExtents *)sourceOrigin
      sourceDimensions:(MTLTensorExtents *)sourceDimensions
           sourcePlane:(NSInteger)sourcePlane
              toTensor:(id<MTLTensor>)destinationTensor
     destinationOrigin:(MTLTensorExtents *)destinationOrigin
 destinationDimensions:(MTLTensorExtents *)destinationDimensions
      destinationPlane:(NSInteger)destinationPlane {
    if (!_cmdBuf) return;
    NMV2_LOCK(_cmdBuf) {
        if (!_cmdBuf->_error)
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"Tensor blit copies are unsupported");
    }
}
- (void)copyFromTensor:(id<MTLTensor>)sourceTensor
          sourceOrigin:(MTLTensorExtents *)sourceOrigin
      sourceDimensions:(MTLTensorExtents *)sourceDimensions
              toTensor:(id<MTLTensor>)destinationTensor
     destinationOrigin:(MTLTensorExtents *)destinationOrigin
 destinationDimensions:(MTLTensorExtents *)destinationDimensions {
    [self copyFromTensor:sourceTensor sourceOrigin:sourceOrigin sourceDimensions:sourceDimensions sourcePlane:0
                toTensor:destinationTensor destinationOrigin:destinationOrigin
   destinationDimensions:destinationDimensions destinationPlane:0];
}
@end

#define NMV2_ICB_IMPLEMENTATION
#include "IndirectCommandBuffer.h"

@implementation NMV2ComputeCommandEncoder
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalComputeCommandEncoder"; }
- (id<MTLDevice>)device { return _cmdBuf ? _cmdBuf->_device : nil; }
- (MTLDispatchType)dispatchType { return _dispatchType; }
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)useResidencySet:(id<MTLResidencySet>)residencySet {
    if (_cmdBuf) [_cmdBuf useResidencySet:residencySet];
}
- (void)useResidencySets:(const id<MTLResidencySet> __nonnull [__nonnull])residencySets count:(NSUInteger)count {
    if (_cmdBuf) [_cmdBuf useResidencySets:residencySets count:count];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxComputeBufferSlots) return;
    // Validate against 32 KiB limit BEFORE any 32-bit cast so huge lengths cannot wrap around.
    if ((uint64_t)length > 32768ULL) {
        _threadgroupMemLengths[index] = (uint64_t)length;
        if (_pipeline) _computePipelineDirty = YES;
        if (_cmdBuf) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                    @"compute threadgroup memory length exceeds 32 KiB Adreno limit");
                }
            }
        }
        return;
    }
    const uint64_t aligned = (length > 0) ? (((uint64_t)length + 15ULL) & ~15ULL) : 0ULL;
    if (_threadgroupMemLengths[index] != aligned) {
        _threadgroupMemLengths[index] = aligned;
        if (_pipeline) _computePipelineDirty = YES;
        _csBindlessDirty = YES;
    }
}
- (void)setStageInRegion:(MTLRegion)region {
    _stageInRegion = region;
    _hasStageInRegion = YES;
}
- (void)setStageInRegionWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)offset {
    (void)indirectBuffer; (void)offset;
}
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height { (void)width; (void)height; }
- (void)setSamplerState:(id<MTLSamplerState>)sampler
            lodMinClamp:(float)lodMinClamp
            lodMaxClamp:(float)lodMaxClamp
                atIndex:(NSUInteger)index {
    [self setSamplerState:nm_v2_sampler_with_lod(sampler, lodMinClamp, lodMaxClamp, nullptr) atIndex:index];
}
- (void)setSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers
            lodMinClamps:(const float [__nonnull])lodMinClamps
            lodMaxClamps:(const float [__nonnull])lodMaxClamps
               withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setSamplerState:nm_v2_sampler_with_lod(samplers ? samplers[i] : nil,
                                              lodMinClamps[i], lodMaxClamps[i], nullptr)
                 atIndex:range.location + i];
    }
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope {
    if (_cmdBuf && _cmdBuf->_batch) {
        const uint32_t flushMode = (scope == MTLBarrierScopeBuffers) ? 3u : 1u;
        const int32_t rc = nm_v2_batch_barrier(_cmdBuf->_batch, flushMode, 1u);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"compute memoryBarrier failed");
            }
            return;
        }
        if (scope & MTLBarrierScopeBuffers) _pendingDeclaredBufferWrite = NO;
        _cmdBuf->_hasGpuCommands = YES;
    }
}
- (void)memoryBarrierWithResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count {
    BOOL allStandaloneBuffers = (resources != nullptr && count > 0);
    for (NSUInteger i = 0; allStandaloneBuffers && i < count; ++i) {
        id<MTLResource> res = resources[i];
        if (!res) continue;
        if (![res isKindOfClass:[NMV2Buffer class]]) {
            allStandaloneBuffers = NO;
            break;
        }
        NMV2Buffer *buf = (NMV2Buffer *)res;
        if (buf->_heap != nil || buf->_aliasable) {
            allStandaloneBuffers = NO;
            break;
        }
    }
    [self memoryBarrierWithScope:allStandaloneBuffers
                                     ? MTLBarrierScopeBuffers
                                     : (MTLBarrierScopeBuffers | MTLBarrierScopeTextures)];
}
- (void)setThreadgroupDistributionMode:(NSInteger)mode { (void)mode; }
- (void)setThreadgroupDistributionModeWithClusterGroupIndex:(uint32_t)clusterGroupIndex { (void)clusterGroupIndex; }
- (void)setThreadgroupPackingDisabled:(BOOL)disabled { (void)disabled; }
- (void)enableNullBufferBinds:(BOOL)enable { (void)enable; }
- (void)setToolsDispatchBufferSPI:(NSUInteger)buffer atIndex:(NSUInteger)index { (void)buffer; (void)index; }
- (id)newKernelDebugInfo { return nil; }
- (void)useResourceGroup:(id)group usage:(MTLResourceUsage)usage {
    if (![group isKindOfClass:[NMV2ResourceGroup class]]) return;
    NMV2ResourceGroup *rg = (NMV2ResourceGroup *)group;
    for (id res in rg->_resources) {
        [self useResource:res usage:usage];
    }
}
- (void)insertCompressedTextureReinterpretationFlush {}
- (void)insertUncompressedToCompressedFlush {}
- (void)endEncoding {
    if (_cmdBuf && _cmdBuf->_batch && _dispatchType == MTLDispatchTypeConcurrent) {
        nm_v2_batch_set_compute_concurrent(_cmdBuf->_batch, 0u);
    }
    for (uint32_t i = 0; i < kNMV2MaxComputeBufferSlots; ++i) {
        _boundTransientBuffers[i] = nil;
    }
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
    if (![state isKindOfClass:[NMV2ComputePipelineState class]] || !_cmdBuf || !_cmdBuf->_batch) {
        return;
    }
    NMV2ComputePipelineState *pso = (NMV2ComputePipelineState *)state;
    if (pso->_shaderRes.token_id == 0) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"compute pipeline state lacks compiled IR3 shader BO");
        }
        return;
    }
    if (_pipeline == pso) {
        return;
    }
    _pipeline = pso;
    nm_v2_cb_retain_fast(_cmdBuf, pso);
    if (pso->_pvtmemBO) {
        nm_v2_cb_retain_fast(_cmdBuf, pso->_pvtmemBO);
    }
    _computePipelineDirty = YES;
    _hasLastDpWords = NO;
    if (!_csHasEmittedBindless || !_lastCsBindlessPso ||
        _lastCsBindlessPso->_usesArgbufSlots != pso->_usesArgbufSlots ||
        _lastCsBindlessPso->_usesBufferVaTable != pso->_usesBufferVaTable ||
        pso->_dynTgSlotCount >= 2u ||
        _lastCsBindlessPso->_hasBindingReflection != pso->_hasBindingReflection ||
        _lastCsBindlessPso->_maxBindlessSlot < pso->_maxBindlessSlot ||
        _lastCsBindlessPso->_usedBufSlotMask != pso->_usedBufSlotMask ||
        _lastCsBindlessPso->_uboSlotMask != pso->_uboSlotMask ||
        _lastCsBindlessPso->_rwBufSlotMask != pso->_rwBufSlotMask ||
        _lastCsBindlessPso->_rwTexSlotMaskLo != pso->_rwTexSlotMaskLo ||
        _lastCsBindlessPso->_rwTexSlotMaskHi != pso->_rwTexSlotMaskHi ||
        _lastCsBindlessPso->_inlineSamplerCount != pso->_inlineSamplerCount ||
        (pso->_inlineSamplerCount > 0 &&
         memcmp(_lastCsBindlessPso->_inlineSamplers, pso->_inlineSamplers,
                (size_t)pso->_inlineSamplerCount * sizeof(NMV2InlineSamplerSlot)) != 0)) {
        _csBindlessDirty = YES;
    }
}
- (BOOL)_flushComputePipeline {
    if (!_pipeline || !_cmdBuf || !_cmdBuf->_batch) return NO;
    if (!_computePipelineDirty) return YES;

    uint64_t dynamicShared = 0ULL;
    BOOL multiDynSlotOverflow = NO;
    if (_pipeline->_hasBindingReflection) {
        // Inspect ONLY the active pipeline's reflected dynamic [[threadgroup(N)]] slots so stale
        // lengths left on unused encoder indices by an earlier PSO never false-reject a new PSO.
        if (_pipeline->_dynTgSlotCount >= 1u) {
            const BOOL dynamicMultiSlot = (_pipeline->_dynTgSlotCount >= 2u && _pipeline->_usesBufferVaTable);
            for (uint32_t k = 0; k < _pipeline->_dynTgSlotCount; ++k) {
                const uint32_t slot = _pipeline->_dynTgSlots[k];
                if (slot < kNMV2MaxComputeBufferSlots) {
                    const uint64_t len = _threadgroupMemLengths[slot];
                    if (len > 32768ULL) {
                        multiDynSlotOverflow = YES;
                        break;
                    }
                    if (dynamicMultiSlot) {
                        dynamicShared += len;
                    } else if (k + 1u < _pipeline->_dynTgSlotCount) {
                        if (len > 4096ULL) {
                            multiDynSlotOverflow = YES;
                            break;
                        }
                    } else {
                        dynamicShared = len;
                    }
                }
            }
        }
    } else {
        for (uint32_t i = 0; i < kNMV2MaxComputeBufferSlots; ++i) {
            if (_threadgroupMemLengths[i] > 32768ULL) {
                multiDynSlotOverflow = YES;
                break;
            }
            dynamicShared += _threadgroupMemLengths[i];
        }
    }
    const uint64_t totalShared = (uint64_t)_pipeline->_sharedSizeBytes + dynamicShared;
    if (multiDynSlotOverflow || totalShared > 32768ULL) {
        nm_v2_diag_logf("CS-SHARED-OVERFLOW fn=%s static=%u dynamic=%llu total=%llu dynSlots=%u slotOvf=%d",
                        (_pipeline->_function && _pipeline->_function->_name)
                            ? _pipeline->_function->_name.UTF8String : "<unnamed>",
                        _pipeline->_sharedSizeBytes,
                        (unsigned long long)dynamicShared,
                        (unsigned long long)totalShared,
                        _pipeline->_dynTgSlotCount,
                        multiDynSlotOverflow ? 1 : 0);
        NMV2_LOCK(_cmdBuf) {
            if (!_cmdBuf->_error) {
                _cmdBuf->_error = nm_make_error(
                    NM_V2_ERR_INVALID_ARG,
                    multiDynSlotOverflow
                        ? @"compute multi-slot dynamic threadgroup memory exceeds 4 KiB per-slot stride or 32 KiB limit"
                        : @"compute total threadgroup memory exceeds 32 KiB Adreno limit");
            }
        }
        return NO;
    }
    const NmV2ResourceInfo pvtRes = _pipeline->_pvtmemBO ? _pipeline->_pvtmemBO->_res : NmV2ResourceInfo{};
    const int32_t rc = nm_v2_batch_bind_compute_pipeline_ex2(
        _cmdBuf->_batch,
        _pipeline->_shaderRes.token_id,
        _pipeline->_shaderRes.token_generation,
        _pipeline->_shaderRes.token_kind,
        _pipeline->_shaderRes.token_flags,
        0,
        _pipeline->_constlenVec4s,
        _pipeline->_fullRegs,
        _pipeline->_halfRegs,
        _pipeline->_branchstack,
        _pipeline->_instrlenBlocks,
        (uint32_t)totalShared,
        _pipeline->_threadsizeMode,
        _pipeline->_reflectFlags,
        _pipeline->_localIdRegid,
        _pipeline->_wgidConstid,
        // #237.5 (Mesa tu_shader.cc:2227-2230): SP_CS_WIE_CNTL_0.{WGSIZE,WGOFFSET}CONSTID target
        // hardware GPRs (must stay 0xFC = r63.x), NEVER c[] driver-param offsets (which clobber r0.x!).
        // _pipeline->_wgoffsetConstid is used strictly for ir3_driver_params_cs (c[dpVec4]) & SS6_INDIRECT.
        0xFCu,
        0xFCu,
        pvtRes.token_id, pvtRes.token_generation, pvtRes.token_kind, pvtRes.token_flags,
        _pipeline->_pvtmemSizePerItem,
        _pipeline->_pvtmemTotalSize,
        _pipeline->_pvtmemTotalSize,
        _pipeline->_pvtmemPerWave ? 1u : 0u);
    if (rc != NM_V2_OK) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(rc, @"nm_v2_batch_bind_compute_pipeline_ex2 failed");
        }
        return NO;
    }
    _computePipelineDirty = NO;
    _cmdBuf->_hasGpuCommands = YES;
    return YES;
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    if (!buffer) {
        if (!_boundBuffers[index] && !_boundTransientBuffers[index] && !_boundInlineBytes[index]) return;
        _boundInlineBytes[index] = nil;
        _boundTransientBuffers[index] = nil;
        _boundBuffers[index] = nil;
        _boundOffsets[index] = 0;
        _boundSizes[index] = 0;
        _csBufMask &= ~bit;
        _csDirtyBufMask |= bit;
        return;
    }
    __unsafe_unretained NMV2Buffer *b = nm_v2_as_buffer(buffer);
    if (!b || offset > b->_length) return;
    const uint64_t newSize = (uint64_t)(b->_length - offset);
    if (_boundBuffers[index] == b && !_boundTransientBuffers[index] && !_boundInlineBytes[index]) {
        if (_boundOffsets[index] == (uint64_t)offset && _boundSizes[index] == newSize) {
            return;
        }
        _boundOffsets[index] = (uint64_t)offset;
        _boundSizes[index] = newSize;
        _csBufMask |= bit;
        _csDirtyBufMask |= bit;
        return;
    }
    if (_boundInlineBytes[index]) _boundInlineBytes[index] = nil;
    _boundTransientBuffers[index] = nil;
    if (_boundBuffers[index] != b) _boundBuffers[index] = b;
    _boundOffsets[index] = (uint64_t)offset;
    _boundSizes[index] = newSize;
    _csBufMask |= bit;
    _csDirtyBufMask |= bit;
    if (_cmdBuf) {
        nm_v2_cb_retain_fast(_cmdBuf, b);
    }
}
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxComputeBufferSlots) return;
    __unsafe_unretained NMV2Buffer *b = _boundBuffers[index];
    if (b && offset <= b->_length) {
        const uint64_t newSize = (uint64_t)(b->_length - offset);
        if (_boundOffsets[index] == (uint64_t)offset && _boundSizes[index] == newSize) return;
        _boundOffsets[index] = (uint64_t)offset;
        _boundSizes[index] = newSize;
        _csDirtyBufMask |= (1u << (uint32_t)index);
    }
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
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)index;
    if (_boundBuffers[index]) _boundBuffers[index] = nil;
    _boundTransientBuffers[index] = nil;
    _boundOffsets[index] = 0;
    _boundSizes[index] = 0;
    if (_boundInlineBytes[index]) _boundInlineBytes[index] = nil;
    if (!bytes || length == 0) {
        _csBufMask &= ~bit;
        _csDirtyBufMask |= bit;
        return;
    }
    if (length > 4096) {
        if (_cmdBuf) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                @"compute setBytes exceeds 4096-byte Metal limit");
            }
        }
        _csBufMask &= ~bit;
        _csDirtyBufMask |= bit;
        return;
    }
    if (_cmdBuf) {
        const size_t allocLen = ((size_t)length + 63u) & ~63u;
        uint64_t sliceOff = 0ULL;
        __unsafe_unretained NMV2TransientBO *tbo = nil;
        (void)nm_v2_cb_data_arena_slice_fast(
            _cmdBuf, bytes, (size_t)length, allocLen, &tbo, &sliceOff);
        if (!tbo) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"compute setBytes transient arena alloc failed");
            }
            _csBufMask &= ~bit;
            _csDirtyBufMask |= bit;
            return;
        }
        if (_boundTransientBuffers[index] != tbo) {
            _boundTransientBuffers[index] = tbo;
        }
        _boundOffsets[index] = sliceOff;
        _boundSizes[index] = (uint64_t)length;
        _csBufMask |= bit;
        _csDirtyBufMask |= bit;
    } else {
        _boundInlineBytes[index] = [NSData dataWithBytes:bytes length:length];
        _csBufMask |= bit;
        _csDirtyBufMask |= bit;
    }
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxTextureSlots) return;
    if (!texture) {
        if (!_boundTextures[index]) return;
        _boundTextures[index] = nil;
        if (index < 64u) _csTexMaskLo &= ~(1ULL << (uint32_t)index);
        else _csTexMaskHi &= ~(1ULL << (uint32_t)(index - 64u));
        _csBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2Texture *t = nm_v2_as_texture(texture);
    if (!t) return;
    nm_v2_maybe_refresh_ycbcr_texture(t, _cmdBuf);
    if (_boundTextures[index] == t) return;
    _boundTextures[index] = t;
    if (index < 64u) _csTexMaskLo |= (1ULL << (uint32_t)index);
    else _csTexMaskHi |= (1ULL << (uint32_t)(index - 64u));
    _csBindlessDirty = YES;
    if (_cmdBuf) nm_v2_cb_retain_fast(_cmdBuf, t);
}
- (void)setTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setTexture:(textures ? textures[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxSamplerSlots) return;
    const uint16_t bit = (uint16_t)(1u << (uint32_t)index);
    if (!sampler) {
        if (!_boundSamplers[index]) return;
        _boundSamplers[index] = nil;
        _csSampMask &= (uint16_t)~bit;
        _csBindlessDirty = YES;
        return;
    }
    __unsafe_unretained NMV2SamplerState *s = nm_v2_as_sampler(sampler);
    if (!s) return;
    if (_boundSamplers[index] == s) return;
    _boundSamplers[index] = s;
    _csSampMask |= bit;
    _csBindlessDirty = YES;
    if (_cmdBuf) nm_v2_cb_retain_fast(_cmdBuf, s);
}
- (void)setSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setSamplerState:(samplers ? samplers[i] : nil) atIndex:(range.location + i)];
    }
}
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)visibleFunctionTable
                  atBufferIndex:(NSUInteger)bufferIndex {
    if (bufferIndex >= kNMV2MaxComputeBufferSlots) return;
    const uint32_t bit = 1u << (uint32_t)bufferIndex;
    if (!visibleFunctionTable) {
        if (!_boundVFTs[bufferIndex]) return;
        _boundVFTs[bufferIndex] = nil;
        _csVftMask &= ~bit;
        _csBindlessDirty = YES;
        return;
    }
    if (![visibleFunctionTable isKindOfClass:[NMV2VisibleFunctionTable class]]) return;
    if (_boundVFTs[bufferIndex] == visibleFunctionTable) return;
    _boundVFTs[bufferIndex] = (NMV2VisibleFunctionTable *)visibleFunctionTable;
    _csVftMask |= bit;
    _csBindlessDirty = YES;
    if (_cmdBuf) nm_v2_cb_retain_fast(_cmdBuf, visibleFunctionTable);
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __nullable [__nonnull])visibleFunctionTables
                 withBufferRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; ++i) {
        [self setVisibleFunctionTable:(visibleFunctionTables ? visibleFunctionTables[i] : nil)
                        atBufferIndex:(range.location + i)];
    }
}
- (void)_resetComputeBatchStateOnSplit {
    _pendingDeclaredBufferWrite = NO;
    if (_pipeline) _computePipelineDirty = YES;
    _csBindlessDirty = YES;
    _csHasEmittedBindless = NO;
    _cachedCsHasBoundTex = NO;
    _lastCsBindlessPso = nil;
    _tier2HeapsBound = NO;
    _hasLastDpWords = NO;
}
- (void)_replayDeclaredResourcesToCurrentBatch {
    _tier2HeapsBound = NO;
    if (!_cmdBuf || !_cmdBuf->_batch) return;
    for (NMV2DeclaredResourceEntry *entry in _declaredResources) {
        if (!entry || !entry->_resource) continue;
        const uint32_t isWrite = (entry->_usage & MTLResourceUsageWrite) ? 1u : 0u;
        if ([entry->_resource isKindOfClass:[NMV2Buffer class]]) {
            NMV2Buffer *b = (NMV2Buffer *)entry->_resource;
            if (b->_res.token_id != 0) {
                nm_v2_batch_use_resource(_cmdBuf->_batch, b->_res.token_id, b->_res.token_generation,
                                         b->_res.token_kind, b->_res.token_flags, isWrite);
                if (isWrite != 0u) {
                    _cmdBuf->_curBatchHasGpuBufferWrite = YES;
                }
            }
        } else if ([entry->_resource isKindOfClass:[NMV2Texture class]]) {
            NMV2Texture *t = (NMV2Texture *)entry->_resource;
            if (t->_res.token_id != 0) {
                const int32_t rc = nm_v2_batch_use_resource(
                    _cmdBuf->_batch, t->_res.token_id, t->_res.token_generation,
                    t->_res.token_kind, t->_res.token_flags, isWrite);
                if (rc != NM_V2_OK) {
                    NMV2_LOCK(_cmdBuf) {
                        if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"compute replay useResource texture failed");
                    }
                }
            }
            if (t->_plane1Res.token_id != 0) {
                const int32_t p1rc = nm_v2_batch_use_resource(
                    _cmdBuf->_batch, t->_plane1Res.token_id, t->_plane1Res.token_generation,
                    t->_plane1Res.token_kind, t->_plane1Res.token_flags, isWrite);
                if (p1rc != NM_V2_OK) {
                    NMV2_LOCK(_cmdBuf) {
                        if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(p1rc, @"compute replay useResource YCbCr plane1 failed");
                    }
                }
            }
        }
    }
    for (NMV2Heap *h in _declaredHeaps) {
        if (h && h->_res.token_id != 0) {
            // Metal spec: useHeap: grants read-only residency; writable heap resources require useResource:usage:Write.
            const int32_t rc = nm_v2_batch_use_resource(
                _cmdBuf->_batch, h->_res.token_id, h->_res.token_generation,
                h->_res.token_kind, h->_res.token_flags, 0u);
            if (rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"compute replay useHeap failed");
                }
            }
        }
    }
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
    if (!_cmdBuf || !_cmdBuf->_batch || !resource) return;
    const BOOL isWriteBool = ((usage & MTLResourceUsageWrite) != 0) && !nm_v2_resource_is_gpu_ro(resource);
    const uint32_t isWrite = isWriteBool ? 1u : 0u;
    std::vector<NMV2CmdPhysAccess> resAcc;
    if ([resource isKindOfClass:[NMV2Buffer class]]) {
        NMV2Buffer *b = (NMV2Buffer *)resource;
        if (b->_res.token_id == 0) return;
        nm_v2_append_buffer_subrange_access(resAcc, b, 0ULL, (uint64_t)b->_length, isWriteBool);
    } else if ([resource isKindOfClass:[NMV2Texture class]]) {
        NMV2Texture *t = (NMV2Texture *)resource;
        if (t->_res.token_id == 0) return;
        nm_v2_maybe_refresh_ycbcr_texture(t, _cmdBuf);
        nm_v2_append_texture_accesses(resAcc, t, isWriteBool);
    } else {
        return;
    }

    // #510 P1 #11 / P2 #13: `useResource:` persists for the entire compute encoder!
    // 1) Reject genuine intra-encoder conflicts between `_declaredResources` and the new declaration
    //    WITHOUT ever deleting previously declared resources.
    // 2) Otherwise record the full self-consistent encoder declaration set with `allowSplit:YES` so
    //    cross-encoder transitions (e.g. blit -> compute `useResource:`) split cleanly before dispatch!
    std::vector<NMV2CmdPhysAccess> allEncoderAcc;
    NMV2DeclaredResourceEntry *existingEntry = nil;
    for (NMV2DeclaredResourceEntry *prev in _declaredResources) {
        if (!prev || !prev->_resource) continue;
        if (prev->_resource == resource) {
            existingEntry = prev;
            const BOOL mergedW = ((prev->_usage | usage) & MTLResourceUsageWrite) != 0;
            if ([prev->_resource isKindOfClass:[NMV2Buffer class]]) {
                NMV2Buffer *pb = (NMV2Buffer *)prev->_resource;
                nm_v2_append_buffer_subrange_access(allEncoderAcc, pb, 0ULL, (uint64_t)pb->_length, mergedW);
            } else if ([prev->_resource isKindOfClass:[NMV2Texture class]]) {
                nm_v2_append_texture_accesses(allEncoderAcc, (NMV2Texture *)prev->_resource, mergedW);
            }
            continue;
        }
        std::vector<NMV2CmdPhysAccess> prevAcc;
        const BOOL prevW = (prev->_usage & MTLResourceUsageWrite) != 0;
        if ([prev->_resource isKindOfClass:[NMV2Buffer class]]) {
            NMV2Buffer *pb = (NMV2Buffer *)prev->_resource;
            nm_v2_append_buffer_subrange_access(prevAcc, pb, 0ULL, (uint64_t)pb->_length, prevW);
        } else if ([prev->_resource isKindOfClass:[NMV2Texture class]]) {
            nm_v2_append_texture_accesses(prevAcc, (NMV2Texture *)prev->_resource, prevW);
        }
        for (const NMV2CmdPhysAccess &pa : prevAcc) {
            for (const NMV2CmdPhysAccess &na : resAcc) {
                if ((pa.shadowRoot != nil) != (na.shadowRoot != nil) &&
                    (pa.isWrite || na.isWrite) &&
                    nm_v2_phys_ranges_may_overlap(pa.range, na.range)) {
                    NMV2_LOCK(_cmdBuf) {
                        if (!_cmdBuf->_error) {
                            _cmdBuf->_error = nm_make_error(
                                NM_V2_ERR_UNSUPPORTED,
                                @"conflicting shadow/direct useResource: declarations within same compute encoder");
                        }
                    }
                    return;
                }
            }
            allEncoderAcc.push_back(pa);
        }
    }
    if (!existingEntry) {
        for (const NMV2CmdPhysAccess &na : resAcc) {
            allEncoderAcc.push_back(na);
        }
    }

    BOOL didSplit = NO;
    if (![_cmdBuf _recordCommandAccesses:allEncoderAcc allowSplit:YES outDidSplit:&didSplit]) {
        return;
    }
    if (!_declaredResources) _declaredResources = [[NSMutableArray alloc] init];
    if (existingEntry) {
        existingEntry->_usage |= usage;
    } else {
        NMV2DeclaredResourceEntry *ne = [[NMV2DeclaredResourceEntry alloc] init];
        ne->_resource = resource;
        ne->_usage = usage;
        [_declaredResources addObject:ne];
    }
    [_cmdBuf->_retainedObjects addObject:resource];

    if (didSplit) {
        [self _resetComputeBatchStateOnSplit];
        [self _replayDeclaredResourcesToCurrentBatch];
        return;
    }

    if ([resource isKindOfClass:[NMV2Buffer class]]) {
        NMV2Buffer *b = (NMV2Buffer *)resource;
        nm_v2_batch_use_resource(_cmdBuf->_batch, b->_res.token_id, b->_res.token_generation,
                                 b->_res.token_kind, b->_res.token_flags, isWrite);
        if (isWrite != 0u) {
            _cmdBuf->_curBatchHasGpuBufferWrite = YES;
        }
    } else if ([resource isKindOfClass:[NMV2Texture class]]) {
        NMV2Texture *t = (NMV2Texture *)resource;
        const int32_t rc = nm_v2_batch_use_resource(
            _cmdBuf->_batch, t->_res.token_id, t->_res.token_generation,
            t->_res.token_kind, t->_res.token_flags, isWrite);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"compute useResource texture failed");
            }
        }
        if (t->_plane1Res.token_id != 0) {
            const int32_t p1rc = nm_v2_batch_use_resource(
                _cmdBuf->_batch, t->_plane1Res.token_id, t->_plane1Res.token_generation,
                t->_plane1Res.token_kind, t->_plane1Res.token_flags, isWrite);
            if (p1rc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(p1rc, @"compute useResource YCbCr plane1 failed");
                }
            }
        }
    }
}
- (void)useResources:(const id<MTLResource> __nonnull [__nonnull])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage {
    for (NSUInteger i = 0; i < count; ++i) {
        [self useResource:(resources ? resources[i] : nil) usage:usage];
    }
}
- (void)useHeap:(id<MTLHeap>)heap {
    if (!_cmdBuf || !_cmdBuf->_batch || ![heap isKindOfClass:[NMV2Heap class]]) return;
    NMV2Heap *h = (NMV2Heap *)heap;
    if (h->_res.token_id != 0) {
        if (!_declaredHeaps) _declaredHeaps = [[NSMutableArray alloc] init];
        if ([_declaredHeaps indexOfObjectIdenticalTo:h] == NSNotFound) {
            [_declaredHeaps addObject:h];
        }
        // Metal spec: useHeap: makes heap resources resident for read-only shader access.
        const int32_t rc = nm_v2_batch_use_resource(
            _cmdBuf->_batch, h->_res.token_id, h->_res.token_generation,
            h->_res.token_kind, h->_res.token_flags, 0u);
        if (rc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(rc, @"compute useHeap failed");
            }
            return;
        }
        [_cmdBuf->_retainedObjects addObject:h];
    }
}
- (void)useHeaps:(const id<MTLHeap> __nonnull [__nonnull])heaps count:(NSUInteger)count {
    for (NSUInteger i = 0; i < count; ++i) {
        [self useHeap:(heaps ? heaps[i] : nil)];
    }
}
- (void)_dispatchInternalWithGrid:(MTLSize)threadgroupsPerGrid
                nonUniformThreads:(MTLSize)nonUniformThreads
                   indirectBuffer:(NMV2Buffer *)indirectBuf
                   indirectOffset:(NSUInteger)indirectOffset
            threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (!_cmdBuf || !_cmdBuf->_batch) return;
    if (!_pipeline || _pipeline->_shaderRes.token_id == 0) {
        NMV2_LOCK(_cmdBuf) {
            _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED,
                                            @"dispatchThreadgroups without valid compiled compute PSO");
        }
        return;
    }
    NMV2ComputePipelineState *origPipe = _pipeline;
    BOOL swappedSpecPipe = NO;
    {
        const uint64_t tpgW = (uint64_t)threadsPerThreadgroup.width;
        const uint64_t tpgH = (uint64_t)threadsPerThreadgroup.height;
        const uint64_t tpgD = (uint64_t)threadsPerThreadgroup.depth;
        const uint64_t tpgTotal = (tpgW <= 1024ULL && tpgH <= 1024ULL && tpgD <= 1024ULL)
            ? (tpgW * tpgH * tpgD) : 0ULL;
        uint32_t cubicMask = 0u;
        for (uint32_t si = 0u; si < 16u && si < kNMV2MaxSamplerSlots; ++si) {
            if (_boundSamplers[si] && _boundSamplers[si]->_isCubic) {
                cubicMask |= (1u << si);
            }
        }
        NMV2XRMasks xr{};
        if (_csTexMaskLo != 0ULL) {
            uint64_t m = _csTexMaskLo;
            while (m) {
                const uint32_t ti = (uint32_t)__builtin_ctzll(m);
                m &= (m - 1ULL);
                if (_boundTextures[ti]) xr.add(_boundTextures[ti]->_nmPixelFormat, ti);
            }
        }
        const NSUInteger baseMaxTpg = [origPipe maxTotalThreadsPerThreadgroup];
        uint32_t needReqThreads = 0u;
        if (tpgTotal > (uint64_t)baseMaxTpg && tpgTotal <= 1024ULL &&
            origPipe->_hasBarrier && origPipe->_csRequiredThreads == 0u) {
            needReqThreads = 1024u;
        }
        if (cubicMask != 0u || xr.packed || xr.words || needReqThreads != 0u) {
            NMV2ComputePipelineState *varPipe =
                [origPipe _specializedVariantWithCubicMask:cubicMask
                                                 xrMasks:xr
                                           requiredThreads:needReqThreads];
            if (!varPipe && needReqThreads == 1024u && tpgTotal < 1024ULL) {
                varPipe = [origPipe _specializedVariantWithCubicMask:cubicMask
                                                           xrMasks:xr
                                                     requiredThreads:(uint32_t)tpgTotal];
            }
            if (!varPipe && (xr.packed || xr.words)) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"XR compute variant failed");
                }
                return;
            }
            if (varPipe != nil && varPipe != origPipe) {
                swappedSpecPipe = YES;
                _pipeline = varPipe;
                _computePipelineDirty = YES;
                _csBindlessDirty = YES;
                _hasLastDpWords = NO;
                nm_v2_cb_retain_fast(_cmdBuf, varPipe);
            }
        }
        const NSUInteger maxTpg = [_pipeline maxTotalThreadsPerThreadgroup];
        if (tpgW == 0ULL || tpgH == 0ULL || tpgD == 0ULL ||
            tpgW > (uint64_t)maxTpg || tpgH > (uint64_t)maxTpg || tpgD > (uint64_t)maxTpg ||
            tpgW * tpgH > (uint64_t)maxTpg || tpgW * tpgH * tpgD > (uint64_t)maxTpg) {
            if (swappedSpecPipe) {
                _pipeline = origPipe;
                _computePipelineDirty = YES;
                _csBindlessDirty = YES;
                _hasLastDpWords = NO;
            }
            NMV2_LOCK(_cmdBuf) {
                if (!_cmdBuf->_error) {
                    _cmdBuf->_error = nm_make_error(
                        NM_V2_ERR_INVALID_ARG,
                        [NSString stringWithFormat:@"threadsPerThreadgroup (%lux%lux%lu) exceeds maxTotalThreadsPerThreadgroup (%lu)",
                                                   (unsigned long)tpgW, (unsigned long)tpgH, (unsigned long)tpgD,
                                                   (unsigned long)maxTpg]);
                }
            }
            return;
        }
    }
    if (_pipeline->_hasStageIn && _pipeline->_stageInRegionBufSlot < kNMV2MaxComputeBufferSlots) {
        const uint32_t gridW = (nonUniformThreads.width > 0)
            ? (uint32_t)nonUniformThreads.width
            : (uint32_t)(threadgroupsPerGrid.width * threadsPerThreadgroup.width);
        const uint32_t gridH = (nonUniformThreads.height > 0)
            ? (uint32_t)nonUniformThreads.height
            : (uint32_t)(threadgroupsPerGrid.height * threadsPerThreadgroup.height);
        const uint32_t reg[4] = {
            _hasStageInRegion ? (uint32_t)_stageInRegion.origin.x : 0u,
            _hasStageInRegion ? (uint32_t)_stageInRegion.origin.y : 0u,
            _hasStageInRegion ? (uint32_t)_stageInRegion.size.width : (gridW ? gridW : 1u),
            _hasStageInRegion ? (uint32_t)_stageInRegion.size.height : (gridH ? gridH : 1u),
        };
        [self setBytes:reg length:sizeof(reg) atIndex:_pipeline->_stageInRegionBufSlot];
    }
    const uint32_t sCsMaxPerCb = nm_v2_cfg()->cs_max_per_cb;
    if (sCsMaxPerCb > 0u && _cmdBuf->_diagDispatchCount >= sCsMaxPerCb) {
        if (swappedSpecPipe) {
            _pipeline = origPipe;
            _computePipelineDirty = YES;
            _csBindlessDirty = YES;
            _hasLastDpWords = NO;
        }
        return;
    }
    if (!swappedSpecPipe && !origPipe->_isTpgSpecialized && origPipe->_pvtmemSizePerItem != 0u &&
        origPipe->_hasAirCompiled && origPipe->_function) {
        NMV2ComputePipelineState *activePipe =
            [origPipe _specializedPipelineForThreadsPerThreadgroup:threadsPerThreadgroup];
        if (activePipe != nil && activePipe != origPipe) {
            swappedSpecPipe = YES;
            _pipeline = activePipe;
            _computePipelineDirty = YES;
            _csBindlessDirty = YES;
            _hasLastDpWords = NO;
            nm_v2_cb_retain_fast(_cmdBuf, activePipe);
        }
    }
    struct RestoreSpecPipe {
        NMV2ComputeCommandEncoder *enc;
        NMV2ComputePipelineState *orig;
        BOOL swapped;
        ~RestoreSpecPipe() {
            if (swapped) {
                enc->_pipeline = orig;
                enc->_computePipelineDirty = YES;
                enc->_csBindlessDirty = YES;
                enc->_hasLastDpWords = NO;
            }
        }
    } restoreSpecPipe{self, origPipe, swappedSpecPipe};

    // #510 P1 #2/#3: Collect EVERY resource touched by this dispatch via bitmasks (reusing
    // _scratchPhysAcc with zero heap allocs!) and record them ATOMICALLY in one call.
    bool declaresWritableBuffer = false;
    {
        auto computeTexWritable = [&](__unsafe_unretained NMV2Texture *tex, uint32_t t) -> BOOL {
            if (!_pipeline->_hasBindingReflection) {
                return (tex->_desc.usage == MTLTextureUsageUnknown) ||
                       ((tex->_desc.usage & MTLTextureUsageShaderWrite) != 0);
            }
            return (t < 64u) ? ((_pipeline->_rwTexSlotMaskLo & (1ULL << t)) != 0ULL)
                             : ((_pipeline->_rwTexSlotMaskHi & (1ULL << (t - 64u))) != 0ULL);
        };
        _scratchPhysAcc.clear();
        uint64_t tmLo = _csTexMaskLo;
        while (tmLo != 0ULL) {
            const uint32_t t = (uint32_t)__builtin_ctzll(tmLo);
            tmLo &= (tmLo - 1ULL);
            __unsafe_unretained NMV2Texture *tex = _boundTextures[t];
            if (tex) nm_v2_append_texture_accesses(_scratchPhysAcc, tex, computeTexWritable(tex, t));
        }
        uint64_t tmHi = _csTexMaskHi;
        while (tmHi != 0ULL) {
            const uint32_t t = 64u + (uint32_t)__builtin_ctzll(tmHi);
            tmHi &= (tmHi - 1ULL);
            __unsafe_unretained NMV2Texture *tex = _boundTextures[t];
            if (tex) nm_v2_append_texture_accesses(_scratchPhysAcc, tex, computeTexWritable(tex, t));
        }
        uint32_t bmAcc = _csBufMask & _pipeline->_usedBufSlotMask;
        while (bmAcc != 0u) {
            const uint32_t slot = (uint32_t)__builtin_ctz(bmAcc);
            bmAcc &= (bmAcc - 1u);
            __unsafe_unretained NMV2Buffer *b = _boundBuffers[slot];
            if (!b || b->_res.token_id == 0 || b->_physRange.byteExtent == 0ULL) continue;
            const BOOL isUbo = (_pipeline->_uboSlotMask & (1u << slot)) != 0u;
            const BOOL bw = !isUbo &&
                (!_pipeline->_hasBindingReflection || ((_pipeline->_rwBufSlotMask & (1u << slot)) != 0u));
            const uint64_t subSz = _boundSizes[slot] ? _boundSizes[slot] : (b->_length - _boundOffsets[slot]);
            nm_v2_append_buffer_subrange_access(_scratchPhysAcc, b, _boundOffsets[slot], subSz, bw);
        }
        if (indirectBuf && indirectBuf->_physRange.byteExtent != 0ULL) {
            nm_v2_append_buffer_subrange_access(_scratchPhysAcc, indirectBuf, (uint64_t)indirectOffset, 12ULL, NO);
        }
        if (_declaredResources && _declaredResources.count > 0) {
            for (NMV2DeclaredResourceEntry *entry in _declaredResources) {
                if (!entry || !entry->_resource) continue;
                const BOOL dw = (entry->_usage & MTLResourceUsageWrite) != 0;
                if ([entry->_resource isKindOfClass:[NMV2Buffer class]]) {
                    NMV2Buffer *db = (NMV2Buffer *)entry->_resource;
                    declaresWritableBuffer |= (dw != NO);
                    if (db->_physRange.byteExtent != 0ULL) {
                        nm_v2_append_buffer_subrange_access(_scratchPhysAcc, db, 0ULL, (uint64_t)db->_length, dw);
                    }
                } else if ([entry->_resource isKindOfClass:[NMV2Texture class]]) {
                    nm_v2_append_texture_accesses(_scratchPhysAcc, (NMV2Texture *)entry->_resource, dw);
                }
            }
        }
        if (!_scratchPhysAcc.empty()) {
            BOOL didSplit = NO;
            if (![_cmdBuf _recordCommandAccesses:_scratchPhysAcc allowSplit:YES outDidSplit:&didSplit]) {
                return;
            }
            if (didSplit) {
                [self _resetComputeBatchStateOnSplit];
                [self _replayDeclaredResourcesToCurrentBatch];
            }
        }
    }
    const BOOL pipelineJustChanged = _computePipelineDirty;
    if (![self _flushComputePipeline]) return;
    if (indirectBuf) {
        if (indirectBuf->_res.token_id == 0 || (indirectOffset & 3u) != 0 ||
            indirectOffset > indirectBuf->_length ||
            12ULL > (uint64_t)(indirectBuf->_length - indirectOffset)) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(
                    NM_V2_ERR_INVALID_ARG,
                    @"dispatchThreadgroupsWithIndirectBuffer invalid alignment or range (requires 4B-aligned 12B)");
            }
            return;
        }
        nm_v2_cb_retain_fast(_cmdBuf, indirectBuf);
    }

    // Serial dispatches must see writes through persistent useResource: buffers
    // even when the next argument table has a different token. One buffer
    // barrier covers all such pointees. Keep concurrent encoders caller-ordered.
    if (_pendingDeclaredBufferWrite) {
        [self memoryBarrierWithScope:MTLBarrierScopeBuffers];
        if (_pendingDeclaredBufferWrite) return; // barrier failed, command buffer carries the error
    }

    const uint32_t csReflBufMask = nm_v2_disable_bindless_skip() ? 0xFFFFFFFFu : _pipeline->_usedBufSlotMask;
    const BOOL needCsBindless =
        nm_v2_disable_bindless_skip() || _csBindlessDirty || !_csHasEmittedBindless || _cachedCsHasBoundTex ||
        ((_csDirtyBufMask & csReflBufMask) != 0u);
    __unsafe_unretained NMV2TransientBO *descPool = nil;
    uint64_t descPoolOff = 0ULL;
    size_t csPoolBytes = 0u;
    uint8_t *poolBase = nullptr;
    BOOL csAnyBoundTex = NO;
    uint64_t stackIds[64];
    uint32_t stackGens[64];
    uint16_t stackKinds[64];
    uint16_t stackFlags[64];
    uint8_t stackWrites[64];
    uint32_t stackCount = 0u;
    std::vector<uint64_t> heapIds;
    std::vector<uint32_t> heapGens;
    std::vector<uint16_t> heapKinds;
    std::vector<uint16_t> heapFlags;
    std::vector<uint8_t> heapWrites;
    uint32_t csFinalRefCount = 0u;
    auto slotPtr = [&](uint32_t slot) -> uint32_t * {
        return reinterpret_cast<uint32_t *>(poolBase + (size_t)slot * NM_A740_BINDLESS_DESC_BYTES);
    };

    if (needCsBindless) {
        const uint32_t activeBufMask = _csBufMask & csReflBufMask;
        uint32_t maxSlot = _pipeline->_maxBindlessSlot;
        if (activeBufMask != 0u) {
            const uint32_t hiBuf = 31u - (uint32_t)__builtin_clz(activeBufMask);
            maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_BUFFER_BASE + hiBuf);
        }
        if (_csTexMaskHi != 0ULL) {
            const uint32_t hiTex = 64u + (63u - (uint32_t)__builtin_clzll(_csTexMaskHi));
            maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_TEXTURE_BASE + hiTex);
        } else if (_csTexMaskLo != 0ULL) {
            const uint32_t hiTex = 63u - (uint32_t)__builtin_clzll(_csTexMaskLo);
            maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_TEXTURE_BASE + hiTex);
        }
        if (_csSampMask != 0u) {
            const uint32_t hiSamp = 31u - (uint32_t)__builtin_clz((uint32_t)_csSampMask);
            maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_SAMPLER_BASE + hiSamp);
        }
        for (uint32_t i = 0; i < _pipeline->_inlineSamplerCount && i < kNMV2MaxInlineSamplers; ++i) {
            const uint32_t isSlot = _pipeline->_inlineSamplers[i].slot;
            if (isSlot >= NM_A740_SLOT_INLINE_SAMP_BASE &&
                isSlot < NM_A740_SLOT_INLINE_SAMP_BASE + NM_A740_SLOT_INLINE_SAMP_MAX) {
                maxSlot = std::max(maxSlot, isSlot);
            }
        }
        if (_pipeline->_usesBufferVaTable) {
            maxSlot = std::max(maxSlot, (uint32_t)NM_A740_SLOT_BUF_VA_TABLE);
        }
        const size_t csAlign = nm_v2_desc_page_align_enabled() ? 4096u : 64u;
        csPoolBytes = _pipeline->_usesArgbufSlots
            ? (size_t)NM_A740_BINDLESS_ARGBUF_TABLE_BYTES
            : (nm_v2_desc_page_align_enabled()
                   ? (size_t)NM_A740_BINDLESS_TABLE_BYTES
                   : ((((size_t)(maxSlot + 1u) * (size_t)NM_A740_BINDLESS_DESC_BYTES) + (csAlign - 1u)) & ~(csAlign - 1u)));
        if (!_pipeline->_usesArgbufSlots && !_pipeline->_hasBindingReflection) {
            csPoolBytes = (size_t)NM_A740_BINDLESS_TABLE_BYTES;
        }
        if (!_pipeline->_usesArgbufSlots) {
            if (csPoolBytes < csAlign) csPoolBytes = csAlign;
            if (csPoolBytes > (size_t)NM_A740_BINDLESS_TABLE_BYTES) {
                csPoolBytes = (size_t)NM_A740_BINDLESS_TABLE_BYTES;
            }
        }
        (void)nm_v2_cb_desc_arena_slice_fast(_cmdBuf, csPoolBytes, YES, &descPool, &descPoolOff);
        if (!descPool || !descPool->_res.cpu_ptr) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate compute bindless pool");
            }
            return;
        }
        poolBase = (uint8_t *)descPool->_res.cpu_ptr + descPoolOff;

        uint32_t boundCount = 0;
        uint32_t pushConstBytes = 0;
        uint64_t slotVAs[32] = {};
        auto pushRef = [&](const NmV2ResourceInfo &r, uint8_t isWrite) {
            if (r.token_id == 0) return;
            if (heapIds.empty() && stackCount < 64u) {
                stackIds[stackCount] = r.token_id;
                stackGens[stackCount] = r.token_generation;
                stackKinds[stackCount] = r.token_kind;
                stackFlags[stackCount] = r.token_flags;
                stackWrites[stackCount] = isWrite;
                stackCount += 1u;
                return;
            }
            if (heapIds.empty()) {
                heapIds.assign(stackIds, stackIds + stackCount);
                heapGens.assign(stackGens, stackGens + stackCount);
                heapKinds.assign(stackKinds, stackKinds + stackCount);
                heapFlags.assign(stackFlags, stackFlags + stackCount);
                heapWrites.assign(stackWrites, stackWrites + stackCount);
            }
            heapIds.push_back(r.token_id);
            heapGens.push_back(r.token_generation);
            heapKinds.push_back(r.token_kind);
            heapFlags.push_back(r.token_flags);
            heapWrites.push_back(isWrite);
        };

        uint32_t bm = activeBufMask;
        while (bm != 0u) {
            const uint32_t slot = (uint32_t)__builtin_ctz(bm);
            bm &= (bm - 1u);
            __unsafe_unretained NMV2Buffer *b = _boundBuffers[slot];
            __unsafe_unretained NMV2TransientBO *tb = _boundTransientBuffers[slot];
            const BOOL isUbo = (_pipeline->_uboSlotMask & (1u << slot)) != 0u;
            uint8_t isWrite =
                isUbo ? 0u
                      : ((!_pipeline->_hasBindingReflection || (_pipeline->_rwBufSlotMask & (1u << slot))) ? 1u : 0u);
            if (b && b->_res.token_id != 0) {
                if (b->_isGpuRo && isWrite != 0u && !_pipeline->_hasBindingReflection) isWrite = 0u;
                if (b->_isGpuRo && isWrite != 0u) {
                    NMV2_LOCK(_cmdBuf) {
                        _cmdBuf->_error = nm_make_error(
                            NM_V2_ERR_INVALID_ARG,
                            [NSString stringWithFormat:@"compute shader attempts GPU write to read-only buffer at slot %u", slot]);
                    }
                    return;
                }
                const uint8_t effWrite = isWrite;
                const uint64_t va = b->_res.gpu_va + _boundOffsets[slot];
                slotVAs[slot] = va;
                const uint64_t sz = _boundSizes[slot] ? _boundSizes[slot] : (b->_length - _boundOffsets[slot]);
                NmV2ResourceInfo boundRes = b->_res;
                uint64_t boundOff = _boundOffsets[slot];
                if (va != 0 && sz > 0) {
                    const NmEmitStatus pst = isUbo
                        ? nm_v2_pack_ubo_or_stage(_cmdBuf->_device, _cmdBuf, b, _boundOffsets[slot], sz,
                                                  slotPtr(NM_A740_SLOT_BUFFER_BASE + slot), &boundRes, &boundOff)
                        : nm_v2_pack_buffer_descriptor(va, sz, slotPtr(NM_A740_SLOT_BUFFER_BASE + slot));
                    if (pst != NM_EMIT_OK) {
                        NMV2_LOCK(_cmdBuf) {
                            _cmdBuf->_error = nm_make_error(
                                NM_V2_ERR_INVALID_ARG,
                                [NSString stringWithFormat:@"compute buffer slot %u descriptor pack failed (status=%d, va=0x%llx, sz=%llu)",
                                                           slot, (int)pst, (unsigned long long)va, (unsigned long long)sz]);
                        }
                        return;
                    }
                }
                pushRef(boundRes, effWrite);
                _cachedCsBoundIds[boundCount] = boundRes.token_id;
                _cachedCsBoundGens[boundCount] = boundRes.token_generation;
                _cachedCsBoundKinds[boundCount] = boundRes.token_kind;
                _cachedCsBoundOffsets[boundCount] = boundOff;
                _cachedCsBoundSlots[boundCount] = slot;
                _cachedCsBoundIsWrite[boundCount] = effWrite;
                boundCount += 1;
            } else if (tb && tb->_res.token_id != 0) {
                uint64_t tbOff = _boundOffsets[slot];
                uint64_t sz = _boundSizes[slot] ? _boundSizes[slot] : (tb->_res.size_bytes - tbOff);
                NmV2ResourceInfo boundTbRes = tb->_res;
                uint8_t tbWrite = 0u;
                if (isWrite != 0u) {
                    if (!tb->_isStandaloneWritable) {
                        if (sz > (uint64_t)(SIZE_MAX - 63u)) {
                            NMV2_LOCK(_cmdBuf) {
                                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                                @"compute writable setBytes size overflow");
                            }
                            return;
                        }
                        const size_t copyLen = (size_t)sz;
                        const size_t allocLen = (copyLen + 63u) & ~((size_t)63u);
                        const void *srcPtr = (tb->_res.cpu_ptr &&
                                              tbOff + copyLen <= tb->_res.size_bytes)
                            ? ((const uint8_t *)tb->_res.cpu_ptr + tbOff)
                            : nullptr;
                        NMV2TransientBO *rwBo = nm_v2_alloc_pooled_staging_bo(
                            _cmdBuf->_device, srcPtr, copyLen, allocLen ? allocLen : 64u, YES);
                        if (!rwBo || rwBo->_res.token_id == 0 || rwBo->_res.gpu_va == 0ULL) {
                            NMV2_LOCK(_cmdBuf) {
                                _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND,
                                                                @"compute writable setBytes staging BO alloc failed");
                            }
                            return;
                        }
                        rwBo->_isStandaloneWritable = YES;
                        nm_v2_cb_retain_fast(_cmdBuf, rwBo);
                        _boundTransientBuffers[slot] = rwBo;
                        _boundOffsets[slot] = 0ULL;
                        tb = rwBo;
                        tbOff = 0ULL;
                    }
                    boundTbRes = tb->_res;
                    tbWrite = 1u;
                }
                const uint64_t tbVa = boundTbRes.gpu_va + tbOff;
                slotVAs[slot] = tbVa;
                if (boundTbRes.gpu_va != 0 && sz > 0) {
                    const NmEmitStatus pst = isUbo
                        ? nm_v2_pack_ubo_descriptor(tbVa, sz,
                                                    slotPtr(NM_A740_SLOT_BUFFER_BASE + slot))
                        : nm_v2_pack_buffer_descriptor(tbVa, sz,
                                                       slotPtr(NM_A740_SLOT_BUFFER_BASE + slot));
                    if (pst != NM_EMIT_OK) {
                        NMV2_LOCK(_cmdBuf) {
                            _cmdBuf->_error = nm_make_error(
                                NM_V2_ERR_INVALID_ARG,
                                [NSString stringWithFormat:@"compute transient buffer slot %u descriptor pack failed (status=%d)",
                                                           slot, (int)pst]);
                        }
                        return;
                    }
                }
                pushRef(boundTbRes, tbWrite);
                _cachedCsBoundIds[boundCount] = boundTbRes.token_id;
                _cachedCsBoundGens[boundCount] = boundTbRes.token_generation;
                _cachedCsBoundKinds[boundCount] = boundTbRes.token_kind;
                _cachedCsBoundOffsets[boundCount] = tbOff;
                _cachedCsBoundSlots[boundCount] = slot;
                _cachedCsBoundIsWrite[boundCount] = tbWrite;
                boundCount += 1;
                if (!_pipeline->_hasBindingReflection && pushConstBytes < sizeof(_cachedCsPushConsts)) {
                    const uint8_t *srcBytes = _boundInlineBytes[slot].length > 0
                        ? (const uint8_t *)_boundInlineBytes[slot].bytes
                        : ((tb->_res.cpu_ptr && tbOff + sz <= tb->_res.size_bytes)
                            ? ((const uint8_t *)tb->_res.cpu_ptr + tbOff) : nullptr);
                    const size_t srcLen = _boundInlineBytes[slot].length > 0
                        ? (size_t)_boundInlineBytes[slot].length : (size_t)sz;
                    if (srcBytes && srcLen > 0) {
                        const size_t avail = sizeof(_cachedCsPushConsts) - pushConstBytes;
                        const size_t copyLen = (srcLen < avail) ? srcLen : avail;
                        memcpy(_cachedCsPushConsts + pushConstBytes, srcBytes, copyLen);
                        pushConstBytes += (uint32_t)copyLen;
                    }
                }
            }
        }
        _cachedCsBoundCount = boundCount;
        _cachedCsPushConstBytes = pushConstBytes;

        if (_pipeline->_usesBufferVaTable) {
            struct {
                uint64_t slotVAs[32];
                uint32_t dynTgBases[32];
            } vaTable = {};
            memcpy(vaTable.slotVAs, slotVAs, sizeof(slotVAs));
            uint32_t tgOff = ((uint32_t)_pipeline->_sharedSizeBytes + 15u) & ~15u;
            for (uint32_t k = 0; k < _pipeline->_dynTgSlotCount && k < 32u; ++k) {
                vaTable.dynTgBases[k] = tgOff;
                const uint32_t slot = _pipeline->_dynTgSlots[k];
                if (slot < kNMV2MaxComputeBufferSlots) {
                    tgOff += (uint32_t)((_threadgroupMemLengths[slot] + 15ULL) & ~15ULL);
                }
            }
            NMV2TransientBO *vaBo = nm_v2_alloc_pooled_staging_bo(
                _cmdBuf->_device, &vaTable, sizeof(vaTable), sizeof(vaTable), YES);
            if (!vaBo || vaBo->_res.token_id == 0 || vaBo->_res.gpu_va == 0ULL) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND,
                                                    @"compute buffer VA table staging BO alloc failed");
                }
                return;
            }
            nm_v2_cb_retain_fast(_cmdBuf, vaBo);
            if (nm_v2_pack_ubo_descriptor(vaBo->_res.gpu_va, sizeof(vaTable),
                                          slotPtr(NM_A740_SLOT_BUF_VA_TABLE)) != NM_EMIT_OK) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND,
                                                    @"compute buffer VA table UBO descriptor pack failed");
                }
                return;
            }
            pushRef(vaBo->_res, 0u);
        }

        BOOL anyBoundTex = NO;
        auto processCsTex = [&](uint32_t t) -> BOOL {
            __unsafe_unretained NMV2Texture *tex = _boundTextures[t];
            if (!tex) return YES;
            anyBoundTex = YES;
            if (![tex _packA740Descriptor:slotPtr(NM_A740_SLOT_TEXTURE_BASE + t)]) {
                nm_v2_oslog_err("cs.packTexDesc FAIL slot=%u fmt=%u mtlFmt=%lu type=%lu %lux%lu stride=%lu va=0x%llx lay=%u",
                                t, (unsigned)tex->_nmPixelFormat, (unsigned long)tex->_desc.pixelFormat,
                                (unsigned long)tex->_desc.textureType,
                                (unsigned long)tex->_desc.width, (unsigned long)tex->_desc.height,
                                (unsigned long)tex->_bytesPerRow, (unsigned long long)tex->_res.gpu_va,
                                (unsigned)tex->_layout);
                if (__builtin_expect(tex->_hasIosurfaceBacking, 0) &&
                    (tex->_iosurfaceShadowRoot || tex->_plane1ShadowRoot)) {
                    NMV2_LOCK(_cmdBuf) {
                        _cmdBuf->_error = nm_make_error(
                            NM_V2_ERR_INVALID_ARG,
                            [NSString stringWithFormat:@"compute shadowed texture slot %u descriptor pack failed", t]);
                    }
                    return NO;
                }
            }
            if (t == 0u && _pipeline->_usesCsMipViews) {
                static constexpr uint32_t kCsMipViewBaseSlot = 232u;
                static constexpr uint32_t kCsMipViewCount = 16u;
                const uint32_t viewMips = tex->_hwDescMips
                    ? tex->_hwDescMips
                    : (uint32_t)(tex->_desc.mipmapLevelCount ? tex->_desc.mipmapLevelCount : 1);
                const uint32_t baseW = tex->_hwDescWidth ? tex->_hwDescWidth : (uint32_t)tex->_desc.width;
                const uint32_t baseH = tex->_hwDescHeight ? tex->_hwDescHeight : (uint32_t)tex->_desc.height;
                const BOOL is3D = (tex->_desc.textureType == MTLTextureType3D);
                const BOOL isCube = (tex->_desc.textureType == MTLTextureTypeCube ||
                                     tex->_desc.textureType == MTLTextureTypeCubeArray);
                const uint32_t baseD = is3D ? (uint32_t)(tex->_desc.depth ? tex->_desc.depth : 1) : 1u;
                const uint32_t slices = (uint32_t)nm_v2_total_slices_for_desc(tex->_desc);
                const uint32_t hwSamples = nm_v2_tex_hw_sample_count(tex);
                uint32_t texType = isCube ? NM_A740_TEX_2D_ARRAY : nm_v2_map_tex_type(tex->_desc.textureType);
                if (hwSamples == 1u && texType == NM_A740_TEX_2D_MS) {
                    texType = NM_A740_TEX_2D;
                }
                const uint32_t pixFmt = tex->_nmPixelFormat
                    ? tex->_nmPixelFormat
                    : nm_v2_map_mtl_pixel_format((uint64_t)tex->_desc.pixelFormat);
                for (uint32_t lvl = 0u; lvl < kCsMipViewCount; ++lvl) {
                    uint32_t *dstSlot = slotPtr(kCsMipViewBaseSlot + lvl);
                    memset(dstSlot, 0, NM_A740_BINDLESS_DESC_BYTES);
                    if (lvl >= viewMips || tex->_res.gpu_va == 0ULL) continue;
                    if (lvl > 0u && (!tex->_hasMipLayout || tex->_layout == NM_LAYOUT_UBWC_4)) continue;
                    const uint32_t absLvl = (uint32_t)tex->_baseMipLevel + lvl;
                    if (tex->_hasMipLayout && absLvl >= tex->_mipLayout.mip_levels) continue;
                    NmA740TextureDescParams mp{};
                    mp.width = (baseW >> lvl) ? (baseW >> lvl) : 1u;
                    mp.height = (baseH >> lvl) ? (baseH >> lvl) : 1u;
                    mp.depth_or_layers = is3D ? ((baseD >> lvl) ? (baseD >> lvl) : 1u) : slices;
                    if (lvl == 0u) {
                        mp.gpu_va = tex->_res.gpu_va;
                        mp.stride_bytes = tex->_hwDescStride ? tex->_hwDescStride : (uint32_t)tex->_bytesPerRow;
                    } else {
                        const uint64_t relOff =
                            (uint64_t)tex->_mipLayout.level_offset[absLvl] -
                            (uint64_t)tex->_mipLayout.level_offset[tex->_baseMipLevel];
                        mp.gpu_va = tex->_res.gpu_va + relOff;
                        mp.stride_bytes = tex->_mipLayout.level_pitch[absLvl];
                    }
                    mp.mip_levels = 1u;
                    mp.sample_count = hwSamples;
                    mp.pixel_format = pixFmt;
                    mp.layout = tex->_layout;
                    mp.tex_type = texType;
                    uint32_t layerPitch = tex->_layerSizeBytes;
                    if (is3D && tex->_hasMipLayout && mp.depth_or_layers > 0u &&
                        tex->_mipLayout.level_size[absLvl] > 0u) {
                        layerPitch = (uint32_t)(tex->_mipLayout.level_size[absLvl] / (uint64_t)mp.depth_or_layers);
                    } else if (!is3D && layerPitch == 0u && tex->_hasMipLayout) {
                        layerPitch = tex->_mipLayout.layer_size_bytes;
                    }
                    const BOOL needsArrayPitch =
                        (mp.depth_or_layers > 1u) || (mp.tex_type == NM_A740_TEX_3D) ||
                        (mp.tex_type == NM_A740_TEX_2D_ARRAY) || (mp.tex_type == NM_A740_TEX_CUBE) ||
                        (tex->_layout != NM_LAYOUT_LINEAR);
                    mp.array_pitch_bytes = needsArrayPitch ? layerPitch : 0u;
                    mp.chroma_midpoint_x = 1;
                    mp.chroma_midpoint_y = 1;
                    (void)nm_v2_pack_texture_descriptor_ex(&mp, tex->_swizzle, 0.0f, dstSlot);
                }
            }
            BOOL texWritable = !_pipeline->_hasBindingReflection
                ? ((tex->_desc.usage == MTLTextureUsageUnknown) ||
                   ((tex->_desc.usage & MTLTextureUsageShaderWrite) != 0))
                : ((t < 64u) ? ((_pipeline->_rwTexSlotMaskLo & (1ULL << t)) != 0ULL)
                             : ((_pipeline->_rwTexSlotMaskHi & (1ULL << (t - 64u))) != 0ULL));
            if ((tex->_gpuReadOnly || tex->_isImmutableGpuRo) && texWritable && !_pipeline->_hasBindingReflection) {
                texWritable = NO;
            }
            if ((tex->_gpuReadOnly || tex->_isImmutableGpuRo) && texWritable) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(
                        NM_V2_ERR_INVALID_ARG,
                        [NSString stringWithFormat:@"compute shader attempts GPU write to read-only texture at slot %u", t]);
                }
                return NO;
            }
            const uint8_t tw = texWritable ? 1u : 0u;
            pushRef(tex->_res, tw);
            if (tex->_plane1Res.token_id != 0) pushRef(tex->_plane1Res, tw);
            return YES;
        };
        uint64_t ptLo = _csTexMaskLo;
        while (ptLo != 0ULL) {
            const uint32_t t = (uint32_t)__builtin_ctzll(ptLo);
            ptLo &= (ptLo - 1ULL);
            if (!processCsTex(t)) return;
        }
        uint64_t ptHi = _csTexMaskHi;
        while (ptHi != 0ULL) {
            const uint32_t t = 64u + (uint32_t)__builtin_ctzll(ptHi);
            ptHi &= (ptHi - 1ULL);
            if (!processCsTex(t)) return;
        }

        uint32_t sm = (uint32_t)_csSampMask;
        while (sm != 0u) {
            const uint32_t s = (uint32_t)__builtin_ctz(sm);
            sm &= (sm - 1u);
            __unsafe_unretained NMV2SamplerState *samp = _boundSamplers[s];
            if (samp) {
                memcpy(slotPtr(NM_A740_SLOT_SAMPLER_BASE + s), samp->_a740Descriptor,
                       NM_A740_BINDLESS_DESC_BYTES);
            }
        }
        for (uint32_t i = 0; i < _pipeline->_inlineSamplerCount && i < kNMV2MaxInlineSamplers; ++i) {
            const NMV2InlineSamplerSlot &is = _pipeline->_inlineSamplers[i];
            if (is.slot >= NM_A740_SLOT_INLINE_SAMP_BASE &&
                is.slot < NM_A740_SLOT_INLINE_SAMP_BASE + NM_A740_SLOT_INLINE_SAMP_MAX) {
                memcpy(slotPtr(is.slot), is.dwords, NM_A740_BINDLESS_DESC_BYTES);
            }
        }

        csFinalRefCount = heapIds.empty() ? stackCount : (uint32_t)heapIds.size();
        csAnyBoundTex = anyBoundTex;
        if (indirectBuf) {
            const int32_t brc = nm_v2_batch_set_compute_bindless_at(
                _cmdBuf->_batch, 0u, descPool->_res.token_id, descPool->_res.token_generation,
                descPool->_res.token_kind, descPool->_res.token_flags,
                descPoolOff, (uint64_t)csPoolBytes,
                csFinalRefCount ? (heapIds.empty() ? stackIds : heapIds.data()) : nullptr,
                csFinalRefCount ? (heapIds.empty() ? stackGens : heapGens.data()) : nullptr,
                csFinalRefCount ? (heapIds.empty() ? stackKinds : heapKinds.data()) : nullptr,
                csFinalRefCount ? (heapIds.empty() ? stackFlags : heapFlags.data()) : nullptr,
                csFinalRefCount ? (heapIds.empty() ? stackWrites : heapWrites.data()) : nullptr,
                csFinalRefCount);
            if (brc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(brc, @"nm_v2_batch_set_compute_bindless_at failed");
                }
                return;
            }
            _csBindlessDirty = NO;
            _csDirtyBufMask &= ~csReflBufMask;
            _cachedCsHasBoundTex = csAnyBoundTex;
            _csHasEmittedBindless = YES;
            _lastCsBindlessPso = _pipeline;
        }
    }

    if (!_tier2HeapsBound) {
        __unsafe_unretained NMV2DeviceState *devSt = _cmdBuf->_deviceState ? _cmdBuf->_deviceState : nm_v2_state(_cmdBuf->_device);
        NmV2ResourceInfo t2Tex{}, t2Smp{};
        if (devSt && [devSt _getTier2HeapTokensTex:&t2Tex smp:&t2Smp]) {
            (void)nm_v2_batch_set_compute_bindless(_cmdBuf->_batch, 2u, t2Tex.token_id,
                                                   t2Tex.token_generation, t2Tex.token_kind, t2Tex.token_flags);
            (void)nm_v2_batch_set_compute_bindless(_cmdBuf->_batch, 3u, t2Smp.token_id,
                                                   t2Smp.token_generation, t2Smp.token_kind, t2Smp.token_flags);
            _tier2HeapsBound = YES;
        }
    }

    __unsafe_unretained NMV2DeviceState *constDevSt = needCsBindless
        ? (_cmdBuf->_deviceState ? _cmdBuf->_deviceState : nm_v2_state(_cmdBuf->_device)) : nil;
    const BOOL isA750 = constDevSt && nm_v2_chip_has_a7xx_gen3_consts(constDevSt->_devInfo.chip_id);
    const BOOL needConstsUpload = nm_v2_disable_bindless_skip() || pipelineJustChanged || (isA750 && needCsBindless);

    uint32_t dpWords[16] = {};
    uint32_t dpVec4 = 0u;
    uint32_t dpSendVec4 = 0u;
    BOOL needDpUpload = NO;
    if (_pipeline->_wgoffsetConstid != 0xFCu) {
        dpVec4 = _pipeline->_wgoffsetConstid / 4u;
        // Driver params [7]/[11] describe the hardware physical wave size (A830 executes wave64
        // partitioned into two logical Metal SIMD32 groups, so physical sgSize stays 64 / shift 6).
        const uint32_t sgSize = (_pipeline->_subgroupSize >= 64u)
            ? _pipeline->_subgroupSize
            : (_pipeline->_threadsizeMode ? 128u : 64u);
        const uint32_t sgShift = (sgSize >= 128u) ? 7u : 6u;
        dpWords[0] = (uint32_t)threadgroupsPerGrid.width;
        dpWords[1] = (uint32_t)threadgroupsPerGrid.height;
        dpWords[2] = (uint32_t)threadgroupsPerGrid.depth;
        dpWords[3] = 3u;
        dpWords[4] = (uint32_t)nonUniformThreads.width;
        dpWords[5] = (uint32_t)nonUniformThreads.height;
        dpWords[6] = (uint32_t)nonUniformThreads.depth;
        dpWords[7] = sgSize;
        dpWords[8] = (uint32_t)threadsPerThreadgroup.width;
        dpWords[9] = (uint32_t)threadsPerThreadgroup.height;
        dpWords[10] = (uint32_t)threadsPerThreadgroup.depth;
        dpWords[11] = sgShift;
        const uint32_t availVec4 = (_pipeline->_constlenVec4s > dpVec4)
            ? (_pipeline->_constlenVec4s - dpVec4)
            : 4u;
        dpSendVec4 = (availVec4 < 4u) ? availVec4 : 4u;
        const BOOL dpUnchanged =
            !indirectBuf && _hasLastDpWords && !needConstsUpload &&
            _lastDpVec4 == dpVec4 &&
            memcmp(_lastDpWords, dpWords, sizeof(_lastDpWords)) == 0;
        needDpUpload = (dpSendVec4 > 0u && !dpUnchanged);
    }

    if (indirectBuf) {
        if (needConstsUpload) {
            if (_pipeline->_constsUboIdx >= 0 && _pipeline->_constantDataSize > 0) {
                const int32_t urc = nm_v2_batch_set_shader_ubo(
                    _cmdBuf->_batch, 5u /* SB6_CS_SHADER */, (uint32_t)_pipeline->_constsUboIdx,
                    _pipeline->_shaderRes.token_id, _pipeline->_shaderRes.token_generation,
                    _pipeline->_shaderRes.token_kind, _pipeline->_shaderRes.token_flags,
                    (uint64_t)_pipeline->_constantDataOffset, (uint64_t)_pipeline->_constantDataSize);
                if (urc != NM_V2_OK) {
                    NMV2_LOCK(_cmdBuf) {
                        _cmdBuf->_error = nm_make_error(urc, @"compute embedded constant-data UBO bind failed");
                    }
                    return;
                }
            }
            if (_pipeline->_immWords.length > 0) {
                const int32_t irc = nm_v2_batch_set_graphics_constants(
                    _cmdBuf->_batch, 5u /* SB6_CS_SHADER */, _pipeline->_immConstOffsetVec4,
                    (const uint8_t *)_pipeline->_immWords.bytes,
                    (uint32_t)_pipeline->_immWords.length);
                if (irc != NM_V2_OK) {
                    NMV2_LOCK(_cmdBuf) {
                        _cmdBuf->_error = nm_make_error(irc, @"compute immediate constants upload failed");
                    }
                    return;
                }
            }
        }
        if (needDpUpload) {
            const int32_t dprc = nm_v2_batch_set_graphics_constants(
                _cmdBuf->_batch, 5u /* SB6_CS_SHADER */,
                dpVec4, reinterpret_cast<const uint8_t *>(dpWords),
                dpSendVec4 * 16u);
            if (dprc != NM_V2_OK) {
                NMV2_LOCK(_cmdBuf) {
                    if (!_cmdBuf->_error) _cmdBuf->_error = nm_make_error(dprc, @"compute driver params upload failed");
                }
                return;
            }
            _hasLastDpWords = NO;
        }
    }

    const uint8_t *dispatchPushConsts = _pipeline->_hasBindingReflection ? nullptr : _cachedCsPushConsts;
    const uint32_t dispatchPushConstBytes = _pipeline->_hasBindingReflection ? 0u : _cachedCsPushConstBytes;
    // R13 P0-2: When SetComputeBindless was just emitted for this dispatch, it ALREADY recorded
    // every bound buffer (with exact token_flags & write mask) in HazardTracker/relocs/leases.
    // Passing bound buffers a SECOND time to DispatchCompute caused a bogus self-WAW CP_WAIT_FOR_IDLE
    // + CACHE_FLUSH barrier on every dispatch! Only pass cached bound buffers when bindless was skipped.
    const uint32_t dispBoundCount = (needCsBindless && !nm_v2_disable_bindless_skip()) ? 0u : _cachedCsBoundCount;

    if (nm_v2_cfg()->log_all_submits) {
        const char *fnName = (_pipeline->_function && _pipeline->_function->_name)
            ? _pipeline->_function->_name.UTF8String : "<unnamed>";
        uint32_t uboD0 = 0, uboD1 = 0, uboSlot = 0xFFu;
        if (poolBase && _pipeline->_uboSlotMask) {
            uboSlot = (uint32_t)__builtin_ctz(_pipeline->_uboSlotMask);
            const uint32_t *dp = slotPtr(NM_A740_SLOT_BUFFER_BASE + uboSlot);
            uboD0 = dp[0];
            uboD1 = dp[1];
        }
        nm_v2_diag_logf("CS-DISPATCH fn=%s grid=(%lu,%lu,%lu) tpg=(%lu,%lu,%lu) ind=%d shader_va=0x%llx instrlen=%u constlen=%u regs=%u/%u shared=%u pvt=%u/%u/%llx wg=%u/%u/%u rr=%u uboMask=0x%x rwBuf=0x%x tier2=%d descVa=0x%llx ubo[%u]=(%08x,%08x)",
                        fnName,
                        (unsigned long)threadgroupsPerGrid.width,
                        (unsigned long)threadgroupsPerGrid.height,
                        (unsigned long)threadgroupsPerGrid.depth,
                        (unsigned long)threadsPerThreadgroup.width,
                        (unsigned long)threadsPerThreadgroup.height,
                        (unsigned long)threadsPerThreadgroup.depth,
                        indirectBuf ? 1 : 0,
                        (unsigned long long)_pipeline->_shaderRes.gpu_va,
                        _pipeline->_instrlenBlocks,
                        _pipeline->_constlenVec4s,
                        _pipeline->_fullRegs, _pipeline->_halfRegs,
                        _pipeline->_sharedSizeBytes,
                        _pipeline->_pvtmemSizePerItem, _pipeline->_pvtmemTotalSize,
                        (unsigned long long)(_pipeline->_pvtmemBO ? _pipeline->_pvtmemBO->_res.gpu_va : 0ULL),
                        _pipeline->_wgidConstid, _pipeline->_wgsizeConstid, _pipeline->_wgoffsetConstid,
                        (unsigned)((_pipeline->_reflectFlags >> 8) & 1u),
                        _pipeline->_uboSlotMask, _pipeline->_rwBufSlotMask,
                        _tier2HeapsBound ? 1 : 0,
                        (unsigned long long)(descPool ? (descPool->_res.gpu_va + descPoolOff) : 0ULL),
                        uboSlot, uboD0, uboD1);
    }
    const char *sDumpCsDir = nm_v2_cfg()->dump_cs_dir;
    if (sDumpCsDir && sDumpCsDir[0] != '\0' && poolBase != nullptr) {
        static std::mutex sDumpCsMu;
        static std::unordered_set<uint64_t> sDumpCsVas;
        const uint64_t shVa = _pipeline->_shaderRes.gpu_va;
        bool shouldDump = false;
        {
            std::lock_guard<std::mutex> g(sDumpCsMu);
            if (sDumpCsVas.size() < 96u && sDumpCsVas.insert(shVa).second) {
                shouldDump = true;
            }
        }
        if (shouldDump) {
            mkdir(sDumpCsDir, 0755);
            char path[512];
            if (_pipeline->_function && _pipeline->_function->_ir3Bytecode.length > 0) {
                snprintf(path, sizeof(path), "%s/sh_%09llx.ir3", sDumpCsDir, (unsigned long long)shVa);
                if (FILE *fp = fopen(path, "wb")) {
                    fwrite(_pipeline->_function->_ir3Bytecode.bytes, 1,
                           (size_t)_pipeline->_function->_ir3Bytecode.length, fp);
                    fclose(fp);
                }
            }
            snprintf(path, sizeof(path), "%s/sh_%09llx.txt", sDumpCsDir, (unsigned long long)shVa);
            if (FILE *fp = fopen(path, "w")) {
                const char *fnName = (_pipeline->_function && _pipeline->_function->_name)
                    ? _pipeline->_function->_name.UTF8String : "<unnamed>";
                fprintf(fp, "fn=%s shader_va=0x%llx ir3_bytes=%lu instrlen=%u constlen=%u regs=%u/%u shared=%u pvt=%u/%u thrsz=%u flags=0x%x uboMask=0x%x rwBuf=0x%x rwTex=%016llx/%016llx\n",
                        fnName, (unsigned long long)shVa,
                        (unsigned long)(_pipeline->_function ? _pipeline->_function->_ir3Bytecode.length : 0),
                        _pipeline->_instrlenBlocks, _pipeline->_constlenVec4s,
                        _pipeline->_fullRegs, _pipeline->_halfRegs, _pipeline->_sharedSizeBytes,
                        _pipeline->_pvtmemSizePerItem, _pipeline->_pvtmemTotalSize,
                        _pipeline->_threadsizeMode, _pipeline->_reflectFlags,
                        _pipeline->_uboSlotMask, _pipeline->_rwBufSlotMask,
                        (unsigned long long)_pipeline->_rwTexSlotMaskHi,
                        (unsigned long long)_pipeline->_rwTexSlotMaskLo);
                fprintf(fp, "grid=(%lu,%lu,%lu) tpg=(%lu,%lu,%lu) ind=%d descVa=0x%llx\n",
                        (unsigned long)threadgroupsPerGrid.width,
                        (unsigned long)threadgroupsPerGrid.height,
                        (unsigned long)threadgroupsPerGrid.depth,
                        (unsigned long)threadsPerThreadgroup.width,
                        (unsigned long)threadsPerThreadgroup.height,
                        (unsigned long)threadsPerThreadgroup.depth,
                        indirectBuf ? 1 : 0,
                        (unsigned long long)(descPool->_res.gpu_va + descPoolOff));
                fclose(fp);
            }
        }
    }
    if (indirectBuf) {
        const uint32_t numWgConstVec4 =
            (_pipeline->_wgoffsetConstid != 0xFCu) ? (_pipeline->_wgoffsetConstid / 4u) : 0xFCu;
        const uint64_t indVa = indirectBuf->_res.gpu_va + (uint64_t)indirectOffset;
        const uint64_t indRem = (uint64_t)(indirectBuf->_length - indirectOffset);
        NmV2ResourceInfo scratchRes{};
        if (numWgConstVec4 != 0xFCu && (((indVa & 15ULL) != 0ULL) || indRem < 16ULL)) {
            NMV2TransientBO *scratchBo = nm_v2_alloc_pooled_staging_bo(
                _cmdBuf->_device, nullptr, 0, 64u, YES);
            if (!scratchBo) {
                NMV2_LOCK(_cmdBuf) {
                    _cmdBuf->_error = nm_make_error(NM_V2_ERR_BACKEND, @"failed to allocate 16B indirect CS scratch BO");
                }
                return;
            }
            nm_v2_cb_retain_fast(_cmdBuf, scratchBo);
            scratchRes = scratchBo->_res;
        }
        const int32_t irc = nm_v2_batch_dispatch_compute_indirect_ex2(
            _cmdBuf->_batch,
            indirectBuf->_res.token_id, indirectBuf->_res.token_generation,
            indirectBuf->_res.token_kind, indirectBuf->_res.token_flags,
            (uint64_t)indirectOffset,
            (uint32_t)threadsPerThreadgroup.width,
            (uint32_t)threadsPerThreadgroup.height,
            (uint32_t)threadsPerThreadgroup.depth,
            numWgConstVec4,
            dispBoundCount ? _cachedCsBoundIds : nullptr,
            dispBoundCount ? _cachedCsBoundGens : nullptr,
            dispBoundCount ? _cachedCsBoundKinds : nullptr,
            dispBoundCount ? _cachedCsBoundOffsets : nullptr,
            dispBoundCount ? _cachedCsBoundSlots : nullptr,
            dispBoundCount ? _cachedCsBoundIsWrite : nullptr,
            dispBoundCount,
            dispatchPushConsts, dispatchPushConstBytes,
            scratchRes.token_id, scratchRes.token_generation,
            scratchRes.token_kind, scratchRes.token_flags, 0ULL);
        if (irc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(irc, @"nm_v2_batch_dispatch_compute_indirect_ex2 failed");
            }
            return;
        }
        if (numWgConstVec4 != 0xFCu) {
            _hasLastDpWords = NO;
        }
    } else {
        uint32_t llx = 0u, lly = 0u, llz = 0u;
        if (nonUniformThreads.width > 0 && nonUniformThreads.height > 0 && nonUniformThreads.depth > 0 &&
            threadsPerThreadgroup.width > 0 && threadsPerThreadgroup.height > 0 &&
            threadsPerThreadgroup.depth > 0) {
            llx = (uint32_t)(((nonUniformThreads.width - 1u) % threadsPerThreadgroup.width) + 1u);
            lly = (uint32_t)(((nonUniformThreads.height - 1u) % threadsPerThreadgroup.height) + 1u);
            llz = (uint32_t)(((nonUniformThreads.depth - 1u) % threadsPerThreadgroup.depth) + 1u);
        }
        // R15-3: Submit bindless + embedded UBO + immediate consts + driver params + dispatch
        // in ONE single-lock FFI call (`nm_v2_batch_commit_compute_bundle`).
        NmV2ComputeBundle bundle{};
        bundle.flags = NM_V2_COMPUTE_BUNDLE_DISPATCH;
        if (needCsBindless && descPool) {
            bundle.flags |= NM_V2_COMPUTE_BUNDLE_BINDLESS;
            bundle.bl_slot = 0u;
            bundle.bl_pool_id = descPool->_res.token_id;
            bundle.bl_pool_gen = descPool->_res.token_generation;
            bundle.bl_pool_kind = descPool->_res.token_kind;
            bundle.bl_pool_flags = descPool->_res.token_flags;
            bundle.bl_offset = descPoolOff;
            bundle.bl_slice_bytes = (uint64_t)csPoolBytes;
            bundle.bl_ref_ids = csFinalRefCount ? (heapIds.empty() ? stackIds : heapIds.data()) : nullptr;
            bundle.bl_ref_gens = csFinalRefCount ? (heapIds.empty() ? stackGens : heapGens.data()) : nullptr;
            bundle.bl_ref_kinds = csFinalRefCount ? (heapIds.empty() ? stackKinds : heapKinds.data()) : nullptr;
            bundle.bl_ref_flags = csFinalRefCount ? (heapIds.empty() ? stackFlags : heapFlags.data()) : nullptr;
            bundle.bl_ref_writes = csFinalRefCount ? (heapIds.empty() ? stackWrites : heapWrites.data()) : nullptr;
            bundle.bl_ref_count = csFinalRefCount;
        }
        if (needConstsUpload) {
            if (_pipeline->_constsUboIdx >= 0 && _pipeline->_constantDataSize > 0) {
                bundle.flags |= NM_V2_COMPUTE_BUNDLE_CONSTS_UBO;
                bundle.ubo_idx = (uint32_t)_pipeline->_constsUboIdx;
                bundle.ubo_id = _pipeline->_shaderRes.token_id;
                bundle.ubo_gen = _pipeline->_shaderRes.token_generation;
                bundle.ubo_kind = _pipeline->_shaderRes.token_kind;
                bundle.ubo_flags = _pipeline->_shaderRes.token_flags;
                bundle.ubo_offset = (uint64_t)_pipeline->_constantDataOffset;
                bundle.ubo_size = (uint64_t)_pipeline->_constantDataSize;
            }
            if (_pipeline->_immWords.length > 0) {
                bundle.flags |= NM_V2_COMPUTE_BUNDLE_IMM_CONSTS;
                bundle.imm_dst_off_vec4s = _pipeline->_immConstOffsetVec4;
                bundle.imm_byte_len = (uint32_t)_pipeline->_immWords.length;
                bundle.imm_data = (const uint8_t *)_pipeline->_immWords.bytes;
            }
        }
        if (needDpUpload) {
            bundle.flags |= NM_V2_COMPUTE_BUNDLE_DP_CONSTS;
            bundle.dp_dst_off_vec4s = dpVec4;
            bundle.dp_byte_len = dpSendVec4 * 16u;
            bundle.dp_data = reinterpret_cast<const uint8_t *>(dpWords);
        }
        bundle.gx = (uint32_t)threadgroupsPerGrid.width;
        bundle.gy = (uint32_t)threadgroupsPerGrid.height;
        bundle.gz = (uint32_t)threadgroupsPerGrid.depth;
        bundle.lx = (uint32_t)threadsPerThreadgroup.width;
        bundle.ly = (uint32_t)threadsPerThreadgroup.height;
        bundle.lz = (uint32_t)threadsPerThreadgroup.depth;
        bundle.last_lx = llx;
        bundle.last_ly = lly;
        bundle.last_lz = llz;
        bundle.bound_ids = dispBoundCount ? _cachedCsBoundIds : nullptr;
        bundle.bound_gens = dispBoundCount ? _cachedCsBoundGens : nullptr;
        bundle.bound_kinds = dispBoundCount ? _cachedCsBoundKinds : nullptr;
        bundle.bound_offsets = dispBoundCount ? _cachedCsBoundOffsets : nullptr;
        bundle.bound_slots = dispBoundCount ? _cachedCsBoundSlots : nullptr;
        bundle.bound_is_write = dispBoundCount ? _cachedCsBoundIsWrite : nullptr;
        bundle.bound_count = dispBoundCount;
        bundle.push_const_bytes = dispatchPushConstBytes;
        bundle.push_consts = dispatchPushConsts;

        const int32_t drc = nm_v2_batch_commit_compute_bundle(_cmdBuf->_batch, &bundle);
        if (drc != NM_V2_OK) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(drc, @"nm_v2_batch_commit_compute_bundle failed");
            }
            return;
        }
        if (needCsBindless) {
            _csBindlessDirty = NO;
            _csDirtyBufMask &= ~csReflBufMask;
            _cachedCsHasBoundTex = csAnyBoundTex;
            _csHasEmittedBindless = YES;
            _lastCsBindlessPso = _pipeline;
        }
        if (needDpUpload) {
            memcpy(_lastDpWords, dpWords, sizeof(_lastDpWords));
            _lastDpVec4 = dpVec4;
            _hasLastDpWords = YES;
        }
    }
    _pendingDeclaredBufferWrite = (declaresWritableBuffer && _dispatchType == MTLDispatchTypeSerial) ? YES : NO;
    _cmdBuf->_diagDispatchCount += 1u;
    if (_pipeline) {
        const uint64_t gWork = (uint64_t)threadgroupsPerGrid.width * (uint64_t)threadgroupsPerGrid.height;
        const uint64_t prevWork = (uint64_t)_cmdBuf->_diagMaxCsGridX * (uint64_t)_cmdBuf->_diagMaxCsGridY;
        if (_pipeline->_pvtmemSizePerItem > _cmdBuf->_diagMaxCsPvt ||
            (_pipeline->_pvtmemSizePerItem == _cmdBuf->_diagMaxCsPvt && gWork >= prevWork)) {
            _cmdBuf->_diagMaxCsGridX = (uint32_t)threadgroupsPerGrid.width;
            _cmdBuf->_diagMaxCsGridY = (uint32_t)threadgroupsPerGrid.height;
            _cmdBuf->_diagMaxCsTpgX = (uint32_t)threadsPerThreadgroup.width;
            _cmdBuf->_diagMaxCsTpgY = (uint32_t)threadsPerThreadgroup.height;
            _cmdBuf->_diagMaxCsPvt = _pipeline->_pvtmemSizePerItem;
            _cmdBuf->_diagMaxCsRegs = _pipeline->_fullRegs;
        }
    }
    // iceland NMX (0040): a dispatch that writes a bound buffer (the bindings this dispatch packed or reused).
    const uint32_t sealBound = (_cachedCsBoundCount < kNMV2MaxComputeBufferSlots) ? _cachedCsBoundCount
                                                                                  : (uint32_t)kNMV2MaxComputeBufferSlots;
    for (uint32_t bi = 0; bi < sealBound; ++bi) {
        if (_cachedCsBoundIsWrite[bi] != 0u && _cachedCsBoundKinds[bi] == NM_RES_BUFFER) {
            _cmdBuf->_curBatchHasGpuBufferWrite = YES;
            break;
        }
    }
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid
       threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    [self _dispatchInternalWithGrid:threadgroupsPerGrid
                  nonUniformThreads:MTLSizeMake(0, 0, 0)
                     indirectBuffer:nil
                     indirectOffset:0
              threadsPerThreadgroup:threadsPerThreadgroup];
}
- (void)dispatchThreads:(MTLSize)threadsPerGrid
  threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (threadsPerGrid.width == 0 || threadsPerGrid.height == 0 || threadsPerGrid.depth == 0 ||
        threadsPerThreadgroup.width == 0 || threadsPerThreadgroup.height == 0 ||
        threadsPerThreadgroup.depth == 0) {
        return;
    }
    const MTLSize groups = MTLSizeMake(
        (threadsPerGrid.width + threadsPerThreadgroup.width - 1u) / threadsPerThreadgroup.width,
        (threadsPerGrid.height + threadsPerThreadgroup.height - 1u) / threadsPerThreadgroup.height,
        (threadsPerGrid.depth + threadsPerThreadgroup.depth - 1u) / threadsPerThreadgroup.depth);
    [self _dispatchInternalWithGrid:groups
                  nonUniformThreads:threadsPerGrid
                     indirectBuffer:nil
                     indirectOffset:0
              threadsPerThreadgroup:threadsPerThreadgroup];
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer
                          indirectBufferOffset:(NSUInteger)indirectBufferOffset
                         threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (![indirectBuffer isKindOfClass:[NMV2Buffer class]]) {
        if (_cmdBuf) {
            NMV2_LOCK(_cmdBuf) {
                _cmdBuf->_error = nm_make_error(NM_V2_ERR_INVALID_ARG,
                                                @"indirectBuffer is not a NativeAdrenoMetalV2 buffer");
            }
        }
        return;
    }
    [self _dispatchInternalWithGrid:MTLSizeMake(0, 0, 0)
                  nonUniformThreads:MTLSizeMake(0, 0, 0)
                     indirectBuffer:(NMV2Buffer *)indirectBuffer
                     indirectOffset:indirectBufferOffset
              threadsPerThreadgroup:threadsPerThreadgroup];
}
- (void)updateFence:(id<MTLFence>)fence {
    if (![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 1u);
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)waitForFence:(id<MTLFence>)fence {
    if (![fence isKindOfClass:[NMV2Fence class]] || !_cmdBuf || !_cmdBuf->_batch) return;
    [_cmdBuf->_retainedObjects addObject:fence];
    nm_v2_batch_fence_sync(_cmdBuf->_batch, 0u);
    _cmdBuf->_hasGpuCommands = YES;
}
- (void)setIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)intersectionFunctionTable atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTable; sSink = (uint32_t)bufferIndex + 19u;
}
- (void)setIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __nullable [__nonnull])intersectionFunctionTables withBufferRange:(NSRange)range {
    static volatile uint32_t sSink = 0; (void)intersectionFunctionTables; sSink = (uint32_t)range.length + 20u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer indirectBuffer:(id<MTLBuffer>)indirectRangeBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    static volatile uint32_t sSink = 0; (void)indirectCommandBuffer; (void)indirectRangeBuffer; sSink = (uint32_t)indirectBufferOffset + 21u;
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer withRange:(NSRange)executionRange {
    nm_v2_icb_compute(self, nm_v2_icb_snapshot(indirectCommandBuffer, executionRange, YES));
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)sampleBuffer atSampleIndex:(NSUInteger)sampleIndex withBarrier:(BOOL)barrier {
    static volatile uint32_t sSink = 0; (void)sampleBuffer; sSink = (uint32_t)(sampleIndex + (barrier ? 1u : 0u) + 23u);
}
- (void)setAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure atBufferIndex:(NSUInteger)bufferIndex {
    static volatile uint32_t sSink = 0; (void)accelerationStructure; sSink = (uint32_t)bufferIndex + 24u;
}
- (void)barrierAfterQueueStages:(MTLStages)afterStages beforeStages:(MTLStages)beforeStages {
    (void)afterStages; (void)beforeStages;
    [self memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    (void)stride;
    [self setBuffer:buffer offset:offset atIndex:index];
}
- (void)setBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    (void)stride;
    [self setBufferOffset:offset atIndex:index];
}
- (void)setBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets attributeStrides:(const NSUInteger [__nonnull])strides withRange:(NSRange)range {
    (void)strides;
    [self setBuffers:buffers offsets:offsets withRange:range];
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    (void)stride;
    [self setBytes:bytes length:length atIndex:index];
}
@end

#pragma clang diagnostic pop
