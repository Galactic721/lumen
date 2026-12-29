#!/usr/bin/env bash
set -euo pipefail

# Build stripped static decode-only image codec libraries for lumen:
#   - libjpeg-turbo (static TurboJPEG API only, no CLI tools/tests/docs/shared libs)
#   - libpng (static decode-only, no CLI tools/tests/docs/encoders)
#   - libwebp (static decode-only + demux, no CLI tools/tests/docs/encoders)
#   - optional dav1d (--avif / -Davif=true)
#   - optional libjxl (--jxl / -Djxl=true)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-${ROOT_DIR}/build/codecs-build}"
PREFIX="${PREFIX:-${ROOT_DIR}/build/codecs}"
CACHE_DIR="${CACHE_DIR:-${ROOT_DIR}/build/tarballs}"
ENABLE_AVIF=0
ENABLE_JXL=0
JOBS="$(nproc 2>/dev/null || echo 4)"

JPEG_TURBO_VER="3.1.0"
LIBPNG_VER="1.6.48"
LIBWEBP_VER="1.5.0"
DAV1D_VER="1.5.1"
LIBJXL_VER="0.11.1"

usage() {
    cat <<EOF
Usage: $0 [options]
  --prefix <dir>    Install prefix (default: ${PREFIX})
  --build-dir <dir> Scratch build dir (default: ${BUILD_DIR})
  --avif            Also build static dav1d for AVIF decoding
  --jxl             Also build static libjxl for JPEG XL decoding
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift 2 ;;
        --build-dir) BUILD_DIR="$2"; shift 2 ;;
        --avif) ENABLE_AVIF=1; shift ;;
        --jxl) ENABLE_JXL=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

mkdir -p "${CACHE_DIR}" "${BUILD_DIR}" "${PREFIX}/lib" "${PREFIX}/include"

fetch_extract() {
    local url="$1"
    local archive="$2"
    local out_dir="$3"
    if [[ ! -f "${CACHE_DIR}/${archive}" ]]; then
        echo "==> Downloading ${url}"
        curl -fSL --retry 3 -o "${CACHE_DIR}/${archive}" "${url}"
    fi
    if [[ ! -d "${out_dir}" ]]; then
        echo "==> Extracting ${archive}"
        mkdir -p "${out_dir}"
        case "${archive}" in
            *.tar.gz|*.tgz) tar -xzf "${CACHE_DIR}/${archive}" -C "${out_dir}" --strip-components=1 ;;
            *.tar.xz)       tar -xJf "${CACHE_DIR}/${archive}" -C "${out_dir}" --strip-components=1 ;;
            *.tar.bz2)      tar -xjf "${CACHE_DIR}/${archive}" -C "${out_dir}" --strip-components=1 ;;
            *) echo "Unsupported archive: ${archive}" >&2; exit 1 ;;
        esac
    fi
}

# 1. libjpeg-turbo (static, TurboJPEG API only, SIMD required)
build_turbojpeg() {
    local src="${BUILD_DIR}/libjpeg-turbo-${JPEG_TURBO_VER}"
    local bld="${BUILD_DIR}/libjpeg-turbo-bld"
    fetch_extract \
        "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${JPEG_TURBO_VER}/libjpeg-turbo-${JPEG_TURBO_VER}.tar.gz" \
        "libjpeg-turbo-${JPEG_TURBO_VER}.tar.gz" \
        "${src}"
    echo "==> Building static libjpeg-turbo (TurboJPEG API, WITH_SIMD=ON)"
    rm -rf "${bld}"
    cmake -S "${src}" -B "${bld}" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DENABLE_SHARED=OFF \
        -DENABLE_STATIC=ON \
        -DWITH_TURBOJPEG=ON \
        -DWITH_SIMD=ON \
        -DWITH_JAVA=OFF \
        -DCMAKE_C_FLAGS="-Os -ffunction-sections -fdata-sections"

    # Fail loudly if CMake silently disabled SIMD (e.g. missing nasm/yasm).
    if ! grep -q "^WITH_SIMD:BOOL=ON$" "${bld}/CMakeCache.txt"; then
        echo "ERROR: libjpeg-turbo CMakeCache.txt reports WITH_SIMD is not ON!" >&2
        exit 1
    fi
    if grep -qE "^CMAKE_ASM_NASM_COMPILER:FILEPATH=.*NOTFOUND$|^CMAKE_ASM_NASM_COMPILER:FILEPATH=$" "${bld}/CMakeCache.txt"; then
        if [[ "$(uname -m)" == "x86_64" || "$(uname -m)" == "i686" ]]; then
            echo "ERROR: nasm/yasm not found; libjpeg-turbo SIMD assembly cannot be enabled!" >&2
            exit 1
        fi
    fi
    if grep -q "^SIMD_ENABLED" "${bld}/CMakeCache.txt" && ! grep -q "^SIMD_ENABLED.*ON$" "${bld}/CMakeCache.txt"; then
        echo "ERROR: libjpeg-turbo SIMD_ENABLED is not ON!" >&2
        exit 1
    fi

    cmake --build "${bld}" -j "${JOBS}" --target turbojpeg-static
    install -Dm644 "${bld}/libturbojpeg.a" "${PREFIX}/lib/libturbojpeg.a"
    install -Dm644 "${src}/src/turbojpeg.h" "${PREFIX}/include/turbojpeg.h"
}

# 2. libpng (static, decode-only)
build_libpng() {
    local src="${BUILD_DIR}/libpng-${LIBPNG_VER}"
    local bld="${BUILD_DIR}/libpng-bld"
    fetch_extract \
        "https://downloads.sourceforge.net/project/libpng/libpng16/${LIBPNG_VER}/libpng-${LIBPNG_VER}.tar.xz" \
        "libpng-${LIBPNG_VER}.tar.xz" \
        "${src}"
    echo "==> Building static libpng (decode-only)"
    cmake -S "${src}" -B "${bld}" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DPNG_SHARED=OFF \
        -DPNG_STATIC=ON \
        -DPNG_FRAMEWORK=OFF \
        -DPNG_TESTS=OFF \
        -DPNG_TOOLS=OFF \
        -DPNG_BUILD_ZLIB=OFF \
        -DCMAKE_C_FLAGS="-Os -ffunction-sections -fdata-sections -DPNG_NO_WRITE_SUPPORTED"
    cmake --build "${bld}" -j "${JOBS}"
    cmake --install "${bld}"
}

# 3. libwebp (static, decode-only + demux)
build_libwebp() {
    local src="${BUILD_DIR}/libwebp-${LIBWEBP_VER}"
    local bld="${BUILD_DIR}/libwebp-bld"
    fetch_extract \
        "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-${LIBWEBP_VER}.tar.gz" \
        "libwebp-${LIBWEBP_VER}.tar.gz" \
        "${src}"
    echo "==> Building static libwebp (decode-only)"
    cmake -S "${src}" -B "${bld}" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DBUILD_SHARED_LIBS=OFF \
        -DWEBP_BUILD_ANIM_UTILS=OFF \
        -DWEBP_BUILD_CWEBP=OFF \
        -DWEBP_BUILD_DWEBP=OFF \
        -DWEBP_BUILD_GIF2WEBP=OFF \
        -DWEBP_BUILD_IMG2WEBP=OFF \
        -DWEBP_BUILD_VWEBP=OFF \
        -DWEBP_BUILD_WEBPINFO=OFF \
        -DWEBP_BUILD_LIBWEBPMUX=OFF \
        -DWEBP_BUILD_WEBPMUX=OFF \
        -DWEBP_BUILD_EXTRAS=OFF \
        -DWEBP_ENABLE_SWAP_16BIT_CSP=OFF \
        -DWEBP_USE_THREAD=ON \
        -DCMAKE_C_FLAGS="-Os -ffunction-sections -fdata-sections"
    cmake --build "${bld}" -j "${JOBS}" --target webpdecoder webpdemux
    install -Dm644 "${bld}/libwebpdecoder.a" "${PREFIX}/lib/libwebpdecoder.a"
    install -Dm644 "${bld}/libwebpdemux.a" "${PREFIX}/lib/libwebpdemux.a"
    mkdir -p "${PREFIX}/include/webp"
    install -Dm644 "${src}/src/webp/decode.h" "${PREFIX}/include/webp/decode.h"
    install -Dm644 "${src}/src/webp/demux.h" "${PREFIX}/include/webp/demux.h"
    install -Dm644 "${src}/src/webp/types.h" "${PREFIX}/include/webp/types.h"
    install -Dm644 "${src}/src/webp/mux_types.h" "${PREFIX}/include/webp/mux_types.h"
}

# 4. Optional dav1d (AVIF)
build_dav1d() {
    if ! command -v meson >/dev/null 2>&1; then
        echo "ERROR: meson is required to build dav1d" >&2
        exit 1
    fi
    local src="${BUILD_DIR}/dav1d-${DAV1D_VER}"
    local bld="${BUILD_DIR}/dav1d-bld"
    fetch_extract \
        "https://code.videolan.org/videolan/dav1d/-/archive/${DAV1D_VER}/dav1d-${DAV1D_VER}.tar.bz2" \
        "dav1d-${DAV1D_VER}.tar.bz2" \
        "${src}"
    echo "==> Building static dav1d"
    meson setup "${bld}" "${src}" \
        --prefix="${PREFIX}" \
        --libdir=lib \
        --default-library=static \
        --buildtype=minsize \
        -Denable_tools=false \
        -Denable_tests=false \
        -Denable_examples=false \
        -Denable_docs=false
    ninja -C "${bld}" -j "${JOBS}"
    ninja -C "${bld}" install
}

# 5. Optional libjxl (JPEG XL)
build_libjxl() {
    local src="${BUILD_DIR}/libjxl-${LIBJXL_VER}"
    local bld="${BUILD_DIR}/libjxl-bld"
    fetch_extract \
        "https://github.com/libjxl/libjxl/archive/refs/tags/v${LIBJXL_VER}.tar.gz" \
        "libjxl-${LIBJXL_VER}.tar.gz" \
        "${src}"
    echo "==> Building static libjxl (decode-only)"
    cmake -S "${src}" -B "${bld}" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_TESTING=OFF \
        -DJPEGXL_ENABLE_TOOLS=OFF \
        -DJPEGXL_ENABLE_JPEGLI=OFF \
        -DJPEGXL_ENABLE_DOXYGEN=OFF \
        -DJPEGXL_ENABLE_MANPAGES=OFF \
        -DJPEGXL_ENABLE_BENCHMARK=OFF \
        -DJPEGXL_ENABLE_EXAMPLES=OFF \
        -DJPEGXL_ENABLE_OPENEXR=OFF \
        -DJPEGXL_ENABLE_SKCMS=ON \
        -DJPEGXL_STATIC=ON
    cmake --build "${bld}" -j "${JOBS}" --target jxl_dec
    cmake --install "${bld}" || true
}

build_turbojpeg
build_libpng
build_libwebp

if [[ "${ENABLE_AVIF}" -eq 1 ]]; then
    build_dav1d
fi

if [[ "${ENABLE_JXL}" -eq 1 ]]; then
    build_libjxl
fi

echo "==> Done! Static codecs installed under ${PREFIX}"
ls -lh "${PREFIX}/lib"
