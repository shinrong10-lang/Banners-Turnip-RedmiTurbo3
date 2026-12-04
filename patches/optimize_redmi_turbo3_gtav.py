#!/usr/bin/env python3
"""Set default Turnip TU_DEBUG flags for Redmi Turbo 3 / GTA V builds.

Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [cool|safe]
  cool: TU_DEBUG_GMEM | TU_DEBUG_NO_CONCURRENT_BINNING (LRZ enabled)
  safe: TU_DEBUG_GMEM | TU_DEBUG_NO_CONCURRENT_BINNING | TU_DEBUG_NOLRZ

An explicit TU_DEBUG environment setting remains authoritative.
"""
import re
import sys
from pathlib import Path

MODE_FLAGS = {
    # GMEM keeps rendering in on-chip tile memory; LRZ remains enabled.
    "cool": ["TU_DEBUG_GMEM", "TU_DEBUG_NO_CONCURRENT_BINNING"],
    # Fallback only if character/geometry glitches occur with the cool profile.
    "safe": ["TU_DEBUG_GMEM", "TU_DEBUG_NO_CONCURRENT_BINNING", "TU_DEBUG_NOLRZ"],
}
GUARD = "/* REDMI_TURBO3_GTAV_OPT */"


def source_files(vk_dir: Path):
    return sorted((*vk_dir.glob("*.cc"), *vk_dir.glob("*.c")))


def ensure_stdlib(text: str) -> str:
    if "#include <stdlib.h>" in text or "#include <cstdlib>" in text:
        return text
    m = re.search(r'^#include\s+[<"].*?[>"]\s*$', text, re.MULTILINE)
    if m:
        pos = text.find("\n", m.start()) + 1
        return text[:pos] + "#include <stdlib.h>\n" + text[pos:]
    return "#include <stdlib.h>\n" + text


def find_and_patch_tu_debug(mesa_dir: Path, mode: str) -> None:
    flags = MODE_FLAGS[mode]
    vk_dir = mesa_dir / "src" / "freedreno" / "vulkan"
    if not vk_dir.is_dir():
        sys.exit(f"ERROR: Turnip source directory not found: {vk_dir}")

    all_sources = list(vk_dir.rglob("*.h")) + list(vk_dir.rglob("*.cc")) + list(vk_dir.rglob("*.c"))
    corpus = "\n".join(p.read_text(encoding="utf-8", errors="ignore") for p in all_sources)
    missing = [flag for flag in flags if not re.search(rf"\b{re.escape(flag)}\b", corpus)]
    if missing:
        sys.exit(f"ERROR: Required TU_DEBUG flag(s) not found in this Mesa checkout: {', '.join(missing)}")

    flag_expr = " | ".join(flags)
    files = source_files(vk_dir)

    for sf in files:
        if GUARD in sf.read_text(encoding="utf-8", errors="ignore"):
            print(f"[SKIP] Already contains optimizer marker: {sf.relative_to(mesa_dir)}")
            return

    # Strategy 1: debug_get_flags_option("TU_DEBUG", tu_debug_options, 0)
    pat1 = re.compile(
        r'(debug_get_flags_option\s*\(\s*"TU_DEBUG"\s*,\s*tu_debug_options\s*,\s*)(0)(\s*\))',
        re.DOTALL,
    )
    for sf in files:
        text = sf.read_text(encoding="utf-8", errors="ignore")
        if pat1.search(text):
            sf.write_text(pat1.sub(rf"\g<1>{GUARD} ({flag_expr})\g<3>", text, count=1), encoding="utf-8")
            print(f"[OK] Strategy 1 patched {sf.relative_to(mesa_dir)} -> default TU_DEBUG = {flag_expr}")
            return

    # Strategy 2: Multi-line tu_env.debug = ...; (e.g. parse_debug_string / debug_get_flags_option)
    pat2 = re.compile(
        r'(tu_env\.debug\s*=\s*[^;]*(?:TU_DEBUG|tu_debug_options)[^;]*;)',
        re.DOTALL,
    )
    for sf in files:
        text = sf.read_text(encoding="utf-8", errors="ignore")
        if pat2.search(text):
            inject = (
                f"\n   {GUARD}\n"
                f'   if (!getenv("TU_DEBUG"))\n'
                f"      tu_env.debug |= ({flag_expr});\n"
            )
            new_text = ensure_stdlib(pat2.sub(r"\1" + inject, text, count=1))
            sf.write_text(new_text, encoding="utf-8")
            print(f"[OK] Strategy 2 patched {sf.relative_to(mesa_dir)} -> default {flag_expr}")
            return

    # Strategy 3: tu_CreateDevice() in tu_device.cc right before wsi_device_entrypoints
    tu_dev = vk_dir / "tu_device.cc"
    if tu_dev.is_file():
        text = tu_dev.read_text(encoding="utf-8", errors="ignore")
        pat3 = re.compile(
            r'(vk_device_dispatch_table_from_entrypoints\s*\(\s*&dispatch_table\s*,\s*&wsi_device_entrypoints\s*,\s*false\s*\)\s*;)',
            re.DOTALL,
        )
        if pat3.search(text):
            inject = (
                f"{GUARD}\n"
                f'   if (!getenv("TU_DEBUG"))\n'
                f"      tu_env.debug |= ({flag_expr});\n\n   "
            )
            new_text = ensure_stdlib(pat3.sub(inject + r"\1", text, count=1))
            tu_dev.write_text(new_text, encoding="utf-8")
            print(f"[OK] Strategy 3 patched {tu_dev.relative_to(mesa_dir)} -> default {flag_expr}")
            return

    sys.exit("ERROR: Could not locate a supported TU_DEBUG initialization in src/freedreno/vulkan/")


def main() -> None:
    if len(sys.argv) not in (2, 3):
        sys.exit("Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [cool|safe]")
    mesa_dir = Path(sys.argv[1]).resolve()
    mode = sys.argv[2] if len(sys.argv) == 3 else "cool"
    if mode not in MODE_FLAGS:
        sys.exit(f"ERROR: Unknown mode '{mode}'. Use 'cool' or 'safe'.")
    find_and_patch_tu_debug(mesa_dir, mode)


if __name__ == "__main__":
    main()
