/* the few IOKit calls the driver library uses, for building it without Apple's SDK */
#pragma once
#include <mach/mach.h>
#include <stdint.h>
#include <stddef.h>
#include <fcntl.h>
#include <mach/error.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef mach_port_t io_object_t, io_connect_t, io_service_t, io_iterator_t;
typedef uint32_t IOOptionBits;
typedef struct __CFDictionary *CFMutableDictionaryRef;
typedef const struct __CFDictionary *CFDictionaryRef;
enum { kIOMapAnywhere = 1 };
#define kIOReturnNoMemory ((kern_return_t)0xe00002bd)
#define kIOReturnBadArgument ((kern_return_t)0xe00002c2)
#define kIOReturnTimeout ((kern_return_t)0xe00002d6)
#define kIOReturnBusy ((kern_return_t)0xe00002d5)
#define kIOReturnNotFound ((kern_return_t)0xe00002f0)
#define kIOReturnUnsupported ((kern_return_t)0xe00002c7)
extern const mach_port_t kIOMasterPortDefault, kIOMainPortDefault;
kern_return_t IOObjectRelease(io_object_t);
typedef io_object_t io_registry_entry_t;
const void *IORegistryEntryCreateCFProperty(io_registry_entry_t, const struct __CFString *key, const struct __CFAllocator *, IOOptionBits);
kern_return_t IORegistryEntryCreateCFProperties(io_registry_entry_t, CFMutableDictionaryRef *, const struct __CFAllocator *, IOOptionBits);
kern_return_t IORegistryEntrySetCFProperties(io_registry_entry_t, const void *);
#define IO_OBJECT_NULL ((io_object_t)0)
CFMutableDictionaryRef IOServiceMatching(const char *);
io_service_t IOServiceGetMatchingService(mach_port_t, CFDictionaryRef);
kern_return_t IOServiceOpen(io_service_t, task_port_t, uint32_t, io_connect_t *);
kern_return_t IOServiceClose(io_connect_t);
kern_return_t IOConnectCallStructMethod(mach_port_t, uint32_t, const void *, size_t, void *, size_t *);
kern_return_t IOConnectCallScalarMethod(mach_port_t, uint32_t, const uint64_t *, uint32_t, uint64_t *, uint32_t *);
kern_return_t IOConnectMapMemory64(io_connect_t, uint32_t, task_port_t, mach_vm_address_t *, mach_vm_size_t *, IOOptionBits);
kern_return_t IOConnectUnmapMemory64(io_connect_t, uint32_t, task_port_t, mach_vm_address_t);
#ifdef __cplusplus
}
#endif
