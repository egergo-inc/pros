# PrOS

A Fedora IoT [bootc](https://docs.fedoraproject.org/en-US/bootc/)
image for a home server, derived from
[BrOS](https://github.com/egergo/bros) (the desktop image) with
everything desktop-shaped removed and the server package set
baked in.

Images: `ghcr.io/egergo-inc/pros:44` and `ghcr.io/egergo-inc/pros:45`
Bases: `quay.io/fedora/fedora-iot:44` / `:45` (CI matrix, like BrOS)

## Why

The server previously ran stock Fedora IoT with layered
packages. The painful one was the `aic8800d80` USB wifi driver:
a layered akmod rebuilds on the host during every kernel
update, inside rpm-ostree's scriptlet sandbox, and when that
build breaks the whole OS update is blocked. In PrOS the
module is built in CI against the exact kernel the image
ships, so a driver break fails the image build — visibly, in
CI — instead of the server's update at 2 a.m.

The same applies to the rest of the layered set: what the
server needs is in the image, versioned with it, and updates
are atomic image swaps with rollback.

## What's in the image

On top of Fedora IoT 44/45:

- `aic8800d80` wifi driver, built in-image via akmods from
  the `egergo/mine` Copr (build fails if the module is
  missing for the shipped kernel)
- `docker-compose` (compose provider for rootless Podman),
  `distrobox`, `toolbox`, rootless `podman.socket` enabled
  for users, `DOCKER_HOST` pointing at it
- Cockpit (`cockpit-system`, `-podman`, `-networkmanager`,
  `-storaged`, `-selinux`), socket-activated
- `wireguard-tools`, `nfs-utils`, `bindfs`
- `tailscale` (Fedora package, `tailscaled` enabled; join
  once with `sudo tailscale up`), `age`, and `sops`
  (official upstream RPM, pinned by version + sha256 —
  Fedora does not package it)
- `libva-intel-media-driver` (QuickSync), `restic`, `rsync`,
  `smartmontools`, `tcpdump`, `strace`, `ncdu`, `zsh`
- Automatic updates staged, never auto-applied
  (`AutomaticUpdatePolicy=stage` + the automatic timer)

Not in the image, on purpose: host configuration, secrets,
service definitions, and agent binaries. Those are deployed
onto the machine, not baked into its OS.

## Build

```sh
just build        # podman build, tags pros:44 (local default)
just rechunk      # chunkah rechunk for smaller updates
just lint         # shellcheck
```

CI builds both Fedora legs on push/PR, and on a schedule
when a Fedora IoT base image digest moves. Pushes to `main`
publish `ghcr.io/egergo-inc/pros:44` and `:45` with date/sha
alias tags; PR builds never push. Changes land via PR.

Images pushed from `main` are cosign-signed. The private key
is the `SIGNING_SECRET` secret of the `signing` GitHub
environment, which is restricted to the `main` branch in repo
settings, so no PR or branch build can access it; PR builds
run the separate unsigned job and never push. The image
carries a containers policy (`system_files/etc/containers/`)
requiring a valid signature for `ghcr.io/egergo-inc/pros`
against the public key in
`system_files/etc/pki/containers/ghcr.io-egergo-inc-pros.pub`.

## Switching a machine to PrOS

On an existing Fedora IoT / bootc system:

```sh
sudo bootc switch ghcr.io/egergo-inc/pros:44
sudo systemctl reboot
```

`/etc` and `/var` carry over; layered packages do not (that
is the point — check `rpm-ostree status` for layered packages
you still need and add them to `build_files/build.sh`
instead). Rollback is `sudo bootc rollback` + reboot, or
pick the previous deployment in the boot menu.

Before switching a machine that depends on the wifi driver,
make sure you have a way back in if networking does not come
up: console access, or ethernet. Greenboot health checks
from the IoT base still apply.
