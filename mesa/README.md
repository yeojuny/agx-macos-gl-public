# Offline Mesa AGX graphics compiler

The two included GLSL 4.60 shaders compiled into Apple GPU machine code on x86-64 Linux with Mesa `27.0.0-devel`, commit `d8cfbe8276693d0c97bc270baa354840799c1f01`. The vertex shader computes a full-screen triangle from `gl_VertexID`. The fragment shader writes `(0.125, 0.5, 0.875, 1.0)` to a single-sample RGBA8 attachment. Mesa’s own instruction decoders agree on every instruction through `stop`. The compiler ran entirely on the CPU. GPU execution, pixel readback and creation of a macOS OpenGL context remain unverified.

| Stage | OpenGL SPIR-V | Complete AGX binary | Instructions through `stop` | Decoded output |
| --- | ---: | ---: | ---: | --- |
| Vertex | 1,272 bytes | 94 bytes | 14 (78 bytes) | Vertex ID feeds position arithmetic. Four `st_var` instructions write the four position components. |
| Fragment | 380 bytes | 54 bytes | 7 (38 bytes) | Four constants, `pixwait`, `st_tile` with `u8norm, xyzw`, then `stop`. |


## Reproduce on Linux

The verified host used a C/C++ compiler, Python, Meson 1.12.1, Ninja 1.13.2, LLVM and Clang 19.1.7, a matching SPIR-V LLVM translator, glslang 15.2.0 and SPIRV-Tools 2025.1. Debian 13 development packages include `build-essential`, `pkg-config`, `meson`, `ninja-build`, `python3-mako`, `python3-yaml`, `python3-packaging`, `llvm-19-dev`, `libclang-19-dev`, `libclang-cpp19-dev`, `libllvmspirvlib-19-dev`, `spirv-tools`, `glslang-tools`, `zlib1g-dev`, `libzstd-dev` and `libexpat1-dev`. Meson 1.7 and newer satisfies the pinned source’s version constraint. Keep LLVM, Clang and the translator on the same major/minor series. Place their tools on `PATH`.

From the project root, use a new work directory. The script verifies the source archive before unpacking it.

```sh
pin=d8cfbe8276693d0c97bc270baa354840799c1f01
curl -fL -o /tmp/mesa-agx-pin.tar.gz "https://codeload.github.com/chaotic-cx/mesa-mirror/tar.gz/$pin"
python3 tools/mesa-offline.py /tmp/mesa-agx-pin.tar.gz /tmp/mesa-agx-build -j 6
cat /tmp/mesa-agx-build/results/results.json
```

The expected archive SHA-256 is `35e106fa94a189c62b57dd9da9b12a988fba34c77563cd71ec9c47d1f6d15dc9`. A local upstream Git checkout with `HEAD` at the pin is also valid as the first argument. The script exports that commit into the requested work directory, appends its Meson target there, and uses the upstream C sources for NIR, AGX code generation, vertex output and tilebuffer lowering. The script enables compiler assertions and builds only the host-side target and its dependencies. `configure.log` and `build.log` contain the full build output. The code fixture has been verified on Linux. A Darwin host build has yet to be tested.

## Inspect or repeat one stage

```sh
run=/tmp/mesa-agx-build
compiler="$run/build/src/asahi/clc/agx-offline-gl"
glslangValidator -G -o "$run/fragment.spv" mesa/shaders/solid.frag
spirv-val --target-env opengl4.5 "$run/fragment.spv"
"$compiler" frag "$run/fragment.spv" "$run/fragment.agx" > "$run/fragment.asm"
cat "$run/fragment.asm"
```

`-G` requests OpenGL semantics. `opengl4.5` is the OpenGL target environment exposed by this version of `spirv-val`. Both source files declare GLSL 4.60. The adapter translates the `main` entry point with Mesa’s `NIR_SPIRV_OPENGL` mode, calls `agx_preprocess_nir`, applies Asahi vertex-output or tilebuffer lowering, and calls `agx_compile_shader_nir`. Its tested interface covers this procedural vertex shader, one color output and one unblended RGBA8 target. General buffer bindings, textures, user varyings, blending and multisampling require additional driver state and lowering.

## Independent upstream compute check

The unmodified Mesa executables can also compile the small OpenCL affine-transform fixture. These commands produced 912 bytes of SPIR-V, then a `g13g` kernel record with a 162-byte AGX binary. The generated record embeds compiler metadata before the instructions.

```sh
run=/tmp/mesa-agx-build
"$run/build/src/compiler/clc/mesa_clc" -o "$run/affine.spv" mesa/shaders/affine.cl -- -cl-std=CL2.0
"$run/build/src/asahi/clc/asahi_clc" "$run/affine.spv" "$run/affine.h" "$run/affine.c"
```

Pinned upstream source is available in [Mesa](https://gitlab.freedesktop.org/mesa/mesa/-/tree/d8cfbe8276693d0c97bc270baa354840799c1f01/src/asahi).
