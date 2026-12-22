#pragma once
#include <Foundation/Foundation.h>
#include <Metal/Metal.h>
typedef struct { double x, y; } CGPoint; typedef struct { double width, height; } CGSize; typedef struct { CGPoint origin; CGSize size; } CGRect;
CFTimeInterval CACurrentMediaTime(void);
@interface CALayer : NSObject
@property CGRect bounds, frame; @property float opacity; @property BOOL hidden; @property double contentsScale; @property id contents; @property (readonly) CALayer *superlayer; @property (copy) NSArray<CALayer *> *sublayers; @property id delegate; @property (copy) NSString *name;
@property (getter=isHidden) BOOL lvHidden_unused;
@end
@protocol CAMetalDrawable <MTLDrawable>
@property (readonly) id<MTLTexture> texture;
@end
@interface CAMetalLayer : CALayer
@property id<MTLDevice> device; @property MTLPixelFormat pixelFormat; @property CGSize drawableSize; @property BOOL framebufferOnly, presentsWithTransaction;
@end
