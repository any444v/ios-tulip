#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
typedef struct __IOSurface *IOSurfaceRef; typedef uint32_t IOSurfaceID; typedef uint32_t IOSurfaceLockOptions;
extern const CFStringRef kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfacePixelFormat, kIOSurfaceBytesPerRow, kIOSurfaceBytesPerElement, kIOSurfaceAllocSize;
enum { kIOSurfaceLockReadOnly = 1, kIOSurfaceLockAvoidSync = 2 };
IOSurfaceRef IOSurfaceCreate(CFDictionaryRef); IOSurfaceRef IOSurfaceLookup(IOSurfaceID); IOSurfaceID IOSurfaceGetID(IOSurfaceRef); uint32_t IOSurfaceGetSeed(IOSurfaceRef);
kern_return_t IOSurfaceLock(IOSurfaceRef, IOSurfaceLockOptions, uint32_t *); kern_return_t IOSurfaceUnlock(IOSurfaceRef, IOSurfaceLockOptions, uint32_t *);
size_t IOSurfaceGetAllocSize(IOSurfaceRef); size_t IOSurfaceGetWidth(IOSurfaceRef); size_t IOSurfaceGetHeight(IOSurfaceRef); size_t IOSurfaceGetBytesPerElement(IOSurfaceRef); size_t IOSurfaceGetBytesPerRow(IOSurfaceRef);
void *IOSurfaceGetBaseAddress(IOSurfaceRef); uint32_t IOSurfaceGetPixelFormat(IOSurfaceRef); size_t IOSurfaceGetPlaneCount(IOSurfaceRef); size_t IOSurfaceGetWidthOfPlane(IOSurfaceRef, size_t); size_t IOSurfaceGetHeightOfPlane(IOSurfaceRef, size_t);
size_t IOSurfaceGetBytesPerRowOfPlane(IOSurfaceRef, size_t); void *IOSurfaceGetBaseAddressOfPlane(IOSurfaceRef, size_t); void IOSurfaceSetValue(IOSurfaceRef, CFStringRef, CFTypeRef); CFTypeRef IOSurfaceCopyValue(IOSurfaceRef, CFStringRef);
Boolean IOSurfaceIsInUse(IOSurfaceRef); int32_t IOSurfaceGetUseCount(IOSurfaceRef); void IOSurfaceIncrementUseCount(IOSurfaceRef); void IOSurfaceDecrementUseCount(IOSurfaceRef);
