#!/usr/bin/env python3
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

from game import ROOT, Game, load

SYSROOT = ROOT.parent / "sysroot"
COMMON = ["-std=gnu11", "-ffp-contract=off", "-fno-strict-aliasing", "-fwrapv", "-fno-stack-protector", "-fno-math-errno",
          "-fno-asynchronous-unwind-tables", "-fno-unwind-tables", "-fno-common", "-Xclang", "-no-enable-noundef-analysis"]
QUIET = ["-Wno-everything"]
JOINED, FILE_BITS = "-ffp-contract=fast", 15
SDK = max((Path.home() / "VulkanSDK").glob("*/macOS"), default=Path())
LIBRARY = ROOT / "base" / "third_party" / "gcn-recompiler"
FRAMES = ROOT / "base" / "third_party" / "lsfg-deko3d"


def ios_sdk() -> str:
    env = os.environ.get("IOS_SDK")
    if env:
        return env
    if shutil.which("xcrun"):
        out = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
        if out:
            return out
    return "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"


def translator_includes(target: str) -> list[str]:
    shader_out = ROOT / "out" / ("shader-ios" if target == "ios" else "shader")
    platform_dir = ROOT / "base" / "platform" / ("ios" if target == "ios" else "switch")
    return [f"-I{path}" for path in (ROOT / "base" / "recomp", ROOT / "base" / "platform", ROOT / "base" / "runtime", LIBRARY / "include", LIBRARY / "src", LIBRARY / "externals" / "fmt" / "include",
                                     LIBRARY / "externals" / "magic_enum" / "include", LIBRARY / "externals" / "boost", LIBRARY, LIBRARY / "externals" / "sirit" / "include", LIBRARY / "externals" / "sirit" / "src",
                                     LIBRARY / "externals" / "sirit" / "externals" / "SPIRV-Headers" / "include", LIBRARY / "externals" / "sirit" / "externals" / "SPIRV-Headers" / "include" / "spirv" / "unified1",
                                     shader_out, platform_dir, FRAMES / "include")] + ["-w", "-DFMT_USE_NONTYPE_TEMPLATE_ARGS=0"]


SAMPLED = "-fdebug-info-for-profiling"
PROFILE = ROOT / "tools" / "switch" / "commands.prof"
PROFILED = [ROOT / "base" / "gpu" / "dk", ROOT / "base" / "gpu" / "pm4", LIBRARY / "src" / "api" / "gcn_recompiler.cpp", LIBRARY / "src" / "shader_recompiler" / "ir" / "passes" / "flatten_extended_userdata_pass.cpp"]
STRICT = ["-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter"]
SWITCH = ["-target", "aarch64-none-elf", "-mcpu=cortex-a57+crc+crypto", "-mno-outline-atomics", "-O2", "-fPIE", "-fdirect-access-external-data", "-ffunction-sections", "-fdata-sections", "-D__SWITCH__=1", "-DHOST_SWITCH=1", "-D_GNU_SOURCE", "-nostdlibinc"]
SYSTEM = [f"-isystem {SYSROOT / path}" for path in ("devkitA64/aarch64-none-elf/include", "libnx/include")]
STANDARD = [f"-isystem {SYSROOT / 'devkitA64/aarch64-none-elf/include/c++/15.2.0' / path}" for path in ("", "aarch64-none-elf", "backward")]
TARGETS = {
    "mac": {"flags": ["-target", "arm64-apple-macos15", "-O2", "-DHOST_MAC=1"], "platform": "mac"},
    "ios": {"flags": ["-target", "arm64-apple-ios17.4", "-O2", "-DHOST_IOS=1"], "platform": "ios"},
    "switch": {"flags": [*SWITCH, *SYSTEM], "platform": "switch"},
}


def escape(path: Path | str) -> str:
    return str(path).replace("$", "$$").replace(" ", "$ ").replace(":", "$:")


def moved(text: str, folder: Path) -> str:
    return text.replace(f"{folder}/", "").replace(f"{ROOT}/", "../../").replace(f"{ROOT.parent}/", "../../../")


def sources(target: str, game: Game, renderer: str) -> tuple[list[Path], list[Path], list[Path]]:
    own = []
    for folder in (ROOT / "base" / "runtime", ROOT / "base" / "menu", ROOT / "base" / "platform" / TARGETS[target]["platform"], ROOT / "base" / "gpu" / "pm4", ROOT / "base" / "gpu" / renderer, game.folder / "natives"):
        own += sorted(p for p in folder.glob("*") if p.suffix in (".c", ".S", ".mm", ".cpp"))
    generated = sorted((ROOT / "generated").glob("*.c")) + [ROOT / "generated" / "image.S"]
    return own, generated, sorted((ROOT / "base" / "third_party").glob("*/*.c"))


def joined_sources(game: Game) -> frozenset[str]:
    ranges = [[int(word, 16) for word in line.split()[:2]] for line in (game.folder / "config" / "joined.txt").read_text().splitlines()]
    return frozenset(f"code_{number:03x}.c" for start, end in ranges for number in range(start >> FILE_BITS, (end - 1 >> FILE_BITS) + 1))


def translator_sources() -> list[Path]:
    sirit = LIBRARY / "externals" / "sirit" / "src"
    found = [*sorted((LIBRARY / "src" / "shader_recompiler").rglob("*.cpp")), *sorted(sirit.glob("*.cpp")), *sorted((sirit / "instructions").glob("*.cpp"))]
    found.append(LIBRARY / "externals" / "fmt" / "src" / "format.cc")
    return found + [LIBRARY / "src" / path for path in ("video_core/amdgpu/pixel_format.cpp", "compat/shim.cpp", *(f"api/{name}.cpp" for name in ("gcn_recompiler", "gcn_msl", "gcn_spirv_geometry", "gcn_shader_cache", "gcn_rectlist")))]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("target", choices=TARGETS)
    parser.add_argument("--ordered", action="store_true")
    parser.add_argument("--no-werror", action="store_true")
    parser.add_argument("--renderer", choices=("metal", "dk", "none"))
    args = parser.parse_args()
    args.renderer = args.renderer or ("metal" if args.target in ("mac", "ios") else "dk")
    strict = [flag for flag in STRICT if not args.no_werror or flag != "-Werror"]
    game = load()
    folder = ROOT / "out" / args.target
    folder.mkdir(parents=True, exist_ok=True)
    own, generated, borrowed = sources(args.target, game, args.renderer)
    target_flags = list(TARGETS[args.target]["flags"])
    if args.target == "ios":
        sysroot = ios_sdk()
        target_flags += ["-isysroot", sysroot]
    flags = [*target_flags, *COMMON, f"-DGUEST_ORDERED={int(args.ordered)}",
             *(f"-I{ROOT / path}" for path in ("base/recomp", "base/runtime", "base/platform", "base/third_party", "generated"))]
    translator = translator_includes(args.target)
    cache = "ccache " if shutil.which("ccache") else ""
    if args.target == "ios":
        apple_target = f"-target arm64-apple-ios17.4 -isysroot {sysroot}"
        apple_host_def = f"-DHOST_IOS=1 -DGAME_NAME='\"{game.app}\"'"
    else:
        apple_target = "-target arm64-apple-macos15"
        apple_host_def = f"-DHOST_MAC=1 -DGAME_NAME='\"{game.app}\"'"
    lines = ["ninja_required_version = 1.10", f"flags = {' '.join(flags)}", "",
             "rule quiet", f"  command = {cache}clang $flags $joined {' '.join(QUIET)} -MMD -MF $out.d -c $in -o $out", "  depfile = $out.d",
             "  deps = gcc", "  description = $in",
             "rule strict", f"  command = {cache}clang $flags {' '.join(strict)}{' -Wno-format ' + SAMPLED + ' -isystem ' + str(SYSROOT / 'portlibs/switch/include') if args.target == 'switch' else ''} $guided -DGAME_NAME='\"{game.app}\"' -g -MMD -MF $out.d -c $in -o $out", "  depfile = $out.d",
             "  deps = gcc", "  description = $in",
             "rule metal", f"  command = {cache}clang++ -std=c++23 {apple_target} -O2 -g -fobjc-arc -fno-strict-aliasing {apple_host_def} {' '.join(translator)} -MMD -MF $out.d -c $in -o $out",
             "  depfile = $out.d", "  deps = gcc", "  description = $in",
             "rule cpp", f"  command = {cache}clang++ -std=c++23 {' '.join([*SWITCH, '-nostdinc++', *STANDARD, *SYSTEM])} -fno-strict-aliasing -fvisibility=hidden -DNDEBUG -g1 {SAMPLED} $guided {' '.join(translator)} -MMD -MF $out.d -c $in -o $out",
             "  depfile = $out.d", "  deps = gcc", "  description = $in",
             "rule link", f"  command = clang++ {apple_target} -o $out @$out.rsp $libraries", "  rspfile = $out.rsp",
             "  rspfile_content = $in", "  description = link $out", ""]
    objects, joined = [], joined_sources(game)
    if args.target == "switch":
        borrowed += translator_sources() + sorted((FRAMES / "src").glob("*.cpp"))
    for rule, group in (("quiet", generated), ("quiet", borrowed), ("strict", own)):
        for source in group:
            target = folder / "obj" / source.relative_to(ROOT).with_suffix(source.suffix + ".o")
            guided = args.target == "switch" and source.suffix != ".S" and any(path in (source, source.parent) for path in PROFILED)
            lines.append(f"build {escape(target)}: {'metal' if source.suffix == '.mm' else 'cpp' if source.suffix in ('.cpp', '.cc') else rule} {escape(source)}{f' | {escape(PROFILE)}' if guided else ''}")
            if guided:
                lines.append(f"  guided = -fprofile-sample-use={escape(PROFILE)}")
            if source.parent == ROOT / "generated" and source.name in joined:
                lines.append(f"  joined = {JOINED}")
            objects.append(target)
    (folder / "objects.txt").write_text("\n".join(str(o.relative_to(folder)) for o in objects) + "\n")
    lines.append(f"build code: phony {' '.join(escape(o) for o in objects[:len(generated)])}")
    if args.target == "mac":
        program = folder / game.name
        library, libraries = "", "-framework AudioToolbox -framework CoreFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo"
        if args.renderer == "metal":
            library = f" | {escape(ROOT / 'out' / 'shader' / 'libgcn_recompiler.a')}"
            libraries += (f" {ROOT / 'out' / 'shader' / 'libgcn_recompiler.a'} -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO"
                          f" {' '.join(str(SDK / 'lib' / f'libspirv-cross-{part}.a') for part in ('msl', 'glsl', 'core'))}")
        lines += [f"build {escape(program)}: link {' '.join(map(escape, objects))}{library}", f"  libraries = {libraries}", f"default {escape(program)}"]
    elif args.target == "ios":
        program = folder / f"{game.name}-ios"
        library = ""
        libraries = ("-framework UIKit -framework Foundation -framework QuartzCore -framework AudioToolbox -framework AVFoundation "
                     "-framework CoreFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo "
                     "-framework GameController -framework CoreMotion -framework CoreHaptics")
        if args.renderer == "metal":
            gcn_lib = ROOT / "out" / "shader-ios" / "libgcn_recompiler.a"
            sc_dir = Path(os.environ.get("SPIRV_CROSS_IOS_LIB", str(ROOT / "out" / "spirv-cross-ios")))
            library = f" | {escape(gcn_lib)}"
            libraries += (f" {gcn_lib} -framework Metal -framework CoreGraphics -framework ImageIO "
                          f"{' '.join(str(sc_dir / f'libspirv-cross-{part}.a') for part in ('msl', 'glsl', 'core'))}")
        lines += [f"build {escape(program)}: link {' '.join(map(escape, objects))}{library}", f"  libraries = {libraries}", f"default {escape(program)}"]
    (folder / "build.ninja").write_text(moved("\n".join(lines) + "\n", folder))
    print(f"{len(generated)} generated and {len(own)} own sources for {args.target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
