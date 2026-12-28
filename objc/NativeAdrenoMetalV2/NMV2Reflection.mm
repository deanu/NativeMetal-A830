// SPDX-License-Identifier: MIT
// NMV2Reflection.mm — Pipeline/function reflection classes & AIRR FlatBuffer reflection parser.

#import "NMV2Reflection.h"

#include <string.h>

@implementation NMV2StitchGraphData
@end

@implementation NMV2FunctionConstant
- (NSString *)name { return _name; }
- (MTLDataType)type { return _type; }
- (NSUInteger)index { return _index; }
- (BOOL)required { return _required; }
- (BOOL)isRequired { return _required; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<NMV2FunctionConstant: name=%@ index=%lu type=%lu required=%d>",
                                      _name ?: @"", (unsigned long)_index, (unsigned long)_type, (int)_required];
}
@end

@implementation NMV2TextureReferenceType
- (MTLDataType)dataType { return MTLDataTypeTexture; }
- (MTLDataType)textureDataType { return _textureDataType; }
- (MTLTextureType)textureType { return _textureType; }
- (MTLBindingAccess)access { return _access; }
- (BOOL)isDepthTexture { return _isDepthTexture; }
@end

@implementation NMV2PointerType
- (MTLDataType)dataType { return MTLDataTypePointer; }
- (MTLDataType)elementType { return _elementType; }
- (MTLBindingAccess)access { return _access; }
- (NSUInteger)alignment { return _alignment; }
- (NSUInteger)dataSize { return _dataSize; }
- (BOOL)elementIsArgumentBuffer { return _elementIsArgumentBuffer; }
- (MTLStructType *)elementStructType { return (MTLStructType *)_elementStructType; }
- (MTLArrayType *)elementArrayType { return (MTLArrayType *)_elementArrayType; }
@end

@implementation NMV2ArrayType
- (MTLDataType)dataType { return MTLDataTypeArray; }
- (MTLDataType)elementType { return _elementType; }
- (NSUInteger)arrayLength { return _arrayLength; }
- (NSUInteger)stride { return _stride; }
- (NSUInteger)argumentIndexStride { return _argumentIndexStride; }
- (MTLStructType *)elementStructType { return (MTLStructType *)_elementStructType; }
- (MTLArrayType *)elementArrayType { return (MTLArrayType *)_elementArrayType; }
- (MTLPointerType *)elementPointerType { return (MTLPointerType *)_elementPointerType; }
- (MTLTextureReferenceType *)elementTextureReferenceType {
    return (MTLTextureReferenceType *)_elementTextureReferenceType;
}
@end

@implementation NMV2StructMember
- (NSString *)name { return _name ?: @""; }
- (NSUInteger)offset { return _offset; }
- (MTLDataType)dataType { return _dataType; }
- (NSUInteger)argumentIndex { return _argumentIndex; }
- (MTLStructType *)structType { return (MTLStructType *)_structType; }
- (MTLArrayType *)arrayType { return (MTLArrayType *)_arrayType; }
- (MTLPointerType *)pointerType { return (MTLPointerType *)_pointerType; }
- (MTLTextureReferenceType *)textureReferenceType { return (MTLTextureReferenceType *)_textureReferenceType; }
@end

@implementation NMV2StructType
- (MTLDataType)dataType { return MTLDataTypeStruct; }
- (NSArray<MTLStructMember *> *)members { return _members ?: @[]; }
- (MTLStructMember *)memberByName:(NSString *)name {
    if (!name) return nil;
    for (NMV2StructMember *m in _members) {
        if ([m->_name isEqualToString:name]) return m;
    }
    return nil;
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wmismatched-return-types"
@implementation NMV2Argument
- (NSString *)name { return _name ?: @""; }
- (MTLArgumentType)type { return _type; }
- (MTLBindingAccess)access { return _access; }
- (NSUInteger)index { return _index; }
- (BOOL)isActive { return _active; }
- (BOOL)isUsed { return _active; }
- (BOOL)isArgument { return YES; }
- (NSUInteger)bufferAlignment { return _bufferAlignment; }
- (NSUInteger)bufferDataSize { return _bufferDataSize; }
- (MTLDataType)bufferDataType { return _bufferDataType; }
- (MTLStructType *)bufferStructType { return (MTLStructType *)_bufferStructType; }
- (MTLPointerType *)bufferPointerType { return (MTLPointerType *)_bufferPointerType; }
- (NSUInteger)threadgroupMemoryAlignment { return _threadgroupMemoryAlignment; }
- (NSUInteger)threadgroupMemoryDataSize { return _threadgroupMemoryDataSize; }
- (MTLTextureType)textureType { return _textureType; }
- (MTLDataType)textureDataType { return _textureDataType; }
- (BOOL)isDepthTexture { return _isDepthTexture; }
- (NSUInteger)arrayLength { return _arrayLength; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<NMV2Argument %@ type=%lu index=%lu active=%u>", self.name,
                                      (unsigned long)_type, (unsigned long)_index, (unsigned)_active];
}
@end
#pragma clang diagnostic pop

@implementation NMV2RenderPipelineReflection
- (NSArray *)vertexArguments { return _vertexArguments ?: @[]; }
- (NSArray *)fragmentArguments { return _fragmentArguments ?: @[]; }
- (NSArray *)tileArguments { return @[]; }
- (NSArray *)vertexBindings { return _vertexArguments ?: @[]; }
- (NSArray *)fragmentBindings { return _fragmentArguments ?: @[]; }
- (NSArray *)tileBindings { return @[]; }
- (NSArray *)objectBindings { return @[]; }
- (NSArray *)meshBindings { return @[]; }
- (NSDictionary *)performanceStatistics { return @{}; }
- (NSData *)fragmentPluginReturnData { return _fragmentPluginReturnData; }
- (NSData *)vertexPluginReturnData { return _vertexPluginReturnData; }
- (uint64_t)usageFlags { return 0ULL; }
@end

@implementation NMV2ComputePipelineReflection
- (NSArray *)arguments { return _arguments ?: @[]; }
- (NSArray *)bindings { return _arguments ?: @[]; }
- (NSData *)pluginReturnData { return _pluginReturnData; }
@end

@implementation NMV2FunctionReflection
- (NSArray *)bindings { return _bindings ?: @[]; }
- (NSArray *)arguments { return _bindings ?: @[]; }
- (NSArray *)builtInArguments { return @[]; }
- (id)returnType { return nil; }
- (NSString *)userAnnotation { return nil; }
@end

// Parse AIRR FlatBuffer reflection for stitchable/visible/CIKernel functions (CoreImage CIKernel SPI).
NMV2_PRIVATE void nm_v2_parse_airr_function_reflection(
    NSData *metallib,
    NSString *funcName,
    NSArray *__autoreleasing *outArgs,
    id __autoreleasing *outRet) {
    if (!metallib || !funcName || metallib.length < 88) return;
    const uint8_t *file = (const uint8_t *)metallib.bytes;
    const size_t length = metallib.length;
    const char *wanted = funcName.UTF8String;
    if (!file || !wanted || memcmp(file, "MTLB", 4) != 0) return;
    uint64_t listAt = 0, listSz = 0;
    memcpy(&listAt, file + 24, 8);
    memcpy(&listSz, file + 32, 8);
    if (listAt > length - 4 || listSz > length - listAt) return;
    size_t ext = (size_t)(listAt + listSz);
    if (ext + 4 <= length && memcmp(file + ext, "ENDT", 4) == 0) ext += 4;
    uint64_t rlstAt = 0, rlstSz = 0;
    bool haveRlst = false;
    while (ext + 4 <= length && memcmp(file + ext, "ENDT", 4) != 0) {
        if (ext + 6 > length) break;
        uint16_t n = 0;
        memcpy(&n, file + ext + 4, 2);
        if (n > length - (ext + 6)) break;
        if (memcmp(file + ext, "RLST", 4) == 0 && n >= 16) {
            memcpy(&rlstAt, file + ext + 6, 8);
            memcpy(&rlstSz, file + ext + 14, 8);
            haveRlst = true;
            break;
        }
        ext += 6 + n;
    }
    if (!haveRlst || rlstAt > length || rlstSz > length - rlstAt) return;
    uint32_t fnCount = 0;
    memcpy(&fnCount, file + listAt, 4);
    size_t pos = (size_t)listAt + 4;
    uint64_t rfltOff = 0;
    bool haveRflt = false;
    for (uint32_t i = 0; i < fnCount && pos + 4 <= length; i++) {
        uint32_t sz = 0;
        memcpy(&sz, file + pos, 4);
        if (sz < 8 || sz > length - pos) break;
        const size_t end = pos + sz;
        std::string nm;
        uint64_t r = 0;
        bool gotR = false;
        for (size_t t = pos + 4; t + 4 <= end && memcmp(file + t, "ENDT", 4) != 0;) {
            if (t + 6 > end) break;
            uint16_t n = 0;
            memcpy(&n, file + t + 4, 2);
            const uint8_t *v = file + t + 6;
            if (n > end - (t + 6)) break;
            if (memcmp(file + t, "NAME", 4) == 0) nm.assign((const char *)v, strnlen((const char *)v, n));
            else if (memcmp(file + t, "RFLT", 4) == 0 && n >= 8) { memcpy(&r, v, 8); gotR = true; }
            t += 6 + n;
        }
        if (nm == wanted && gotR) { rfltOff = r; haveRflt = true; break; }
        pos = end;
    }
    if (!haveRflt || rfltOff > rlstSz || rlstSz - rfltOff < 8) return;
    const size_t entAt = (size_t)(rlstAt + rfltOff);
    uint32_t entSz = 0;
    memcpy(&entSz, file + entAt, 4);
    if (entSz < 12 || entSz > length - entAt) return;
    const uint8_t *fb = nullptr;
    size_t fbLen = 0;
    for (size_t t = entAt + 4; t + 4 <= entAt + entSz && memcmp(file + t, "ENDT", 4) != 0;) {
        if (t + 8 > entAt + entSz) break;
        uint32_t n32 = 0;
        memcpy(&n32, file + t + 4, 4);
        if (n32 > entAt + entSz - (t + 8)) break;
        if (memcmp(file + t, "RBUF", 4) == 0 && n32 >= 16) {
            const uint8_t *p = file + t + 8;
            for (size_t a = 4; a + 4 <= n32 && a <= 24; a++) {
                if (memcmp(p + a, "AIRR", 4) == 0) { fb = p + (a - 4); fbLen = n32 - (a - 4); break; }
            }
            break;
        }
        t += 8 + n32;
    }
    if (!fb || fbLen < 32) return;
    auto rdU16 = [&](size_t o, uint16_t &v) -> bool { if (o + 2 > fbLen) return false; memcpy(&v, fb + o, 2); return true; };
    auto rdU32 = [&](size_t o, uint32_t &v) -> bool { if (o + 4 > fbLen) return false; memcpy(&v, fb + o, 4); return true; };
    auto rdI32 = [&](size_t o, int32_t &v) -> bool { if (o + 4 > fbLen) return false; memcpy(&v, fb + o, 4); return true; };
    auto fieldOff = [&](size_t tbl, size_t idx, size_t &out) -> bool {
        int32_t soff = 0;
        if (!rdI32(tbl, soff)) return false;
        if (soff < 0 && (size_t)(-soff) > fbLen - tbl) return false;
        if (soff > 0 && (size_t)soff > tbl) return false;
        const size_t vt = (size_t)((int64_t)tbl - (int64_t)soff);
        uint16_t vsz = 0;
        if (!rdU16(vt, vsz) || vt + vsz > fbLen) return false;
        const size_t slot = 4 + idx * 2;
        if (slot + 2 > vsz) return false;
        uint16_t fo = 0;
        if (!rdU16(vt + slot, fo) || !fo || tbl + fo > fbLen) return false;
        out = tbl + fo;
        return true;
    };
    auto rdStr = [&](size_t f) -> NSString * {
        uint32_t rel = 0;
        if (!rdU32(f, rel) || rel > fbLen - f) return nil;
        const size_t s = f + rel;
        uint32_t n = 0;
        if (!rdU32(s, n) || n > fbLen - (s + 4)) return nil;
        return [[NSString alloc] initWithBytes:fb + s + 4 length:n encoding:NSUTF8StringEncoding];
    };
    uint32_t root = 0;
    if (!rdU32(0, root) || root >= fbLen) return;
    size_t f1 = 0;
    if (!fieldOff(root, 1, f1)) return;
    uint32_t vecRel = 0;
    if (!rdU32(f1, vecRel) || vecRel > fbLen - f1) return;
    const size_t vecAt = f1 + vecRel;
    uint32_t nNodes = 0;
    if (!rdU32(vecAt, nNodes) || nNodes == 0 || nNodes > 4096 || (size_t)nNodes * 4 > fbLen - (vecAt + 4)) return;
    struct AirrNode { uint16_t utype; size_t sub; bool hasSub; };
    std::vector<AirrNode> nodes(nNodes);
    for (uint32_t i = 0; i < nNodes; i++) {
        const size_t e = vecAt + 4 + i * 4;
        uint32_t rel = 0;
        if (!rdU32(e, rel) || rel > fbLen - e) return;
        const size_t tbl = e + rel;
        size_t nf0 = 0, nf1 = 0;
        if (fieldOff(tbl, 0, nf0)) { uint16_t ut = 0; if (rdU16(nf0, ut)) nodes[i].utype = ut; }
        if (fieldOff(tbl, 1, nf1)) { uint32_t sr = 0; if (rdU32(nf1, sr) && sr <= fbLen - nf1) { nodes[i].sub = nf1 + sr; nodes[i].hasSub = true; } }
    }
    if (!nodes[0].hasSub) return;
    size_t sigField = 0;
    if (!fieldOff(nodes[0].sub, 1, sigField)) return;
    uint32_t sigRel = 0;
    if (!rdU32(sigField, sigRel) || sigRel > fbLen - sigField) return;
    const size_t sigTbl = sigField + sigRel;
    Class typeCls = NSClassFromString(@"MTLTypeInternal");
    Class structCls = NSClassFromString(@"MTLStructTypeInternal");
    Class bindCls = NSClassFromString(@"MTLBindingInternal");
    if (!typeCls || !structCls || !bindCls) return;
    auto scalarBase = [](uint16_t ut) -> NSUInteger {
        switch (ut) {
            case 0x1002: return MTLDataTypeBool;   case 0x1003: return MTLDataTypeChar;
            case 0x1004: return MTLDataTypeUChar;  case 0x1005: return MTLDataTypeShort;
            case 0x1006: return MTLDataTypeUShort; case 0x1007: return MTLDataTypeInt;
            case 0x1008: return MTLDataTypeUInt;   case 0x1009: return MTLDataTypeLong;
            case 0x100a: return MTLDataTypeULong;  case 0x100d: return MTLDataTypeHalf;
            case 0x100e: return MTLDataTypeFloat;  default: return MTLDataTypeNone;
        }
    };
    auto makeMtlType = [&](uint32_t tidx) -> id {
        if (tidx >= nNodes) return nil;
        const AirrNode &nd = nodes[tidx];
        if (nd.utype == 0x101c && nd.hasSub) {
            size_t nf = 0;
            NSString *sname = fieldOff(nd.sub, 3, nf) ? rdStr(nf) : nil;
            return [[structCls alloc] initWithMembers:nullptr count:0 typeName:sname ?: @""];
        }
        if (nd.utype == 0x1011 && nd.hasSub) {
            size_t ef = 0, cf = 0;
            uint32_t eidx = 0, cnt = 0;
            if (fieldOff(nd.sub, 3, ef) && fieldOff(nd.sub, 4, cf) && rdU32(ef, eidx) && rdU32(cf, cnt) && eidx < nNodes && cnt >= 1 && cnt <= 4) {
                const NSUInteger base = scalarBase(nodes[eidx].utype);
                if (base != MTLDataTypeNone) return [[typeCls alloc] initWithDataType:base + (cnt - 1)];
            }
        }
        if (nd.utype == 0x1013 && nd.hasSub) {
            size_t ef = 0, cf = 0, rf = 0;
            uint32_t eidx = 0, cols = 0, rows = 0;
            if (fieldOff(nd.sub, 3, ef) && fieldOff(nd.sub, 4, cf) && fieldOff(nd.sub, 5, rf) &&
                rdU32(ef, eidx) && rdU32(cf, cols) && rdU32(rf, rows) && eidx < nNodes && cols >= 2 && cols <= 4 && rows >= 2 && rows <= 4) {
                const uint16_t eu = nodes[eidx].utype;
                if (eu == 0x100e) return [[typeCls alloc] initWithDataType:MTLDataTypeFloat2x2 + (cols - 2) * 3 + (rows - 2)];
                if (eu == 0x100d) return [[typeCls alloc] initWithDataType:MTLDataTypeHalf2x2 + (cols - 2) * 3 + (rows - 2)];
            }
        }
        const NSUInteger base = scalarBase(nd.utype);
        return base != MTLDataTypeNone ? [[typeCls alloc] initWithDataType:base] : nil;
    };
    size_t retField = 0;
    uint32_t retIdx = 0;
    if (fieldOff(sigTbl, 0, retField) && rdU32(retField, retIdx)) *outRet = makeMtlType(retIdx);
    size_t paramsField = 0;
    uint32_t paramsRel = 0;
    if (fieldOff(sigTbl, 1, paramsField) && rdU32(paramsField, paramsRel) && paramsRel <= fbLen - paramsField) {
        const size_t pvec = paramsField + paramsRel;
        uint32_t pcnt = 0;
        if (rdU32(pvec, pcnt) && pcnt <= 256 && (size_t)pcnt * 4 <= fbLen - (pvec + 4)) {
            NSMutableArray *arr = [NSMutableArray arrayWithCapacity:pcnt];
            for (uint32_t i = 0; i < pcnt; i++) {
                uint32_t pidx = 0;
                if (!rdU32(pvec + 4 + i * 4, pidx) || pidx >= nNodes || !nodes[pidx].hasSub) continue;
                size_t tf = 0, nf = 0;
                uint32_t tidx = 0;
                NSString *pname = fieldOff(nodes[pidx].sub, 1, nf) ? rdStr(nf) : @"";
                id mtype = (fieldOff(nodes[pidx].sub, 0, tf) && rdU32(tf, tidx)) ? makeMtlType(tidx) : nil;
                if (!mtype) mtype = [[typeCls alloc] initWithDataType:MTLDataTypeNone];
                // CoreImage CIKernelReflection::reflect checks arg.type == 28 (or 18) for non-struct
                // value parameters (float/float2/float4/etc.) and drops type == 0 (MTLBindingTypeBuffer),
                // causing CIKernelReflection::consolidate to overflow when consolidating multi-param CIKernels.
                const NSUInteger btype = [mtype isKindOfClass:structCls] ? 0u : 28u;
                id binding = [[bindCls alloc] initWithName:pname ?: @"" type:btype access:0 index:i active:YES arrayLength:1 typeDescription:mtype];
                if (binding) [arr addObject:binding];
            }
            *outArgs = arr;
        }
    }
}
