# PrOS: Fedora IoT bootc image for a home server.
# Build scripts are bind-mounted from a scratch stage so they are
# not copied into the final image.
ARG BASE_IMAGE=quay.io/fedora/fedora-iot:44

FROM scratch AS ctx
COPY build_files /
COPY system_files /system_files

FROM ${BASE_IMAGE}

# Full image version (tag.date-sha), stamped into os-release
# by build.sh so grub entries distinguish deployments.
ARG IMAGE_VERSION=

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=secret,id=mok_key,required=false \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    IMAGE_VERSION="${IMAGE_VERSION}" /ctx/build.sh

RUN bootc container lint
