#!/bin/bash
set -euo pipefail

# Build signal-cli as a GraalVM native image for Linux x64 using Docker.
#
# This script builds the native binary inside a Docker container (GraalVM on
# Linux) and extracts the resulting tarball to the host filesystem.
#
# Prerequisites:
#   - Docker (docker or podman)
#
# Usage:
#   ./scripts/build-native-linux.sh [version]
#   ./scripts/build-native-linux.sh 0.14.0
#
# Environment variables:
#   BUILD_DIR  — override the output directory (default: /tmp/signal-cli-native-build)

# ---------- Resolve source root ----------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---------- Version ----------

if [ -n "${1:-}" ]; then
  VERSION="$1"
else
  # Extract version from build.gradle.kts: version = "0.14.0-SNAPSHOT"
  VERSION=$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "$REPO_ROOT/build.gradle.kts" | head -1)
  if [ -z "$VERSION" ]; then
    echo "ERROR: Could not extract version from build.gradle.kts"
    exit 1
  fi
  echo "Auto-detected version: $VERSION"
fi

# ---------- Build directory ----------

BUILD_DIR="${BUILD_DIR:-/tmp/signal-cli-native-build}"
OUTPUT_DIR="$BUILD_DIR/docker-output"

echo "======================================"
echo "  signal-cli Native Image Builder"
echo "  (Linux x64 via Docker)"
echo "======================================"
echo "  Version:    $VERSION"
echo "  Source:     $REPO_ROOT"
echo "  Build dir:  $BUILD_DIR"
echo "======================================"
echo ""

# ---------- Preflight checks ----------

if ! command -v docker &>/dev/null; then
  echo "ERROR: Docker is not installed or not in PATH."
  echo "       Install Docker: https://docs.docker.com/get-docker/"
  exit 1
fi

# ---------- Prepare source tarball ----------
# We tar the source first and use ADD in the Dockerfile to avoid
# Docker COPY file corruption issues on Apple Silicon.

echo "==> Creating source tarball for Docker context..."
mkdir -p "$OUTPUT_DIR"

SOURCE_TAR="$REPO_ROOT/source.tar.gz"
tar czf "$SOURCE_TAR" \
  --exclude='.git' \
  --exclude='build' \
  --exclude='.gradle' \
  --exclude='client/target' \
  --exclude='source.tar.gz' \
  -C "$REPO_ROOT" .

echo "    Source tarball: $(du -h "$SOURCE_TAR" | awk '{print $1}')"

cleanup_source_tar() {
  rm -f "$SOURCE_TAR"
}
trap cleanup_source_tar EXIT

# ---------- Build Docker image ----------

echo "==> Building Docker image (this will take a while)..."

docker build \
  -f "$REPO_ROOT/Dockerfile.native-build" \
  --platform linux/amd64 \
  --build-arg "VERSION=$VERSION" \
  -t signal-cli-native-build \
  "$REPO_ROOT"

# ---------- Extract tarball ----------

echo "==> Extracting tarball from container..."
docker run --rm --platform linux/amd64 -v "$OUTPUT_DIR:/output" signal-cli-native-build

if [ ! -f "$OUTPUT_DIR/signal-cli-native.tar.gz" ]; then
  echo "ERROR: Tarball not found in $OUTPUT_DIR"
  exit 1
fi

# ---------- Rename to final location ----------

FINAL_TARBALL="$BUILD_DIR/signal-cli-${VERSION}-Linux-x64-native.tar.gz"
mv "$OUTPUT_DIR/signal-cli-native.tar.gz" "$FINAL_TARBALL"

# Clean up temporary output dir
rmdir "$OUTPUT_DIR" 2>/dev/null || true

echo ""
echo "======================================"
echo "  Build complete!"
echo "======================================"
echo "  Package: $FINAL_TARBALL"
echo "  Size:    $(du -h "$FINAL_TARBALL" | awk '{print $1}')"
echo ""
echo "  Tarball contents:"
tar tzf "$FINAL_TARBALL"
echo "======================================"
