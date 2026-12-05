#!/usr/bin/env python3
"""Redmi Turbo 3 / Adreno 735 Turnip profile patcher.

Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [apex|cool|safe]
Apex uses prefer_gmem + preempt_optimize + NoCB where both autotune anchors exist;
otherwise it safely falls back to locked GMEM + NoCB. Cool locks GMEM + NoCB.
Safe adds NoLRZ. No UBWC/gralloc changes are made by this script.
"""
import re
import sys
from pathlib import Path

MODE_FLAGS = {
    "apex": ["TU_DEBUG_NO_CONCURRENT_BINNING"],
    "cool": ["TU_DEBUG_GMEM", "TU_DEBUG_NO_CONCURRENT_BINNING"],
    "safe": ["TU_DEBUG_GMEM", "TU_DEBUG_NO_CONCURRENT_BINNING", "TU_DEBUG_NOLRZ"],
}
GUARD_DEBUG = "/* REDMI_TURBO3_A735_DEBUG_OPT */"
GUARD_AUTOTUNE = "/* REDMI_TURBO3_A735_AUTOTUNE_OPT */"


def ensure_stdlib(text: str) -> str:
    if "#include <stdlib.h>" in text or "#include <cstdlib>" in text:
        return text
    m = re.search(r'^#include\s+[<"].*?[>"]\s*$', text, re.MULTILINE)
    if m:
        pos = text.find("\n", m.start()) + 1
        return text[:pos] + "#include <stdlib.h>\n" + text[pos:]
    return "#include <stdlib.h>\n" + text


def source_files(vk_dir: Path):
    return sorted((*vk_dir.glob("*.cc"), *vk_dir.glob("*.c")))


def patch_autotune(vk_dir: Path) -> bool:
    """Patch both defaults, returning True only when both anchors were found."""
    candidates = [vk_dir / "tu_autotune.cc", vk_dir / "tu_util.cc"]
    algo_done = False
    flags_done = False
    header = vk_dir / "tu_autotune.h"
    flag_declared = header.is_file() and "TU_AUTOTUNE_FLAG_PREEMPT_OPTIMIZE" in header.read_text(encoding="utf-8", errors="ignore")

    for sf in candidates:
        if not sf.is_file():
            continue
        text = sf.read_text(encoding="utf-8", errors="ignore")
        changed = False
        if not algo_done:
            pat = re.compile(r'(debug_get_option\s*\(\s*"TU_AUTOTUNE_ALGO"\s*,\s*)"bandwidth"(\s*\))', re.DOTALL)
            if pat.search(text):
                text = pat.sub(r'\g<1>' + GUARD_AUTOTUNE + r' "prefer_gmem"\g<2>', text, count=1)
                algo_done = changed = True
                print(f"[OK] {sf.relative_to(vk_dir.parent.parent.parent)}: autotune algorithm -> prefer_gmem")
        if not flags_done and (flag_declared or "TU_AUTOTUNE_FLAG_PREEMPT_OPTIMIZE" in text):
            pat = re.compile(r'(debug_get_flags_option\s*\(\s*"TU_AUTOTUNE_FLAGS"\s*,\s*[^,]+,\s*)(0)(\s*\))', re.DOTALL)
            if pat.search(text):
                text = pat.sub(r'\g<1>' + GUARD_AUTOTUNE + r' TU_AUTOTUNE_FLAG_PREEMPT_OPTIMIZE\g<3>', text, count=1)
                flags_done = changed = True
                print(f"[OK] {sf.relative_to(vk_dir.parent.parent.parent)}: autotune flags -> preempt_optimize")
        if changed:
            sf.write_text(text, encoding="utf-8")
    return algo_done and flags_done


def patch_tu_debug(mesa_dir: Path, flags: list[str]) -> None:
    vk_dir = mesa_dir / "src" / "freedreno" / "vulkan"
    if not vk_dir.is_dir():
        sys.exit(f"ERROR: Turnip source directory not found: {vk_dir}")
    all_sources = list(vk_dir.rglob("*.h")) + list(vk_dir.rglob("*.cc")) + list(vk_dir.rglob("*.c"))
    corpus = "\n".join(p.read_text(encoding="utf-8", errors="ignore") for p in all_sources)
    missing = [flag for flag in flags if not re.search(rf"\b{re.escape(flag)}\b", corpus)]
    if missing:
        sys.exit("ERROR: Required TU_DEBUG flag(s) not found: " + ", ".join(missing))
    flag_expr = " | ".join(flags)
    files = source_files(vk_dir)
    for sf in files:
        if GUARD_DEBUG in sf.read_text(encoding="utf-8", errors="ignore"):
            print(f"[SKIP] Already patched: {sf.relative_to(mesa_dir)}")
            return

    # Strategy 1: standard debug_get_flags_option default argument.
    pat1 = re.compile(r'(debug_get_flags_option\s*\(\s*"TU_DEBUG"\s*,\s*tu_debug_options\s*,\s*)(0)(\s*\))', re.DOTALL)
    for sf in files:
        text = sf.read_text(encoding="utf-8", errors="ignore")
        if pat1.search(text):
            sf.write_text(pat1.sub(r'\g<1>' + GUARD_DEBUG + f' ({flag_expr})' + r'\g<3>', text, count=1), encoding="utf-8")
            print(f"[OK] Strategy 1: {sf.relative_to(mesa_dir)}")
            return

    # Strategy 2: append defaults after a multiline tu_env.debug initialization.
    pat2 = re.compile(r'(tu_env\.debug\s*=\s*[^;]*(?:TU_DEBUG|tu_debug_options)[^;]*;)', re.DOTALL)
    for sf in files:
        text = sf.read_text(encoding="utf-8", errors="ignore")
        if pat2.search(text):
            inject = f'\n   {GUARD_DEBUG}\n   if (!getenv("TU_DEBUG"))\n      tu_env.debug |= ({flag_expr});\n'
            sf.write_text(ensure_stdlib(pat2.sub(lambda m: m.group(1) + inject, text, count=1)), encoding="utf-8")
            print(f"[OK] Strategy 2: {sf.relative_to(mesa_dir)}")
            return

    # Strategy 3: known tu_CreateDevice dispatch-table anchor.
    tu_dev = vk_dir / "tu_device.cc"
    if tu_dev.is_file():
        text = tu_dev.read_text(encoding="utf-8", errors="ignore")
        pat3 = re.compile(r'(vk_device_dispatch_table_from_entrypoints\s*\(\s*&dispatch_table\s*,\s*&wsi_device_entrypoints\s*,\s*false\s*\)\s*;)', re.DOTALL)
        if pat3.search(text):
            inject = f'{GUARD_DEBUG}\n   if (!getenv("TU_DEBUG"))\n      tu_env.debug |= ({flag_expr});\n\n   '
            tu_dev.write_text(ensure_stdlib(pat3.sub(lambda m: inject + m.group(1), text, count=1)), encoding="utf-8")
            print(f"[OK] Strategy 3: {tu_dev.relative_to(mesa_dir)}")
            return
    sys.exit("ERROR: Could not locate a supported TU_DEBUG initialization in src/freedreno/vulkan/")


def main() -> None:
    if len(sys.argv) not in (2, 3):
        sys.exit("Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [apex|cool|safe]")
    mesa_dir = Path(sys.argv[1]).resolve()
    mode = sys.argv[2] if len(sys.argv) == 3 else "apex"
    if mode not in MODE_FLAGS:
        sys.exit(f"ERROR: Unknown mode '{mode}'. Use apex, cool, or safe.")
    flags = list(MODE_FLAGS[mode])
    if mode == "apex" and not patch_autotune(mesa_dir / "src" / "freedreno" / "vulkan"):
        print("[WARN] Both autotune anchors were not found; Apex falls back to locked GMEM + NoCB.")
        flags = ["TU_DEBUG_GMEM", "TU_DEBUG_NO_CONCURRENT_BINNING"]
    patch_tu_debug(mesa_dir, flags)


if __name__ == "__main__":
    main()
