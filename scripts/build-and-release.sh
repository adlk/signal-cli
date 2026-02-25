#!/bin/bash
set -euo pipefail

# Build signal-cli native images for all platforms and publish a GitHub release.
#
# This orchestrator script calls the platform-specific build scripts and then
# creates a GitHub release with all resulting tarballs.
#
# Prerequisites:
#   - gh CLI (brew install gh), authenticated
#   - For macOS builds: see build-native-macos.sh prerequisites
#   - For Linux builds: Docker (see build-native-linux.sh)
#
# Usage:
#   ./scripts/build-and-release.sh [version] [flags]
#   ./scripts/build-and-release.sh v0.13.24
#   ./scripts/build-and-release.sh --skip-linux
#   ./scripts/build-and-release.sh v0.13.24 --skip-linux --skip-macos-x64
#   ./scripts/build-and-release.sh --upload-only
#
# Environment variables:
#   BUILD_DIR    — override the build directory (default: /tmp/signal-cli-native-build)
#   RELEASE_DIR  — override the release assets directory (default: /tmp/signal-cli-release-assets)

# ---------- Resolve source root ----------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---------- Parse arguments ----------

SKIP_LINUX=false
SKIP_MACOS_X64=false
SKIP_MACOS_ARM64=false
UPLOAD_ONLY=false
RAW_VERSION=""

for arg in "$@"; do
  case "$arg" in
    --skip-linux)       SKIP_LINUX=true ;;
    --skip-macos-x64)   SKIP_MACOS_X64=true ;;
    --skip-macos-arm64) SKIP_MACOS_ARM64=true ;;
    --upload-only)      UPLOAD_ONLY=true ;;
    -*)
      echo "ERROR: Unknown flag: $arg"
      echo "Usage: $0 [version] [--skip-linux] [--skip-macos-x64] [--skip-macos-arm64] [--upload-only]"
      exit 1
      ;;
    *)
      if [ -z "$RAW_VERSION" ]; then
        RAW_VERSION="$arg"
      else
        echo "ERROR: Unexpected argument: $arg"
        exit 1
      fi
      ;;
  esac
done

# ---------- Version ----------

if [ -n "$RAW_VERSION" ]; then
  # Strip leading 'v' for build scripts (they expect raw versions)
  VERSION="${RAW_VERSION#v}"
else
  # Extract version from build.gradle.kts
  VERSION=$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "$SOURCE_DIR/build.gradle.kts" | head -1)
  if [ -z "$VERSION" ]; then
    echo "ERROR: Could not extract version from build.gradle.kts"
    exit 1
  fi
  echo "Auto-detected version: $VERSION"
fi

# Tag always uses v-prefix
TAG="v${VERSION}"

# ---------- Directories ----------

BUILD_DIR="${BUILD_DIR:-/tmp/signal-cli-native-build}"
# RELEASE_DIR lives *outside* BUILD_DIR because build-native-macos.sh
# wipes BUILD_DIR at the start of each build.
RELEASE_DIR="${RELEASE_DIR:-/tmp/signal-cli-release-assets}"

# ---------- Detect host architecture ----------

HOST_ARCH=$(uname -m)  # arm64 or x86_64
HOST_OS=$(uname -s)    # Darwin or Linux

# ---------- Banner ----------

echo "======================================"
echo "  signal-cli Build & Release"
echo "======================================"
echo "  Version:          $VERSION"
echo "  Tag:              $TAG"
echo "  Host:             $HOST_OS ($HOST_ARCH)"
echo "  Source:           $SOURCE_DIR"
echo "  Build dir:        $BUILD_DIR"
echo "  Release dir:      $RELEASE_DIR"
echo ""
echo "  Build macOS arm64: $([ "$SKIP_MACOS_ARM64" = true ] && echo "SKIP" || echo "yes")"
echo "  Build macOS x64:   $([ "$SKIP_MACOS_X64" = true ] && echo "SKIP" || echo "yes")"
echo "  Build Linux x64:   $([ "$SKIP_LINUX" = true ] && echo "SKIP" || echo "yes")"
echo "  Upload only:       $([ "$UPLOAD_ONLY" = true ] && echo "YES" || echo "no")"
echo "======================================"
echo ""

# ---------- Preflight checks ----------

if ! command -v gh &>/dev/null; then
  echo "ERROR: gh CLI is not installed."
  echo "       Install it: brew install gh"
  exit 1
fi

if ! gh auth status &>/dev/null; then
  echo "ERROR: gh CLI is not authenticated."
  echo "       Run: gh auth login"
  exit 1
fi

echo "==> GitHub CLI: authenticated"
echo ""

# ---------- Prepare release directory ----------

mkdir -p "$RELEASE_DIR"

# ---------- Build steps ----------

if [ "$UPLOAD_ONLY" = false ]; then

  # --- macOS arm64 ---
  if [ "$SKIP_MACOS_ARM64" = false ]; then
    if [ "$HOST_OS" != "Darwin" ]; then
      echo "WARNING: Skipping macOS arm64 build (not on macOS)"
    elif [ "$HOST_ARCH" != "arm64" ]; then
      echo "WARNING: Skipping macOS arm64 build (not on arm64 Mac)"
    else
      echo "=========================================="
      echo "  Building: macOS arm64"
      echo "=========================================="
      echo ""

      BUILD_DIR="$BUILD_DIR" "$SCRIPT_DIR/build-native-macos.sh" "$VERSION"

      ARTIFACT="$BUILD_DIR/signal-cli-${VERSION}-macOS-arm64-native.tar.gz"
      if [ -f "$ARTIFACT" ]; then
        cp "$ARTIFACT" "$RELEASE_DIR/"
        echo "==> Copied arm64 artifact to release dir"
      else
        echo "ERROR: Expected artifact not found: $ARTIFACT"
        exit 1
      fi
      echo ""
    fi
  fi

  # --- macOS x64 ---
  if [ "$SKIP_MACOS_X64" = false ]; then
    if [ "$HOST_OS" != "Darwin" ]; then
      echo "WARNING: Skipping macOS x64 build (not on macOS)"
    else
      echo "=========================================="
      echo "  Building: macOS x64"
      echo "=========================================="
      echo ""

      if [ "$HOST_ARCH" = "arm64" ]; then
        # Use Rosetta to build x64 on arm64 Mac
        BUILD_DIR="$BUILD_DIR" arch -x86_64 "$SCRIPT_DIR/build-native-macos.sh" "$VERSION"
      else
        BUILD_DIR="$BUILD_DIR" "$SCRIPT_DIR/build-native-macos.sh" "$VERSION"
      fi

      ARTIFACT="$BUILD_DIR/signal-cli-${VERSION}-macOS-x64-native.tar.gz"
      if [ -f "$ARTIFACT" ]; then
        cp "$ARTIFACT" "$RELEASE_DIR/"
        echo "==> Copied x64 artifact to release dir"
      else
        echo "ERROR: Expected artifact not found: $ARTIFACT"
        exit 1
      fi
      echo ""
    fi
  fi

  # --- Linux x64 ---
  if [ "$SKIP_LINUX" = false ]; then
    echo "=========================================="
    echo "  Building: Linux x64 (Docker)"
    echo "=========================================="
    echo ""

    BUILD_DIR="$BUILD_DIR" "$SCRIPT_DIR/build-native-linux.sh" "$VERSION"

    ARTIFACT="$BUILD_DIR/signal-cli-${VERSION}-Linux-x64-native.tar.gz"
    if [ -f "$ARTIFACT" ]; then
      cp "$ARTIFACT" "$RELEASE_DIR/"
      echo "==> Copied Linux x64 artifact to release dir"
    else
      echo "ERROR: Expected artifact not found: $ARTIFACT"
      exit 1
    fi
    echo ""
  fi

fi

# ---------- Verify artifacts ----------

echo "==> Checking release artifacts in $RELEASE_DIR..."
ARTIFACT_COUNT=$(find "$RELEASE_DIR" -name "*.tar.gz" -type f | wc -l | tr -d ' ')

if [ "$ARTIFACT_COUNT" -eq 0 ]; then
  echo "ERROR: No .tar.gz artifacts found in $RELEASE_DIR"
  echo "       Nothing to release. Check build output or use --upload-only with pre-built artifacts."
  exit 1
fi

echo "    Found $ARTIFACT_COUNT artifact(s):"
for f in "$RELEASE_DIR"/*.tar.gz; do
  SIZE=$(du -h "$f" | awk '{print $1}')
  echo "    - $(basename "$f")  ($SIZE)"
done
echo ""

# ---------- Generate release notes ----------

RELEASE_NOTES="## signal-cli ${TAG} — Native Builds

Pre-compiled GraalVM native images for signal-cli ${VERSION}.

### Artifacts

| File | Size |
|------|------|"

for f in "$RELEASE_DIR"/*.tar.gz; do
  FNAME=$(basename "$f")
  SIZE=$(du -h "$f" | awk '{print $1}')
  RELEASE_NOTES="${RELEASE_NOTES}
| \`${FNAME}\` | ${SIZE} |"
done

RELEASE_NOTES="${RELEASE_NOTES}

### Installation

\`\`\`bash
# Extract the tarball
tar xzf signal-cli-${VERSION}-<PLATFORM>-native.tar.gz

# The binary is at ./bin/signal-cli
./bin/signal-cli --version
\`\`\`

### Build Info

- Built from source at tag \`${TAG}\`
- GraalVM native-image ahead-of-time compilation
- No JVM required at runtime
"

# ---------- Create GitHub release ----------

echo "==> Creating GitHub release..."

cd "$SOURCE_DIR"
REPO=$(gh repo view --json nameWithOwner -q '.nameWithOwner')
echo "    Repo: $REPO"
echo "    Tag:  $TAG"
echo ""

# Delete existing release if present (allows re-releases)
echo "==> Deleting existing release for $TAG (if any)..."
gh release delete "$TAG" --repo "$REPO" --yes 2>/dev/null || true

# Also delete the git tag if it exists remotely, so gh release create can recreate it
git tag -d "$TAG" 2>/dev/null || true
git push origin ":refs/tags/$TAG" 2>/dev/null || true

echo "==> Uploading artifacts and creating release..."
gh release create "$TAG" \
  "$RELEASE_DIR"/*.tar.gz \
  --repo "$REPO" \
  --title "signal-cli ${TAG} (native)" \
  --notes "$RELEASE_NOTES"

RELEASE_URL=$(gh release view "$TAG" --repo "$REPO" --json url -q '.url')

echo ""
echo "======================================"
echo "  Release published!"
echo "======================================"
echo "  Tag:     $TAG"
echo "  Repo:    $REPO"
echo "  URL:     $RELEASE_URL"
echo ""
echo "  Artifacts ($ARTIFACT_COUNT):"
for f in "$RELEASE_DIR"/*.tar.gz; do
  SIZE=$(du -h "$f" | awk '{print $1}')
  echo "    - $(basename "$f")  ($SIZE)"
done
echo ""
echo "  Next steps:"
echo "    1. Verify the release: $RELEASE_URL"
echo "    2. Update franz-electron to reference tag $TAG"
echo "    3. Run: pnpm --filter @franz/app build"
echo "======================================"
