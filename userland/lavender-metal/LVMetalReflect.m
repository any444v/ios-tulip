/*
 * What a pipeline's functions take (MTLRenderPipelineReflection, MTLComputePipelineReflection). Unity binds its buffers and textures by
 * these lists; Apple's compiler makes them beside the code, here they are read from the function's bitcode
 * (air_module_reflection in lvair's front end; the lines are described there) and put into Metal's own classes.
 */
#import "LVMetalGPU.h"
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface NSObject (LVMetalReflectPrivate)
- (instancetype)initWithName:(NSString *)n type:(NSInteger)t access:(NSUInteger)a isActive:(BOOL)on locationIndex:(NSUInteger)i
                   arraySize:(NSUInteger)c dataType:(NSUInteger)d pixelFormat:(NSUInteger)p aluType:(NSUInteger)alu
            isConstantBuffer:(BOOL)k dataSize:(NSUInteger)s alignment:(NSUInteger)al;
- (instancetype)initWithName:(NSString *)n type:(NSInteger)t access:(NSUInteger)a isActive:(BOOL)on locationIndex:(NSUInteger)i
                   arraySize:(NSUInteger)c dataType:(NSUInteger)d dataSize:(NSUInteger)s alignment:(NSUInteger)al;
- (instancetype)initWithName:(NSString *)n access:(NSUInteger)a isActive:(BOOL)on locationIndex:(NSUInteger)i arraySize:(NSUInteger)c
                    dataType:(NSUInteger)d textureType:(NSUInteger)t isDepthTexture:(BOOL)z;
- (instancetype)initWithName:(NSString *)n type:(NSInteger)t access:(NSUInteger)a index:(NSUInteger)i active:(BOOL)on arrayLength:(NSUInteger)c;
- (instancetype)initWithName:(NSString *)n offset:(NSUInteger)o dataType:(NSUInteger)d pixelFormat:(NSUInteger)p aluType:(NSUInteger)alu
       indirectArgumentIndex:(NSUInteger)i render_target:(NSUInteger)r raster_order_group:(NSUInteger)g details:(id)what;
- (instancetype)initWithMembers:(const id *)m count:(NSUInteger)n;
- (instancetype)initWithArrayLength:(NSUInteger)n elementType:(NSUInteger)t stride:(NSUInteger)s pixelFormat:(NSUInteger)p
                            aluType:(NSUInteger)alu details:(id)what;
- (instancetype)initWithElementType:(NSUInteger)t elementTypeDescription:(id)what access:(NSUInteger)a alignment:(NSUInteger)al
                           dataSize:(NSUInteger)s elementIsIndirectArgumentBuffer:(BOOL)set isConstantBuffer:(BOOL)k;
- (instancetype)initWithDataType:(NSUInteger)d textureType:(NSUInteger)t access:(NSUInteger)a isDepthTexture:(BOOL)z;
- (void)setStructType:(id)s doRetain:(BOOL)yes;
- (void)setVertexDescriptorBuffer:(BOOL)yes;
- (void)setIsArgument:(BOOL)yes;
- (void)setIsIndirectArgumentBuffer:(BOOL)yes;
@end

#define NEW(c) [objc_getClass(c) alloc]

/* "float4", "packed_half3", "float4x4", ...: its MTLDataType, 0 none (a struct, an enum's name) */
static NSUInteger
lv_msl_type(const char *t)
{
	static const struct { const char *name; uint8_t one, matrix; } k[] = {
		{ "float", MTLDataTypeFloat, MTLDataTypeFloat2x2 }, { "half", MTLDataTypeHalf, MTLDataTypeHalf2x2 },
		{ "int", MTLDataTypeInt, 0 }, { "uint", MTLDataTypeUInt, 0 }, { "short", MTLDataTypeShort, 0 },
		{ "ushort", MTLDataTypeUShort, 0 }, { "char", MTLDataTypeChar, 0 }, { "uchar", MTLDataTypeUChar, 0 },
		{ "bool", MTLDataTypeBool, 0 }, { "long", MTLDataTypeLong, 0 }, { "ulong", MTLDataTypeULong, 0 },
		{ "atomic_int", MTLDataTypeInt, 0 }, { "atomic_uint", MTLDataTypeUInt, 0 }, { "size_t", MTLDataTypeULong, 0 },
	};
	if (strncmp(t, "packed_", 7) == 0) {
		t += 7;
	}
	for (size_t i = 0; i < sizeof(k) / sizeof(k[0]); i++) {
		const size_t n = strlen(k[i].name);
		if (strncmp(t, k[i].name, n) != 0) {
			continue;
		}
		const char *r = t + n;
		if (*r == 0) {
			return k[i].one;
		}
		const unsigned a = (unsigned)(r[0] - '0'), b = r[1] == 'x' ? (unsigned)(r[2] - '0') : 0;
		if (a < 2 || a > 4) {
			continue;
		}
		if (r[1] == 0) {
			return k[i].one + a - 1;
		}
		if (k[i].matrix != 0 && b >= 2 && b <= 4 && r[3] == 0) {
			return k[i].matrix + (a - 2) * 3 + (b - 2);
		}
	}
	return MTLDataTypeNone;
}

/* "texture2d<float, sample>", "array<depth2d<float>, 4>": its MTLTextureType, what it gives, whether it is a depth texture */
static NSUInteger
lv_msl_texture(const char *t, NSUInteger *gives, BOOL *depth)
{
	static const struct { const char *name; uint8_t type; } k[] = {         /* (the longer names first) */
		{ "1d_array", MTLTextureType1DArray }, { "1d", MTLTextureType1D }, { "2d_ms_array", MTLTextureType2DMultisampleArray },
		{ "2d_ms", MTLTextureType2DMultisample }, { "2d_array", MTLTextureType2DArray }, { "2d", MTLTextureType2D },
		{ "cube_array", MTLTextureTypeCubeArray }, { "cube", MTLTextureTypeCube }, { "3d", MTLTextureType3D },
		{ "_buffer", MTLTextureTypeTextureBuffer },
	};
	if (strncmp(t, "array<", 6) == 0) {
		t += 6;
	}
	const char *const metal = strncmp(t, "metal::", 7) == 0 ? t + 7 : t;
	*depth = strncmp(metal, "depth", 5) == 0;
	*gives = MTLDataTypeFloat;
	const char *const kind = metal + (*depth ? 5 : 7), *const in = strchr(metal, '<');
	if (in != NULL) {
		char type[16];
		const size_t n = strcspn(in + 1, ",> ");
		if (n < sizeof(type)) {
			memcpy(type, in + 1, n);
			type[n] = 0;
			*gives = lv_msl_type(type) ?: MTLDataTypeFloat;
		}
	}
	for (size_t i = 0; strlen(metal) > 7 && i < sizeof(k) / sizeof(k[0]); i++) {
		if (strncmp(kind, k[i].name, strlen(k[i].name)) == 0) {
			return k[i].type;
		}
	}
	return MTLTextureType2D;
}

/* the lines, one after the other, their fields apart */
struct lines {
	NSArray<NSArray<NSString *> *> *all;
	NSUInteger at;
};

static NSUInteger
num(NSArray<NSString *> *f, NSUInteger i)
{
	return i < f.count ? (NSUInteger)strtoll(f[i].UTF8String, NULL, 10) : 0;
}

static NSString *
str(NSArray<NSString *> *f, NSUInteger i)
{
	return i < f.count ? f[i] : @"";
}

/* the members at this depth, and what is in them; nil: none follow */
static id
lv_reflect_struct(struct lines *l, NSUInteger depth, BOOL set)
{
	NSMutableArray *const members = [NSMutableArray array];
	while (l->at < l->all.count) {
		/* M depth offset size count id kind name type psize palign pset */
		NSArray<NSString *> *const f = l->all[l->at];
		if (![f[0] isEqualToString:@"M"] || num(f, 1) != depth) {
			break;
		}
		l->at++;
		const char kind = (char)[str(f, 6) UTF8String][0];
		const char *const type = str(f, 8).UTF8String;
		const NSUInteger size = num(f, 3), count = num(f, 4);
		NSUInteger data = lv_msl_type(type);
		id what = nil;
		if (kind == 'x') {
			what = lv_reflect_struct(l, depth + 1, NO);
			data = MTLDataTypeStruct;
		} else if (kind == 'b') {
			id to = lv_reflect_struct(l, depth + 1, num(f, 11) != 0);
			what = [NEW("MTLPointerTypeInternal") initWithElementType:to != nil ? MTLDataTypeStruct : data elementTypeDescription:to
			    access:0 alignment:num(f, 10) dataSize:num(f, 9) elementIsIndirectArgumentBuffer:num(f, 11) != 0 isConstantBuffer:NO];
			data = MTLDataTypePointer;
		} else if (kind == 't') {
			NSUInteger gives;
			BOOL depthTexture;
			const NSUInteger tt = lv_msl_texture(type, &gives, &depthTexture);
			what = [NEW("MTLTextureReferenceTypeInternal") initWithDataType:gives textureType:tt access:0 isDepthTexture:depthTexture];
			data = MTLDataTypeTexture;
		} else if (kind == 's') {
			data = MTLDataTypeSampler;
		}
		if (count != 0) {
			what = [NEW("MTLArrayTypeInternal") initWithArrayLength:count elementType:data stride:size pixelFormat:0 aluType:0 details:what];
			data = MTLDataTypeArray;
		}
		id m = [NEW("MTLStructMemberInternal") initWithName:str(f, 7) offset:num(f, 2) dataType:data pixelFormat:0 aluType:0
		    indirectArgumentIndex:num(f, 5) == NSUIntegerMax ? 0 : num(f, 5) render_target:0 raster_order_group:0 details:what];
		if (m != nil) {
			[members addObject:m];
		}
	}
	if (members.count == 0) {
		return nil;
	}
	__unsafe_unretained id *const c = (__unsafe_unretained id *)calloc(members.count, sizeof(id));
	for (NSUInteger i = 0; i < members.count; i++) {
		c[i] = members[i];
	}
	id s = [NEW("MTLStructTypeInternal") initWithMembers:(const id *)(void *)c count:members.count];
	free(c);
	if (set && [s respondsToSelector:@selector(setIsIndirectArgumentBuffer:)]) {
		[s setIsIndirectArgumentBuffer:YES];
	}
	return s;
}

/* a function's arguments, as Metal's MTLBinding objects (each an MTLArgument too); nil: its bitcode is not to be had */
static NSArray *
lv_reflect(id<MTLFunction> fn)
{
	static NSMutableDictionary *kept;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ kept = [NSMutableDictionary dictionary]; });
	const struct lvmtl_api *g = lv_gpu();
	id owner __attribute__((objc_precise_lifetime)) = nil;
	size_t size = 0;
	const uint8_t *code = fn != nil && g != NULL && g->air_reflect != NULL ? lv_air_code(fn, &size, &owner) : NULL;
	if (code == NULL) {
		return nil;
	}
	NSNumber *const key = @(lv_sum64(code, size));
	@synchronized (kept) {
		NSArray *have = kept[key];
		if (have != nil) {
			return have;
		}
	}
	char *const text = g->air_reflect(code, size);
	if (text == NULL) {
		return nil;
	}
	NSMutableArray *const all = [NSMutableArray array];
	for (NSString *line in [([NSString stringWithUTF8String:text] ?: @"") componentsSeparatedByString:@"\n"]) {
		if (line.length != 0) {
			[all addObject:[line componentsSeparatedByString:@"\t"]];
		}
	}
	free(text);
	struct lines l = { all, 0 };
	NSMutableArray *const out = [NSMutableArray array];
	while (l.at < all.count) {
		NSArray<NSString *> *const f = l.all[l.at++];
		id b = nil;
		switch ([f[0] UTF8String][0]) {
		case 'A':
		case 'B': {     /* index count access used size align addrspace name type */
			const BOOL set = [f[0] isEqualToString:@"A"], constant = num(f, 7) == 2;
			id s = lv_reflect_struct(&l, 0, set);
			b = [NEW("MTLBufferBindingInternal") initWithName:str(f, 8) type:MTLArgumentTypeBuffer access:num(f, 3) isActive:num(f, 4) != 0
			    locationIndex:num(f, 1) arraySize:MAX(num(f, 2), 1u) dataType:s != nil ? MTLDataTypeStruct : lv_msl_type(str(f, 9).UTF8String)
			    pixelFormat:0 aluType:0 isConstantBuffer:constant dataSize:num(f, 5) alignment:num(f, 6)];
			if (s != nil) {
				[b setStructType:s doRetain:YES];
			}
			break;
		}
		case 'T': {     /* index count access used name type */
			NSUInteger gives;
			BOOL depth;
			const NSUInteger type = lv_msl_texture(str(f, 6).UTF8String, &gives, &depth);
			b = [NEW("MTLTextureBindingInternal") initWithName:str(f, 5) access:num(f, 3) isActive:num(f, 4) != 0 locationIndex:num(f, 1)
			    arraySize:MAX(num(f, 2), 1u) dataType:gives textureType:type isDepthTexture:depth];
			break;
		}
		case 'S':       /* index count used name */
			b = [NEW("MTLBindingInternal") initWithName:str(f, 4) type:MTLArgumentTypeSampler access:0 index:num(f, 1)
			    active:num(f, 3) != 0 arrayLength:MAX(num(f, 2), 1u)];
			break;
		case 'G':       /* index size align name */
			b = [NEW("MTLThreadgroupMemoryBindingInternal") initWithName:str(f, 4) type:MTLArgumentTypeThreadgroupMemory access:0 isActive:YES
			    locationIndex:num(f, 1) arraySize:1 dataType:MTLDataTypeNone dataSize:num(f, 2) alignment:num(f, 3)];
			break;
		}
		if (b != nil) {
			[b setIsArgument:YES];
			[out addObject:b];
		}
	}
	@synchronized (kept) {
		kept[key] = out;
	}
	return out;
}

/* an ivar of one of Metal's own (retain counted by hand) objects */
static void
lv_set(id o, const char *ivar, id value)
{
	Ivar v = class_getInstanceVariable([o class], ivar);
	if (v != NULL && value != nil) {
		*(void **)((uint8_t *)(__bridge void *)o + ivar_getOffset(v)) = (__bridge_retained void *)value;
	}
}

id
lv_render_reflection(MTLRenderPipelineDescriptor *d)
{
	NSArray *vs = lv_reflect(d.vertexFunction), *const fs = lv_reflect(d.fragmentFunction);
	if (d.vertexDescriptor != nil && vs != nil) {
		/* the buffers of the vertex descriptor are arguments, too: "vertexBuffer.N" */
		NSMutableArray *const more = [NSMutableArray array];
		uint32_t seen = 0;
		for (NSUInteger i = 0; i < 31; i++) {
			MTLVertexAttributeDescriptor *a = d.vertexDescriptor.attributes[i];
			if (a.format == MTLVertexFormatInvalid || a.bufferIndex >= 31 || (seen >> a.bufferIndex & 1) != 0) {
				continue;
			}
			seen |= 1u << a.bufferIndex;
			id b = [NEW("MTLBufferBindingInternal") initWithName:[NSString stringWithFormat:@"vertexBuffer.%lu", (unsigned long)a.bufferIndex]
			    type:MTLArgumentTypeBuffer access:0 isActive:YES locationIndex:a.bufferIndex arraySize:1 dataType:MTLDataTypeNone pixelFormat:0
			    aluType:0 isConstantBuffer:YES dataSize:d.vertexDescriptor.layouts[a.bufferIndex].stride alignment:4];
			if ([b respondsToSelector:@selector(setVertexDescriptorBuffer:)]) {
				[b setVertexDescriptorBuffer:YES];
			}
			if (b != nil) {
				[b setIsArgument:YES];
				[more addObject:b];
			}
		}
		[more addObjectsFromArray:vs];
		vs = more;
	}
	id r = class_createInstance(objc_getClass("MTLRenderPipelineReflectionInternal"), 0);
	lv_set(r, "_vertexArguments", vs);
	lv_set(r, "_vertexBindings", vs);
	lv_set(r, "_fragmentArguments", fs);
	lv_set(r, "_fragmentBindings", fs);
	return r;
}

id
lv_compute_reflection(id<MTLFunction> f)
{
	NSArray *const args = lv_reflect(f);
	id r = class_createInstance(objc_getClass("MTLComputePipelineReflectionInternal"), 0);
	lv_set(r, "_arguments", args);
	lv_set(r, "_bindings", args);
	return r;
}

id
lv_function_argument(id<MTLFunction> f, NSUInteger index)
{
	for (id a in lv_reflect(f)) {
		if ([[a valueForKey:@"type"] unsignedIntegerValue] == 0 /* buffer */ && [[a valueForKey:@"index"] unsignedIntegerValue] == index) {
			return a;
		}
	}
	return nil;
}
