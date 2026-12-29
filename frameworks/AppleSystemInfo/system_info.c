#include "swipterm.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <sys/sysctl.h>
#include <unistd.h>

static CFStringRef copy_text(const char *name) {
    char text[256];
    size_t size = sizeof(text);
    return sysctlbyname(name, text, &size, nullptr, 0) == 0
               ? CFStringCreateWithCString(nullptr, text, kCFStringEncodingUTF8)
               : nullptr;
}

static uint64_t number(const char *name) {
    uint64_t value = 0;
    size_t size = sizeof(value);
    return sysctlbyname(name, &value, &size, nullptr, 0) == 0 ? value : 0;
}

static CFStringRef copy_product_name(void) {
    io_registry_entry_t product = IORegistryEntryFromPath(MACH_PORT_NULL, "IODeviceTree:/product");
    CFDataRef name = IORegistryEntryCreateCFProperty(product, CFSTR("product-name"), nullptr, 0);
    IOObjectRelease(product);
    if (name == nullptr) {
        return nullptr;
    }
    CFStringRef text = CFStringCreateWithCString(nullptr, (const char *)CFDataGetBytePtr(name), kCFStringEncodingUTF8);
    CFRelease(name);
    return text;
}

SWIPTERM_EXPORT CFStringRef ASI_CopyComputerModelName(unsigned format) {
    return format ? copy_text("hw.model") : copy_product_name();
}

SWIPTERM_EXPORT CFStringRef ASI_CopyCurrentCPUDescription(void) {
    return copy_text("machdep.cpu.brand_string");
}

SWIPTERM_EXPORT CFStringRef ASI_GetCurrentCPUDescriptionWithFormat(unsigned) {
    return copy_text("machdep.cpu.brand_string");
}

SWIPTERM_EXPORT CFTypeRef ASI_CopyFormattedSerialNumber(void) {
    io_registry_entry_t platform = IORegistryEntryFromPath(MACH_PORT_NULL, "IOService:/");
    CFTypeRef serial = IORegistryEntryCreateCFProperty(platform, CFSTR("IOPlatformSerialNumber"), nullptr, 0);
    IOObjectRelease(platform);
    return serial;
}

SWIPTERM_EXPORT CFStringRef ASI_CopyHostUUID(void) {
    CFUUIDBytes bytes;
    if (gethostuuid((uint8_t *)&bytes, &(struct timespec){}) != 0) {
        return nullptr;
    }
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(nullptr, bytes);
    CFStringRef text = CFUUIDCreateString(nullptr, uuid);
    CFRelease(uuid);
    return text;
}

// Counts CPU packages, not cores.
SWIPTERM_EXPORT unsigned ASI_NumberOfCPUs(void) {
    return (unsigned)number("hw.packages") ?: 1;
}

SWIPTERM_EXPORT unsigned ASI_CPUSpeedInHz(void) {
    uint64_t current = number("hw.cpufrequency");
    uint64_t maximum = number("hw.cpufrequency_max");
    uint64_t frequency = current > maximum ? current : maximum;
    return frequency > UINT32_MAX ? UINT32_MAX : (unsigned)frequency;
}

SWIPTERM_EXPORT unsigned ASI_BusSpeedInHz(void) {
    return (unsigned)number("hw.busfrequency");
}

SWIPTERM_EXPORT uint64_t ASI_PhysicalMemorySize(void) {
    return number("hw.memsize");
}
