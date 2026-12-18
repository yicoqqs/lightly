//!PARAM warmth
//!TYPE float
//!MINIMUM -1.0
//!MAXIMUM 1.0
0.0

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Lightly color temperature
vec4 hook() {
    vec4 pixel = HOOKED_tex(HOOKED_pos);
    // Adjust the final RGB balance without raising peak levels or lifting black.
    vec3 gain = warmth < 0.0 ? vec3(0.92, 0.965, 1.0) : vec3(1.0, 0.965, 0.92);
    pixel.rgb *= mix(vec3(1.0), gain, abs(warmth));
    return pixel;
}
