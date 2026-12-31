set dotenv-filename := "pros.env"
set dotenv-load

export image_name := env_var("IMAGE_NAME")
export repo_organization := env_var("REPO_ORGANIZATION")
export image_desc := env_var("IMAGE_DESC")
export image_keywords := env_var("IMAGE_KEYWORDS")
export default_tag := env_var("DEFAULT_TAG")
export base_image := env_var("BASE_IMAGE")

[private]
default:
    @just --list

# Check Justfile syntax
[group('Just')]
check:
    just --unstable --fmt --check -f Justfile

# Build the image
build $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -euox pipefail
    BUILD_ARGS=(--build-arg "BASE_IMAGE=${BASE_IMAGE:-{{ base_image }}}")
    LABELS=()
    if [[ -z "$(git status -s)" ]]; then
        GIT_SHA=$(git rev-parse --short HEAD)
        LABELS+=("org.opencontainers.image.source=https://github.com/{{ repo_organization }}/PrOS/blob/${GIT_SHA}/Containerfile")
        LABELS+=("org.opencontainers.image.url=https://github.com/{{ repo_organization }}/PrOS/tree/${GIT_SHA}")
        LABELS+=("org.opencontainers.image.version={{ default_tag }}.$(date +%Y%m%d)-${GIT_SHA}")
    fi
    LABELS+=("org.opencontainers.image.created=$(date -u +%Y\-%m\-%d\T%H\:%M\:%S\Z)")
    LABELS+=("org.opencontainers.image.description={{ image_desc }}")
    LABELS+=("org.opencontainers.image.title={{ image_name }}")
    LABELS+=("org.opencontainers.image.vendor={{ repo_organization }}")
    for label in "${LABELS[@]}"; do
        BUILD_ARGS+=("--label" "${label}" "--annotation" "${label}")
    done
    podman build "${BUILD_ARGS[@]}" --pull=newer --tag "${target_image}:${tag}" --file Containerfile .

# Rechunk with Chunkah for smaller updates
rechunk $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -xeuo pipefail
    CHUNKAH_CONFIG_FILE="$(mktemp)"
    CHUNKAH_OUTPUT_DIR="$(mktemp -d ./"${target_image}"_chunkah_XXXXXX)"
    trap 'rm -f "${CHUNKAH_CONFIG_FILE}"; rm -rf "${CHUNKAH_OUTPUT_DIR}"' EXIT
    podman inspect "${target_image}:${tag}" > "${CHUNKAH_CONFIG_FILE}"
    podman run --rm \
      --mount=type=image,src="${target_image}:${tag}",target=/chunkah \
      -v "${CHUNKAH_CONFIG_FILE}:/chunkah-config.json:ro,Z" \
      -v "${CHUNKAH_OUTPUT_DIR}:/run/out:Z" \
      quay.io/coreos/chunkah:latest \
      build \
      --verbose \
      --max-layers 256 \
      --prune /sysroot/ \
      --source-date-epoch 946684800 \
      --label ostree.commit- --label ostree.final-diffid- \
      --config /chunkah-config.json \
      --output oci:/run/out/chunked
    CHUNKED_IMAGE="$(podman pull "oci:${CHUNKAH_OUTPUT_DIR}/chunked")"
    podman tag "${CHUNKED_IMAGE}" "${target_image}:${tag}"

# Generate build tags
[group('Utility')]
generate-build-tags $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -eoux pipefail
    DATE=$(date +%Y%m%d)
    BUILD_TAGS=()
    if [[ -z "$(git status -s)" ]]; then
        GIT_SHA=$(git rev-parse --short HEAD)
        BUILD_TAGS+=("${tag}-${GIT_SHA}")
        BUILD_TAGS+=("${tag}-${DATE}-${GIT_SHA}")
        BUILD_TAGS+=("${DATE}-${GIT_SHA}")
    fi
    BUILD_TAGS+=("${DATE}")
    BUILD_TAGS+=("${tag}")
    BUILD_TAGS+=("${tag}-${DATE}")
    echo "${BUILD_TAGS[@]}"

# Tag the built image with all alias tags
[group('Utility')]
tag-images $target_image=image_name $tag=default_tag tags="":
    #!/usr/bin/env bash
    set -eoux pipefail
    IMAGE=$(podman inspect "${target_image}:${tag}" | jq -r .[].Id)
    podman untag "${IMAGE}"
    for t in {{ tags }}; do
        podman tag "${IMAGE}" "${target_image}:${t}"
    done
    podman images

# Print the image name (used by CI)
[group('Utility')]
[private]
image_name:
    @echo "{{ image_name }}"

# Shellcheck all shell scripts
lint:
    #!/usr/bin/env bash
    set -eoux pipefail
    find . -iname "*.sh" -type f -exec shellcheck "{}" ';'
