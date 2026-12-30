#!/usr/bin/env bash
set -euo pipefail

# ── Arguments & Globals ──────────────────────────────────────────────
ARCH="${1:?Usage: build.sh <arm64-v8a|armeabi-v7a|x86_64|x86>}"
API="${API:-29}"
# NDK r27c + API < 29 genera TLS underaligned en ARM64 (Bionic aborta); mínimo 29
if [ "$API" -lt 29 ]; then API=29; fi
FFMPEG_VERSION="${FFMPEG_VERSION:-n9.1}"
# VARIANT=full (default): GPL+nonfree, uso personal, NO redistribuible.
# VARIANT=lgpl: LGPL distribuible para enlazar en la app (sin x264/x265/
# fdk-aac/vidstab/openssl/srt/ssh, librerías compartidas .so).
VARIANT="${VARIANT:-full}"
case "$VARIANT" in full|lgpl) ;; *) echo "Unknown VARIANT: $VARIANT"; exit 1;; esac
NDK="${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME}"
JOBS="$(nproc)"

WORKDIR="$(pwd)/build-${ARCH}"
PREFIX="${WORKDIR}/install"
OUTPUT="$(pwd)/output/${ARCH}"
mkdir -p "$WORKDIR" "$PREFIX" "$OUTPUT"

export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
export PATH="${PREFIX}/bin:${PATH}"

# ── Arch mapping ─────────────────────────────────────────────────────
case "$ARCH" in
  arm64-v8a)
    TARGET=aarch64-linux-android
    FFMPEG_ARCH=aarch64
    CPU=armv8-a
    ;;
  armeabi-v7a)
    TARGET=armv7a-linux-androideabi
    FFMPEG_ARCH=arm
    CPU=armv7-a
    ;;
  x86_64)
    TARGET=x86_64-linux-android
    FFMPEG_ARCH=x86_64
    CPU=x86-64
    ;;
  x86)
    TARGET=i686-linux-android
    FFMPEG_ARCH=x86
    CPU=i686
    ;;
  *)
    echo "Unknown arch: $ARCH"; exit 1
    ;;
esac

TOOLCHAIN="${NDK}/toolchains/llvm/prebuilt/linux-x86_64"
SYSROOT="${TOOLCHAIN}/sysroot"
CC="${TOOLCHAIN}/bin/${TARGET}${API}-clang"
CXX="${TOOLCHAIN}/bin/${TARGET}${API}-clang++"
AR="${TOOLCHAIN}/bin/llvm-ar"
RANLIB="${TOOLCHAIN}/bin/llvm-ranlib"
STRIP="${TOOLCHAIN}/bin/llvm-strip"
NM="${TOOLCHAIN}/bin/llvm-nm"
AS="${CC}"

# Fix for armeabi-v7a: clang binary name differs
if [ "$ARCH" = "armeabi-v7a" ]; then
  CC="${TOOLCHAIN}/bin/armv7a-linux-androideabi${API}-clang"
  CXX="${TOOLCHAIN}/bin/armv7a-linux-androideabi${API}-clang++"
fi

COMMON_CFLAGS="-fPIC -DANDROID"
COMMON_LDFLAGS="-static"

export CC CXX AR RANLIB STRIP NM AS

echo "=== Building FFmpeg ${FFMPEG_VERSION} for ${ARCH} (API ${API}) ==="
echo "=== NDK: ${NDK} ==="
echo "=== CC: ${CC} ==="

# ── Helper: git clone with retry ─────────────────────────────────────
# La LGPL #5 tronó con HTTP 502 al clonar libtheora (gitlab.xiph.org):
# un fallo transitorio de red no debe tumbar toda la compilación.
# Reintenta hasta 5 veces borrando el clon parcial entre intentos.
clone() {
  local repo="$1" dir="$2" branch="${3:-}"
  if [ -d "$dir" ]; then return 0; fi
  local attempt
  for attempt in 1 2 3 4 5; do
    if [ -n "$branch" ]; then
      git clone --depth 1 --branch "$branch" "$repo" "$dir" && return 0
    else
      git clone --depth 1 "$repo" "$dir" && return 0
    fi
    echo "WARN: clone de $repo falló (intento $attempt/5); reintentando..." >&2
    rm -rf "$dir"
    sleep $((attempt * 10))
  done
  echo "ERROR: no se pudo clonar $repo tras 5 intentos" >&2
  return 1
}

cd "$WORKDIR"

# ── pkg-config wrapper for cross-compilation ─────────────────────────
# Meson 1.3.x ignores PKG_CONFIG_LIBDIR env and cross-file properties.
# A wrapper script that forces the search path is the only reliable fix.
PKGCONFIG_WRAPPER="${WORKDIR}/pkg-config-cross"
cat > "$PKGCONFIG_WRAPPER" <<WRAPPER
#!/bin/sh
export PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
exec pkg-config "\$@"
WRAPPER
chmod +x "$PKGCONFIG_WRAPPER"

# ══════════════════════════════════════════════════════════════════════
# Library builds
# ══════════════════════════════════════════════════════════════════════

# ── x264 ─────────────────────────────────────────────────────────────
build_x264() {
  echo ">>> Building x264"
  clone "https://code.videolan.org/videolan/x264.git" x264
  cd x264
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --cross-prefix="${TOOLCHAIN}/bin/llvm-" \
    --sysroot="$SYSROOT" \
    --enable-static \
    --enable-pic \
    --disable-cli \
    --extra-cflags="$COMMON_CFLAGS" \
    --extra-ldflags="$COMMON_LDFLAGS"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── x265 ─────────────────────────────────────────────────────────────
build_x265() {
  echo ">>> Building x265"
  clone "https://bitbucket.org/multicoreware/x265_git.git" x265_git
  mkdir -p x265_git/build_android && cd x265_git/build_android

  cmake ../source \
    -DCMAKE_TOOLCHAIN_FILE="${NDK}/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI="$ARCH" \
    -DANDROID_PLATFORM="android-${API}" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_C_FLAGS="$COMMON_CFLAGS" \
    -DCMAKE_CXX_FLAGS="$COMMON_CFLAGS" \
    -DENABLE_SHARED=OFF \
    -DENABLE_CLI=OFF \
    -DENABLE_PIC=ON \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DENABLE_ASSEMBLY=OFF \
    -G Ninja
  
  ninja -j"$JOBS"
  ninja install

  # Generate x265 pkg-config file if CMake did not install one
  mkdir -p "${PREFIX}/lib/pkgconfig"

  if [ ! -f "${PREFIX}/lib/pkgconfig/x265.pc" ]; then
    cat > "${PREFIX}/lib/pkgconfig/x265.pc" <<PCEOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: x265
Description: H.265/HEVC video encoder
Version: 4.1
Libs: -L\${libdir} -lx265
Libs.private: -lc++
Cflags: -I\${includedir}
PCEOF
  fi

  echo "=== Verifying x265 installation ==="
  ls -lh "${PREFIX}/lib/libx265.a"
  pkg-config --modversion x265
  pkg-config --static --libs x265

  cd "$WORKDIR"
}


# ── libmp3lame ───────────────────────────────────────────────────────
build_lame() {
  echo ">>> Building lame"
  if [ ! -d "lame-3.100" ]; then
    wget -q "https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz"
    tar xzf lame-3.100.tar.gz
  fi
  cd lame-3.100
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --disable-frontend \
    --with-pic \
    CC="$CC" CXX="$CXX" \
    CFLAGS="$COMMON_CFLAGS" \
    LDFLAGS="$COMMON_LDFLAGS"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libopus ──────────────────────────────────────────────────────────
build_opus() {
  echo ">>> Building opus"
  clone "https://github.com/xiph/opus.git" opus v1.5.2
  cd opus
  autoreconf -fiv
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --disable-doc \
    --disable-extra-programs \
    --with-pic \
    CC="$CC" CXX="$CXX" \
    CFLAGS="$COMMON_CFLAGS" \
    LDFLAGS="$COMMON_LDFLAGS"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libogg (needed by vorbis) ────────────────────────────────────────
build_ogg() {
  echo ">>> Building libogg"
  clone "https://github.com/xiph/ogg.git" ogg v1.3.5
  cd ogg
  autoreconf -fiv
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --with-pic \
    CC="$CC" CFLAGS="$COMMON_CFLAGS"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libvorbis ────────────────────────────────────────────────────────
build_vorbis() {
  echo ">>> Building vorbis"
  clone "https://github.com/xiph/vorbis.git" vorbis v1.3.7
  cd vorbis
  autoreconf -fiv
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --with-pic \
    --with-ogg="$PREFIX" \
    CC="$CC" CFLAGS="$COMMON_CFLAGS" \
    LDFLAGS="$COMMON_LDFLAGS -L${PREFIX}/lib"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libvpx ───────────────────────────────────────────────────────────
build_vpx() {
  echo ">>> Building vpx"
  clone "https://chromium.googlesource.com/webm/libvpx.git" libvpx v1.14.1
  cd libvpx

  case "$ARCH" in
    arm64-v8a)   VPX_TARGET="arm64-android-gcc" ;;
    armeabi-v7a) VPX_TARGET="armv7-android-gcc" ;;
    x86_64)      VPX_TARGET="x86_64-android-gcc" ;;
    x86)         VPX_TARGET="x86-android-gcc" ;;
  esac

  CROSS="${TOOLCHAIN}/bin/llvm-" \
  CC="$CC" CXX="$CXX" \
  CFLAGS="$COMMON_CFLAGS" \
  LDFLAGS="$COMMON_LDFLAGS" \
  ./configure \
    --prefix="$PREFIX" \
    --target="$VPX_TARGET" \
    --enable-static \
    --disable-shared \
    --enable-pic \
    --disable-examples \
    --disable-tools \
    --disable-docs \
    --disable-unit-tests \
    --enable-vp8 \
    --enable-vp9 \
    --enable-vp9-highbitdepth \
    --as=auto
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── fdk-aac ──────────────────────────────────────────────────────────
build_fdk_aac() {
  echo ">>> Building fdk-aac"
  if [ ! -d "fdk-aac-2.0.2" ]; then
    wget -q "https://github.com/mstorsjo/fdk-aac/archive/refs/tags/v2.0.2.tar.gz" -O fdk-aac-2.0.2.tar.gz
    tar xzf fdk-aac-2.0.2.tar.gz
  fi
  cd fdk-aac-2.0.2

  # Stub out AOSP-internal log/log.h that isn't in the NDK
  mkdir -p stub/log
  cat > stub/log/log.h <<'STUBEOF'
#pragma once
#define ALOG(...)
#define ALOGE(...)
#define ALOGW(...)
#define ALOGI(...)
#define ALOGD(...)
#define ALOGV(...)
#define android_errorWriteLog(...)
STUBEOF

  autoreconf -fiv
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --with-pic \
    CC="$CC" CXX="$CXX" \
    CFLAGS="$COMMON_CFLAGS -I$(pwd)/stub" \
    CXXFLAGS="$COMMON_CFLAGS -I$(pwd)/stub"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── dav1d (AV1 decoder) ─────────────────────────────────────────────
build_dav1d() {
  echo ">>> Building dav1d"
  clone "https://code.videolan.org/videolan/dav1d.git" dav1d 1.5.0

  cat > dav1d/cross-${ARCH}.txt <<CROSSEOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
pkg-config = '${PKGCONFIG_WRAPPER}'

[host_machine]
system = 'android'
cpu_family = '${FFMPEG_ARCH}'
cpu = '${CPU}'
endian = 'little'

[properties]
needs_exe_wrapper = true
pkg_config_libdir = ['${PREFIX}/lib/pkgconfig']

[built-in options]
c_args = ['-fPIC', '-DANDROID']
CROSSEOF

  PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig" \
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
  meson setup dav1d/builddir dav1d \
    --cross-file "dav1d/cross-${ARCH}.txt" \
    --prefix="$PREFIX" \
    --default-library=static \
    --buildtype=release \
    -Denable_tools=false \
    -Denable_tests=false \
    -Denable_examples=false
  ninja -C dav1d/builddir -j"$JOBS"
  ninja -C dav1d/builddir install
  cd "$WORKDIR"
}

# ── freetype ─────────────────────────────────────────────────────────
build_freetype() {
  echo ">>> Building freetype"
  clone "https://github.com/freetype/freetype.git" freetype VER-2-13-3
  cd freetype
  cmake -B build \
    -DCMAKE_TOOLCHAIN_FILE="${NDK}/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI="$ARCH" \
    -DANDROID_PLATFORM="android-${API}" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DFT_DISABLE_BZIP2=ON \
    -DFT_DISABLE_BROTLI=ON \
    -DFT_DISABLE_PNG=ON \
    -DFT_DISABLE_HARFBUZZ=ON \
    -G Ninja
  ninja -C build -j"$JOBS"
  ninja -C build install

  # Write a clean freetype2.pc — CMake may not generate one, or may
  # reference zlib which has no .pc file in the NDK sysroot.
  mkdir -p "${PREFIX}/lib/pkgconfig"
  cat > "${PREFIX}/lib/pkgconfig/freetype2.pc" <<PCEOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: FreeType 2
Description: A free, high-quality, and portable font engine.
Version: 26.1.20
Requires:
Libs: -L\${libdir} -lfreetype -lz
Cflags: -I\${includedir}/freetype2
PCEOF
  echo ">>> freetype2.pc at: ${PREFIX}/lib/pkgconfig/"
  ls -la "${PREFIX}/lib/pkgconfig/freetype"* 2>/dev/null || true
  cd "$WORKDIR"
}

# ── fribidi ──────────────────────────────────────────────────────────
build_fribidi() {
  echo ">>> Building fribidi"
  clone "https://github.com/fribidi/fribidi.git" fribidi v1.0.16
  cd fribidi

  cat > cross-${ARCH}.txt <<CROSSEOF
[binaries]
c = '${CC}'
ar = '${AR}'
strip = '${STRIP}'
pkg-config = '${PKGCONFIG_WRAPPER}'

[host_machine]
system = 'android'
cpu_family = '${FFMPEG_ARCH}'
cpu = '${CPU}'
endian = 'little'

[properties]
pkg_config_libdir = ['${PREFIX}/lib/pkgconfig']
cmake_prefix_path = ['${PREFIX}']

[built-in options]
c_args = ['-fPIC', '-DANDROID']
CROSSEOF

  PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig" \
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
  meson setup builddir \
    --cross-file "cross-${ARCH}.txt" \
    --prefix="$PREFIX" \
    --default-library=static \
    --buildtype=release \
    -Ddocs=false \
    -Dtests=false \
    -Dbin=false
  ninja -C builddir -j"$JOBS"
  ninja -C builddir install
  cd "$WORKDIR"
}

# ── harfbuzz ─────────────────────────────────────────────────────────
build_harfbuzz() {
  echo ">>> Building harfbuzz (amalgamated source)"
  clone "https://github.com/harfbuzz/harfbuzz.git" harfbuzz 10.1.0
  cd harfbuzz

  # Build using amalgamated source — bypasses meson entirely
  $CXX \
    $COMMON_CFLAGS \
    -O2 -fno-exceptions -fno-rtti \
    -DHAVE_FREETYPE \
    -I src \
    -I "${PREFIX}/include/freetype2" \
    -c src/harfbuzz.cc \
    -o harfbuzz.o
    
  $AR rcs libharfbuzz.a harfbuzz.o
  $RANLIB libharfbuzz.a
 
  # Install
  mkdir -p "${PREFIX}/lib" "${PREFIX}/include/harfbuzz" "${PREFIX}/lib/pkgconfig"
  cp libharfbuzz.a "${PREFIX}/lib/"
  cp src/hb.h src/hb-*.h "${PREFIX}/include/harfbuzz/"

    
  # Verify HarfBuzz symbol - diagnostic mode
  echo "=== Checking HarfBuzz symbol ==="

  if [ ! -x "$NM" ]; then
    echo "ERROR: llvm-nm not found: $NM"
    exit 1
  fi

  echo "=== HarfBuzz source verification ==="
  grep -n "hb_blob_create_from_file_or_fail" src/harfbuzz.cc || true

  echo "=== Object symbol verification ==="
  "$NM" -g harfbuzz.o | grep "hb_blob_create_from_file" || true

  echo "=== Static library symbol verification ==="
  "$NM" -g "${PREFIX}/lib/libharfbuzz.a" | grep "hb_blob_create_from_file" || true

  # Generate .pc file
  cat > "${PREFIX}/lib/pkgconfig/harfbuzz.pc" <<PCEOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: harfbuzz
Description: HarfBuzz text shaping library
Version: 10.1.0
Libs: -L\${libdir} -lharfbuzz -lfreetype -lz
Cflags: -I\${includedir}/harfbuzz
PCEOF

  cd "$WORKDIR"
}

# ── libass ───────────────────────────────────────────────────────────
build_libass() {
  echo ">>> Building libass"
  clone "https://github.com/libass/libass.git" libass 0.17.3
  cd libass
  autoreconf -fiv
  ./configure \
    --prefix="$PREFIX" \
    --host="$TARGET" \
    --enable-static \
    --disable-shared \
    --with-pic \
    --disable-require-system-font-provider \
    --disable-libunibreak \
    CC="$CC" CXX="$CXX" \
    CFLAGS="$COMMON_CFLAGS -I${PREFIX}/include -I${PREFIX}/include/freetype2 -I${PREFIX}/include/harfbuzz -I${PREFIX}/include/fribidi" \
    CXXFLAGS="$COMMON_CFLAGS -I${PREFIX}/include" \
    LDFLAGS="$COMMON_LDFLAGS -L${PREFIX}/lib" \
    PKG_CONFIG="${PKGCONFIG_WRAPPER}" \
    PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ══════════════════════════════════════════════════════════════════════
# Full / nonfree extra libraries
# ══════════════════════════════════════════════════════════════════════
# Helpers compartidos para las librerías extra de la versión full.
CMAKE_ANDROID_ARGS=(
  -DCMAKE_TOOLCHAIN_FILE="${NDK}/build/cmake/android.toolchain.cmake"
  -DANDROID_ABI="$ARCH"
  -DANDROID_PLATFORM="android-${API}"
  -DCMAKE_INSTALL_PREFIX="$PREFIX"
  -DCMAKE_PREFIX_PATH="$PREFIX"
  -DCMAKE_FIND_ROOT_PATH="$PREFIX"
  -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH
  -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH
  -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH
  -DCMAKE_C_FLAGS="$COMMON_CFLAGS -I${PREFIX}/include"
  -DCMAKE_CXX_FLAGS="$COMMON_CFLAGS -I${PREFIX}/include"
  -DBUILD_SHARED_LIBS=OFF
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  -G Ninja
)

run_autotools_configure() {
  env CC="$CC" CXX="$CXX" \
    CFLAGS="$COMMON_CFLAGS -I${PREFIX}/include" \
    CXXFLAGS="$COMMON_CFLAGS -I${PREFIX}/include" \
    LDFLAGS="$COMMON_LDFLAGS -L${PREFIX}/lib" \
    PKG_CONFIG="$PKGCONFIG_WRAPPER" \
    PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
    "$@"
}

# ── OpenSSL (https / tls) ────────────────────────────────────────────
build_openssl() {
  echo ">>> Building OpenSSL"
  if [ ! -d openssl-3.5.1 ]; then
    wget -q "https://github.com/openssl/openssl/releases/download/openssl-3.5.1/openssl-3.5.1.tar.gz"
    tar xzf openssl-3.5.1.tar.gz
  fi
  cd openssl-3.5.1
  local target
  case "$ARCH" in
    arm64-v8a)   target=android-arm64 ;;
    armeabi-v7a) target=android-arm ;;
    x86_64)      target=android-x86_64 ;;
    x86)         target=android-x86 ;;
  esac
  export ANDROID_NDK_HOME="$NDK"
  export ANDROID_NDK_ROOT="$NDK"
  # OpenSSL busca ${TARGET}-gcc en el PATH; el NDK solo trae clang con API
  mkdir -p "${WORKDIR}/ndk-bin"
  ln -sf "$CC" "${WORKDIR}/ndk-bin/${TARGET}-gcc"
  ln -sf "$CXX" "${WORKDIR}/ndk-bin/${TARGET}-g++"
  ln -sf "$AR" "${WORKDIR}/ndk-bin/${TARGET}-ar"
  ln -sf "$RANLIB" "${WORKDIR}/ndk-bin/${TARGET}-ranlib"
  ln -sf "$STRIP" "${WORKDIR}/ndk-bin/${TARGET}-strip"
  PATH="${WORKDIR}/ndk-bin:${TOOLCHAIN}/bin:$PATH" ./Configure "$target" \
    -D__ANDROID_API__="$API" \
    --prefix="$PREFIX" --openssldir="$PREFIX/ssl" \
    no-shared no-tests no-apps no-docs
  PATH="${WORKDIR}/ndk-bin:${TOOLCHAIN}/bin:$PATH" make -j"$JOBS"
  make install_sw
  cd "$WORKDIR"
}

# ── bzip2 ────────────────────────────────────────────────────────────
build_bzip2() {
  echo ">>> Building bzip2"
  if [ ! -d bzip2-1.0.8 ]; then
    wget -q "https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz"
    tar xzf bzip2-1.0.8.tar.gz
  fi
  cd bzip2-1.0.8
  make -j"$JOBS" CC="$CC" AR="$AR" RANLIB="$RANLIB" \
    CFLAGS="$COMMON_CFLAGS -O2 -D_FILE_OFFSET_BITS=64" libbz2.a
  mkdir -p "${PREFIX}/lib" "${PREFIX}/include"
  cp libbz2.a "${PREFIX}/lib/"
  cp bzlib.h "${PREFIX}/include/"
  cd "$WORKDIR"
}

# ── xz / liblzma ─────────────────────────────────────────────────────
build_xz() {
  echo ">>> Building xz (liblzma)"
  if [ ! -d xz-5.8.1 ]; then
    wget -q "https://github.com/tukaani-project/xz/releases/download/v5.8.1/xz-5.8.1.tar.gz"
    tar xzf xz-5.8.1.tar.gz
  fi
  cd xz-5.8.1
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-xz --disable-xzdec --disable-lzmadec \
    --disable-lzmainfo --disable-scripts --disable-doc
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libaom (AV1 encoder/decoder) ─────────────────────────────────────
build_aom() {
  echo ">>> Building libaom"
  clone "https://aomedia.googlesource.com/aom" aom v3.12.1
  cmake -S aom -B aom/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DCONFIG_AV1_ENCODER=1 -DCONFIG_AV1_DECODER=1 \
    -DENABLE_DOCS=0 -DENABLE_TESTS=0 -DENABLE_EXAMPLES=0 \
    -DENABLE_TOOLS=0 -DCONFIG_RUNTIME_CPU_DETECT=1
  ninja -C aom/build -j"$JOBS"
  ninja -C aom/build install
  cd "$WORKDIR"
}

# ── SVT-AV1 ──────────────────────────────────────────────────────────
build_svtav1() {
  echo ">>> Building SVT-AV1"
  clone "https://gitlab.com/AOMediaCodec/SVT-AV1.git" SVT-AV1 v3.0.2
  cmake -S SVT-AV1 -B SVT-AV1/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DBUILD_APPS=OFF -DBUILD_TESTING=OFF -DENABLE_AVX512=OFF
  ninja -C SVT-AV1/build -j"$JOBS"
  ninja -C SVT-AV1/build install
  cd "$WORKDIR"
}

# ── libwebp ──────────────────────────────────────────────────────────
build_webp() {
  echo ">>> Building libwebp"
  clone "https://github.com/webmproject/libwebp.git" libwebp v1.5.0
  cmake -S libwebp -B libwebp/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF \
    -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
    -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF \
    -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
    -DWEBP_BUILD_EXTRAS=OFF
  ninja -C libwebp/build -j"$JOBS"
  ninja -C libwebp/build install
  cd "$WORKDIR"
}

# ── libtheora ────────────────────────────────────────────────────────
build_theora() {
  echo ">>> Building libtheora"
  clone "https://gitlab.xiph.org/xiph/theora.git" theora
  cd theora
  ./autogen.sh
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-examples --disable-oggtest --disable-vorbistest \
    --disable-sdltest --disable-spec
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libspeex ─────────────────────────────────────────────────────────
build_speex() {
  echo ">>> Building libspeex"
  clone "https://gitlab.xiph.org/xiph/speex.git" speex
  cd speex
  ./autogen.sh
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-binaries --disable-oggtest
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libsoxr ──────────────────────────────────────────────────────────
build_soxr() {
  echo ">>> Building libsoxr"
  if [ ! -d soxr-0.1.3-Source ]; then
    wget -q "https://downloads.sourceforge.net/project/soxr/soxr-0.1.3-Source.tar.xz"
    tar xJf soxr-0.1.3-Source.tar.xz
  fi
  cmake -S soxr-0.1.3-Source -B soxr-0.1.3-Source/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DWITH_OPENMP=OFF -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF
  ninja -C soxr-0.1.3-Source/build -j"$JOBS"
  ninja -C soxr-0.1.3-Source/build install
  cd "$WORKDIR"
}

# ── libvidstab ───────────────────────────────────────────────────────
build_vidstab() {
  echo ">>> Building libvidstab"
  clone "https://github.com/georgmartius/vid.stab.git" vid.stab v1.1.1
  cmake -S vid.stab -B vid.stab/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DUSE_OMP=OFF
  ninja -C vid.stab/build -j"$JOBS"
  ninja -C vid.stab/build install
  if [ ! -f "${PREFIX}/lib/pkgconfig/vidstab.pc" ]; then
    mkdir -p "${PREFIX}/lib/pkgconfig"
    cat > "${PREFIX}/lib/pkgconfig/vidstab.pc" <<PCEOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: vidstab
Description: Video stabilization library
Version: 1.1.1
Libs: -L\${libdir} -lvidstab
Libs.private: -lc++ -lm
Cflags: -I\${includedir}
PCEOF
  fi
  cd "$WORKDIR"
}

# ── libzimg ──────────────────────────────────────────────────────────
build_zimg() {
  echo ">>> Building libzimg"
  clone "https://github.com/sekrit-twc/zimg.git" zimg release-3.0.5
  cd zimg
  ./autogen.sh
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-testapp --disable-examples
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libopenjpeg ──────────────────────────────────────────────────────
build_openjpeg() {
  echo ">>> Building libopenjpeg"
  clone "https://github.com/uclouvain/openjpeg.git" openjpeg v2.5.3
  cmake -S openjpeg -B openjpeg/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DBUILD_CODEC=OFF -DBUILD_TESTING=OFF -DBUILD_DOC=OFF
  ninja -C openjpeg/build -j"$JOBS"
  ninja -C openjpeg/build install
  cd "$WORKDIR"
}

# ── libxml2 ──────────────────────────────────────────────────────────
build_xml2() {
  echo ">>> Building libxml2"
  clone "https://gitlab.gnome.org/GNOME/libxml2.git" libxml2 v2.14.4
  cmake -S libxml2 -B libxml2/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_ICONV=OFF \
    -DLIBXML2_WITH_LZMA=ON -DLIBXML2_WITH_ZLIB=ON \
    -DLIBXML2_WITH_HTTP=OFF -DLIBXML2_WITH_FTP=OFF \
    -DLIBXML2_WITH_HTML=ON -DLIBXML2_WITH_TESTS=OFF \
    -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_DOCS=OFF \
    -DLIBLZMA_LIBRARY="${PREFIX}/lib/liblzma.a" \
    -DLIBLZMA_INCLUDE_DIR="${PREFIX}/include"
  ninja -C libxml2/build -j"$JOBS"
  ninja -C libxml2/build install
  cd "$WORKDIR"
}

# ── libsnappy ────────────────────────────────────────────────────────
build_snappy() {
  echo ">>> Building libsnappy"
  clone "https://github.com/google/snappy.git" snappy 1.2.2
  cmake -S snappy -B snappy/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DSNAPPY_BUILD_TESTS=OFF -DSNAPPY_BUILD_BENCHMARKS=OFF
  ninja -C snappy/build -j"$JOBS"
  ninja -C snappy/build install
  if [ ! -f "${PREFIX}/lib/pkgconfig/snappy.pc" ]; then
    mkdir -p "${PREFIX}/lib/pkgconfig"
    cat > "${PREFIX}/lib/pkgconfig/snappy.pc" <<PCEOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: snappy
Description: Snappy compression library
Version: 1.2.2
Libs: -L\${libdir} -lsnappy
Libs.private: -lc++
Cflags: -I\${includedir}
PCEOF
  fi
  cd "$WORKDIR"
}

# ── libshine (MP3 encoder) ───────────────────────────────────────────
build_shine() {
  echo ">>> Building libshine"
  clone "https://github.com/savonet/shine.git" shine
  cd shine
  ./bootstrap
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libtwolame (MP2 encoder) ─────────────────────────────────────────
build_twolame() {
  echo ">>> Building libtwolame"
  clone "https://github.com/njh/twolame.git" twolame
  cd twolame
  ./autogen.sh || autoreconf -fiv
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic
  # Solo la librería: el doc/ truena generando twolame.1 sin xsltproc
  make -j"$JOBS" -C libtwolame
  make -C libtwolame install
  if [ -f twolame.pc ]; then
    mkdir -p "${PREFIX}/lib/pkgconfig"
    cp twolame.pc "${PREFIX}/lib/pkgconfig/"
  fi
  cd "$WORKDIR"
}

# ── opencore-amr + vo-amrwbenc ───────────────────────────────────────
build_opencore_amr() {
  echo ">>> Building opencore-amr"
  if [ ! -d opencore-amr-0.1.6 ]; then
    wget -q "https://downloads.sourceforge.net/project/opencore-amr/opencore-amr/opencore-amr-0.1.6.tar.gz"
    tar xzf opencore-amr-0.1.6.tar.gz
  fi
  cd opencore-amr-0.1.6
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic
  make -j"$JOBS"
  make install
  cd "$WORKDIR"

  echo ">>> Building vo-amrwbenc"
  if [ ! -d vo-amrwbenc-0.1.3 ]; then
    wget -q "https://downloads.sourceforge.net/project/opencore-amr/vo-amrwbenc/vo-amrwbenc-0.1.3.tar.gz"
    tar xzf vo-amrwbenc-0.1.3.tar.gz
  fi
  cd vo-amrwbenc-0.1.3
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libkvazaar (HEVC encoder) ────────────────────────────────────────
build_kvazaar() {
  echo ">>> Building libkvazaar"
  clone "https://github.com/ultravideo/kvazaar.git" kvazaar v2.3.1
  cd kvazaar
  ./autogen.sh
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-werror \
    CFLAGS="$COMMON_CFLAGS -I${PREFIX}/include -Wno-error=tautological-constant-out-of-range-compare -Wno-error" \
    ac_cv_lib_rt_clock_gettime=no
  # Android/bionic no tiene -lrt por separado; quitarlo del Makefile
  find . -name Makefile -exec sed -i 's/-lrt//g' {} +
  make -j"$JOBS"
  make install
  # kvazaar.pc también trae -lrt y rompe el pkg-config --static de FFmpeg
  sed -i 's/-lrt//g' "${PREFIX}/lib/pkgconfig/kvazaar.pc" || true
  cd "$WORKDIR"
}

# ── libudfread (dependencia de libbluray 1.3.4) ──────────────────────
build_udfread() {
  echo ">>> Building libudfread"
  clone "https://code.videolan.org/videolan/libudfread.git" libudfread 1.1.2
  cd libudfread
  ./bootstrap
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic
  make -j"$JOBS"
  make install
  cd "$WORKDIR"
}

# ── libbluray ────────────────────────────────────────────────────────
build_bluray() {
  echo ">>> Building libbluray"
  # libxml-2.0.pc requiere zlib.pc y el NDK no lo trae: generarlo en el prefijo
  if [ ! -f "${PREFIX}/lib/pkgconfig/zlib.pc" ]; then
    mkdir -p "${PREFIX}/lib/pkgconfig"
    cat > "${PREFIX}/lib/pkgconfig/zlib.pc" <<EOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: zlib
Description: zlib compression library
Version: 1.3.1
Libs: -L\${libdir} -lz
Cflags: -I\${includedir}
EOF
  fi
  clone "https://code.videolan.org/videolan/libbluray.git" libbluray 1.3.4
  cd libbluray
  ./bootstrap
  run_autotools_configure ./configure \
    --prefix="$PREFIX" --host="$TARGET" \
    --enable-static --disable-shared --with-pic \
    --disable-bdjava --without-fontconfig \
    --disable-examples --disable-doxygen-doc
  make -j"$JOBS"
  make install
  # dec_init choca con el de fftools/ffmpeg_dec.o; renombrarlo (no
  # localizarlo: otros .o de libbluray lo llaman y quedaría sin resolver)
  "${TOOLCHAIN}/bin/llvm-objcopy" --redefine-sym dec_init=bluray_dec_init \
    "${PREFIX}/lib/libbluray.a"
  cd "$WORKDIR"
}

# ── libzmq ───────────────────────────────────────────────────────────
build_zmq() {
  echo ">>> Building libzmq"
  clone "https://github.com/zeromq/libzmq.git" libzmq v4.3.5
  cmake -S libzmq -B libzmq/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DBUILD_STATIC=ON -DWITH_TLS=OFF -DENABLE_DRAFTS=OFF \
    -DWITH_PERF_TOOL=OFF -DZMQ_BUILD_TESTS=OFF -DWITH_LIBSODIUM=OFF
  ninja -C libzmq/build -j"$JOBS"
  ninja -C libzmq/build install
  # sha1_init choca con el de libssh al enlazar ffmpeg: renombrarlo
  "${TOOLCHAIN}/bin/llvm-objcopy" --redefine-sym sha1_init=zmq_sha1_init \
    --redefine-sym sha1_update=zmq_sha1_update \
    --redefine-sym sha1_final=zmq_sha1_final \
    "${PREFIX}/lib/libzmq.a"
  cd "$WORKDIR"
}

# ── libsrt ───────────────────────────────────────────────────────────
build_srt() {
  echo ">>> Building libsrt"
  clone "https://github.com/Haivision/srt.git" srt v1.5.4
  cmake -S srt -B srt/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DENABLE_APPS=OFF \
    -DENABLE_ENCRYPTION=ON -DUSE_OPENSSL_PC=ON \
    -DOPENSSL_ROOT_DIR="$PREFIX" -DENABLE_UNITTESTS=OFF
  ninja -C srt/build -j"$JOBS"
  ninja -C srt/build install
  cd "$WORKDIR"
}

# ── libssh (sftp) ────────────────────────────────────────────────────
build_ssh() {
  echo ">>> Building libssh"
  if [ ! -d libssh-0.11.2 ]; then
    wget -q "https://www.libssh.org/files/0.11/libssh-0.11.2.tar.xz"
    tar xJf libssh-0.11.2.tar.xz
  fi
  cmake -S libssh-0.11.2 -B libssh-0.11.2/build "${CMAKE_ANDROID_ARGS[@]}" \
    -DWITH_GSSAPI=OFF -DWITH_ZLIB=ON -DWITH_GCRYPT=OFF \
    -DWITH_MBEDTLS=OFF -DWITH_SFTP=ON -DWITH_EXAMPLES=OFF \
    -DOPENSSL_ROOT_DIR="$PREFIX" -DUNIT_TESTING=OFF \
    -DCMAKE_C_FLAGS="$COMMON_CFLAGS -I${PREFIX}/include -DGLOB_TILDE=0 -DS_IWRITE=S_IWUSR"
  ninja -C libssh-0.11.2/build -j"$JOBS"
  ninja -C libssh-0.11.2/build install
  # libssh.pc no declara sus dependencias estáticas (OpenSSL/zlib):
  # sin esto el configure de FFmpeg falla al enlazar la prueba
  # (corrida #24: pkg-config encontró libssh, pero la prueba enlazó solo
  # con -lssh y tronó con símbolos BN_*/EVP_*/deflate sin resolver).
  # Reemplazar cualquier Libs.private existente, no solo agregar si falta:
  # un Libs.private vacío ya presente hacía que el grep anterior no agregara nada.
  sed -i '/^Libs\.private:/d' "${PREFIX}/lib/pkgconfig/libssh.pc"
  echo "Libs.private: -lcrypto -lz" >> "${PREFIX}/lib/pkgconfig/libssh.pc"
  echo "--- libssh.pc ---"
  cat "${PREFIX}/lib/pkgconfig/libssh.pc"
  echo "--- pkg-config --static --libs libssh ---"
  "${PKGCONFIG_WRAPPER}" --static --libs libssh
  if ! "${PKGCONFIG_WRAPPER}" --static --libs libssh | grep -q -- "-lcrypto"; then
    echo "ERROR: libssh.pc sigue sin declarar -lcrypto en Libs.private" >&2
    exit 1
  fi
  cd "$WORKDIR"
}

# ── libvmaf ──────────────────────────────────────────────────────────
build_vmaf() {
  echo ">>> Building libvmaf"
  # xxd no viene en el runner: shim mínimo en python para -i
  mkdir -p "${PREFIX}/bin"
  if ! command -v xxd >/dev/null 2>&1; then
    cat > "${PREFIX}/bin/xxd" <<'XXDEOF'
#!/usr/bin/env python3
import sys
args = [a for a in sys.argv[1:] if a != '-i']
data = open(args[0], 'rb').read() if args else sys.stdin.buffer.read()
name = (args[0].replace('/', '_').replace('.', '_').replace('-', '_') if args else 'data')
print(f"unsigned char {name}[] = {{")
for i in range(0, len(data), 12):
    print("  " + ", ".join(f"0x{b:02x}" for b in data[i:i+12]) + ",")
print("};")
print(f"unsigned int {name}_len = {len(data)};")
XXDEOF
    chmod +x "${PREFIX}/bin/xxd"
  fi
  clone "https://github.com/Netflix/vmaf.git" vmaf v3.0.0
  cat > vmaf/cross-${ARCH}.txt <<CROSSEOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
pkg-config = '${PKGCONFIG_WRAPPER}'

[host_machine]
system = 'android'
cpu_family = '${FFMPEG_ARCH}'
cpu = '${CPU}'
endian = 'little'

[properties]
needs_exe_wrapper = true
pkg_config_libdir = ['${PREFIX}/lib/pkgconfig']

[built-in options]
c_args = ['-fPIC', '-DANDROID']
cpp_args = ['-fPIC', '-DANDROID']
CROSSEOF
  PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig" \
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
  meson setup vmaf/builddir vmaf/libvmaf \
    --cross-file "vmaf/cross-${ARCH}.txt" \
    --prefix="$PREFIX" \
    --default-library=static \
    --buildtype=release \
    -Denable_tests=false \
    -Denable_docs=false \
    -Denable_avx512=false
  ninja -C vmaf/builddir -j"$JOBS"
  ninja -C vmaf/builddir install
  cd "$WORKDIR"
}

# ══════════════════════════════════════════════════════════════════════
# FFmpeg
# ══════════════════════════════════════════════════════════════════════
build_ffmpeg() {
  echo ">>> Building FFmpeg ${FFMPEG_VERSION}"
  clone "https://github.com/FFmpeg/FFmpeg.git" FFmpeg "$FFMPEG_VERSION"
  cd FFmpeg

  # Debug: verify pkg-config can find all deps
  echo "--- pkg-config debug ---"
  ls "${PREFIX}/lib/pkgconfig/"
  "${PKGCONFIG_WRAPPER}" --list-all 2>&1 | head -20
  for pkg in x264 x265 libmp3lame opus vorbis vpx fdk-aac dav1d freetype2 fribidi harfbuzz libass; do
    "${PKGCONFIG_WRAPPER}" --exists "$pkg" 2>&1 && echo "  $pkg: OK" || echo "  $pkg: NOT FOUND"
  done
  echo "--- end debug ---"

  EXTRA_CFLAGS="-I${PREFIX}/include $COMMON_CFLAGS"
  EXTRA_LDFLAGS="-L${PREFIX}/lib $COMMON_LDFLAGS"

  # x265 needs -lc++ on Android
  EXTRA_LIBS="-lc++ -lm -ldl"

  if [ "$VARIANT" = "lgpl" ]; then
    LINK_FLAGS=(--disable-static --enable-shared)
    # LGPLv3: version3 sin gpl/nonfree sigue siendo LGPL distribuible;
    # libopencore_amrnb lo exige (la #2 tronó sin él)
    LICENSE_FLAGS=(--enable-version3)
    EXTRA_LIB_FLAGS=()
    EXTRA_LDFLAGS="-L${PREFIX}/lib"
  else
    LINK_FLAGS=(--enable-static --disable-shared)
    LICENSE_FLAGS=(--enable-gpl --enable-nonfree --enable-version3)
    EXTRA_LIB_FLAGS=(--enable-libx264 --enable-libx265 --enable-libfdk-aac --enable-openssl --enable-libvidstab --enable-libsrt --enable-libssh --enable-libzmq)
  fi

  PKG_CONFIG="${PKGCONFIG_WRAPPER}" \
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
  ./configure \
    --prefix="$PREFIX" \
    --pkg-config="${PKGCONFIG_WRAPPER}" \
    --target-os=android \
    --arch="$FFMPEG_ARCH" \
    --cpu="$CPU" \
    --cc="$CC" \
    --cxx="$CXX" \
    --ar="$AR" \
    --ranlib="$RANLIB" \
    --strip="$STRIP" \
    --nm="$NM" \
    --sysroot="$SYSROOT" \
    --cross-prefix="${TOOLCHAIN}/bin/llvm-" \
    --enable-cross-compile \
    --enable-pic \
    "${LINK_FLAGS[@]}" \
    "${LICENSE_FLAGS[@]}" \
    --disable-doc \
    --disable-htmlpages \
    --disable-manpages \
    --disable-podpages \
    --disable-txtpages \
    --disable-debug \
    --disable-symver \
    --pkg-config-flags="--static" \
    "${EXTRA_LIB_FLAGS[@]}" \
    --enable-libmp3lame \
    --enable-libopus \
    --enable-libvorbis \
    --enable-libvpx \
    --enable-libdav1d \
    --enable-libfreetype \
    --enable-libfribidi \
    --enable-libharfbuzz \
    --enable-libass \
    --enable-zlib \
    --enable-bzlib \
    --enable-lzma \
    --enable-libaom \
    --enable-libsvtav1 \
    --enable-libwebp \
    --enable-libtheora \
    --enable-libspeex \
    --enable-libsoxr \
    --enable-libzimg \
    --enable-libopenjpeg \
    --enable-libxml2 \
    --enable-libsnappy \
    --enable-libshine \
    --enable-libtwolame \
    --enable-libopencore-amrnb \
    --enable-libopencore-amrwb \
    --enable-libvo-amrwbenc \
    --enable-libkvazaar \
    --enable-libbluray \
    --enable-libvmaf \
    --extra-cflags="$EXTRA_CFLAGS" \
    --extra-ldflags="$EXTRA_LDFLAGS" \
    --extra-libs="$EXTRA_LIBS"

  make -j"$JOBS"
  make install

  # Copy final binaries
  cp "${PREFIX}/bin/ffmpeg" "$OUTPUT/ffmpeg"
  cp "${PREFIX}/bin/ffprobe" "$OUTPUT/ffprobe"
  "$STRIP" "$OUTPUT/ffmpeg" "$OUTPUT/ffprobe"

  # build-config.txt: resumen verificable de la variante. En lgpl los
  # LICENSE_FLAGS van vacíos, así que no contiene flags gpl/nonfree;
  # el workflow LGPL lo revisa con grep antes de empaquetar.
  {
    echo "variant=${VARIANT}"
    echo "ffmpeg_version=${FFMPEG_VERSION}"
    echo "arch=${ARCH}"
    echo "api=${API}"
    echo "link_flags=${LINK_FLAGS[*]}"
    echo "license_flags=${LICENSE_FLAGS[*]:-none}"
    echo "extra_lib_flags=${EXTRA_LIB_FLAGS[*]:-none}"
  } > "$OUTPUT/build-config.txt"

  if [ "$VARIANT" = "lgpl" ]; then
    mkdir -p "$OUTPUT/lib" "$OUTPUT/include"
    for so in "${PREFIX}"/lib/libav*.so "${PREFIX}"/lib/libsw*.so "${PREFIX}"/lib/libpostproc.so; do
      [ -e "$so" ] || continue
      cp -L "$so" "$OUTPUT/lib/$(basename "$so")"
    done
    "$STRIP" "$OUTPUT"/lib/*.so
    cp -r "${PREFIX}/include"/libav* "${PREFIX}/include"/libsw* "$OUTPUT/include/" 2>/dev/null || true
    cat > "$OUTPUT/LICENSE-LGPL.txt" <<'EOF'
FFmpeg LGPL build for Android (distributable).
Built WITHOUT --enable-gpl and --enable-nonfree (LGPLv3).
Excluded: x264, x265, fdk-aac, vidstab, openssl, srt, ssh, zmq (zmq hacia que libavformat dependiera de libzmq.so ausente en el paquete).
FFmpeg is licensed under the GNU Lesser General Public License v2.1 or later.
Source: https://github.com/FFmpeg/FFmpeg (tag in FFMPEG_VERSION)
Build scripts: https://github.com/Avielolv/ffmpeg-android-build
EOF
    # Ojo: config.mak marca lo desactivado como "!CONFIG_X=yes", así que
    # la guarda debe anclarse al inicio de línea o siempre dispara (#3).
    if grep -E '^CONFIG_(LIBX264|LIBX265|LIBFDK_AAC|OPENSSL|LIBVIDSTAB|LIBSRT|LIBSSH)=yes' ffbuild/config.mak; then
      echo "ERROR: variante lgpl con una librería excluida activada (arriba)"; exit 1
    fi
    ls -lh "$OUTPUT/lib"
  fi

  echo ">>> Done! Binaries at: $OUTPUT"
  ls -lh "$OUTPUT"
  cd "$WORKDIR"
}

# ══════════════════════════════════════════════════════════════════════
# Main
# ══════════════════════════════════════════════════════════════════════
if [ "$VARIANT" != "lgpl" ]; then build_x264; build_x265; fi
build_lame
build_opus
build_ogg
build_vorbis
build_vpx
[ "$VARIANT" != "lgpl" ] && build_fdk_aac
build_dav1d
build_freetype
build_fribidi
build_harfbuzz
build_libass
[ "$VARIANT" != "lgpl" ] && build_openssl
build_bzip2
build_xz
build_aom
build_svtav1
build_webp
build_theora
build_speex
build_soxr
[ "$VARIANT" != "lgpl" ] && build_vidstab
build_zimg
build_openjpeg
build_xml2
build_snappy
build_shine
build_twolame
build_opencore_amr
build_kvazaar
build_udfread
build_bluray
[ "$VARIANT" != "lgpl" ] && build_zmq
[ "$VARIANT" != "lgpl" ] && build_srt
[ "$VARIANT" != "lgpl" ] && build_ssh
build_vmaf
build_ffmpeg

echo "=== Build complete for ${ARCH} ==="
