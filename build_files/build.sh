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
    age \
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
    tailscale \
    tcpdump \
    toolbox \
    wireguard-tools \
    zsh

# Cockpit is socket-activated; enabling the socket is enough.
# tailscaled is enabled (unlike BrOS, where joining a tailnet is
# a per-desktop choice): on a server the daemon should come up
# on boot once the machine has been joined once; before that it
# simply runs unauthenticated. tailscale and age come from the
# Fedora repos (both ship in F44/F45 updates), so no vendored
# Tailscale repo like BrOS carries.
systemctl enable cockpit.socket tailscaled

### sops
# Fedora does not package sops, so install the official
# upstream RPM, pinned by version and sha256 (digest from the
# GitHub release asset). Bump both together.
SOPS_VERSION=3.13.3
SOPS_SHA256=f362eabc5b17b84894952fc57737eccf26ef8a4321453c165f4b1205b5544123
curl -fsSL -o /tmp/sops.rpm \
  "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-${SOPS_VERSION}-1.x86_64.rpm"
echo "${SOPS_SHA256}  /tmp/sops.rpm" | sha256sum -c -
dnf install -y /tmp/sops.rpm
rm -f /tmp/sops.rpm

### aic8800d80 USB wifi driver (akmods, built in-image)
#
# The whole point of PrOS: on stock Fedora IoT this driver was a
# layered akmod, so every kernel update rebuilt it on the host in
# rpm-ostree's %post sandbox -- and on 2026-12-31 that build
# failed, blocking the update entirely. Building the module here,
# in CI, against the exact kernel the image ships means a driver
# break fails the image build, not the server's update.
#
# Same pattern as BrOS's nct6687d/hid-tmff2: the driver comes
# from the egergo/mine Copr (userland firmware/rules plus the
# akmod source package), akmods builds it for the shipped
# kernel, then the toolchain is dropped. akmods hard-requires
# kernel-devel-matched, which pulls the newest kernel pair from
# updates; build for whatever kernel we end up shipping, and
# purge the previous kernel so the image ships exactly one.
# Scriptlets are disabled on install so akmods does not try to
# build for the running (build host) kernel.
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

akmods --force --kernels "${KERNEL}"

# Fail the build if the module did not actually get built for
# the shipped kernel: akmods exits 0 even when a kmod build
# fails, and a silently wifi-less server image is worse than a
# red CI run. Dump the akmods log on failure so the compile
# error is visible in CI without a local reproduction.
if ! find "/usr/lib/modules/${KERNEL}" -name '*aic8800*.ko*' | grep -q .; then
  echo "aic8800d80 module missing for kernel ${KERNEL}" >&2
  cat /var/cache/akmods/aic8800d80/*-for-"${KERNEL}".failed.log >&2 || true
  exit 1
fi
find "/usr/lib/modules/${KERNEL}" -name '*aic8800*.ko*'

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
