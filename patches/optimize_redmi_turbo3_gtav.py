#!/usr/bin/env python3
"""Redmi Turbo 3 (Snapdragon 8s Gen 3 / Adreno 735) Turnip debug defaults."""
import re
import sys
from pathlib import Path

MODE_FLAGS = {
    "stable": ["TU_DEBUG_SYSMEM", "TU_DEBUG_NOLRZ"],
    "balanced": ["TU_DEBUG_GMEM", "TU_DEBUG_NOLRZ"],
}
GUARD = "/* REDMI_TURBO3_GTAV_OPT */"


def ensure_stdlib_include(text: str) -> str:
    if "#include <stdlib.h>" in text or "#include <cstdlib>" in text:
        return text
    match = re.search(r'^#include\s+[<"].*?[>"]\s*$', text, re.MULTILINE)
    if match:
        pos = text.find("\n", match.start()) + 1
        return text[:pos] + "#include <stdlib.h>\n" + text[pos:]
    return "#include <stdlib.h>\n" + text


def patch_mesa(mesa_dir: Path, mode: str) -> None:
    flags = MODE_FLAGS[mode]
    vk_dir = mesa_dir / "src" / "freedreno" / "vulkan"
    if not vk_dir.is_dir():
        sys.exit(f"ERROR: Turnip source directory not found: {vk_dir}")
    sources = sorted(list(vk_dir.glob("*.h")) + list(vk_dir.glob("*.cc")) + list(vk_dir.glob("*.c")))
    all_src = "\n".join(p.read_text(encoding="utf-8", errors="ignore") for p in sources)
    valid_flags = [flag for flag in flags if re.search(rf"\b{flag}\b", all_src)]
    if len(valid_flags) != len(flags):
        missing = sorted(set(flags) - set(valid_flags))
        sys.exit(f"ERROR: Required Turnip debug flags not found: {missing}")
    flag_expr = " | ".join(valid_flags)
    c_sources = sorted(list(vk_dir.glob("*.cc")) + list(vk_dir.glob("*.c")))
    for src in c_sources:
        if GUARD in src.read_text(encoding="utf-8", errors="ignore"):
            print(f"[SKIP] Already patched: {src.relative_to(mesa_dir)}")
            return

    pat1 = re.compile(r'(debug_get_flags_option\s*\(\s*"TU_DEBUG"\s*,\s*tu_debug_options\s*,\s*)(0)(\s*\))', re.DOTALL)
    for src in c_sources:
        text = src.read_text(encoding="utf-8", errors="ignore")
        if pat1.search(text):
            src.write_text(pat1.sub(lambda m: m.group(1) + GUARD + " (" + flag_expr + ")" + m.group(3), text, count=1), encoding="utf-8")
            print(f"[OK] Strategy 1 patched {src.relative_to(mesa_dir)} -> {flag_expr}")
            return

    pat2 = re.compile(r'(tu_env\.debug\s*=\s*parse_debug_string\s*\([^;]+tu_debug_options[^;]*\)\s*;)', re.DOTALL)
    for src in c_sources:
        text = src.read_text(encoding="utf-8", errors="ignore")
        if pat2.search(text):
            inject = f'\n   {GUARD}\n   if (!getenv("TU_DEBUG"))\n      tu_env.debug |= ({flag_expr});\n'
            updated = ensure_stdlib_include(pat2.sub(lambda m: m.group(1) + inject, text, count=1))
            src.write_text(updated, encoding="utf-8")
            print(f"[OK] Strategy 2 patched {src.relative_to(mesa_dir)} -> {flag_expr}")
            return

    tu_dev = vk_dir / "tu_device.cc"
    if tu_dev.is_file():
        text = tu_dev.read_text(encoding="utf-8", errors="ignore")
        pat3 = re.compile(r'(vk_device_dispatch_table_from_entrypoints\s*\(\s*&dispatch_table\s*,\s*&wsi_device_entrypoints\s*,\s*false\s*\)\s*;)', re.DOTALL)
        if pat3.search(text):
            inject = f'{GUARD}\n   if (!getenv("TU_DEBUG"))\n      tu_env.debug |= ({flag_expr});\n\n   '
            updated = ensure_stdlib_include(pat3.sub(lambda m: inject + m.group(1), text, count=1))
            tu_dev.write_text(updated, encoding="utf-8")
            print(f"[OK] Strategy 3 patched {tu_dev.relative_to(mesa_dir)} -> {flag_expr}")
            return
    sys.exit("ERROR: Could not locate a safe TU_DEBUG injection point in src/freedreno/vulkan/")


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit("Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [stable|balanced]")
    mesa_dir = Path(sys.argv[1]).resolve()
    mode = sys.argv[2] if len(sys.argv) >= 3 else "stable"
    if mode not in MODE_FLAGS:
        sys.exit(f"ERROR: Unknown mode '{mode}'. Use 'stable' or 'balanced'.")
    patch_mesa(mesa_dir, mode)


if __name__ == "__main__":
    main()
