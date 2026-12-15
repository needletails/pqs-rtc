//
//  MetalShaders.metal
//  
//
//  Created by Cole M on 7/17/24.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

#ifdef __APPLE__

#include <metal_stdlib>
using namespace metal;

// Packed 2vuy camera frames (macOS).
kernel void ycbcrToRGBKernel(texture2d<half, access::read> yuvTexture [[ texture(0) ]],
                              texture2d<half, access::write> rgbTexture [[ texture(1) ]],
                              uint2 gid [[ thread_position_in_grid ]]) {
    half4 yuv = yuvTexture.read(gid);
    half y  = yuv.y; // Y
    half cb = yuv.z; // Cb
    half cr = yuv.x; // Cr
    
    // Light-weight matrix form (avoids float4x4 multiply and multiple reads).
    // Note: coefficients preserved from the original kernel.
    half r = y + half(1.4020) * cr + half(-0.7010);
    half g = y + half(-0.3441) * cb + half(-0.7141) * cr + half(0.5291);
    half b = y + half(1.7720) * cb + half(-0.8860);
    
    half4 rgba = half4(saturate(r), saturate(g), saturate(b), half(1.0));
    rgbTexture.write(rgba, gid);
}

kernel void ycbcrToRgb(texture2d<half, access::read> yTexture [[texture(0)]],
                       texture2d<half, access::read> uvTexture [[texture(1)]],
                       texture2d<half, access::write> rgbTexture [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {

    // Most WebRTC-decoded Apple video frames arrive as limited-range YUV.
    // Use BT.709 video-range coefficients so remote H264/HD content does not skew green.
    half y = yTexture.read(gid).r;
    half2 uv = uvTexture.read(gid / 2).rg - half2(0.5h, 0.5h);
    half u = uv.x;
    half v = uv.y;
    half yPrime = max(y - half(16.0h / 255.0h), half(0.0h)) * half(255.0h / 219.0h);

    half r = yPrime + half(1.7927411h) * v;
    half g = yPrime - half(0.2132486h) * u - half(0.5329093h) * v;
    half b = yPrime + half(2.1124018h) * u;

    // Write the RGB values to the output texture
    rgbTexture.write(half4(saturate(r), saturate(g), saturate(b), half(1.0)), gid);
}

kernel void i420ToRgb(texture2d<half, access::read> yTexture [[texture(0)]],
                      texture2d<half, access::read> uTexture [[texture(1)]],
                      texture2d<half, access::read> vTexture [[texture(2)]],
                      texture2d<half, access::write> rgbTexture [[texture(3)]],
                      uint2 gid [[thread_position_in_grid]]) {

    half y = yTexture.read(gid).r;

    uint2 uvGid = gid / 2;
    half u = uTexture.read(uvGid).r - half(0.5);
    half v = vTexture.read(uvGid).r - half(0.5);
    half yPrime = max(y - half(16.0h / 255.0h), half(0.0h)) * half(255.0h / 219.0h);

    // Match NV12 conversion: BT.709 video-range for Apple/WebRTC remote video.
    half r = yPrime + half(1.7927411h) * v;
    half g = yPrime - half(0.2132486h) * u - half(0.5329093h) * v;
    half b = yPrime + half(2.1124018h) * u;


    // Write the RGB values to the output texture
    rgbTexture.write(half4(saturate(r), saturate(g), saturate(b), half(1.0)), gid);
}

typedef struct {
    float4 renderedCoordinate [[position]];
    float2 textureCoordinate;
} TextureMappingVertex;

// xScale is 1, or -1 for a mirrored picture.
vertex TextureMappingVertex mapTexture(unsigned int vertex_id [[ vertex_id ]],
                                       constant float &xScale [[ buffer(0) ]]) {
    float4x4 renderedCoordinates = float4x4(float4( -1.0, -1.0, 0.0, 1.0 ),
                                            float4(  1.0, -1.0, 0.0, 1.0 ),
                                            float4( -1.0,  1.0, 0.0, 1.0 ),
                                            float4(  1.0,  1.0, 0.0, 1.0 ));
    
    float4x2 textureCoordinates = float4x2(float2( 0.0, 1.0 ),
                                           float2( 1.0, 1.0 ),
                                           float2( 0.0, 0.0 ),
                                           float2( 1.0, 0.0 ));
    TextureMappingVertex outVertex;
    outVertex.renderedCoordinate = renderedCoordinates[vertex_id] * float4(xScale, 1.0, 1.0, 1.0);
    outVertex.textureCoordinate = textureCoordinates[vertex_id];
    
    return outVertex;
}

fragment half4 displayTexture(TextureMappingVertex mappingVertex [[ stage_in ]],
                              texture2d<float, access::sample> texture [[ texture(0) ]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    
    return half4(texture.sample(s, mappingVertex.textureCoordinate));
}
#endif
