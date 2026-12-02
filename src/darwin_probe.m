// macOS 11+, -fobjc-arc -fblocks -framework Foundation -framework Metal -framework IOKit.
#import <Foundation/Foundation.h>
#include "agx_macos_device.h"
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

enum { wordCount = 64, defaultTimeoutMS = 15000, maxTimeoutMS = 120000 };

static int writeJSON(NSDictionary *report, int status)
{
    NSData *data = [NSJSONSerialization dataWithJSONObject:report
                              options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                error:NULL];
    if (!data) {
        puts("{\"schema_version\":1,\"success\":false,\"error\":\"json_encoding\"}");
        return 1;
    }
    if (fwrite(data.bytes, 1, data.length, stdout) != data.length || putchar('\n') == EOF)
        return 1;
    return status;
}

static id systemString(const char *key)
{
    char value[256] = {0};
    size_t size = sizeof(value) - 1;
    if (sysctlbyname(key, value, &size, NULL, 0) != 0 || !size)
        return [NSNull null];
    return [NSString stringWithUTF8String:value] ?: [NSNull null];
}

static NSDictionary *hostInfo(void)
{
    int translated = 0;
    size_t size = sizeof(translated);
    id translation = [NSNull null];
    if (sysctlbyname("sysctl.proc_translated", &translated, &size, NULL, 0) == 0)
        translation = translated ? @YES : @NO;
    else if (errno == ENOENT)
        translation = @NO;

#if defined(__aarch64__) || defined(__arm64__)
    NSString *arch = @"arm64";
    id appleSilicon = @YES;
#elif defined(__x86_64__)
    NSString *arch = @"x86_64";
    id appleSilicon = translation;
#else
    NSString *arch = @"unknown";
    id appleSilicon = [NSNull null];
#endif
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    return @{
        @"os": @"macOS", @"os_build": systemString("kern.osversion"),
        @"hardware_model": systemString("hw.model"),
        @"os_version": [NSString stringWithFormat:@"%ld.%ld.%ld",
                         (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion],
        @"process_arch": arch, @"rosetta_translated": translation, @"apple_silicon": appleSilicon
    };
}

// IOKit entry IDs identify an entry for this boot. Strings preserve the full
// 64-bit identifier for JSON readers using IEEE 754 numbers.
static NSString *hexID(uint64_t value)
{
    return [NSString stringWithFormat:@"0x%016llx", (unsigned long long)value];
}

static NSDictionary *describeEntry(const struct agx_macos_device_info *info)
{
    NSString *classString = [NSString stringWithUTF8String:info->class_name];
    return @{ @"registry_id": hexID(info->registry_id), @"io_class": classString ?: [NSNull null],
              @"conforms_to_ioaccelerator": @(info->is_accelerator) };
}

static void collectEntry(const struct agx_macos_device_info *info, void *context)
{
    NSMutableArray *entries = (__bridge NSMutableArray *)context;
    [entries addObject:describeEntry(info)];
}

static NSDictionary *acceleratorInventory(void)
{
    NSMutableArray *entries = [NSMutableArray array];
    kern_return_t kr = agx_macos_visit_accelerators(collectEntry, (__bridge void *)entries);
    return @{ @"success": @(kr == KERN_SUCCESS), @"io_return": @(kr),
              @"accelerators": entries };
}

static NSDictionary *matchMetalEntry(uint64_t deviceID)
{
    io_service_t entry = IO_OBJECT_NULL;
    struct agx_macos_device_info info;
    kern_return_t kr = agx_macos_copy_registry_device(deviceID, &entry, &info);
    if (kr != KERN_SUCCESS)
        return @{ @"status": @"unavailable", @"io_return": @(kr) };
    IOObjectRelease(entry);
    return @{ @"status": @"exact_id", @"entry": describeEntry(&info) };
}

// This is a public Metal control run. Its results say nothing about Mesa or
// the ability to submit a native Asahi command stream on Darwin.
static NSString *const kernelSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void sentinel(device uint *dst [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "  dst[i] = (i * 1664525u + 1013904223u) ^ 0x9e3779b9u;\n"
     "}\n";

typedef void (^ComputeFinished)(NSDictionary *);

static NSDictionary *computeError(NSString *stage, NSError *error)
{
    NSMutableDictionary *result = [@{ @"status": @"failed", @"stage": stage } mutableCopy];
    if (error)
        result[@"error_code"] = @(error.code);
    return result;
}

static void startCompute(id<MTLDevice> device, NSProgress *progress, ComputeFinished finish)
{
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kernelSource options:nil error:&error];
    if (!library) {
        finish(computeError(@"compile_library", error));
        return;
    }
    if (progress.cancelled)
        return;
    id<MTLFunction> function = [library newFunctionWithName:@"sentinel"];
    if (!function) {
        finish(computeError(@"find_kernel", nil));
        return;
    }
    error = nil;
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function
                                                                                 error:&error];
    if (!pipeline) {
        finish(computeError(@"create_pipeline", error));
        return;
    }
    if (progress.cancelled)
        return;
    id<MTLBuffer> output = [device newBufferWithLength:wordCount * sizeof(uint32_t)
                                               options:MTLResourceStorageModeShared];
    if (!output || !output.contents) {
        finish(computeError(@"allocate_output", nil));
        return;
    }
    memset(output.contents, 0xa5, output.length);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> command = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) {
        finish(computeError(@"create_command_encoder", nil));
        return;
    }
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:output offset:0 atIndex:0];
    [encoder dispatchThreadgroups:MTLSizeMake(wordCount, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    if (progress.cancelled)
        return;

    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status != MTLCommandBufferStatusCompleted) {
            finish(computeError(@"execute_command", completed.error));
            return;
        }
        const uint32_t *values = output.contents;
        for (uint32_t i = 0; i < wordCount; ++i) {
            uint32_t expected = (i * 1664525u + 1013904223u) ^ 0x9e3779b9u;
            if (values[i] != expected) {
                finish(@{ @"status": @"mismatch", @"index": @(i), @"observed": @(values[i]),
                          @"expected": @(expected) });
                return;
            }
        }
        finish(@{ @"status": @"passed", @"words_verified": @(wordCount) });
    }];
    [command commit];
}

static NSDictionary *runCompute(id<MTLDevice> device, long timeoutMS)
{
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutMS * NSEC_PER_MSEC);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSProgress *progress = [NSProgress discreteProgressWithTotalUnitCount:1];
    __block NSDictionary *result = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            startCompute(device, progress, ^(NSDictionary *value) {
                result = value;
                dispatch_semaphore_signal(done);
            });
        }
    });
    if (dispatch_semaphore_wait(done, deadline) != 0) {
        [progress cancel];
        return @{ @"status": @"timeout", @"timeout_ms": @(timeoutMS) };
    }
    return result;
}

// Observe one process-owned public Metal allocation independently of shader compilation.
static NSDictionary *metalBufferControl(id<MTLDevice> device)
{
    const NSUInteger pageBytes = 16384;
    BOOL correctSize = NO;
    BOOL hasAddress = NO;
    BOOL pageAligned = NO;
    @autoreleasepool {
        id<MTLBuffer> buffer = [device newBufferWithLength:pageBytes
                                                   options:MTLResourceStorageModeShared];
        if (!buffer)
            return @{@"status": @"failed", @"call": @"newBufferWithLength:options:"};
        correctSize = buffer.length == pageBytes;
        uint64_t address = buffer.gpuAddress;
        hasAddress = address != 0;
        pageAligned = hasAddress && (address % pageBytes) == 0;
    }
    // ARC has dropped this scope's reference. The driver may retain backing storage.
    return @{@"status": (correctSize && hasAddress) ? @"passed" : @"failed",
             @"size_matches": @(correctSize), @"gpu_address_present": @(hasAddress),
             @"aligned_to_16k": @(pageAligned), @"application_reference_released": @YES};
}

static int usage(BOOL error)
{
    NSMutableDictionary *report = [@{
        @"schema_version": @1, @"success": error ? @NO : @YES,
        @"usage": @"darwin-probe [--compute] [--buffer] [--timeout-ms N] [--help]",
        @"timeout_ms_range": @[@1, @(maxTimeoutMS)], @"default_timeout_ms": @(defaultTimeoutMS)
    } mutableCopy];
    if (error)
        report[@"error"] = @"invalid_arguments";
    return writeJSON(report, error ? 2 : 0);
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        BOOL compute = NO;
        BOOL bufferControl = NO;
        long timeoutMS = defaultTimeoutMS;
        for (int i = 1; i < argc; ++i) {
            if (strcmp(argv[i], "--help") == 0 && argc == 2)
                return usage(NO);
            if (strcmp(argv[i], "--compute") == 0) {
                compute = YES;
            } else if (strcmp(argv[i], "--buffer") == 0) {
                bufferControl = YES;
            } else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) {
                const char *value = argv[++i];
                if (*value < '0' || *value > '9')
                    return usage(YES);
                char *end = NULL;
                errno = 0;
                timeoutMS = strtol(value, &end, 10);
                if (errno || *end || timeoutMS < 1 || timeoutMS > maxTimeoutMS)
                    return usage(YES);
            } else {
                return usage(YES);
            }
        }

        NSDictionary *host = hostInfo();
        NSDictionary *registry = acceleratorInventory();
        BOOL success = [registry[@"success"] boolValue];
        NSMutableArray *devices = [NSMutableArray array];
        NSArray<id<MTLDevice>> *metalDevices = MTLCopyAllDevices();
        if (metalDevices.count == 0 && (compute || bufferControl || [host[@"apple_silicon"] isEqual:@YES]))
            success = NO;
        for (id<MTLDevice> device in metalDevices) {
            NSDictionary *match = matchMetalEntry(device.registryID);
            NSMutableDictionary *row = [@{
                @"name": device.name ?: @"unknown", @"registry_id": hexID(device.registryID),
                @"registry_match": match, @"unified_memory": @(device.hasUnifiedMemory),
                @"supports_apple_family_7": @([device supportsFamily:MTLGPUFamilyApple7])
            } mutableCopy];
            if (![match[@"status"] isEqual:@"exact_id"])
                success = NO;
            if (bufferControl) {
                NSDictionary *buffer = metalBufferControl(device);
                row[@"buffer_control"] = buffer;
                if (![buffer[@"status"] isEqual:@"passed"])
                    success = NO;
            }
            if (compute) {
                NSDictionary *result = runCompute(device, timeoutMS);
                row[@"compute"] = result;
                if (![result[@"status"] isEqual:@"passed"])
                    success = NO;
            }
            [devices addObject:row];
        }
        NSDictionary *report = @{
            @"schema_version": @1, @"success": @(success), @"host": host, @"io_registry": registry,
            @"metal_devices": devices, @"metal_compute_requested": @(compute),
            @"metal_buffer_requested": @(bufferControl),
            @"mesa_exercised": @NO
        };
        return writeJSON(report, success ? 0 : 1);
    }
}
