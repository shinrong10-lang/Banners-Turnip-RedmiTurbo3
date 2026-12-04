#!/usr/bin/env bash
set -euo pipefail

green='\033[0;32m'; yellow='\033[1;33m'; red='\033[0;31m'; nocolor='\033[0m'
BUILD_MODE="${BUILD_MODE:-both}"
ENABLE_PWR_MAX="${ENABLE_PWR_MAX:-0}"
BUILD_VERSION="${BUILD_VERSION:-1}"
reporoot="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir="$reporoot/turnip_workdir"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"
meson_sdkver="36"
mesasrc="https://gitlab.freedesktop.org/mesa/mesa"
srcfolder="mesa"
deps="git meson ninja patchelf unzip curl python3 flex bison zip glslangValidator pkg-config"

check_deps() {
  echo "Checking system dependencies..."
  local missing=0
  for dep in $deps; do
    if command -v "$dep" >/dev/null 2>&1; then echo -e "$green - $dep found $nocolor"; else echo -e "$red - $dep not found $nocolor"; missing=1; fi
  done
  if [ "$missing" = "1" ]; then echo "Please install missing dependencies" >&2; exit 1; fi
  python3 -c 'import mako' 2>/dev/null || pip3 install --break-system-packages mako >/dev/null 2>&1 || pip install mako >/dev/null 2>&1 || true
  python3 -c 'import yaml' 2>/dev/null || pip3 install --break-system-packages pyyaml >/dev/null 2>&1 || pip install pyyaml >/dev/null 2>&1 || true
}

prepare_workdir() {
  echo "Preparing work directory..."
  mkdir -p "$workdir"; cd "$workdir"
  if [ ! -d "$workdir/$ndkver" ]; then
    echo "Downloading $ndkver..."
    curl -fsSL "https://dl.google.com/android/repository/${ndkver}-linux.zip" -o "${ndkver}-linux.zip"
    echo "Extracting $ndkver..."; unzip -q "${ndkver}-linux.zip"; rm -f "${ndkver}-linux.zip"
  else echo "Reusing existing $ndkver..."; fi
  if [ ! -d "$workdir/$srcfolder/.git" ]; then
    echo "Cloning Mesa main..."; git clone "$mesasrc" --depth=1 -b main "$srcfolder"
  else
    echo "Resetting existing Mesa source tree..."; git -C "$srcfolder" reset --hard HEAD; git -C "$srcfolder" clean -fd
  fi
}

build_variant() {
  local mode="$1" label desc
  case "$mode" in
    stable) label="Stable-SysmemNoLRZ"; desc="Redmi Turbo 3 (SD8sGen3/A735) GTA V Stable — Default Sysmem+NoLRZ, O3+ThinLTO, Cortex-A720 tuned." ;;
    balanced) label="Balanced-GmemNoLRZ"; desc="Redmi Turbo 3 (SD8sGen3/A735) GTA V Balanced — Default GMEM+NoLRZ, O3+ThinLTO, Cortex-A720 tuned." ;;
    *) echo -e "${red}Unknown BUILD_MODE: ${mode}${nocolor}" >&2; exit 1 ;;
  esac
  cd "$workdir/$srcfolder"
  echo -e "${green}==== Building Redmi Turbo 3 (A735) GTA V Turnip [${mode}] ====${nocolor}"
  git reset --hard HEAD; git clean -fd
  sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h || true
  sed -i 's/, hnd->handle/, (void *)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c || true
  sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c || true
  if [ -f "$reporoot/39751.patch" ]; then
    if git apply --check "$reporoot/39751.patch" 2>/dev/null; then git apply "$reporoot/39751.patch"; echo -e "${green}Applied 39751.patch${nocolor}"; else echo -e "${yellow}Skipping 39751.patch (already merged or superseded)${nocolor}"; fi
  fi
  python3 "$reporoot/patches/optimize_redmi_turbo3_gtav.py" "$workdir/$srcfolder" "$mode"
  if [ "$ENABLE_PWR_MAX" = "1" ] && [ -f "$reporoot/patches/apply_mtr_pwr_max.py" ]; then python3 "$reporoot/patches/apply_mtr_pwr_max.py"; label="${label}-PwrMax"; desc="${desc} PWR_MAX enabled."; fi
  mkdir -p "$workdir/bin"
  ln -sf "$ndk/clang" "$workdir/bin/cc"; ln -sf "$ndk/clang++" "$workdir/bin/c++"
  export PATH="$workdir/bin:$ndk:$PATH" CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib STRIP=llvm-strip OBJDUMP=llvm-objdump OBJCOPY=llvm-objcopy
  unset CFLAGS CXXFLAGS LDFLAGS
  GITHASH="$(git rev-parse --short HEAD)"
  MESA_VER="$(cat VERSION 2>/dev/null | sed 's/-devel.*//' | tr -d '[:space:]' || echo main)"
  local c_bin="'$ndk/aarch64-linux-android${sdkver}-clang'" cpp_bin="'$ndk/aarch64-linux-android${sdkver}-clang++'" nat_c="'clang'" nat_cpp="'clang++'"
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
c_args = ['-D__ANDROID__', '-O3', '-march=armv8.2-a+fp16+dotprod+rcpc', '-mtune=cortex-a720', '-fno-plt', '-flto=thin', '-fomit-frame-pointer', '-ffunction-sections', '-fdata-sections', '-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
cpp_args = ['-D__ANDROID__', '-O3', '-march=armv8.2-a+fp16+dotprod+rcpc', '-mtune=cortex-a720', '-fno-plt', '-flto=thin', '-fomit-frame-pointer', '-ffunction-sections', '-fdata-sections', '-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
c_link_args = ['-fuse-ld=lld', '-flto=thin', '-Wl,--gc-sections']
cpp_link_args = ['-fuse-ld=lld', '-flto=thin', '-Wl,--gc-sections']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF
  cat > native.txt <<EOF
[build_machine]
c = [${nat_c}]
cpp = [${nat_cpp}]
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
  local builddir="build-a735-${mode}" outprefix="/tmp/turnip-a735-${mode}"
  rm -rf "$builddir" "$outprefix"
  meson setup "$builddir" --cross-file android-aarch64.txt --native-file native.txt --prefix "$outprefix" \
    -Dbuildtype=release -Db_ndebug=true -Dstrip=true -Dplatforms=android -Dvideo-codecs= \
    -Dplatform-sdk-version="$meson_sdkver" -Dandroid-stub=true -Dgallium-drivers= \
    -Dvulkan-drivers=freedreno -Dvulkan-beta=true -Dfreedreno-kmds=kgsl -Degl=disabled -Dandroid-libbacktrace=disabled
  echo "Compiling Turnip (${mode})..."; ninja -C "$builddir" install
  [ -f "${outprefix}/lib/libvulkan_freedreno.so" ] || { echo -e "${red}Build failed for ${mode}!${nocolor}" >&2; exit 1; }
  local vk_patch="" vk_minor="" driver_ver="Vulkan 1.4"
  if [ -f include/vulkan/vulkan_core.h ] && [ -f src/freedreno/vulkan/tu_device.cc ]; then
    vk_patch="$(grep '^#define VK_HEADER_VERSION ' include/vulkan/vulkan_core.h | awk '{print $3}' || true)"
    vk_minor="$(grep 'define TU_API_VERSION' src/freedreno/vulkan/tu_device.cc | grep -oP 'VK_MAKE_VERSION\(\s*[0-9]+,\s*\K[0-9]+' || true)"
    if [ -n "$vk_minor" ] && [ -n "$vk_patch" ]; then driver_ver="Vulkan 1.${vk_minor}.${vk_patch}"; fi
  fi
  cd "${outprefix}/lib"; "$ndk/llvm-strip" --strip-unneeded libvulkan_freedreno.so || true
  local zip_name="Turnip-${MESA_VER}-RedmiTurbo3-A735-GTAV-${label}-${GITHASH}.zip"
  cat > meta.json <<EOF
{
  "schemaVersion": 1,
  "name": "Turnip ${MESA_VER} A735 GTA-V (${label})",
  "description": "${desc} Mesa ${MESA_VER} (${GITHASH}).",
  "author": "Custom A735 Build",
  "packageVersion": "${BUILD_VERSION}",
  "vendor": "Mesa",
  "driverVersion": "${driver_ver}",
  "minApi": 31,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
  zip -q "${workdir}/${zip_name}" libvulkan_freedreno.so meta.json
  echo -e "${green}Done! → ${workdir}/${zip_name}${nocolor}"
}

check_deps
prepare_workdir
case "$BUILD_MODE" in
  both) build_variant stable; build_variant balanced ;;
  stable|balanced) build_variant "$BUILD_MODE" ;;
  *) echo "BUILD_MODE must be both, stable, or balanced" >&2; exit 1 ;;
esac
