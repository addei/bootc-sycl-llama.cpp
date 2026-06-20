#!/bin/bash
# build.sh — Build bootc-sycl-llama.cpp container image
# Usage:
#   ./build.sh                                              # Build image (local only)
#   ./build.sh --registry registry.example.com --push      # Build + push to registry
#   ./build.sh --llama-ref b9712                            # Pin a llama.cpp commit/tag

set -euo pipefail

# Source project config if present
[[ -f "${BASH_SOURCE[0]%/*}/.env" ]] && source "${BASH_SOURCE[0]%/*}/.env"

# Defaults (overridden by .env, then by CLI flags)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="${IMAGE_NAME:-bootc-sycl-llama.cpp}"
REGISTRY="${REGISTRY:-}"
PUSH=false
PLATFORM="${PLATFORM:-linux/amd64}"
FEDORA_VERSION="${FEDORA_VERSION:-44}"
LLAMA_CPP_REF="${LLAMA_CPP_REF:-master}"
DATE_TAG=$(date +%Y%m%d)

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --registry HOST     Registry hostname (e.g. registry.internal)
  --push              Push image to registry after build
  --platform PLAT     Target platform (default: linux/amd64; Intel GPUs are x86_64)
  --name NAME         Image name (default: bootc-sycl-llama.cpp)
  --llama-ref REF     llama.cpp git commit/tag to build (default: master)
  --fedora VERSION    Fedora version (default: 44)
  -h, --help          Show this help

Tags applied: DATE_TAG (${DATE_TAG}) and 'latest'

Examples:
  $(basename "$0")                                          # Build image, local only
  $(basename "$0") --registry registry.internal --push     # Build + push
  $(basename "$0") --llama-ref b9712                        # Pin a llama.cpp build
EOF
    exit 0
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --registry) REGISTRY="$2"; shift 2 ;;
        --push) PUSH=true; shift ;;
        --platform) PLATFORM="$2"; shift 2 ;;
        --name) IMAGE_NAME="$2"; shift 2 ;;
        --llama-ref) LLAMA_CPP_REF="$2"; shift 2 ;;
        --fedora) FEDORA_VERSION="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1"; usage ;;
    esac
done

# Determine full image reference
if [[ -n "$REGISTRY" ]]; then
    IMAGE_REF="${REGISTRY}/${IMAGE_NAME}"
else
    IMAGE_REF="localhost/${IMAGE_NAME}"
fi

echo "=== bootc-sycl-llama.cpp build ==="
echo "  Fedora:     ${FEDORA_VERSION}"
echo "  Platform:   ${PLATFORM}"
echo "  llama.cpp:  ${LLAMA_CPP_REF}"
echo "  Image:      ${IMAGE_REF}"
echo "  Tags:       ${DATE_TAG}, latest"
echo "  Push:       ${PUSH}"
echo ""

# Build the image
echo "=== Building image ==="
podman build \
    --platform "${PLATFORM}" \
    --build-arg "FEDORA_VERSION=${FEDORA_VERSION}" \
    --build-arg "LLAMA_CPP_REF=${LLAMA_CPP_REF}" \
    -t "${IMAGE_REF}:${DATE_TAG}" \
    -t "${IMAGE_REF}:latest" \
    "${SCRIPT_DIR}"

echo ""
echo "=== Build complete ==="
echo "  ${IMAGE_REF}:${DATE_TAG}"
echo "  ${IMAGE_REF}:latest"

# Push if requested
if [[ "$PUSH" == true ]]; then
    if [[ -z "$REGISTRY" ]]; then
        echo "ERROR: --push requires --registry"
        exit 1
    fi
    echo ""
    echo "=== Pushing to ${REGISTRY} ==="
    podman push "${IMAGE_REF}:${DATE_TAG}"
    podman push "${IMAGE_REF}:latest"
    echo "  Pushed ${IMAGE_REF}:${DATE_TAG}"
    echo "  Pushed ${IMAGE_REF}:latest"
fi

echo ""
echo "=== Done ==="
