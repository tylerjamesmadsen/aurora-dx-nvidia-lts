#!/bin/bash

set -ouex pipefail

# Safely copy system_files without clobbering ownership or failing on empty dirs
if [ -d /ctx/system_files ] && [ -n "$(ls -A /ctx/system_files)" ]; then
    cp -rv --no-preserve=ownership /ctx/system_files/. /
fi

# Load kernel and NVIDIA version metadata from akmods-nvidia-lts
source /akmods/rpms/kmods/nvidia-vars

BASE_KVER=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core | head -n 1)
if [ "${BASE_KVER}" != "${KERNEL_VERSION}" ]; then
    echo "Aligning kernel from ${BASE_KVER} to ${KERNEL_VERSION} using /akmods/kernel-rpms"
    shopt -s nullglob
    KERNEL_RPMS=(
        /akmods/kernel-rpms/kernel-[0-9]*.rpm
        /akmods/kernel-rpms/kernel-core-*.rpm
        /akmods/kernel-rpms/kernel-modules-*.rpm
        /akmods/kernel-rpms/kernel-devel-*.rpm
    )
    shopt -u nullglob
    if [ "${#KERNEL_RPMS[@]}" -eq 0 ]; then
        echo "Error: no kernel RPMs found in /akmods/kernel-rpms"
        exit 1
    fi
    if [ "$(printf '%s\n%s\n' "${BASE_KVER}" "${KERNEL_VERSION}" | sort -V | tail -n 1)" = "${BASE_KVER}" ]; then
        dnf5 downgrade -y "${KERNEL_RPMS[@]}"
    else
        dnf5 upgrade -y "${KERNEL_RPMS[@]}"
    fi
    ALIGNED_KVER=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core | head -n 1)
    if [ "${ALIGNED_KVER}" != "${KERNEL_VERSION}" ]; then
        echo "Error: kernel is ${ALIGNED_KVER}, expected ${KERNEL_VERSION}. Update the akmods-nvidia-lts tag in Containerfile."
        exit 1
    fi
fi

KVER="${KERNEL_VERSION}"

# Run Universal Blue's nvidia-install.sh from akmods-nvidia-lts
# Installs ublue-os-nvidia-addons, matching 580.xx kmod + userspace + CUDA +
# egl-wayland + libva-nvidia-driver + nvidia-container-toolkit, SELinux policy,
# and /usr/lib/dracut/dracut.conf.d/99-nvidia.conf.
export AKMODNV_PATH="/akmods/rpms"
export IMAGE_NAME="aurora-dx"
export MULTILIB=0
/akmods/rpms/ublue-os/nvidia-install.sh

# Merge cosign.pub sigstoreSigned rule into /etc/containers/policy.json
# while preserving Aurora's existing ublue-os, toolbx, and Red Hat trust rules
mkdir -p /etc/containers
jq '.transports.docker["ghcr.io/tylerjamesmadsen/aurora-dx-nvidia-lts"] = [{"type": "sigstoreSigned", "keyPath": "/etc/pki/containers/aurora-dx-nvidia-lts.pub", "signedIdentity": {"type": "matchRepository"}}]' \
    /usr/share/containers/policy.json > /etc/containers/policy.json

# Verify kernel modules landed for KVER
find "/usr/lib/modules/${KVER}" -name 'nvidia*.ko*' | grep . >/dev/null

# Rebuild initramfs with nvidia modules included and nouveau omitted
DRACUT_NO_XATTR=1 dracut --no-hostonly --kver "${KVER}" --reproducible -v \
    --add ostree --add bootc -f "/usr/lib/modules/${KVER}/initramfs.img"
chmod 0600 "/usr/lib/modules/${KVER}/initramfs.img"

# Verify initramfs contains nvidia.ko (avoid grep -q with pipefail causing SIGPIPE 141)
lsinitrd "/usr/lib/modules/${KVER}/initramfs.img" | grep 'nvidia\.ko' >/dev/null

dnf5 clean all
