/* the declarations LVMetal needs, written by hand (nothing of Apple's SDK), for building it on the PC */
#pragma once
#include <objc/NSObject.h>
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <dispatch/dispatch.h>
#include <CoreFoundation/CoreFoundation.h>
#define NS_ASSUME_NONNULL_BEGIN
#define NS_ASSUME_NONNULL_END
#ifndef MAX
#define MAX(a, b) ({ __typeof__(a) _a = (a); __typeof__(b) _b = (b); _a > _b ? _a : _b; })
#endif
#ifndef MIN
#define MIN(a, b) ({ __typeof__(a) _a = (a); __typeof__(b) _b = (b); _a < _b ? _a : _b; })
#endif
#ifndef NS_ENUM_COMPARISON
#define NS_ENUM_COMPARISON
typedef NSInteger NSComparisonResult; enum { NSOrderedAscending = -1L, NSOrderedSame, NSOrderedDescending };
#endif
typedef NSComparisonResult (^NSComparator)(id a, id b);
typedef double NSTimeInterval;
typedef struct _NSRange { NSUInteger location, length; } NSRange;
static inline NSRange NSMakeRange(NSUInteger l, NSUInteger n) { return (NSRange){ l, n }; }
static inline NSUInteger NSMaxRange(NSRange r) { return r.location + r.length; }
enum { NSNotFound = 0x7fffffffffffffffL };
typedef struct { unsigned long state; id __unsafe_unretained *itemsPtr; unsigned long *mutationsPtr; unsigned long extra[5]; } NSFastEnumerationState;
@protocol NSFastEnumeration
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)s objects:(id __unsafe_unretained [])b count:(NSUInteger)n;
@end
@protocol NSCopying
- (id)copyWithZone:(struct _NSZone *)z;
@end
@class NSString, NSError, NSData, NSArray<T>, NSDictionary<K, V>, NSMethodSignature, NSInvocation, NSDate, NSURL;
@interface NSObject (lvsdk)
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s; - (void)forwardInvocation:(NSInvocation *)i;
- (NSMethodSignature *)forwardingTargetForSelector:(SEL)s;
- (id)valueForKey:(NSString *)k; - (void)setValue:(id)v forKey:(NSString *)k;
+ (BOOL)instancesRespondToSelector:(SEL)s;
@end
typedef NSUInteger NSStringEncoding; enum { NSASCIIStringEncoding = 1, NSUTF8StringEncoding = 4 };
@interface NSString : NSObject <NSCopying>
@property (readonly) const char *UTF8String; @property (readonly) NSUInteger length; @property (readonly) NSString *lastPathComponent;
@property (readonly) int intValue; @property (readonly) NSInteger integerValue; @property (readonly) double doubleValue;
@property (readonly) NSString *lowercaseString, *stringByDeletingLastPathComponent, *pathExtension, *stringByDeletingPathExtension;
+ (instancetype)string; + (instancetype)stringWithFormat:(NSString *)f, ... __attribute__((format(__NSString__, 1, 2)));
+ (instancetype)stringWithUTF8String:(const char *)s; - (instancetype)initWithUTF8String:(const char *)s;
- (instancetype)initWithFormat:(NSString *)f, ... __attribute__((format(__NSString__, 1, 2)));
- (instancetype)initWithBytes:(const void *)b length:(NSUInteger)n encoding:(NSStringEncoding)e;
- (instancetype)initWithData:(NSData *)d encoding:(NSStringEncoding)e;
- (NSString *)stringByAppendingString:(NSString *)s; - (NSString *)stringByAppendingPathComponent:(NSString *)s;
- (NSString *)stringByAppendingFormat:(NSString *)f, ... __attribute__((format(__NSString__, 1, 2)));
- (BOOL)isEqualToString:(NSString *)s; - (BOOL)hasPrefix:(NSString *)s; - (BOOL)hasSuffix:(NSString *)s; - (BOOL)containsString:(NSString *)s;
- (NSArray<NSString *> *)componentsSeparatedByString:(NSString *)s; - (NSData *)dataUsingEncoding:(NSStringEncoding)e;
- (NSString *)substringToIndex:(NSUInteger)i; - (NSString *)substringFromIndex:(NSUInteger)i; - (NSRange)rangeOfString:(NSString *)s;
- (NSComparisonResult)compare:(NSString *)s; @property (readonly) const char *fileSystemRepresentation; + (instancetype)stringWithString:(NSString *)s;
- (NSString *)stringByReplacingOccurrencesOfString:(NSString *)a withString:(NSString *)b;
- (BOOL)writeToFile:(NSString *)p atomically:(BOOL)a encoding:(NSStringEncoding)e error:(NSError *__autoreleasing *)r;
@end
@interface NSConstantString : NSString
@end
@interface NSMutableString : NSString
- (void)appendString:(NSString *)s; - (void)appendFormat:(NSString *)f, ... __attribute__((format(__NSString__, 1, 2)));
+ (instancetype)stringWithCapacity:(NSUInteger)n;
@end
@interface NSValue : NSObject <NSCopying>
@property (readonly) void *pointerValue; + (NSValue *)valueWithPointer:(const void *)p; @property (readonly) const char *objCType;
@end
@interface NSNumber : NSValue
@property (readonly) int intValue; @property (readonly) unsigned unsignedIntValue; @property (readonly) NSInteger integerValue;
@property (readonly) NSUInteger unsignedIntegerValue; @property (readonly) BOOL boolValue; @property (readonly) double doubleValue; @property (readonly) float floatValue;
@property (readonly) unsigned long long unsignedLongLongValue; @property (readonly) long long longLongValue; @property (readonly) unsigned long unsignedLongValue;
@property (readonly) long longValue; @property (readonly) unsigned char unsignedCharValue; @property (readonly) NSString *stringValue;
+ (NSNumber *)numberWithChar:(char)v; + (NSNumber *)numberWithUnsignedChar:(unsigned char)v; + (NSNumber *)numberWithShort:(short)v; + (NSNumber *)numberWithUnsignedShort:(unsigned short)v;
+ (NSNumber *)numberWithInt:(int)v; + (NSNumber *)numberWithUnsignedInt:(unsigned)v; + (NSNumber *)numberWithLong:(long)v; + (NSNumber *)numberWithUnsignedLong:(unsigned long)v;
+ (NSNumber *)numberWithLongLong:(long long)v; + (NSNumber *)numberWithUnsignedLongLong:(unsigned long long)v; + (NSNumber *)numberWithFloat:(float)v; + (NSNumber *)numberWithDouble:(double)v;
+ (NSNumber *)numberWithBool:(BOOL)v; + (NSNumber *)numberWithInteger:(NSInteger)v; + (NSNumber *)numberWithUnsignedInteger:(NSUInteger)v;
- (NSComparisonResult)compare:(NSNumber *)n;
@end
@interface NSConstantIntegerNumber : NSNumber
@end
@interface NSConstantDoubleNumber : NSNumber
@end
@interface NSConstantFloatNumber : NSNumber
@end
@interface NSNull : NSObject
+ (NSNull *)null;
@end
@interface NSEnumerator<T> : NSObject <NSFastEnumeration>
- (T)nextObject;
@end
@interface NSArray<__covariant T> : NSObject <NSCopying, NSFastEnumeration>
@property (readonly) NSUInteger count; @property (readonly) T firstObject, lastObject;
+ (instancetype)array; + (instancetype)arrayWithObjects:(const T [])o count:(NSUInteger)n; + (instancetype)arrayWithObject:(T)o; + (instancetype)arrayWithArray:(NSArray<T> *)a;
- (T)objectAtIndex:(NSUInteger)i; - (T)objectAtIndexedSubscript:(NSUInteger)i; - (BOOL)containsObject:(T)o; - (NSUInteger)indexOfObjectIdenticalTo:(T)o; - (NSUInteger)indexOfObject:(T)o;
- (NSString *)componentsJoinedByString:(NSString *)s; - (NSArray<T> *)subarrayWithRange:(NSRange)r; - (NSArray<T> *)arrayByAddingObject:(T)o;
- (NSArray<T> *)sortedArrayUsingComparator:(NSComparator)c; - (NSArray<T> *)sortedArrayUsingSelector:(SEL)s; - (id)mutableCopy;
+ (instancetype)arrayWithObjects:(T)o, ... __attribute__((sentinel(0, 1))); - (NSEnumerator<T> *)reverseObjectEnumerator;
@end
@interface NSMutableArray<T> : NSArray<T>
+ (instancetype)arrayWithCapacity:(NSUInteger)n;
- (void)addObject:(T)o; - (void)addObjectsFromArray:(NSArray<T> *)a; - (void)removeAllObjects; - (void)removeObjectAtIndex:(NSUInteger)i; - (void)removeObjectIdenticalTo:(T)o; - (void)removeObject:(T)o;
- (void)removeObjectsInRange:(NSRange)r; - (void)setObject:(T)o atIndexedSubscript:(NSUInteger)i; - (void)insertObject:(T)o atIndex:(NSUInteger)i; - (void)removeLastObject; - (void)removeObjectsInArray:(NSArray<T> *)a;
- (void)replaceObjectAtIndex:(NSUInteger)i withObject:(T)o; - (void)sortUsingComparator:(NSComparator)c;
@end
@interface NSHashTable<T> : NSObject <NSFastEnumeration>
+ (NSHashTable<T> *)weakObjectsHashTable; - (void)addObject:(T)o; - (void)removeObject:(T)o;
@property (readonly) NSUInteger count; @property (readonly, copy) NSArray<T> *allObjects;
@end
@interface NSSet<__covariant T> : NSObject <NSCopying, NSFastEnumeration>
@property (readonly) NSUInteger count; - (BOOL)containsObject:(T)o; + (instancetype)set;
@end
@interface NSMutableSet<T> : NSSet<T>
- (void)addObject:(T)o; - (void)removeObject:(T)o; - (void)removeAllObjects;
@end
@interface NSDictionary<__covariant K, __covariant V> : NSObject <NSCopying, NSFastEnumeration>
@property (readonly) NSUInteger count; @property (readonly) NSArray<K> *allKeys; @property (readonly) NSArray<V> *allValues;
+ (instancetype)dictionary; + (instancetype)dictionaryWithObjects:(const V [])o forKeys:(const K<NSCopying> [])k count:(NSUInteger)n;
+ (instancetype)dictionaryWithContentsOfFile:(NSString *)p;
- (V)objectForKey:(K)k; - (V)objectForKeyedSubscript:(K)k; - (NSArray<K> *)keysSortedByValueUsingComparator:(NSComparator)c;
- (void)enumerateKeysAndObjectsUsingBlock:(void (^)(K k, V v, BOOL *stop))b; - (id)mutableCopy;
@end
@interface NSMutableDictionary<K, V> : NSDictionary<K, V>
- (void)setObject:(V)o forKey:(K<NSCopying>)k; - (void)setObject:(V)o forKeyedSubscript:(K<NSCopying>)k; - (void)removeObjectForKey:(K)k; - (void)removeAllObjects;
+ (instancetype)dictionaryWithCapacity:(NSUInteger)n; - (void)addEntriesFromDictionary:(NSDictionary<K, V> *)d;
@end
typedef NSUInteger NSDataReadingOptions, NSDataWritingOptions; enum { NSDataReadingMappedIfSafe = 1, NSDataReadingUncached = 2, NSDataReadingMappedAlways = 8, NSDataWritingAtomic = 1 };
@interface NSData : NSObject <NSCopying>
@property (readonly) const void *bytes; @property (readonly) NSUInteger length;
+ (instancetype)data; + (instancetype)dataWithBytes:(const void *)b length:(NSUInteger)n; + (instancetype)dataWithBytesNoCopy:(void *)b length:(NSUInteger)n;
+ (instancetype)dataWithBytesNoCopy:(void *)b length:(NSUInteger)n freeWhenDone:(BOOL)f; + (instancetype)dataWithData:(NSData *)d;
+ (instancetype)dataWithContentsOfFile:(NSString *)p; + (instancetype)dataWithContentsOfURL:(NSURL *)u options:(NSDataReadingOptions)o error:(NSError *__autoreleasing *)e; + (instancetype)dataWithContentsOfFile:(NSString *)p options:(NSDataReadingOptions)o error:(NSError *__autoreleasing *)e;
- (instancetype)initWithBytesNoCopy:(void *)b length:(NSUInteger)n deallocator:(void (^)(void *b, NSUInteger n))d;
- (BOOL)writeToFile:(NSString *)p atomically:(BOOL)a; - (BOOL)writeToFile:(NSString *)p options:(NSDataWritingOptions)o error:(NSError *__autoreleasing *)e;
- (NSData *)subdataWithRange:(NSRange)r; - (BOOL)isEqualToData:(NSData *)d; - (void)getBytes:(void *)b length:(NSUInteger)n; - (void)getBytes:(void *)b range:(NSRange)r; - (id)mutableCopy;
@end
@interface NSMutableData : NSData
@property (readonly) void *mutableBytes; @property NSUInteger length;
+ (instancetype)dataWithLength:(NSUInteger)n; + (instancetype)dataWithCapacity:(NSUInteger)n; - (void)appendBytes:(const void *)b length:(NSUInteger)n; - (void)appendData:(NSData *)d;
- (void)replaceBytesInRange:(NSRange)r withBytes:(const void *)b;
@end
@interface NSURL : NSObject <NSCopying>
@property (readonly) NSString *path; @property (readonly) NSString *absoluteString; + (instancetype)fileURLWithPath:(NSString *)p; @property (readonly) const char *fileSystemRepresentation;
@end
@interface NSError : NSObject <NSCopying>
@property (readonly) NSString *localizedDescription, *domain; @property (readonly) NSInteger code; @property (readonly) NSDictionary *userInfo;
+ (instancetype)errorWithDomain:(NSString *)d code:(NSInteger)c userInfo:(NSDictionary *)u;
@end
@interface NSException : NSObject <NSCopying>
@property (readonly) NSString *name, *reason; @property (readonly) NSArray<NSString *> *callStackSymbols; @property (readonly) NSArray<NSNumber *> *callStackReturnAddresses;
@end
typedef void NSUncaughtExceptionHandler(NSException *e);
NSUncaughtExceptionHandler *NSGetUncaughtExceptionHandler(void); void NSSetUncaughtExceptionHandler(NSUncaughtExceptionHandler *h);
NSString *NSTemporaryDirectory(void); NSString *NSStringFromClass(Class c); NSString *NSStringFromSelector(SEL s); void NSLog(NSString *f, ...); NSString *NSHomeDirectory(void);
@interface NSMethodSignature : NSObject
@property (readonly) NSUInteger numberOfArguments, methodReturnLength, frameLength; @property (readonly) const char *methodReturnType __attribute__((objc_returns_inner_pointer));
+ (NSMethodSignature *)signatureWithObjCTypes:(const char *)t; - (const char *)getArgumentTypeAtIndex:(NSUInteger)i __attribute__((objc_returns_inner_pointer));
@end
@interface NSInvocation : NSObject
@property (readonly) NSMethodSignature *methodSignature; @property SEL selector; @property id target;
- (void)setReturnValue:(void *)p; - (void)getReturnValue:(void *)p; - (void)getArgument:(void *)p atIndex:(NSInteger)i; - (void)setArgument:(void *)p atIndex:(NSInteger)i; - (void)invoke;
@end
@interface NSBundle : NSObject
@property (readonly) NSString *bundlePath, *bundleIdentifier, *resourcePath, *executablePath; @property (readonly, getter=isLoaded) BOOL loaded; + (NSBundle *)mainBundle; + (NSBundle *)bundleWithPath:(NSString *)p; + (NSBundle *)bundleForClass:(Class)c;
- (NSString *)pathForResource:(NSString *)n ofType:(NSString *)t; - (NSURL *)URLForResource:(NSString *)n withExtension:(NSString *)t; - (BOOL)loadAndReturnError:(NSError *__autoreleasing *)e; - (Class)classNamed:(NSString *)n;
- (BOOL)preflightAndReturnError:(NSError *__autoreleasing *)e; - (BOOL)load; @property (readonly) Class principalClass;
@end
@interface NSFileManager : NSObject
@property (class, readonly) NSFileManager *defaultManager;
- (NSArray<NSString *> *)contentsOfDirectoryAtPath:(NSString *)p error:(NSError *__autoreleasing *)e; - (BOOL)removeItemAtPath:(NSString *)p error:(NSError *__autoreleasing *)e; - (BOOL)fileExistsAtPath:(NSString *)p;
- (NSDictionary *)attributesOfItemAtPath:(NSString *)p error:(NSError *__autoreleasing *)e;
- (BOOL)createDirectoryAtPath:(NSString *)p withIntermediateDirectories:(BOOL)w attributes:(NSDictionary *)a error:(NSError *__autoreleasing *)e; - (BOOL)moveItemAtPath:(NSString *)a toPath:(NSString *)b error:(NSError *__autoreleasing *)e;
@end
@protocol NSLocking
- (void)lock; - (void)unlock;
@end
@interface NSLock : NSObject <NSLocking>
- (BOOL)tryLock;
@end
@interface NSCondition : NSObject <NSLocking>
- (void)wait; - (BOOL)waitUntilDate:(NSDate *)d; - (void)signal; - (void)broadcast;
@end
@interface NSThread : NSObject
@property (class, readonly) BOOL isMainThread; @property (class, readonly) NSThread *currentThread; @property (readonly) NSString *name; + (void)sleepForTimeInterval:(NSTimeInterval)t;
@property (class, readonly) NSArray<NSString *> *callStackSymbols;
@end
@interface NSDate : NSObject <NSCopying>
@property (class, readonly) NSDate *distantFuture; + (instancetype)dateWithTimeIntervalSinceNow:(NSTimeInterval)t; + (instancetype)date; @property (readonly) NSTimeInterval timeIntervalSinceNow;
@end
