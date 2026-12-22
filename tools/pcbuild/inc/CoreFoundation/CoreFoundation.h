#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef const void *CFTypeRef; typedef const struct __CFString *CFStringRef; typedef const struct __CFNumber *CFNumberRef; typedef const struct __CFAllocator *CFAllocatorRef; typedef const struct __CFBoolean *CFBooleanRef;
typedef const struct __CFDictionary *CFDictionaryRef; typedef struct __CFDictionary *CFMutableDictionaryRef; typedef const struct __CFArray *CFArrayRef; typedef long CFIndex; typedef unsigned long CFTypeID; typedef double CFTimeInterval, CFAbsoluteTime; typedef unsigned char Boolean;
#ifdef __cplusplus
extern "C" {
#endif
CFTypeRef CFRetain(CFTypeRef); void CFRelease(CFTypeRef); CFAbsoluteTime CFAbsoluteTimeGetCurrent(void); CFTypeID CFGetTypeID(CFTypeRef); CFIndex CFGetRetainCount(CFTypeRef); CFTypeID CFNumberGetTypeID(void);
extern const CFBooleanRef kCFBooleanTrue, kCFBooleanFalse;
#define CFSTR(s) ((CFStringRef)__builtin___CFStringMakeConstantString("" s ""))
#ifdef __cplusplus
}
#endif
