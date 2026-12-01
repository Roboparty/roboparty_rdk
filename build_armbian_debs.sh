#!/bin/bash
# SPDX-License-Identifier: GPL-3.0
# CI-only builder for the selected RDK user-space debs.
# Keeps vendor build.sh / mk_debs.sh untouched.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

DEB_PKG_LIST="${DEB_PKG_LIST:-hobot-miniboot hobot-io hobot-multimedia hobot-multimedia-dev hobot-dnn hobot-camera hobot-spdev hobot-wifi}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
SKIP_SETUP="${SKIP_SETUP:-no}"
SKIP_REPO_SYNC="${SKIP_REPO_SYNC:-no}"
REPO_BASE="${REPO_BASE:-ssh://git@github.com/D-Robotics}"
SOURCE_REV="${SOURCE_REV:-ubuntu2404}"
FAKE_HOBOT_BASE_VERSION="${FAKE_HOBOT_BASE_VERSION:-1.1.0-1}"
ROBOPARTY_RDK_VERSION="${ROBOPARTY_RDK_VERSION:-1.0.0-1}"

export CROSS_COMPILE

if [[ "${SKIP_SETUP}" != "yes" ]]; then
    apt-get update
    if [[ "$(uname -m)" == "aarch64" ]]; then
        # Native arm64 build: no qemu/debootstrap/cross sysroot needed.
        apt-get install -y \
            build-essential make cmake python3-dev python3-numpy python3-pip \
            pybind11-dev libavcodec-dev libavformat-dev libavutil-dev \
            libswresample-dev libdrm-dev libegl-dev libgl-dev \
            libgles2-mesa-dev libgbm-dev libx11-dev libssl-dev zlib1g-dev \
            libc6-dev libstdc++-13-dev libgpiod-dev libjsoncpp-dev \
            libevent-dev libminizip-dev libkcapi-dev rapidjson-dev \
            libcjson1 libkcapi1 libminizip1t64 libjsoncpp25 \
            patch fakeroot dpkg-dev git curl ca-certificates
    else
        apt-get install -y \
            build-essential make cmake libpcre3 libpcre3-dev bc bison \
            flex python3-numpy python3-pip mtd-utils zlib1g-dev debootstrap \
            libdata-hexdumper-perl libncurses5-dev zip qemu-user-static \
            curl git liblz4-tool apt-cacher-ng libssl-dev checkpolicy autoconf \
            android-sdk-libsparse-utils mtools parted dosfstools udev rsync \
            device-tree-compiler u-boot-tools ccache patch fakeroot \
            gcc-aarch64-linux-gnu g++-aarch64-linux-gnu
    fi
fi

if ! command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1; then
    if [[ "$(uname -m)" == "aarch64" ]]; then
        # Native arm64: make the standard CROSS_COMPILE prefix resolve to
        # the host toolchain when the distro does not ship prefixed links.
        _native_toolchain="$(mktemp -d)"
        for tool in gcc g++ cpp ar ld as nm objcopy objdump ranlib strip; do
            command -v "${tool}" >/dev/null 2>&1 || continue
            ln -s "$(command -v "${tool}")" "${_native_toolchain}/${CROSS_COMPILE}${tool}"
        done
        export PATH="${_native_toolchain}:${PATH}"
    else
        echo "[ci-debs] compiler ${CROSS_COMPILE}gcc not found" >&2
        exit 1
    fi
fi

clone_repo() {
    local name="$1" path="$2"
    local dest="${ROOT}/${path}"
    if [[ -e "${dest}/.git" ]]; then
        echo "[ci-debs] keep existing ${path}"
        return 0
    fi
    echo "[ci-debs] clone ${name} -> ${path}"
    mkdir -p "$(dirname "${dest}")" "${ROOT}/.ci-git"
    rm -rf "${dest}"
    # Separate git dir keeps .git a file, so vendor Makefiles that scan
    # directories (e.g. hobot-camera) do not pick up .git as a module.
    git clone --depth=1 --branch "${SOURCE_REV}" \
        --separate-git-dir "${ROOT}/.ci-git/${name}" \
        "${REPO_BASE}/${name}" "${dest}"
}

clone_for_pkg() {
    case "$1" in
        hobot-miniboot) clone_repo x5-hobot-miniboot source/hobot-miniboot ;;
        hobot-io) clone_repo x5-hobot-io source/hobot-io ;;
        hobot-multimedia) clone_repo x5-hobot-multimedia source/hobot-multimedia ;;
        hobot-multimedia-dev) clone_repo x5-hobot-multimedia-dev source/hobot-multimedia-dev ;;
        hobot-dnn) clone_repo x5-hobot-dnn source/hobot-dnn ;;
        hobot-camera)
            clone_repo x5-hobot-camera source/hobot-camera
            clone_repo x5-libcam-sensor source/hobot-camera/drivers/sensor
            clone_repo x5-libcam-inc source/hobot-camera/drivers/inc
            clone_repo x5-tuning-json source/hobot-camera/drivers/isp_json
            ;;
        hobot-spdev)
            clone_repo x5-hobot-spdev source/hobot-spdev
            clone_repo x5-hobot-dnn source/hobot-dnn
            # Upstream build.sh syncs vp_sensors from the samples tree.
            clone_for_pkg hobot-multimedia-samples
            ;;
        hobot-wifi) clone_repo x5-hobot-wifi source/hobot-wifi ;;
        hobot-display) clone_repo x5-hobot-display source/hobot-display ;;
        hobot-audio-config) clone_repo x5-hobot-audio-config source/hobot-audio-config ;;
        hobot-configs) clone_repo x5-hobot-configs source/hobot-configs ;;
        hobot-utils) clone_repo x5-hobot-utils source/hobot-utils ;;
        hobot-io-samples) clone_repo x5-hobot-io-samples source/hobot-io-samples ;;
        hobot-multimedia-samples)
            clone_repo x5-hobot-multimedia-samples source/hobot-multimedia-samples
            clone_repo x5-multimedia-samples source/hobot-multimedia-samples/debian/app/multimedia_samples
            ;;
        *)
            echo "[ci-debs] no source mapping for $1 (kernel/boot packages need source/kernel)" >&2
            return 1
            ;;
    esac
}

if [[ "${SKIP_REPO_SYNC}" != "yes" ]]; then
    for pkg in ${DEB_PKG_LIST}; do
        clone_for_pkg "${pkg}"
    done
else
    for pkg in ${DEB_PKG_LIST}; do
        [[ -d "${ROOT}/source/${pkg}" ]] || {
            echo "[ci-debs] SKIP_REPO_SYNC=yes but source/${pkg} is missing" >&2
            exit 1
        }
    done
fi

# hobot-spdev expects hobot-dnn as a sibling.
ln -sfn "${ROOT}/source/hobot-dnn" "${ROOT}/source/hobot-spdev/hobot-dnn" 2>/dev/null || true

# Sysroot for hobot-spdev/hobot-camera. Native arm64 uses /; x86 uses a
# noble cross sysroot (SYSROOT_DIR or deploy/noble_rootfs).
if [[ -n "${SYSROOT_DIR:-}" ]]; then
    SYSROOT="${SYSROOT_DIR}"
elif [[ "$(uname -m)" == "aarch64" ]]; then
    SYSROOT="/"
else
    SYSROOT="${ROOT}/deploy/noble_rootfs"
fi
export SYSROOT_DIR="${SYSROOT}"
if [[ ! -d "${SYSROOT}/usr/include/python3.12" ]]; then
    if [[ "${SYSROOT}" == "/" ]]; then
        echo "[ci-debs] native arm64 build is missing python3.12 headers" >&2
        echo "[ci-debs] install python3-dev/numpy/pybind11-dev/libav*-dev on the runner" >&2
    else
        echo "[ci-debs] noble sysroot missing: ${SYSROOT}" >&2
        echo "[ci-debs] set SYSROOT_DIR to an existing noble arm64 sysroot" >&2
    fi
    exit 1
fi

# Temporary mk_debs.sh copy: compiler and timestamp from the environment.
TMP_MK="${ROOT}/.mk_debs_ci.sh"
trap 'rm -f "${TMP_MK}"' EXIT
sed -e 's|^export CROSS_COMPILE=.*|export CROSS_COMPILE="${CROSS_COMPILE:?CROSS_COMPILE is required}"|' \
    -e 's|^pkg_build_time=.*|pkg_build_time="${pkg_build_time:-$(date +%Y%m%d%H%M%S)}"|' \
    "${ROOT}/mk_debs.sh" > "${TMP_MK}"
chmod 0755 "${TMP_MK}"

pkg_build_time="$(date +%Y%m%d%H%M%S)"
export pkg_build_time
rm -rf "${ROOT}/deploy/deb_pkgs"
mkdir -p "${ROOT}/deploy/deb_pkgs"

build_noble_camera() {
    local src="${ROOT}/source/hobot-camera"
    local ver stamp debname dir size
    ver="$(cat "${src}/VERSION")"
    stamp="${pkg_build_time}"
    debname="hobot-camera_${ver}-${stamp}_arm64"
    dir="${ROOT}/deploy/deb_pkgs/${debname}"
    export IMAGE_DEPLOY_DIR="${ROOT}/deploy"
    export CROSS_COMPILE
    export BUILD_OUTPUT_PATH="${ROOT}/deploy/camera-build"
    export CFLAGS="--sysroot=${SYSROOT} -I${src}/include -I${src}/drivers/include -I${SYSROOT}/usr/include -I${SYSROOT}/usr/include/aarch64-linux-gnu ${CFLAGS:-}"
    export CPPFLAGS="--sysroot=${SYSROOT} -I${src}/include -I${src}/drivers/include -I${SYSROOT}/usr/include -I${SYSROOT}/usr/include/aarch64-linux-gnu ${CPPFLAGS:-}"
    export INCS="--sysroot=${SYSROOT} -I${src}/include -I${src}/drivers/include -I${SYSROOT}/usr/include -I${SYSROOT}/usr/include/aarch64-linux-gnu ${INCS:-}"
    export LDFLAGS="--sysroot=${SYSROOT} -L${src}/lib -L${src}/debian/usr/hobot/lib -L${src}/debian/usr/hobot/lib/sensor -L${ROOT}/source/hobot-multimedia/debian/usr/hobot/lib -L${SYSROOT}/usr/lib/aarch64-linux-gnu ${LDFLAGS:-}"
    # vin_cfg.h and friends live in hobot-multimedia-dev; stage them for libcam.
    if [[ -d "${ROOT}/source/hobot-multimedia-dev/usr/include" ]] && \
       [[ "$(readlink -f "${ROOT}/source/hobot-multimedia-dev/usr/include")" != "$(readlink -f "${src}/include")" ]]; then
        mkdir -p "${src}/include"
        cp -a "${ROOT}/source/hobot-multimedia-dev/usr/include/." "${src}/include/"
    fi
    make -C "${src}/drivers/sensor/libcam/src/deserial" clean >/dev/null 2>&1 || true
    make -C "${src}/drivers/sensor/libcam/src/sensor" clean >/dev/null 2>&1 || true
    make -C "${src}/drivers/sensor/libcam/src/deserial" \
        MODULE_RUNTIME_DIR="${src}/debian" MODULE_DEV_DIR="${src}/debian" \
        HB_PKG_LIBCAM_RUNTIME_DEB=y
    make -C "${src}/drivers/sensor/libcam/src/deserial" \
        MODULE_RUNTIME_DIR="${src}/debian" MODULE_DEV_DIR="${src}/debian" \
        HB_PKG_LIBCAM_RUNTIME_DEB=y install
    make -C "${src}/drivers/sensor/libcam/src/sensor" \
        MODULE_RUNTIME_DIR="${src}/debian" MODULE_DEV_DIR="${src}/debian" \
        HB_PKG_LIBCAM_RUNTIME_DEB=y
    make -C "${src}/drivers/sensor/libcam/src/sensor" \
        MODULE_RUNTIME_DIR="${src}/debian" MODULE_DEV_DIR="${src}/debian" \
        HB_PKG_LIBCAM_RUNTIME_DEB=y install
    rm -rf "${dir}"
    mkdir -p "${dir}/DEBIAN"
    cp -a "${src}/debian/." "${dir}/"
    cat > "${dir}/DEBIAN/control" <<- EOF
Package: hobot-camera
Version: ${ver}-${stamp}
Architecture: arm64
Maintainer: developer@d-robotics.cc
Depends: hobot-boot
Installed-Size: 0
Description: Camera Sensor Support Package
EOF
    ( cd "${dir}" && find . -type f ! -path './DEBIAN/*' | LC_ALL=C sort | xargs md5sum > DEBIAN/md5sums 2>/dev/null || true )
    size="$(du -sk "${dir}" | awk '{print $1}')"
    sed -i "s/^Installed-Size:.*/Installed-Size: ${size}/" "${dir}/DEBIAN/control"
    dpkg-deb --build --root-owner-group "${dir}" "${ROOT}/deploy/deb_pkgs/${debname}.deb"
    unset BUILD_OUTPUT_PATH IMAGE_DEPLOY_DIR CFLAGS CPPFLAGS INCS LDFLAGS
}

for pkg in ${DEB_PKG_LIST}; do
    if [[ "${pkg}" == "hobot-camera" && -f "${ROOT}/source/hobot-camera/drivers/sensor/libcam/src/sensor/Makefile" ]]; then
        echo "[ci-debs] building hobot-camera (noble libcam)"
        build_noble_camera
        continue
    fi
    patch_dir="${ROOT}/patches/${pkg}"
    if [[ -d "${patch_dir}" ]]; then
        for patch_file in "${patch_dir}"/*.patch; do
            [[ -f "${patch_file}" ]] || continue
            patch --forward --batch -p1 -d "${ROOT}/source/${pkg}" < "${patch_file}" || true
        done
    fi
    echo "[ci-debs] building ${pkg}"
    bash "${TMP_MK}" "${pkg}"
done

# Validate the build sysroot used by hobot-spdev/hobot-camera. On native
# arm64 this is /; on x86 it must be an explicit noble cross sysroot.
validate_noble_sysroot() {
    local missing=0
    [[ -f "${SYSROOT}/usr/include/python3.12/Python.h" ]] || { echo "[ci-debs] noble sysroot lacks python3-dev" >&2; missing=1; }
    [[ -f "${SYSROOT}/usr/lib/python3/dist-packages/numpy/core/include/numpy/arrayobject.h" ]] || { echo "[ci-debs] noble sysroot lacks python3-numpy" >&2; missing=1; }
    [[ -f "${SYSROOT}/usr/include/pybind11/numpy.h" ]] || { echo "[ci-debs] noble sysroot lacks pybind11-dev" >&2; missing=1; }
    local avc=""
    avc="$(readlink -f "${SYSROOT}/usr/lib/aarch64-linux-gnu/libavcodec.so" 2>/dev/null || true)"
    [[ "${avc}" == *libavcodec.so.60* ]] || { echo "[ci-debs] noble sysroot must provide FFmpeg 6 (libavcodec.so.60), got: ${avc:-missing}" >&2; missing=1; }
    [[ ${missing} -eq 0 ]] || { echo "[ci-debs] install python3-dev python3-numpy pybind11-dev libavcodec-dev in SYSROOT_DIR" >&2; exit 1; }
}

validate_noble_sysroot
build_fake_hobot_base() {
    local src="${SYSROOT}"
    local tmp size out
    local kimage="${HOBOT_KERNEL_IMAGE_PKG:-linux-image-vendor-rt-hobot-x5}"
    local kdtb="${HOBOT_KERNEL_DTB_PKG:-linux-dtb-vendor-rt-hobot-x5}"
    tmp="$(mktemp -d)"
    mkdir -p "${tmp}/pkg/DEBIAN" "${tmp}/pkg/usr/hobot/lib" "${tmp}/pkg/usr/share/fake-hobot-base"
    python3 "${ROOT}/patches/compat/collect_compat_libs.py" "${src}" "${tmp}/pkg/usr/hobot/lib"
    cp "${tmp}/pkg/usr/hobot/lib/SHA256SUMS" "${tmp}/pkg/usr/share/fake-hobot-base/SHA256SUMS"
    rm -f "${tmp}/pkg/usr/hobot/lib/SHA256SUMS"
    size="$(du -sk "${tmp}/pkg" | awk '{print $1}')"
    cat > "${tmp}/pkg/DEBIAN/control" <<- EOF
Package: fake-hobot-base
Version: ${FAKE_HOBOT_BASE_VERSION}
Architecture: arm64
Maintainer: wentywenty <2321901849@qq.com>
Section: metapackages
Priority: optional
Provides: hobot-boot (= 3.1.0), hobot-dtb (= 3.0.8)
Conflicts: hobot-boot, hobot-dtb, fake-hobot-boot, fake-hobot-dtb, roboparty-compat
Replaces: hobot-boot, hobot-dtb, fake-hobot-boot, fake-hobot-dtb, roboparty-compat
Depends: ${kimage}, ${kdtb}, libc6, libdrm2, libexpat1, libgl1, libx11-6, libsoxr0, libjsoncpp25, libavcodec60, libavformat60, libavutil58, libswresample4
Installed-Size: ${size}
Description: Unified fake base for Armbian noble
 Provides hobot-boot/hobot-dtb and the OpenSSL 1.1/libgpiod3/libteec
 compatibility libraries required by the D-Robotics prebuilt user space.
EOF
    out="${ROOT}/deploy/deb_pkgs/fake-hobot-base_${FAKE_HOBOT_BASE_VERSION}_arm64.deb"
    echo "[ci-debs] fake-hobot-base"
    dpkg-deb --build --root-owner-group "${tmp}/pkg" "${out}"
    rm -rf "${tmp}"
}

build_fake_hobot_base

build_roboparty_rdk_meta() {
    local tmp size out
    tmp="$(mktemp -d)"
    mkdir -p "${tmp}/pkg/DEBIAN"
    size="$(du -sk "${tmp}/pkg" | awk '{print $1}')"
    cat > "${tmp}/pkg/DEBIAN/control" <<- EOF
Package: roboparty-rdk
Version: ${ROBOPARTY_RDK_VERSION}
Architecture: arm64
Maintainer: wentywenty <2321901849@qq.com>
Section: metapackages
Priority: optional
Depends: fake-hobot-base, hobot-io, hobot-multimedia, hobot-multimedia-dev, hobot-dnn, hobot-camera, hobot-spdev
Installed-Size: ${size}
Description: Metapackage for the RoboParty RDK X5 user-space stack
 Installs the Armbian compatibility base (fake-hobot-base) together with
 the vendor hobot-io/multimedia/dnn/camera/spdev user-space packages used
 on the RoboParty RDK X5 images.
EOF
    out="${ROOT}/deploy/deb_pkgs/roboparty-rdk_${ROBOPARTY_RDK_VERSION}_arm64.deb"
    echo "[ci-debs] roboparty-rdk"
    dpkg-deb --build --root-owner-group "${tmp}/pkg" "${out}"
    rm -rf "${tmp}"
}

build_roboparty_rdk_meta

add_deb_depends() {
    local pkg="$1" deps="$2" deb
    deb="$(ls "${ROOT}"/deploy/deb_pkgs/"${pkg}"_*.deb 2>/dev/null | head -1 || true)"
    [[ -n "${deb}" ]] || return 0
    local tmp
    tmp="$(mktemp -d)"
    dpkg-deb -R "${deb}" "${tmp}/pkg"
    if grep -q '^Depends:' "${tmp}/pkg/DEBIAN/control"; then
        sed -i "s|^Depends:.*|Depends: ${deps}|" "${tmp}/pkg/DEBIAN/control"
    else
        echo "Depends: ${deps}" >> "${tmp}/pkg/DEBIAN/control"
    fi
    dpkg-deb --build --root-owner-group "${tmp}/pkg" "${deb}" >/dev/null
    rm -rf "${tmp}"
}

add_deb_depends hobot-multimedia "hobot-boot"
add_deb_depends hobot-dnn "hobot-boot, hobot-multimedia"
add_deb_depends hobot-camera "hobot-boot, hobot-multimedia"
add_deb_depends hobot-spdev "hobot-multimedia, hobot-camera, hobot-dnn, python3-pip"

add_missing_metadata() {
    local deb="$1" tmp changed
    [[ -f "${deb}" ]] || return 0
    tmp="$(mktemp -d)"
    dpkg-deb -R "${deb}" "${tmp}/pkg"
    changed=0
    if ! grep -q '^Section:' "${tmp}/pkg/DEBIAN/control"; then
        sed -i '/^Package:/a Section: misc' "${tmp}/pkg/DEBIAN/control"
        changed=1
    fi
    if ! grep -q '^Priority:' "${tmp}/pkg/DEBIAN/control"; then
        sed -i '/^Section:/a Priority: optional' "${tmp}/pkg/DEBIAN/control"
        changed=1
    fi
    if [ "${changed}" -eq 1 ]; then
        dpkg-deb --build --root-owner-group "${tmp}/pkg" "${deb}" >/dev/null
    fi
    rm -rf "${tmp}"
}

for deb in "${ROOT}"/deploy/deb_pkgs/*.deb; do
    add_missing_metadata "${deb}"
done

mkdir -p "${ROOT}/ci-debs"
rm -f "${ROOT}/ci-debs"/*.deb
cp -v "${ROOT}"/deploy/deb_pkgs/*.deb "${ROOT}/ci-debs/"
echo "[ci-debs] done:"
ls -l "${ROOT}/ci-debs"/*.deb
