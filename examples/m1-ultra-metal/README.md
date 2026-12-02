# M1 Ultra offscreen Metal render control

Validated on an Apple M1 Ultra Mac Studio, macOS build 26C5056a. After building the example:

```sh
./m1-ultra-metal-render
```

The program selects the Metal device named `Apple M1 Ultra` and reports its actual name and OS. Public Metal compiles the embedded vertex and fragment functions at run time. A render pass clears a 64×64 RGBA8 texture blue and draws a red triangle. A blit copies the private texture into a shared readback buffer in the same command buffer. The program waits up to 15 seconds for completion before reading the pixels.

A successful run exits 0 and reports `submitted: true`, `gpu_completed: true`, `pixels_match: true`, 4,096 pixels checked, 1,128 red pixels and zero mismatches. The other 2,968 pixels must be opaque blue. On failure, keep the JSON including `stopped_at` and the error if present. A null completion or pixel result is unverified. This is an offscreen Metal control. Display presentation and direct Mesa/Asahi submission require separate evidence.

To rebuild from this directory with Xcode Command Line Tools:

```sh
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=13.0 -O2 -Wall -Wextra -Werror -fobjc-arc -fblocks render.m -framework Foundation -framework Metal -o m1-ultra-metal-render
```
