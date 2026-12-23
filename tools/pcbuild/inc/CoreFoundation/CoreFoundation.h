#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef const void *CFTypeRef; typedef const struct __CFString *CFStringRef; typedef const struct __CFNumber *CFNumberRef; typedef const struct __CFAllocator *CFAllocatorRef; typedef const struct __CFBoolean *CFBooleanRef;
typedef const struct __CFDictionary *CFDictionaryRef; typedef struct __CFDictionary *CFMutableDictionaryRef; typedef const struct __CFArray *CFArrayRef; typedef long CFIndex; typedef unsigned long CFTypeID; typedef double CFTimeInterval, CFAbsoluteTime; typedef unsigned char Boolean;
#ifdef __cplusplus
extern "C" {
#endif
CFTypeRef CFRetain(CFTypeRef); void CFRelease(CFTypeRef); CFAbsoluteTime CFAbsoluteTimeGetCurrent(void); CFTypeID CFGetTypeID(CFTypeRef); CFIndex CFGetRetainCount(CFTypeRef); CFTypeID CFNumberGetTypeID(void);
extern const CFBooleanRef kCFBooleanTrue, kCFBooleanFalse; Boolean CFBooleanGetValue(CFBooleanRef); CFTypeID CFBooleanGetTypeID(void); extern const CFAllocatorRef kCFAllocatorDefault;
enum { kCFNumberSInt32Type = 3, kCFNumberSInt64Type = 4, kCFNumberIntType = 9, kCFNumberDoubleType = 13 }; typedef CFIndex CFNumberType;
typedef struct __CFDictionaryKeyCallBacks CFDictionaryKeyCallBacks; typedef struct __CFDictionaryValueCallBacks CFDictionaryValueCallBacks;
extern const CFDictionaryKeyCallBacks kCFTypeDictionaryKeyCallBacks; extern const CFDictionaryValueCallBacks kCFTypeDictionaryValueCallBacks;
CFNumberRef CFNumberCreate(CFAllocatorRef, CFNumberType, const void *); Boolean CFNumberGetValue(CFNumberRef, CFNumberType, void *);
CFMutableDictionaryRef CFDictionaryCreateMutable(CFAllocatorRef, CFIndex, const CFDictionaryKeyCallBacks *, const CFDictionaryValueCallBacks *);
void CFDictionarySetValue(CFMutableDictionaryRef, const void *, const void *); const void *CFDictionaryGetValue(CFDictionaryRef, const void *);
CFIndex CFDictionaryGetCount(CFDictionaryRef); CFTypeID CFDictionaryGetTypeID(void); Boolean CFDictionaryContainsKey(CFDictionaryRef, const void *);
enum { kCFStringEncodingUTF8 = 0x08000100 }; typedef uint32_t CFStringEncoding; CFStringRef CFCopyDescription(CFTypeRef);
Boolean CFStringGetCString(CFStringRef, char *, CFIndex, CFStringEncoding); CFStringRef CFStringCreateWithCString(CFAllocatorRef, const char *, CFStringEncoding);
#define CFSTR(s) ((CFStringRef)__builtin___CFStringMakeConstantString("" s ""))
#ifdef __cplusplus
}
#endif
