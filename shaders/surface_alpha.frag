#include <flutter/runtime_effect.glsl>
precision highp float;
uniform vec2 imageSize;
uniform sampler2D colorImage;
uniform sampler2D alphaImage;
out vec4 fragColor;
void main() {
    vec2 uv = FlutterFragCoord().xy / imageSize;
    // RDP Alpha replaces coverage independently of RGB. Multiplying the
    // existing RGB again would darken already premultiplied window edges.
    float coverage = texture(alphaImage, uv).a;
    vec3 colour = texture(colorImage, uv).rgb;
    // Both sides are premultiplied, so no channel may exceed the coverage it
    // is multiplied by. They arrive from different codecs — the colour from a
    // lossy one — and a channel a few units above its coverage is a valid
    // colour no longer: display divides it back out, and at the low coverage
    // of an antialiased window edge that turns a small chroma error into a
    // saturated one. A green fringe around a window, during exactly the
    // animation that puts its edge through the video encoder, was this.
    fragColor = vec4(min(colour, vec3(coverage)), coverage);
}
