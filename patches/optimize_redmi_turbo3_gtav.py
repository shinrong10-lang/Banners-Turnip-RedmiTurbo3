#!/usr/bin/env python3
"""Set default Turnip TU_DEBUG flags for Redmi Turbo 3 / GTA V builds.

Usage: optimize_redmi_turbo3_gtav.py <mesa_dir> [cool|safe]
  cool:     TU_DEBUG_GMEM | TU_DEBUG_NO_CONCURRENT_BINNING (LRZ enabled)
  safe:     TU_DEBUG_GMEM | TU_DEBUG_NO_CONCURRENT_BINNING | TU_DEBUG_NOLRZ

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


def find_and_patch_tu_debug(mesa_dir: Path, mode: str) -> None:
    flags = MODE_FLAGS[mode]
    vk_dir = mesa_dir / "src" / "freedreno" / "vulkan"
    if not vk_dir.is_dir():
        sys.exit(f"ERROR: Turnip source directory not found: {vk_dir}")

    # Search the Turnip Vulkan source tree and its headers for the requested flags.
    all_sources = list(vk_dir.rglob("*.h")) + list(vk_dir.rglob("*.cc")) + list(vk_dir.rglob("*.c"))
    corpus = "\n".join(p.read_text(encoding="utf-8", errors="ignore") for p in all_sources)
    missing = [flag for flag in flags if not re.search(rf"\b{re.escape(flag)}\b", corpus)]
    if missing:
        sys.exit(f"ERROR: Required TU_DEBUG flag(s) not found in this Mesa checkout: {', '.join(missing)}")

    flag_expr = " | ".join(flags)
    pattern = re.compile(
        r'(debug_get_flags_option\s*\(\s*"TU_DEBUG"\s*,\s*tu_debug_options\s*,\s*)(0)(\s*\))',
        re.DOTALL,
    )

    for src_file in source_files(vk_dir):
        original = src_file.read_text(encoding="utf-8", errors="ignore")
        if GUARD in original:
            # Make repeated invocation safe; do not silently change an existing mode.
            print(f"[SKIP] Already contains optimizer marker: {src_file.relative_to(mesa_dir)}")
            return
        if pattern.search(original):
            replacement = rf"\g<1>{GUARD} ({flag_expr})\g<3>"
            src_file.write_text(pattern.sub(replacement, original, count=1), encoding="utf-8")
            print(f"[OK] Patched {src_file.relative_to(mesa_dir)} -> default TU_DEBUG = {flag_expr}")
            return

    # Newer Mesa revisions may initialize tu_env.debug directly. Only patch a
    # recognized initialization and preserve an explicit TU_DEBUG override.
    fallback = re.compile(r'(?m)^(\s*tu_env\.debug\s*=\s*[^;]+;\s*)$')
    for src_file in source_files(vk_dir):
        original = src_file.read_text(encoding="utf-8", errors="ignore")
        if GUARD in original:
            print(f"[SKIP] Already contains optimizer marker: {src_file.relative_to(mesa_dir)}")
            return
        match = fallback.search(original)
        if match and "TU_DEBUG" in match.group(1):
            inject = (
                f"\n{match.group(1).splitlines()[-1][:len(match.group(1).splitlines()[-1]) - len(match.group(1).splitlines()[-1].lstrip())]}"
                f"{GUARD}\n"
                f"   if (!getenv(\"TU_DEBUG\"))\n"
                f"      tu_env.debug |= ({flag_expr});\n"
            )
            patched = original[:match.end()] + inject + original[match.end():]
            src_file.write_text(patched, encoding="utf-8")
            print(f"[OK] Patched (fallback) {src_file.relative_to(mesa_dir)} -> default {flag_expr}")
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
