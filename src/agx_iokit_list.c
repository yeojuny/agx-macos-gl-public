#include "agx_macos_device.h"
#include <inttypes.h>
#include <stdio.h>

static void print_device(const struct agx_macos_device_info *info, void *ctx)
{
    unsigned *count = ctx;
    ++*count;
    printf("0x%016" PRIx64 "\t%s\n", info->registry_id, info->class_name);
}

int main(void)
{
    unsigned count = 0;
    kern_return_t kr = agx_macos_visit_accelerators(print_device, &count);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "IOKit enumeration failed: 0x%x\n", (unsigned)kr);
        return 1;
    }
    if (!count) {
        fputs("No IOAccelerator entries. Native discovery inconclusive.\n", stderr);
        return 2;
    }
    return 0;
}
