// Same-process, offscreen Metal control for an IOSurface handoff on Apple silicon.
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    Width = 79, Height = 43, BytesPerPixel = 4, ReadbackRowBytes = 1024,
    CompileTimeoutSeconds = 45, GPUTimeoutSeconds = 15, ProbeTimeoutSeconds = 90,
    Passed = 0, Failed = 1, Skipped = 2, InvalidArguments = 64
};
static const uint32_t BgraFourCC = 0x42475241; // 'BGRA' in an IOSurface descriptor
_Static_assert(ReadbackRowBytes > Width * BytesPerPixel && ReadbackRowBytes % 256 == 0,
               "Readback must exercise a padded, blit-aligned row");

// Metal texture writes take RGBA components. The CPU checks their BGRA byte order.
static NSString *const PatternSource =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"kernel void write_pattern(texture2d<float, access::write> image [[texture(0)]],\n"
    @"                          uint2 p [[thread_position_in_grid]]) {\n"
    @"    if (p.x >= image.get_width() || p.y >= image.get_height()) return;\n"
    @"    uint r = (17u * p.x +  5u * p.y + 101u) & 255u;\n"
    @"    uint g = (11u * p.x + 23u * p.y +  53u) & 255u;\n"
    @"    uint b = (31u * p.x +  7u * p.y +   3u) & 255u;\n"
    @"    uint a = ( 3u * p.x + 19u * p.y + 149u) & 255u;\n"
    @"    image.write(float4(r, g, b, a) / 255.0f, p);\n"
    @"}\n";

static int stopAt(NSMutableDictionary *report, int code, NSString *stage, NSString *reason)
{
    report[@"stage"] = stage;
    report[@"reason"] = reason;
    return code;
}

static dispatch_time_t deadline(int64_t seconds)
{
    return dispatch_time(DISPATCH_TIME_NOW, seconds * (int64_t)NSEC_PER_SEC);
}

static id<MTLComputePipelineState> makePipeline(id<MTLDevice> device, NSString **failure)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_time_t limit = deadline(CompileTimeoutSeconds);
    __block id<MTLComputePipelineState> pipeline = nil;
    __block NSString *message = nil;
    [device newLibraryWithSource:PatternSource options:nil
               completionHandler:^(id<MTLLibrary> library, NSError *libraryError) {
        id<MTLFunction> function = [library newFunctionWithName:@"write_pattern"];
        if (!function) {
            message = libraryError.localizedDescription ?: @"Metal did not create write_pattern.";
            dispatch_semaphore_signal(done);
            return;
        }
        [device newComputePipelineStateWithFunction:function
                                  completionHandler:^(id<MTLComputePipelineState> state,
                                                      NSError *pipelineError) {
            pipeline = state;
            message = pipelineError.localizedDescription;
            dispatch_semaphore_signal(done);
        }];
    }];
    if (dispatch_semaphore_wait(done, limit) != 0) {
        *failure = @"Timed out compiling the Metal shader and pipeline.";
        return nil;
    }
    if (!pipeline)
        *failure = message ?: @"Metal did not create the compute pipeline.";
    return pipeline;
}

static NSString *submitAndWait(id<MTLCommandBuffer> commands)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_time_t limit = deadline(GPUTimeoutSeconds);
    [commands addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        (void)completed;
        dispatch_semaphore_signal(done);
    }];
    [commands commit];
    if (dispatch_semaphore_wait(done, limit) != 0)
        return @"Timed out waiting for the Metal command buffer.";
    if (commands.status != MTLCommandBufferStatusCompleted)
        return commands.error.localizedDescription ?: @"Metal did not complete the command buffer.";
    return nil;
}

static NSArray<NSNumber *> *channelValues(const uint8_t *bgra)
{
    return @[@(bgra[0]), @(bgra[1]), @(bgra[2]), @(bgra[3])];
}

static int checkPixels(NSMutableDictionary *report, const uint8_t *bytes)
{
    NSUInteger mismatches = 0;
    for (NSUInteger y = 0; y < Height; ++y) {
        const uint8_t *row = bytes + y * ReadbackRowBytes;
        for (NSUInteger x = 0; x < Width; ++x) {
            const uint8_t expected[] = {
                (uint8_t)(31 * x + 7 * y + 3),
                (uint8_t)(11 * x + 23 * y + 53),
                (uint8_t)(17 * x + 5 * y + 101),
                (uint8_t)(3 * x + 19 * y + 149)
            };
            const uint8_t *actual = row + x * BytesPerPixel;
            if (memcmp(expected, actual, sizeof(expected)) != 0) {
                if (mismatches == 0) {
                    report[@"first_mismatch"] = @{
                        @"x": @(x), @"y": @(y),
                        @"expected_bgra": channelValues(expected),
                        @"actual_bgra": channelValues(actual)
                    };
                }
                ++mismatches;
            }
        }
    }
    report[@"stage"] = @"verify";
    report[@"pixels_checked"] = @(Width * Height);
    report[@"mismatched_pixels"] = @(mismatches);
    if (mismatches)
        return stopAt(report, Failed, @"verify", @"Readback differs from the BGRA8 reference.");
    return Passed;
}

static int runTextures(NSMutableDictionary *report, id<MTLDevice> device,
                       IOSurfaceRef source, IOSurfaceRef imported)
{
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                          width:Width height:Height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.allowGPUOptimizedContents = NO;
    descriptor.usage = MTLTextureUsageShaderWrite;
    id<MTLTexture> writer = [device newTextureWithDescriptor:descriptor iosurface:source plane:0];
    descriptor.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> reader = [device newTextureWithDescriptor:descriptor iosurface:imported plane:0];
    if (!writer || !reader || reader == writer)
        return stopAt(report, Failed, @"textures", @"Could not create two distinct Metal textures.");
    if (!writer.iosurface || !reader.iosurface ||
        IOSurfaceGetID(writer.iosurface) != IOSurfaceGetID(source) ||
        IOSurfaceGetID(reader.iosurface) != IOSurfaceGetID(source))
        return stopAt(report, Failed, @"textures", @"Texture backing IOSurface IDs differ or are absent.");
    report[@"distinct_textures_same_surface"] = @YES;

    NSString *error = nil;
    id<MTLComputePipelineState> pipeline = makePipeline(device, &error);
    if (!pipeline)
        return stopAt(report, Failed, @"pipeline", error);

    // These ordinary command buffers retain their encoded resources through GPU completion.
    id<MTLCommandQueue> producerQueue = [device newCommandQueue];
    id<MTLCommandQueue> consumerQueue = [device newCommandQueue];
    if (!producerQueue || !consumerQueue)
        return stopAt(report, Failed, @"queues", @"Metal did not create both command queues.");

    id<MTLCommandBuffer> produce = [producerQueue commandBuffer];
    id<MTLComputeCommandEncoder> compute = [produce computeCommandEncoder];
    if (!compute)
        return stopAt(report, Failed, @"producer", @"Metal did not create the compute encoder.");
    [compute setComputePipelineState:pipeline];
    [compute setTexture:writer atIndex:0];
    [compute dispatchThreadgroups:MTLSizeMake((Width + 7) / 8, (Height + 7) / 8, 1)
           threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    error = submitAndWait(produce);
    if (error)
        return stopAt(report, Failed, @"producer", error);
    report[@"producer_completed"] = @YES;

    // Keep the storage alive while checkPixels traverses the raw contents pointer.
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> readback =
        [device newBufferWithLength:ReadbackRowBytes * Height options:MTLResourceStorageModeShared];
    if (!readback.contents)
        return stopAt(report, Failed, @"readback", @"Metal did not create the shared readback buffer.");
    memset(readback.contents, 0xcd, readback.length);
    id<MTLCommandBuffer> consume = [consumerQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [consume blitCommandEncoder];
    if (!blit)
        return stopAt(report, Failed, @"consumer", @"Metal did not create the blit encoder.");
    [blit copyFromTexture:reader sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(Width, Height, 1) toBuffer:readback destinationOffset:0
   destinationBytesPerRow:ReadbackRowBytes destinationBytesPerImage:0];
    [blit endEncoding];
    error = submitAndWait(consume);
    if (error)
        return stopAt(report, Failed, @"consumer", error);
    report[@"consumer_completed"] = @YES;
    return checkPixels(report, readback.contents);
}

static int runProbe(NSMutableDictionary *report)
{
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device)
        return stopAt(report, Skipped, @"device", @"No default Metal device.");
    report[@"device"] = device.name;
    if (![device supportsFamily:MTLGPUFamilyApple1])
        return stopAt(report, Skipped, @"device", @"This control requires an Apple-family GPU.");

    const size_t row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, Width * BytesPerPixel);
    const size_t allocation = IOSurfaceAlignProperty(kIOSurfaceAllocSize, row * Height);
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @(Width),
        (__bridge NSString *)kIOSurfaceHeight: @(Height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @(BytesPerPixel),
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(row),
        (__bridge NSString *)kIOSurfaceAllocSize: @(allocation),
        (__bridge NSString *)kIOSurfacePixelFormat: @(BgraFourCC)
    };
    IOSurfaceRef source = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (!source)
        return stopAt(report, Failed, @"surface", @"IOSurfaceCreate failed.");
    IOSurfaceRef imported = NULL;
    @try {
        mach_port_t port = IOSurfaceCreateMachPort(source);
        if (!MACH_PORT_VALID(port))
            return stopAt(report, Failed, @"export", @"IOSurface did not return a Mach send right.");
        imported = IOSurfaceLookupFromMachPort(port);
        kern_return_t result = mach_port_deallocate(mach_task_self(), port);
        if (result != KERN_SUCCESS)
            return stopAt(report, Failed, @"export", @"Could not release the IOSurface Mach send right.");
        if (!imported || IOSurfaceGetID(imported) != IOSurfaceGetID(source))
            return stopAt(report, Failed, @"import", @"Mach-port import did not recover the source IOSurface.");
        report[@"same_process_mach_port_import"] = @YES;
        size_t actualRow = IOSurfaceGetBytesPerRow(imported);
        report[@"surface_row_bytes"] = @(actualRow);
        if (IOSurfaceGetWidth(imported) != Width || IOSurfaceGetHeight(imported) != Height ||
            IOSurfaceGetPixelFormat(imported) != BgraFourCC ||
            IOSurfaceGetBytesPerElement(imported) != BytesPerPixel ||
            actualRow < Width * BytesPerPixel || actualRow > IOSurfaceGetAllocSize(imported) / Height)
            return stopAt(report, Failed, @"surface", @"Imported IOSurface has an unexpected BGRA8 layout.");
        return runTextures(report, device, source, imported);
    } @finally {
        if (imported)
            CFRelease(imported);
        CFRelease(source);
    }
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc == 2 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
            puts("Usage: surface-probe\n"
                 "Check a same-process Metal/IOSurface handoff on an Apple GPU. Outputs JSON.\n"
                 "Exit codes: 0 passed, 1 failed, 2 skipped, 64 invalid arguments.");
            return 0;
        }
        NSMutableDictionary *report = [@{
            @"probe": @"metal_iosurface_readback", @"scope": @"same_process_offscreen",
            @"os": NSProcessInfo.processInfo.operatingSystemVersionString,
            @"pixel_format": @"BGRA8Unorm", @"width": @(Width), @"height": @(Height),
            @"pixel_row_bytes": @(Width * BytesPerPixel), @"readback_row_bytes": @(ReadbackRowBytes),
            @"pipeline_timeout_seconds": @(CompileTimeoutSeconds), @"gpu_timeout_seconds": @(GPUTimeoutSeconds),
            @"probe_timeout_seconds": @(ProbeTimeoutSeconds)
        } mutableCopy];
        int code;
        BOOL timedOut = NO;
        if (argc != 1) {
            code = stopAt(report, InvalidArguments, @"arguments", @"Usage: surface-probe");
        } else {
            // A synchronous framework call can stall before a command buffer reaches its completion handler.
            // The main thread keeps its own report so it can print a timeout without touching worker state.
            NSMutableDictionary *workerReport = [report mutableCopy];
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            dispatch_time_t limit = deadline(ProbeTimeoutSeconds);
            __block int workerCode = Failed;
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool {
                    @try {
                        workerCode = runProbe(workerReport);
                    } @catch (NSException *exception) {
                        workerCode = stopAt(workerReport, Failed, @"exception", exception.reason ?: exception.name);
                    }
                }
                dispatch_semaphore_signal(done);
            });
            timedOut = dispatch_semaphore_wait(done, limit) != 0;
            if (timedOut) {
                code = stopAt(report, Failed, @"deadline", @"The IOSurface/Metal probe exceeded its total timeout.");
            } else {
                report = workerReport;
                code = workerCode;
            }
        }
        report[@"status"] = code == Passed ? @"pass" : (code == Skipped ? @"skip" : @"fail");
        report[@"exit_code"] = @(code);
        NSError *jsonError = nil;
        __attribute__((objc_precise_lifetime)) NSData *json =
            [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:&jsonError];
        if (!json) {
            fprintf(stderr, "Could not encode probe result: %s\n",
                    jsonError.localizedDescription.UTF8String ?: "unknown error");
            return Failed;
        }
        if (fwrite(json.bytes, 1, json.length, stdout) != json.length ||
            fputc('\n', stdout) == EOF || fflush(stdout) != 0)
            code = Failed;
        if (timedOut)
            _Exit(code); // The worker may still be inside the framework.
        return code;
    }
}
