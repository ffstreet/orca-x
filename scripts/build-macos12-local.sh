#!/usr/bin/env bash
# Build Orca for macOS 12 (Monterey) x64 on a local Mac, verify the 12.0 floor and
# the shipped architectures, then publish the artifacts to the ffstreet/orca-x release repository.
#
# Usage:
#   bash scripts/build-macos12-local.sh [--skip-install] [--no-publish] [--tag 1.4.214-x1] [--workdir DIR]
#
# Requirements: macOS host, Node 24, pnpm 12.18.0, git, Xcode 16 (Swift 6 tools for
# native/computer-use-macos), Rust toolchain, and gh CLI + GH_TOKEN for publishing.
# Mirrors .github/workflows/build-macos12-x.yml step by step.
#
# Note on the build host: the packaged native helpers are produced per host
# architecture (native/provider-exec and friends land in <platform>-<arch> dirs),
# so building the x64 target on an Apple Silicon Mac can ship arm64-only helpers.
# The architecture gate below refuses to publish such a build.
set -euo pipefail

REPO_SLUG="${ORCA_SRC_REPO:-ffstreet/orca}"
BRANCH="${ORCA_SRC_BRANCH:-main-x}"
RELEASE_REPO="${ORCA_RELEASE_REPO:-ffstreet/orca-x}"
VERSION="${ORCA_LOCAL_BUILD_VERSION:-1.4.214-x1}"
TAG="${ORCA_RELEASE_TAG:-$VERSION}"
WORKDIR="${ORCA_WORKDIR:-$HOME/orca-macos12-build}"
SKIP_INSTALL=0
PUBLISH=1

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-install) SKIP_INSTALL=1 ;;
    --no-publish) PUBLISH=0 ;;
    --workdir) WORKDIR="$2"; shift ;;
    --tag) TAG="$2"; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '\n==> %s\n' "$*"; }

log "Preflight"
if [ "$(uname -s)" != "Darwin" ]; then
  echo "this script must run on macOS" >&2
  exit 1
fi
echo "host: macOS $(sw_vers -productVersion) ($(uname -m))"
command -v node >/dev/null 2>&1 || { echo "node missing" >&2; exit 1; }
echo "node: $(node -v)"
node_major="$(node -p 'process.versions.node.split(".")[0]')"
if [ "$node_major" -lt 24 ]; then
  echo "WARN: CI uses Node 24, this machine has $node_major" >&2
fi
command -v pnpm >/dev/null 2>&1 || npm install --global pnpm@12.18.0
echo "pnpm: $(pnpm --version)"
command -v git >/dev/null 2>&1 || { echo "git missing" >&2; exit 1; }
if xcode-select -p >/dev/null 2>&1; then
  echo "xcode: $(xcodebuild -version | head -1)"
  # Xcode 16 / Swift 6 cannot be installed on macOS 12 (Monterey caps at Xcode 14.2); such a host
  # builds every helper except the computer-use one, which the app gates to macOS 13+ anyway.
  case "$(swift --version 2>&1)" in
    *"Swift version 6"*) ;;
    *) echo "note: Swift < 6 here, build:native will skip the macOS 13+ computer-use helper" ;;
  esac
else
  echo "WARN: no Xcode selected; the Swift helpers will fail to build" >&2
fi
command -v cargo >/dev/null 2>&1 || echo "WARN: cargo missing; Rust native helpers may not build" >&2

log "Checkout $REPO_SLUG @ $BRANCH -> $WORKDIR"
mkdir -p "$WORKDIR"
if [ -d "$WORKDIR/.git" ]; then
  git -C "$WORKDIR" fetch --depth 1 origin "$BRANCH"
  git -C "$WORKDIR" checkout -B "$BRANCH" FETCH_HEAD
else
  git clone --depth 1 --branch "$BRANCH" "https://github.com/$REPO_SLUG.git" "$WORKDIR"
fi
cd "$WORKDIR"
SHA="$(git rev-parse HEAD)"
echo "HEAD=$SHA"

if [ "$SKIP_INSTALL" -eq 0 ]; then
  log "Install root dependencies"
  echo 'dangerouslyAllowAllBuilds=true' >> .npmrc
  pnpm install --no-frozen-lockfile
  pnpm rebuild electron || true

  log "Install mobile/ dependencies (separate pnpm workspace, excluded from the root one)"
  ( cd mobile && pnpm install --frozen-lockfile )
fi

log "Build desktop assets"
pnpm run build:desktop:assets

log "Build native helpers"
pnpm run build:native

log "Ensure Electron runtime"
pnpm run ensure:electron-runtime

log "Package macOS app (x64, deployment target 12.0)"
# ORCA_MAC_ARCHS=x64 keeps electron-builder from also packaging darwin/arm64:
# on an Intel host those native variants are not installed and the build aborts.
NODE_ENV=production \
CSC_IDENTITY_AUTO_DISCOVERY=false \
MACOS_DEPLOYMENT_TARGET=12.0 \
MACOSX_DEPLOYMENT_TARGET=12.0 \
ORCA_BUILD_COMMIT="$SHA" \
ORCA_LOCAL_BUILD_VERSION="$VERSION" \
ORCA_MAC_ARCHS=x64 \
  pnpm exec electron-builder --config config/electron-builder.config.cjs --mac --x64 --publish never

log "Verify macOS 12 floor"
# electron-builder writes the packaged bundle under dist/mac*/, not out/.
app="$(ls -d dist/mac*/Orca.app 2>/dev/null | head -1 || true)"
if [ -z "$app" ]; then
  echo "no packaged app bundle found under dist/" >&2
  ls -la dist >&2 || true
  exit 1
fi
echo "app=$app"
floor="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")"
echo "LSMinimumSystemVersion=$floor"
if [ "$floor" != "12.0" ]; then
  echo "unexpected macOS floor: $floor (expected 12.0)" >&2
  exit 1
fi
for b in "$app/Contents/MacOS"/*; do
  echo "--- $b"
  otool -l "$b" 2>/dev/null | grep -A4 LC_BUILD_VERSION | grep -E 'minos|platform' || true
done

log "Verify every shipped Mach-O carries x86_64"
bad=0
while IFS= read -r bin; do
  if ! file -b "$bin" | grep -q "Mach-O"; then
    continue
  fi
  archs="$(lipo -archs "$bin" 2>/dev/null || echo unknown)"
  if ! echo "$archs" | tr ' ' '\n' | grep -qx x86_64; then
    echo "ARCH MISMATCH: $bin -> $archs" >&2
    bad=1
  fi
done < <(find "$app" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \) 2>/dev/null)
if [ "$bad" -ne 0 ]; then
  echo "some shipped binaries lack x86_64; refusing to publish this build" >&2
  exit 1
fi
echo "arch check: every Mach-O in the app carries x86_64"

log "Artifacts"
ls -lh dist/*.dmg dist/*.zip
( cd dist && shasum -a 256 ./*.dmg ./*.zip > SHA256SUMS.txt && cat SHA256SUMS.txt )

if [ "$PUBLISH" -eq 1 ]; then
  log "Publish to $RELEASE_REPO (tag $TAG)"
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh CLI missing; publish manually with:" >&2
    echo "  gh release create $TAG dist/*.dmg dist/*.zip dist/SHA256SUMS.txt --repo $RELEASE_REPO \\\\" >&2
    echo "    --title 'Orca $VERSION (macOS 12, x64)' --notes 'macOS 12 (Monterey) x64, unsigned'" >&2
  else
    if gh release view "$TAG" --repo "$RELEASE_REPO" >/dev/null 2>&1; then
      gh release upload "$TAG" dist/*.dmg dist/*.zip dist/SHA256SUMS.txt --repo "$RELEASE_REPO" --clobber
    else
      gh release create "$TAG" dist/*.dmg dist/*.zip dist/SHA256SUMS.txt --repo "$RELEASE_REPO" \
        --title "Orca $VERSION (macOS 12, x64)" \
        --notes "macOS 12 (Monterey) x64 build from $REPO_SLUG@$BRANCH ($SHA). Electron 43.9.2, deployment target 12.0, unsigned."
    fi
  fi
else
  echo "publishing skipped (--no-publish)"
fi

log "Done"
echo "artifacts: $WORKDIR/dist"