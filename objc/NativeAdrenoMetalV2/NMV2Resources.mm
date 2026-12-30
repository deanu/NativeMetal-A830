// SPDX-License-Identifier: MIT
// NMV2Resources.mm — LinearTextureLayout, Buffer, Texture, Heap, ResidencySet & row-copy helpers.

#import "NMV2HotInline.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

@implementation NMV2LinearTextureLayout
+ (void)load {
    Protocol *p = objc_getProtocol("MTLTextureLayout");
    if (p) class_addProtocol(self, p);
}
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)desc isHeapOrBufferBacked:(BOOL)isHeapOrBufferBacked {
    self = [super init];
    if (!self || !desc) return nil;
    uint32_t bw = 1u, bh = 1u, bpp = 0u;
    if (!nm_v2_texture_layout_block_metrics(desc.pixelFormat, &bw, &bh, &bpp)) {
        return nil;
    }
    const NSUInteger w = desc.width ? desc.width : 1u;
    const NSUInteger h = desc.height ? desc.height : 1u;
    const BOOL is3D = (desc.textureType == MTLTextureType3D);
    const NSUInteger d = is3D ? (desc.depth ? desc.depth : 1u) : 1u;
    const NSUInteger mips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1u;
    if (mips > 16u) return nil;
    NSUInteger slices = desc.arrayLength ? desc.arrayLength : 1u;
    if (desc.textureType == MTLTextureTypeCube) slices = 6u;
    else if (desc.textureType == MTLTextureTypeCubeArray) slices *= 6u;
    else if (is3D) slices = 1u;

    _width = w;
    _height = h;
    _depth = d;
    _mipLevels = mips;
    _arraySlices = slices;
    _is3D = is3D;
    _blockWidth = bw;
    _blockHeight = bh;
    _bytesPerBlock = bpp;
    _alignment = isHeapOrBufferBacked ? 256u : 64u;
    _copyGranularity = MTLSizeMake(bw, bh, 1u);

    uint64_t off = 0ULL;
    for (NSUInteger l = 0; l < mips; ++l) {
        const uint64_t lw = (w >> l) ? (uint64_t)(w >> l) : 1ULL;
        const uint64_t lh = (h >> l) ? (uint64_t)(h >> l) : 1ULL;
        const uint64_t ld = is3D ? ((d >> l) ? (uint64_t)(d >> l) : 1ULL) : 1ULL;
        const uint64_t bx = (lw + bw - 1ULL) / bw;
        const uint64_t by = (lh + bh - 1ULL) / bh;
        const uint64_t rowBytes = ((bx * (uint64_t)bpp) + 63ULL) & ~63ULL;
        const uint64_t sliceBytes = by * rowBytes;
        _levelOffset[l] = off;
        _levelRowBytes[l] = rowBytes;
        _levelSliceBytes[l] = sliceBytes;
        off += sliceBytes * ld;
        off = (off + 63ULL) & ~63ULL;
    }
    _sliceStrideBytes = (off + 63ULL) & ~63ULL;
    const uint64_t total = _sliceStrideBytes * (uint64_t)slices;
    const uint64_t alignMask = (uint64_t)_alignment - 1ULL;
    _size = (NSUInteger)std::max<uint64_t>((total + alignMask) & ~alignMask, (uint64_t)_alignment);

    // Deterministic non-zero 128-bit watermark uniquely identifying this linear layout.
    uint64_t k0 = 0x4E4D5632544C4159ULL ^ ((uint64_t)desc.pixelFormat << 32) ^ (uint64_t)w ^ ((uint64_t)h << 16);
    uint64_t k1 = 0x585231304C494E52ULL ^ ((uint64_t)d << 32) ^ ((uint64_t)mips << 24) ^
                  ((uint64_t)slices << 8) ^ ((uint64_t)bw << 4) ^ (uint64_t)bh ^ ((uint64_t)bpp << 48);
    if (k0 == 0ULL) k0 = 1ULL;
    if (k1 == 0ULL) k1 = 1ULL;
    _watermark.key[0] = k0;
    _watermark.key[1] = k1;
    return self;
}
- (NSUInteger)size { return _size; }
- (NSUInteger)alignment { return _alignment; }
- (MTLSize)copyGranularity { return _copyGranularity; }
- (NMV2TextureLayoutWatermark)watermark { return _watermark; }
- (void)initializeTextureMemory:(void *)textureMemory {
    if (textureMemory && _size > 0u) {
        memset(textureMemory, 0, _size);
    }
}
- (void)finalizeTextureMemory:(void *)textureMemory {
    (void)textureMemory;
}
- (void)_copyDirection:(BOOL)linearToTexture
           linearBytes:(void *)linearBytes
          linearOffset:(NSUInteger)linearOffset
     linearBytesPerRow:(NSUInteger)linearBytesPerRow
   linearBytesPerImage:(NSUInteger)linearBytesPerImage
         textureMemory:(void *)textureMemory
          textureSlice:(NSUInteger)textureSlice
          textureLevel:(NSUInteger)textureLevel
         textureRegion:(MTLRegion)textureRegion {
    if (!linearBytes || !textureMemory) return;
    if (textureLevel >= _mipLevels || textureSlice >= _arraySlices) return;
    const NSUInteger lw = (_width >> textureLevel) ? (_width >> textureLevel) : 1u;
    const NSUInteger lh = (_height >> textureLevel) ? (_height >> textureLevel) : 1u;
    const NSUInteger ld = _is3D ? ((_depth >> textureLevel) ? (_depth >> textureLevel) : 1u) : 1u;
    if (textureRegion.origin.x > lw || textureRegion.size.width > lw - textureRegion.origin.x ||
        textureRegion.origin.y > lh || textureRegion.size.height > lh - textureRegion.origin.y ||
        textureRegion.origin.z > ld || textureRegion.size.depth > ld - textureRegion.origin.z) {
        return;
    }
    if (textureRegion.size.width == 0u || textureRegion.size.height == 0u || textureRegion.size.depth == 0u) {
        return;
    }
    if ((_blockWidth > 1u && (textureRegion.origin.x % _blockWidth) != 0u) ||
        (_blockHeight > 1u && (textureRegion.origin.y % _blockHeight) != 0u)) {
        return;
    }
    const uint64_t copyBx = ((uint64_t)textureRegion.size.width + _blockWidth - 1ULL) / _blockWidth;
    const uint64_t copyBy = ((uint64_t)textureRegion.size.height + _blockHeight - 1ULL) / _blockHeight;
    const uint64_t rowCopyBytes = copyBx * (uint64_t)_bytesPerBlock;
    const uint64_t linBpr = linearBytesPerRow ? (uint64_t)linearBytesPerRow : rowCopyBytes;
    const uint64_t linBpi = linearBytesPerImage ? (uint64_t)linearBytesPerImage : (linBpr * copyBy);
    const uint64_t texRowBytes = _levelRowBytes[textureLevel];
    const uint64_t texSliceBytes = _levelSliceBytes[textureLevel];
    const uint64_t texBaseOff = (uint64_t)textureSlice * _sliceStrideBytes + _levelOffset[textureLevel];
    const uint64_t xByteOff = ((uint64_t)textureRegion.origin.x / _blockWidth) * (uint64_t)_bytesPerBlock;
    const uint64_t yBlockBase = (uint64_t)textureRegion.origin.y / _blockHeight;

    uint8_t *texPtr = (uint8_t *)textureMemory;
    uint8_t *linPtr = (uint8_t *)linearBytes;
    for (uint64_t z = 0ULL; z < (uint64_t)textureRegion.size.depth; ++z) {
        const uint64_t texZOff = texBaseOff + ((uint64_t)textureRegion.origin.z + z) * texSliceBytes;
        const uint64_t linZOff = (uint64_t)linearOffset + z * linBpi;
        for (uint64_t y = 0ULL; y < copyBy; ++y) {
            const uint64_t texOff = texZOff + (yBlockBase + y) * texRowBytes + xByteOff;
            if (texOff > (uint64_t)_size || rowCopyBytes > (uint64_t)_size - texOff) {
                return;
            }
            const uint64_t linOff = linZOff + y * linBpr;
            if (linearToTexture) {
                memcpy(texPtr + texOff, linPtr + linOff, (size_t)rowCopyBytes);
            } else {
                memcpy(linPtr + linOff, texPtr + texOff, (size_t)rowCopyBytes);
            }
        }
    }
}
- (void)copyFromLinearBytes:(const void *)linearBytes
               linearOffset:(NSUInteger)linearOffset
          linearBytesPerRow:(NSUInteger)linearBytesPerRow
        linearBytesPerImage:(NSUInteger)linearBytesPerImage
            toTextureMemory:(void *)textureMemory
               textureSlice:(NSUInteger)textureSlice
               textureLevel:(NSUInteger)textureLevel
              textureRegion:(MTLRegion)textureRegion {
    [self _copyDirection:YES
             linearBytes:(void *)linearBytes
            linearOffset:linearOffset
       linearBytesPerRow:linearBytesPerRow
     linearBytesPerImage:linearBytesPerImage
           textureMemory:textureMemory
            textureSlice:textureSlice
            textureLevel:textureLevel
           textureRegion:textureRegion];
}
- (void)copyFromTextureMemory:(const void *)textureMemory
                 textureSlice:(NSUInteger)textureSlice
                 textureLevel:(NSUInteger)textureLevel
                textureRegion:(MTLRegion)textureRegion
                toLinearBytes:(void *)linearBytes
                 linearOffset:(NSUInteger)linearOffset
            linearBytesPerRow:(NSUInteger)linearBytesPerRow
          linearBytesPerImage:(NSUInteger)linearBytesPerImage {
    [self _copyDirection:NO
             linearBytes:linearBytes
            linearOffset:linearOffset
       linearBytesPerRow:linearBytesPerRow
     linearBytesPerImage:linearBytesPerImage
           textureMemory:(void *)textureMemory
            textureSlice:textureSlice
            textureLevel:textureLevel
           textureRegion:textureRegion];
}
@end
NMV2_PRIVATE BOOL nm_v2_copy_2d_rows_safe(uint8_t *dstBase,
                                    uint64_t dstLimit,
                                    uint64_t dstStartOff,
                                    uint64_t dstPitch,
                                    uint64_t dstSliceStride,
                                    uint64_t dstPhysStartOff,
                                    const uint8_t *srcBase,
                                    uint64_t srcLimit,
                                    uint64_t srcStartOff,
                                    uint64_t srcPitch,
                                    uint64_t srcSliceStride,
                                    uint64_t srcPhysStartOff,
                                    BOOL samePhysicalBacking,
                                    size_t rowBytes,
                                    size_t height,
                                    size_t depth,
                                    BOOL forceSnapshotBounce) {
    if (rowBytes == 0 || height == 0 || depth == 0) return YES;
    if (!dstBase || !srcBase) return NO;
    // Overflow-safe span computation for bounds and overlap checks.
    if (height > 1u && srcPitch > UINT64_MAX / (uint64_t)(height - 1u)) return NO;
    if (height > 1u && dstPitch > UINT64_MAX / (uint64_t)(height - 1u)) return NO;
    const uint64_t srcRowSpan = (height > 1u) ? ((uint64_t)(height - 1u) * srcPitch) : 0ULL;
    const uint64_t dstRowSpan = (height > 1u) ? ((uint64_t)(height - 1u) * dstPitch) : 0ULL;
    if (srcRowSpan > UINT64_MAX - (uint64_t)rowBytes || dstRowSpan > UINT64_MAX - (uint64_t)rowBytes) return NO;
    const uint64_t srcSliceExtent = srcRowSpan + (uint64_t)rowBytes;
    const uint64_t dstSliceExtent = dstRowSpan + (uint64_t)rowBytes;
    if (depth > 1u && srcSliceStride > UINT64_MAX / (uint64_t)(depth - 1u)) return NO;
    if (depth > 1u && dstSliceStride > UINT64_MAX / (uint64_t)(depth - 1u)) return NO;
    const uint64_t srcDepthSpan = (depth > 1u) ? ((uint64_t)(depth - 1u) * srcSliceStride) : 0ULL;
    const uint64_t dstDepthSpan = (depth > 1u) ? ((uint64_t)(depth - 1u) * dstSliceStride) : 0ULL;
    if (srcDepthSpan > UINT64_MAX - srcSliceExtent || dstDepthSpan > UINT64_MAX - dstSliceExtent) return NO;
    const uint64_t srcTotalSpan = srcDepthSpan + srcSliceExtent;
    const uint64_t dstTotalSpan = dstDepthSpan + dstSliceExtent;
    if (srcStartOff > srcLimit || srcTotalSpan > srcLimit - srcStartOff) return NO;
    if (dstStartOff > dstLimit || dstTotalSpan > dstLimit - dstStartOff) return NO;

    const uint64_t srcVa = (uint64_t)(uintptr_t)srcBase + srcStartOff;
    const uint64_t dstVa = (uint64_t)(uintptr_t)dstBase + dstStartOff;
    BOOL overlaps = NO;
    BOOL dstAfterSrc = NO;
    BOOL vaMatchesPhys = YES;
    if (forceSnapshotBounce) {
        overlaps = YES;
        vaMatchesPhys = NO;
    } else if (samePhysicalBacking) {
        overlaps = nm_v2_u64_ranges_overlap(srcPhysStartOff, srcTotalSpan, dstPhysStartOff, dstTotalSpan);
        dstAfterSrc = (dstPhysStartOff > srcPhysStartOff);
        // #510 P1 #9: If the same IOSurface is mapped at two distinct virtual addresses, `memmove`
        // cannot detect intra-row physical overlap because the VAs are disjoint — force bounce copy!
        vaMatchesPhys = (dstPhysStartOff >= srcPhysStartOff)
            ? (dstVa >= srcVa && (dstVa - srcVa) == (dstPhysStartOff - srcPhysStartOff))
            : (srcVa >= dstVa && (srcVa - dstVa) == (srcPhysStartOff - dstPhysStartOff));
    } else {
        overlaps = nm_v2_u64_ranges_overlap(srcVa, srcTotalSpan, dstVa, dstTotalSpan);
        dstAfterSrc = (dstVa > srcVa);
    }

    if (!overlaps) {
        for (size_t z = 0; z < depth; ++z) {
            const uint64_t szOff = srcStartOff + (uint64_t)z * srcSliceStride;
            const uint64_t dzOff = dstStartOff + (uint64_t)z * dstSliceStride;
            for (size_t y = 0; y < height; ++y) {
                memcpy(dstBase + dzOff + (uint64_t)y * dstPitch,
                       srcBase + szOff + (uint64_t)y * srcPitch,
                       rowBytes);
            }
        }
        return YES;
    }

    if (vaMatchesPhys && srcPitch == dstPitch && (depth == 1u || srcSliceStride == dstSliceStride)) {
        for (size_t zi = 0; zi < depth; ++zi) {
            const size_t z = dstAfterSrc ? (depth - 1u - zi) : zi;
            const uint64_t szOff = srcStartOff + (uint64_t)z * srcSliceStride;
            const uint64_t dzOff = dstStartOff + (uint64_t)z * dstSliceStride;
            for (size_t yi = 0; yi < height; ++yi) {
                const size_t y = dstAfterSrc ? (height - 1u - yi) : yi;
                memmove(dstBase + dzOff + (uint64_t)y * dstPitch,
                        srcBase + szOff + (uint64_t)y * srcPitch,
                        rowBytes);
            }
        }
        return YES;
    }

    if (rowBytes > SIZE_MAX / height) return NO;
    const size_t sliceCopyBytes = rowBytes * height;
    if (sliceCopyBytes > SIZE_MAX / depth) return NO;
    const size_t totalCopyBytes = sliceCopyBytes * depth;
    uint8_t *tmp = (uint8_t *)malloc(totalCopyBytes);
    if (!tmp) return NO;
    uint8_t *wp = tmp;
    for (size_t z = 0; z < depth; ++z) {
        const uint64_t szOff = srcStartOff + (uint64_t)z * srcSliceStride;
        for (size_t y = 0; y < height; ++y) {
            memcpy(wp, srcBase + szOff + (uint64_t)y * srcPitch, rowBytes);
            wp += rowBytes;
        }
    }
    const uint8_t *rp = tmp;
    for (size_t z = 0; z < depth; ++z) {
        const uint64_t dzOff = dstStartOff + (uint64_t)z * dstSliceStride;
        for (size_t y = 0; y < height; ++y) {
            memcpy(dstBase + dzOff + (uint64_t)y * dstPitch, rp, rowBytes);
            rp += rowBytes;
        }
    }
    free(tmp);
    return YES;
}
@implementation NMV2Buffer
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalBuffer"; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)length { return _length; }
- (void *)contents {
    if ([self storageMode] == MTLStorageModePrivate) return nullptr;
    NmV2ResourceInfo res{};
    NMV2_LOCK_RAW(_purgeLock) {
        if (_backingPurged || _res.token_id == 0) return nullptr;
        res = _res;
    }
    if (_physRange.byteExtent > 0ULL) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            [st _invalidateShadowRootsOverlappingRange:_physRange];
        }
    }
    _contentsTouched.store(true, std::memory_order_release);
    if (_isHostImport && res.token_id != 0) {
        NMV2DeviceState *st = nm_v2_state(_device);
        const uint64_t curEpoch = st ? (st->_cpuDirtyEpoch.load(std::memory_order_acquire) + 1ULL) : 0ULL;
        if (curEpoch == 0ULL ||
            _lastCpuWrittenEpoch.load(std::memory_order_relaxed) != curEpoch) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev) {
                nm_v2_resource_mark_cpu_written(dev, res.token_id, res.token_generation,
                                                res.token_kind, res.token_flags);
                if (curEpoch != 0ULL) {
                    _lastCpuWrittenEpoch.store(curEpoch, std::memory_order_relaxed);
                }
            }
        }
    }
    return res.cpu_ptr;
}
- (uint64_t)gpuAddress {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0ULL : _res.gpu_va; }
}
- (MTLResourceID)gpuResourceID {
    NMV2_LOCK_RAW(_purgeLock) { return MTLResourceID{_backingPurged ? 0ULL : _res.gpu_va}; }
}
- (uint64_t)allocationID {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0ULL : _res.token_id; }
}
- (NSUInteger)allocatedSize {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0u : (NSUInteger)_res.size_bytes; }
}
- (MTLCPUCacheMode)cpuCacheMode {
    return (MTLCPUCacheMode)((_options & MTLResourceCPUCacheModeMask) >> MTLResourceCPUCacheModeShift);
}
- (MTLStorageMode)storageMode {
    return (MTLStorageMode)((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift);
}
- (MTLHazardTrackingMode)hazardTrackingMode {
    if (_heap) return [_heap hazardTrackingMode];
    const MTLResourceOptions htm = _options & MTLResourceHazardTrackingModeMask;
    if (htm == MTLResourceHazardTrackingModeUntracked) return MTLHazardTrackingModeUntracked;
    return MTLHazardTrackingModeTracked;
}
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLResourceOptions)unfilteredResourceOptions { return _options; }
- (NSUInteger)protectionOptions { return 0; }
- (NSUInteger)resourceIndex { return 0; }
- (MTLBufferSparseTier)sparseBufferTier { return MTLBufferSparseTierNone; }
- (IOSurfaceRef)iosurface { return _iosurface; }
- (IOSurfaceRef)_aneIOSurface { return _iosurface; }
- (uint64_t)parentGPUAddress { return _parentGPUAddress ? _parentGPUAddress : _res.gpu_va; }
- (void)setParentGPUAddress:(uint64_t)addr { _parentGPUAddress = addr; }
- (uint64_t)parentGPUSize { return _parentGPUSize ? _parentGPUSize : (uint64_t)_length; }
- (void)setParentGPUSize:(uint64_t)sz { _parentGPUSize = sz; }
- (BOOL)detachBacking { return NO; }
- (void)addDebugMarker:(NSString *)marker range:(NSRange)range { (void)marker; (void)range; }
- (void)removeAllDebugMarkers {}
- (id<MTLHeap>)heap { return _heap; }
- (NSUInteger)heapOffset { return _heapOffset; }
- (uint64_t)_currentPurgeGen {
    return _purgeGen.load(std::memory_order_acquire);
}
- (BOOL)_isPurgeableEligibleLocked {
    if (!nm_v2_volatile_backing_purge_enabled_dev(_device)) return NO;
    return (!_heap && !_smallSlab && !_noCopyRoot && !_iosurfaceRoot && !_iosurface &&
            !_isHostImport && _childViewPinCount == 0u && _length > 0 &&
            (_res.token_id != 0 || _backingPurged));
}
- (BOOL)_tryPurgeVolatileAtNs:(uint64_t)nowNs
                        force:(BOOL)force
            outNextDeadlineNs:(uint64_t *)outNextDeadlineNs
                       outGen:(uint64_t *)outGen {
    if (outNextDeadlineNs) *outNextDeadlineNs = UINT64_MAX;
    if (outGen) *outGen = _purgeGen.load(std::memory_order_acquire);
    NmV2ResourceInfo cand{};
    uint64_t snapGen = 0ULL;
    BOOL shouldUntrack = NO;
    NMV2_LOCK_RAW(_purgeLock) {
        snapGen = _purgeGen.load(std::memory_order_acquire);
        if (outGen) *outGen = snapGen;
        if (_backingPurged || ![self _isPurgeableEligibleLocked] ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile) {
            shouldUntrack = YES;
        } else if (force || (nowNs >= _volatileSinceNs && (nowNs - _volatileSinceNs) >= kNMV2VolatileIdleTtlNs)) {
            cand = _res;
        } else if (outNextDeadlineNs) {
            *outNextDeadlineNs = (_volatileSinceNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (_volatileSinceNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
    }
    if (shouldUntrack || cand.token_id == 0) {
        return shouldUntrack;
    }
    // Check active GPU leases strictly OUTSIDE _purgeLock so we never purge an in-flight BO.
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    uint32_t reusable = 0u;
    if (!dev ||
        nm_v2_resource_try_retire_for_reuse(dev, cand.token_id, cand.token_generation,
                                            cand.token_kind, cand.token_flags, &reusable) != NM_V2_OK ||
        reusable == 0u) {
        if (outNextDeadlineNs) {
            *outNextDeadlineNs = (nowNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (nowNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
        return NO;
    }
    NmV2ResourceInfo toDestroy{};
    NMV2_LOCK_RAW(_purgeLock) {
        const uint64_t curGen = _purgeGen.load(std::memory_order_acquire);
        if (curGen != snapGen || _backingPurged || ![self _isPurgeableEligibleLocked] ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile ||
            _res.token_id != cand.token_id || _res.token_generation != cand.token_generation) {
            if (outGen) *outGen = curGen;
            return NO;
        }
        _purgedAllocBytes = _res.size_bytes ? _res.size_bytes : (uint64_t)_length;
        toDestroy = _res;
        _res = NmV2ResourceInfo{};
        _ownedPoolEpoch = 0ULL;
        _backingPurged = YES;
        _purgeableState = MTLPurgeableStateEmpty;
        const uint64_t nextGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        if (outGen) *outGen = nextGen;
        shouldUntrack = YES;
    }
    if (toDestroy.token_id != 0 && dev) {
        nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                               toDestroy.token_kind, toDestroy.token_flags);
    }
    return shouldUntrack;
}

- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (state == MTLPurgeableStateKeepCurrent) {
        NMV2_LOCK_RAW(_purgeLock) {
            return nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        }
    }
    // M1-5: On v0.16.0+ gpu_abi.h (0x4133), delegate owned standalone BO purgeability directly to
    // kernel `GpuMethodBoState` so GPU VA and CPU mapping stay stable without BO destroy/recreate.
    {
        NmV2ResourceInfo curRes{};
        BOOL eligible = NO;
        NMV2_LOCK_RAW(_purgeLock) {
            eligible = [self _isPurgeableEligibleLocked] && !_backingPurged && _res.token_id != 0;
            if (eligible) curRes = _res;
        }
        if (eligible) {
            if (state == MTLPurgeableStateVolatile || state == MTLPurgeableStateEmpty) {
                nm_v2_device_drain_pending_submits_for_purge(st);
            }
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            uint32_t prevRaw = 0u;
            if (dev && nm_v2_resource_set_purgeable_state(
                           dev, curRes.token_id, curRes.token_generation,
                           curRes.token_kind, curRes.token_flags,
                           nm_v2_mtl_purgeable_to_v16(state), &prevRaw) == NM_V2_OK) {
                NMV2_LOCK_RAW(_purgeLock) {
                    _purgeableState = state;
                    _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                }
                return nm_v2_v16_to_mtl_purgeable(prevRaw);
            }
        }
    }
    if (state == MTLPurgeableStateEmpty) {
        NmV2ResourceInfo toDestroy{};
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL untrack = NO;
        uint64_t newGen = 0ULL;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (![self _isPurgeableEligibleLocked]) {
                _purgeableState = MTLPurgeableStateNonVolatile;
                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                return prev;
            }
            if (_res.token_id != 0) {
                _purgedAllocBytes = _res.size_bytes ? _res.size_bytes : (uint64_t)_length;
                toDestroy = _res;
                _res = NmV2ResourceInfo{};
                _ownedPoolEpoch = 0ULL;
            }
            _backingPurged = YES;
            _purgeableState = MTLPurgeableStateEmpty;
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
            untrack = YES;
        }
        if (untrack && st) [st _untrackVolatileResource:self expectedGen:newGen];
        if (toDestroy.token_id != 0) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev) {
                nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                                       toDestroy.token_kind, toDestroy.token_flags);
            }
        }
        return prev;
    }
    if (state == MTLPurgeableStateVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL track = NO;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (!_backingPurged) {
                _purgeableState = MTLPurgeableStateVolatile;
                _volatileSinceNs = nm_v2_uptime_ns();
                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                track = [self _isPurgeableEligibleLocked];
            }
        }
        if (track && st) [st _trackVolatileResource:self];
        return prev;
    }
    if (state == MTLPurgeableStateNonVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL needRecreate = NO;
        uint64_t allocBytes = 0ULL;
        uint64_t newGen = 0ULL;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (_backingPurged) {
                needRecreate = YES;
                allocBytes = _purgedAllocBytes ? _purgedAllocBytes : (uint64_t)_length;
            } else {
                _purgeableState = MTLPurgeableStateNonVolatile;
            }
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        }
        if (st) [st _untrackVolatileResource:self expectedGen:newGen];
        if (needRecreate) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            int32_t rc = NM_V2_ERR_INVALID_ARG;
            BOOL restored = NO;
            if (dev && allocBytes > 0ULL) {
                NmV2ResourceInfo info{};
                const uint64_t flags = _isGpuRo ? 1ULL : 0ULL;
                const uint32_t dim = (uint32_t)std::min<uint64_t>(allocBytes, UINT32_MAX);
                rc = nm_v2_resource_alloc(dev, NM_RES_BUFFER, allocBytes, 4096, NM_FMT_NONE,
                                          dim, 1u, dim, flags, &info);
                if (rc != NM_V2_OK && st) {
                    [st _reclaimGpuMemoryForAllocFailure];
                    info = NmV2ResourceInfo{};
                    rc = nm_v2_resource_alloc(dev, NM_RES_BUFFER, allocBytes, 4096, NM_FMT_NONE,
                                              dim, 1u, dim, flags, &info);
                }
                if (rc == NM_V2_OK && info.token_id != 0) {
                    if (info.cpu_ptr) {
                        const uint64_t zb = std::min<uint64_t>(info.size_bytes ? info.size_bytes : allocBytes, allocBytes);
                        memset(info.cpu_ptr, 0, (size_t)zb);
                        nm_v2_resource_mark_cpu_written(dev, info.token_id, info.token_generation,
                                                        info.token_kind, info.token_flags);
                    }
                    NmV2ResourceInfo stale{};
                    NMV2_LOCK_RAW(_purgeLock) {
                        if (_backingPurged) {
                            _res = info;
                            _backingPurged = NO;
                            _purgeableState = MTLPurgeableStateNonVolatile;
                            _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                            restored = YES;
                        } else {
                            stale = info;
                            restored = YES;
                        }
                    }
                    if (stale.token_id != 0) {
                        nm_v2_resource_destroy(dev, stale.token_id, stale.token_generation,
                                               stale.token_kind, stale.token_flags);
                    }
                }
            }
            if (!restored) {
                nm_v2_oslog_err("NMV2Buffer setPurgeableState:NonVolatile restore failed rc=%d bytes=%llu (staying Empty)",
                                rc, (unsigned long long)allocBytes);
            }
            return MTLPurgeableStateEmpty;
        }
        return prev;
    }
    return state;
}
- (BOOL)isPurgeable {
    NMV2_LOCK_RAW(_purgeLock) {
        const MTLPurgeableState st = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        return (st == MTLPurgeableStateVolatile || st == MTLPurgeableStateEmpty);
    }
}
- (BOOL)isComplete {
    if (_physRange.byteExtent > 0ULL) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st && [st _hasPendingShadowWritebackOverlappingRange:_physRange]) return NO;
    }
    return YES;
}
- (BOOL)isWriteComplete {
    return [self isComplete];
}
- (void)waitUntilComplete {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st) nm_v2_device_drain_pending_submits_for_purge(st);
    if (_physRange.byteExtent > 0ULL && st) {
        [st _waitForPendingShadowWritebacksOverlappingRange:_physRange];
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev) {
        (void)nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns());
    }
    if (_physRange.byteExtent > 0ULL && st) {
        [st _waitForPendingShadowWritebacksOverlappingRange:_physRange];
    }
}
- (BOOL)doesAliasResource:(id<MTLResource>)resource {
    if (!resource) return NO;
    if (resource == self) return YES;
    if ([resource isKindOfClass:[NMV2Buffer class]]) {
        NMV2Buffer *o = (NMV2Buffer *)resource;
        if (_heap && o->_heap == _heap && _heapAllocSize > 0 && o->_heapAllocSize > 0) {
            return (_heapOffset < o->_heapOffset + o->_heapAllocSize) &&
                   (o->_heapOffset < _heapOffset + _heapAllocSize);
        }
        if (_physRange.byteExtent > 0ULL && o->_physRange.byteExtent > 0ULL &&
            nm_v2_phys_ranges_overlap(_physRange, o->_physRange)) {
            return YES;
        }
        if (_res.gpu_va != 0 && o->_res.gpu_va != 0 && _length > 0 && o->_length > 0) {
            return (_res.gpu_va < o->_res.gpu_va + o->_length) &&
                   (o->_res.gpu_va < _res.gpu_va + _length);
        }
    } else if ([resource isKindOfClass:[NMV2Texture class]]) {
        NMV2Texture *o = (NMV2Texture *)resource;
        if (o->_parentBuffer == self) return YES;
        if (_heap && o->_heap == _heap && _heapAllocSize > 0 && o->_heapAllocSize > 0) {
            return (_heapOffset < o->_heapOffset + o->_heapAllocSize) &&
                   (o->_heapOffset < _heapOffset + _heapAllocSize);
        }
        if (_physRange.byteExtent > 0ULL) {
            NMV2PhysRange oRange{};
            if (nm_v2_texture_effective_phys_range(o, &oRange) &&
                nm_v2_phys_ranges_overlap(_physRange, oRange)) {
                return YES;
            }
            NMV2PhysRange oP1{};
            if (nm_v2_texture_effective_plane1_phys_range(o, &oP1) &&
                nm_v2_phys_ranges_overlap(_physRange, oP1)) {
                return YES;
            }
        }
        if (_res.gpu_va != 0 && o->_res.gpu_va != 0 && _length > 0 && o->_res.size_bytes > 0) {
            return (_res.gpu_va < o->_res.gpu_va + o->_res.size_bytes) &&
                   (o->_res.gpu_va < _res.gpu_va + _length);
        }
    }
    return NO;
}
- (BOOL)doesAliasAnyResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count {
    if (!resources) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        if ([self doesAliasResource:resources[i]]) return YES;
    }
    return NO;
}
- (BOOL)doesAliasAllResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count {
    if (!resources || count == 0) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        if (![self doesAliasResource:resources[i]]) return NO;
    }
    return YES;
}
- (void)makeAliasable {
    if (!_heap || _aliasable) return;
    _aliasable = YES;
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        nm_v2_resource_make_aliasable(dev, _res.token_id, _res.token_generation,
                                      _res.token_kind, _res.token_flags);
    }
    [_heap _reclaimAliasableRangeOffset:_heapOffset size:_heapAllocSize];
}
- (BOOL)isAliasable { return _aliasable; }
- (pid_t)responsibleProcess { return _responsiblePid; }
- (void)setResponsibleProcess:(pid_t)pid { _responsiblePid = pid; }
- (int)setOwnerWithIdentity:(uint32_t)identity { (void)identity; return 46 /* KERN_NOT_SUPPORTED */; }
- (void)didModifyRange:(NSRange)range {
    // R14-3 fast-path: owned buffers (_physRange.byteExtent == 0) AND unaliased Managed NoCopy
    // buffers that have never been GPU-written (with zero live shadow roots / faulted direct ranges
    // on this device) need zero weak-device loads, zero shadow scans, and zero prepare_cpu_read locks.
    NmV2Device *fastDev = _backendBox ? _backendBox->_dev : nullptr;
    if (fastDev && _res.token_id != 0) {
        if (_physRange.byteExtent == 0ULL) {
            nm_v2_resource_mark_cpu_written(fastDev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags);
            return;
        }
        if (_noCopyRoot &&
            _noCopyRoot->_allViewsManagedAtomic.load(std::memory_order_acquire) &&
            !_noCopyRoot->_everGpuWritten.load(std::memory_order_acquire) &&
            _backendBox->_liveShadowRootCount.load(std::memory_order_acquire) == 0u &&
            !_backendBox->_hasFaultedDirectRanges.load(std::memory_order_acquire)) {
            // Hold pure-leaf `_didModifyFastLock` across both the authoritative check AND
            // `nm_v2_resource_mark_cpu_written` (which only locks `d.pending_cpu_writes` and pushes
            // 1 token) so a concurrent demotion, GPU-write latch, shadow root creation, or direct
            // range fault can NEVER race with publishing `CpuDirty`!
            BOOL fastMarked = NO;
            os_unfair_lock_lock(&_backendBox->_didModifyFastLock);
            if (_noCopyRoot->_allViewsManagedAtomic.load(std::memory_order_relaxed) &&
                !_noCopyRoot->_everGpuWritten.load(std::memory_order_relaxed) &&
                _backendBox->_liveShadowRootCount.load(std::memory_order_relaxed) == 0u &&
                !_backendBox->_hasFaultedDirectRanges.load(std::memory_order_relaxed)) {
                if (range.length == 0 && range.location <= _length) {
                    fastMarked = YES;
                } else if (range.location <= _length && range.length <= (_length - range.location)) {
                    const int32_t mrc = nm_v2_resource_mark_cpu_written_range(
                        fastDev, _res.token_id, _res.token_generation,
                        _res.token_kind, _res.token_flags,
                        (uint64_t)range.location, (uint64_t)range.length);
                    fastMarked = (mrc == NM_V2_OK);
                } else {
                    const int32_t mrc = nm_v2_resource_mark_cpu_written(
                        fastDev, _res.token_id, _res.token_generation,
                        _res.token_kind, _res.token_flags);
                    fastMarked = (mrc == NM_V2_OK);
                }
            }
            os_unfair_lock_unlock(&_backendBox->_didModifyFastLock);
            if (fastMarked) return;
        }
    }
    // #510 F3 / F10: Publish CPU write to overlapping shadow roots AND all overlapping direct/host
    // import aliases under the whole-root CPU cache scope so another Clean direct import on the same
    // physical pages never skips dcache clean and an in-flight GPU write on another plane is never clobbered!
    if (_physRange.byteExtent > 0ULL) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            NMV2PhysRange subPr{};
            const BOOL hasSub = (range.length > 0 &&
                                 nm_v2_buffer_sub_phys_range(self, (uint64_t)range.location, (uint64_t)range.length, &subPr));
            const NMV2PhysRange &effRange = hasSub ? subPr : _physRange;
            [st _invalidateShadowRootsOverlappingRange:effRange];
            std::vector<NmV2ResourceInfo> extra;
            if (_res.token_id != 0) extra.push_back(_res);
            [st _markDirectRootsCpuWrittenOverlappingRange:effRange extraTokens:extra skipLeaseId:0ULL];
            return;
        }
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        nm_v2_resource_mark_cpu_written(dev, _res.token_id, _res.token_generation,
                                        _res.token_kind, _res.token_flags);
    }
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                          offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bytesPerRow
                                   bytesPerImage:(NSUInteger)bytesPerImage {
    // True zero-copy aliased texture view over `self` when 64B-aligned, or transparent 64B-pitched
    // shadow backing when `bytesPerRow` or `gpu_va + offset` fails Adreno 740 64B alignment.
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (!dev || !desc || desc.width == 0 || desc.height == 0) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (invalid_args dev=%d desc=%d w=%lu h=%lu)",
                        dev != nullptr, desc != nil,
                        (unsigned long)(desc ? desc.width : 0), (unsigned long)(desc ? desc.height : 0));
        return nil;
    }
    NmV2ResourceInfo parentRes{};
    BOOL parentValid = NO;
    NMV2_LOCK_RAW(_purgeLock) {
        if (!_backingPurged && _res.token_id != 0) {
            ++_childViewPinCount;
            parentRes = _res;
            parentValid = YES;
        }
    }
    if (_noCopyRoot && !_noCopyRoot->_everGpuWritten.load(std::memory_order_acquire)) {
        // R14-3: An aliased linear texture view could be rendered into or blit-written without
        // passing through `nm_v2_append_buffer_subrange_access`; conservatively latch slow path.
        NMV2BackendBox *bb = _backendBox ? _backendBox : _noCopyRoot->_backendBox;
        if (bb) os_unfair_lock_lock(&bb->_didModifyFastLock);
        _noCopyRoot->_everGpuWritten.store(true, std::memory_order_release);
        if (bb) os_unfair_lock_unlock(&bb->_didModifyFastLock);
    }
    if (!parentValid) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (backing_purged_or_empty len=%lu)", (unsigned long)_length);
        return nil;
    }
    BOOL pinTransferred = NO;
    struct BufPinGuard {
        NMV2Buffer *buf;
        BOOL *transferred;
        ~BufPinGuard() {
            if (*transferred) return;
            BOOL retrack = NO;
            NMV2_LOCK_RAW(buf->_purgeLock) {
                if (buf->_childViewPinCount > 0u) --buf->_childViewPinCount;
                if (buf->_childViewPinCount == 0u && !buf->_backingPurged &&
                    buf->_purgeableState == MTLPurgeableStateVolatile &&
                    [buf _isPurgeableEligibleLocked]) {
                    buf->_volatileSinceNs = nm_v2_uptime_ns();
                    buf->_purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                    retrack = YES;
                }
            }
            if (retrack) {
                if (NMV2DeviceState *st = nm_v2_state(buf->_device)) [st _trackVolatileResource:buf];
            }
        }
    } pinGuard{self, &pinTransferred};
    if (desc.sampleCount > 1 || (desc.mipmapLevelCount > 1)) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (samp_or_mips fmt=%lu type=%lu %lux%lu mips=%lu samp=%lu off=%lu bpr=%lu bpi=%lu len=%lu)",
                        (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                        (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned long)desc.mipmapLevelCount, (unsigned long)desc.sampleCount,
                        (unsigned long)offset, (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                        (unsigned long)_length);
        return nil;
    }
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    if (fmt == NM_FMT_NONE || !nm_v2_a840_format_allowed(nm_v2_device_chip_id(_device), fmt)) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (unmapped_fmt mtlFmt=%lu type=%lu %lux%lu off=%lu bpr=%lu bpi=%lu len=%lu)",
                        (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                        (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned long)offset, (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                        (unsigned long)_length);
        return nil;
    }
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    if (nm_v2_is_bc_format(fmt) != 0u && desc.textureType == MTLTextureTypeTextureBuffer) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (compressed texture buffer mtlFmt=%lu)",
                        (unsigned long)desc.pixelFormat);
        return nil;
    }
    const NSUInteger bpr = bytesPerRow
        ? bytesPerRow
        : (NSUInteger)nm_v2_required_linear_bytes_per_row(fmt, (uint32_t)desc.width);
    const uint64_t nblocksX = ((uint64_t)desc.width + (uint64_t)bw - 1ULL) / (uint64_t)bw;
    const uint64_t nblocksY = ((uint64_t)desc.height + (uint64_t)bh - 1ULL) / (uint64_t)bh;
    if (bpr == 0 || bpp == 0 || nblocksY > (UINT64_MAX / (uint64_t)bpr)) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (bad_bpr mtlFmt=%lu nmFmt=%u bpp=%u %lux%lu bpr=%lu)",
                        (unsigned long)desc.pixelFormat, (unsigned)fmt, (unsigned)bpp,
                        (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)bpr);
        return nil;
    }
    const uint64_t rowPixelsBytes = nblocksX * (uint64_t)bpp;
    if (rowPixelsBytes > (uint64_t)bpr) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (bpr_too_small mtlFmt=%lu %lux%lu bpp=%u bpr=%lu)",
                        (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned)bpp, (unsigned long)bpr);
        return nil;
    }
    const uint64_t tightSliceBytes =
        ((nblocksY > 1u) ? ((nblocksY - 1u) * (uint64_t)bpr) : 0ULL) + rowPixelsBytes;
    const uint64_t fullSliceBytes = (uint64_t)bpr * nblocksY;
    const NSUInteger zOrLayers = (desc.textureType == MTLTextureType3D)
        ? (desc.depth ? desc.depth : 1)
        : nm_v2_total_slices_for_desc(desc);
    const uint64_t sliceStride = (bytesPerImage >= tightSliceBytes)
        ? (uint64_t)bytesPerImage
        : ((zOrLayers > 1) ? ((fullSliceBytes + 4095ULL) & ~4095ULL) : fullSliceBytes);
    if (sliceStride == 0 || zOrLayers > (NSUInteger)(UINT64_MAX / sliceStride)) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (slice_overflow mtlFmt=%lu %lux%lu z=%lu stride=%llu)",
                        (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned long)zOrLayers, (unsigned long long)sliceStride);
        return nil;
    }
    const uint64_t requiredEndBytes = (zOrLayers > 1u)
        ? (sliceStride * (uint64_t)(zOrLayers - 1u) + tightSliceBytes)
        : tightSliceBytes;
    if (offset > _length || requiredEndBytes > (uint64_t)(_length - offset)) {
        nm_v2_oslog_err("buf.newLinearTex -> nil (oob mtlFmt=%lu type=%lu %lux%lu z=%lu off=%lu bpr=%lu bpi=%lu req=%llu len=%lu)",
                        (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                        (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)zOrLayers,
                        (unsigned long)offset, (unsigned long)bpr, (unsigned long)bytesPerImage,
                        (unsigned long long)requiredEndBytes, (unsigned long)_length);
        return nil;
    }
    const uint64_t availBytes = (uint64_t)(_length - offset);
    const uint64_t fullViewBytes = sliceStride * (uint64_t)zOrLayers;
    const uint64_t viewBytes = (fullViewBytes <= availBytes) ? fullViewBytes : availBytes;
    const BOOL multiLayer = (zOrLayers > 1) ||
        (desc.textureType == MTLTextureType3D) ||
        (desc.textureType == MTLTextureTypeCube) ||
        (desc.textureType == MTLTextureTypeCubeArray);

    const BOOL needsAlignShadow =
        ((bpr & 63u) != 0u) || (((parentRes.gpu_va + (uint64_t)offset) & 63ULL) != 0ULL);
    if (needsAlignShadow && (bw > 1u || bh > 1u)) {
        // The alignment shadow copies pixel rows; compressed formats would need block rows.
        nm_v2_oslog_err("buf.newLinearTex -> nil (compressed format needs 64B-aligned address and bytesPerRow mtlFmt=%lu)",
                        (unsigned long)desc.pixelFormat);
        return nil;
    }
    if (needsAlignShadow && parentRes.cpu_ptr != nullptr) {
        const NSUInteger shadowBpr = (bpr + 63u) & ~((NSUInteger)63u);
        const uint64_t rawShadowSlice = (uint64_t)shadowBpr * nblocksY;
        const uint64_t shadowSliceStride = multiLayer ? ((rawShadowSlice + 4095ULL) & ~4095ULL) : rawShadowSlice;
        const uint64_t shadowTotal = shadowSliceStride * (uint64_t)zOrLayers;
        NmV2ResourceInfo shadowInfo{};
        const int32_t arc = nm_v2_resource_alloc(dev, NM_RES_TEXTURE_2D, shadowTotal, 4096, fmt,
                                                 (uint32_t)desc.width, (uint32_t)desc.height,
                                                 (uint32_t)shadowBpr, 0, &shadowInfo);
        if (arc != NM_V2_OK) {
            nm_v2_oslog_err("buf.newLinearTex -> nil (shadow_alloc rc=%d mtlFmt=%lu %lux%lu bpr=%lu->%lu)",
                            arc, (unsigned long)desc.pixelFormat, (unsigned long)desc.width,
                            (unsigned long)desc.height, (unsigned long)bpr, (unsigned long)shadowBpr);
            return nil;
        }
        NMV2Texture *tex = [[NMV2Texture alloc] init];
        tex->_device = _device;
        tex->_backendBox = _backendBox;
        tex->_parentBuffer = self;
        tex->_hasIosurfaceBacking = (_iosurface != nullptr);
        tex->_pinnedParentBuffer = YES;
        pinTransferred = YES;
        tex->_res = shadowInfo;
        tex->_desc = [desc copy];
        tex->_bytesPerRow = shadowBpr;
        tex->_bytesPerImage = (NSUInteger)shadowSliceStride;
        tex->_layerSizeBytes = (multiLayer && shadowSliceStride <= UINT32_MAX) ? (uint32_t)shadowSliceStride : 0u;
        tex->_bufferOffset = offset;
        tex->_nmPixelFormat = fmt;
        tex->_gpuReadOnly = _isGpuRo;
        tex->_isImmutableGpuRo = _isGpuRo;
        tex->_isBufferShadow = YES;
        tex->_bufShadowOrigBpr = bpr;
        tex->_bufShadowLastRowBytes = (NSUInteger)rowPixelsBytes;
        tex->_bufShadowHeight = (NSUInteger)nblocksY;
        tex->_bufShadowSlices = zOrLayers;
        tex->_bufShadowSrcSliceStride = sliceStride;
        tex->_bufShadowDstSliceStride = shadowSliceStride;
        nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
        nm_v2_sync_buffer_shadow_tex(tex);
        return tex;
    }

    NmV2ResourceInfo viewInfo{};
    const int32_t vrc = nm_v2_resource_create_view(dev, parentRes.token_id, parentRes.token_generation,
                                                   parentRes.token_kind, parentRes.token_flags,
                                                   NM_RES_TEXTURE_2D, (uint64_t)offset, viewBytes,
                                                   fmt, (uint32_t)desc.width, (uint32_t)desc.height,
                                                   (uint32_t)bpr, &viewInfo);
    if (vrc != NM_V2_OK) {
        char errBuf[256];
        const char *detail = nm_v2_fetch_dev_err(dev, errBuf, sizeof(errBuf));
        nm_v2_oslog_err("buf.newLinearTex -> nil (create_view rc=%d mtlFmt=%lu %lux%lu off=%lu bpr=%lu viewBytes=%llu detail=%s)",
                        vrc, (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned long)offset, (unsigned long)bpr, (unsigned long long)viewBytes, detail);
        return nil;
    }
    NMV2Texture *tex = [[NMV2Texture alloc] init];
    tex->_device = _device;
    tex->_backendBox = _backendBox;
    tex->_parentBuffer = self;
    tex->_hasIosurfaceBacking = (_iosurface != nullptr);
    tex->_pinnedParentBuffer = YES;
    pinTransferred = YES;
    tex->_res = viewInfo;
    tex->_desc = [desc copy];
    tex->_bytesPerRow = bpr;
    tex->_bytesPerImage = (NSUInteger)sliceStride;
    tex->_layerSizeBytes = (multiLayer && sliceStride <= UINT32_MAX) ? (uint32_t)sliceStride : 0u;
    tex->_bufferOffset = offset;
    tex->_nmPixelFormat = fmt;
    tex->_gpuReadOnly = _isGpuRo;
    tex->_isImmutableGpuRo = _isGpuRo;
    nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
    return tex;
}
- (id<MTLTexture>)newTiledTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                         offset:(NSUInteger)offset
                                    bytesPerRow:(NSUInteger)bytesPerRow {
    return [self newLinearTextureWithDescriptor:desc offset:offset bytesPerRow:bytesPerRow bytesPerImage:0];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                    offset:(NSUInteger)offset
                               bytesPerRow:(NSUInteger)bytesPerRow {
    return [self newLinearTextureWithDescriptor:desc offset:offset bytesPerRow:bytesPerRow bytesPerImage:0];
}
- (void)dealloc {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st) nm_v2_device_drain_pending_submits_for_purge(st);
    if (_physRange.byteExtent > 0ULL && st) {
        [st _invalidateShadowRootsOverlappingRange:_physRange];
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    uint32_t hostDestroyStatus = NM_V2_DESTROY_FREED;
    if (_smallSlab) {
        // nm03 P0-3: Dual-gate small-buffer slab slice teardown (ObjC dealloc + 0-trap status-page retire).
        const NmV2ResourceInfo savedRes = _res;
        uint32_t sliceDestroyStatus = NM_V2_DESTROY_FREED;
        if (dev && _res.token_id != 0) {
            (void)nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags, &sliceDestroyStatus);
            _res.token_id = 0;
        }
        if (st) {
            if (sliceDestroyStatus == NM_V2_DESTROY_FREED) {
                [st _returnSmallBufferSliceToSlab:_smallSlab
                                           offset:_smallSliceOffset
                                             size:_smallSliceAllocSize];
            } else {
                [st _deferSmallBufferSliceRetireSlab:_smallSlab
                                                 res:savedRes
                                              offset:_smallSliceOffset
                                                size:_smallSliceAllocSize];
            }
        }
        _smallSlab = nil;
    } else if (_noCopyRoot) {
        // nm03 P0-2: Shared 16 KiB-aligned noCopy host import root. Always destroy our view token
        // first (waiting if GPU-dirty/in-flight), then decrement root refcount (freeing kernel BO
        // strictly when the last sibling buffer releases), strictly BEFORE invoking `_deallocator`.
        uint32_t viewDestroyStatus = NM_V2_DESTROY_FREED;
        if (dev && _res.token_id != 0) {
            if (nm_v2_resource_is_gpu_dirty(dev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags) != 0 ||
                (_noCopyRoot->_res.token_id != 0 &&
                 nm_v2_resource_is_gpu_dirty(dev, _noCopyRoot->_res.token_id,
                                             _noCopyRoot->_res.token_generation,
                                             _noCopyRoot->_res.token_kind,
                                             _noCopyRoot->_res.token_flags) != 0)) {
                const uint64_t chkVa = _noCopyRoot->_res.cpu_ptr
                    ? (uint64_t)(uintptr_t)_noCopyRoot->_res.cpu_ptr
                    : (uint64_t)(uintptr_t)_res.cpu_ptr;
                const uint64_t chkSz = _noCopyRoot->_res.cpu_ptr
                    ? _noCopyRoot->_res.size_bytes
                    : _res.size_bytes;
                if (nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK &&
                    nm_v2_vm_range_is_mapped_rw(chkVa, chkSz)) {
                    (void)nm_v2_resource_prepare_cpu_read(dev, _res.token_id, _res.token_generation,
                                                          _res.token_kind, _res.token_flags);
                }
            }
            (void)nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags, &viewDestroyStatus);
            if (viewDestroyStatus == NM_V2_DESTROY_PENDING) {
                if (nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK) {
                    (void)nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                                    _res.token_kind, _res.token_flags, &viewDestroyStatus);
                }
            } else if (viewDestroyStatus == NM_V2_DESTROY_FAILED) {
                (void)nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                                _res.token_kind, _res.token_flags, &viewDestroyStatus);
            }
            _res.token_id = 0;
        }
        // nm03 P0-2: Queue our host deallocator onto `_noCopyRoot` strictly BEFORE decrementing
        // `_refCount`, so sibling A never frees/unmaps shared pages while sibling B or the kernel
        // BO mapping is still live! All queued deallocators run strictly AFTER `_refCount` hits 0
        // AND kernel `BO_FREE` returns `NM_V2_DESTROY_FREED` (outside all locks).
        const BOOL viewFreed = (viewDestroyStatus == NM_V2_DESTROY_FREED);
        void (^myDealloc)(void *, NSUInteger) = _deallocator;
        void *const myPtr = _noCopyPtr;
        const NSUInteger myLen = _noCopyLen;
        _deallocator = nil;
        if (myDealloc || !viewFreed) {
            NMV2_LOCK_RAW(_noCopyRoot->_deallocLock) {
                if (!viewFreed) {
                    _noCopyRoot->_anyViewFailedDestroy = YES;
                }
                if (myDealloc) {
                    _noCopyRoot->_deferredDeallocs.push_back(
                        NMV2DeferredNoCopyDealloc{myDealloc, myPtr, myLen});
                }
            }
        }
        uint32_t rootDestroyStatus = NM_V2_DESTROY_FREED;
        if (st) {
            [st _releaseNoCopyRoot:_noCopyRoot
                hasDeferredDealloc:(myDealloc != nil)
                  outDestroyStatus:&rootDestroyStatus];
        } else {
            const uint32_t prev = _noCopyRoot->_refCount.fetch_sub(1u, std::memory_order_acq_rel);
            if (prev <= 1u) {
                rootDestroyStatus = [_noCopyRoot _destroyBoAndRunDeferredDeallocatorsWithDev:dev];
            }
        }
        _noCopyRoot = nil;
        hostDestroyStatus = (viewFreed && rootDestroyStatus == NM_V2_DESTROY_FREED)
            ? NM_V2_DESTROY_FREED
            : NM_V2_DESTROY_PENDING;
    } else if (dev) {
        // Legacy/non-shared buffer teardown (IOSurface-backed, heap-backed, or standalone BO).
        const BOOL hostView = _isHostImport && _rootRes.token_id != 0 && _rootRes.token_id != _res.token_id;
        if (hostView && _res.token_id != 0) {
            if (nm_v2_resource_is_gpu_dirty(dev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags) != 0 ||
                nm_v2_resource_is_gpu_dirty(dev, _rootRes.token_id, _rootRes.token_generation,
                                            _rootRes.token_kind, _rootRes.token_flags) != 0) {
                if (nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK &&
                    nm_v2_vm_range_is_mapped_rw((uint64_t)(uintptr_t)_rootRes.cpu_ptr, _rootRes.size_bytes)) {
                    (void)nm_v2_resource_prepare_cpu_read(dev, _res.token_id, _res.token_generation,
                                                          _res.token_kind, _res.token_flags);
                }
            }
            nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                                   _res.token_kind, _res.token_flags);
        }
        const NmV2ResourceInfo hostRes = hostView ? _rootRes : _res;
        if (hostRes.token_id != 0) {
            if (_isHostImport) {
                if (nm_v2_resource_is_gpu_dirty(dev, hostRes.token_id, hostRes.token_generation,
                                                hostRes.token_kind, hostRes.token_flags) != 0) {
                    if (nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK &&
                        nm_v2_vm_range_is_mapped_rw((uint64_t)(uintptr_t)hostRes.cpu_ptr, hostRes.size_bytes)) {
                        (void)nm_v2_resource_prepare_cpu_read(dev, hostRes.token_id, hostRes.token_generation,
                                                              hostRes.token_kind, hostRes.token_flags);
                    }
                }
                (void)nm_v2_resource_destroy_ex(dev, hostRes.token_id, hostRes.token_generation,
                                                hostRes.token_kind, hostRes.token_flags,
                                                &hostDestroyStatus);
                if (hostDestroyStatus == NM_V2_DESTROY_PENDING) {
                    if (nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns()) == NM_V2_OK) {
                        (void)nm_v2_resource_destroy_ex(dev, hostRes.token_id, hostRes.token_generation,
                                                        hostRes.token_kind, hostRes.token_flags,
                                                        &hostDestroyStatus);
                    }
                } else if (hostDestroyStatus == NM_V2_DESTROY_FAILED) {
                    (void)nm_v2_resource_destroy_ex(dev, hostRes.token_id, hostRes.token_generation,
                                                    hostRes.token_kind, hostRes.token_flags,
                                                    &hostDestroyStatus);
                }
            } else {
                BOOL recycled = NO;
                if (_ownedPoolBucketBytes > 0ULL && _ownedPoolEpoch != 0ULL && st &&
                    !_heap && !_iosurface && !_isHostImport && _rootRes.token_id == 0) {
                    if (_contentsTouched.load(std::memory_order_acquire)) {
                        nm_v2_resource_mark_cpu_written(dev, hostRes.token_id, hostRes.token_generation,
                                                        hostRes.token_kind, hostRes.token_flags);
                    }
                    NMV2PooledOwnedBo pooled{};
                    pooled.res = hostRes;
                    pooled.allocBytes = _ownedPoolBucketBytes;
                    pooled.epoch = _ownedPoolEpoch;
                    pooled.kind = NM_RES_BUFFER;
                    pooled.layout = NM_LAYOUT_LINEAR;
                    recycled = [st _tryRecycleOwnedBo:pooled];
                }
                if (!recycled) {
                    nm_v2_resource_destroy(dev, hostRes.token_id, hostRes.token_generation,
                                           hostRes.token_kind, hostRes.token_flags);
                }
            }
        }
        if (!hostView && _rootRes.token_id != 0 && _rootRes.token_id != _res.token_id) {
            nm_v2_resource_destroy(dev, _rootRes.token_id, _rootRes.token_generation,
                                   _rootRes.token_kind, _rootRes.token_flags);
        }
    }
    if (_iosurface) {
        CFRelease(_iosurface);
        _iosurface = nullptr;
    }
    if (_iosurfaceRoot) {
        if (st) {
            [st _releaseIoSurfaceRoot:_iosurfaceRoot];
        }
        _iosurfaceRoot = nil;
    }
    if (_heap && !_aliasable && _heapAllocSize > 0) {
        [_heap _reclaimAliasableRangeOffset:_heapOffset size:_heapAllocSize];
    }
    if (_deallocator) {
        if (_isHostImport && dev && hostDestroyStatus != NM_V2_DESTROY_FREED) {
            // P1 #3: Kernel BO_FREE is still PENDING or FAILED; NEVER release caller host pages
            // while kernel wiring may still be mapped, and NEVER retain caller blocks on `_backendBox`
            // (which could capture another buffer and pin the device connection). Intentionally leak
            // the host backing rather than risking DMA UAF or a retain cycle.
            nm_v2_diag_logf("FAULT: host-import BO_FREE status=%u in NMV2Buffer -dealloc; "
                            "skipping host deallocator for %p (%lu bytes) to avoid DMA UAF",
                            hostDestroyStatus, _noCopyPtr, (unsigned long)_noCopyLen);
        } else {
            _deallocator(_noCopyPtr, _noCopyLen);
        }
        _deallocator = nil;
    }
}
// Remote (cross-GPU) views and MTLTensor are not supported (supportsTensors == NO).
- (id<MTLBuffer>)newRemoteBufferViewForDevice:(id<MTLDevice>)device {
    (void)device;
    return nil;
}
- (id)newTensorWithDescriptor:(id)descriptor offset:(NSUInteger)offset error:(NSError **)error {
    (void)descriptor; (void)offset;
    if (error) *error = nm_make_error(NM_V2_ERR_UNSUPPORTED, @"MTLTensor is unsupported");
    return nil;
}
@end
@implementation NMV2Texture
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalTexture"; }
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _swizzle[0] = NM_A740_SWIZ_RED;
    _swizzle[1] = NM_A740_SWIZ_GREEN;
    _swizzle[2] = NM_A740_SWIZ_BLUE;
    _swizzle[3] = NM_A740_SWIZ_ALPHA;
    return self;
}
- (id<MTLDevice>)device { return _device; }
- (id<MTLBuffer>)buffer { return _parentBuffer; }
- (id<MTLTexture>)parentTexture { return _parentTexture; }
- (id<MTLResource>)rootResource {
    NMV2Texture *cur = self;
    while (cur->_parentTexture) {
        cur = cur->_parentTexture;
    }
    if (cur->_parentBuffer) return cur->_parentBuffer;
    return cur;
}
- (NSUInteger)parentRelativeLevel { return _parentRelativeLevel; }
- (NSUInteger)parentRelativeSlice { return _parentRelativeSlice; }
- (MTLTextureSwizzleChannels)swizzle {
    return MTLTextureSwizzleChannelsMake(
        nm_v2_unmap_tex_swizzle(_swizzle[0], MTLTextureSwizzleRed),
        nm_v2_unmap_tex_swizzle(_swizzle[1], MTLTextureSwizzleGreen),
        nm_v2_unmap_tex_swizzle(_swizzle[2], MTLTextureSwizzleBlue),
        nm_v2_unmap_tex_swizzle(_swizzle[3], MTLTextureSwizzleAlpha));
}
- (MTLTextureType)textureType { return _desc.textureType; }
- (MTLPixelFormat)pixelFormat { return _desc.pixelFormat; }
- (NSUInteger)width { return _desc.width; }
- (NSUInteger)height { return _desc.height; }
- (NSUInteger)depth { return _desc.depth; }
- (NSUInteger)mipmapLevelCount { return _desc.mipmapLevelCount; }
- (NSUInteger)sampleCount { return _desc.sampleCount; }
- (NSUInteger)arrayLength { return _desc.arrayLength; }
- (MTLTextureUsage)usage {
    if (_desc.usage != MTLTextureUsageUnknown) return _desc.usage;
    const uint16_t fmt = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
    if (fmt == NM_FMT_DEPTH16_UNORM || fmt == NM_FMT_DEPTH32_FLOAT ||
        fmt == NM_FMT_STENCIL8 || fmt == NM_FMT_DEPTH24_STENCIL8 ||
        fmt == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
        return MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    }
    if (fmt == NM_FMT_GBGR422 || fmt == NM_FMT_BGRG422 ||
        fmt == NM_FMT_YCBCR_420V || fmt == NM_FMT_YCBCR_420F || fmt == NM_FMT_YCBCR_P010) {
        return MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    }
    return MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
           MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
}
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)isDrawable { return (_iosurface != nullptr); }
- (BOOL)isShareable { return (_iosurface != nullptr); }
- (BOOL)allowGPUOptimizedContents { return YES; }
- (BOOL)isCompressed { return NO; }
- (BOOL)isSparse { return NO; }
- (MTLTextureCompressionType)compressionType { return MTLTextureCompressionTypeLossless; }
- (NSInteger)compressionFeedback { return 0; }
- (NSUInteger)compressionFootprint { return 0; }
- (NSUInteger)rotation { return 0; }
- (NSUInteger)numFaces {
    return (_desc && (_desc.textureType == MTLTextureTypeCube || _desc.textureType == MTLTextureTypeCubeArray))
        ? 6 : 1;
}
- (NSUInteger)firstMipmapInTail { return 0; }
- (NSUInteger)tailSizeInBytes { return 0; }
- (MTLTextureSparseTier)sparseTextureTier { return MTLTextureSparseTierNone; }
- (NSUInteger)sparseSurfaceDefaultValue { return 0; }
- (NSUInteger)colorSpaceConversionMatrix { return 0; }
- (uint32_t)swizzleKey { return 0; }
- (NSInteger)writeAccessPattern { return 0; }
- (IOSurfaceRef)_effectiveIoSurface {
    if (!__builtin_expect(_hasIosurfaceBacking, 0)) return nullptr;
    if (_iosurface) return _iosurface;
    if (_parentBuffer && _parentBuffer->_iosurface) return _parentBuffer->_iosurface;
    if (_parentTexture) return [_parentTexture _effectiveIoSurface];
    return nullptr;
}
- (IOSurfaceRef)iosurface { return _iosurface; }
- (NSUInteger)iosurfacePlane { return _iosurfacePlane; }
- (NSUInteger)bufferOffset { return _bufferOffset; }
- (NSUInteger)bufferBytesPerRow { return _iosurfaceShadowRoot ? _iosurfaceShadowRoot->_origBpr : (_isBufferShadow ? _bufShadowOrigBpr : _bytesPerRow); }
- (uint64_t)gpuAddress {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0ULL : _res.gpu_va; }
}
- (uint64_t)gpuHandle {
    // MTLTextureSPI: gpuHandle is the Tier-2 bindless resource handle (identical to gpuResourceID._impl),
    // matching Apple Metal and NMV2SamplerState. Returning _res.gpu_va feeds a 48-bit GPU VA into
    // SP_GFX_BINDLESS_BASE[2] indexing and wedges TPL1 on out-of-bounds descriptor fetch.
    return [self gpuResourceID]._impl;
}
- (MTLResourceID)gpuResourceID {
    nm_v2_maybe_refresh_ycbcr_texture(self, nil);
    uint32_t slot = __atomic_load_n(&_tier2TexSlot, __ATOMIC_ACQUIRE);
    if (slot == 0u) {
        NMV2DeviceState *st = nm_v2_state(_device);
        uint32_t dwords[16];
        if (st && [self _packA740Descriptor:dwords]) {
            const uint32_t newSlot = [st _allocTier2TexSlotWithDwords:dwords];
            if (newSlot != 0u) {
                uint32_t expected = 0u;
                if (__atomic_compare_exchange_n(&_tier2TexSlot, &expected, newSlot, false,
                                                __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
                    slot = newSlot;
                } else {
                    [st _freeTier2TexSlot:newSlot];
                    slot = expected;
                }
            }
        }
    }
    if (slot != 0u) return MTLResourceID{(uint64_t)slot};
    uint64_t fallbackTok = 0ULL;
    NMV2_LOCK_RAW(_purgeLock) {
        fallbackTok = _backingPurged ? 0ULL : _res.token_id;
    }
    return MTLResourceID{fallbackTok ? fallbackTok : _globalTraceObjectID};
}
- (uint64_t)allocationID {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0ULL : _res.token_id; }
}
- (uint64_t)uniqueIdentifier {
    NMV2_LOCK_RAW(_purgeLock) { return (!_backingPurged && _res.token_id) ? _res.token_id : _globalTraceObjectID; }
}
- (NSUInteger)resourceIndex { return 0; }
- (NSUInteger)allocatedSize {
    NMV2_LOCK_RAW(_purgeLock) { return _backingPurged ? 0u : (NSUInteger)_res.size_bytes; }
}
- (MTLCPUCacheMode)cpuCacheMode { return _desc ? _desc.cpuCacheMode : MTLCPUCacheModeDefaultCache; }
- (MTLStorageMode)storageMode {
    if (_desc) {
        if (_desc.storageMode == MTLStorageModeMemoryless) return MTLStorageModeMemoryless;
        if (_desc.storageMode == MTLStorageModePrivate) return MTLStorageModePrivate;
        // Shared texture keeps reporting Shared even in UBWC 4.0 (CPU staging paths key on this).
        if (_desc.storageMode == MTLStorageModeShared &&
            nm_v2_a840_shared_ubwc_enabled(nm_v2_device_chip_id(_device))) {
            return MTLStorageModeShared;
        }
    }
    return (_layout == NM_LAYOUT_UBWC_4 || _layout == NM_LAYOUT_TILED_6_3 || (_desc && _desc.sampleCount > 1))
        ? MTLStorageModePrivate
        : MTLStorageModeShared;
}
- (MTLHazardTrackingMode)hazardTrackingMode {
    if (_heap) return [_heap hazardTrackingMode];
    if (_desc && _desc.hazardTrackingMode == MTLHazardTrackingModeUntracked) return MTLHazardTrackingModeUntracked;
    return MTLHazardTrackingModeTracked;
}
- (MTLResourceOptions)resourceOptions {
    const MTLStorageMode sm = [self storageMode];
    if (sm == MTLStorageModeMemoryless) return MTLResourceStorageModeMemoryless;
    if (sm == MTLStorageModePrivate) return MTLResourceStorageModePrivate;
    return MTLResourceStorageModeShared;
}
- (MTLResourceOptions)unfilteredResourceOptions { return [self resourceOptions]; }
- (NSUInteger)protectionOptions { return 0; }
- (id<MTLHeap>)heap { return _heap; }
- (NSUInteger)heapOffset { return _heapOffset; }
- (uint64_t)_currentPurgeGen {
    return _purgeGen.load(std::memory_order_acquire);
}
- (BOOL)_isPurgeableEligibleLocked {
    if (!nm_v2_volatile_backing_purge_enabled_dev(_device)) return NO;
    // iceland NMUP7 (0053): bd92010 places linear textures up to 64 KiB as views into 256 KiB slabs. A slab slice
    // gives no memory back and the force path already refuses view tokens; on gen8, where the purge is built in,
    // Empty skips it too, as upstream's own NMV2Buffer rule skips slab buffers (!_smallSlab).
    if (_smallSlab && nm_chip_is_gen8(nm_v2_device_chip_id(_device)) != 0) return NO;
    return (!_heap && !_parentBuffer && !_parentTexture && _childViewPinCount == 0u && !_iosurface &&
            !_iosurfaceRoot && !_iosurfaceShadowRoot && !_plane1ShadowRoot &&
            _plane1Res.token_id == 0 && _rootRes.token_id == 0 &&
            _desc && _desc.storageMode != MTLStorageModeMemoryless &&
            (_res.token_id != 0 || _backingPurged));
}
- (BOOL)_tryPurgeVolatileAtNs:(uint64_t)nowNs
                        force:(BOOL)force
            outNextDeadlineNs:(uint64_t *)outNextDeadlineNs
                       outGen:(uint64_t *)outGen {
    if (outNextDeadlineNs) *outNextDeadlineNs = UINT64_MAX;
    if (outGen) *outGen = _purgeGen.load(std::memory_order_acquire);
    NmV2ResourceInfo cand{};
    uint64_t snapGen = 0ULL;
    BOOL shouldUntrack = NO;
    NMV2_LOCK_RAW(_purgeLock) {
        snapGen = _purgeGen.load(std::memory_order_acquire);
        if (outGen) *outGen = snapGen;
        if (_backingPurged || ![self _isPurgeableEligibleLocked] ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile) {
            shouldUntrack = YES;
        } else if (force || (nowNs >= _volatileSinceNs && (nowNs - _volatileSinceNs) >= kNMV2VolatileIdleTtlNs)) {
            cand = _res;
        } else if (outNextDeadlineNs) {
            *outNextDeadlineNs = (_volatileSinceNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (_volatileSinceNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
    }
    if (shouldUntrack || cand.token_id == 0) {
        return shouldUntrack;
    }
    // Check active GPU leases strictly OUTSIDE _purgeLock so in-flight render/blit BOs are never purged.
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    uint32_t reusable = 0u;
    if (!dev ||
        nm_v2_resource_try_retire_for_reuse(dev, cand.token_id, cand.token_generation,
                                            cand.token_kind, cand.token_flags, &reusable) != NM_V2_OK ||
        reusable == 0u) {
        if (outNextDeadlineNs) {
            *outNextDeadlineNs = (nowNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (nowNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
        return NO;
    }
    NmV2ResourceInfo toDestroy{};
    uint32_t oldSlot = 0u;
    NMV2_LOCK_RAW(_purgeLock) {
        const uint64_t curGen = _purgeGen.load(std::memory_order_acquire);
        if (curGen != snapGen || _backingPurged || ![self _isPurgeableEligibleLocked] ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile ||
            _res.token_id != cand.token_id || _res.token_generation != cand.token_generation) {
            if (outGen) *outGen = curGen;
            return NO;
        }
        _purgedAllocBytes = _res.size_bytes;
        toDestroy = _res;
        _res = NmV2ResourceInfo{};
        _ownedPoolEpoch = 0ULL;
        _ownedPoolAllocBytes = 0ULL;
        oldSlot = __atomic_exchange_n(&_tier2TexSlot, 0u, __ATOMIC_ACQ_REL);
        _cachedA740DescGpuVa = 0ULL;
        _cachedA740DescState.store(0u, std::memory_order_release);
        _backingPurged = YES;
        _purgeableState = MTLPurgeableStateEmpty;
        const uint64_t nextGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        if (outGen) *outGen = nextGen;
        shouldUntrack = YES;
    }
    if (oldSlot != 0u) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) [st _freeTier2TexSlot:oldSlot];
    }
    if (toDestroy.token_id != 0 && dev) {
        nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                               toDestroy.token_kind, toDestroy.token_flags);
    }
    return shouldUntrack;
}

- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (state == MTLPurgeableStateKeepCurrent) {
        NMV2_LOCK_RAW(_purgeLock) {
            return nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        }
    }
    // M1-5: On v0.16.0+ gpu_abi.h (0x4133), delegate owned standalone BO purgeability directly to
    // kernel `GpuMethodBoState` so GPU VA and CPU mapping stay stable without BO destroy/recreate.
    {
        NmV2ResourceInfo curRes{};
        BOOL eligible = NO;
        NMV2_LOCK_RAW(_purgeLock) {
            eligible = [self _isPurgeableEligibleLocked] && !_backingPurged && _res.token_id != 0;
            if (eligible) curRes = _res;
        }
        if (eligible) {
            if (state == MTLPurgeableStateVolatile || state == MTLPurgeableStateEmpty) {
                nm_v2_device_drain_pending_submits_for_purge(st);
            }
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            uint32_t prevRaw = 0u;
            if (dev && nm_v2_resource_set_purgeable_state(
                           dev, curRes.token_id, curRes.token_generation,
                           curRes.token_kind, curRes.token_flags,
                           nm_v2_mtl_purgeable_to_v16(state), &prevRaw) == NM_V2_OK) {
                NMV2_LOCK_RAW(_purgeLock) {
                    _purgeableState = state;
                    _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                }
                return nm_v2_v16_to_mtl_purgeable(prevRaw);
            }
        }
    }
    if (state == MTLPurgeableStateEmpty) {
        NmV2ResourceInfo toDestroy{};
        uint32_t oldSlot = 0u;
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL untrack = NO;
        uint64_t newGen = 0ULL;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (![self _isPurgeableEligibleLocked]) {
                _purgeableState = MTLPurgeableStateNonVolatile;
                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                return prev;
            }
            if (_res.token_id != 0) {
                _purgedAllocBytes = _res.size_bytes;
                toDestroy = _res;
                _res = NmV2ResourceInfo{};
                _ownedPoolEpoch = 0ULL;
                _ownedPoolAllocBytes = 0ULL;
            }
            oldSlot = __atomic_exchange_n(&_tier2TexSlot, 0u, __ATOMIC_ACQ_REL);
            _cachedA740DescGpuVa = 0ULL;
            _cachedA740DescState.store(0u, std::memory_order_release);
            _backingPurged = YES;
            _purgeableState = MTLPurgeableStateEmpty;
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
            untrack = YES;
        }
        if (st) {
            if (untrack) [st _untrackVolatileResource:self expectedGen:newGen];
            if (oldSlot != 0u) [st _freeTier2TexSlot:oldSlot];
        }
        if (toDestroy.token_id != 0) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev) {
                nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                                       toDestroy.token_kind, toDestroy.token_flags);
            }
        }
        return prev;
    }
    if (state == MTLPurgeableStateVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL track = NO;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (!_backingPurged) {
                _purgeableState = MTLPurgeableStateVolatile;
                _volatileSinceNs = nm_v2_uptime_ns();
                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                track = [self _isPurgeableEligibleLocked];
            }
        }
        if (track && st) [st _trackVolatileResource:self];
        return prev;
    }
    if (state == MTLPurgeableStateNonVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL needRecreate = NO;
        uint64_t allocBytes = 0ULL;
        uint64_t newGen = 0ULL;
        NMV2_LOCK_RAW(_purgeLock) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (_backingPurged) {
                needRecreate = YES;
                allocBytes = _purgedAllocBytes;
            } else {
                _purgeableState = MTLPurgeableStateNonVolatile;
            }
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        }
        if (st) [st _untrackVolatileResource:self expectedGen:newGen];
        if (needRecreate) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            int32_t rc = NM_V2_ERR_INVALID_ARG;
            BOOL restored = NO;
            if (dev && _desc && allocBytes > 0ULL) {
                const uint16_t fmt = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
                const uint32_t w = (uint32_t)_desc.width;
                const uint32_t h = (uint32_t)_desc.height;
                const uint32_t bpr = (uint32_t)_bytesPerRow;
                const uint32_t sampleCount = nm_v2_tex_hw_sample_count(self);
                NmV2ResourceInfo info{};
                auto doAlloc = [&](NmV2ResourceInfo *outInfo) -> int32_t {
                    if (_layout == NM_LAYOUT_UBWC_4 || _layout == NM_LAYOUT_TILED_6_3) {
                        return nm_v2_resource_alloc_with_layout(dev, NM_RES_TEXTURE_2D, allocBytes, 4096,
                                                                fmt, _layout, w, h, bpr, 0, outInfo);
                    }
                    return nm_v2_resource_alloc(dev, NM_RES_TEXTURE_2D, allocBytes, 4096, fmt,
                                                w, h, bpr, 0, outInfo);
                };
                rc = doAlloc(&info);
                if (rc != NM_V2_OK && st) {
                    [st _reclaimGpuMemoryForAllocFailure];
                    info = NmV2ResourceInfo{};
                    rc = doAlloc(&info);
                }
                if (rc == NM_V2_OK && info.token_id != 0) {
                    BOOL initOk = YES;
                    if (sampleCount > 1u) {
                        nm_v2_resource_set_sample_count(dev, info.token_id, sampleCount);
                    }
                    if (_layout == NM_LAYOUT_UBWC_4) {
                        // Preserve UBWC 4.0 0xFF flag-plane initialization (NEVER memset(0) over UBWC flags!).
                        rc = nm_v2_resource_reset_ubwc_flags(dev, info.token_id, info.token_generation,
                                                             info.token_kind, info.token_flags,
                                                             w, h, fmt, sampleCount, bpr);
                        if (rc != NM_V2_OK) {
                            initOk = NO;
                            nm_v2_resource_destroy(dev, info.token_id, info.token_generation,
                                                   info.token_kind, info.token_flags);
                            info = NmV2ResourceInfo{};
                        }
                    } else if (info.cpu_ptr) {
                        const uint64_t zb = std::min<uint64_t>(info.size_bytes ? info.size_bytes : allocBytes, allocBytes);
                        memset(info.cpu_ptr, 0, (size_t)zb);
                        nm_v2_resource_mark_cpu_written(dev, info.token_id, info.token_generation,
                                                        info.token_kind, info.token_flags);
                    }
                    if (initOk && info.token_id != 0) {
                        NmV2ResourceInfo stale{};
                        NMV2_LOCK_RAW(_purgeLock) {
                            if (_backingPurged) {
                                _res = info;
                                _backingPurged = NO;
                                _purgeableState = MTLPurgeableStateNonVolatile;
                                _cachedA740DescGpuVa = 0ULL;
                                _cachedA740DescState.store(0u, std::memory_order_release);
                                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                                restored = YES;
                            } else {
                                stale = info;
                                restored = YES;
                            }
                        }
                        if (stale.token_id != 0) {
                            nm_v2_resource_destroy(dev, stale.token_id, stale.token_generation,
                                                   stale.token_kind, stale.token_flags);
                        }
                    }
                }
            }
            if (!restored) {
                nm_v2_oslog_err("NMV2Texture setPurgeableState:NonVolatile restore failed rc=%d layout=%u bytes=%llu (staying Empty)",
                                rc, (unsigned)_layout, (unsigned long long)allocBytes);
            }
            return MTLPurgeableStateEmpty;
        }
        return prev;
    }
    return state;
}
- (BOOL)isPurgeable {
    NMV2_LOCK_RAW(_purgeLock) {
        const MTLPurgeableState st = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        return (st == MTLPurgeableStateVolatile || st == MTLPurgeableStateEmpty);
    }
}
- (BOOL)isComplete {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st && st->_shadowCond) {
        if (_iosurfaceShadowRoot || _plane1ShadowRoot) {
            BOOL pending = NO;
            [st->_shadowCond lock];
            if ((_iosurfaceShadowRoot && !_iosurfaceShadowRoot->_faulted &&
                 (_iosurfaceShadowRoot->_pendingWriteback ||
                  _iosurfaceShadowRoot->_pendingCommittedWriteCount > 0u ||
                  [st _hasCommittedDirectWriteOverlappingLocked:_iosurfaceShadowRoot->_physRange] ||
                  [st _hasInFlightDirectAccessOverlappingLocked:_iosurfaceShadowRoot->_physRange writesOnly:YES skipLeaseId:0ULL])) ||
                (_plane1ShadowRoot && !_plane1ShadowRoot->_faulted &&
                 (_plane1ShadowRoot->_pendingWriteback ||
                  _plane1ShadowRoot->_pendingCommittedWriteCount > 0u ||
                  [st _hasCommittedDirectWriteOverlappingLocked:_plane1ShadowRoot->_physRange] ||
                  [st _hasInFlightDirectAccessOverlappingLocked:_plane1ShadowRoot->_physRange writesOnly:YES skipLeaseId:0ULL]))) {
                pending = YES;
            }
            [st->_shadowCond unlock];
            if (pending) return NO;
        }
        // #510 P1 #6: Direct texture views must also report incomplete while an overlapping sibling
        // shadow root or direct write has a committed/in-flight write!
        NMV2PhysRange pr{}, p1Pr{};
        if (!_iosurfaceShadowRoot && nm_v2_texture_effective_phys_range(self, &pr) &&
            [st _hasPendingShadowWritebackOverlappingRange:pr]) {
            return NO;
        }
        if (!_plane1ShadowRoot && nm_v2_texture_effective_plane1_phys_range(self, &p1Pr) &&
            [st _hasPendingShadowWritebackOverlappingRange:p1Pr]) {
            return NO;
        }
    }
    return YES;
}
- (BOOL)isWriteComplete {
    return [self isComplete];
}
- (void)waitUntilComplete {
    NMV2DeviceState *st = nm_v2_state(_device);
    NMV2PhysRange pr{}, p1Pr{};
    const BOOL hasPr = !_iosurfaceShadowRoot && nm_v2_texture_effective_phys_range(self, &pr);
    const BOOL hasP1Pr = !_plane1ShadowRoot && nm_v2_texture_effective_plane1_phys_range(self, &p1Pr);
    if (st) {
        if (_iosurfaceShadowRoot) [st _waitForShadowRootWriteback:_iosurfaceShadowRoot];
        if (_plane1ShadowRoot) [st _waitForShadowRootWriteback:_plane1ShadowRoot];
        if (hasPr) [st _waitForPendingShadowWritebacksOverlappingRange:pr];
        if (hasP1Pr) [st _waitForPendingShadowWritebacksOverlappingRange:p1Pr];
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev) {
        (void)nm_v2_device_wait_idle(dev, nm_v2_fence_wait_timeout_ns());
    }
    if (st) {
        if (_iosurfaceShadowRoot) [st _waitForShadowRootWriteback:_iosurfaceShadowRoot];
        if (_plane1ShadowRoot) [st _waitForShadowRootWriteback:_plane1ShadowRoot];
        if (hasPr) [st _waitForPendingShadowWritebacksOverlappingRange:pr];
        if (hasP1Pr) [st _waitForPendingShadowWritebacksOverlappingRange:p1Pr];
    }
}
- (BOOL)doesAliasResource:(id<MTLResource>)resource {
    if (!resource) return NO;
    if (resource == self) return YES;
    if ([resource isKindOfClass:[NMV2Texture class]]) {
        NMV2Texture *o = (NMV2Texture *)resource;
        if (_heap && o->_heap == _heap && _heapAllocSize > 0 && o->_heapAllocSize > 0) {
            return (_heapOffset < o->_heapOffset + o->_heapAllocSize) &&
                   (o->_heapOffset < _heapOffset + _heapAllocSize);
        }
        NMV2PhysRange myR{}, oR{}, myP1{}, oP1{};
        const BOOL hasMyR = nm_v2_texture_effective_phys_range(self, &myR);
        const BOOL hasOR = nm_v2_texture_effective_phys_range(o, &oR);
        const BOOL hasMyP1 = nm_v2_texture_effective_plane1_phys_range(self, &myP1);
        const BOOL hasOP1 = nm_v2_texture_effective_plane1_phys_range(o, &oP1);
        if ((hasMyR && hasOR && nm_v2_phys_ranges_overlap(myR, oR)) ||
            (hasMyR && hasOP1 && nm_v2_phys_ranges_overlap(myR, oP1)) ||
            (hasMyP1 && hasOR && nm_v2_phys_ranges_overlap(myP1, oR)) ||
            (hasMyP1 && hasOP1 && nm_v2_phys_ranges_overlap(myP1, oP1))) {
            return YES;
        }
        id rootA = _parentBuffer ? (id)_parentBuffer : (_parentTexture ? (id)_parentTexture : (id)self);
        while ([rootA isKindOfClass:[NMV2Texture class]]) {
            NMV2Texture *rt = (NMV2Texture *)rootA;
            if (rt->_parentBuffer) { rootA = rt->_parentBuffer; break; }
            if (!rt->_parentTexture) break;
            rootA = rt->_parentTexture;
        }
        id rootB = o->_parentBuffer ? (id)o->_parentBuffer : (o->_parentTexture ? (id)o->_parentTexture : (id)o);
        while ([rootB isKindOfClass:[NMV2Texture class]]) {
            NMV2Texture *rt = (NMV2Texture *)rootB;
            if (rt->_parentBuffer) { rootB = rt->_parentBuffer; break; }
            if (!rt->_parentTexture) break;
            rootB = rt->_parentTexture;
        }
        if (rootA == rootB && _res.gpu_va != 0 && o->_res.gpu_va != 0 &&
            _res.size_bytes > 0 && o->_res.size_bytes > 0) {
            return (_res.gpu_va < o->_res.gpu_va + o->_res.size_bytes) &&
                   (o->_res.gpu_va < _res.gpu_va + _res.size_bytes);
        }
    } else if ([resource isKindOfClass:[NMV2Buffer class]]) {
        NMV2Buffer *o = (NMV2Buffer *)resource;
        if (_parentBuffer == o) return YES;
        if (_heap && o->_heap == _heap && _heapAllocSize > 0 && o->_heapAllocSize > 0) {
            return (_heapOffset < o->_heapOffset + o->_heapAllocSize) &&
                   (o->_heapOffset < _heapOffset + _heapAllocSize);
        }
        if (o->_physRange.byteExtent > 0ULL) {
            NMV2PhysRange myR{}, myP1{};
            if ((nm_v2_texture_effective_phys_range(self, &myR) &&
                 nm_v2_phys_ranges_overlap(myR, o->_physRange)) ||
                (nm_v2_texture_effective_plane1_phys_range(self, &myP1) &&
                 nm_v2_phys_ranges_overlap(myP1, o->_physRange))) {
                return YES;
            }
        }
        if (_res.gpu_va != 0 && o->_res.gpu_va != 0 && _res.size_bytes > 0 && o->_length > 0) {
            return (_res.gpu_va < o->_res.gpu_va + o->_length) &&
                   (o->_res.gpu_va < _res.gpu_va + _res.size_bytes);
        }
    }
    return NO;
}
- (BOOL)doesAliasAnyResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count {
    if (!resources) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        if ([self doesAliasResource:resources[i]]) return YES;
    }
    return NO;
}
- (BOOL)doesAliasAllResources:(const id<MTLResource> __nonnull [__nonnull])resources count:(NSUInteger)count {
    if (!resources || count == 0) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        if (![self doesAliasResource:resources[i]]) return NO;
    }
    return YES;
}
- (void)makeAliasable {
    if (!_heap || _aliasable) return;
    _aliasable = YES;
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        nm_v2_resource_make_aliasable(dev, _res.token_id, _res.token_generation,
                                      _res.token_kind, _res.token_flags);
    }
    [_heap _reclaimAliasableRangeOffset:_heapOffset size:_heapAllocSize];
}
- (BOOL)isAliasable { return _aliasable; }
- (pid_t)responsibleProcess { return _responsiblePid; }
- (void)setResponsibleProcess:(pid_t)pid { _responsiblePid = pid; }
- (int)setOwnerWithIdentity:(uint32_t)identity { (void)identity; return 46 /* KERN_NOT_SUPPORTED */; }
- (void)didModifyData {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (st) {
        std::vector<NMV2PhysRange> rgs;
        if (_iosurfaceShadowRoot) {
            [st->_shadowCond lock];
            _iosurfaceShadowRoot->_shadowHasValidData = NO;
            _iosurfaceShadowRoot->_directNeedsCpuClean = YES;
            [st->_shadowCond unlock];
            rgs.push_back(_iosurfaceShadowRoot->_physRange);
        } else {
            NMV2PhysRange pr{};
            if (nm_v2_texture_effective_phys_range(self, &pr)) {
                [st _invalidateShadowRootsOverlappingRange:pr];
                rgs.push_back(pr);
            }
        }
        if (_plane1ShadowRoot) {
            [st->_shadowCond lock];
            _plane1ShadowRoot->_shadowHasValidData = NO;
            _plane1ShadowRoot->_directNeedsCpuClean = YES;
            [st->_shadowCond unlock];
            rgs.push_back(_plane1ShadowRoot->_physRange);
        } else {
            NMV2PhysRange p1Pr{};
            if (nm_v2_texture_effective_plane1_phys_range(self, &p1Pr)) {
                [st _invalidateShadowRootsOverlappingRange:p1Pr];
                rgs.push_back(p1Pr);
            }
        }
        if (!rgs.empty()) {
            std::vector<NmV2ResourceInfo> extra;
            if (!_iosurfaceShadowRoot && _res.token_id != 0) extra.push_back(_res);
            if (!_plane1ShadowRoot && _plane1Res.token_id != 0) extra.push_back(_plane1Res);
            NMV2DirectRootCpuScope scope{};
            if ([st _beginDirectCpuCacheScopeForRanges:rgs
                                           extraTokens:extra
                                           skipLeaseId:0ULL
                                            isCpuWrite:YES
                                      doPrepareCpuRead:YES
                                              outScope:&scope
                                           outHasAlias:nullptr] == NM_V2_OK) {
                [st _endDirectCpuCacheScope:scope writeRanges:rgs writeExtraTokens:extra];
            }
            return;
        }
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        nm_v2_resource_mark_cpu_written(dev, _res.token_id, _res.token_generation,
                                        _res.token_kind, _res.token_flags);
    }
}
- (BOOL)canGenerateMipmapLevels {
    // Route AppleMetalOpenGLRenderer's glGenerateMipmap to our GPU
    // -[MTLBlitCommandEncoder generateMipmapsForTexture:] path rather than the
    // CPU generateMipmapLevel:slice: SPI, which AppleMetalOpenGLRenderer aborts
    // on for small/float/array PoT textures (M6-5).
    return NO;
}
- (BOOL)_resolveMipLevel:(NSUInteger)level
                   slice:(NSUInteger)slice
               outOffset:(uint64_t *)outOffset
                outPitch:(NSUInteger *)outPitch
                outWidth:(NSUInteger *)outWidth
               outHeight:(NSUInteger *)outHeight {
    const NSUInteger mipCount = _desc.mipmapLevelCount ? _desc.mipmapLevelCount : 1;
    const NSUInteger totalSlices = nm_v2_total_slices_for_desc(_desc);
    if (level >= mipCount || slice >= totalSlices) return NO;
    const NSUInteger lw = (_desc.width >> level) ? (_desc.width >> level) : 1;
    const NSUInteger lh = (_desc.height >> level) ? (_desc.height >> level) : 1;
    if (_hasMipLayout) {
        // #237.3: _res.gpu_va / _res.cpu_ptr already point to level_offset[_baseMipLevel],
        // so level `level` inside this view sits at level_offset[level + _baseMipLevel] - level_offset[_baseMipLevel].
        const NSUInteger effLvl = level + _baseMipLevel;
        if (_baseMipLevel >= _mipLayout.mip_levels || effLvl >= _mipLayout.mip_levels) return NO;
        const uint64_t baseLvlOff = (uint64_t)_mipLayout.level_offset[_baseMipLevel];
        const uint64_t effLvlOff = (uint64_t)_mipLayout.level_offset[effLvl];
        *outOffset = (uint64_t)slice * (uint64_t)_mipLayout.layer_size_bytes + (effLvlOff - baseLvlOff);
        *outPitch = (NSUInteger)_mipLayout.level_pitch[effLvl];
    } else {
        if (level != 0 || slice != 0) return NO;
        *outOffset = 0;
        *outPitch = _bytesPerRow;
    }
    *outWidth = lw;
    *outHeight = lh;
    return YES;
}
- (uint64_t)_sliceStrideForMipLevel:(NSUInteger)level pitch:(NSUInteger)pitch height:(NSUInteger)lh {
    if (_desc && _desc.textureType == MTLTextureType3D && _hasMipLayout) {
        const NSUInteger effLvl = level + _baseMipLevel;
        if (effLvl < _mipLayout.mip_levels) {
            const NSUInteger baseDepth = _desc.depth ? _desc.depth : 1u;
            const NSUInteger ld = (baseDepth >> level) ? (baseDepth >> level) : 1u;
            if (ld > 0 && _mipLayout.level_size[effLvl] > 0) {
                return (uint64_t)_mipLayout.level_size[effLvl] / (uint64_t)ld;
            }
        }
    }
    if (_layerSizeBytes) return (uint64_t)_layerSizeBytes;
    if (_bytesPerImage) return (uint64_t)_bytesPerImage;
    const uint32_t bh = nm_v2_block_height(_nmPixelFormat);
    const uint64_t levelRows = ((uint64_t)lh + (uint64_t)bh - 1ULL) / (uint64_t)bh;
    return (uint64_t)pitch * levelRows;
}
static id<MTLBuffer> nm_stage_buffer(NMV2DeviceState *st, id<MTLDevice> device,
                                     size_t bytes, bool readback, uint64_t &epoch) {
    const bool enabled = nm_v2_cfg()->stage_cache_enabled;
    if (enabled && st && bytes <= kNMV2SmallBufMaxAllocBytes) {
        id<MTLBuffer> cached;
        NMV2_LOCK_RAW(st->_smallBufLock) {
            if (!st->_smallBufClosing) {
                epoch = st->_transferEpoch;
                cached = st->_transferSlots[readback].take(bytes);
            }
        }
        if (cached) {
            NMV2Buffer *buf = nm_v2_as_buffer(cached);
            const auto &r = buf->_res;
            memset(r.cpu_ptr, 0, bytes);
            if (nm_v2_resource_mark_cpu_written(st->_dev, r.token_id, r.token_generation,
                                                r.token_kind, r.token_flags) == NM_V2_OK)
                return cached;
        }
    }
    const void *poolOwner = st ? (__bridge const void *)st : (__bridge const void *)device;
    return nmv2_staging_pool_acquire(poolOwner, device, (uint64_t)bytes);
}

static void nm_return_stage(NMV2DeviceState *st, id<MTLDevice> device, id<MTLBuffer> stage,
                            bool readback, uint64_t epoch, bool completed) {
    if (!stage) return;
    if (epoch != UINT64_MAX && st) {
        NMV2Buffer *buf = nm_v2_as_buffer(stage);
        if (buf && buf->_smallSlab && buf->_res.cpu_ptr) {
            NMV2_LOCK_RAW(st->_smallBufLock) {
                if (!st->_smallBufClosing)
                    st->_transferSlots[readback].put(stage, buf->_length, kNMV2SmallBufMaxAllocBytes,
                                                     epoch, st->_transferEpoch, completed);
            }
            return;
        }
    }
    if (completed) {
        const void *poolOwner = st ? (__bridge const void *)st : (__bridge const void *)device;
        nmv2_staging_pool_release_buffer(poolOwner, stage);
    }
}

- (void)replaceRegion:(MTLRegion)region
          mipmapLevel:(NSUInteger)level
                slice:(NSUInteger)slice
            withBytes:(const void *)pixelBytes
          bytesPerRow:(NSUInteger)bytesPerRow
        bytesPerImage:(NSUInteger)bytesPerImage {
    if (_isImmutableGpuRo || (_desc && _desc.sampleCount > 1)) {
        return;
    }
    // UBWC 4.0 uploads stage through the GPU blit below, like TILED_6_3 (Private/Memoryless/purged
    // /non-level-0 guards still refuse; switch off keeps early refusal and never touches CPU memcpy).
    const BOOL sharedUbwc = nm_v2_a840_shared_ubwc_enabled(nm_v2_device_chip_id(_device));
    if (_layout == NM_LAYOUT_UBWC_4 && !sharedUbwc) {
        return;
    }
    if (_layout == NM_LAYOUT_TILED_6_3 || _layout == NM_LAYOUT_UBWC_4) {
        BOOL purged = NO;
        NMV2_LOCK_RAW(_purgeLock) { purged = (_backingPurged || _res.token_id == 0); }
        if (purged || !_desc || _desc.storageMode == MTLStorageModePrivate ||
            _desc.storageMode == MTLStorageModeMemoryless || !pixelBytes ||
            level != 0 || slice != 0 || region.origin.z != 0 || region.size.depth != 1 ||
            region.size.width == 0 || region.size.height == 0 ||
            region.origin.x > _desc.width || region.size.width > _desc.width - region.origin.x ||
            region.origin.y > _desc.height || region.size.height > _desc.height - region.origin.y ||
            _nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
            return;
        }
        const uint16_t fmt = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
        NMV2FormatBlockInfo tbi{};
        if (!nm_v2_get_format_block_info(fmt, &tbi) || tbi.isCompressed || tbi.bytesPerBlock == 0u) return;
        if ((uint64_t)region.size.width > (UINT64_MAX / (uint64_t)tbi.bytesPerBlock)) return;
        const uint64_t rowBytes = (uint64_t)region.size.width * (uint64_t)tbi.bytesPerBlock;
        if (rowBytes == 0 || rowBytes > (uint64_t)NSUIntegerMax || rowBytes > UINT64_MAX - 63ULL) return;
        if (bytesPerRow != 0 && (uint64_t)bytesPerRow < rowBytes) return;
        const NSUInteger srcBpr = bytesPerRow ? bytesPerRow : (NSUInteger)rowBytes;
        const uint64_t srcRowsMinus1 = (uint64_t)(region.size.height - 1u);
        if (srcRowsMinus1 > 0ULL && (uint64_t)srcBpr > (UINT64_MAX - rowBytes) / srcRowsMinus1) return;
        const uint64_t srcSpanBytes = srcRowsMinus1 * (uint64_t)srcBpr + rowBytes;
        if (srcSpanBytes > (256ULL * 1024ULL * 1024ULL)) return;
        const uint64_t stageBpr = (rowBytes + 63ULL) & ~63ULL;
        if (stageBpr == 0 || (uint64_t)region.size.height > (UINT64_MAX / stageBpr)) return;
        const uint64_t stageBytes = stageBpr * (uint64_t)region.size.height;
        id<MTLDevice> devObj = _device;
        if (!devObj || stageBytes == 0 || stageBytes > (256ULL * 1024ULL * 1024ULL)) return;
        NMV2DeviceState *st = nm_v2_state(devObj);
        uint64_t epoch = UINT64_MAX;
        id<MTLBuffer> stage = nm_stage_buffer(st, devObj, stageBytes, false, epoch);
        uint8_t *dstBytes = (uint8_t *)stage.contents;
        if (!dstBytes) {
            nm_v2_oslog_err("replaceRegion tiled upload: staging buffer alloc failed bytes=%llu",
                            (unsigned long long)stageBytes);
            return;
        }
        const uint8_t *srcBytes = (const uint8_t *)pixelBytes;
        nmv2_staging_copy_2d_slices(dstBytes, stageBpr, stageBytes,
                                    srcBytes, (uint64_t)srcBpr, (uint64_t)bytesPerImage,
                                    rowBytes, (uint64_t)region.size.height, (uint64_t)region.size.depth);
        id<MTLCommandQueue> q = st ? [st _internalUploadQueueForDevice:devObj]
                                   : [devObj newCommandQueueWithMaxCommandBufferCount:1];
        id<MTLCommandBuffer> cb = q ? [q commandBuffer] : nil;
        id<MTLBlitCommandEncoder> blit = cb ? [cb blitCommandEncoder] : nil;
        if (!q || !cb || !blit) {
            nm_return_stage(st, devObj, stage, false, epoch, true);
            nm_v2_oslog_err("replaceRegion tiled upload: failed to create blit encoder (q=%d cb=%d blit=%d)",
                            q != nil, cb != nil, blit != nil);
            return;
        }
        [blit copyFromBuffer:stage
                sourceOffset:0
           sourceBytesPerRow:(NSUInteger)stageBpr
         sourceBytesPerImage:(NSUInteger)stageBytes
                  sourceSize:region.size
                   toTexture:(id<MTLTexture>)self
            destinationSlice:0
            destinationLevel:0
           destinationOrigin:region.origin
                     options:MTLBlitOptionNone];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        const bool completed = cb.status == MTLCommandBufferStatusCompleted && !cb.error;
        if (!completed) {
            nm_v2_oslog_err("replaceRegion tiled upload failed status=%lu err=%s",
                            (unsigned long)cb.status,
                            cb.error ? (cb.error.localizedDescription.UTF8String ?: "unknown") : "nil");
        }
        nm_return_stage(st, devObj, stage, false, epoch, completed);
        return;
    }
    if (!_res.cpu_ptr || !pixelBytes || region.size.width == 0 || region.size.height == 0 ||
        region.size.depth == 0) {
        return;
    }
    uint64_t baseOff = 0;
    NSUInteger dstPitch = 0, lw = 0, lh = 0;
    if (![self _resolveMipLevel:level slice:slice outOffset:&baseOff outPitch:&dstPitch
                       outWidth:&lw outHeight:&lh]) {
        return;
    }
    const NSUInteger ld = (_desc && _desc.textureType == MTLTextureType3D)
        ? ((_desc.depth >> level) ? (_desc.depth >> level) : 1)
        : 1;
    if (region.origin.x > lw || region.size.width > lw - region.origin.x ||
        region.origin.y > lh || region.size.height > lh - region.origin.y ||
        region.origin.z > ld || region.size.depth > ld - region.origin.z) {
        return;
    }
    const bool rawXR = _iosurfaceShadowRoot && _iosurfaceShadowRoot->_xr10Planes.format >= 552;
    const uint16_t fmt = !rawXR && _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format(_desc.pixelFormat);
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    if (bpp == 0) return;
    if ((bw > 1u && (region.origin.x % bw) != 0u) || (bh > 1u && (region.origin.y % bh) != 0u)) {
        return;
    }
    const NSUInteger copyBx = (region.size.width + bw - 1u) / bw;
    const NSUInteger copyBy = (region.size.height + bh - 1u) / bh;
    const NSUInteger dstBlockY = region.origin.y / bh;
    const NSUInteger xByteOff = (region.origin.x / bw) * bpp;
    const NSUInteger copyRow = copyBx * bpp;
    const NSUInteger srcStride = bytesPerRow ? bytesPerRow : copyRow;
    if (copyRow > srcStride || xByteOff > dstPitch || copyRow > dstPitch - xByteOff) {
        return;
    }
    const NSUInteger srcImageStride = bytesPerImage ? bytesPerImage : (srcStride * copyBy);
    if (_iosurfaceShadowRoot) {
        // #510: Shadowed IOSurface textures write directly into the real IOSurface using its
        // physical pitch (`origBpr`) while holding the root reservation (serializing against any
        // in-flight GPU writeback) and invalidate `_shadowHasValidData`.
        NMV2IoSurfaceShadowRoot *sr = _iosurfaceShadowRoot;
        if (sr->_xr10Planes.format && !rawXR) return;
        const size_t physicalPitch = rawXR ? sr->_xr10Planes.rgbPitch : sr->_origBpr;
        const size_t lastBytes = rawXR ? sr->_xr10Planes.width * bpp : sr->_lastRowCopyBytes;
        NMV2DeviceState *st = nm_v2_state(_device);
        if (!st || level != 0 || slice != 0 || region.origin.z != 0 || region.size.depth != 1 ||
            region.origin.y > sr->_planeHeight || region.size.height > sr->_planeHeight - region.origin.y ||
            xByteOff > physicalPitch || copyRow > physicalPitch - xByteOff) {
            return;
        }
        BOOL faulted = NO;
        if (![st _acquireSingleShadowReservation:sr outFaulted:&faulted]) {
            return;
        }
        // #510 P1 #7 / F2 / F3: Hold whole-root CPU cache scope across prepare_cpu_read,
        // IOSurface write, AND mark_cpu_written so concurrent GPU writes on another plane of the
        // same root BO can never race `GpuDirty`/`CpuDirty` transitions!
        NMV2DirectRootCpuScope repScope{};
        if ([st _beginDirectCpuCacheScopeForRanges:{sr->_physRange}
                                       extraTokens:{}
                                       skipLeaseId:0ULL
                                        isCpuWrite:YES
                                  doPrepareCpuRead:YES
                                          outScope:&repScope
                                       outHasAlias:nullptr] != NM_V2_OK) {
            [st _releaseSingleShadowReservation:sr];
            return;
        }
        BOOL didWrite = NO;
        if (sr->_iosurface && IOSurfaceLock(sr->_iosurface, 0, nullptr) == kIOReturnSuccess) {
            void *surfBase = IOSurfaceGetBaseAddress(sr->_iosurface);
            const size_t allocSize = IOSurfaceGetAllocSize(sr->_iosurface);
            if (surfBase && sr->_physRange.relOffset <= (uint64_t)allocSize &&
                sr->_physRange.byteExtent <= (uint64_t)allocSize - sr->_physRange.relOffset) {
                uint8_t *dstPlane = (uint8_t *)surfBase + sr->_physRange.relOffset;
                const size_t lastDstY = (size_t)(region.origin.y + region.size.height - 1u);
                const size_t lastRowLimit = (lastDstY + 1u < sr->_planeHeight) ? physicalPitch : lastBytes;
                if ((size_t)xByteOff <= lastRowLimit && (size_t)copyRow <= lastRowLimit - (size_t)xByteOff) {
                    const uint64_t dstStartOff = (uint64_t)region.origin.y * (uint64_t)physicalPitch + (uint64_t)xByteOff;
                    (void)nm_v2_copy_2d_rows_safe(
                        dstPlane, sr->_physRange.byteExtent, dstStartOff, (uint64_t)physicalPitch, 0ULL, 0ULL,
                        (const uint8_t *)pixelBytes, UINT64_MAX, 0ULL, (uint64_t)srcStride, 0ULL, 0ULL,
                        NO, (size_t)copyRow, (size_t)region.size.height, 1u);
                }
            }
            IOSurfaceUnlock(sr->_iosurface, 0, nullptr);
            [st->_shadowCond lock];
            sr->_shadowHasValidData = NO;
            sr->_directNeedsCpuClean = YES;
            [st->_shadowCond unlock];
            didWrite = YES;
        }
        if (didWrite) {
            [st _endDirectCpuCacheScope:repScope writeRanges:{sr->_physRange} writeExtraTokens:{}];
        } else {
            [st _endDirectCpuCacheScope:repScope writeRanges:{} writeExtraTokens:{}];
        }
        [st _releaseSingleShadowReservation:sr];
        return;
    }
    const uint64_t texSliceStride = [self _sliceStrideForMipLevel:level pitch:dstPitch height:lh];
    NMV2DeviceState *invSt = nm_v2_state(_device);
    NMV2PhysRange pr{}, p1Pr{};
    const BOOL hasPr = invSt && nm_v2_texture_effective_phys_range(self, &pr);
    const BOOL hasP1Pr = invSt && nm_v2_texture_effective_plane1_phys_range(self, &p1Pr);
    std::vector<NMV2PhysRange> repRanges;
    if (hasPr) repRanges.push_back(pr);
    if (hasP1Pr) repRanges.push_back(p1Pr);
    std::vector<NmV2ResourceInfo> repTokens;
    if (_res.token_id != 0) repTokens.push_back(_res);
    NMV2DirectRootCpuScope repScope{};
    if (!repRanges.empty() && invSt) {
        if ([invSt _beginDirectCpuCacheScopeForRanges:repRanges
                                          extraTokens:repTokens
                                          skipLeaseId:0ULL
                                           isCpuWrite:YES
                                     doPrepareCpuRead:YES
                                             outScope:&repScope
                                          outHasAlias:nullptr] != NM_V2_OK) {
            return;
        }
    }
    IOSurfaceRef backingSurf = [self _effectiveIoSurface];
    if (backingSurf && IOSurfaceLock(backingSurf, 0, nullptr) != kIOReturnSuccess) {
        if (!repRanges.empty() && invSt) {
            [invSt _endDirectCpuCacheScope:repScope writeRanges:{} writeExtraTokens:{}];
        }
        return;
    }
    const uint64_t dstStartOff =
        baseOff + (uint64_t)region.origin.z * texSliceStride +
        (uint64_t)dstBlockY * (uint64_t)dstPitch + (uint64_t)xByteOff;
    (void)nm_v2_copy_2d_rows_safe(
        (uint8_t *)_res.cpu_ptr, _res.size_bytes, dstStartOff, (uint64_t)dstPitch, texSliceStride, 0ULL,
        (const uint8_t *)pixelBytes, UINT64_MAX, 0ULL, (uint64_t)srcStride, (uint64_t)srcImageStride, 0ULL,
        NO, (size_t)copyRow, (size_t)copyBy, (size_t)region.size.depth);
    if (backingSurf) {
        IOSurfaceUnlock(backingSurf, 0, nullptr);
    }
    if (!repRanges.empty() && invSt) {
        if (hasPr) [invSt _invalidateShadowRootsOverlappingRange:pr];
        if (hasP1Pr) [invSt _invalidateShadowRootsOverlappingRange:p1Pr];
        [invSt _endDirectCpuCacheScope:repScope writeRanges:repRanges writeExtraTokens:repTokens];
    } else {
        NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
        if (dev && _res.token_id != 0) {
            nm_v2_resource_mark_cpu_written(dev, _res.token_id, _res.token_generation,
                                            _res.token_kind, _res.token_flags);
        }
    }
}
- (void)replaceRegion:(MTLRegion)region
          mipmapLevel:(NSUInteger)level
            withBytes:(const void *)pixelBytes
          bytesPerRow:(NSUInteger)bytesPerRow {
    [self replaceRegion:region mipmapLevel:level slice:0 withBytes:pixelBytes
            bytesPerRow:bytesPerRow bytesPerImage:0];
}
- (void)getBytes:(void *)pixelBytes
     bytesPerRow:(NSUInteger)bytesPerRow
   bytesPerImage:(NSUInteger)bytesPerImage
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
           slice:(NSUInteger)slice {
    if ((_desc && _desc.sampleCount > 1) || _layout == NM_LAYOUT_TILED_6_3) {
        return;
    }
    if (_layout == NM_LAYOUT_UBWC_4) {
        // UBWC readback stages through a synchronous blit into a <=256MiB Shared staging buffer
        // (level 0 / slice 0 only, non-compressed, never D32F+S8), so CPU never memcpys UBWC flags.
        if (!nm_v2_a840_shared_ubwc_enabled(nm_v2_device_chip_id(_device))) {
            return;
        }
        BOOL purged = NO;
        NMV2_LOCK_RAW(_purgeLock) { purged = (_backingPurged || _res.token_id == 0); }
        if (purged || !_desc || _desc.storageMode == MTLStorageModePrivate ||
            _desc.storageMode == MTLStorageModeMemoryless || !pixelBytes ||
            level != 0 || slice != 0 || region.origin.z != 0 || region.size.depth != 1 ||
            region.size.width == 0 || region.size.height == 0 ||
            region.origin.x > _desc.width || region.size.width > _desc.width - region.origin.x ||
            region.origin.y > _desc.height || region.size.height > _desc.height - region.origin.y ||
            _nmPixelFormat == NM_FMT_DEPTH32_FLOAT_STENCIL8) {
            return;
        }
        const uint16_t fmt = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
        NMV2FormatBlockInfo tbi{};
        if (!nm_v2_get_format_block_info(fmt, &tbi) || tbi.isCompressed || tbi.bytesPerBlock == 0u) return;
        if ((uint64_t)region.size.width > (UINT64_MAX / (uint64_t)tbi.bytesPerBlock)) return;
        const uint64_t rowBytes = (uint64_t)region.size.width * (uint64_t)tbi.bytesPerBlock;
        if (rowBytes == 0 || rowBytes > (uint64_t)NSUIntegerMax || rowBytes > UINT64_MAX - 63ULL) return;
        if (bytesPerRow != 0 && (uint64_t)bytesPerRow < rowBytes) return;
        const NSUInteger dstBpr = bytesPerRow ? bytesPerRow : (NSUInteger)rowBytes;
        const uint64_t stageBpr = (rowBytes + 63ULL) & ~63ULL;
        if (stageBpr == 0 || (uint64_t)region.size.height > (UINT64_MAX / stageBpr)) return;
        const uint64_t stageBytes = stageBpr * (uint64_t)region.size.height;
        id<MTLDevice> devObj = _device;
        if (!devObj || stageBytes == 0 || stageBytes > (256ULL * 1024ULL * 1024ULL)) return;
        NMV2DeviceState *st = nm_v2_state(devObj);
        uint64_t epoch = UINT64_MAX;
        id<MTLBuffer> stage = nm_stage_buffer(st, devObj, stageBytes, true, epoch);
        if (!stage || !stage.contents) return;
        id<MTLCommandQueue> q = st ? [st _internalUploadQueueForDevice:devObj]
                                   : [devObj newCommandQueueWithMaxCommandBufferCount:1];
        id<MTLCommandBuffer> cb = q ? [q commandBuffer] : nil;
        id<MTLBlitCommandEncoder> blit = cb ? [cb blitCommandEncoder] : nil;
        if (!q || !cb || !blit) {
            nm_return_stage(st, devObj, stage, true, epoch, true);
            return;
        }
        [blit copyFromTexture:(id<MTLTexture>)self
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:region.origin
                   sourceSize:region.size
                     toBuffer:stage
            destinationOffset:0
       destinationBytesPerRow:(NSUInteger)stageBpr
     destinationBytesPerImage:(NSUInteger)stageBytes
                      options:MTLBlitOptionNone];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        const bool completed = cb.status == MTLCommandBufferStatusCompleted && !cb.error;
        if (completed) {
            const uint8_t *srcBytes = (const uint8_t *)stage.contents;
            uint8_t *dstBytes = (uint8_t *)pixelBytes;
            nmv2_staging_copy_2d_slices(dstBytes, (uint64_t)dstBpr, (uint64_t)bytesPerImage,
                                        srcBytes, stageBpr, stageBytes,
                                        rowBytes, (uint64_t)region.size.height, (uint64_t)region.size.depth);
        }
        nm_return_stage(st, devObj, stage, true, epoch, completed);
        return;
    }
    if (!_res.cpu_ptr || !pixelBytes || region.size.width == 0 || region.size.height == 0 ||
        region.size.depth == 0) {
        return;
    }
    uint64_t baseOff = 0;
    NSUInteger srcPitch = 0, lw = 0, lh = 0;
    if (![self _resolveMipLevel:level slice:slice outOffset:&baseOff outPitch:&srcPitch
                       outWidth:&lw outHeight:&lh]) {
        return;
    }
    const NSUInteger ld = (_desc && _desc.textureType == MTLTextureType3D)
        ? ((_desc.depth >> level) ? (_desc.depth >> level) : 1)
        : 1;
    if (region.origin.x > lw || region.size.width > lw - region.origin.x ||
        region.origin.y > lh || region.size.height > lh - region.origin.y ||
        region.origin.z > ld || region.size.depth > ld - region.origin.z) {
        return;
    }
    const bool rawXR = _iosurfaceShadowRoot && _iosurfaceShadowRoot->_xr10Planes.format >= 552;
    const uint16_t fmt = !rawXR && _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format(_desc.pixelFormat);
    const uint32_t bw = nm_v2_block_width(fmt);
    const uint32_t bh = nm_v2_block_height(fmt);
    const uint32_t bpp = nm_v2_block_size_bytes(fmt);
    if (bpp == 0) return;
    if ((bw > 1u && (region.origin.x % bw) != 0u) || (bh > 1u && (region.origin.y % bh) != 0u)) {
        return;
    }
    const NSUInteger copyBx = (region.size.width + bw - 1u) / bw;
    const NSUInteger copyBy = (region.size.height + bh - 1u) / bh;
    const NSUInteger srcBlockY = region.origin.y / bh;
    const NSUInteger xByteOff = (region.origin.x / bw) * bpp;
    const NSUInteger copyRow = copyBx * bpp;
    const NSUInteger dstStride = bytesPerRow ? bytesPerRow : copyRow;
    if (copyRow > dstStride || xByteOff > srcPitch || copyRow > srcPitch - xByteOff) {
        return;
    }
    const NSUInteger dstImageStride = bytesPerImage ? bytesPerImage : (dstStride * copyBy);
    if (_iosurfaceShadowRoot) {
        // #510: Read directly from the real IOSurface after acquiring the shadow root reservation
        // (guaranteeing any pending GPU writeback has already published to the IOSurface).
        NMV2IoSurfaceShadowRoot *sr = _iosurfaceShadowRoot;
        if (sr->_xr10Planes.format && !rawXR) return;
        const size_t physicalPitch = rawXR ? sr->_xr10Planes.rgbPitch : sr->_origBpr;
        const size_t lastBytes = rawXR ? sr->_xr10Planes.width * bpp : sr->_lastRowCopyBytes;
        NMV2DeviceState *st = nm_v2_state(_device);
        if (!st || level != 0 || slice != 0 || region.origin.z != 0 || region.size.depth != 1 ||
            region.origin.y > sr->_planeHeight || region.size.height > sr->_planeHeight - region.origin.y ||
            xByteOff > physicalPitch || copyRow > physicalPitch - xByteOff) {
            return;
        }
        BOOL faulted = NO;
        if (![st _acquireSingleShadowReservation:sr outFaulted:&faulted]) {
            return;
        }
        // #510 P1 #7 / F2: Hold whole-root CPU cache scope across prepare_cpu_read AND IOSurface read!
        NMV2DirectRootCpuScope rdScope{};
        if ([st _beginDirectCpuCacheScopeForRanges:{sr->_physRange}
                                       extraTokens:{}
                                       skipLeaseId:0ULL
                                        isCpuWrite:NO
                                  doPrepareCpuRead:YES
                                          outScope:&rdScope
                                       outHasAlias:nullptr] != NM_V2_OK) {
            [st _releaseSingleShadowReservation:sr];
            return;
        }
        if (sr->_iosurface && IOSurfaceLock(sr->_iosurface, kIOSurfaceLockReadOnly, nullptr) == kIOReturnSuccess) {
            void *surfBase = IOSurfaceGetBaseAddress(sr->_iosurface);
            const size_t allocSize = IOSurfaceGetAllocSize(sr->_iosurface);
            if (surfBase && sr->_physRange.relOffset <= (uint64_t)allocSize &&
                sr->_physRange.byteExtent <= (uint64_t)allocSize - sr->_physRange.relOffset) {
                const uint8_t *srcPlane = (const uint8_t *)surfBase + sr->_physRange.relOffset;
                const size_t lastSrcY = (size_t)(region.origin.y + region.size.height - 1u);
                const size_t lastRowLimit = (lastSrcY + 1u < sr->_planeHeight) ? physicalPitch : lastBytes;
                if ((size_t)xByteOff <= lastRowLimit && (size_t)copyRow <= lastRowLimit - (size_t)xByteOff) {
                    const uint64_t srcStartOff = (uint64_t)region.origin.y * (uint64_t)physicalPitch + (uint64_t)xByteOff;
                    (void)nm_v2_copy_2d_rows_safe(
                        (uint8_t *)pixelBytes, UINT64_MAX, 0ULL, (uint64_t)dstStride, 0ULL, 0ULL,
                        srcPlane, sr->_physRange.byteExtent, srcStartOff, (uint64_t)physicalPitch, 0ULL, 0ULL,
                        NO, (size_t)copyRow, (size_t)region.size.height, 1u);
                }
            }
            IOSurfaceUnlock(sr->_iosurface, kIOSurfaceLockReadOnly, nullptr);
        }
        [st _endDirectCpuCacheScope:rdScope writeRanges:{} writeExtraTokens:{}];
        [st _releaseSingleShadowReservation:sr];
        return;
    }
    const uint64_t texSliceStride = [self _sliceStrideForMipLevel:level pitch:srcPitch height:lh];
    NMV2DeviceState *readSt = nm_v2_state(_device);
    NMV2PhysRange pr{};
    const BOOL hasPr = readSt && nm_v2_texture_effective_phys_range(self, &pr);
    NMV2DirectRootCpuScope rdScope{};
    if (hasPr) {
        // #510 F2: Route direct-IOSurface `getBytes:` `prepare_cpu_read` strictly INSIDE whole-root
        // CPU cache scope so we NEVER clear `GpuDirty` while another plane of the same BO is writing!
        std::vector<NmV2ResourceInfo> rdTokens;
        if (_res.token_id != 0) rdTokens.push_back(_res);
        if ([readSt _beginDirectCpuCacheScopeForRanges:{pr}
                                           extraTokens:rdTokens
                                           skipLeaseId:0ULL
                                            isCpuWrite:NO
                                      doPrepareCpuRead:YES
                                              outScope:&rdScope
                                           outHasAlias:nullptr] != NM_V2_OK) {
            return;
        }
    } else {
        NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
        if (dev && _res.token_id != 0) {
            if (nm_v2_resource_prepare_cpu_read(dev, _res.token_id, _res.token_generation,
                                                _res.token_kind, _res.token_flags) != NM_V2_OK) {
                return;
            }
        }
    }
    IOSurfaceRef backingSurf = [self _effectiveIoSurface];
    if (backingSurf && IOSurfaceLock(backingSurf, kIOSurfaceLockReadOnly, nullptr) != kIOReturnSuccess) {
        if (hasPr) [readSt _endDirectCpuCacheScope:rdScope writeRanges:{} writeExtraTokens:{}];
        return;
    }
    const uint64_t srcStartOff =
        baseOff + (uint64_t)region.origin.z * texSliceStride +
        (uint64_t)srcBlockY * (uint64_t)srcPitch + (uint64_t)xByteOff;
    (void)nm_v2_copy_2d_rows_safe(
        (uint8_t *)pixelBytes, UINT64_MAX, 0ULL, (uint64_t)dstStride, (uint64_t)dstImageStride, 0ULL,
        (const uint8_t *)_res.cpu_ptr, _res.size_bytes, srcStartOff, (uint64_t)srcPitch, texSliceStride, 0ULL,
        NO, (size_t)copyRow, (size_t)copyBy, (size_t)region.size.depth);
    if (backingSurf) {
        IOSurfaceUnlock(backingSurf, kIOSurfaceLockReadOnly, nullptr);
    }
    if (hasPr) {
        [readSt _endDirectCpuCacheScope:rdScope writeRanges:{} writeExtraTokens:{}];
    }
}
- (void)getBytes:(void *)pixelBytes
     bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level {
    [self getBytes:pixelBytes bytesPerRow:bytesPerRow bytesPerImage:0
        fromRegion:region mipmapLevel:level slice:0];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
                                        swizzle:(MTLTextureSwizzleChannels)swizzle {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (!dev || !_desc) {
        nm_v2_oslog_err("newTextureView:%lu -> nil (invalid_parent)", (unsigned long)pixelFormat);
        nm_v2_diag_logf("newTextureViewWithPixelFormat:%lu -> nil (invalid_parent)", (unsigned long)pixelFormat);
        return nil;
    }
    NmV2ResourceInfo parentRes{};
    BOOL parentValid = NO;
    NMV2_LOCK_RAW(_purgeLock) {
        if (!_backingPurged && _res.token_id != 0) {
            ++_childViewPinCount;
            parentRes = _res;
            parentValid = YES;
        }
    }
    if (!parentValid) {
        nm_v2_oslog_err("newTextureView:%lu -> nil (parent_purged_or_empty)", (unsigned long)pixelFormat);
        nm_v2_diag_logf("newTextureViewWithPixelFormat:%lu -> nil (parent_purged_or_empty)", (unsigned long)pixelFormat);
        return nil;
    }
    BOOL pinTransferred = NO;
    struct TexPinGuard {
        NMV2Texture *tex;
        BOOL *transferred;
        ~TexPinGuard() {
            if (*transferred) return;
            BOOL retrack = NO;
            NMV2_LOCK_RAW(tex->_purgeLock) {
                if (tex->_childViewPinCount > 0u) --tex->_childViewPinCount;
                if (tex->_childViewPinCount == 0u && !tex->_backingPurged &&
                    tex->_purgeableState == MTLPurgeableStateVolatile &&
                    [tex _isPurgeableEligibleLocked]) {
                    tex->_volatileSinceNs = nm_v2_uptime_ns();
                    tex->_purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                    retrack = YES;
                }
            }
            if (retrack) {
                if (NMV2DeviceState *st = nm_v2_state(tex->_device)) [st _trackVolatileResource:tex];
            }
        }
    } pinGuard{self, &pinTransferred};
    const uint16_t parentFmt = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
    const BOOL sEnableD32FS8Views = nm_v2_cfg()->enable_d32fs8_views ? YES : NO;
    const BOOL isX32Stencil8View =
        (sEnableD32FS8Views &&
         (uint64_t)pixelFormat == 261ULL /* MTLPixelFormatX32_Stencil8 */ &&
         parentFmt == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
         _layout == NM_LAYOUT_TILED_6_3);
    const BOOL isD32PlaneView =
        (sEnableD32FS8Views &&
         (uint64_t)pixelFormat == 252ULL /* MTLPixelFormatDepth32Float */ &&
         parentFmt == NM_FMT_DEPTH32_FLOAT_STENCIL8 &&
         _layout == NM_LAYOUT_TILED_6_3);
    // Stencil aspect of a Depth24Stencil8 parent: same packed plane, sampled through
    // FMT6_Z24_UINT_S8_UINT (NM_FMT_X24S8_UINT, Mesa fd6_view.cc:252-253 with
    // has_z24uint_s8uint). No separate-plane offset (unlike the X32 view above).
    const BOOL isX24Stencil8View =
        (nm_v2_a840_d24s8_enabled(nm_v2_device_chip_id(_device)) &&
         (uint64_t)pixelFormat == 262ULL /* MTLPixelFormatX24_Stencil8 */ &&
         parentFmt == NM_FMT_DEPTH24_STENCIL8 &&
         _layout == NM_LAYOUT_TILED_6_3);
    const uint16_t viewFmt = isX32Stencil8View
        ? (uint16_t)NM_FMT_STENCIL8
        : (isX24Stencil8View ? (uint16_t)NM_FMT_X24S8_UINT
             : (isD32PlaneView ? (uint16_t)NM_FMT_DEPTH32_FLOAT
                               : nm_v2_map_mtl_pixel_format((uint64_t)pixelFormat)));
    if (viewFmt == NM_FMT_NONE || parentFmt == NM_FMT_NONE ||
        !nm_v2_a840_format_allowed(nm_v2_device_chip_id(_device), viewFmt)) {
        nm_v2_oslog_err("newTextureView:%lu -> nil (unmapped_fmt view=%u parent=%u parentMtl=%lu)",
                        (unsigned long)pixelFormat, (unsigned)viewFmt, (unsigned)parentFmt,
                        (unsigned long)_desc.pixelFormat);
        nm_v2_diag_logf("newTextureViewWithPixelFormat:%lu -> nil (unmapped_fmt view=%u parent=%u parentMtl=%lu)",
                        (unsigned long)pixelFormat, (unsigned)viewFmt, (unsigned)parentFmt,
                        (unsigned long)_desc.pixelFormat);
        return nil;
    }
    if (!isX32Stencil8View && !isD32PlaneView && !isX24Stencil8View &&
        (nm_v2_block_size_bytes(viewFmt) != nm_v2_block_size_bytes(parentFmt) ||
         nm_v2_is_bc_format(viewFmt) != nm_v2_is_bc_format(parentFmt))) {
        nm_v2_oslog_err("newTextureView:%lu -> nil (bpp_mismatch view=%u parent=%u)",
                        (unsigned long)pixelFormat, (unsigned)viewFmt, (unsigned)parentFmt);
        nm_v2_diag_logf("newTextureViewWithPixelFormat:%lu -> nil (bpp_mismatch view=%u parent=%u)",
                        (unsigned long)pixelFormat, (unsigned)viewFmt, (unsigned)parentFmt);
        return nil;
    }

    const NSUInteger parentMips = _desc.mipmapLevelCount ? _desc.mipmapLevelCount : 1;
    const NSUInteger parentSlices = nm_v2_total_slices_for_desc(_desc);
    if (levelRange.length == 0 || levelRange.location >= parentMips ||
        levelRange.length > parentMips - levelRange.location) {
        return nil;
    }
    if (sliceRange.length == 0 || sliceRange.location >= parentSlices ||
        sliceRange.length > parentSlices - sliceRange.location) {
        return nil;
    }
    if ((textureType == MTLTextureTypeCube || textureType == MTLTextureTypeCubeArray) &&
        (sliceRange.length % 6) != 0) {
        return nil;
    }

    uint64_t viewOffset = 0;
    uint64_t viewBytes = parentRes.size_bytes;
    uint32_t hwW = _hwDescWidth ? _hwDescWidth : (uint32_t)_desc.width;
    uint32_t hwH = _hwDescHeight ? _hwDescHeight : (uint32_t)_desc.height;
    uint32_t hwStride = _hwDescStride ? _hwDescStride : (uint32_t)_bytesPerRow;
    uint32_t hwMips = (uint32_t)levelRange.length;
    float minLod = _minLodClamp;
    const NSUInteger viewW = (_desc.width >> levelRange.location) ? (_desc.width >> levelRange.location) : 1;
    const NSUInteger viewH = (_desc.height >> levelRange.location) ? (_desc.height >> levelRange.location) : 1;

    if (_layout == NM_LAYOUT_UBWC_4) {
        // Contract 7: UBWC_4 views only allow full-surface format/swizzle reinterpret.
        if (levelRange.location != 0 || levelRange.length != parentMips ||
            sliceRange.location != 0 || sliceRange.length != parentSlices) {
            return nil;
        }
    } else if (_layout == NM_LAYOUT_TILED_6_3) {
        // TILE6_3 allows full-surface format/swizzle reinterpret, single-slice view (level 0, 4 KiB layer stride),
        // or single-mip/single-slice sub-view when allocated with a TILE6_3 mipmap pyramid (_hasMipLayout).
        const BOOL fullSurface =
            (levelRange.location == 0 && levelRange.length == parentMips &&
             sliceRange.location == 0 && sliceRange.length == parentSlices);
        const BOOL sliceView =
            (levelRange.location == 0 && levelRange.length == 1 && parentMips == 1 &&
             sliceRange.length >= 1 && _layerSizeBytes > 0u);
        const BOOL mipSliceView =
            (_hasMipLayout && !isX32Stencil8View && !isD32PlaneView && !isX24Stencil8View &&
             viewFmt == parentFmt && nm_v2_tex_hw_sample_count(self) == 1u &&
             levelRange.length == 1 && sliceRange.length == 1);
        if (!fullSurface && !sliceView && !mipSliceView) {
            return nil;
        }
        if (mipSliceView && !fullSurface) {
            const NSUInteger absBaseLevel = _baseMipLevel + levelRange.location;
            if (_baseMipLevel >= _mipLayout.mip_levels || absBaseLevel >= _mipLayout.mip_levels) {
                return nil;
            }
            const uint64_t sliceOff = (uint64_t)sliceRange.location * (uint64_t)_mipLayout.layer_size_bytes;
            const uint64_t parentBaseLvlOff = (uint64_t)_mipLayout.level_offset[_baseMipLevel];
            const uint64_t targetLvlOff = (uint64_t)_mipLayout.level_offset[absBaseLevel];
            viewOffset = sliceOff + (targetLvlOff - parentBaseLvlOff);
            viewBytes = (uint64_t)_mipLayout.level_size[absBaseLevel];
            hwW = (uint32_t)viewW;
            hwH = (uint32_t)viewH;
            hwStride = _mipLayout.level_pitch[absBaseLevel];
            hwMips = 1u;
            minLod = 0.0f;
            if (viewOffset >= _res.size_bytes || viewBytes == 0 || viewBytes > _res.size_bytes - viewOffset) {
                return nil;
            }
        } else if (isX32Stencil8View || isD32PlaneView) {
            const uint32_t sCnt = nm_v2_tex_hw_sample_count(self);
            NmA740Tiled63Layout d32L{}, s8L{};
            if (nm_a740_compute_tiled63_layout((uint32_t)viewW, (uint32_t)viewH, NM_FMT_DEPTH32_FLOAT, sCnt, 1u, &d32L) != NM_EMIT_OK ||
                nm_a740_compute_tiled63_layout((uint32_t)viewW, (uint32_t)viewH, NM_FMT_STENCIL8, sCnt, 1u, &s8L) != NM_EMIT_OK) {
                return nil;
            }
            const uint64_t sliceStride = _layerSizeBytes ? (uint64_t)_layerSizeBytes : ((uint64_t)d32L.layer_size + (uint64_t)s8L.layer_size);
            if (isD32PlaneView) {
                viewOffset = (uint64_t)sliceRange.location * sliceStride;
                viewBytes = (uint64_t)d32L.layer_size;
                hwStride = d32L.pixel_pitch;
            } else {
                viewOffset = (uint64_t)sliceRange.location * sliceStride + (uint64_t)d32L.layer_size;
                viewBytes = (sliceRange.length == 1)
                    ? (uint64_t)s8L.layer_size
                    : ((uint64_t)sliceRange.length * sliceStride - (uint64_t)d32L.layer_size);
                hwStride = s8L.pixel_pitch;
            }
            if (viewOffset >= _res.size_bytes || viewBytes > _res.size_bytes - viewOffset) {
                return nil;
            }
        } else if (sliceView && !fullSurface) {
            viewOffset = (uint64_t)sliceRange.location * (uint64_t)_layerSizeBytes;
            viewBytes = (uint64_t)sliceRange.length * (uint64_t)_layerSizeBytes;
            if (viewOffset >= _res.size_bytes || viewBytes > _res.size_bytes - viewOffset) {
                return nil;
            }
        }
    } else if (_hasMipLayout) {
        // #237.3 (Mesa fd6_view.cc:161-205): point A740 base VA directly to absBaseLevel,
        // set descriptor width/height/pitch to level absBaseLevel, MIPLVLS = levelRange.length - 1,
        // and MIN_LOD_CLAMP = 0.0f so sample(level(k)), read(coord, 0), and get_width(0) are exact!
        const NSUInteger absBaseLevel = _baseMipLevel + levelRange.location;
        if (_baseMipLevel >= _mipLayout.mip_levels || absBaseLevel >= _mipLayout.mip_levels) {
            return nil;
        }
        const uint64_t sliceOff = (uint64_t)sliceRange.location * (uint64_t)_mipLayout.layer_size_bytes;
        const uint64_t parentBaseLvlOff = (uint64_t)_mipLayout.level_offset[_baseMipLevel];
        const uint64_t targetLvlOff = (uint64_t)_mipLayout.level_offset[absBaseLevel];
        viewOffset = sliceOff + (targetLvlOff - parentBaseLvlOff);
        if (levelRange.length == 1 && sliceRange.length == 1) {
            viewBytes = (uint64_t)_mipLayout.level_size[absBaseLevel];
        } else if (_desc.textureType == MTLTextureType3D) {
            viewBytes = (_mipLayout.total_bo_bytes > targetLvlOff)
                ? (_mipLayout.total_bo_bytes - targetLvlOff)
                : (uint64_t)_mipLayout.level_size[absBaseLevel];
        } else {
            viewBytes = (uint64_t)sliceRange.length * (uint64_t)_mipLayout.layer_size_bytes - targetLvlOff;
        }
        hwW = (uint32_t)viewW;
        hwH = (uint32_t)viewH;
        hwStride = _mipLayout.level_pitch[absBaseLevel];
        hwMips = (uint32_t)levelRange.length;
        minLod = 0.0f;
    } else if (levelRange.location != 0 || sliceRange.location != 0) {
        return nil;
    }

    NmV2ResourceInfo viewInfo{};
    const int32_t vrc = nm_v2_resource_create_view_with_layout(
            dev, parentRes.token_id, parentRes.token_generation, parentRes.token_kind, parentRes.token_flags,
            NM_RES_TEXTURE_VIEW, _layout, viewOffset, viewBytes,
            viewFmt, (uint32_t)viewW, (uint32_t)viewH, hwStride, &viewInfo);
    if (vrc != NM_V2_OK) {
        char errBuf[384];
        const char *detail = nm_v2_fetch_dev_err(dev, errBuf, sizeof(errBuf));
        nm_v2_oslog_err("newTextureView:%lu -> nil (ffi_view_err rc=%d layout=%u off=%llu bytes=%llu detail=%s)",
                        (unsigned long)pixelFormat, vrc, (unsigned)_layout,
                        (unsigned long long)viewOffset, (unsigned long long)viewBytes, detail);
        nm_v2_diag_logf("newTextureViewWithPixelFormat:%lu -> nil (ffi_view_err rc=%d layout=%u off=%llu bytes=%llu detail=%s)",
                        (unsigned long)pixelFormat, vrc, (unsigned)_layout,
                        (unsigned long long)viewOffset, (unsigned long long)viewBytes, detail);
        return nil;
    }

    const NSUInteger viewD = (_desc.textureType == MTLTextureType3D)
        ? ((_desc.depth >> levelRange.location) ? (_desc.depth >> levelRange.location) : 1)
        : (_desc.depth ? _desc.depth : 1);
    MTLTextureDescriptor *vdesc = [_desc copy];
    vdesc.pixelFormat = pixelFormat;
    vdesc.textureType = textureType;
    vdesc.width = viewW;
    vdesc.height = viewH;
    vdesc.depth = viewD;
    vdesc.mipmapLevelCount = levelRange.length;
    vdesc.arrayLength =
        (textureType == MTLTextureTypeCube || textureType == MTLTextureTypeCubeArray)
            ? (sliceRange.length / 6)
            : sliceRange.length;
    vdesc.swizzle = swizzle;

    NMV2Texture *view = [[NMV2Texture alloc] init];
    view->_device = _device;
    view->_backendBox = _backendBox;
    view->_res = viewInfo;
    view->_plane1Res = _plane1Res;
    view->_desc = vdesc;
    view->_parentBuffer = _parentBuffer;
    view->_parentTexture = self;
    view->_pinnedParentTexture = YES;
    pinTransferred = YES;
    view->_iosurface = _iosurface;
    if (view->_iosurface) CFRetain(view->_iosurface);
    view->_hasIosurfaceBacking = (_hasIosurfaceBacking || _ycbcrConv != nil);
    view->_ycbcrConv = _ycbcrConv;
    view->_iosurfacePlane = _iosurfacePlane;
    view->_iosurfaceShadowRoot = _iosurfaceShadowRoot;
    view->_plane1ShadowRoot = _plane1ShadowRoot;
    view->_ownsShadowRootRef = NO; // Parent texture strongly retained via _parentTexture owns the root refcount.
    view->_physRange = _physRange;
    view->_plane1PhysRange = _plane1PhysRange;
    view->_bytesPerRow = hwStride;
    view->_plane1BytesPerRow = _plane1BytesPerRow;
    view->_bytesPerImage = (NSUInteger)viewBytes;
    view->_bufferOffset = _bufferOffset + (NSUInteger)viewOffset;
    view->_baseMipLevel = _baseMipLevel + levelRange.location;
    view->_baseArrayLayer = _baseArrayLayer + sliceRange.location;
    view->_parentRelativeLevel = levelRange.location;
    view->_parentRelativeSlice = sliceRange.location;
    uint32_t viewLayerSize = _layerSizeBytes;
    if (_desc.textureType == MTLTextureType3D && _hasMipLayout) {
        const NSUInteger absBaseLevel = _baseMipLevel + levelRange.location;
        if (absBaseLevel < _mipLayout.mip_levels && viewD > 0 && _mipLayout.level_size[absBaseLevel] > 0) {
            viewLayerSize = (uint32_t)(_mipLayout.level_size[absBaseLevel] / (uint64_t)viewD);
        }
    }
    view->_layerSizeBytes = viewLayerSize;
    view->_hwDescWidth = hwW;
    view->_hwDescHeight = hwH;
    view->_hwDescStride = hwStride;
    view->_hwDescMips = hwMips;
    view->_minLodClamp = minLod;
    view->_mipLayout = _mipLayout;
    view->_hasMipLayout = (_hasMipLayout && (levelRange.length > 1 || sliceRange.length > 1 || textureType == MTLTextureType3D));
    view->_nmPixelFormat = viewFmt;
    view->_layout = _layout;
    view->_hwSampleCount = nm_v2_tex_hw_sample_count(self);
    view->_gpuReadOnly = _gpuReadOnly;
    view->_isImmutableGpuRo = _isImmutableGpuRo;

    uint8_t childSwiz[4]{};
    nm_v2_init_swizzle_from_channels(swizzle, childSwiz);
    for (int c = 0; c < 4; ++c) {
        view->_swizzle[c] = nm_v2_compose_tex_swizzle(childSwiz[c], _swizzle);
    }
    return view;
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange {
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:textureType
                                        levels:levelRange
                                        slices:sliceRange
                                       swizzle:MTLTextureSwizzleChannelsDefault];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat {
    const NSUInteger mips = _desc.mipmapLevelCount ? _desc.mipmapLevelCount : 1;
    const NSUInteger slices = nm_v2_total_slices_for_desc(_desc);
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:_desc.textureType
                                        levels:NSMakeRange(0, mips)
                                        slices:NSMakeRange(0, slices)
                                       swizzle:MTLTextureSwizzleChannelsDefault];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                  resourceIndex:(NSUInteger)resourceIndex {
    (void)resourceIndex;
    return [self newTextureViewWithPixelFormat:pixelFormat];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
                                  resourceIndex:(NSUInteger)resourceIndex {
    (void)resourceIndex;
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:textureType
                                        levels:levelRange
                                        slices:sliceRange];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
                                        swizzle:(MTLTextureSwizzleChannels)swizzle
                                  resourceIndex:(NSUInteger)resourceIndex {
    (void)resourceIndex;
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:textureType
                                        levels:levelRange
                                        slices:sliceRange
                                       swizzle:swizzle];
}
- (id<MTLTexture>)newTextureViewWithDescriptor:(id)descriptor {
    if (!descriptor) return nil;
    MTLPixelFormat pf = _desc.pixelFormat;
    MTLTextureType tt = _desc.textureType;
    const NSUInteger mips = _desc.mipmapLevelCount ? _desc.mipmapLevelCount : 1;
    const NSUInteger slices = nm_v2_total_slices_for_desc(_desc);
    NSRange lvlRange = NSMakeRange(0, mips);
    NSRange slcRange = NSMakeRange(0, slices);
    MTLTextureSwizzleChannels swiz = MTLTextureSwizzleChannelsDefault;
    if ([descriptor respondsToSelector:@selector(pixelFormat)]) {
        pf = ((MTLPixelFormat (*)(id, SEL))objc_msgSend)(descriptor, @selector(pixelFormat));
    }
    if ([descriptor respondsToSelector:@selector(textureType)]) {
        tt = ((MTLTextureType (*)(id, SEL))objc_msgSend)(descriptor, @selector(textureType));
    }
    if ([descriptor respondsToSelector:@selector(levelRange)]) {
        lvlRange = ((NSRange (*)(id, SEL))objc_msgSend)(descriptor, @selector(levelRange));
    }
    if ([descriptor respondsToSelector:@selector(sliceRange)]) {
        slcRange = ((NSRange (*)(id, SEL))objc_msgSend)(descriptor, @selector(sliceRange));
    }
    if ([descriptor respondsToSelector:@selector(swizzle)]) {
        swiz = ((MTLTextureSwizzleChannels (*)(id, SEL))objc_msgSend)(descriptor, @selector(swizzle));
    }
    return [self newTextureViewWithPixelFormat:pf
                                   textureType:tt
                                        levels:lvlRange
                                        slices:slcRange
                                       swizzle:swiz];
}
- (BOOL)_packA740Descriptor:(uint32_t[16])outDwords {
    if (!outDwords || !_desc || _res.gpu_va == 0) return NO;
    if (_cachedA740DescState.load(std::memory_order_acquire) == 2u && _cachedA740DescGpuVa == _res.gpu_va) {
        memcpy(outDwords, _cachedA740Descriptor, sizeof(_cachedA740Descriptor));
        return YES;
    }
    NmA740TextureDescParams p{};
    p.gpu_va = _res.gpu_va;
    p.plane1_gpu_va = _plane1Res.gpu_va;
    p.width = _hwDescWidth ? _hwDescWidth : (uint32_t)_desc.width;
    p.height = _hwDescHeight ? _hwDescHeight : (uint32_t)_desc.height;
    p.depth_or_layers =
        (_desc.textureType == MTLTextureType3D)
            ? (uint32_t)(_desc.depth ? _desc.depth : 1)
            : (uint32_t)nm_v2_total_slices_for_desc(_desc);
    p.stride_bytes = _hwDescStride ? _hwDescStride : (uint32_t)_bytesPerRow;
    p.plane1_stride_bytes = (uint32_t)_plane1BytesPerRow;
    p.mip_levels = _hwDescMips ? _hwDescMips : (uint32_t)(_desc.mipmapLevelCount ? _desc.mipmapLevelCount : 1);
    const uint32_t hwSamples = nm_v2_tex_hw_sample_count(self);
    p.sample_count = hwSamples;
    p.pixel_format = _nmPixelFormat ? _nmPixelFormat : nm_v2_map_mtl_pixel_format((uint64_t)_desc.pixelFormat);
    p.layout = _layout;
    p.tex_type = nm_v2_map_tex_type(_desc.textureType);
    if (hwSamples == 1u && p.tex_type == NM_A740_TEX_2D_MS) {
        p.tex_type = NM_A740_TEX_2D;
    }
    const BOOL needsExplicitArrayPitch =
        (p.depth_or_layers > 1u) || (p.tex_type == NM_A740_TEX_3D) ||
        (p.tex_type == NM_A740_TEX_CUBE) || (_layout != NM_LAYOUT_LINEAR);
    p.array_pitch_bytes = needsExplicitArrayPitch ? _layerSizeBytes : 0u;
    p.chroma_midpoint_x = 1;
    p.chroma_midpoint_y = 1;
    // Pack into a local buffer: encoders on different threads can pack the same texture at once, and
    // must never write the shared cache while another thread copies it.
    uint32_t localDesc[16];
    if (nm_v2_pack_texture_descriptor_ex(&p, _swizzle, _minLodClamp, localDesc) != NM_EMIT_OK) {
        return NO;
    }
    uint8_t expected = 0u;
    if (_cachedA740DescState.compare_exchange_strong(expected, 1u, std::memory_order_acq_rel,
                                                     std::memory_order_relaxed)) {
        memcpy(_cachedA740Descriptor, localDesc, sizeof(localDesc));
        _cachedA740DescGpuVa = _res.gpu_va;
        _cachedA740DescState.store(2u, std::memory_order_release);
    }
    memcpy(outDwords, localDesc, sizeof(localDesc));
    return YES;
}
- (void)dealloc {
    if (_tier2TexSlot != 0u) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) [st _freeTier2TexSlot:_tier2TexSlot];
        _tier2TexSlot = 0u;
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev) {
        if (NMV2DeviceState *drainSt = nm_v2_state(_device)) {
            nm_v2_device_drain_pending_submits_for_purge(drainSt);
        }
        if (!_parentTexture && _plane1Res.token_id != 0 && _plane1Res.token_id != _res.token_id) {
            nm_v2_resource_destroy(dev, _plane1Res.token_id, _plane1Res.token_generation,
                                   _plane1Res.token_kind, _plane1Res.token_flags);
        }
        if (_smallSlab) {
            const NmV2ResourceInfo savedRes = _res;
            uint32_t sliceDestroyStatus = NM_V2_DESTROY_FREED;
            if (_res.token_id != 0) {
                (void)nm_v2_resource_destroy_ex(dev, _res.token_id, _res.token_generation,
                                                _res.token_kind, _res.token_flags, &sliceDestroyStatus);
                _res.token_id = 0;
            }
            NMV2DeviceState *slabSt = nm_v2_state(_device);
            if (slabSt) {
                if (sliceDestroyStatus == NM_V2_DESTROY_FREED) {
                    [slabSt _returnSmallBufferSliceToSlab:_smallSlab
                                                   offset:_smallSliceOffset
                                                     size:_smallSliceAllocSize];
                } else {
                    [slabSt _deferSmallBufferSliceRetireSlab:_smallSlab
                                                         res:savedRes
                                                      offset:_smallSliceOffset
                                                        size:_smallSliceAllocSize];
                }
            }
            _smallSlab = nil;
        } else if (_res.token_id != 0) {
            BOOL recycled = NO;
            if (_ownedPoolAllocBytes > 0ULL && _ownedPoolEpoch != 0ULL &&
                !_heap && !_iosurface && !_parentBuffer && !_parentTexture &&
                !_iosurfaceRoot && !_iosurfaceShadowRoot && !_plane1ShadowRoot &&
                _plane1Res.token_id == 0 && _rootRes.token_id == 0) {
                NMV2DeviceState *poolSt = nm_v2_state(_device);
                if (poolSt) {
                    NMV2PooledOwnedBo pooled{};
                    pooled.res = _res;
                    pooled.allocBytes = _ownedPoolAllocBytes;
                    pooled.epoch = _ownedPoolEpoch;
                    pooled.kind = NM_RES_TEXTURE_2D;
                    pooled.layout = _layout;
                    pooled.pixelFormat = _nmPixelFormat;
                    pooled.width = _desc ? (uint32_t)_desc.width : 0u;
                    pooled.height = _desc ? (uint32_t)_desc.height : 0u;
                    pooled.strideBytes = (uint32_t)_bytesPerRow;
                    pooled.sampleCount = nm_v2_tex_hw_sample_count(self);
                    recycled = [poolSt _tryRecycleOwnedBo:pooled];
                }
            }
            if (!recycled) {
                nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                                       _res.token_kind, _res.token_flags);
            }
        }
        if (_rootRes.token_id != 0 && _rootRes.token_id != _res.token_id) {
            nm_v2_resource_destroy(dev, _rootRes.token_id, _rootRes.token_generation,
                                   _rootRes.token_kind, _rootRes.token_flags);
        }
    }
    if (_ownsShadowRootRef) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            if (_iosurfaceShadowRoot) [st _releaseShadowRoot:_iosurfaceShadowRoot];
            if (_plane1ShadowRoot) [st _releaseShadowRoot:_plane1ShadowRoot];
        }
        _ownsShadowRootRef = NO;
    }
    _iosurfaceShadowRoot = nil;
    _plane1ShadowRoot = nil;
    if (_iosurface) {
        if (_iosurfaceUseCounted) {
            IOSurfaceDecrementUseCount(_iosurface);
            _iosurfaceUseCounted = NO;
        }
        CFRelease(_iosurface);
        _iosurface = nullptr;
    }
    if (_iosurfaceRoot) {
        NMV2DeviceState *st = nm_v2_state(_device);
        if (st) {
            [st _releaseIoSurfaceRoot:_iosurfaceRoot];
        }
        _iosurfaceRoot = nil;
    }
    if (_pinnedParentTexture && _parentTexture) {
        NMV2Texture *pt = _parentTexture;
        _pinnedParentTexture = NO;
        BOOL retrack = NO;
        NMV2_LOCK_RAW(pt->_purgeLock) {
            if (pt->_childViewPinCount > 0u) --pt->_childViewPinCount;
            if (pt->_childViewPinCount == 0u && !pt->_backingPurged &&
                pt->_purgeableState == MTLPurgeableStateVolatile &&
                [pt _isPurgeableEligibleLocked]) {
                pt->_volatileSinceNs = nm_v2_uptime_ns();
                pt->_purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                retrack = YES;
            }
        }
        if (retrack) {
            if (NMV2DeviceState *st = nm_v2_state(pt->_device)) [st _trackVolatileResource:pt];
        }
    }
    if (_pinnedParentBuffer && _parentBuffer) {
        NMV2Buffer *pb = _parentBuffer;
        _pinnedParentBuffer = NO;
        BOOL retrack = NO;
        NMV2_LOCK_RAW(pb->_purgeLock) {
            if (pb->_childViewPinCount > 0u) --pb->_childViewPinCount;
            if (pb->_childViewPinCount == 0u && !pb->_backingPurged &&
                pb->_purgeableState == MTLPurgeableStateVolatile &&
                [pb _isPurgeableEligibleLocked]) {
                pb->_volatileSinceNs = nm_v2_uptime_ns();
                pb->_purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                retrack = YES;
            }
        }
        if (retrack) {
            if (NMV2DeviceState *st = nm_v2_state(pb->_device)) [st _trackVolatileResource:pb];
        }
    }
    if (_heap && !_aliasable && _heapAllocSize > 0) {
        [_heap _reclaimAliasableRangeOffset:_heapOffset size:_heapAllocSize];
    }
}
// Remote (cross-GPU) views are not supported.
- (id<MTLTexture>)newRemoteTextureViewForDevice:(id<MTLDevice>)device {
    (void)device;
    return nil;
}
// A shared texture handle is Metal's own MTLSharedTextureHandle around the backing IOSurface: it encodes the
// surface for XPC, and the receiving device rebuilds the texture with -newSharedTextureWithHandle: (_MTLDevice
// reads back the description -newSharedTextureWithDescriptor: stored on the surface). Views and plane > 0
// imports have no handle of their own.
- (MTLSharedTextureHandle *)newSharedTextureHandle {
    if (!_iosurface || _iosurfacePlane != 0 || _parentTexture || _parentBuffer) return nil;
    return [[MTLSharedTextureHandle alloc] initWithIOSurface:_iosurface label:self.label];
}
@end
@implementation NMV2Heap
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalHeap"; }
- (id<MTLDevice>)device { return _device; }
- (MTLHeapType)type { return _desc ? _desc.type : MTLHeapTypeAutomatic; }
- (MTLStorageMode)storageMode { return _desc.storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _desc.cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _desc.hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions { return _desc.resourceOptions; }
- (MTLResourceOptions)unfilteredResourceOptions { return _desc.resourceOptions; }
- (NSUInteger)protectionOptions { return 0; }
- (NSUInteger)memoryPoolId { return 0; }
- (uint64_t)gpuAddress { return _res.gpu_va; }
- (BOOL)detachBacking { return NO; }
- (NSString *)formattedDescription:(NSUInteger)indent {
    (void)indent;
    return [NSString stringWithFormat:@"<NMV2Heap %p size=%llu used=%llu>",
                                      self, (unsigned long long)_res.size_bytes,
                                      (unsigned long long)[self usedSize]];
}
- (NSUInteger)size { return (NSUInteger)_res.size_bytes; }
- (NSUInteger)usedSize {
    NMV2_LOCK(self) {
        return (NSUInteger)_usedBytes;
    }
}
- (NSUInteger)currentAllocatedSize { return (NSUInteger)_res.size_bytes; }
- (NSUInteger)allocatedSize { return (NSUInteger)_res.size_bytes; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment {
    const uint64_t effAlign = (alignment > 64 && (alignment & (alignment - 1)) == 0) ? (uint64_t)alignment : 64ULL;
    NMV2_LOCK(self) {
        uint64_t best = 0;
        for (const auto &r : _freeRanges) {
            const uint64_t alignedStart = (r.first + effAlign - 1ULL) & ~(effAlign - 1ULL);
            if (alignedStart < r.second) {
                const uint64_t avail = r.second - alignedStart;
                if (avail > best) best = avail;
            }
        }
        return (NSUInteger)best;
    }
}
- (BOOL)_allocateOffset:(uint64_t *)outOffset
                   size:(uint64_t)size
                  align:(uint64_t)align
         explicitOffset:(NSUInteger)explicitOff
      hasExplicitOffset:(BOOL)hasExplicit {
    if (!outOffset || size == 0 || align == 0 || (align & (align - 1ULL)) != 0ULL) return NO;
    NMV2_LOCK(self) {
        if (_backingPurged || _res.token_id == 0) return NO;
        if (hasExplicit) {
            const uint64_t off = (uint64_t)explicitOff;
            if ((off & (align - 1ULL)) != 0ULL || off > _res.size_bytes || size > _res.size_bytes - off) {
                return NO;
            }
            const uint64_t end = off + size;
            std::vector<std::pair<uint64_t, uint64_t>> next;
            next.reserve(_freeRanges.size() + 1);
            for (const auto &r : _freeRanges) {
                if (r.second <= off || r.first >= end) {
                    next.push_back(r);
                } else {
                    if (r.first < off) next.push_back({r.first, off});
                    if (r.second > end) next.push_back({end, r.second});
                }
            }
            _freeRanges.swap(next);
            uint64_t freeTotal = 0;
            for (const auto &r : _freeRanges) freeTotal += (r.second - r.first);
            _usedBytes = (_res.size_bytes > freeTotal) ? (_res.size_bytes - freeTotal) : 0ULL;
            *outOffset = off;
            return YES;
        }
        for (size_t i = 0; i < _freeRanges.size(); ++i) {
            const uint64_t rStart = _freeRanges[i].first;
            const uint64_t rEnd = _freeRanges[i].second;
            const uint64_t alignedStart = (rStart + align - 1ULL) & ~(align - 1ULL);
            if (alignedStart <= rEnd && size <= rEnd - alignedStart) {
                const uint64_t allocEnd = alignedStart + size;
                _freeRanges.erase(_freeRanges.begin() + (ptrdiff_t)i);
                if (alignedStart > rStart) {
                    _freeRanges.push_back({rStart, alignedStart});
                }
                if (allocEnd < rEnd) {
                    _freeRanges.push_back({allocEnd, rEnd});
                }
                std::sort(_freeRanges.begin(), _freeRanges.end());
                uint64_t freeTotal = 0;
                for (const auto &r : _freeRanges) freeTotal += (r.second - r.first);
                _usedBytes = (_res.size_bytes > freeTotal) ? (_res.size_bytes - freeTotal) : 0ULL;
                *outOffset = alignedStart;
                return YES;
            }
        }
        return NO;
    }
}
- (void)_reclaimAliasableRangeOffset:(uint64_t)offset size:(uint64_t)size {
    if (size == 0) return;
    BOOL retrackVolatile = NO;
    NMV2_LOCK(self) {
        if (_backingPurged || _res.token_id == 0 || offset >= _res.size_bytes) return;
        const uint64_t end = std::min<uint64_t>(_res.size_bytes, offset + size);
        _freeRanges.push_back({offset, end});
        std::sort(_freeRanges.begin(), _freeRanges.end());
        std::vector<std::pair<uint64_t, uint64_t>> merged;
        merged.reserve(_freeRanges.size());
        for (const auto &r : _freeRanges) {
            if (!merged.empty() && r.first <= merged.back().second) {
                if (r.second > merged.back().second) merged.back().second = r.second;
            } else {
                merged.push_back(r);
            }
        }
        _freeRanges.swap(merged);
        uint64_t freeTotal = 0;
        for (const auto &r : _freeRanges) freeTotal += (r.second - r.first);
        _usedBytes = (_res.size_bytes > freeTotal) ? (_res.size_bytes - freeTotal) : 0ULL;
        if (_purgeableState == MTLPurgeableStateVolatile &&
            _usedBytes == 0ULL && _freeRanges.size() == 1u &&
            _freeRanges[0].first == 0ULL && _freeRanges[0].second == _res.size_bytes) {
            _volatileSinceNs = nm_v2_uptime_ns();
            _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
            retrackVolatile = YES;
        }
    }
    if (retrackVolatile) {
        if (NMV2DeviceState *st = nm_v2_state(_device)) [st _trackVolatileResource:self];
    }
}
- (id<MTLBuffer>)_newHeapBufferWithLength:(NSUInteger)length
                                  options:(MTLResourceOptions)options
                           explicitOffset:(NSUInteger)explicitOff
                        hasExplicitOffset:(BOOL)hasExplicit {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (!dev || length == 0 || _res.token_id == 0) return nil;
    const uint64_t alignedSize = ((uint64_t)length + 63ULL) & ~63ULL;
    uint64_t off = 0;
    if (![self _allocateOffset:&off size:alignedSize align:256ULL
                explicitOffset:explicitOff hasExplicitOffset:hasExplicit]) {
        return nil;
    }
    NmV2ResourceInfo info{};
    if (nm_v2_resource_alloc_in_heap(
            dev, _res.token_id, _res.token_generation, _res.token_kind, _res.token_flags,
            NM_RES_BUFFER, off, alignedSize, 256u, NM_FMT_NONE, NM_LAYOUT_LINEAR,
            (uint32_t)length, 1u, (uint32_t)length, &info) != NM_V2_OK) {
        [self _reclaimAliasableRangeOffset:off size:alignedSize];
        return nil;
    }
    NMV2Buffer *buf = [[NMV2Buffer alloc] init];
    buf->_device = _device;
    buf->_backendBox = _backendBox;
    buf->_res = info;
    buf->_length = length;
    buf->_options = options;
    buf->_heap = self;
    buf->_heapOffset = (NSUInteger)off;
    buf->_heapAllocSize = alignedSize;
    return buf;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return [self _newHeapBufferWithLength:length options:options explicitOffset:0 hasExplicitOffset:NO];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length
                             options:(MTLResourceOptions)options
                              offset:(NSUInteger)offset {
    return [self _newHeapBufferWithLength:length options:options explicitOffset:offset hasExplicitOffset:YES];
}
- (id<MTLTexture>)_newHeapTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                 explicitOffset:(NSUInteger)explicitOff
                              hasExplicitOffset:(BOOL)hasExplicit {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (!dev || !desc || desc.width == 0 || desc.height == 0 || _res.token_id == 0) return nil;
    const NSUInteger reqSampleCount = desc.sampleCount ? desc.sampleCount : 1;
    const NSUInteger sampleCount = nm_v2_effective_sample_count(reqSampleCount, nm_v2_device_chip_id(_device));
    const uint16_t fmt = nm_v2_map_mtl_pixel_format((uint64_t)desc.pixelFormat);
    // iceland NMF2 (NM_A840_MSAA8): 8 allowed on gen8 for <=64bpp formats (helper).
    if (fmt == NM_FMT_NONE || !nm_v2_a840_format_allowed(nm_v2_device_chip_id(_device), fmt) ||
        !nm_v2_a840_sample_count_allowed(nm_v2_device_chip_id(_device), fmt, reqSampleCount)) return nil;
    const NSUInteger mips = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    const BOOL is3D = (desc.textureType == MTLTextureType3D);
    const NSUInteger slices = is3D ? (desc.depth ? desc.depth : 1) : nm_v2_total_slices_for_desc(desc);
    const BOOL isDepthStencil = nm_v2_is_depth_stencil_format(fmt);

    uint16_t layout = NM_LAYOUT_LINEAR;
    uint32_t pitch = 0;
    uint32_t layerSizeBytes = 0;
    uint64_t totalBytes = 0;
    uint64_t align = 256ULL;
    NmV2LinearMipLayout mipLayout{};
    BOOL hasMip = NO;

    const uint16_t heapColorLayout = isDepthStencil
        ? NM_LAYOUT_LINEAR
        : nm_v2_heap_color_layout_for_desc(desc, fmt, sampleCount, mips, is3D, slices,
                                           nm_v2_device_chip_id(_device),
                                           nm_v2_a830_color_layouts_for(_device));

    if (is3D && mips > 1) {
        if (isDepthStencil || sampleCount > 1 ||
            !nm_v2_compute_3d_linear_mip_layout(desc, fmt, mips, &mipLayout)) {
            if (nm_v2_diag_sky_enabled()) {
                nm_v2_diag_logf("SKY-DIAG heap.newTex NIL (3d_mips) fmt=%u %lux%lux%lu mips=%lu",
                                (unsigned)fmt, (unsigned long)desc.width, (unsigned long)desc.height,
                                (unsigned long)desc.depth, (unsigned long)mips);
            }
            return nil;
        }
        pitch = mipLayout.level_pitch[0];
        layerSizeBytes = mipLayout.layer_size_bytes;
        totalBytes = mipLayout.total_bo_bytes;
        align = 4096ULL;
        hasMip = YES;
    } else if (isDepthStencil) {
        if (is3D || (mips > 1 && sampleCount > 1)) return nil;
        if (mips > 1) {
            if (!nm_v2_compute_tiled63_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                                  (uint32_t)mips, (uint32_t)slices, &mipLayout)) return nil;
            layout = NM_LAYOUT_TILED_6_3;
            pitch = mipLayout.level_pitch[0];
            layerSizeBytes = mipLayout.layer_size_bytes;
            totalBytes = mipLayout.total_bo_bytes;
            align = 4096ULL;
            hasMip = YES;
        } else if (slices == 1 && nm_v2_heap_depth_wants_ubwc(fmt, nm_v2_device_chip_id(_device))) {
            NmA740Ubwc4Layout ubwc{};
            if (nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                             (uint32_t)sampleCount, 1u, 1u, &ubwc) == NM_EMIT_OK) {
                layout = NM_LAYOUT_UBWC_4;
                pitch = ubwc.pixel_pitch;
                layerSizeBytes = (uint32_t)ubwc.total_bo_bytes;
                totalBytes = ubwc.total_bo_bytes;
                align = 4096ULL;
            }
        }
        if (layout == NM_LAYOUT_LINEAR) {
            NmA740Tiled63Layout tiled{};
            if (nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                               (uint32_t)sampleCount, (uint32_t)slices, &tiled) != NM_EMIT_OK) {
                return nil;
            }
            layout = NM_LAYOUT_TILED_6_3;
            pitch = tiled.pixel_pitch;
            layerSizeBytes = tiled.layer_size;
            totalBytes = tiled.total_bo_bytes;
            align = 4096ULL;
        }
    } else if (heapColorLayout == NM_LAYOUT_UBWC_4) {
        NmA740Ubwc4Layout ubwc{};
        if (nm_a740_compute_ubwc4_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                         1u, 1u, 1u, &ubwc) != NM_EMIT_OK) {
            return nil;
        }
        layout = NM_LAYOUT_UBWC_4;
        pitch = ubwc.pixel_pitch;
        layerSizeBytes = (uint32_t)ubwc.total_bo_bytes;
        totalBytes = ubwc.total_bo_bytes;
        align = 4096ULL;
    } else if (heapColorLayout == NM_LAYOUT_TILED_6_3) {
        NmA740Tiled63Layout tiled{};
        if (nm_a740_compute_tiled63_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                           1u, 1u, &tiled) != NM_EMIT_OK) {
            return nil;
        }
        layout = NM_LAYOUT_TILED_6_3;
        pitch = tiled.pixel_pitch;
        layerSizeBytes = tiled.layer_size;
        totalBytes = tiled.total_bo_bytes;
        align = 4096ULL;
    } else if (sampleCount == 1 && !is3D && (mips > 1 || slices > 1)) {
        if (nm_v2_compute_linear_mip_layout((uint32_t)desc.width, (uint32_t)desc.height, fmt,
                                            (uint32_t)mips, (uint32_t)slices, &mipLayout) != NM_V2_OK) {
            return nil;
        }
        pitch = mipLayout.level_pitch[0];
        layerSizeBytes = mipLayout.layer_size_bytes;
        totalBytes = mipLayout.total_bo_bytes;
        align = 4096ULL;
        hasMip = YES;
    } else {
        if (sampleCount > 1 && mips > 1) return nil;
        const BOOL isBc = (nm_v2_is_bc_format(fmt) != 0u);
        const uint32_t alignedW = isBc ? (uint32_t)desc.width : (((uint32_t)desc.width + 15u) & ~15u);
        const uint32_t bh = nm_v2_block_height(fmt);
        const uint32_t rawRows = ((uint32_t)desc.height + bh - 1u) / bh;
        const uint32_t alignedRows = isBc ? ((rawRows + 3u) & ~3u) : (uint32_t)nm_v2_linear_alloc_height(desc, sampleCount);
        pitch = nm_v2_required_linear_bytes_per_row_msaa(fmt, alignedW, (uint32_t)sampleCount);
        if (pitch == 0 || alignedRows == 0 || (uint64_t)alignedRows > (UINT64_MAX / (uint64_t)pitch)) return nil;
        const uint64_t rawSlice = (uint64_t)pitch * (uint64_t)alignedRows;
        if (slices > 1) {
            const uint64_t sliceStride = (rawSlice + 4095ULL) & ~4095ULL;
            if (sliceStride == 0 || sliceStride > UINT32_MAX || slices > (NSUInteger)(UINT64_MAX / sliceStride)) {
                return nil;
            }
            layerSizeBytes = (uint32_t)sliceStride;
            totalBytes = sliceStride * (uint64_t)slices;
            align = 4096ULL;
        } else {
            totalBytes = (rawSlice + 255ULL) & ~255ULL;
            align = 256ULL;
        }
    }

    uint64_t off = 0;
    if (![self _allocateOffset:&off size:totalBytes align:align
                explicitOffset:explicitOff hasExplicitOffset:hasExplicit]) {
        if (nm_v2_diag_sky_enabled()) {
            nm_v2_diag_logf("SKY-DIAG heap.newTex NIL (allocOffset) type=%lu fmt=%u %lux%lux%lu mips=%lu sz=%llu heapSz=%llu",
                            (unsigned long)desc.textureType, (unsigned)fmt,
                            (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.depth,
                            (unsigned long)mips, (unsigned long long)totalBytes, (unsigned long long)_res.size_bytes);
        }
        return nil;
    }
    NmV2ResourceInfo info{};
    if (nm_v2_resource_alloc_in_heap(
            dev, _res.token_id, _res.token_generation, _res.token_kind, _res.token_flags,
            NM_RES_TEXTURE_2D, off, totalBytes, (uint32_t)align, fmt, layout,
            (uint32_t)desc.width, (uint32_t)desc.height, pitch, &info) != NM_V2_OK) {
        [self _reclaimAliasableRangeOffset:off size:totalBytes];
        if (nm_v2_diag_sky_enabled()) {
            nm_v2_diag_logf("SKY-DIAG heap.newTex NIL (ffi_alloc_in_heap) type=%lu fmt=%u %lux%lux%lu mips=%lu off=%llu sz=%llu",
                            (unsigned long)desc.textureType, (unsigned)fmt,
                            (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.depth,
                            (unsigned long)mips, (unsigned long long)off, (unsigned long long)totalBytes);
        }
        return nil;
    }
    if (isDepthStencil && sampleCount > 1) {
        nm_v2_resource_set_sample_count(dev, info.token_id, (uint32_t)sampleCount);
    }

    NMV2Texture *tex = [[NMV2Texture alloc] init];
    tex->_device = _device;
    tex->_backendBox = _backendBox;
    tex->_res = info;
    tex->_desc = [desc copy];
    tex->_heap = self;
    tex->_heapOffset = (NSUInteger)off;
    tex->_heapAllocSize = totalBytes;
    tex->_bytesPerRow = pitch;
    tex->_bytesPerImage = layerSizeBytes ? (NSUInteger)layerSizeBytes : (NSUInteger)totalBytes;
    tex->_layerSizeBytes = layerSizeBytes;
    tex->_mipLayout = mipLayout;
    tex->_hasMipLayout = hasMip;
    tex->_nmPixelFormat = fmt;
    tex->_layout = layout;
    tex->_hwSampleCount = (uint32_t)sampleCount;
    nm_v2_init_swizzle_from_channels(desc.swizzle, tex->_swizzle);
    if (!isDepthStencil && (layout == NM_LAYOUT_UBWC_4 || layout == NM_LAYOUT_TILED_6_3)) {
        const BOOL sLogHeapUbwc = nm_v2_cfg()->log_fast_sync ? YES : NO;
        if (sLogHeapUbwc) {
            static std::atomic<uint64_t> g_heap_ubwc{0};
            static std::atomic<uint64_t> g_heap_tiled{0};
            const uint64_t u = (layout == NM_LAYOUT_UBWC_4)
                ? (g_heap_ubwc.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL)
                : g_heap_ubwc.load(std::memory_order_relaxed);
            const uint64_t t = (layout == NM_LAYOUT_TILED_6_3)
                ? (g_heap_tiled.fetch_add(1ULL, std::memory_order_relaxed) + 1ULL)
                : g_heap_tiled.load(std::memory_order_relaxed);
            const uint64_t tot = u + t;
            if (tot <= 25ULL || (tot % 50ULL) == 0ULL) {
                fprintf(stderr, "[NM-V2] HeapLayout: ubwc=%llu tiled=%llu last=%s %lux%lu fmt=%u usage=0x%lx\n",
                        (unsigned long long)u, (unsigned long long)t,
                        (layout == NM_LAYOUT_UBWC_4) ? "UBWC4" : "TILE63",
                        (unsigned long)desc.width, (unsigned long)desc.height,
                        (unsigned)fmt, (unsigned long)desc.usage);
            }
        }
    }
    return tex;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    return [self _newHeapTextureWithDescriptor:desc explicitOffset:0 hasExplicitOffset:NO];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset {
    return [self _newHeapTextureWithDescriptor:desc explicitOffset:offset hasExplicitOffset:YES];
}
- (uint64_t)_currentPurgeGen {
    return _purgeGen.load(std::memory_order_acquire);
}
- (BOOL)_tryPurgeVolatileAtNs:(uint64_t)nowNs
                        force:(BOOL)force
            outNextDeadlineNs:(uint64_t *)outNextDeadlineNs
                       outGen:(uint64_t *)outGen {
    if (outNextDeadlineNs) *outNextDeadlineNs = UINT64_MAX;
    if (outGen) *outGen = _purgeGen.load(std::memory_order_acquire);
    NmV2ResourceInfo cand{};
    uint64_t snapGen = 0ULL;
    BOOL shouldUntrack = NO;
    NMV2_LOCK(self) {
        snapGen = _purgeGen.load(std::memory_order_acquire);
        if (outGen) *outGen = snapGen;
        const BOOL emptyHeap = (_usedBytes == 0ULL && _res.token_id != 0 &&
                                _freeRanges.size() == 1u &&
                                _freeRanges[0].first == 0ULL &&
                                _freeRanges[0].second == _res.size_bytes);
        if (_backingPurged || !emptyHeap ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile) {
            shouldUntrack = YES;
        } else if (force || (nowNs >= _volatileSinceNs && (nowNs - _volatileSinceNs) >= kNMV2VolatileIdleTtlNs)) {
            cand = _res;
        } else if (outNextDeadlineNs) {
            *outNextDeadlineNs = (_volatileSinceNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (_volatileSinceNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
    }
    if (shouldUntrack || cand.token_id == 0) {
        return shouldUntrack;
    }
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    uint32_t reusable = 0u;
    if (!dev ||
        nm_v2_resource_try_retire_for_reuse(dev, cand.token_id, cand.token_generation,
                                            cand.token_kind, cand.token_flags, &reusable) != NM_V2_OK ||
        reusable == 0u) {
        if (outNextDeadlineNs) {
            *outNextDeadlineNs = (nowNs <= UINT64_MAX - kNMV2VolatileIdleTtlNs)
                ? (nowNs + kNMV2VolatileIdleTtlNs) : UINT64_MAX;
        }
        return NO;
    }
    NmV2ResourceInfo toDestroy{};
    NMV2_LOCK(self) {
        const uint64_t curGen = _purgeGen.load(std::memory_order_acquire);
        const BOOL emptyHeap = (_usedBytes == 0ULL && _res.token_id != 0 &&
                                _freeRanges.size() == 1u &&
                                _freeRanges[0].first == 0ULL &&
                                _freeRanges[0].second == _res.size_bytes);
        if (curGen != snapGen || _backingPurged || !emptyHeap ||
            nm_v2_effective_purge_state(_purgeableState, _backingPurged) != MTLPurgeableStateVolatile ||
            _res.token_id != cand.token_id || _res.token_generation != cand.token_generation) {
            if (outGen) *outGen = curGen;
            return NO;
        }
        _purgedAllocBytes = _res.size_bytes;
        toDestroy = _res;
        _res = NmV2ResourceInfo{};
        _freeRanges.clear();
        _backingPurged = YES;
        _purgeableState = MTLPurgeableStateEmpty;
        const uint64_t nextGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        if (outGen) *outGen = nextGen;
        shouldUntrack = YES;
    }
    if (toDestroy.token_id != 0 && dev) {
        nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                               toDestroy.token_kind, toDestroy.token_flags);
    }
    return shouldUntrack;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    NMV2DeviceState *st = nm_v2_state(_device);
    if (state == MTLPurgeableStateKeepCurrent) {
        NMV2_LOCK(self) {
            return nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        }
    }
    if (state == MTLPurgeableStateEmpty) {
        NmV2ResourceInfo toDestroy{};
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        uint64_t newGen = 0ULL;
        NMV2_LOCK(self) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            const BOOL emptyHeap = nm_v2_volatile_backing_purge_enabled_dev(_device) &&
                                   (_usedBytes == 0ULL && _res.token_id != 0 &&
                                    _freeRanges.size() == 1u &&
                                    _freeRanges[0].first == 0ULL &&
                                    _freeRanges[0].second == _res.size_bytes);
            if (emptyHeap) {
                _purgedAllocBytes = _res.size_bytes;
                toDestroy = _res;
                _res = NmV2ResourceInfo{};
                _freeRanges.clear();
                _backingPurged = YES;
                _purgeableState = MTLPurgeableStateEmpty;
            }
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        }
        if (st) [st _untrackVolatileResource:self expectedGen:newGen];
        if (toDestroy.token_id != 0) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            if (dev) {
                nm_v2_resource_destroy(dev, toDestroy.token_id, toDestroy.token_generation,
                                       toDestroy.token_kind, toDestroy.token_flags);
            }
        }
        return prev;
    }
    if (state == MTLPurgeableStateVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL track = NO;
        NMV2_LOCK(self) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            const BOOL emptyHeap = nm_v2_volatile_backing_purge_enabled_dev(_device) &&
                                   (_usedBytes == 0ULL && _res.token_id != 0 &&
                                    _freeRanges.size() == 1u &&
                                    _freeRanges[0].first == 0ULL &&
                                    _freeRanges[0].second == _res.size_bytes);
            if (!_backingPurged) {
                _purgeableState = MTLPurgeableStateVolatile;
                _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                if (emptyHeap) {
                    _volatileSinceNs = nm_v2_uptime_ns();
                    track = YES;
                }
            }
        }
        if (track && st) [st _trackVolatileResource:self];
        return prev;
    }
    if (state == MTLPurgeableStateNonVolatile) {
        MTLPurgeableState prev = MTLPurgeableStateNonVolatile;
        BOOL needRecreate = NO;
        uint64_t allocBytes = 0ULL;
        uint64_t newGen = 0ULL;
        NMV2_LOCK(self) {
            prev = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
            if (_backingPurged) {
                needRecreate = YES;
                allocBytes = _purgedAllocBytes ? _purgedAllocBytes : (((uint64_t)_desc.size + 4095ULL) & ~4095ULL);
            } else {
                _purgeableState = MTLPurgeableStateNonVolatile;
            }
            newGen = _purgeGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        }
        if (st) [st _untrackVolatileResource:self expectedGen:newGen];
        if (needRecreate) {
            NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
            int32_t rc = NM_V2_ERR_INVALID_ARG;
            BOOL restored = NO;
            if (dev && allocBytes > 0ULL) {
                NmV2ResourceInfo info{};
                const uint32_t dim = (uint32_t)std::min<uint64_t>(allocBytes, UINT32_MAX);
                rc = nm_v2_resource_alloc(dev, NM_RES_HEAP, allocBytes, 4096, NM_FMT_NONE,
                                          dim, 1u, dim, 0, &info);
                if (rc != NM_V2_OK && st) {
                    [st _reclaimGpuMemoryForAllocFailure];
                    info = NmV2ResourceInfo{};
                    rc = nm_v2_resource_alloc(dev, NM_RES_HEAP, allocBytes, 4096, NM_FMT_NONE,
                                              dim, 1u, dim, 0, &info);
                }
                if (rc == NM_V2_OK && info.token_id != 0) {
                    NmV2ResourceInfo stale{};
                    NMV2_LOCK(self) {
                        if (_backingPurged) {
                            _res = info;
                            _freeRanges.clear();
                            _freeRanges.push_back({0ULL, info.size_bytes});
                            _usedBytes = 0ULL;
                            _backingPurged = NO;
                            _purgeableState = MTLPurgeableStateNonVolatile;
                            _purgeGen.fetch_add(1u, std::memory_order_acq_rel);
                            restored = YES;
                        } else {
                            stale = info;
                            restored = YES;
                        }
                    }
                    if (stale.token_id != 0) {
                        nm_v2_resource_destroy(dev, stale.token_id, stale.token_generation,
                                               stale.token_kind, stale.token_flags);
                    }
                }
            }
            if (!restored) {
                nm_v2_oslog_err("NMV2Heap setPurgeableState:NonVolatile restore failed rc=%d bytes=%llu (staying Empty)",
                                rc, (unsigned long long)allocBytes);
            }
            return MTLPurgeableStateEmpty;
        }
        return prev;
    }
    return state;
}
- (BOOL)isPurgeable {
    NMV2_LOCK(self) {
        const MTLPurgeableState st = nm_v2_effective_purge_state(_purgeableState, _backingPurged);
        return (st == MTLPurgeableStateVolatile || st == MTLPurgeableStateEmpty);
    }
}
- (void)dealloc {
    NmV2Device *dev = nm_v2_dev_ptr(_device, _backendBox);
    if (dev && _res.token_id != 0) {
        if (NMV2DeviceState *drainSt = nm_v2_state(_device)) {
            nm_v2_device_drain_pending_submits_for_purge(drainSt);
        }
        nm_v2_resource_destroy(dev, _res.token_id, _res.token_generation,
                               _res.token_kind, _res.token_flags);
    }
}
// No ray tracing (supportsRaytracing == NO): heaps hand out no acceleration structures.
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size {
    (void)size;
    return nil;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor {
    (void)descriptor;
    return nil;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size offset:(NSUInteger)offset {
    (void)size; (void)offset;
    return nil;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)descriptor
                                                                offset:(NSUInteger)offset {
    (void)descriptor; (void)offset;
    return nil;
}
@end
@implementation NMV2ResidencySet
+ (const char *)nmV2ReferenceIOGPUClassName { return "IOGPUMetalResidencySet"; }
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _pending = [[NSMutableOrderedSet alloc] init];
    _committed = @[];
    return self;
}
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
// Sum of the allocations as of the last -commit (Metal semantics).
- (uint64_t)allocatedSize {
    NMV2_LOCK(self) {
        return _allocatedSize;
    }
}
- (void)requestResidency {
    NMV2_LOCK(self) {
        _resident = YES;
    }
}
- (void)endResidency {
    NMV2_LOCK(self) {
        _resident = NO;
    }
}
- (void)addAllocation:(id<MTLAllocation>)allocation {
    if (!allocation) return;
    NMV2_LOCK(self) {
        if (!_pending) _pending = [[NSMutableOrderedSet alloc] init];
        [_pending addObject:allocation];
    }
}
- (void)addAllocations:(const id<MTLAllocation> _Nonnull[_Nonnull])allocations
                 count:(NSUInteger)count {
    if (!allocations || count == 0) return;
    NMV2_LOCK(self) {
        if (!_pending) _pending = [[NSMutableOrderedSet alloc] initWithCapacity:count];
        for (NSUInteger i = 0; i < count; ++i) {
            if (allocations[i]) [_pending addObject:allocations[i]];
        }
    }
}
- (void)removeAllocation:(id<MTLAllocation>)allocation {
    if (!allocation) return;
    NMV2_LOCK(self) {
        [_pending removeObject:allocation];
    }
}
- (void)removeAllocations:(const id<MTLAllocation> _Nonnull[_Nonnull])allocations
                    count:(NSUInteger)count {
    if (!allocations || count == 0) return;
    NMV2_LOCK(self) {
        for (NSUInteger i = 0; i < count; ++i) {
            if (allocations[i]) [_pending removeObject:allocations[i]];
        }
    }
}
- (void)removeAllAllocations {
    NMV2_LOCK(self) {
        [_pending removeAllObjects];
    }
}
- (BOOL)containsAllocation:(id<MTLAllocation>)anAllocation {
    if (!anAllocation) return NO;
    NMV2_LOCK(self) {
        return [_pending containsObject:anAllocation];
    }
}
- (NSArray<id<MTLAllocation>> *)allAllocations {
    NMV2_LOCK(self) {
        return _pending ? [_pending.array copy] : @[];
    }
}
- (NSUInteger)allocationCount {
    NMV2_LOCK(self) {
        return _pending ? _pending.count : 0;
    }
}
- (void)commit {
    NMV2_LOCK(self) {
        _committed = _pending ? [_pending.array copy] : @[];
        uint64_t total = 0;
        for (id<MTLAllocation> a in _committed) {
            if ([a respondsToSelector:@selector(allocatedSize)]) {
                total += (uint64_t)[a allocatedSize];
            } else if ([a isKindOfClass:[NMV2Heap class]]) {
                total += ((NMV2Heap *)a)->_res.size_bytes;
            }
        }
        _allocatedSize = total;
    }
}
- (NSArray<id<MTLAllocation>> *)_snapshotAllocations {
    NMV2_LOCK(self) {
        if (_committed) return _committed;
        return _pending ? [_pending.array copy] : @[];
    }
}
@end

#pragma clang diagnostic pop
