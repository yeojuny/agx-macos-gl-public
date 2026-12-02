// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>

enum { Width = 64, Height = 64, RowBytes = 4 * Width };

static NSString *const shader =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VertexOut { float4 position [[position]]; };\n"
     "vertex VertexOut triangle(uint i [[vertex_id]]) {\n"
     "  const float2 p[3] = {float2(-.75, .75), float2(.75, .75), float2(-.75, -.71875)};\n"
     "  return VertexOut{float4(p[i], 0.0f, 1.0f)};\n"
     "}\n"
     "fragment float4 red() { return float4(1, 0, 0, 1); }\n";

static int failed(NSMutableDictionary *result, NSString *stage, NSError *error)
{
    result[@"stopped_at"] = stage;
    if (error) result[@"error"] = error.localizedDescription;
    return 1;
}

static int render(NSMutableDictionary *result)
{
    NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
    result[@"devices"] = [devices valueForKey:@"name"] ?: @[];
    id<MTLDevice> device = nil;
    for (id<MTLDevice> candidate in devices) {
        if ([candidate.name isEqualToString:@"Apple M1 Ultra"]) {
            device = candidate;
            break;
        }
    }
    if (!device) return failed(result, @"select_apple_m1_ultra", nil);
    result[@"renderer"] = device.name;

    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:shader options:nil error:&error];
    if (!library) return failed(result, @"compile_msl", error);
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"triangle"];
    desc.fragmentFunction = [library newFunctionWithName:@"red"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (!desc.vertexFunction || !desc.fragmentFunction) return failed(result, @"shader_entry", nil);
    id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) return failed(result, @"create_pipeline", error);

    MTLTextureDescriptor *tex = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:Width height:Height mipmapped:NO];
    tex.storageMode = MTLStorageModePrivate;
    tex.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> color = [device newTextureWithDescriptor:tex];
    id<MTLBuffer> pixels = [device newBufferWithLength:RowBytes * Height options:MTLResourceStorageModeShared];
    if (!color || !pixels) return failed(result, @"allocate_target_and_readback", nil);
    memset(pixels.contents, 0x5a, pixels.length);

    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (!commands) return failed(result, @"create_commands", nil);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass];
    if (!draw) return failed(result, @"encode_render", nil);
    [draw setRenderPipelineState:pipeline];
    [draw setViewport:(MTLViewport){0, 0, Width, Height, 0, 1}];
    [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [draw endEncoding];

    id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    if (!copy) return failed(result, @"encode_readback", nil);
    [copy copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(Width, Height, 1) toBuffer:pixels destinationOffset:0
    destinationBytesPerRow:RowBytes destinationBytesPerImage:RowBytes * Height];
    [copy endEncoding];

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [commands addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        (void)cb;
        dispatch_semaphore_signal(done);
    }];
    [commands commit];
    result[@"submitted"] = @YES;
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)))
        return failed(result, @"completion_timeout", nil);
    if (commands.status != MTLCommandBufferStatusCompleted)
        return failed(result, @"command_completion", commands.error);
    result[@"gpu_completed"] = @YES;

    // In viewport pixels the vertices are (8,8), (56,8), (8,55).
    // Double the pixel centers for integer coverage. None lies on an edge.
    const uint8_t *bytes = pixels.contents;
    unsigned mismatch = 0, redCount = 0;
    for (int y = 0; y < Height; ++y) {
        for (int x = 0; x < Width; ++x) {
            int dx = 2 * (x - 8) + 1, dy = 2 * (y - 8) + 1;
            bool inside = dx > 0 && dy > 0 && 47 * dx + 48 * dy < 2 * 48 * 47;
            const uint8_t expected[] = {inside ? 255 : 0, 0, inside ? 0 : 255, 255};
            const uint8_t *pixel = bytes + y * RowBytes + 4 * x;
            redCount += !memcmp(pixel, (uint8_t[]){255, 0, 0, 255}, 4);
            mismatch += memcmp(pixel, expected, 4) != 0;
        }
    }
    result[@"red_pixels"] = @(redCount);
    result[@"pixels_checked"] = @(Width * Height);
    result[@"pixel_mismatches"] = @(mismatch);
    result[@"pixels_match"] = @(!mismatch);
    return mismatch ? failed(result, @"pixel_comparison", nil) : 0;
}

int main(int argc, const char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "--help")) {
        puts("Run without arguments on an Apple M1 Ultra to draw an offscreen Metal triangle and verify its pixels.");
        return 0;
    }
    if (argc != 1) return 2;
    @autoreleasepool {
        NSMutableDictionary *result = [@{@"api": @"Metal", @"offscreen": @YES,
            @"os": NSProcessInfo.processInfo.operatingSystemVersionString,
            @"submitted": @NO, @"gpu_completed": [NSNull null],
            @"pixels_match": [NSNull null]} mutableCopy];
        int rc = render(result);
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:NULL];
        if (!json || fwrite(json.bytes, 1, json.length, stdout) != json.length || putchar('\n') == EOF) return 2;
        return rc;
    }
}
