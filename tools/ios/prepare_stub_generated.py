#!/usr/bin/env python3
"""Generate minimal stub files in generated/ for CI iOS compile/link verification.

NEVER uses any copyrighted game data. Only satisfies linker references from
base/runtime and games/tlou/natives so GitHub Actions can verify that the iOS
runtime, UIKit wrapper, Metal renderer, BC1-BC7 decoder, gcn_recompiler, and
SPIRV-Cross compile and link cleanly into an arm64 iOS IPA.
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
GEN = ROOT / "generated"
NATIVES = ROOT / "games" / "tlou" / "natives"


def collect_declared_guest_fns() -> list[str]:
    names: set[str] = set()
    decl_re = re.compile(r"\bGuestFn\s+([^;]+);")
    ident_re = re.compile(r"\bf_[0-9a-fA-F]+(?:_original)?\b")
    for path in sorted(NATIVES.glob("*.c")):
        text = path.read_text(encoding="utf-8", errors="ignore")
        for match in decl_re.finditer(text):
            for ident in ident_re.findall(match.group(1)):
                names.add(ident)
    return sorted(names)


def main() -> int:
    GEN.mkdir(parents=True, exist_ok=True)
    for old in GEN.glob("*"):
        if old.is_file():
            old.unlink()

    (GEN / "regions.h").write_text(
        '#pragma once\n'
        '#include "guest.h"\n'
        'extern u8 G_00[] __attribute__((visibility("hidden")));\n'
        '#define GUEST_IMAGE_SIZE 0x4000000\n',
        encoding="utf-8",
    )

    (GEN / "image_start.h").write_text(
        "#pragma once\n"
        "#define GUEST_IMAGE_START 0x0\n"
        "#define GUEST_IMAGE_BYTES 0x4000\n",
        encoding="utf-8",
    )

    (GEN / "image.S").write_text(
        "#ifdef __APPLE__\n"
        ".zerofill __DATA,__guest,_guest_image,0x4000000,14\n"
        ".globl _guest_image\n"
        ".globl _G_00\n"
        ".private_extern _G_00\n"
        ".set _G_00, _guest_image\n"
        "#else\n"
        ".bss\n"
        ".balign 0x4000\n"
        ".globl guest_image\n"
        "guest_image:\n"
        ".space 0x4000000\n"
        ".globl G_00\n"
        ".hidden G_00\n"
        ".set G_00, guest_image\n"
        "#endif\n",
        encoding="utf-8",
    )

    stubs = [
        '#include "guest.h"',
        '#include "tables.h"',
        "",
        "GUEST Ret stub_entry(u64 rdi, u64 rsi, u64 rdx, u64 rcx, u64 r8, u64 r9, u64 rsp, Thread *c, V x0, V x1, V x2, V x3, V x4, V x5, V x6, V x7) {",
        "    (void)rdi; (void)rsi; (void)rdx; (void)rcx; (void)r8; (void)r9; (void)rsp; (void)c;",
        "    (void)x2; (void)x3; (void)x4; (void)x5; (void)x6; (void)x7;",
        "    return (Ret){.x0 = x0, .x1 = x1};",
        "}",
        "",
    ]
    for name in collect_declared_guest_fns():
        stubs.append(
            f"__attribute__((weak)) GUEST Ret {name}(u64 rdi, u64 rsi, u64 rdx, u64 rcx, u64 r8, u64 r9, u64 rsp, Thread *c, V x0, V x1, V x2, V x3, V x4, V x5, V x6, V x7) {{"
            " (void)rdi; (void)rsi; (void)rdx; (void)rcx; (void)r8; (void)r9; (void)rsp; (void)c;"
            " (void)x2; (void)x3; (void)x4; (void)x5; (void)x6; (void)x7;"
            " return (Ret){.x0 = x0, .x1 = x1}; }"
        )

    stubs += [
        "",
        "const GuestCode guest_code[1] = {{0, stub_entry}};",
        "const GuestData guest_data[1] = {{0, 0}};",
        "const GuestImport guest_imports[1] = {{0, 0, \"\"}};",
        "const u32 guest_code_count = 0, guest_data_count = 0, guest_import_count = 0;",
        "GuestFn *const guest_entry = stub_entry;",
        "GuestFn *const guest_init = stub_entry;",
        "const u32 guest_tls_size = 0x100, guest_tls_align = 0x10;",
        "",
    ]
    (GEN / "tables.c").write_text("\n".join(stubs), encoding="utf-8")
    print(f"Prepared stub generated/ with {len(collect_declared_guest_fns())} native hook stubs.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
