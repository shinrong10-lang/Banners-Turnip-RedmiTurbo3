#!/bin/bash
set -euo pipefail

green='\033[0;32m'; yellow='\033[1;33m'; red='\033[0;31m'; nocolor='\033[0m'
# BUILD_MODE=cool|safe|both (default: both)
# ENABLE_PWR_MAX=1 is optional; use only with adequate external cooling.
BUILD_MODE="${BUILD_MODE:-both}"
ENABLE_PWR_MAX="${ENABLE_PWR_MAX:-0}"
BUILD_VERSION="${BUILD_VERSION:-1}"

reporoot="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir="$reporoot/turnip_workdir"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"
mesasrc="https://gitlab.freedesktop.org/mesa/mesa"
srcfolder="mesa"

check_deps() {
  local missing=0
  echo "Checking system dependencies..."
  for cmd in git meson ninja patchelf unzip curl python3 flex bison zip glslangValidator; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo -e "$green - $cmd found $nocolor"
    else
      echo -e "$red - $cmd not found $nocolor"
      missing=1
    fi
  done
  if (( missing )); then
    echo "Install the missing dependencies and retry." >&2
    exit 1
  fi
  python3 -c 'import mako' 2>/dev/null || {
    echo "Python module 'mako' is required (install with: pip install mako)." >&2
    exit 1
  }
}

prepare_workdir() {
  echo "Preparing work directory..."
  mkdir -p "$workdir"
  cd "$workdir"
  if [[ ! -d "$ndkver" ]]; then
    echo "Downloading $ndkver..."
    curl -fL "https://dl.google.com/android/repository/${ndkver}-linux.zip" -o "${ndkver}-linux.zip"
    unzip -q "${ndkver}-linux.zip"
    rm -f "${ndkver}-linux.zip"
  else
    echo "Reusing existing $ndkver..."
  fi
  if [[ ! -d "$srcfolder/.git" ]]; then
    echo "Cloning Mesa main..."
    git clone --depth=1 -b main "$mesasrc" "$srcfolder"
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
  if [[ "$mode" == "cool" ]]; then
    label="Cool-GmemNoCB"
    desc="Redmi Turbo 3 (A735/Android16) GTA V Cool — GMEM+NoCB, LRZ ON, no PwrMax."
  elif [[ "$mode" == "safe" ]]; then
    label="Safe-GmemNoCBNoLRZ"
    desc="Redmi Turbo 3 (A735/Android16) GTA V Safe — GMEM+NoCB+NoLRZ, no PwrMax."
  else
    echo -e "${red}Unknown BUILD_MODE: ${mode} (expected cool, safe, or both)${nocolor}" >&2
    exit 1
  fi

  cd "$workdir/$srcfolder"
  echo -e "${green}==== Building Redmi Turbo 3 (A735) GTA V [${mode}] ====${nocolor}"
  git reset --hard HEAD
  git clean -fd

  # Existing NDK compatibility edits from the supplied build recipe.
  sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void\* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h 2>/dev/null || true
  sed -i 's/, hnd->handle/, (void *)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c 2>/dev/null || true
  sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c 2>/dev/null || true

  if [[ -f "$reporoot/39751.patch" ]]; then
    if git apply --check "$reporoot/39751.patch" >/dev/null 2>&1; then
      git apply "$reporoot/39751.patch"
      echo -e "${green}Applied 39751.patch${nocolor}"
    else
      echo -e "${yellow}Skipping 39751.patch (already merged, superseded, or incompatible)${nocolor}"
    fi
  fi

  python3 "$reporoot/patches/optimize_redmi_turbo3_gtav.py" "$workdir/$srcfolder" "$mode"

  if [[ "$ENABLE_PWR_MAX" == "1" && -f "$reporoot/patches/apply_mtr_pwr_max.py" ]]; then
    python3 "$reporoot/patches/apply_mtr_pwr_max.py"
    label="${label}-PwrMax"
    desc="${desc} PWR_MAX enabled."
  fi

  mkdir -p "$workdir/bin"
  ln -sf "$ndk/clang" "$workdir/bin/cc"
  ln -sf "$ndk/clang++" "$workdir/bin/c++"
  export PATH="$workdir/bin:$ndk:$PATH"
  export CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib STRIP=llvm-strip
  export OBJDUMP=llvm-objdump OBJCOPY=llvm-objcopy

  local arch_flags="-march=armv8.2-a+fp16+dotprod+rcpc -mtune=cortex-a720"
  export LDFLAGS="-fuse-ld=lld -flto=thin -Wl,--gc-sections"
  export CFLAGS="-D__ANDROID__ -O3 ${arch_flags} -fno-plt -flto=thin -fomit-frame-pointer -ffunction-sections -fdata-sections -Wno-error -Wno-deprecated-declarations -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types"
  export CXXFLAGS="$CFLAGS"

  local githash mesa_ver c_bin cpp_bin nat_c nat_cpp
  githash="$(git rev-parse --short HEAD)"
  mesa_ver="$(sed 's/-devel.*//' VERSION 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -n "$mesa_ver" ]] || mesa_ver="main"
  c_bin="'$ndk/aarch64-linux-android${sdkver}-clang'"
  cpp_bin="'$ndk/aarch64-linux-android${sdkver}-clang++'"
  nat_c="'clang'"; nat_cpp="'clang++'"
  if command -v ccache >/dev/null 2>&1; then
    c_bin="'ccache', ${c_bin}"; cpp_bin="'ccache', ${cpp_bin}"
    nat_c="'ccache', ${nat_c}"; nat_cpp="'ccache', ${nat_cpp}"
  fi

  cat > android-aarch64.txt <<EOF
[binaries]
ar = '$ndk/llvm-ar'
c = [${c_bin}]
cpp = [${cpp_bin}, '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$ndk/ld.lld'
cpp_ld = '$ndk/ld.lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$ndk/pkg-config', '/usr/bin/pkg-config']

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
  meson setup "$builddir" \
    --cross-file android-aarch64.txt --native-file native.txt \
    --prefix "$outprefix" -Dbuildtype=release -Db_ndebug=true -Dstrip=true \
    -Dplatforms=android -Dvideo-codecs= -Dplatform-sdk-version="$sdkver" \
    -Dandroid-stub=true -Dgallium-drivers= -Dvulkan-drivers=freedreno \
    -Dvulkan-beta=true -Dfreedreno-kmds=kgsl -Degl=disabled \
    -Dandroid-libbacktrace=disabled
  echo "Compiling Turnip (${mode})..."
  ninja -C "$builddir" install

  if [[ ! -f "$outprefix/lib/libvulkan_freedreno.so" ]]; then
    echo -e "${red}Build failed for ${mode}: libvulkan_freedreno.so not found.${nocolor}" >&2
    exit 1
  fi
  cd "$outprefix/lib"
  "$ndk/llvm-strip" --strip-unneeded libvulkan_freedreno.so || true
  local zip_name="Turnip-${mesa_ver}-RedmiTurbo3-A735-GTAV-${label}-${githash}.zip"
  cat > meta.json <<EOF
{
  "schemaVersion": 1,
  "name": "Turnip ${mesa_ver} A735 GTA-V (${label})",
  "description": "${desc} Mesa ${mesa_ver} (${githash}).",
  "author": "Custom A735 Build",
  "packageVersion": "${BUILD_VERSION}",
  "vendor": "Mesa",
  "driverVersion": "Vulkan 1.4",
  "minApi": 31,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
  zip -q "$workdir/$zip_name" libvulkan_freedreno.so meta.json
  echo -e "${green}Done! -> ${workdir}/${zip_name}${nocolor}"
}

case "$BUILD_MODE" in
  both|cool|safe) ;;
  *) echo "BUILD_MODE must be both, cool, or safe." >&2; exit 2 ;;
esac
case "$ENABLE_PWR_MAX" in 0|1) ;; *) echo "ENABLE_PWR_MAX must be 0 or 1." >&2; exit 2 ;; esac
check_deps
prepare_workdir
if [[ "$BUILD_MODE" == "both" ]]; then
  build_variant cool
  build_variant safe
else
  build_variant "$BUILD_MODE"
fi
