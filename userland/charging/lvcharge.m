/*
 * lvcharge: the charger's settings kept in com.tulip.charging, given to the kernel (xnu patch 2056) at boot.
 * lvcharge            put them in force
 * lvcharge show       what the power source says
 * lvcharge KEY VALUE  one property by hand (a number)
 */
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import "need.h"
#include <mach/mach.h>

#define FILE_NAME       @"/var/mobile/Library/Preferences/com.tulip.charging.plist"

int
main(int argc, char **argv)
{
	@autoreleasepool {
		io_service_t s = IO_OBJECT_NULL;
		for (int i = 0; i < 30 && s == IO_OBJECT_NULL; i++) {
			if (i != 0) {
				sleep(1);
			}
			s = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOPMPowerSource"));
		}
		if (s == IO_OBJECT_NULL) {
			fprintf(stderr, "lvcharge: no power source\n");
			return 1;
		}
		if (argc == 2 && strcmp(argv[1], "show") == 0) {
			CFMutableDictionaryRef d = NULL;
			IORegistryEntryCreateCFProperties(s, &d, kCFAllocatorDefault, 0);
			NSDictionary *all = CFBridgingRelease(d);
			for (NSString *k in [all.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
				printf("%s = %s\n", k.UTF8String, [all[k] description].UTF8String);
			}
			return 0;
		}
		NSMutableDictionary *want = [NSMutableDictionary dictionary];
		if (argc == 3) {
			want[@(argv[1])] = @(atoi(argv[2]));
		} else {
			NSDictionary *kept = [NSDictionary dictionaryWithContentsOfFile:FILE_NAME];
			for (NSString *k in @[ @"TulipChargeLimit", @"TulipChargeBypass", @"TulipFastCharge" ]) {
				if ([kept[k] isKindOfClass:NSNumber.class]) {
					want[k] = @([kept[k] intValue]);
				}
			}
		}
		int bad = 0;
		for (NSString *k in want) {
			kern_return_t r = IORegistryEntrySetCFProperties(s, (__bridge CFTypeRef)@{ k: want[k] });
			printf("%s = %d: %#x\n", k.UTF8String, [want[k] intValue], r);
			bad |= r != KERN_SUCCESS;
		}
		return bad;
	}
}
