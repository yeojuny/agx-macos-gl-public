#!/usr/bin/env python3
"""Build and verify the two offline GLSL fixtures against one Mesa revision."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys


PIN = "d8cfbe8276693d0c97bc270baa354840799c1f01"
ARCHIVE_SHA256 = "35e106fa94a189c62b57dd9da9b12a988fba34c77563cd71ec9c47d1f6d15dc9"
FIXTURES = Path(__file__).resolve().parents[1] / "mesa"
TARGET = "src/asahi/clc/agx-offline-gl"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def capture(*args):
    return subprocess.check_output(args, text=True).strip()


def logged(command, log):
    print(f"Running {command[0]} (log {log})", flush=True)
    with log.open("w") as stream:
        result = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT)
    if result.returncode:
        print("\n".join(log.read_text(errors="replace").splitlines()[-24:]), file=sys.stderr)
        result.check_returncode()


def stage(source, work):
    if source.is_dir():
        if capture("git", "-C", source, "rev-parse", "HEAD") != PIN:
            raise ValueError(f"Mesa checkout must point at {PIN}")
        archive = work / "upstream.tar"
        subprocess.run(["git", "-C", source, "archive", "--prefix=mesa/",
                        f"--output={archive}", PIN], check=True)
    else:
        archive = source
        if sha256(archive) != ARCHIVE_SHA256:
            raise ValueError("Mesa archive SHA-256 differs from the pinned public mirror archive")
    staged = work / "mesa"
    staged.mkdir()
    subprocess.run(["tar", "-xf", archive, "--strip-components=1", "-C", staged], check=True)
    target_dir = staged / "src/asahi/clc"
    shutil.copyfile(FIXTURES / "agx-offline-gl.c", target_dir / "agx-offline-gl.c")
    with (target_dir / "meson.build").open("a") as meson:
        meson.write("\n" + (FIXTURES / "offline.meson").read_text())
    return staged


def compare_decoders(isa, data, listing):
    # Both upstream implementations use the pinned XML instruction definitions.
    sys.path.insert(0, str(isa))
    try:
        from test.disasm import disasm
    finally:
        sys.path.pop(0)
    offset = 0
    text = []
    for line in listing.splitlines():
        match = re.fullmatch(r"\s*([0-9a-f]+):\s+([0-9a-f]+)\s+(.+)", line)
        if not match or int(match[1], 16) != offset:
            raise ValueError(f"invalid instruction offset in {line!r}")
        size, instruction = disasm(int.from_bytes(data[offset:offset + 16], "little"))
        if (size <= 0 or data[offset:offset + size].hex() != match[2]
                or instruction.split() != match[3].split()):
            raise ValueError(f"AGX C and Python disassemblers disagree at byte {offset}")
        offset += size
        text.append(" ".join(instruction.split()))
    if not text or text[-1] != "stop" or data[offset:] != b"\x08\x00" * 8:
        raise ValueError("unexpected AGX stop or trailing trap padding")
    return text, offset


def compile_stage(source, compiler, isa, dest):
    name = source.name
    stage = source.suffix[1:]
    spirv = dest / f"{name}.spv"
    binary = dest / f"{name}.agx"
    assembly = dest / f"{name}.asm"
    subprocess.run(["glslangValidator", "-G", "-o", spirv, source], check=True)
    subprocess.run(["spirv-val", "--target-env", "opengl4.5", spirv], check=True)
    env = dict(os.environ, AGX_MESA_DEBUG="", NIR_DEBUG="")
    result = subprocess.run([compiler, stage, spirv, binary], env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    match = re.fullmatch(rf"{stage} binary=(\d+) main_offset=0 main_size=(\d+) gprs=(\d+)\n",
                         result.stderr)
    if result.returncode or not match:
        raise ValueError(f"AGX compiler rejected {name}\n{result.stderr}")
    data = binary.read_bytes()
    if len(data) != int(match[1]) or len(data) != int(match[2]):
        raise ValueError(f"inconsistent main-program size for {name}")
    instructions, body_size = compare_decoders(isa, data, result.stdout)
    assembly.write_text(result.stdout)
    return instructions, {
        "source_sha256": sha256(source), "spirv_bytes": spirv.stat().st_size,
        "spirv_sha256": sha256(spirv), "agx_bytes": len(data), "agx_sha256": sha256(binary),
        "decoded_instructions_through_stop": len(instructions),
        "bytes_through_stop": body_size, "gpr_half_registers": int(match[3]),
    }


def verify_fixtures(staged, build, work):
    isa = staged / "src/asahi/isa"
    cases = isa / "test/cases.txt"
    subprocess.run([sys.executable, isa / "test-disasm.py", cases], check=True)
    dest = work / "results"
    dest.mkdir()
    vs, vertex = compile_stage(FIXTURES / "shaders/triangle.vert", build / TARGET, isa, dest)
    slots = [int(match[1]) for op in vs
             if (match := re.fullmatch(r"st_var [^,]+, ([0-3])(?:, last)?", op))]
    if sorted(slots) != [0, 1, 2, 3] or sum(op.startswith("st_var ") for op in vs) != 4:
        raise ValueError("vertex shader must write all four position components exactly once")
    if not any("$r5" in op for op in vs) or not any(op.endswith(", last") for op in vs):
        raise ValueError("missing vertex-ID input or final varying-store marker")
    fs, fragment = compile_stage(FIXTURES / "shaders/solid.frag", build / TARGET, isa, dest)
    color = (0.125, 0.5, 0.875, 1.0)
    for i, value in enumerate(color):
        bits = struct.unpack("<I", struct.pack("<f", value))[0]
        if f"ldimm r{i}, {bits}" not in fs:
            raise ValueError(f"missing fragment component {i}")
    if not any(op.startswith("st_tile ") and op.endswith("u8norm, xyzw") for op in fs):
        raise ValueError("fragment shader must write four channels to the RGBA8 tilebuffer")
    kernels = (build / "src/asahi/clc/libagx_shaders.c").read_text()
    report = {
        "mesa_commit": PIN, "mesa_version": (staged / "VERSION").read_text().strip(),
        "host": f"{platform.system()} {platform.machine()}",
        "glslang": capture("glslangValidator", "--version").splitlines()[0],
        "spirv_tools": capture("spirv-val", "--version").splitlines()[0],
        "gpu_execution": False, "upstream_disasm_cases": len(cases.read_text().splitlines()),
        "upstream_precompiled_kernel_arrays": len(re.findall(r"^static const uint32_t ", kernels, re.M)),
        "triangle.vert": vertex, "solid.frag": fragment,
    }
    (dest / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    print(f"Verified outputs in {dest}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="pinned Mesa git checkout or verified source archive")
    parser.add_argument("work", type=Path, help="new directory for Mesa, build logs and outputs")
    parser.add_argument("-j", "--jobs", type=int, default=min(8, os.cpu_count() or 1))
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("jobs must be positive")
    source, work = args.source.resolve(strict=True), args.work.resolve()
    if work.exists():
        parser.error(f"choose a new work directory ({work} already exists)")
    programs = ["meson", "ninja", "tar", "glslangValidator", "spirv-val"]
    if source.is_dir():
        programs.append("git")
    missing = [program for program in programs if shutil.which(program) is None]
    if missing:
        parser.error("missing tools: " + ", ".join(missing))
    work.mkdir(parents=True)
    staged = stage(source, work)
    build = work / "build"
    logged(["meson", "setup", build, staged, "--buildtype=debug", "--wrap-mode=nofallback",
            "-Db_ndebug=false", "-Dgallium-drivers=", "-Dvulkan-drivers=", "-Dplatforms=",
            "-Dglx=disabled", "-Degl=disabled", "-Dgbm=disabled", "-Dopengl=false",
            "-Dgles1=disabled", "-Dgles2=disabled", "-Dllvm=enabled", "-Dtools=asahi",
            "-Dshader-cache=disabled", "-Dbuild-tests=false"], work / "configure.log")
    logged(["ninja", "-C", build, "-j", str(args.jobs), TARGET], work / "build.log")
    verify_fixtures(staged, build, work)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
