#ifndef NMV2_INDIRECT_COMMAND_BUFFER_H_DECLS
#define NMV2_INDIRECT_COMMAND_BUFFER_H_DECLS
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
// SPDX-License-Identifier: MIT
#include <map>

#pragma clang diagnostic push
#pragma clang diagnostic warning "-Wprotocol"
#pragma clang diagnostic warning "-Wobjc-protocol-property-synthesis"

// ARC owns the captured PSOs and buffers. Snapshot before entering an encoder:
// deferred replay must survive a subsequent CPU reset of the same slot.
using NMV2ICBCall = void (^)(id);
struct NMV2ICBRecord {
    std::map<NSUInteger, NMV2ICBCall> bindings;
    NMV2ICBCall pipeline = nil;
    NMV2ICBCall run = nil;
    bool barrier = false;
    bool inheritPipeline = false;
    bool inheritBuffers = false;

    void encode(id encoder) const {
        if (pipeline) pipeline(encoder);
        for (const auto &binding : bindings) binding.second(encoder);
        run(encoder);
    }
};

@interface NMV2IndirectCommand : NMV2Object {
@public
    MTLIndirectCommandBufferDescriptor *_desc;
    NMV2Lock _lock;
    NMV2ICBRecord _record;
}
- (void)reset;
- (void)setBarrier;
- (void)clearBarrier;
@end
@interface NMV2IndirectRenderCommand : NMV2IndirectCommand <MTLIndirectRenderCommand>
@end
@interface NMV2IndirectComputeCommand : NMV2IndirectCommand <MTLIndirectComputeCommand>
@end
@interface NMV2IndirectCommandBuffer : NMV2Object <MTLIndirectCommandBuffer> {
@public
    NMV2Lock _lock;
    id<MTLDevice> _device;
    MTLResourceOptions _options;
    NSUInteger _count;
    MTLIndirectCommandBufferDescriptor *_desc;
    BOOL _compute;
    std::map<NSUInteger, NMV2IndirectCommand *> _commands;
}
@property(atomic, copy) NSString *label;
@end

using NMV2ICBRange = std::vector<NMV2ICBRecord>;

NMV2_PRIVATE NMV2IndirectCommandBuffer *nm_v2_icb(id<MTLDevice> device,
                                                  MTLIndirectCommandBufferDescriptor *desc,
                                                  NSUInteger maxCommandCount,
                                                  MTLResourceOptions options);
NMV2_PRIVATE NMV2ICBRange nm_v2_icb_snapshot(id<MTLIndirectCommandBuffer> object, NSRange range, BOOL compute);
NMV2_PRIVATE void nm_v2_icb_render(NMV2RenderCommandEncoder *e, const NMV2ICBRange &commands);
NMV2_PRIVATE void nm_v2_icb_compute(NMV2ComputeCommandEncoder *e, const NMV2ICBRange &commands);
#pragma clang diagnostic pop
#endif // NMV2_INDIRECT_COMMAND_BUFFER_H_DECLS

#ifdef NMV2_ICB_IMPLEMENTATION

@implementation NMV2IndirectCommand
- (void)reset { NMV2_LOCK(self) { _record = {}; } }
- (void)setBarrier { NMV2_LOCK(self) { _record.barrier = true; } }
- (void)clearBarrier { NMV2_LOCK(self) { _record.barrier = false; } }
@end
@implementation NMV2IndirectRenderCommand
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state {
    if (_desc.inheritPipelineState) return;
    NMV2_LOCK(self) {
        _record.pipeline = ^(id e) { [(NMV2RenderCommandEncoder *)e setRenderPipelineState:state]; };
    }
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self setVertexBuffer:buffer offset:offset attributeStride:MTLAttributeStrideStatic atIndex:index];
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
        attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    if (_desc.inheritBuffers || index >= _desc.maxVertexBufferBindCount || index >= kNMV2MaxComputeBufferSlots) return;

    NMV2_LOCK(self) {
        _record.bindings[index] = ^(id e) {
            [(NMV2RenderCommandEncoder *)e setVertexBuffer:buffer offset:offset attributeStride:stride atIndex:index];
        };
    }
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self setFragmentBuffer:buffer offset:offset attributeStride:MTLAttributeStrideStatic atIndex:index];
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
        attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    if (_desc.inheritBuffers || index >= _desc.maxFragmentBufferBindCount || index >= kNMV2MaxComputeBufferSlots) return;
    (void)stride; // Fragment bindings have no vertex fetch layout.
    NMV2_LOCK(self) {
        _record.bindings[kNMV2MaxComputeBufferSlots + index] = ^(id e) {
            [(NMV2RenderCommandEncoder *)e setFragmentBuffer:buffer offset:offset atIndex:index];
        };
    }
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
         instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)base {
    if (!(_desc.commandTypes & MTLIndirectCommandTypeDraw)) return;
    NMV2_LOCK(self) {
        _record.run = ^(id e) {
            [(NMV2RenderCommandEncoder *)e drawPrimitives:type vertexStart:start vertexCount:count
                                           instanceCount:instances baseInstance:base];
        };
    }
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                 indexBuffer:(id<MTLBuffer>)buffer indexBufferOffset:(NSUInteger)offset
               instanceCount:(NSUInteger)instances baseVertex:(NSInteger)vertex baseInstance:(NSUInteger)base {
    if (!(_desc.commandTypes & MTLIndirectCommandTypeDrawIndexed)) return;
    NMV2_LOCK(self) {
        _record.run = ^(id e) {
            [(NMV2RenderCommandEncoder *)e drawIndexedPrimitives:type indexCount:count indexType:format
                 indexBuffer:buffer indexBufferOffset:offset instanceCount:instances baseVertex:vertex baseInstance:base];
        };
    }
}
- (void)drawPatches:(NSUInteger)drawPatches
        patchStart:(NSUInteger)patchStart
        patchCount:(NSUInteger)patchCount
        patchIndexBuffer:(id <MTLBuffer>)patchIndexBuffer
        patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
        instanceCount:(NSUInteger)instanceCount
        baseInstance:(NSUInteger)baseInstance
        tessellationFactorBuffer:(id <MTLBuffer>)tessellationFactorBuffer
        tessellationFactorBufferOffset:(NSUInteger)tessellationFactorBufferOffset
        tessellationFactorBufferInstanceStride:(NSUInteger)tessellationFactorBufferInstanceStride {
    (void)drawPatches;
    (void)patchStart;
    (void)patchCount;
    (void)patchIndexBuffer;
    (void)patchIndexBufferOffset;
    (void)instanceCount;
    (void)baseInstance;
    (void)tessellationFactorBuffer;
    (void)tessellationFactorBufferOffset;
    (void)tessellationFactorBufferInstanceStride;
    NSLog(@"Indirect commands do not support drawPatches");
}
- (void)drawIndexedPatches:(NSUInteger)drawIndexedPatches
        patchStart:(NSUInteger)patchStart
        patchCount:(NSUInteger)patchCount
        patchIndexBuffer:(id <MTLBuffer>)patchIndexBuffer
        patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
        controlPointIndexBuffer:(id <MTLBuffer>)controlPointIndexBuffer
        controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset
        instanceCount:(NSUInteger)instanceCount
        baseInstance:(NSUInteger)baseInstance
        tessellationFactorBuffer:(id <MTLBuffer>)tessellationFactorBuffer
        tessellationFactorBufferOffset:(NSUInteger)tessellationFactorBufferOffset
        tessellationFactorBufferInstanceStride:(NSUInteger)tessellationFactorBufferInstanceStride {
    (void)drawIndexedPatches;
    (void)patchStart;
    (void)patchCount;
    (void)patchIndexBuffer;
    (void)patchIndexBufferOffset;
    (void)controlPointIndexBuffer;
    (void)controlPointIndexBufferOffset;
    (void)instanceCount;
    (void)baseInstance;
    (void)tessellationFactorBuffer;
    (void)tessellationFactorBufferOffset;
    (void)tessellationFactorBufferInstanceStride;
    NSLog(@"Indirect commands do not support drawIndexedPatches");
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)setObjectThreadgroupMemoryLength
        atIndex:(NSUInteger)atIndex {
    (void)setObjectThreadgroupMemoryLength;
    (void)atIndex;
    NSLog(@"Indirect commands do not support setObjectThreadgroupMemoryLength");
}
- (void)setObjectBuffer:(id <MTLBuffer>)setObjectBuffer
        offset:(NSUInteger)offset
        atIndex:(NSUInteger)atIndex {
    (void)setObjectBuffer;
    (void)offset;
    (void)atIndex;
    NSLog(@"Indirect commands do not support setObjectBuffer");
}
- (void)setMeshBuffer:(id <MTLBuffer>)setMeshBuffer
        offset:(NSUInteger)offset
        atIndex:(NSUInteger)atIndex {
    (void)setMeshBuffer;
    (void)offset;
    (void)atIndex;
    NSLog(@"Indirect commands do not support setMeshBuffer");
}
- (void)drawMeshThreadgroups:(MTLSize)drawMeshThreadgroups
        threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup
        threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    (void)drawMeshThreadgroups;
    (void)threadsPerObjectThreadgroup;
    (void)threadsPerMeshThreadgroup;
    NSLog(@"Indirect commands do not support drawMeshThreadgroups");
}
- (void)drawMeshThreads:(MTLSize)drawMeshThreads
        threadsPerObjectThreadgroup:(MTLSize)threadsPerObjectThreadgroup
        threadsPerMeshThreadgroup:(MTLSize)threadsPerMeshThreadgroup {
    (void)drawMeshThreads;
    (void)threadsPerObjectThreadgroup;
    (void)threadsPerMeshThreadgroup;
    NSLog(@"Indirect commands do not support drawMeshThreads");
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)setDepthStencilState {
    (void)setDepthStencilState;
    NSLog(@"Indirect commands do not support setDepthStencilState");
}
- (void)setDepthBias:(float)setDepthBias
        slopeScale:(float)slopeScale
        clamp:(float)clamp {
    (void)setDepthBias;
    (void)slopeScale;
    (void)clamp;
    NSLog(@"Indirect commands do not support setDepthBias");
}
- (void)setDepthClipMode:(MTLDepthClipMode)setDepthClipMode {
    (void)setDepthClipMode;
    NSLog(@"Indirect commands do not support setDepthClipMode");
}
- (void)setCullMode:(MTLCullMode)setCullMode {
    (void)setCullMode;
    NSLog(@"Indirect commands do not support setCullMode");
}
- (void)setFrontFacingWinding:(MTLWinding)setFrontFacingWinding {
    (void)setFrontFacingWinding;
    NSLog(@"Indirect commands do not support setFrontFacingWinding");
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)setTriangleFillMode {
    (void)setTriangleFillMode;
    NSLog(@"Indirect commands do not support setTriangleFillMode");
}
@end
@implementation NMV2IndirectComputeCommand
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
    if (_desc.inheritPipelineState) return;
    NMV2_LOCK(self) {
        _record.pipeline = ^(id e) { [(NMV2ComputeCommandEncoder *)e setComputePipelineState:state]; };
    }
}
- (void)setKernelBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self setKernelBuffer:buffer offset:offset attributeStride:MTLAttributeStrideStatic atIndex:index];
}
- (void)setKernelBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
        attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index {
    if (_desc.inheritBuffers || index >= _desc.maxKernelBufferBindCount || index >= kNMV2MaxComputeBufferSlots) return;

    NMV2_LOCK(self) {
        _record.bindings[index] = ^(id e) {
            [(NMV2ComputeCommandEncoder *)e setBuffer:buffer offset:offset attributeStride:stride atIndex:index];
        };
    }
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    if (index >= kNMV2MaxComputeBufferSlots) return;
    NMV2_LOCK(self) {
        _record.bindings[kNMV2MaxComputeBufferSlots + index] = ^(id e) {
            [(NMV2ComputeCommandEncoder *)e setThreadgroupMemoryLength:length atIndex:index];
        };
    }
}
- (void)setStageInRegion:(MTLRegion)region {
    NMV2_LOCK(self) {
        _record.bindings[2 * kNMV2MaxComputeBufferSlots] = ^(id e) {
            [(NMV2ComputeCommandEncoder *)e setStageInRegion:region];
        };
    }
}
- (void)concurrentDispatchThreadgroups:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads {
    if (!(_desc.commandTypes & MTLIndirectCommandTypeConcurrentDispatch)) return;
    NMV2_LOCK(self) {
        _record.run = ^(id e) {
            [(NMV2ComputeCommandEncoder *)e dispatchThreadgroups:grid threadsPerThreadgroup:threads];
        };
    }
}
- (void)concurrentDispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads {
    if (!(_desc.commandTypes & MTLIndirectCommandTypeConcurrentDispatchThreads)) return;
    NMV2_LOCK(self) {
        _record.run = ^(id e) {
            [(NMV2ComputeCommandEncoder *)e dispatchThreads:grid threadsPerThreadgroup:threads];
        };
    }
}
- (void)setImageblockWidth:(NSUInteger)setImageblockWidth
        height:(NSUInteger)height {
    (void)setImageblockWidth;
    (void)height;
    NSLog(@"Indirect commands do not support setImageblockWidth");
}
@end
@implementation NMV2IndirectCommandBuffer
- (NSUInteger)size { return _count; }
- (id<MTLDevice>)device { return _device; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode {
    return MTLStorageMode((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift);
}
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheMode(_options & MTLResourceCPUCacheModeMask); }
- (MTLHazardTrackingMode)hazardTrackingMode {
    auto mode = MTLHazardTrackingMode((_options & MTLResourceHazardTrackingModeMask) >> MTLResourceHazardTrackingModeShift);
    return mode == MTLHazardTrackingModeDefault ? MTLHazardTrackingModeUntracked : mode;
}
- (NSUInteger)allocatedSize { return 0; } // No GPU allocation.
// CPU records have no GPU-visible header or argument-buffer address.
- (MTLResourceID)gpuResourceID { return {}; }
- (uint64_t)gpuHandle { return 0; }
- (uint64_t)uniqueIdentifier { return _globalTraceObjectID; }
- (void)getHeader:(void **)header headerSize:(NSUInteger *)size {
    if (header) *header = nullptr;
    if (size) *size = 0;
}
- (BOOL)isComplete { return YES; }
- (BOOL)isWriteComplete { return YES; }
- (void)waitUntilComplete {}
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    (void)state;
    return MTLPurgeableStateNonVolatile;
}
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token {
    (void)token;
    return KERN_NOT_SUPPORTED;
}
- (NMV2IndirectCommand *)commandAtIndex:(NSUInteger)index {
    if (index >= _count) return nil;
    NMV2UnfairGuard guard(&_lock);
    auto &command = _commands[index];
    if (!command) {
        command = _compute ? [NMV2IndirectComputeCommand new] : [NMV2IndirectRenderCommand new];
        command->_desc = _desc;
    }
    return command;
}
- (id<MTLIndirectRenderCommand>)indirectRenderCommandAtIndex:(NSUInteger)index {
    return _compute ? nil : (NMV2IndirectRenderCommand *)[self commandAtIndex:index];
}
- (id<MTLIndirectComputeCommand>)indirectComputeCommandAtIndex:(NSUInteger)index {
    return _compute ? (NMV2IndirectComputeCommand *)[self commandAtIndex:index] : nil;
}
- (void)resetWithRange:(NSRange)range {
    if (range.location > _count || range.length > _count - range.location) return;
    NMV2UnfairGuard guard(&_lock);
    for (auto it = _commands.lower_bound(range.location); it != _commands.end() && it->first < NSMaxRange(range); ++it)
        [it->second reset];
}
@end
NMV2_PRIVATE NMV2IndirectCommandBuffer *nm_v2_icb(id<MTLDevice> device, MTLIndirectCommandBufferDescriptor *desc,
                                           NSUInteger count, MTLResourceOptions options) {
    constexpr auto draws = MTLIndirectCommandTypeDraw | MTLIndirectCommandTypeDrawIndexed;
    constexpr auto dispatches = MTLIndirectCommandTypeConcurrentDispatch | MTLIndirectCommandTypeConcurrentDispatchThreads;
    auto types = desc.commandTypes;
    if (!count || !types || (types & ~(draws | dispatches)) || ((types & draws) && (types & dispatches))) return nil;
    auto buffer = [NMV2IndirectCommandBuffer new];
    buffer->_device = device;
    buffer->_desc = [desc copy];
    buffer->_options = options;
    buffer->_count = count;
    buffer->_compute = (types & dispatches) != 0;
    return buffer;
}


NMV2_PRIVATE NMV2ICBRange nm_v2_icb_snapshot(id<MTLIndirectCommandBuffer> object, NSRange range, BOOL compute) {
    NMV2ICBRange result;
    if (![object isKindOfClass:[NMV2IndirectCommandBuffer class]]) return result;
    auto buffer = (NMV2IndirectCommandBuffer *)object;
    if (buffer->_compute != compute || range.location > buffer->_count ||
        range.length > buffer->_count - range.location) return result;
    NMV2UnfairGuard guard(&buffer->_lock);
    auto &slots = buffer->_commands;
    for (auto it = slots.lower_bound(range.location); it != slots.end() && it->first < NSMaxRange(range); ++it) {
        NMV2IndirectCommand *command = it->second;
        NMV2_LOCK(command) {
            const auto &record = command->_record;
            if (!record.run && !record.barrier) continue;
            result.push_back(record);
            result.back().inheritBuffers = buffer->_desc.inheritBuffers;
            result.back().inheritPipeline = buffer->_desc.inheritPipelineState;
        }
    }
    return result;
}

// Restore logical bindings, but invalidate emitted state: the GPU still sees
// the last indirect draw/dispatch, even when the caller reuses its old PSO.
NMV2_PRIVATE void nm_v2_icb_render(NMV2RenderCommandEncoder *e, const NMV2ICBRange &commands) {
    if (e->_ended || !e->_slots) return;
    for (const auto &r : commands) {
        if (r.barrier)
            [e memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures
                          afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageVertex];
        if (!r.run || (r.inheritPipeline ? !e->_pipeline : !r.pipeline)) continue;
        auto pipeline = e->_pipeline;
        auto requested = e->_requestedPipeline;
        auto xr = e->_xrFragmentSlots;
        auto vs = e->_vsBufMask, fs = e->_fsBufMask, strides = e->_vsStrideMask;
        auto saved = *e->_slots;
        if (!r.inheritBuffers) {
            auto &slots = *e->_slots;
            for (unsigned i = 0; i < kNMV2MaxComputeBufferSlots; ++i) {
                slots.vertexBuffers[i] = slots.fragmentBuffers[i] = nil;
                slots.vertexTransientBuffers[i] = slots.fragmentTransientBuffers[i] = nil;
                slots.vertexOffsets[i] = slots.fragmentOffsets[i] = 0;
                slots.vertexSizes[i] = slots.fragmentSizes[i] = 0;
                slots.vertexAttributeStrides[i] = 0;
            }
            e->_vsBufMask = e->_fsBufMask = e->_vsStrideMask = 0;
            e->_vertexBuffersDirty = e->_vsBindlessDirty = e->_fsBindlessDirty = YES;
        }
        r.encode(e);
        *e->_slots = saved;
        e->_pipeline = pipeline;
        e->_requestedPipeline = requested;
        e->_xrFragmentSlots = xr;
        e->_vsBufMask = vs;
        e->_fsBufMask = fs;
        e->_vsStrideMask = strides;
        e->_vsDirtyBufMask = e->_fsDirtyBufMask = UINT32_MAX;
        e->_pipelineStateDirty = e->_viewportScissorDirty = e->_depthBiasDirty = YES;
        e->_vertexBuffersDirty = e->_vsBindlessDirty = e->_fsBindlessDirty = YES;
    }
}

NMV2_PRIVATE void nm_v2_icb_compute(NMV2ComputeCommandEncoder *e, const NMV2ICBRange &commands) {
    for (const auto &r : commands) {
        if (r.barrier) [e memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
        if (!r.run || (r.inheritPipeline ? !e->_pipeline : !r.pipeline)) continue;
        auto pipeline = e->_pipeline;
        auto region = e->_stageInRegion;
        auto hasRegion = e->_hasStageInRegion;
        auto mask = e->_csBufMask;
        struct Slot {
            __unsafe_unretained NMV2Buffer *buffer;
            __unsafe_unretained NMV2TransientBO *transient;
            NSData *bytes;
            uint64_t offset, size, length;
        } saved[kNMV2MaxComputeBufferSlots];
        for (unsigned i = 0; i < kNMV2MaxComputeBufferSlots; ++i) {
            saved[i] = {e->_boundBuffers[i], e->_boundTransientBuffers[i], e->_boundInlineBytes[i],
                        e->_boundOffsets[i], e->_boundSizes[i], e->_threadgroupMemLengths[i]};
            e->_threadgroupMemLengths[i] = 0;
            if (!r.inheritBuffers) {
                e->_boundBuffers[i] = nil;
                e->_boundTransientBuffers[i] = nil;
                e->_boundInlineBytes[i] = nil;
                e->_boundOffsets[i] = e->_boundSizes[i] = 0;
            }
        }
        if (!r.inheritBuffers) e->_csBufMask = 0;
        e->_hasStageInRegion = NO;
        e->_stageInRegion = {};
        e->_computePipelineDirty = e->_csBindlessDirty = YES;
        e->_hasLastDpWords = NO;
        r.encode(e);
        for (unsigned i = 0; i < kNMV2MaxComputeBufferSlots; ++i) {
            e->_boundBuffers[i] = saved[i].buffer;
            e->_boundTransientBuffers[i] = saved[i].transient;
            e->_boundInlineBytes[i] = saved[i].bytes;
            e->_boundOffsets[i] = saved[i].offset;
            e->_boundSizes[i] = saved[i].size;
            e->_threadgroupMemLengths[i] = saved[i].length;
        }
        e->_pipeline = pipeline;
        e->_stageInRegion = region;
        e->_hasStageInRegion = hasRegion;
        e->_csBufMask = mask;
        e->_csDirtyBufMask = UINT32_MAX;
        e->_computePipelineDirty = e->_csBindlessDirty = YES;
        e->_hasLastDpWords = NO;
    }
}

#pragma clang diagnostic pop
#endif // NMV2_ICB_IMPLEMENTATION
