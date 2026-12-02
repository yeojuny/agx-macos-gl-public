#include "agx_macos_device.h"

static kern_return_t
describe(io_service_t service, struct agx_macos_device_info *info)
{
    struct agx_macos_device_info row = {0};
    kern_return_t kr = IORegistryEntryGetRegistryEntryID(service, &row.registry_id);
    if (kr != KERN_SUCCESS)
        return kr;
    kr = IOObjectGetClass(service, row.class_name);
    if (kr != KERN_SUCCESS)
        return kr;
    row.is_accelerator = IOObjectConformsTo(service, "IOAccelerator");
    *info = row;
    return KERN_SUCCESS;
}

kern_return_t
agx_macos_visit_accelerators(agx_macos_visit_fn visit, void *context)
{
    if (!visit)
        return kIOReturnBadArgument;
    CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
    if (!match)
        return kIOReturnNoMemory;
    io_iterator_t it = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(MACH_PORT_NULL, match, &it);
    if (kr != KERN_SUCCESS)
        return kr;

    io_service_t service;
    while ((service = IOIteratorNext(it)) != IO_OBJECT_NULL) {
        struct agx_macos_device_info info;
        kr = describe(service, &info);
        IOObjectRelease(service);
        if (kr != KERN_SUCCESS)
            break;
        visit(&info, context);
    }
    if (kr == KERN_SUCCESS && !IOIteratorIsValid(it))
        kr = kIOReturnNotReady;
    IOObjectRelease(it);
    return kr;
}

kern_return_t
agx_macos_copy_registry_device(uint64_t registry_id, io_service_t *service,
                               struct agx_macos_device_info *info)
{
    if (!service)
        return kIOReturnBadArgument;
    *service = IO_OBJECT_NULL;
    if (!info || !registry_id)
        return kIOReturnBadArgument;
    CFMutableDictionaryRef match = IORegistryEntryIDMatching(registry_id);
    if (!match)
        return kIOReturnNoMemory;
    io_service_t found = IOServiceGetMatchingService(MACH_PORT_NULL, match);
    if (found == IO_OBJECT_NULL)
        return kIOReturnNotFound;
    struct agx_macos_device_info row;
    kern_return_t kr = describe(found, &row);
    if (kr == KERN_SUCCESS && row.registry_id != registry_id)
        kr = kIOReturnNotFound;
    if (kr != KERN_SUCCESS) {
        IOObjectRelease(found);
        return kr;
    }
    *info = row;
    *service = found;
    return KERN_SUCCESS;
}
