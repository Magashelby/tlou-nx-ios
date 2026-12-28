#include "metal.h"

#include "../../menu/panel.h"

#if HOST_IOS
#import <QuartzCore/CAMetalLayer.h>
#include "../../platform/ios/ios_bridge.h"

namespace {

const char *present_msl = R"(
#include <metal_stdlib>
using namespace metal;
struct PresentOut {
    float4 pos [[position]];
    float2 uv;
};
vertex PresentOut present_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    PresentOut o;
    o.pos = float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = p;
    return o;
}
fragment float4 present_fs(PresentOut in [[stage_in]],
                           texture2d<float> tex [[texture(0)]],
                           sampler smp [[sampler(0)]],
                           constant uint &reversed [[buffer(0)]]) {
    float4 c = tex.sample(smp, in.uv);
    if (reversed) c = c.bgra;
    return float4(c.rgb, 1.0);
}
fragment float4 panel_fs(PresentOut in [[stage_in]],
                         texture2d<float> tex [[texture(0)]],
                         sampler smp [[sampler(0)]]) {
    return tex.sample(smp, in.uv);
}
)";

id<MTLRenderPipelineState> present_pipe;
id<MTLRenderPipelineState> panel_pipe;
id<MTLSamplerState> present_sampler;
id<MTLTexture> panel_textures[PANELS];
u32 panel_versions[PANELS];

bool ensure_present_pipelines(MTLPixelFormat format) {
    if (present_pipe && panel_pipe && present_sampler) return true;
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:[NSString stringWithUTF8String:present_msl] options:nil error:&error];
    if (!lib) {
        say("iOS present shader failed: %s", error ? error.localizedDescription.UTF8String : "unknown");
        return false;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"present_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"present_fs"];
    id<MTLFunction> pfs = [lib newFunctionWithName:@"panel_fs"];

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.colorAttachments[0].pixelFormat = format;
    present_pipe = [device newRenderPipelineStateWithDescriptor:desc error:&error];

    MTLRenderPipelineDescriptor *pdesc = [MTLRenderPipelineDescriptor new];
    pdesc.vertexFunction = vs;
    pdesc.fragmentFunction = pfs;
    pdesc.colorAttachments[0].pixelFormat = format;
    pdesc.colorAttachments[0].blendingEnabled = YES;
    pdesc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
    pdesc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pdesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pdesc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    panel_pipe = [device newRenderPipelineStateWithDescriptor:pdesc error:&error];

    MTLSamplerDescriptor *sdesc = [MTLSamplerDescriptor new];
    sdesc.minFilter = MTLSamplerMinMagFilterLinear;
    sdesc.magFilter = MTLSamplerMinMagFilterLinear;
    sdesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sdesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    present_sampler = [device newSamplerStateWithDescriptor:sdesc];
    return present_pipe && panel_pipe && present_sampler;
}

id<MTLTexture> panel_texture_for(u32 k, const Panel *panel) {
    id<MTLTexture> tex = panel_textures[k];
    if (!tex || tex.width != panel->width || tex.height != panel->height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:panel->width height:panel->height mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        tex = [device newTextureWithDescriptor:td];
        panel_textures[k] = tex;
        panel_versions[k] = ~0u;
    }
    if (panel_versions[k] != panel->version && panel->pixels) {
        [tex replaceRegion:MTLRegionMake2D(0, 0, panel->width, panel->height) mipmapLevel:0 withBytes:panel->pixels bytesPerRow:panel->width * 4];
        panel_versions[k] = panel->version;
    }
    return tex;
}

} // namespace

void screen_present_ios(id<MTLTexture> picture, bool reversed) {
    if (!picture) return;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)ios_metal_layer();
    if (!layer) return;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return;

    id<MTLTexture> target = drawable.texture;
    if (!ensure_present_pipelines(target.pixelFormat)) return;

    id<MTLTexture> src = picture;
    if (src.textureType != MTLTextureType2D) {
        src = [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
    }

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;

    // Aspect-fit 16:9 frame inside the iPhone display.
    double dw = (double)target.width;
    double dh = (double)target.height;
    double target_aspect = 16.0 / 9.0;
    double vw = dw, vh = dh, vx = 0.0, vy = 0.0;
    if (dw / dh > target_aspect) {
        vw = dh * target_aspect;
        vx = (dw - vw) * 0.5;
    } else {
        vh = dw / target_aspect;
        vy = (dh - vh) * 0.5;
    }

    id<MTLRenderCommandEncoder> enc = render_encoder(pass);
    [enc setViewport:(MTLViewport){vx, vy, vw, vh, 0.0, 1.0}];
    [enc setRenderPipelineState:present_pipe];
    [enc setFragmentTexture:src atIndex:0];
    [enc setFragmentSamplerState:present_sampler atIndex:0];
    u32 rev = reversed ? 1u : 0u;
    [enc setFragmentBytes:&rev length:sizeof rev atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    for (u32 k = 0; k < PANELS; ++k) {
        const Panel *panel = panel_shown(k);
        if (!panel || !panel->width || !panel->height) continue;
        id<MTLTexture> ptex = panel_texture_for(k, panel);
        if (!ptex) continue;
        double sx = vw / (double)SCREEN_WIDTH;
        double sy = vh / (double)SCREEN_HEIGHT;
        MTLViewport pvp = {
            vx + (double)panel->x * sx,
            vy + (double)panel->y * sy,
            (double)panel->width * sx,
            (double)panel->height * sy,
            0.0, 1.0,
        };
        [enc setViewport:pvp];
        [enc setRenderPipelineState:panel_pipe];
        [enc setFragmentTexture:ptex atIndex:0];
        [enc setFragmentSamplerState:present_sampler atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }

    present_drawable(drawable);
}
#endif

CGImageRef panels_over(CGImageRef picture, CGColorSpaceRef space) {
    if (!panel_shown(PANEL_MENU) && !panel_shown(PANEL_PROGRESS)) return picture;
    CGContextRef screen = CGBitmapContextCreate(NULL, SCREEN_WIDTH, SCREEN_HEIGHT, 8, SCREEN_WIDTH * 4, space, kCGImageAlphaNoneSkipLast);
    CGContextDrawImage(screen, CGRectMake(0, 0, SCREEN_WIDTH, SCREEN_HEIGHT), picture);
    CGImageRelease(picture);
    for (u32 k = 0; k < PANELS; ++k) {
        const Panel *panel = panel_shown(k);
        if (!panel) continue;
        CGContextRef from = CGBitmapContextCreate((void *)panel->pixels, panel->width, panel->height, 8, panel->width * 4, space, kCGImageAlphaPremultipliedLast);
        CGImageRef over = CGBitmapContextCreateImage(from);
        CGContextDrawImage(screen, CGRectMake(panel->x, SCREEN_HEIGHT - panel->y - panel->height, panel->width, panel->height), over);
        CGImageRelease(over);
        CGContextRelease(from);
    }
    picture = CGBitmapContextCreateImage(screen);
    CGContextRelease(screen);
    return picture;
}
