#!/bin/bash
# Checks out Chromium at the pinned commit, applies our patches and builds the
# unentitled Blink-on-iOS app. Runs on macOS (the Hackintosh or a self-hosted
# GitHub runner). Needs Xcode 26+, ~200 GB free disk, and a lot of time for
# the first build.
#
# Usage: scripts/build_chromium.sh [content_shell|chrome] [device|simulator]
#
# Environment:
#   CHROMIUM_DIR  where the checkout lives (default: ~/chromium). Reused
#                 between runs so later builds are incremental.
set -euo pipefail

TARGET="${1:-content_shell}"
ENVIRONMENT="${2:-device}"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CHROMIUM_DIR="${CHROMIUM_DIR:-$HOME/chromium}"
COMMIT="$(tr -d '[:space:]' < "$REPO_DIR/CHROMIUM_COMMIT")"
OUT_DIR="out/unentitled-$ENVIRONMENT"

case "$TARGET" in
  content_shell|chrome) ;;
  *) echo "Unknown target '$TARGET' (use content_shell or chrome)"; exit 1 ;;
esac
case "$ENVIRONMENT" in
  device|simulator) ;;
  *) echo "Unknown environment '$ENVIRONMENT' (use device or simulator)"; exit 1 ;;
esac

# 1. depot_tools
if [ ! -d "$CHROMIUM_DIR/depot_tools" ]; then
  mkdir -p "$CHROMIUM_DIR"
  git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git \
    "$CHROMIUM_DIR/depot_tools"
fi
export PATH="$CHROMIUM_DIR/depot_tools:$PATH"
export DEPOT_TOOLS_UPDATE=1

# 2. Source checkout (iOS deps), no history to save disk.
cd "$CHROMIUM_DIR"
if [ ! -f .gclient ]; then
  cat > .gclient <<'EOF'
solutions = [
  {
    "name": "src",
    "url": "https://chromium.googlesource.com/chromium/src.git",
    "managed": False,
    "custom_deps": {},
    "custom_vars": {},
  },
]
target_os = ["ios"]
EOF
fi

if [ -d src/.git ]; then
  # Drop our previous patch so the tree matches the commit before syncing.
  git -C src reset --quiet --hard
  git -C src clean -fdq -- build/config/ios
fi

gclient sync --revision "src@$COMMIT" --no-history --nohooks --delete_unversioned_trees
gclient runhooks

# 3. Patches
cd src
for patch in "$REPO_DIR"/patches/*.patch; do
  echo "Applying $(basename "$patch")"
  git apply --whitespace=nowarn "$patch"
done

# 4. Configure
mkdir -p "$OUT_DIR"
cat > "$OUT_DIR/args.gn" <<EOF
target_os = "ios"
target_cpu = "arm64"
target_environment = "$ENVIRONMENT"
use_blink = true
ios_blink_unentitled = true
is_debug = false
is_component_build = false
dcheck_always_on = true
symbol_level = 1
# Sideloaders sign the app with your Apple ID, so skip Chromium's signing.
ios_enable_code_signing = false
EOF
gn gen "$OUT_DIR"

# 5. Build
autoninja -C "$OUT_DIR" "$TARGET"

# 6. Package an IPA (device builds only).
if [ "$ENVIRONMENT" = "device" ]; then
  APP="$(find "$OUT_DIR" -maxdepth 1 -name '*.app' -newer "$OUT_DIR/args.gn" | head -n 1)"
  if [ -z "$APP" ]; then
    echo "Could not find the built .app in $OUT_DIR"; exit 1
  fi
  STAGE="$OUT_DIR/ipa"
  rm -rf "$STAGE"
  mkdir -p "$STAGE/Payload"
  cp -R "$APP" "$STAGE/Payload/"
  codesign --force --deep --sign - --timestamp=none "$STAGE/Payload/$(basename "$APP")"
  NAME="$(basename "$APP" .app)-unentitled.ipa"
  (cd "$STAGE" && zip -qry "../$NAME" Payload)
  echo "Built $CHROMIUM_DIR/src/$OUT_DIR/$NAME"
else
  echo "Built simulator app in $CHROMIUM_DIR/src/$OUT_DIR"
fi
