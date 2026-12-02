/* Read-only Darwin device discovery for the Asahi userspace port. */
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <IOKit/IOKitLib.h>

struct agx_macos_device_info {
    uint64_t registry_id;
    io_name_t class_name;
    bool is_accelerator;
};

/* The info pointer is valid only during the callback. IDs are boot-local. */
typedef void (*agx_macos_visit_fn)(const struct agx_macos_device_info *, void *);
kern_return_t agx_macos_visit_accelerators(agx_macos_visit_fn visit, void *context);

/* On success the caller owns one reference and must call IOObjectRelease.
 * This lookup can also identify why an external ID refers to a class other
 * than IOAccelerator. Inspect is_accelerator before using it as a GPU candidate.
 */
kern_return_t agx_macos_copy_registry_device(uint64_t registry_id,
                                             io_service_t *service,
                                             struct agx_macos_device_info *info);
