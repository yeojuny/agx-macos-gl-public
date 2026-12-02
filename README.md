# OpenGL 4.6 on Apple Silicon macOS — AGX research

An experimental Mesa/Asahi research project. This public snapshot includes the offline shader fixtures, read-only device discovery and reproducible public Metal controls. The goal is a reusable user-space OpenGL 4.6 implementation for macOS applications. It is **not** an installable OpenGL driver, a working native command submission backend, or a BAR release.

## What works and what doesn't

| Evidence | Status |
| --- | --- |
| M1 Ultra device identification through Mesa EGL | Verified on Apple M1 Ultra, macOS build 26C5056a |
| Mesa Gallium compute shader preparation on M1 Ultra | Verified: 48-byte control and 316-byte preamble fixture both matched their offline reference byte for byte; neither was submitted |
| Public Metal offscreen control | Verified: 4,096 of 4,096 pixels matched on M1 Ultra |
| Native Mesa same-session data buffer allocation/import and release | Not run: no supported provider is present |
| Mesa direct command submission, completion and readback | Not verified |
| OpenGL 4.6 compatibility or game performance | Not verified |

Metal and offline compiler results are independent controls, not evidence of native Mesa GPU execution. The Gallium observations above refer to an internal prototype; the full prototype and private work history are not part of this snapshot.

### M1 Ultra preamble check (December 2, 2026)

On an Apple M1 Ultra running macOS build `26C5056a`, the internal Gallium prototype returned exactly 316 bytes for the preamble fixture: a 48-byte main program at byte 0 and a 188-byte preamble at byte 128. The returned bytes matched a separately rebuilt, pinned offline compiler reference (SHA-256 `590400cc537d7895f0eb2f718b1d9d09ea90a6dc189b4239dde7a2d3c58efb2b`). A 315-byte destination was rejected without changing its contents or guard bytes; the getter reported not ready after unbinding.

This validates CPU-side shader preparation and retrieval on the target Mac only. No native GPU buffer allocation, command submission, or GPU readback was exercised by this test.

## Reproduce the public controls

Requires an Apple Silicon Mac and Xcode Command Line Tools.

```sh
make mac-tools
build/agx-iokit-list
build/darwin-probe --compute
build/surface-probe
```

The tools use public SDK calls. Before sharing output, strip any machine-specific paths and local identifiers. For the separate M1 Ultra triangle control, see [the example](examples/m1-ultra-metal/README.md). For the CPU-only Linux shader reproduction, see [the compiler guide](mesa/README.md).

## Help wanted: the first native data buffer

Does a **documented and supported** API or upstream implementation on macOS let a user-space Mesa backend acquire or officially import one owned 16 KiB data buffer into the **same GPU address space as its submission queue**, then explicitly release it before the session closes? An API declaration, maintained upstream example, or a minimal reproducible supported example with hardware model and OS build would help. A separate Metal allocation, a GPU address alone, or a CPU-only mock does not show that the direct queue can use that resource.

Open an issue with pointers or reproducible evidence. Do not share secrets, raw private interface captures, or machine identifiers. No changes to platform security or use of undocumented privileged requests are required for the public controls.

## Upstream

The offline fixture builds against a pinned public [Mesa](https://gitlab.freedesktop.org/mesa/mesa) source tree; this repository does not vendor that tree. Existing source notices are preserved. See Mesa's own source tree for its license notices.
