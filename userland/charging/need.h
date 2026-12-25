/* what tools/pcbuild's small headers lack, for a build without Apple's SDK */
#pragma once
#if !__has_include(<Foundation/NSTimer.h>)
typedef const void *CFPropertyListRef;
extern void CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef domain);
extern Boolean CFPreferencesAppSynchronize(CFStringRef domain);
static inline id
CFBridgingRelease(const void *x)
{
	return (__bridge_transfer id)x;
}
@interface NSArray (Need)
- (NSArray *)arrayByAddingObjectsFromArray:(NSArray *)more;
@end
@interface NSLocale : NSObject
+ (NSArray<NSString *> *)preferredLanguages;
@end
@interface NSTimer : NSObject
+ (NSTimer *)scheduledTimerWithTimeInterval:(double)seconds target:(id)target selector:(SEL)selector userInfo:(id)info repeats:(BOOL)repeats;
@end
#endif
