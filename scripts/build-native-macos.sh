#!/bin/bash
set -euo pipefail

# Build signal-cli as a GraalVM native image on macOS from the local source tree.
#
# This script copies the source to a temporary build directory (to avoid polluting
# the working tree) and produces a native binary packaged as a tarball.
#
# Prerequisites:
#   - GraalVM JDK 25+ (brew install --cask graalvm-jdk)
#   - Rust toolchain (curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh)
#   - CMake (brew install cmake)
#   - protobuf (brew install protobuf)
#
# Usage:
#   ./scripts/build-native-macos.sh [version]
#   ./scripts/build-native-macos.sh 0.14.0
#
# Environment variables:
#   BUILD_DIR  — override the build directory (default: /tmp/signal-cli-native-build)

# ---------- Resolve source root ----------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---------- Version ----------

if [ -n "${1:-}" ]; then
  VERSION="$1"
else
  # Extract version from build.gradle.kts: version = "0.14.0-SNAPSHOT"
  VERSION=$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "$SOURCE_DIR/build.gradle.kts" | head -1)
  if [ -z "$VERSION" ]; then
    echo "ERROR: Could not extract version from build.gradle.kts"
    exit 1
  fi
  echo "Auto-detected version: $VERSION"
fi

# ---------- Architecture ----------

ARCH=$(uname -m) # arm64 or x86_64
ARCH_LABEL="arm64"
[ "$ARCH" = "x86_64" ] && ARCH_LABEL="x64"

# ---------- Build directory ----------

BUILD_DIR="${BUILD_DIR:-/tmp/signal-cli-native-build}"

echo "======================================"
echo "  signal-cli Native Image Builder"
echo "======================================"
echo "  Version:    $VERSION"
echo "  Arch:       $ARCH ($ARCH_LABEL)"
echo "  Source:     $SOURCE_DIR"
echo "  Build dir:  $BUILD_DIR"
echo "======================================"
echo ""

# ---------- Preflight checks ----------

if [ "$(uname -s)" != "Darwin" ]; then
  echo "ERROR: This script is designed for macOS only."
  exit 1
fi

check_command() {
  if ! command -v "$1" &>/dev/null; then
    echo "ERROR: $1 is not installed. $2"
    exit 1
  fi
}

check_command java "Install GraalVM: brew install --cask graalvm-jdk"
check_command native-image "Install GraalVM with native-image support"
check_command rsync "rsync should be pre-installed on macOS"

if [ "$ARCH" = "arm64" ]; then
  check_command cargo "Install Rust: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
  check_command cmake "Install CMake: brew install cmake"
fi

# Verify GraalVM
JAVA_VERSION=$(java --version 2>&1 | head -1)
NATIVE_IMAGE_VERSION=$(native-image --version 2>&1 | head -1)
echo "Java:         $JAVA_VERSION"
echo "native-image: $NATIVE_IMAGE_VERSION"
echo ""

# ---------- Copy source to build directory ----------

echo "==> Preparing build directory..."
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/signal-cli"

rsync -a \
  --exclude='.git/' \
  --exclude='build/' \
  --exclude='.gradle/' \
  "$SOURCE_DIR/" "$BUILD_DIR/signal-cli/"

echo "    Copied source to $BUILD_DIR/signal-cli"

# ---------- Step 1: Build signal-cli installDist ----------

echo "==> Building signal-cli installDist..."
cd "$BUILD_DIR/signal-cli"
./gradlew installDist --no-daemon

# ---------- Step 2: Build libsignal JNI (arm64 only) ----------

if [ "$ARCH" = "arm64" ]; then
  echo "==> arm64 detected — building libsignal JNI from source..."

  # Determine libsignal version from the resolved jar
  LIBSIGNAL_JAR=$(ls build/install/signal-cli/lib/libsignal-client-*.jar 2>/dev/null | head -1)
  if [ -z "$LIBSIGNAL_JAR" ]; then
    echo "ERROR: Could not find libsignal-client jar in build output"
    ls build/install/signal-cli/lib/ | grep -i signal || true
    exit 1
  fi

  LIBSIGNAL_VERSION=$(basename "$LIBSIGNAL_JAR" | sed 's/libsignal-client-//; s/\.jar//')
  echo "    libsignal-client version: $LIBSIGNAL_VERSION"

  # Clone libsignal
  echo "==> Cloning libsignal v$LIBSIGNAL_VERSION..."
  git clone --depth 1 --branch "v$LIBSIGNAL_VERSION" \
    https://github.com/signalapp/libsignal.git "$BUILD_DIR/libsignal" || \
  git clone --depth 1 --branch "$LIBSIGNAL_VERSION" \
    https://github.com/signalapp/libsignal.git "$BUILD_DIR/libsignal"

  # Install the Rust toolchain specified by libsignal
  cd "$BUILD_DIR/libsignal"
  echo "==> Installing Rust toolchain for libsignal..."
  rustup show active-toolchain
  rustup target add aarch64-apple-darwin

  # Build JNI library
  echo "==> Compiling libsignal JNI for aarch64..."
  if [ -f java/build_jni.sh ]; then
    cd java
    export CARGO_BUILD_TARGET=aarch64-apple-darwin
    bash build_jni.sh desktop || {
      echo "WARN: build_jni.sh failed, trying direct cargo build..."
      cd "$BUILD_DIR/libsignal"
      cargo build -p libsignal-jni --release --target aarch64-apple-darwin
    }
    cd "$BUILD_DIR/libsignal"
  else
    cargo build -p libsignal-jni --release --target aarch64-apple-darwin
  fi

  # Find the built dylib
  ARM64_DYLIB=""
  for candidate in \
    "java/client/src/main/resources/libsignal_jni_aarch64.dylib" \
    "target/aarch64-apple-darwin/release/libsignal_jni.dylib"; do
    if [ -f "$candidate" ]; then
      ARM64_DYLIB="$candidate"
      break
    fi
  done

  if [ -z "$ARM64_DYLIB" ]; then
    echo "ERROR: Could not find built libsignal_jni dylib"
    find . -name "*.dylib" | head -20
    exit 1
  fi

  echo "    Built: $ARM64_DYLIB"
  file "$ARM64_DYLIB"

  # Patch the libsignal-client jar
  echo "==> Patching libsignal-client jar with arm64 dylib..."
  cd "$BUILD_DIR/signal-cli"

  for name in libsignal_jni_amd64.dylib libsignal_jni.dylib; do
    zip -d "$LIBSIGNAL_JAR" "$name" 2>/dev/null && echo "    Removed $name" || true
  done

  cp "$BUILD_DIR/libsignal/$ARM64_DYLIB" /tmp/libsignal_jni_aarch64.dylib
  (cd /tmp && jar uf "$BUILD_DIR/signal-cli/$LIBSIGNAL_JAR" libsignal_jni_aarch64.dylib)
  echo "    Added libsignal_jni_aarch64.dylib to jar"
else
  echo "==> x86_64 detected — using bundled libsignal JNI dylib"
  # Verify the x86_64 dylib is present
  cd "$BUILD_DIR/signal-cli"
  LIBSIGNAL_JAR=$(ls build/install/signal-cli/lib/libsignal-client-*.jar | head -1)
  echo "    Checking jar: $LIBSIGNAL_JAR"
  jar tf "$LIBSIGNAL_JAR" | grep -iE "signal_jni|libsignal_jni" || echo "    WARNING: no native libs found in jar"
fi

# ---------- Step 3: Patch GraalVM resource config for macOS ----------

echo "==> Patching GraalVM resource config for macOS dylibs..."
cd "$BUILD_DIR/signal-cli"

METADATA_PATH="src/main/resources/META-INF/native-image/org.asamk/signal-cli/reachability-metadata.json"

if [ ! -f "$METADATA_PATH" ]; then
  echo "  WARNING: $METADATA_PATH not found — skipping resource patch"
else
  python3 << 'PYEOF'
import json, sys

metadata_path = "src/main/resources/META-INF/native-image/org.asamk/signal-cli/reachability-metadata.json"

with open(metadata_path) as f:
    config = json.load(f)

# macOS-specific dylib resource patterns that may be missing
macos_patterns = [
    {"glob": "libsignal_jni_aarch64.dylib"},
    {"glob": "libsignal_jni_amd64.dylib"},
    {"glob": "libsignal_jni.dylib"},
    {"glob": "**/libsqlitejdbc.dylib"},
    {"glob": "org/sqlite/native/Mac/aarch64/libsqlitejdbc.dylib"},
    {"glob": "org/sqlite/native/Mac/x86_64/libsqlitejdbc.dylib"},
    {"glob": "**/libjffi-1.2.dylib"},
]

resources = config.get("resources", [])
existing_globs = set()
for entry in resources:
    if "glob" in entry:
        existing_globs.add(entry["glob"])

added = 0
for p in macos_patterns:
    if p["glob"] not in existing_globs:
        resources.append(p)
        added += 1
        print(f"  Added: {p['glob']}")

if added == 0:
    print("  All macOS patterns already present")
else:
    config["resources"] = resources
    with open(metadata_path, "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    print(f"  Patched {metadata_path}: added {added} patterns")
PYEOF
fi

# Also create/patch the legacy graalvm-config-dir/resource-config.json
# in case the build tooling references it
mkdir -p graalvm-config-dir
if [ ! -f graalvm-config-dir/resource-config.json ]; then
  cat > graalvm-config-dir/resource-config.json << 'RCEOF'
{
  "resources": {
    "includes": []
  }
}
RCEOF
fi

python3 << 'PYEOF'
import json, sys

config_path = "graalvm-config-dir/resource-config.json"

with open(config_path) as f:
    config = json.load(f)

macos_patterns = [
    {"pattern": "\\Qlibsignal_jni_aarch64.dylib\\E"},
    {"pattern": "\\Qlibsignal_jni_amd64.dylib\\E"},
    {"pattern": "\\Qlibsignal_jni.dylib\\E"},
    {"pattern": "\\Qlibsqlitejdbc.dylib\\E"},
    {"pattern": "\\Qlibjffi-1.2.dylib\\E"},
]

resources = config.get("resources", {})
includes = resources.get("includes", [])
existing_patterns = {entry.get("pattern") for entry in includes}

added = 0
for p in macos_patterns:
    if p["pattern"] not in existing_patterns:
        includes.append(p)
        added += 1
        print(f"  Added: {p['pattern']}")

if added == 0:
    print("  All macOS patterns already present (legacy config)")
else:
    resources["includes"] = includes
    config["resources"] = resources
    with open(config_path, "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    print(f"  Patched {config_path}: added {added} patterns")
PYEOF

# ---------- Step 4: Build native image ----------

echo "==> Building GraalVM native image..."
cd "$BUILD_DIR/signal-cli"

./gradlew nativeCompile --no-daemon --info 2>&1 | tee "$BUILD_DIR/native-compile.log"

BINARY="build/native/nativeCompile/signal-cli"
if [ ! -f "$BINARY" ]; then
  echo "ERROR: Native image build failed — binary not found"
  echo "Check build log: $BUILD_DIR/native-compile.log"
  exit 1
fi

echo ""
echo "=== Build successful ==="
file "$BINARY"
ls -lh "$BINARY"

# ---------- Step 5: Package ----------

echo "==> Packaging..."
STAGING_DIR="$BUILD_DIR/staging"
mkdir -p "$STAGING_DIR/bin"

cp "$BINARY" "$STAGING_DIR/bin/signal-cli"

# Copy any companion dylibs from the native compile output
find build/native/nativeCompile/ -name "*.dylib" -exec cp {} "$STAGING_DIR/bin/" \; 2>/dev/null || true

cat > "$STAGING_DIR/BUILD_INFO.json" << EOF
{
  "signal_cli_version": "$VERSION",
  "platform": "darwin",
  "arch": "$ARCH_LABEL",
  "build_type": "graalvm-native",
  "graalvm_version": "$NATIVE_IMAGE_VERSION",
  "build_date": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "host_arch": "$ARCH"
}
EOF

TARBALL="$BUILD_DIR/signal-cli-${VERSION}-macOS-${ARCH_LABEL}-native.tar.gz"
tar czf "$TARBALL" -C "$STAGING_DIR" .

echo ""
echo "======================================"
echo "  Build complete!"
echo "======================================"
echo "  Binary:  $STAGING_DIR/bin/signal-cli"
echo "  Package: $TARBALL"
echo "  Size:    $(du -h "$TARBALL" | awk '{print $1}')"
echo ""
echo "  Tarball contents:"
tar tzf "$TARBALL"
echo ""
echo "  Smoke test:"
echo "    $STAGING_DIR/bin/signal-cli --version"
echo "======================================"
