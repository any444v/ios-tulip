/* the part of Metal's interface LVMetal needs, written by hand (nothing of Apple's SDK), for building it on the PC */
#pragma once
#include <Foundation/Foundation.h>
#include <IOSurface/IOSurfaceRef.h>
#define LVE(n) typedef NSUInteger n; enum
LVE(MTLPixelFormat) { MTLPixelFormatInvalid = 0, MTLPixelFormatA8Unorm = 1, MTLPixelFormatR8Unorm = 10, MTLPixelFormatR8Unorm_sRGB = 11, MTLPixelFormatR8Snorm = 12, MTLPixelFormatR8Uint = 13, MTLPixelFormatR8Sint = 14,
	MTLPixelFormatR16Unorm = 20, MTLPixelFormatR16Snorm = 22, MTLPixelFormatR16Uint = 23, MTLPixelFormatR16Sint = 24, MTLPixelFormatR16Float = 25,
	MTLPixelFormatRG8Unorm = 30, MTLPixelFormatRG8Unorm_sRGB = 31, MTLPixelFormatRG8Snorm = 32, MTLPixelFormatRG8Uint = 33, MTLPixelFormatRG8Sint = 34,
	MTLPixelFormatB5G6R5Unorm = 40, MTLPixelFormatA1BGR5Unorm = 41, MTLPixelFormatABGR4Unorm = 42, MTLPixelFormatBGR5A1Unorm = 43,
	MTLPixelFormatR32Uint = 53, MTLPixelFormatR32Sint = 54, MTLPixelFormatR32Float = 55, MTLPixelFormatRG16Unorm = 60, MTLPixelFormatRG16Snorm = 62, MTLPixelFormatRG16Uint = 63, MTLPixelFormatRG16Sint = 64, MTLPixelFormatRG16Float = 65,
	MTLPixelFormatRGBA8Unorm = 70, MTLPixelFormatRGBA8Unorm_sRGB = 71, MTLPixelFormatRGBA8Snorm = 72, MTLPixelFormatRGBA8Uint = 73, MTLPixelFormatRGBA8Sint = 74, MTLPixelFormatBGRA8Unorm = 80, MTLPixelFormatBGRA8Unorm_sRGB = 81,
	MTLPixelFormatRGB10A2Unorm = 90, MTLPixelFormatRGB10A2Uint = 91, MTLPixelFormatRG11B10Float = 92, MTLPixelFormatRGB9E5Float = 93, MTLPixelFormatBGR10A2Unorm = 94,
	MTLPixelFormatRG32Uint = 103, MTLPixelFormatRG32Sint = 104, MTLPixelFormatRG32Float = 105, MTLPixelFormatRGBA16Unorm = 110, MTLPixelFormatRGBA16Snorm = 112, MTLPixelFormatRGBA16Uint = 113, MTLPixelFormatRGBA16Sint = 114, MTLPixelFormatRGBA16Float = 115,
	MTLPixelFormatRGBA32Uint = 123, MTLPixelFormatRGBA32Sint = 124, MTLPixelFormatRGBA32Float = 125, MTLPixelFormatPVRTC_RGB_2BPP = 160, MTLPixelFormatPVRTC_RGBA_4BPP_sRGB = 167, MTLPixelFormatDepth16Unorm = 250, MTLPixelFormatDepth32Float = 252, MTLPixelFormatStencil8 = 253, MTLPixelFormatDepth24Unorm_Stencil8 = 255,
	MTLPixelFormatDepth32Float_Stencil8 = 260, MTLPixelFormatX32_Stencil8 = 261, MTLPixelFormatX24_Stencil8 = 262, MTLPixelFormatBGRA10_XR = 552, MTLPixelFormatBGRA10_XR_sRGB = 553, MTLPixelFormatBGR10_XR = 554, MTLPixelFormatBGR10_XR_sRGB = 555 };
LVE(MTLTextureType) { MTLTextureType1D = 0, MTLTextureType1DArray, MTLTextureType2D, MTLTextureType2DArray, MTLTextureType2DMultisample, MTLTextureTypeCube, MTLTextureTypeCubeArray, MTLTextureType3D, MTLTextureType2DMultisampleArray, MTLTextureTypeTextureBuffer };
LVE(MTLTextureUsage) { MTLTextureUsageUnknown = 0, MTLTextureUsageShaderRead = 1, MTLTextureUsageShaderWrite = 2, MTLTextureUsageRenderTarget = 4, MTLTextureUsagePixelFormatView = 16 };
LVE(MTLStorageMode) { MTLStorageModeShared = 0, MTLStorageModeManaged = 1, MTLStorageModePrivate = 2, MTLStorageModeMemoryless = 3 };
LVE(MTLCPUCacheMode) { MTLCPUCacheModeDefaultCache = 0, MTLCPUCacheModeWriteCombined = 1 };
LVE(MTLHazardTrackingMode) { MTLHazardTrackingModeDefault = 0, MTLHazardTrackingModeUntracked = 1, MTLHazardTrackingModeTracked = 2 };
#define MTLResourceCPUCacheModeShift 0
#define MTLResourceCPUCacheModeMask (0xfUL << MTLResourceCPUCacheModeShift)
#define MTLResourceStorageModeShift 4
#define MTLResourceStorageModeMask (0xfUL << MTLResourceStorageModeShift)
#define MTLResourceHazardTrackingModeShift 8
#define MTLResourceHazardTrackingModeMask (0x3UL << MTLResourceHazardTrackingModeShift)
LVE(MTLResourceOptions) { MTLResourceStorageModeShared = 0, MTLResourceStorageModePrivate = 2 << 4 };
LVE(MTLPurgeableState) { MTLPurgeableStateKeepCurrent = 1, MTLPurgeableStateNonVolatile = 2, MTLPurgeableStateVolatile = 3, MTLPurgeableStateEmpty = 4 };
LVE(MTLPrimitiveType) { MTLPrimitiveTypePoint = 0, MTLPrimitiveTypeLine, MTLPrimitiveTypeLineStrip, MTLPrimitiveTypeTriangle, MTLPrimitiveTypeTriangleStrip };
LVE(MTLIndexType) { MTLIndexTypeUInt16 = 0, MTLIndexTypeUInt32 = 1 };
LVE(MTLWinding) { MTLWindingClockwise = 0, MTLWindingCounterClockwise = 1 };
enum { MTLBlendFactorZero = 0, MTLBlendFactorOne = 1 };
LVE(MTLCullMode) { MTLCullModeNone = 0, MTLCullModeFront = 1, MTLCullModeBack = 2 };
LVE(MTLTriangleFillMode) { MTLTriangleFillModeFill = 0, MTLTriangleFillModeLines = 1 };
LVE(MTLDepthClipMode) { MTLDepthClipModeClip = 0, MTLDepthClipModeClamp = 1 };
LVE(MTLLoadAction) { MTLLoadActionDontCare = 0, MTLLoadActionLoad = 1, MTLLoadActionClear = 2 };
LVE(MTLStoreAction) { MTLStoreActionDontCare = 0, MTLStoreActionStore = 1, MTLStoreActionMultisampleResolve = 2, MTLStoreActionStoreAndMultisampleResolve = 3, MTLStoreActionUnknown = 4 };
LVE(MTLCompareFunction) { MTLCompareFunctionNever = 0, MTLCompareFunctionAlways = 7 };
LVE(MTLStencilOperation) { MTLStencilOperationKeep = 0 };
LVE(MTLCommandBufferStatus) { MTLCommandBufferStatusNotEnqueued = 0, MTLCommandBufferStatusEnqueued, MTLCommandBufferStatusCommitted, MTLCommandBufferStatusScheduled, MTLCommandBufferStatusCompleted, MTLCommandBufferStatusError };
LVE(MTLDispatchType) { MTLDispatchTypeSerial = 0, MTLDispatchTypeConcurrent = 1 };
LVE(MTLFunctionType) { MTLFunctionTypeVertex = 1, MTLFunctionTypeFragment = 2, MTLFunctionTypeKernel = 3, MTLFunctionTypeVisible = 5, MTLFunctionTypeIntersection = 6 };
LVE(MTLVertexFormat) { MTLVertexFormatInvalid = 0, MTLVertexFormatFloat = 28, MTLVertexFormatFloat2 = 29, MTLVertexFormatFloat3 = 30, MTLVertexFormatFloat4 = 31 }; LVE(MTLVertexStepFunction) { MTLVertexStepFunctionConstant = 0, MTLVertexStepFunctionPerVertex = 1, MTLVertexStepFunctionPerInstance = 2 };
LVE(MTLArgumentBuffersTier) { MTLArgumentBuffersTier1 = 0, MTLArgumentBuffersTier2 = 1 }; LVE(MTLReadWriteTextureTier) { MTLReadWriteTextureTierNone = 0, MTLReadWriteTextureTier1 = 1, MTLReadWriteTextureTier2 = 2 };
LVE(MTLHeapType) { MTLHeapTypeAutomatic = 0, MTLHeapTypePlacement = 1 };
typedef NSInteger MTLGPUFamily; enum { MTLGPUFamilyApple1 = 1001, MTLGPUFamilyApple2, MTLGPUFamilyApple3, MTLGPUFamilyApple4, MTLGPUFamilyApple5, MTLGPUFamilyCommon1 = 3001, MTLGPUFamilyCommon2, MTLGPUFamilyCommon3 };
LVE(MTLDataType) { MTLDataTypeNone = 0, MTLDataTypeStruct = 1, MTLDataTypeArray = 2, MTLDataTypeFloat = 3, MTLDataTypeFloat2, MTLDataTypeFloat3, MTLDataTypeFloat4, MTLDataTypeFloat2x2 = 7, MTLDataTypeFloat2x3, MTLDataTypeFloat2x4, MTLDataTypeFloat3x2, MTLDataTypeFloat3x3, MTLDataTypeFloat3x4,
	MTLDataTypeFloat4x2, MTLDataTypeFloat4x3, MTLDataTypeFloat4x4 = 15, MTLDataTypeHalf = 16, MTLDataTypeHalf2, MTLDataTypeHalf3, MTLDataTypeHalf4, MTLDataTypeHalf2x2 = 20, MTLDataTypeHalf2x3, MTLDataTypeHalf2x4, MTLDataTypeHalf3x2, MTLDataTypeHalf3x3, MTLDataTypeHalf3x4, MTLDataTypeHalf4x2,
	MTLDataTypeHalf4x3, MTLDataTypeHalf4x4 = 28, MTLDataTypeInt = 29, MTLDataTypeInt2, MTLDataTypeInt3, MTLDataTypeInt4, MTLDataTypeUInt = 33, MTLDataTypeUInt2, MTLDataTypeUInt3, MTLDataTypeUInt4, MTLDataTypeShort = 37, MTLDataTypeShort2, MTLDataTypeShort3, MTLDataTypeShort4,
	MTLDataTypeUShort = 41, MTLDataTypeUShort2, MTLDataTypeUShort3, MTLDataTypeUShort4, MTLDataTypeChar = 45, MTLDataTypeChar2, MTLDataTypeChar3, MTLDataTypeChar4, MTLDataTypeUChar = 49, MTLDataTypeUChar2, MTLDataTypeUChar3, MTLDataTypeUChar4, MTLDataTypeBool = 53, MTLDataTypeBool2, MTLDataTypeBool3,
	MTLDataTypeBool4, MTLDataTypeTexture = 58, MTLDataTypeSampler = 59, MTLDataTypePointer = 60, MTLDataTypeLong = 81, MTLDataTypeLong2, MTLDataTypeLong3, MTLDataTypeLong4, MTLDataTypeULong = 85, MTLDataTypeULong2, MTLDataTypeULong3, MTLDataTypeULong4 };
enum { MTLPipelineOptionNone = 0, MTLPipelineOptionArgumentInfo = 1, MTLPipelineOptionBufferTypeInfo = 2 };
enum { MTLArgumentTypeBuffer = 0, MTLArgumentTypeThreadgroupMemory = 1, MTLArgumentTypeTexture = 2, MTLArgumentTypeSampler = 3 };
enum { MTLLibraryErrorCompileFailure = 3 };
enum { MTLSamplerMinMagFilterNearest = 0, MTLSamplerMinMagFilterLinear = 1 };
typedef NSUInteger MTLBlitOption, MTLPipelineOption, MTLBarrierScope, MTLRenderStages, MTLResourceUsage, MTLStoreActionOptions, MTLVisibilityResultMode, MTLFeatureSet, MTLBindingType, MTLTextureCompressionType, MTLColorWriteMask, MTLBlendFactor, MTLBlendOperation,
	MTLSamplerMinMagFilter, MTLSamplerMipFilter, MTLSamplerAddressMode, MTLSamplerBorderColor, MTLSparsePageSize, MTLSparseTextureMode, MTLSparseTextureRegionAlignmentMode, MTLTimestamp, MTLCounterSamplingPoint, MTLCommandBufferErrorOption;
typedef struct { NSUInteger x, y, z; } MTLOrigin; typedef struct { NSUInteger width, height, depth; } MTLSize; typedef struct { MTLOrigin origin; MTLSize size; } MTLRegion;
typedef struct { double red, green, blue, alpha; } MTLClearColor; typedef struct { double originX, originY, width, height, znear, zfar; } MTLViewport; typedef struct { NSUInteger x, y, width, height; } MTLScissorRect;
typedef struct { NSUInteger size, align; } MTLSizeAndAlign; typedef uint8_t MTLTextureSwizzle; typedef struct { MTLTextureSwizzle red, green, blue, alpha; } MTLTextureSwizzleChannels; typedef struct { uint32_t viewportArrayIndexOffset, renderTargetArrayIndexOffset; } MTLVertexAmplificationViewMapping;
typedef struct { uint32_t vertexCount, instanceCount, vertexStart, baseInstance; } MTLDrawPrimitivesIndirectArguments; typedef struct { uint32_t indexCount, instanceCount, indexStart; int32_t baseVertex; uint32_t baseInstance; } MTLDrawIndexedPrimitivesIndirectArguments;
typedef struct { uint32_t threadgroupsPerGrid[3]; } MTLDispatchThreadgroupsIndirectArguments; typedef struct { MTLPixelFormat lv_; } MTLCounterResultUnused;
static inline MTLOrigin MTLOriginMake(NSUInteger x, NSUInteger y, NSUInteger z) { return (MTLOrigin){ x, y, z }; }
static inline MTLSize MTLSizeMake(NSUInteger w, NSUInteger h, NSUInteger d) { return (MTLSize){ w, h, d }; }
static inline MTLRegion MTLRegionMake2D(NSUInteger x, NSUInteger y, NSUInteger w, NSUInteger h) { return (MTLRegion){ { x, y, 0 }, { w, h, 1 } }; }
static inline MTLRegion MTLRegionMake3D(NSUInteger x, NSUInteger y, NSUInteger z, NSUInteger w, NSUInteger h, NSUInteger d) { return (MTLRegion){ { x, y, z }, { w, h, d } }; }
static inline MTLClearColor MTLClearColorMake(double r, double g, double b, double a) { return (MTLClearColor){ r, g, b, a }; }
@protocol MTLDevice, MTLTexture, MTLBuffer, MTLHeap, MTLCommandQueue, MTLCommandBuffer, MTLBlitCommandEncoder, MTLRenderCommandEncoder, MTLComputeCommandEncoder, MTLSamplerState, MTLLibrary, MTLRenderPipelineState, MTLComputePipelineState, MTLDepthStencilState, MTLFence, MTLSharedEvent, MTLEvent;
@class MTLTextureDescriptor;
@protocol MTLResource <NSObject>
@property (copy) NSString *label; @property (readonly) id<MTLDevice> device; @property (readonly) MTLCPUCacheMode cpuCacheMode; @property (readonly) MTLStorageMode storageMode; @property (readonly) MTLHazardTrackingMode hazardTrackingMode; @property (readonly) MTLResourceOptions resourceOptions;
@property (readonly) id<MTLHeap> heap; @property (readonly) NSUInteger heapOffset, allocatedSize; - (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)s;
@end
@protocol MTLBuffer <MTLResource>
@property (readonly) NSUInteger length; - (void *)contents; - (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)o bytesPerRow:(NSUInteger)r;
@end
@protocol MTLTexture <MTLResource>
@property (readonly) MTLTextureType textureType; @property (readonly) MTLPixelFormat pixelFormat; @property (readonly) NSUInteger width, height, depth, mipmapLevelCount, sampleCount, arrayLength; @property (readonly) MTLTextureUsage usage;
@property (readonly) IOSurfaceRef iosurface; @property (readonly) NSUInteger iosurfacePlane; @property (readonly) id<MTLTexture> parentTexture; @property (readonly) NSUInteger parentRelativeLevel, parentRelativeSlice; @property (readonly) id<MTLBuffer> buffer; @property (readonly) NSUInteger bufferOffset, bufferBytesPerRow;
@property (readonly, getter=isFramebufferOnly) BOOL framebufferOnly; @property (readonly) MTLTextureSwizzleChannels swizzle;
- (void)getBytes:(void *)b bytesPerRow:(NSUInteger)n bytesPerImage:(NSUInteger)i fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)l slice:(NSUInteger)s; - (void)getBytes:(void *)b bytesPerRow:(NSUInteger)n fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)l;
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)l slice:(NSUInteger)s withBytes:(const void *)b bytesPerRow:(NSUInteger)n bytesPerImage:(NSUInteger)i; - (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)l withBytes:(const void *)b bytesPerRow:(NSUInteger)n;
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f; - (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)t levels:(NSRange)l slices:(NSRange)s;
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)t levels:(NSRange)l slices:(NSRange)s swizzle:(MTLTextureSwizzleChannels)w;
@end
@interface MTLTextureDescriptor : NSObject <NSCopying>
@property MTLTextureType textureType; @property MTLPixelFormat pixelFormat; @property NSUInteger width, height, depth, mipmapLevelCount, sampleCount, arrayLength; @property MTLResourceOptions resourceOptions; @property MTLCPUCacheMode cpuCacheMode; @property MTLStorageMode storageMode;
@property MTLHazardTrackingMode hazardTrackingMode; @property MTLTextureUsage usage; @property BOOL allowGPUOptimizedContents; @property MTLTextureSwizzleChannels swizzle;
+ (MTLTextureDescriptor *)texture2DDescriptorWithPixelFormat:(MTLPixelFormat)f width:(NSUInteger)w height:(NSUInteger)h mipmapped:(BOOL)m;
@end
@interface MTLHeapDescriptor : NSObject <NSCopying>
@property NSUInteger size; @property MTLStorageMode storageMode; @property MTLCPUCacheMode cpuCacheMode; @property MTLHazardTrackingMode hazardTrackingMode; @property MTLResourceOptions resourceOptions; @property MTLHeapType type;
@end
@protocol MTLHeap <NSObject>
@property (copy) NSString *label; @property (readonly) NSUInteger size, usedSize, currentAllocatedSize; @property (readonly) MTLHeapType type; @property (readonly) MTLResourceOptions resourceOptions;
@end
@interface MTLSamplerDescriptor : NSObject <NSCopying>
@property MTLSamplerMinMagFilter minFilter, magFilter; @property MTLSamplerMipFilter mipFilter; @property NSUInteger maxAnisotropy; @property MTLSamplerAddressMode sAddressMode, tAddressMode, rAddressMode; @property MTLSamplerBorderColor borderColor;
@property BOOL normalizedCoordinates; @property float lodMinClamp, lodMaxClamp; @property BOOL lodAverage; @property MTLCompareFunction compareFunction; @property BOOL supportArgumentBuffers; @property (copy) NSString *label;
@end
@protocol MTLSamplerState <NSObject>
@property (readonly) NSString *label; @property (readonly) id<MTLDevice> device;
@end
@interface MTLStencilDescriptor : NSObject <NSCopying>
@property MTLCompareFunction stencilCompareFunction; @property MTLStencilOperation stencilFailureOperation, depthFailureOperation, depthStencilPassOperation; @property uint32_t readMask, writeMask;
@end
@interface MTLDepthStencilDescriptor : NSObject <NSCopying>
@property MTLCompareFunction depthCompareFunction; @property (getter=isDepthWriteEnabled) BOOL depthWriteEnabled; @property (copy) MTLStencilDescriptor *frontFaceStencil, *backFaceStencil; @property (copy) NSString *label;
@end
@protocol MTLDepthStencilState <NSObject>
@property (readonly) NSString *label;
@end
@protocol MTLFence <NSObject>
@property (copy) NSString *label;
@end
@protocol MTLEvent <NSObject>
@property (copy) NSString *label;
@end
@interface MTLSharedEventHandle : NSObject
@property (readonly) NSString *label;
@end
@interface MTLSharedEventListener : NSObject
@property (readonly) dispatch_queue_t dispatchQueue;
- (instancetype)initWithDispatchQueue:(dispatch_queue_t)q;
@end
typedef void (^MTLSharedEventNotificationBlock)(id<MTLSharedEvent> e, uint64_t v);
@protocol MTLSharedEvent <MTLEvent>
@property uint64_t signaledValue; - (void)notifyListener:(MTLSharedEventListener *)l atValue:(uint64_t)v block:(MTLSharedEventNotificationBlock)b; - (MTLSharedEventHandle *)newSharedEventHandle;
@end
@interface MTLFunctionConstant : NSObject
@property (readonly) NSString *name; @property (readonly) MTLDataType type; @property (readonly) NSUInteger index; @property (readonly) BOOL required;
@end
@interface MTLFunctionConstantValues : NSObject <NSCopying>
- (void)setConstantValue:(const void *)v type:(MTLDataType)t atIndex:(NSUInteger)i; - (void)setConstantValue:(const void *)v type:(MTLDataType)t withName:(NSString *)n; - (void)setConstantValues:(const void *)v type:(MTLDataType)t withRange:(NSRange)r;
@end
@interface MTLArgumentDescriptor : NSObject
+ (MTLArgumentDescriptor *)argumentDescriptor;
@property (nonatomic) MTLDataType dataType; @property (nonatomic) NSUInteger index, arrayLength, access, textureType, constantBlockAlignment;
@end
@protocol MTLArgumentEncoder <NSObject>
@property (readonly) id<MTLDevice> device; @property (copy) NSString *label; @property (readonly) NSUInteger encodedLength, alignment;
- (void)setArgumentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o; - (void)setArgumentBuffer:(id<MTLBuffer>)b startOffset:(NSUInteger)o arrayElement:(NSUInteger)i;
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i; - (void)setBuffers:(id<MTLBuffer> const *)b offsets:(const NSUInteger *)o withRange:(NSRange)r;
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i; - (void)setTextures:(id<MTLTexture> const *)t withRange:(NSRange)r;
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i; - (void)setSamplerStates:(id<MTLSamplerState> const *)s withRange:(NSRange)r;
- (void *)constantDataAtIndex:(NSUInteger)i; - (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)i;
@end
@protocol MTLFunction <NSObject>
@property (copy) NSString *label; @property (readonly) id<MTLDevice> device; @property (readonly) MTLFunctionType functionType; @property (readonly) NSString *name; @property (readonly) NSDictionary<NSString *, MTLFunctionConstant *> *functionConstantsDictionary;
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)i;
@end
@protocol MTLLibrary <NSObject>
@property (copy) NSString *label; @property (readonly) NSArray<NSString *> *functionNames; - (id<MTLFunction>)newFunctionWithName:(NSString *)n; - (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(MTLFunctionConstantValues *)v error:(NSError *__autoreleasing *)e;
@end
@interface MTLVertexBufferLayoutDescriptor : NSObject <NSCopying>
@property NSUInteger stride; @property MTLVertexStepFunction stepFunction; @property NSUInteger stepRate;
@end
@interface MTLVertexAttributeDescriptor : NSObject <NSCopying>
@property MTLVertexFormat format; @property NSUInteger offset, bufferIndex;
@end
#define LVARR(n, t) @interface n : NSObject \
- (t *)objectAtIndexedSubscript:(NSUInteger)i; - (void)setObject:(t *)o atIndexedSubscript:(NSUInteger)i; \
@end
LVARR(MTLVertexBufferLayoutDescriptorArray, MTLVertexBufferLayoutDescriptor)
LVARR(MTLVertexAttributeDescriptorArray, MTLVertexAttributeDescriptor)
@interface MTLVertexDescriptor : NSObject <NSCopying>
+ (MTLVertexDescriptor *)vertexDescriptor;
@property (readonly) MTLVertexBufferLayoutDescriptorArray *layouts; @property (readonly) MTLVertexAttributeDescriptorArray *attributes;
@end
@interface MTLRenderPipelineColorAttachmentDescriptor : NSObject <NSCopying>
@property MTLPixelFormat pixelFormat; @property (getter=isBlendingEnabled) BOOL blendingEnabled; @property MTLBlendFactor sourceRGBBlendFactor, destinationRGBBlendFactor, sourceAlphaBlendFactor, destinationAlphaBlendFactor; @property MTLBlendOperation rgbBlendOperation, alphaBlendOperation; @property MTLColorWriteMask writeMask;
@end
LVARR(MTLRenderPipelineColorAttachmentDescriptorArray, MTLRenderPipelineColorAttachmentDescriptor)
@interface MTLRenderPipelineDescriptor : NSObject <NSCopying>
@property (copy) NSString *label; @property (strong) id<MTLFunction> vertexFunction, fragmentFunction; @property (copy) MTLVertexDescriptor *vertexDescriptor; @property NSUInteger sampleCount, rasterSampleCount, inputPrimitiveTopology; @property (getter=isAlphaToCoverageEnabled) BOOL alphaToCoverageEnabled; @property (getter=isAlphaToOneEnabled) BOOL alphaToOneEnabled;
@property (getter=isRasterizationEnabled) BOOL rasterizationEnabled; @property (readonly) MTLRenderPipelineColorAttachmentDescriptorArray *colorAttachments; @property MTLPixelFormat depthAttachmentPixelFormat, stencilAttachmentPixelFormat;
@end
@protocol MTLRenderPipelineState <NSObject>
@property (readonly) NSString *label; @property (readonly) id<MTLDevice> device;
@end
@interface MTLComputePipelineDescriptor : NSObject <NSCopying>
@property (copy) NSString *label; @property (strong) id<MTLFunction> computeFunction; @property BOOL threadGroupSizeIsMultipleOfThreadExecutionWidth; @property NSUInteger maxTotalThreadsPerThreadgroup;
@end
@protocol MTLComputePipelineState <NSObject>
@property (readonly) NSString *label; @property (readonly) id<MTLDevice> device; @property (readonly) NSUInteger maxTotalThreadsPerThreadgroup, threadExecutionWidth, staticThreadgroupMemoryLength;
@end
@interface MTLRenderPipelineReflection : NSObject
@end
@interface MTLComputePipelineReflection : NSObject
@end
typedef MTLRenderPipelineReflection *__autoreleasing MTLAutoreleasedRenderPipelineReflection; typedef MTLComputePipelineReflection *__autoreleasing MTLAutoreleasedComputePipelineReflection;
typedef void (^MTLNewRenderPipelineStateCompletionHandler)(id<MTLRenderPipelineState> s, NSError *e); typedef void (^MTLNewRenderPipelineStateWithReflectionCompletionHandler)(id<MTLRenderPipelineState> s, MTLRenderPipelineReflection *r, NSError *e);
typedef void (^MTLNewComputePipelineStateCompletionHandler)(id<MTLComputePipelineState> s, NSError *e); typedef void (^MTLNewComputePipelineStateWithReflectionCompletionHandler)(id<MTLComputePipelineState> s, MTLComputePipelineReflection *r, NSError *e);
typedef void (^MTLNewLibraryCompletionHandler)(id<MTLLibrary> l, NSError *e);
@interface MTLRenderPassAttachmentDescriptor : NSObject <NSCopying>
@property (strong) id<MTLTexture> texture; @property NSUInteger level, slice, depthPlane; @property (strong) id<MTLTexture> resolveTexture; @property NSUInteger resolveLevel, resolveSlice, resolveDepthPlane; @property MTLLoadAction loadAction; @property MTLStoreAction storeAction; @property MTLStoreActionOptions storeActionOptions;
@end
@interface MTLRenderPassColorAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
@property MTLClearColor clearColor;
@end
@interface MTLRenderPassDepthAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
@property double clearDepth;
@end
@interface MTLRenderPassStencilAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
@property uint32_t clearStencil;
@end
LVARR(MTLRenderPassColorAttachmentDescriptorArray, MTLRenderPassColorAttachmentDescriptor)
@interface MTLRenderPassDescriptor : NSObject <NSCopying>
+ (MTLRenderPassDescriptor *)renderPassDescriptor;
@property (readonly) MTLRenderPassColorAttachmentDescriptorArray *colorAttachments; @property (copy) MTLRenderPassDepthAttachmentDescriptor *depthAttachment; @property (copy) MTLRenderPassStencilAttachmentDescriptor *stencilAttachment;
@property NSUInteger renderTargetArrayLength, renderTargetWidth, renderTargetHeight, defaultRasterSampleCount, tileWidth, tileHeight, imageblockSampleLength; @property (strong) id<MTLBuffer> visibilityResultBuffer;
@end
@interface MTLComputePassDescriptor : NSObject
@property MTLDispatchType dispatchType;
@end
@interface MTLBlitPassDescriptor : NSObject
@end
@interface MTLCommandBufferDescriptor : NSObject
@property BOOL retainedReferences; @property MTLCommandBufferErrorOption errorOptions;
@end
@interface MTLCompileOptions : NSObject
@end
@protocol MTLDrawable;
typedef void (^MTLDrawablePresentedHandler)(id<MTLDrawable> d);
@protocol MTLDrawable <NSObject>
- (void)present; - (void)presentAtTime:(CFTimeInterval)t; - (void)presentAfterMinimumDuration:(CFTimeInterval)t; - (void)addPresentedHandler:(MTLDrawablePresentedHandler)b; @property (readonly) CFTimeInterval presentedTime; @property (readonly) NSUInteger drawableID;
@end
@protocol MTLCommandEncoder <NSObject>
@property (readonly) id<MTLDevice> device; @property (copy) NSString *label; - (void)endEncoding;
@end
@protocol MTLBlitCommandEncoder <MTLCommandEncoder>
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id<MTLBuffer>)b destinationOffset:(NSUInteger)d destinationBytesPerRow:(NSUInteger)r destinationBytesPerImage:(NSUInteger)i options:(MTLBlitOption)p;
- (void)copyFromBuffer:(id<MTLBuffer>)b sourceOffset:(NSUInteger)f sourceBytesPerRow:(NSUInteger)r sourceBytesPerImage:(NSUInteger)i sourceSize:(MTLSize)z toTexture:(id<MTLTexture>)t destinationSlice:(NSUInteger)s destinationLevel:(NSUInteger)l destinationOrigin:(MTLOrigin)o options:(MTLBlitOption)p;
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id<MTLBuffer>)b destinationOffset:(NSUInteger)d destinationBytesPerRow:(NSUInteger)r destinationBytesPerImage:(NSUInteger)i;
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toTexture:(id<MTLTexture>)t destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)d;
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)o sourceBytesPerRow:(NSUInteger)r sourceBytesPerImage:(NSUInteger)i sourceSize:(MTLSize)z toTexture:(id<MTLTexture>)t destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)d;
- (void)generateMipmapsForTexture:(id<MTLTexture>)t;
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)o toBuffer:(id<MTLBuffer>)b destinationOffset:(NSUInteger)d size:(NSUInteger)n;
- (void)copyFromTexture:(id<MTLTexture>)s toTexture:(id<MTLTexture>)d;
@end
@protocol MTLRenderCommandEncoder <MTLCommandEncoder>
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)p; - (void)setDepthStencilState:(id<MTLDepthStencilState>)d;
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i; - (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i;
- (void)setVertexBytes:(const void *)b length:(NSUInteger)n atIndex:(NSUInteger)i; - (void)setFragmentBytes:(const void *)b length:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i; - (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i;
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i;
- (void)setFrontFacingWinding:(MTLWinding)w; - (void)setCullMode:(MTLCullMode)c; - (void)setScissorRect:(MTLScissorRect)r;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b
	indexBufferOffset:(NSUInteger)o;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i;
- (void)drawPrimitives:(MTLPrimitiveType)p indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)i indexBufferOffset:(NSUInteger)io indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o;
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)s vertexCount:(NSUInteger)c instanceCount:(NSUInteger)n baseInstance:(NSUInteger)b;
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)o; - (void)useResource:(id)r usage:(MTLResourceUsage)u;
@end
@protocol MTLParallelRenderCommandEncoder <MTLCommandEncoder>
- (id<MTLRenderCommandEncoder>)renderCommandEncoder;
@end
@protocol MTLComputeCommandEncoder <MTLCommandEncoder>
- (void)setComputePipelineState:(id<MTLComputePipelineState>)p; - (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i; - (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i;
- (void)setBytes:(const void *)b length:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)dispatchThreadgroups:(MTLSize)g threadsPerThreadgroup:(MTLSize)t;
- (void)dispatchThreads:(MTLSize)n threadsPerThreadgroup:(MTLSize)t;
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o threadsPerThreadgroup:(MTLSize)t; - (void)useResource:(id)r usage:(MTLResourceUsage)u;
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i;
@end
typedef void (^MTLCommandBufferHandler)(id<MTLCommandBuffer> b);
@protocol MTLCommandBuffer <NSObject>
@property (readonly) id<MTLDevice> device; @property (readonly) id<MTLCommandQueue> commandQueue; @property (copy) NSString *label; @property (readonly) MTLCommandBufferStatus status; @property (readonly) NSError *error;
- (void)enqueue; - (void)commit; - (void)addScheduledHandler:(MTLCommandBufferHandler)b; - (void)addCompletedHandler:(MTLCommandBufferHandler)b; - (void)waitUntilScheduled; - (void)waitUntilCompleted; - (void)presentDrawable:(id<MTLDrawable>)d;
- (id<MTLBlitCommandEncoder>)blitCommandEncoder; - (id<MTLComputeCommandEncoder>)computeCommandEncoder; - (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d;
- (id<MTLParallelRenderCommandEncoder>)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d;
@property (readonly) CFTimeInterval GPUStartTime, GPUEndTime; - (void)encodeWaitForEvent:(id<MTLEvent>)e value:(uint64_t)v; - (void)encodeSignalEvent:(id<MTLEvent>)e value:(uint64_t)v;
@end
@protocol MTLCommandQueue <NSObject>
@property (copy) NSString *label; @property (readonly) id<MTLDevice> device; - (id<MTLCommandBuffer>)commandBuffer; - (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences;
@end
@protocol MTLDevice <NSObject>
@property (readonly) NSString *name; @property (readonly) uint64_t registryID; - (id<MTLCommandQueue>)newCommandQueue; - (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d; - (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(struct __IOSurface *)s plane:(NSUInteger)p; - (id<MTLBuffer>)newBufferWithLength:(NSUInteger)n options:(MTLResourceOptions)o; - (id<MTLBuffer>)newBufferWithBytes:(const void *)b length:(NSUInteger)n options:(MTLResourceOptions)o;
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)u error:(NSError *__autoreleasing *)e; - (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)d error:(NSError *__autoreleasing *)e; - (id<MTLLibrary>)newDefaultLibrary; - (id<MTLLibrary>)newLibraryWithSource:(NSString *)s options:(MTLCompileOptions *)o error:(NSError *__autoreleasing *)e; - (id<MTLLibrary>)newLibraryWithFile:(NSString *)p error:(NSError *__autoreleasing *)e;
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o reflection:(MTLAutoreleasedRenderPipelineReflection *)r error:(NSError *__autoreleasing *)e;
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f options:(MTLPipelineOption)o reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError *__autoreleasing *)e;
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError *__autoreleasing *)e; - (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f error:(NSError *__autoreleasing *)e;
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d; - (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d; - (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d;
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)p length:(NSUInteger)n options:(MTLResourceOptions)o deallocator:(void (^)(void *p, NSUInteger n))d; - (id<MTLSharedEvent>)newSharedEvent;
- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)a;
@end
id<MTLDevice> MTLCreateSystemDefaultDevice(void) __attribute__((ns_returns_retained));
