#!/usr/bin/env bash
set -euo pipefail

green='\033[0;32m'; yellow='\033[1;33m'; red='\033[0;31m'; nocolor='\033[0m'
# BUILD_MODE: all | apex | cool | safe (default: all)
# PwrMax is intentionally not included or enabled in these profiles.
BUILD_MODE="${BUILD_MODE:-all}"
BUILD_VERSION="${BUILD_VERSION:-1}"
reporoot="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir="$reporoot/turnip_workdir"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"
meson_sdkver="36"
mesasrc="https://gitlab.freedesktop.org/mesa/mesa"
srcfolder="mesa"

check_deps() {
  local missing=0
  echo "Checking system dependencies..."
  for cmd in git meson ninja patchelf unzip curl python3 flex bison zip glslangValidator pkg-config; do
    if command -v "$cmd" >/dev/null 2>&1; then echo -e "$green - $cmd found $nocolor"; else echo -e "$red - $cmd not found $nocolor"; missing=1; fi
  done
  (( missing == 0 )) || { echo "Install missing dependencies and retry." >&2; exit 1; }
  python3 -c 'import mako, yaml' 2>/dev/null || { echo "Python modules mako and pyyaml are required." >&2; exit 1; }
}

prepare_workdir() {
  mkdir -p "$workdir"; cd "$workdir"
  if [[ ! -d "$ndkver" ]]; then
    echo "Downloading $ndkver..."
    curl -fsSL "https://dl.google.com/android/repository/${ndkver}-linux.zip" -o "${ndkver}-linux.zip"
    unzip -q "${ndkver}-linux.zip"; rm -f "${ndkver}-linux.zip"
  fi
  if [[ ! -d "$srcfolder/.git" ]]; then
    echo "Cloning Mesa main..."; git clone --depth=1 -b main "$mesasrc" "$srcfolder"
  else
    echo "Updating Mesa main..."
    git -C "$srcfolder" fetch --depth=1 origin main
    git -C "$srcfolder" checkout -B main FETCH_HEAD
    git -C "$srcfolder" reset --hard FETCH_HEAD
    git -C "$srcfolder" clean -fd
  fi
}

build_variant() {
  local mode="$1" label desc
  case "$mode" in
    apex) label="Turbo3-Apex-PreferGmemNoCB"; desc="Redmi Turbo 3 A735 Apex: prefer_gmem + preempt_optimize + NoCB, LRZ ON; no PwrMax." ;;
    cool) label="Turbo3-Cool-GmemNoCB"; desc="Redmi Turbo 3 A735 Cool: locked GMEM + NoCB, LRZ ON; no PwrMax." ;;
    safe) label="Turbo3-Safe-GmemNoCBNoLRZ"; desc="Redmi Turbo 3 A735 Safe: locked GMEM + NoCB + NoLRZ fallback; no PwrMax." ;;
    *) echo "Unknown BUILD_MODE: $mode" >&2; exit 2 ;;
  esac
  cd "$workdir/$srcfolder"
  echo -e "${green}==== Building Redmi Turbo 3 A735 [${mode}] ====${nocolor}"
  git reset --hard HEAD; git clean -fd
  # Existing NDK r29 compatibility adjustments; deliberately do not modify UBWC detection.
  sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void\* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h 2>/dev/null || true
  sed -i 's/, hnd->handle/, (void *)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c 2>/dev/null || true
  sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c 2>/dev/null || true
  if [[ -f "$reporoot/39751.patch" ]] && git apply --check "$reporoot/39751.patch" >/dev/null 2>&1; then
    git apply "$reporoot/39751.patch"; echo "Applied 39751.patch"
  else
    echo -e "${yellow}Skipping 39751.patch (already merged, superseded, or incompatible)${nocolor}"
  fi
  python3 "$reporoot/patches/optimize_redmi_turbo3_gtav.py" "$workdir/$srcfolder" "$mode"

  # ARM64 tuning is isolated in the cross-file; host x86_64 tools get no ARM flags.
  mkdir -p "$workdir/bin"
  ln -sf "$ndk/clang" "$workdir/bin/cc"; ln -sf "$ndk/clang++" "$workdir/bin/c++"
  export PATH="$workdir/bin:$ndk:$PATH"
  export CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib STRIP=llvm-strip
  export OBJDUMP=llvm-objdump OBJCOPY=llvm-objcopy
  unset CFLAGS CXXFLAGS LDFLAGS
  local githash mesa_ver c_bin cpp_bin nat_c nat_cpp
  githash="$(git rev-parse --short HEAD)"
  mesa_ver="$(sed 's/-devel.*//' VERSION 2>/dev/null | tr -d '[:space:]' || true)"; [[ -n "$mesa_ver" ]] || mesa_ver="main"
  c_bin="'$ndk/aarch64-linux-android${sdkver}-clang'"; cpp_bin="'$ndk/aarch64-linux-android${sdkver}-clang++'"
  nat_c="'clang'"; nat_cpp="'clang++'"
  if command -v ccache >/dev/null 2>&1; then c_bin="'ccache', ${c_bin}"; cpp_bin="'ccache', ${cpp_bin}"; nat_c="'ccache', ${nat_c}"; nat_cpp="'ccache', ${nat_cpp}"; fi
  cat > android-aarch64.txt <<EOF
[binaries]
ar = '$ndk/llvm-ar'
c = [${c_bin}]
cpp = [${cpp_bin}, '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$ndk/ld.lld'
cpp_ld = '$ndk/ld.lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$ndk/pkg-config', '/usr/bin/pkg-config']

[built-in options]
c_args = ['-D__ANDROID__', '-O3', '-march=armv8.5-a+fp16+dotprod+i8mm', '-mtune=cortex-a720', '-fno-plt', '-flto=thin', '-fomit-frame-pointer', '-ffunction-sections', '-fdata-sections', '-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
cpp_args = ['-D__ANDROID__', '-O3', '-march=armv8.5-a+fp16+dotprod+i8mm', '-mtune=cortex-a720', '-fno-plt', '-flto=thin', '-fomit-frame-pointer', '-ffunction-sections', '-fdata-sections', '-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
c_link_args = ['-fuse-ld=lld', '-flto=thin', '-Wl,--gc-sections', '-Wl,-O2', '-Wl,--icf=safe']
cpp_link_args = ['-fuse-ld=lld', '-flto=thin', '-Wl,--gc-sections', '-Wl,-O2', '-Wl,--icf=safe']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF
  cat > native.txt <<EOF
[binaries]
c = [${nat_c}]
cpp = [${nat_cpp}]
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'

[build_machine]
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
  local builddir="build-a735-${mode}" outprefix="/tmp/turnip-a735-${mode}"
  rm -rf "$builddir" "$outprefix"
  meson setup "$builddir" --cross-file android-aarch64.txt --native-file native.txt \
    --prefix "$outprefix" -Dbuildtype=release -Db_ndebug=true -Dstrip=true \
    -Dplatforms=android -Dvideo-codecs= -Dplatform-sdk-version="$meson_sdkver" \
    -Dandroid-stub=true -Dgallium-drivers= -Dvulkan-drivers=freedreno \
    -Dvulkan-beta=true -Dfreedreno-kmds=kgsl -Degl=disabled -Dandroid-libbacktrace=disabled
  echo "Compiling Turnip (${mode})..."; ninja -C "$builddir" install
  [[ -f "$outprefix/lib/libvulkan_freedreno.so" ]] || { echo "Missing libvulkan_freedreno.so for $mode" >&2; exit 1; }
  local vk_patch="" vk_minor="" driver_ver="Vulkan 1.4"
  if [[ -f include/vulkan/vulkan_core.h && -f src/freedreno/vulkan/tu_device.cc ]]; then
    vk_patch="$(awk '/^#define VK_HEADER_VERSION /{print $3; exit}' include/vulkan/vulkan_core.h || true)"
    vk_minor="$(grep 'define TU_API_VERSION' src/freedreno/vulkan/tu_device.cc | grep -oP 'VK_MAKE_VERSION\(\s*[0-9]+,\s*\K[0-9]+' || true)"
    if [[ -n "$vk_minor" && -n "$vk_patch" ]]; then driver_ver="Vulkan 1.${vk_minor}.${vk_patch}"; fi
  fi
  cd "$outprefix/lib"; "$ndk/llvm-strip" --strip-unneeded libvulkan_freedreno.so || true
  local zip_name="Turnip-${mesa_ver}-RedmiTurbo3-A735-${label}-${githash}.zip"
  cat > meta.json <<EOF
{
  "schemaVersion": 1,
  "name": "Turnip ${mesa_ver} A735 (${label})",
  "description": "${desc} Mesa ${mesa_ver} (${githash}).",
  "author": "RedmiTurbo3-A735 Custom",
  "packageVersion": "${BUILD_VERSION}",
  "vendor": "Mesa",
  "driverVersion": "${driver_ver}",
  "minApi": 34,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
  zip -q "$workdir/$zip_name" libvulkan_freedreno.so meta.json
  echo -e "${green}Done! -> ${workdir}/${zip_name} ($(du -h "$workdir/$zip_name" | cut -f1))${nocolor}"
}

case "$BUILD_MODE" in all|apex|cool|safe) ;; *) echo "BUILD_MODE must be all, apex, cool, or safe." >&2; exit 2 ;; esac
check_deps
prepare_workdir
if [[ "$BUILD_MODE" == "all" ]]; then build_variant apex; build_variant cool; build_variant safe; else build_variant "$BUILD_MODE"; fi
