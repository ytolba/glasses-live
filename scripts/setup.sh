#!/usr/bin/env bash
# Gets a fresh clone ready to open in Xcode:
#   1. checks for XcodeGen,
#   2. downloads Google's WebRTC framework (stasel/WebRTC M159) and verifies its checksum,
#   3. creates Config/Local.xcconfig for your signing values,
#   4. generates GlassesLive.xcodeproj.
#
# Usage: ./scripts/setup.sh            (or TEAM_ID=ABCDE12345 BUNDLE_ID=com.you.glasseslive ./scripts/setup.sh)
set -euo pipefail

cd "$(dirname "$0")/.."

WEBRTC_VERSION="159.0.0"
WEBRTC_URL="https://github.com/stasel/WebRTC/releases/download/${WEBRTC_VERSION}/WebRTC-M159.xcframework.zip"
WEBRTC_SHA256="34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7"

bold() { printf '\033[1m%s\033[0m\n' "$1"; }

# 1. XcodeGen
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen is needed to generate the Xcode project."
  echo "Install it with:  brew install xcodegen"
  exit 1
fi

# 2. WebRTC
if [ -d Vendor/WebRTC.xcframework ]; then
  bold "✓ WebRTC already in Vendor/"
else
  bold "Downloading WebRTC ${WEBRTC_VERSION} (about 46 MB)…"
  mkdir -p Vendor
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fL --progress-bar -o "$tmp/webrtc.zip" "$WEBRTC_URL"
  actual="$(shasum -a 256 "$tmp/webrtc.zip" | awk '{print $1}')"
  if [ "$actual" != "$WEBRTC_SHA256" ]; then
    echo "Checksum mismatch for the WebRTC download:"
    echo "  expected $WEBRTC_SHA256"
    echo "  got      $actual"
    exit 1
  fi
  unzip -q "$tmp/webrtc.zip" -d "$tmp/unzipped"
  mv "$tmp/unzipped/WebRTC.xcframework" Vendor/
  bold "✓ WebRTC verified and unpacked into Vendor/"
fi

# 3. Signing
if [ -f Config/Local.xcconfig ]; then
  bold "✓ Config/Local.xcconfig exists"
else
  team="${TEAM_ID:-}"
  bundle="${BUNDLE_ID:-}"
  if [ -z "$team" ] && [ -t 0 ]; then
    read -r -p "Apple Developer Team ID (10 characters, leave empty to set later): " team
  fi
  if [ -z "$bundle" ] && [ -t 0 ]; then
    read -r -p "Bundle ID [com.yourname.glasseslive]: " bundle
  fi
  bundle="${bundle:-com.yourname.glasseslive}"
  cat > Config/Local.xcconfig <<EOF
DEVELOPMENT_TEAM = ${team}
GLASSES_LIVE_BUNDLE_ID = ${bundle}
EOF
  bold "✓ Wrote Config/Local.xcconfig (git-ignored)"
  if [ -z "$team" ]; then
    echo "  Add your Team ID there before building for a device."
  fi
fi

# 4. Project
xcodegen generate --quiet
bold "✓ Generated GlassesLive.xcodeproj"
echo
echo "Next: open GlassesLive.xcodeproj, pick your iPhone, and press Run."
echo "Xcode fetches Meta's Wearables toolkit (Swift package) on first open."
