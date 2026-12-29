#!/bin/bash
# Builds the TinyASR static library for iOS (arm64) into Vendor/tinyasr/libtinyasr.a.
# The vendored header Sayboard/TinyASR/tinyasr.h comes from the same pinned commit.
# Run before xcodegen/xcodebuild; CI does this in .github/workflows/build-ipa.yml.

set -euxo pipefail

# Rust may not be preinstalled on the runner image; install it if missing.
export PATH="${HOME}/.cargo/bin:${PATH}"
if ! command -v cargo >/dev/null 2>&1 || ! command -v rustup >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
  export PATH="${HOME}/.cargo/bin:${PATH}"
fi
rustc --version
cargo --version

TINYASR_COMMIT="8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEST_DIR="${ROOT_DIR}/Vendor/tinyasr"
WORK_DIR="$(mktemp -d /tmp/tinyasr-build-XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

if [ -f "${DEST_DIR}/libtinyasr.a" ] && [ "${FORCE:-}" != "1" ]; then
  echo "libtinyasr.a already exists at ${DEST_DIR} (FORCE=1 to rebuild)"
  exit 0
fi

# The upstream repo is ~2 GB of model files; take only the library sources.
git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git "${WORK_DIR}/tinyasr"
cd "${WORK_DIR}/tinyasr"
git sparse-checkout init --cone
git sparse-checkout set src include
git checkout "${TINYASR_COMMIT}"

# Keep the vendored header in sync with the library being linked.
cp include/tinyasr.h "${ROOT_DIR}/Sayboard/TinyASR/tinyasr.h"

rustup target add aarch64-apple-ios
# Deployment target must match project.yml (iOS 17) or the linker warns/errors.
export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --release --features c-api --target aarch64-apple-ios

mkdir -p "${DEST_DIR}"
cp "target/aarch64-apple-ios/release/libtinyasr.a" "${DEST_DIR}/libtinyasr.a"
echo "Done. Static library at: ${DEST_DIR}/libtinyasr.a"
