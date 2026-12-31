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
# NOTE: not via akmods/Copr right now. The egergo/mine Copr
# package is built from egergo/aic8800d80 (last pushed
# 2026-04-25), whose source no longer compiles against kernel
# 7.2: cfg80211 ops changed net_device -> wireless_dev and
# strncpy lost its transitive <linux/string.h> include
# (verified in CI). Upstream shenmintao/aic8800d80 has adapted
# (wireless_dev throughout), so build the module directly from
# a pinned upstream tarball until the fork/Copr is synced;
# then this block can go back to the akmods pattern BrOS uses.
# The userland package (firmware, udev rules, modeswitch) still
# comes from Copr; only the kernel module is built here.
# aic8800d80 requires aic8800d80-kmod, whose akmod package we
# deliberately do not want; install userland with weak deps off
# and the kmod requirement ignored via --setopt.
dnf install -y --setopt=tsflags=noscripts --setopt=install_weak_deps=False \
    akmods \
    gcc \
    make \
    aic8800d80 || true
# The line above fails dependency resolution if the kmod
# requirement cannot be met without the akmod package; fall
# back to installing the akmod package too (its source is
# simply unused) so userland lands either way.
rpm -q aic8800d80 >/dev/null 2>&1 || dnf install -y --setopt=tsflags=noscripts aic8800d80
# akmods' kernel-devel-matched dependency pulled the newest
# kernel pair; KERNEL below is that kernel.

# shellcheck disable=SC2012 # kernel dir names are version strings
KERNEL="$(ls -1 /usr/lib/modules | sort -V | tail -1)"
KVR="${KERNEL%.*}"
OLD_KERNEL_PKGS="$(rpm -qa kernel kernel-core kernel-modules kernel-modules-extra kernel-modules-core kernel-devel --qf '%{NAME}-%{EVR}.%{ARCH}\n' | grep -v -- "-${KVR}." | sort -u || true)"
if [[ -n "${OLD_KERNEL_PKGS}" ]]; then
  # shellcheck disable=SC2086
  dnf remove -y ${OLD_KERNEL_PKGS}
fi

AIC_COMMIT=0653fa13
AIC_SHA256=b8561ec3a279525a109ddcf16373e9379acc5acbdc71a2706ac428900a6b1056
curl -fsSL -o /tmp/aic8800d80.tar.gz \
  "https://codeload.github.com/shenmintao/aic8800d80/tar.gz/${AIC_COMMIT}"
echo "${AIC_SHA256}  /tmp/aic8800d80.tar.gz" | sha256sum -c -
mkdir -p /tmp/aic8800d80-src
tar -xzf /tmp/aic8800d80.tar.gz -C /tmp/aic8800d80-src --strip-components=1
make -C "/usr/lib/modules/${KERNEL}/build" \
  M=/tmp/aic8800d80-src/drivers/aic8800 modules
mkdir -p "/usr/lib/modules/${KERNEL}/extra/aic8800d80"
find /tmp/aic8800d80-src/drivers/aic8800 -name '*.ko' \
  -exec install -m 0644 {} "/usr/lib/modules/${KERNEL}/extra/aic8800d80/" \;
depmod -a "${KERNEL}"
rm -rf /tmp/aic8800d80-src /tmp/aic8800d80.tar.gz

# Fail the build if the module did not actually get built for
# the shipped kernel; a silently wifi-less server image is
# worse than a red CI run.
find "/usr/lib/modules/${KERNEL}" -name '*aic8800*' | grep -q . || {
  echo "aic8800d80 module missing for kernel ${KERNEL}" >&2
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
# The partial dnf transactions above can leave zstd binary and
# libzstd at different versions, which dracut's compression
# then refuses ("incorrect library version"). Align them.
dnf upgrade -y zstd libzstd || true
dracut --reproducible --compress gzip --no-hostonly --add 'ostree' -vf "/usr/lib/modules/${KERNEL}/initramfs.img" "${KERNEL}"

# Remove build-state files that differ on every build and would
# invalidate layers containing them.
rm -fv /var/lib/dnf/repos/*/countme
rm -fv /usr/lib/sysimage/libdnf5/transaction_history.sqlite*
