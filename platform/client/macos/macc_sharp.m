// telecons macOS client: keep-sharp (macc.h, core/sharp).
//
// The decoder follows each frame's plan on the GPU, in two compute passes over the
// NV12 (or 10-bit 'x420') planes:
//
//   copyCells  COPY cells: the decoded picture, scaled to the sharp size, into the copy
//              (one private texture per plane, kept across frames).
//   compose    when cells HOLD: a new buffer at the sharp size with the copy in HOLD
//              cells and the scaled picture everywhere else. That buffer is what the
//              presenter draws instead of the decoded picture. With `badge`, it also
//              carries a small star at the top right (never in the copy), so holds
//              are easy to see when testing.
//
// The same kernels as the iOS app (ios/TeleconsShared.swift, SharpKeeper). The planes
// are sampled within the picture's display size (its clean aperture), not the
// buffer's, which VideoToolbox may pad.

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "macc.h"
#include "macc_internal.h"

static NSString *const kSource = @"#include <metal_stdlib>\n"
                                  "using namespace metal;\n"
                                  "struct Grid { uint cols; uint rows; uint cell; uint scale; float2 uv; uint badge; uint pad; };\n"
                                  "static uint cellOf(uint2 gid, constant Grid &g) {\n"
                                  "    uint2 sp = gid * g.scale;\n"
                                  "    return min(sp.y / g.cell, g.rows - 1) * g.cols + min(sp.x / g.cell, g.cols - 1);\n"
                                  "}\n"
                                  "// The keep-sharp mark: a four-point star near the top right corner,\n"
                                  "// white on a dark rim. 2 inside, 1 on the rim, else 0.\n"
                                  "static int badgeAt(uint2 gid, constant Grid &g, uint w, uint h) {\n"
                                  "    if (g.badge == 0) return 0;\n"
                                  "    float r = max(10.0, float(h * g.scale) * 0.022);\n"
                                  "    float2 c = float2(float(w * g.scale) - 1.8 * r, 1.8 * r);\n"
                                  "    float2 d = abs(float2(gid * g.scale) + 0.5 * float(g.scale) - c) / r;\n"
                                  "    float s = sqrt(d.x) + sqrt(d.y);\n"
                                  "    return s < 1.0 ? 2 : (s < 1.3 ? 1 : 0);\n"
                                  "}\n"
                                  "constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);\n"
                                  "kernel void copyCells(texture2d<float, access::sample> video [[texture(0)]],\n"
                                  "                      texture2d<float, access::write> copy [[texture(1)]],\n"
                                  "                      constant uchar *ops [[buffer(0)]], constant Grid &g [[buffer(1)]],\n"
                                  "                      uint2 gid [[thread_position_in_grid]]) {\n"
                                  "    if (gid.x >= copy.get_width() || gid.y >= copy.get_height()) return;\n"
                                  "    if (ops[cellOf(gid, g)] != 1) return;\n"
                                  "    float2 uv = (float2(gid) + 0.5) / float2(copy.get_width(), copy.get_height()) * g.uv;\n"
                                  "    copy.write(video.sample(lin, uv), gid);\n"
                                  "}\n"
                                  "kernel void compose(texture2d<float, access::sample> video [[texture(0)]],\n"
                                  "                    texture2d<float, access::read> copy [[texture(1)]],\n"
                                  "                    texture2d<float, access::write> out [[texture(2)]],\n"
                                  "                    constant uchar *ops [[buffer(0)]], constant Grid &g [[buffer(1)]],\n"
                                  "                    uint2 gid [[thread_position_in_grid]]) {\n"
                                  "    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;\n"
                                  "    int b = badgeAt(gid, g, out.get_width(), out.get_height());\n"
                                  "    if (b != 0) {\n"
                                  "        out.write(g.scale == 1 ? float4(b == 2 ? 0.92 : 0.07) : float4(0.5, 0.5, 0, 0), gid);\n"
                                  "        return;\n"
                                  "    }\n"
                                  "    if (ops[cellOf(gid, g)] == 2) { out.write(copy.read(gid), gid); return; }\n"
                                  "    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height()) * g.uv;\n"
                                  "    out.write(video.sample(lin, uv), gid);\n"
                                  "}\n";

typedef struct {
    uint32_t cols, rows, cell, scale;
    float uv[2];
    uint32_t badge, pad;
} grid;

@interface MaccSharpObj : NSObject {
  @public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> copy_pipe;
    id<MTLComputePipelineState> compose_pipe;
    CVMetalTextureCacheRef cache;
    id<MTLTexture> copy_y;
    id<MTLTexture> copy_c;
    OSType copy_format;
    uint32_t space;
    CVPixelBufferPoolRef pool;
    uint32_t pool_w, pool_h;
    OSType pool_format;
}
@end

@implementation MaccSharpObj
- (void)dealloc {
    if (pool) CVPixelBufferPoolRelease(pool);
    if (cache) CFRelease(cache);
}
@end

#define S(h) ((__bridge MaccSharpObj *)(h))

static int ten_bit_format(OSType f) {
    return f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
}

static int known_format(OSType f) {
    return ten_bit_format(f) || f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

int macc_sharp_available(void) {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    return d != nil;
}

macc_status macc_sharp_create(macc_sharp **out) {
    *out = NULL;
    MaccSharpObj *s = [MaccSharpObj new];
    s->device = MTLCreateSystemDefaultDevice();
    if (!s->device) return MACC_E_NO_DEVICE;
    s->queue = [s->device newCommandQueue];
    NSError *err = nil;
    id<MTLLibrary> lib = [s->device newLibraryWithSource:kSource options:nil error:&err];
    if (!lib || !s->queue) {
        NSLog(@"telecons keep-sharp: Metal library: %@", err);
        return MACC_E_METAL;
    }
    id<MTLFunction> fc = [lib newFunctionWithName:@"copyCells"];
    id<MTLFunction> fo = [lib newFunctionWithName:@"compose"];
    s->copy_pipe = fc ? [s->device newComputePipelineStateWithFunction:fc error:&err] : nil;
    s->compose_pipe = fo ? [s->device newComputePipelineStateWithFunction:fo error:&err] : nil;
    if (!s->copy_pipe || !s->compose_pipe) {
        NSLog(@"telecons keep-sharp: Metal pipeline: %@", err);
        return MACC_E_METAL;
    }
    if (CVMetalTextureCacheCreate(NULL, NULL, s->device, NULL, &s->cache) != kCVReturnSuccess) return MACC_E_METAL;
    *out = (__bridge_retained macc_sharp *)s;
    return MACC_OK;
}

void macc_sharp_destroy(macc_sharp *h) {
    if (!h) return;
    CFBridgingRelease(h);
}

static id<MTLTexture> make_texture(MaccSharpObj *s, MTLPixelFormat f, uint32_t w, uint32_t h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    return [s->device newTextureWithDescriptor:d];
}

// A plane of `pb` as a texture; *cv (released by the caller) keeps it alive.
static id<MTLTexture> plane_texture(MaccSharpObj *s, CVPixelBufferRef pb, size_t plane, MTLPixelFormat f,
                                    CVMetalTextureRef *cv) {
    *cv = NULL;
    size_t w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane);
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, s->cache, pb, NULL, f, w, h, plane, cv) != kCVReturnSuccess)
        return nil;
    return CVMetalTextureGetTexture(*cv);
}

static CVPixelBufferRef output_buffer(MaccSharpObj *s, uint32_t w, uint32_t h, OSType format, CVPixelBufferRef like) {
    if (!s->pool || s->pool_w != w || s->pool_h != h || s->pool_format != format) {
        if (s->pool) CVPixelBufferPoolRelease(s->pool);
        s->pool = NULL;
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey : @(format),
            (__bridge NSString *)kCVPixelBufferWidthKey : @(w),
            (__bridge NSString *)kCVPixelBufferHeightKey : @(h),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &s->pool) != kCVReturnSuccess)
            return NULL;
        s->pool_w = w;
        s->pool_h = h;
        s->pool_format = format;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, s->pool, &pb) != kCVReturnSuccess) return NULL;
    CVBufferPropagateAttachments(like, pb);
    return pb;
}

static void dispatch(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pipe, NSUInteger w, NSUInteger h) {
    NSUInteger tw = pipe.threadExecutionWidth;
    NSUInteger th = pipe.maxTotalThreadsPerThreadgroup / tw;
    if (th == 0) th = 1;
    [enc dispatchThreadgroups:MTLSizeMake((w + tw - 1) / tw, (h + th - 1) / th, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

macc_status macc_sharp_apply(macc_sharp *h, const macc_sharp_plan *p, const macc_frame *video, void **out_pixel_buffer) {
    *out_pixel_buffer = NULL;
    MaccSharpObj *s = S(h);
    CVPixelBufferRef pb = (CVPixelBufferRef)video->pixel_buffer;
    if (!p || !pb || !p->ops || p->width == 0 || p->height == 0 || p->cols == 0 || p->rows == 0 || p->cell == 0)
        return MACC_E_INVALID;
    OSType format = CVPixelBufferGetPixelFormatType(pb);
    if (!known_format(format)) return MACC_E_UNSUPPORTED;
    const int ten = ten_bit_format(format);
    const MTLPixelFormat fy = ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    const MTLPixelFormat fc = ten ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    const uint32_t w = p->width, hh = p->height;

    if (p->reset || p->space != s->space || !s->copy_y || s->copy_y.width != w || s->copy_y.height != hh ||
        s->copy_format != format) {
        s->space = p->space;
        s->copy_format = format;
        s->copy_y = make_texture(s, fy, w, hh);
        s->copy_c = make_texture(s, fc, (w + 1) / 2, (hh + 1) / 2);
        if (!s->copy_y || !s->copy_c) {
            s->copy_y = s->copy_c = nil;
            return MACC_E_METAL;
        }
    }

    CVMetalTextureRef cvs[4] = {NULL, NULL, NULL, NULL};
    CVPixelBufferRef out = NULL;
    macc_status st = MACC_E_METAL;
    @autoreleasepool {
        id<MTLTexture> vy = plane_texture(s, pb, 0, fy, &cvs[0]);
        id<MTLTexture> vc = plane_texture(s, pb, 1, fc, &cvs[1]);
        id<MTLBuffer> ops = [s->device newBufferWithBytes:p->ops
                                                   length:(NSUInteger)p->cols * p->rows
                                                  options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (vy && vc && ops && cb && enc) {
            // The display size within the (possibly padded) buffer, as texture coordinates.
            const float u = (float)video->width / (float)CVPixelBufferGetWidth(pb);
            const float v = (float)video->height / (float)CVPixelBufferGetHeight(pb);
            grid gy = {p->cols, p->rows, p->cell, 1, {u, v}, p->badge != 0, 0};
            grid gc = {p->cols, p->rows, p->cell, 2, {u, v}, p->badge != 0, 0};
            if (p->copies > 0) {
                [enc setComputePipelineState:s->copy_pipe];
                [enc setBuffer:ops offset:0 atIndex:0];
                id<MTLTexture> src[2] = {vy, vc}, dst[2] = {s->copy_y, s->copy_c};
                grid *g[2] = {&gy, &gc};
                for (int i = 0; i < 2; i++) {
                    [enc setTexture:src[i] atIndex:0];
                    [enc setTexture:dst[i] atIndex:1];
                    [enc setBytes:g[i] length:sizeof(grid) atIndex:1];
                    dispatch(enc, s->copy_pipe, dst[i].width, dst[i].height);
                }
            }
            int ok = 1;
            if (p->held > 0 || p->badge) {
                out = output_buffer(s, w, hh, format, pb);
                id<MTLTexture> oy = out ? plane_texture(s, out, 0, fy, &cvs[2]) : nil;
                id<MTLTexture> oc = out ? plane_texture(s, out, 1, fc, &cvs[3]) : nil;
                if (oy && oc) {
                    [enc setComputePipelineState:s->compose_pipe];
                    [enc setBuffer:ops offset:0 atIndex:0];
                    id<MTLTexture> src[2] = {vy, vc}, cp[2] = {s->copy_y, s->copy_c}, dst[2] = {oy, oc};
                    grid *g[2] = {&gy, &gc};
                    for (int i = 0; i < 2; i++) {
                        [enc setTexture:src[i] atIndex:0];
                        [enc setTexture:cp[i] atIndex:1];
                        [enc setTexture:dst[i] atIndex:2];
                        [enc setBytes:g[i] length:sizeof(grid) atIndex:1];
                        dispatch(enc, s->compose_pipe, dst[i].width, dst[i].height);
                    }
                } else {
                    ok = 0;
                }
            }
            [enc endEncoding];
            [cb commit];
            // The copy must be current before the next frame's plan and the output written
            // before it is drawn; at about a millisecond, waiting is simpler than fencing.
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) {
                NSLog(@"telecons keep-sharp: command buffer: %@", cb.error);
                ok = 0;
            }
            st = ok ? MACC_OK : MACC_E_METAL;
        } else if (enc) {
            [enc endEncoding];
        }
    }
    for (int i = 0; i < 4; i++)
        if (cvs[i]) CFRelease(cvs[i]);
    if (st != MACC_OK) {
        if (out) CVPixelBufferRelease(out);
        return st;
    }
    *out_pixel_buffer = out;
    return MACC_OK;
}

void macc_sharp_release(void *pixel_buffer) {
    if (pixel_buffer) CVPixelBufferRelease((CVPixelBufferRef)pixel_buffer);
}
