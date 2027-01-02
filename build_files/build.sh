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
    acl \
    age \
    bind-utils \
    bindfs \
    cockpit-networkmanager \
    cockpit-podman \
    cockpit-selinux \
    cockpit-storaged \
    cockpit-system \
    cockpit-ws \
    distrobox \
    docker-compose \
    git \
    libva-intel-media-driver \
    ncdu \
    nmap-ncat \
    nfs-utils \
    restic \
    rsync \
    smartmontools \
    strace \
    systemd-container \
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

# The tailnet firewalld zone (system_files/etc/firewalld/zones/
# tailnet.xml, copied to / at the top of this script, same file
# BrOS ships) binds tailscale0 to a DROP zone: enabling
# tailscaled must not make every listening service reachable
# from the whole tailnet. Services that should be reachable
# over the tailnet get an explicit rule in that zone.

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

### MOK signing for the aic8800d80 module (Secure Boot)
#
# The module is out-of-tree, so it carries no Fedora signature
# and the kernel refuses to load it with Secure Boot enabled --
# and potato's only network is this wifi. Sign it with a PrOS
# Machine Owner Key: the public cert ships in the image at
# /etc/pki/akmods/certs/public_key.der (enrolled once per
# machine with mokutil --import, confirmed in MokManager), and
# akmods signs with the matching private key when it is
# provided as a build secret. The private key must never be
# committed or baked into the image: CI passes it from the
# `signing` environment secret MOK_PRIVATE_KEY (main only,
# same boundary as SIGNING_SECRET); local/PR builds without
# the secret produce an unsigned module and say so loudly.
if [[ -f /run/secrets/mok_key ]]; then
  # akmods builds as the unprivileged akmods user, so the key must be
# group-readable by akmods; 0600 root makes sign-file fail with
# Permission denied (first main build after #26).
install -D -o root -g akmods -m 0640 /run/secrets/mok_key /etc/pki/akmods/private/private_key.priv
chgrp akmods /etc/pki/akmods/private && chmod 0750 /etc/pki/akmods/private
  echo "MOK private key provided; akmods will sign the module"
else
  echo "WARNING: no MOK private key secret; aic8800d80 module will be UNSIGNED and will not load under Secure Boot" >&2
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

# If we signed, prove it: a silently unsigned module is a
# wifi-less server the first time Secure Boot is enabled.
if [[ -f /run/secrets/mok_key ]]; then
  SIGNER="$(find "/usr/lib/modules/${KERNEL}" -name '*aic8800*.ko*' -exec modinfo -F signer {} \; | head -1)"
  if [[ -z "${SIGNER}" ]]; then
    echo "aic8800d80 module is unsigned despite MOK key being provided" >&2
    exit 1
  fi
  echo "aic8800d80 module signed by: ${SIGNER}"
  # The private key must not survive into the image.
  rm -f /etc/pki/akmods/private/private_key.priv
fi

dnf remove -y "kernel-devel-${KERNEL}" gcc make
dnf clean all

# Brand the image in os-release, like BrOS does for Kinoite.
# Fedora IoT's os-release names the product "Fedora Linux" with
# an IoT variant; replace both, then verify the replacement
# actually happened instead of silently shipping a Fedora-
# branded image if upstream renames things.
sed -i 's/Fedora Linux/PrOS/g; s/IoT Edition/PrOS/g; s/Fedora IoT/PrOS/g' /usr/lib/os-release
grep -q 'PrOS' /usr/lib/os-release
# IoT's os-release VERSION is the bare Fedora release, unlike
# Kinoite's date-stamped one, so grub entries for successive
# PrOS deployments are indistinguishable. Stamp the full
# image version (tag.date-sha) when the build provides it.
if [[ -n "${IMAGE_VERSION:-}" ]]; then
    sed -i "s/^VERSION=.*/VERSION=\"${IMAGE_VERSION} (PrOS)\"/" /usr/lib/os-release
    sed -i "s/^PRETTY_NAME=.*/PRETTY_NAME=\"PrOS ${IMAGE_VERSION} (PrOS)\"/" /usr/lib/os-release
    grep -q "${IMAGE_VERSION}" /usr/lib/os-release
fi

### /usr/local symlink (ostree layout, diverging from IoT base)
#
# Fedora IoT follows bootc guidance: /usr/local is a real
# directory in the deployment, writable at build time and
# immutable at runtime. Kinoite/BrOS keep the legacy ostree
# layout: /usr/local -> ../var/usrlocal, so runtime-installed
# binaries persist in /var and are reachable on PATH.
# bootc-filesystem(7) allows the symlink for images not
# intended to be derived from; PrOS is a leaf image, and
# deployment binaries (musecutor) live in /var/usrlocal/bin.
# Without this, switching potato to PrOS 45 left the executor
# unit pointing at a nonexistent /usr/local/bin path
# (2027-01-01). Fail the build if a package ever ships real
# content in /usr/local, instead of silently discarding it.
if [ -n "$(find /usr/local -type f -print -quit)" ]; then
    echo "error: /usr/local contains files; refusing to replace it with a symlink" >&2
    find /usr/local -type f >&2
    exit 1
fi
# shellcheck disable=SC2114 # deleting the empty skeleton is the point; guard above
rm -rf /usr/local
ln -s ../var/usrlocal /usr/local

### Regenerate the initramfs

# Nothing else in this build guarantees a fresh initramfs: there is
# no dracut step in the Containerfile or the workflow, so generation
# otherwise happens only as a side effect of installing a different
# kernel than the base image's -- and when the updates kernel and
# the base kernel coincide, the base image's pre-generated initramfs
# is carried through untouched, with the base image's configuration.
# That silently defeated image-level early-boot configuration on
# BrOS (the plymouth theme of BrOS PR #20: the deployed initramfs
# still selected the base default, verified with lsinitrd
# 2026-11-01). Regenerate explicitly, for the one kernel the image
# ships (${KERNEL}, determined and purged down to a single kernel
# in the akmods block above), after every other change to the image
# contents has landed. set -e makes a dracut failure fail the build.
#
# The arguments mirror the ones recorded in Fedora's own working
# initramfs (read with lsinitrd): --reproducible --no-hostonly
# --add 'ostree'. The --add is load-bearing, not decoration: the
# ostree dracut module is opt-in -- the check() in
# /usr/lib/dracut/modules.d/50ostree/module-setup.sh returns 255
# ("never include by default") when systemd and
# /usr/lib/ostree/ostree-prepare-root are present, so a bare
# "dracut -vf" produces an initramfs with no ostree-prepare-root,
# which cannot assemble the deployment root and drops to the
# emergency console -- exactly what a BrOS image did in
# 2026-11 (BrOS PR #22, reverted by PR #23). The kernel itself
# stays the Fedora-signed one; in the shim/GRUB boot flow the
# initramfs is not a signed object (only a UKI bundles it under a
# signature), so regenerating it has no Secure Boot interaction.
#
# tpm2-tss is added explicitly for TPM2-sealed LUKS unlock
# (systemd-cryptsetup in the initramfs talking to /dev/tpmrm0).
# The module ships in the base image (73tpm2-tss, from the
# tpm2-tss package) but, like ostree, is not guaranteed to be
# pulled in by default; without it a TPM-sealed root volume
# cannot unlock unattended and boot stops at a passphrase
# prompt. Verified after generation below: fail the build if
# the TPM2 libraries did not make it into the initramfs.
#
# zstd alignment: the partial dnf transactions above can leave
# the zstd binary and libzstd at different versions in the IoT
# base, which dracut's default zstd compression then refuses
# ("incorrect library version", seen on the first PrOS builds
# 2026-12-31, worked around then with gzip). Align the pair and
# keep the default compression; no `|| true` -- if alignment
# fails, the build should fail here, loudly, not ship a
# differently-compressed initramfs by accident.
dnf upgrade -y zstd libzstd
dracut --reproducible --no-hostonly --add 'ostree tpm2-tss' -vf "/usr/lib/modules/${KERNEL}/initramfs.img" "${KERNEL}"
# Dump to a file first: with pipefail, grep -q closing the pipe
# early SIGPIPEs lsinitrd and the pipeline reports failure even
# when the pattern matched.
lsinitrd "/usr/lib/modules/${KERNEL}/initramfs.img" > /tmp/initramfs-contents.txt
if ! grep -qE 'libtss2|tpm2' /tmp/initramfs-contents.txt; then
  echo "initramfs has no tpm2 support; TPM-sealed LUKS unlock would fail" >&2
  exit 1
fi

# Remove build-state files that differ on every build and would
# invalidate layers containing them.
rm -fv /var/lib/dnf/repos/*/countme
rm -fv /usr/lib/sysimage/libdnf5/transaction_history.sqlite*
