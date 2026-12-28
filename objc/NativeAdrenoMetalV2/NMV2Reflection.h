// SPDX-License-Identifier: MIT
// NMV2Reflection.h — Pipeline/function reflection, stitch graph metadata, and AIRR parser.

#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <string>
#include <vector>

#include "NMV2Config.h"

struct NMV2FlatStitchArg {
    uint32_t isInput;
    uint32_t index;
};

struct NMV2FlatStitchNode {
    std::string calleeName;
    std::vector<NMV2FlatStitchArg> args;
};

@class NMV2Function;
@class NMV2Library;

@interface NMV2StitchGraphData : NSObject {
@public
    NSString *_symbolName;
    std::vector<NMV2FlatStitchNode> _nodes;
    uint32_t _outputNodeIndex;
    NSArray<NMV2Function *> *_functions;
}
@end

@interface NMV2FunctionConstant : MTLFunctionConstant {
@public
    NSString *_name;
    MTLDataType _type;
    NSUInteger _index;
    BOOL _required;
}
@end

// Pipeline / function reflection objects (MTLRenderPipelineReflection, MTLComputePipelineReflection,
// -[MTLFunction reflectionWithOptions:]). They are filled from the function's AIR argument metadata
// (nm_air_metallib_inspect_reflection), which every vertex / fragment / kernel function carries.
// -[NMV2Function arguments] / -returnType keep using the metallib's AIRR reflection (stitchable and
// CoreImage CIKernel functions, see nm_v2_parse_airr_function_reflection), which CoreImage reads.
@class NMV2StructType, NMV2ArrayType, NMV2PointerType, NMV2TextureReferenceType;

@interface NMV2TextureReferenceType : MTLTextureReferenceType {
@public
    MTLDataType _textureDataType;
    MTLTextureType _textureType;
    MTLBindingAccess _access;
    BOOL _isDepthTexture;
}
@end

@interface NMV2PointerType : MTLPointerType {
@public
    MTLDataType _elementType;
    MTLBindingAccess _access;
    NSUInteger _alignment;
    NSUInteger _dataSize;
    BOOL _elementIsArgumentBuffer;
    NMV2StructType *_elementStructType;
    NMV2ArrayType *_elementArrayType;
}
@end

@interface NMV2ArrayType : MTLArrayType {
@public
    MTLDataType _elementType;
    NSUInteger _arrayLength;
    NSUInteger _stride;
    NSUInteger _argumentIndexStride;
    NMV2StructType *_elementStructType;
    NMV2ArrayType *_elementArrayType;
    NMV2PointerType *_elementPointerType;
    NMV2TextureReferenceType *_elementTextureReferenceType;
}
@end

@interface NMV2StructMember : MTLStructMember {
@public
    NSString *_name;
    NSUInteger _offset;
    MTLDataType _dataType;
    NSUInteger _argumentIndex;
    BOOL _hasArgumentIndex;
    NMV2StructType *_structType;
    NMV2ArrayType *_arrayType;
    NMV2PointerType *_pointerType;
    NMV2TextureReferenceType *_textureReferenceType;
}
@end

@interface NMV2StructType : MTLStructType {
@public
    NSArray<NMV2StructMember *> *_members;
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// MTLArgument.type is MTLArgumentType, MTLBinding.type is MTLBindingType; both are NSUInteger enums with
// the same values for the binding kinds reported here.
#pragma clang diagnostic ignored "-Wmismatched-return-types"
@interface NMV2Argument : MTLArgument <MTLBinding, MTLBufferBinding, MTLTextureBinding, MTLThreadgroupBinding> {
@public
    NSString *_name;
    MTLArgumentType _type;
    MTLBindingAccess _access;
    NSUInteger _index;
    BOOL _active;
    NSUInteger _arrayLength;
    NSUInteger _bufferAlignment;
    NSUInteger _bufferDataSize;
    MTLDataType _bufferDataType;
    NMV2StructType *_bufferStructType;
    NMV2PointerType *_bufferPointerType;
    NSUInteger _threadgroupMemoryAlignment;
    NSUInteger _threadgroupMemoryDataSize;
    MTLTextureType _textureType;
    MTLDataType _textureDataType;
    BOOL _isDepthTexture;
}
@end
#pragma clang diagnostic pop

@interface NMV2RenderPipelineReflection : MTLRenderPipelineReflection {
@public
    NSArray<NMV2Argument *> *_vertexArguments;
    NSArray<NMV2Argument *> *_fragmentArguments;
    NSData *_vertexPluginReturnData;
    NSData *_fragmentPluginReturnData;
}
@end

@interface NMV2ComputePipelineReflection : MTLComputePipelineReflection {
@public
    NSArray<NMV2Argument *> *_arguments;
    NSData *_pluginReturnData;
}
@end

@interface NMV2FunctionReflection : MTLFunctionReflection {
@public
    NSArray<NMV2Argument *> *_bindings;
}
@end

@interface NSObject (NMV2MetalReflectionSPI)
- (instancetype)initWithDataType:(NSUInteger)dataType;
- (instancetype)initWithMembers:(const void *)members count:(NSUInteger)count typeName:(NSString *)typeName;
- (instancetype)initWithName:(NSString *)name type:(NSUInteger)type access:(NSUInteger)access index:(NSUInteger)index active:(BOOL)active arrayLength:(NSUInteger)arrayLength typeDescription:(id)typeDescription;
@end

#ifdef __cplusplus
extern "C" {
#endif

// Parse AIRR FlatBuffer reflection for stitchable/visible/CIKernel functions (CoreImage CIKernel SPI).
NMV2_PRIVATE void nm_v2_parse_airr_function_reflection(
    NSData *metallib,
    NSString *funcName,
    NSArray *__autoreleasing *outArgs,
    id __autoreleasing *outRet);

#ifdef __cplusplus
}
#endif
