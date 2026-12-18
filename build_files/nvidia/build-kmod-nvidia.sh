#!/usr/bin/bash

set ${CI:+-x} -euo pipefail

ARCH="$(rpm -E '%_arch')"
KMOD_REPO="${1:-nvidia}"

DIST="$(rpm -E '%dist')"
DIST="${DIST#.}"
VARS_KERNEL_VERSION="$(rpm -q "${KERNEL_NAME}" --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')"
# disable rpmfusion and enable negativo17
dnf config-manager setopt "rpmfusion*".enabled=0
cp "/tmp/ublue-os-nvidia-addons/rpmbuild/SOURCES/negativo17-fedora-${KMOD_REPO}.repo" /etc/yum.repos.d/
export KERNEL_MODULE_TYPE=open
if [[ "${KMOD_REPO}" =~ "lts" ]]; then
    export KERNEL_MODULE_TYPE=kernel
fi
DEPRECATED_RELEASE="${DIST}.${ARCH}"

# Apply custom patches only when the build explicitly selects a patch flavor.
# Containerfile.in copies the contents of build_files/nvidia directly into /tmp,
# so build_files/nvidia/patches/<flavor> is available as /tmp/patches/<flavor>.
patch_nvidia_kmod_source() {
    local patch_flavor="${NVIDIA_PATCH_FLAVOR_ARG:-${NVIDIA_PATCH_FLAVOR:-}}"
    [[ -n "${patch_flavor}" ]] || return 0
    [[ "${patch_flavor}" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || {
        echo "ERROR: invalid NVIDIA_PATCH_FLAVOR: ${patch_flavor}" >&2
        exit 1
    }

    local patch_dir="/tmp/patches/${patch_flavor}"
    local topdir="/tmp/nvidia-kmod-patched"
    local patches=() tarball srcdir patched_srpm patch

    if [[ ! -d "${patch_dir}" ]]; then
        echo "ERROR: requested NVIDIA patch directory is missing: ${patch_dir}" >&2
        exit 1
    fi
    mapfile -t patches < <(find "${patch_dir}" -maxdepth 1 -type f -name '*.patch' | sort)
    if (( ${#patches[@]} == 0 )); then
        echo "ERROR: no NVIDIA patch files found in ${patch_dir}" >&2
        exit 1
    fi

    echo "Applying ${#patches[@]} ${KERNEL_FLAVOR} patch(es) to nvidia-kmod source"

    rm -rf "${topdir}"
    rpm -i --define "_topdir ${topdir}" /usr/src/akmods/nvidia-kmod.latest

    tarball="$(find "${topdir}/SOURCES" -maxdepth 1 -name 'open-gpu-kernel-modules-*.tar.gz' -print -quit)"
    if [[ -z "${tarball}" ]]; then
        echo "ERROR: no open-gpu-kernel-modules tarball in ${topdir}/SOURCES" >&2
        exit 1
    fi

    srcdir="$(basename "${tarball}" .tar.gz)"

    pushd "${topdir}/SOURCES" > /dev/null
    tar xzf "${tarball}"
    if [[ ! -d "${srcdir}" ]]; then
        echo "ERROR: ${tarball##*/} did not unpack into ${srcdir}/" >&2
        exit 1
    fi
    for patch in "${patches[@]}"; do
        echo "  ${patch##*/}"
        patch -p1 -F0 -d "${srcdir}" < "${patch}"
    done
    tar czf "${tarball}.new" "${srcdir}"
    mv "${tarball}.new" "${tarball}"
    rm -rf "${srcdir}"
    popd > /dev/null

    rpmbuild -bs --define "_topdir ${topdir}" "${topdir}/SPECS/nvidia-kmod.spec"

    patched_srpm="$(find "${topdir}/SRPMS" -maxdepth 1 -name 'nvidia-kmod-*.src.rpm' -print -quit)"
    if [[ -z "${patched_srpm}" ]]; then
        echo "ERROR: rpmbuild produced no patched SRPM in ${topdir}/SRPMS" >&2
        exit 1
    fi

    ln -sfn "${patched_srpm}" /usr/src/akmods/nvidia-kmod.latest
}

cd /tmp

### BUILD nvidia

if [[ -n "${NVIDIA_AKMOD_EVR:-}" ]]; then
    # install exactly the EVR recorded in the image fingerprint
    #shellcheck source=../prep/dnf-retry.sh
    source /tmp/dnf-retry.sh
    dnf_retry install -y "akmod-nvidia-${NVIDIA_AKMOD_EVR}"
    # rpm prints an unset epoch as (none); dnf, and so the pin, uses 0
    INSTALLED_EVR="$(rpm -q --queryformat '%|EPOCH?{%{EPOCH}}:{0}|:%{VERSION}-%{RELEASE}' akmod-nvidia)"
    if [[ "${INSTALLED_EVR}" != "${NVIDIA_AKMOD_EVR}" ]]; then
        echo "ERROR: installed akmod-nvidia ${INSTALLED_EVR}, expected pinned ${NVIDIA_AKMOD_EVR}" >&2
        exit 1
    fi
else
    # query latest available driver in repo
    DRIVER_VERSION=$(dnf info akmod-nvidia | grep -E '^Version|^Release' | awk '{print $3}' | xargs | sed 's/\ /-/')

    # only install the version of akmod-nviida which matches available nvidia-driver
    # this works around situations where a new version may be released but not for one arch
    dnf install -y \
        "akmod-nvidia-${DRIVER_VERSION}"
fi

# Either successfully build and install the kernel modules, or fail early with debug output
rpm -qa |grep nvidia
KERNEL_VERSION="$(rpm -q "${KERNEL_NAME}" --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')"
NVIDIA_AKMOD_VERSION="$(basename "$(rpm -q "akmod-nvidia" --queryformat '%{VERSION}-%{RELEASE}')" ".${DIST}")"

patch_nvidia_kmod_source

akmods --force --kernels "${KERNEL_VERSION}" --kmod "nvidia"

modinfo /usr/lib/modules/"${KERNEL_VERSION}"/extra/nvidia/nvidia{,-drm,-modeset,-peermem,-uvm}.ko.xz > /dev/null || \
(cat /var/cache/akmods/nvidia/"${NVIDIA_AKMOD_VERSION}"-for-"${KERNEL_VERSION}".failed.log && exit 1)

# View license information
modinfo -l /usr/lib/modules/"${KERNEL_VERSION}"/extra/nvidia/nvidia{,-drm,-modeset,-peermem,-uvm}.ko.xz

# create a directory for later copying of resulting nvidia specific artifacts
mkdir -p /var/cache/rpms/kmods/nvidia

# TODO: remove deprecated RELEASE var which clobbers more typical meanings/usages of RELEASE
cat <<EOF > /var/cache/rpms/kmods/nvidia-vars
DIST_ARCH="${DIST}.${ARCH}"
KERNEL_VERSION=${VARS_KERNEL_VERSION}
# KERNEL_MODULE_TYPE: deprecated as of 2025-12-07, in favor of KMOD_REPO
# latest drivers are always "open", and LTS driver is always "kernel"
KERNEL_MODULE_TYPE=${KERNEL_MODULE_TYPE}
# KMOD_REPO: latest drivers are "nvidia", and LTS driver is "nvidia-lts"
KMOD_REPO=${KMOD_REPO}
RELEASE="${DEPRECATED_RELEASE}"
NVIDIA_AKMOD_VERSION=${NVIDIA_AKMOD_VERSION}
EOF
