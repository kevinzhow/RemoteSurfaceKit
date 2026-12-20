#include <flutter/runtime_effect.glsl>
precision highp float;
uniform vec2 imageSize;
uniform vec2 imageOffset;
uniform float opaque;
uniform sampler2D sourceImage;
out vec4 fragColor;
void main() {
    vec4 p = texture(sourceImage, (FlutterFragCoord().xy + imageOffset) / imageSize);
    fragColor = vec4(p.rgb, mix(p.a, 1.0, opaque));
}
