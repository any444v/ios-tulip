/*
 * TulipBattery.bundle: the charger's settings on iOS's own page Settings > Battery > Battery Health & Charging.
 *
 * The Settings app loads this bundle in the place of BatteryUsageUI.bundle (one word in PreferencesUI's Settings.plist,
 * see install.sh). It loads Apple's bundle itself and adds to its page: a charge limit, bypass charging, fast charging and
 * what the charger does now. The kernel (xnu patch 2056) does the work: the settings are properties of the power source.
 * They are kept in com.tulip.charging and put back at boot by lvcharge.
 */
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import "need.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <mach/mach.h>

#define APPLE_BUNDLE    "/System/Library/PreferenceBundles/BatteryUsageUI.bundle/BatteryUsageUI"
#define TULIP_DOMAIN          CFSTR("com.tulip.charging")

enum { CELL_GROUP = 0, CELL_LINK_LIST = 2, CELL_VALUE = 4, CELL_SWITCH = 6 };

@interface PSSpecifier : NSObject
+ (id)groupSpecifierWithID:(id)i;
+ (id)preferenceSpecifierNamed:(id)named target:(id)target set:(SEL)set get:(SEL)get detail:(Class)detail cell:(long long)cell edit:(Class)edit;
- (void)setProperty:(id)property forKey:(id)key;
- (void)setValues:(id)values titles:(id)titles;
@end

@interface NSObject (TulipList)
- (void)reloadSpecifierID:(id)i;
- (id)specifierForID:(id)i;
- (id)viewIfLoaded;
- (id)window;
@end

/* ---- the power source ---- */

static io_service_t
source(void)
{
	return IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOPMPowerSource"));
}

static id
source_get(NSString *key)
{
	io_service_t s = source();
	if (s == IO_OBJECT_NULL) {
		return nil;
	}
	id v = CFBridgingRelease(IORegistryEntryCreateCFProperty(s, (__bridge CFStringRef)key, kCFAllocatorDefault, 0));
	IOObjectRelease(s);
	return v;
}

static BOOL
source_set(NSString *key, id value)
{
	io_service_t s = source();
	if (s == IO_OBJECT_NULL) {
		return NO;
	}
	kern_return_t r = IORegistryEntrySetCFProperties(s, (__bridge CFTypeRef)@{ key: value });
	IOObjectRelease(s);
	if (r == KERN_SUCCESS) {
		CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, TULIP_DOMAIN);
		CFPreferencesAppSynchronize(TULIP_DOMAIN);
	}
	return r == KERN_SUCCESS;
}

/* ---- the words: Russian or English ---- */

static NSString *
say(NSString *english, NSString *russian)
{
	return [[NSLocale.preferredLanguages firstObject] hasPrefix:@"ru"] ? russian : english;
}

/* ---- the rows ---- */

@interface TulipCharging : NSObject {
	__weak id _page;
	NSTimer *_timer;
}
+ (instancetype)shared;
- (NSArray *)rowsFor:(id)page;
@end

@implementation TulipCharging

+ (instancetype)shared
{
	static TulipCharging *one;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ one = [self new]; });
	return one;
}

- (id)limit:(PSSpecifier *)row
{
	return source_get(@"TulipChargeLimit") ?: @100;
}

- (void)setLimit:(id)value specifier:(PSSpecifier *)row
{
	source_set(@"TulipChargeLimit", @([value intValue]));
}

- (id)bypass:(PSSpecifier *)row
{
	return @([source_get(@"TulipChargeBypass") boolValue]);
}

- (void)setBypass:(id)value specifier:(PSSpecifier *)row
{
	source_set(@"TulipChargeBypass", @([value boolValue]));
}

- (id)fast:(PSSpecifier *)row
{
	return @([source_get(@"TulipFastCharge") boolValue]);
}

- (void)setFast:(id)value specifier:(PSSpecifier *)row
{
	source_set(@"TulipFastCharge", @([value boolValue]));
}

- (id)supply:(PSSpecifier *)row
{
	if (![source_get(@"ExternalConnected") boolValue]) {
		return say(@"Battery", @"Батарея");
	}
	int port = [source_get(@"TulipPort") intValue], ma = [source_get(@"TulipInputLimit") intValue];
	NSString *name = port & 0x60 ? @"Quick Charge" : port & 0x08 ? say(@"Adapter", @"Адаптер") :
	    port & 0x05 ? say(@"Computer", @"Компьютер") : say(@"Cable", @"Кабель");
	return [NSString stringWithFormat:say(@"%@, up to %.1f A", @"%@, до %.1f А"), name, ma / 1000.0];
}

- (id)state:(PSSpecifier *)row
{
	int ma = [source_get(@"InstantAmperage") intValue];
	double celsius = [source_get(@"Temperature") intValue] / 100.0;
	NSString *what = [source_get(@"TulipChargeHeld") boolValue] ? say(@"on hold", @"на паузе") :
	    ma > 20 ? say(@"charging", @"заряжается") : ma < -20 ? say(@"in use", @"расходуется") : say(@"resting", @"в покое");
	return [NSString stringWithFormat:say(@"%@, %+d mA, %.0f °C", @"%@, %+d мА, %.0f °C"), what, ma, celsius];
}

- (void)refresh:(NSTimer *)timer
{
	id page = _page;
	if (page == nil || [[page viewIfLoaded] window] == nil) {
		return;
	}
	for (NSString *i in @[ @"TULIP_SUPPLY", @"TULIP_STATE" ]) {
		if ([page specifierForID:i] != nil) {
			[page reloadSpecifierID:i];
		}
	}
}

- (PSSpecifier *)row:(NSString *)i named:(NSString *)name set:(SEL)set get:(SEL)get detail:(Class)detail cell:(long long)cell
{
	PSSpecifier *s = [objc_getClass("PSSpecifier") preferenceSpecifierNamed:name target:self set:set get:get detail:detail
	    cell:cell edit:Nil];
	[s setProperty:i forKey:@"id"];
	return s;
}

- (PSSpecifier *)group:(NSString *)i footer:(NSString *)footer
{
	PSSpecifier *s = [objc_getClass("PSSpecifier") groupSpecifierWithID:i];
	[s setProperty:footer forKey:@"footerText"];
	return s;
}

- (NSArray *)rowsFor:(id)page
{
	if (source_get(@"TulipChargeLimit") == nil) {
		return @[];                     /* a kernel without the charger's driver */
	}
	_page = page;
	if (_timer == nil) {
		_timer = [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
	}
	PSSpecifier *limit = [self row:@"TULIP_LIMIT" named:say(@"Charge Limit", @"Лимит заряда") set:@selector(setLimit:specifier:)
	    get:@selector(limit:) detail:objc_getClass("PSListItemsController") cell:CELL_LINK_LIST];
	[limit setValues:@[ @100, @95, @90, @85, @80, @75, @70, @60, @50 ] titles:@[ say(@"Off", @"Выключен"), @"95%", @"90%", @"85%",
	    @"80%", @"75%", @"70%", @"60%", @"50%" ]];
	return @[
		[self group:@"TULIP_LIMIT_GROUP" footer:say(
		    @"At the limit iPhone stops charging and runs from the cable while the battery rests. It charges again 3% below. "
		    "Bypass Charging does the same at any level above 15%.",
		    @"На этом уровне iPhone перестаёт заряжаться и питается от кабеля, а батарея отдыхает. Зарядка включится снова на 3% ниже. "
		    "«Питание в обход батареи» делает то же самое на любом уровне выше 15%.")],
		limit,
		[self row:@"TULIP_BYPASS" named:say(@"Bypass Charging", @"Питание в обход батареи") set:@selector(setBypass:specifier:)
		    get:@selector(bypass:) detail:Nil cell:CELL_SWITCH],
		[self group:@"TULIP_FAST_GROUP" footer:say(
		    @"With a Quick Charge 2.0 or 3.0 adapter: up to 9 V. Applies when the cable is next connected. "
		    "Charging slows down by itself when the battery is warm.",
		    @"С адаптером Quick Charge 2.0 или 3.0: до 9 В. Действует со следующего подключения кабеля. "
		    "Когда батарея тёплая, зарядка сама замедляется.")],
		[self row:@"TULIP_FAST" named:say(@"Fast Charging", @"Быстрая зарядка") set:@selector(setFast:specifier:)
		    get:@selector(fast:) detail:Nil cell:CELL_SWITCH],
		[self row:@"TULIP_SUPPLY" named:say(@"Power Source", @"Питание") set:NULL get:@selector(supply:) detail:Nil cell:CELL_VALUE],
		[self row:@"TULIP_STATE" named:say(@"Battery", @"Батарея") set:NULL get:@selector(state:) detail:Nil cell:CELL_VALUE],
	];
}

@end

/* ---- Apple's page ---- */

static id (*apple_group)(id, SEL);

static id
group(id self, SEL _cmd)
{
	id was = apple_group(self, _cmd);
	@try {
		NSArray *ours = [TulipCharging.shared rowsFor:self];
		if ([was isKindOfClass:NSArray.class]) {
			return [was arrayByAddingObjectsFromArray:ours];
		}
	} @catch (NSException *e) {
		NSLog(@"TulipBattery: %@", e);
	}
	return was;
}

__attribute__((constructor)) static void
start(void)
{
	if (dlopen(APPLE_BUNDLE, RTLD_NOW | RTLD_GLOBAL) == NULL) {
		NSLog(@"TulipBattery: %s", dlerror());
		return;
	}
	Method m = class_getInstanceMethod(objc_getClass("BatteryHealthUIController"), sel_registerName("smartChargingGroupSpecifier"));
	if (m != NULL) {
		apple_group = (id (*)(id, SEL))method_setImplementation(m, (IMP)group);
	}
}
