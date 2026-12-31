#!/bin/bash
# PrOS image build: Fedora IoT base + home-server package set.
# Adapted from BrOS (egergo/bros) build_files/build.sh; see README
# for the keep/trim rationale.
set -ouex pipefail

# Copy system_files/ over the base image root.
cp -avf "/ctx/system_files"/. /

dnf install -y dnf-plugins-core
dnf copr enable -y egergo/mine

# Server package set. Deliberately no desktop, no editor/IDE, no
# virtualization GUI: this image is administered over SSH and
# containers, and interactive tooling belongs in distrobox/toolbox.
dnf install -y --setopt=tsflags=nodocs \
    bindfs \
    cockpit-networkmanager \
    cockpit-podman \
    cockpit-selinux \
    cockpit-storaged \
    cockpit-system \
    cockpit-ws \
    distrobox \
    docker-compose \
    libva-intel-media-driver \
    ncdu \
    nfs-utils \
    restic \
    rsync \
    smartmontools \
    strace \
    tcpdump \
    toolbox \
    wireguard-tools \
    zsh

# Cockpit is socket-activated; enabling the socket is enough.
systemctl enable cockpit.socket

### aic8800d80 USB wifi driver (akmods, built in-image)
#
# The whole point of PrOS: on stock Fedora IoT this driver was a
# layered akmod, so every kernel update rebuilt it on the host in
# rpm-ostree's %post sandbox -- and on 2026-12-31 that build
# failed, blocking the update entirely. Building the module here,
# in CI, against the exact kernel the image ships means a driver
# break fails the image build, not the server's update.
#
# Same pattern as BrOS's nct6687d/hid-tmff2: install akmods with
# scriptlets disabled (akmods hard-requires kernel-devel-matched,
# which pulls the newest kernel pair from updates; build for
# whatever kernel we end up shipping), purge the previous kernel
# so the image ships exactly one, build, then drop the toolchain.
dnf install -y --setopt=tsflags=noscripts \
    akmods \
    kmodtool \
    gcc \
    make \
    aic8800d80

# shellcheck disable=SC2012 # kernel dir names are version strings
KERNEL="$(ls -1 /usr/lib/modules | sort -V | tail -1)"
KVR="${KERNEL%.*}"
OLD_KERNEL_PKGS="$(rpm -qa kernel kernel-core kernel-modules kernel-modules-extra kernel-modules-core kernel-devel --qf '%{NAME}-%{EVR}.%{ARCH}\n' | grep -v -- "-${KVR}." | sort -u || true)"
if [[ -n "${OLD_KERNEL_PKGS}" ]]; then
  # shellcheck disable=SC2086
  dnf remove -y ${OLD_KERNEL_PKGS}
fi

# akmods exits 0 even when a kmod fails to build, so the module
# existence check below is the real gate; dump its failed log.
# TEMPORARY until Copr aic8800d80 is fixed: the driver source
# (Apr 2026) uses strncpy without including <linux/string.h>;
# kernel 7.2/GCC 16 make implicit declarations a hard error.
# Downgrade that one diagnostic so the module builds; remove
# once the Copr package carries the include fix.
export KCFLAGS="-Wno-error=implicit-function-declaration"
akmods --force --kernels "${KERNEL}" || true

# Fail the build if the module did not actually get built for the
# shipped kernel; a silently wifi-less server image is worse than
# a red CI run.
find "/usr/lib/modules/${KERNEL}" -name '*aic8800*' | grep -q . || {
  echo "aic8800d80 module missing for kernel ${KERNEL}; akmods failed log:" >&2
  cat /var/cache/akmods/*/*.failed.log >&2 || true
  exit 1
}

dnf remove -y "kernel-devel-${KERNEL}" gcc make
dnf clean all

sed -i 's/Fedora IoT/PrOS/g; s/Fedora Linux/PrOS/g' /usr/lib/os-release || true

### Regenerate the initramfs
# Same reasoning as BrOS PR #24: nothing else guarantees a fresh
# initramfs, and a bare dracut run omits the opt-in ostree module,
# producing an initramfs that cannot assemble the deployment
# root. Mirror Fedora's own recorded arguments.
dracut --reproducible --no-hostonly --add 'ostree' -vf "/usr/lib/modules/${KERNEL}/initramfs.img" "${KERNEL}"

# Remove build-state files that differ on every build and would
# invalidate layers containing them.
rm -fv /var/lib/dnf/repos/*/countme
rm -fv /usr/lib/sysimage/libdnf5/transaction_history.sqlite*
