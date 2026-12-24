#!/usr/bin/env bash
# Builds the Mac Catalyst app (Apple Silicon, ad-hoc signed, sandboxed).
#   build-mac.sh            build only; prints the .app path
#   build-mac.sh --install  build, quit PaperVoice if running, replace /Applications/PaperVoice.app
#   build-mac.sh --zip      build and write App/build/PaperVoice-mac.zip (for releases)
# An ad-hoc signature never expires, so the Mac app needs no renewal.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP_DIR="$ROOT_DIR/App"
BUILD_DIR="$APP_DIR/build"
DERIVED_DATA="${DERIVED_DATA:-$APP_DIR/.build-mac}"
CONFIGURATION="${CONFIGURATION:-Release}"
APP_PATH="$DERIVED_DATA/Build/Products/${CONFIGURATION}-maccatalyst/PaperVoice.app"
ZIP_PATH="$BUILD_DIR/PaperVoice-mac.zip"
MODE="${1:-}"

command -v xcodegen >/dev/null 2>&1 || { echo "error: xcodegen is not installed. Run: brew install xcodegen" >&2; exit 1; }

echo "==> Generating Xcode project..."
(cd "$APP_DIR" && xcodegen generate --quiet)

# Set at build time: editing Info.plist afterwards would break the signature.
VERSION_SETTINGS=()
if [[ -n "${APP_VERSION:-}" ]]; then
  VERSION_SETTINGS=("MARKETING_VERSION=$APP_VERSION" "CURRENT_PROJECT_VERSION=${APP_BUILD:-1}")
fi

echo "==> Building PaperVoice for Mac ($CONFIGURATION)..."
xcodebuild \
  -project "$APP_DIR/PaperVoice.xcodeproj" \
  -scheme PaperVoice \
  -destination "platform=macOS,variant=Mac Catalyst" \
  -configuration "$CONFIGURATION" \
  -derivedDataPath "$DERIVED_DATA" \
  ARCHS=arm64 \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM= \
  PROVISIONING_PROFILE_SPECIFIER= \
  ${VERSION_SETTINGS[@]+"${VERSION_SETTINGS[@]}"} \
  -quiet build

[[ -d "$APP_PATH" ]] || { echo "error: built app not found at $APP_PATH" >&2; exit 1; }

case "$MODE" in
  --install)
    # Match by path: the iOS Simulator's PaperVoice has the same process name.
    if pgrep -f "/Applications/PaperVoice.app/" >/dev/null; then
      echo "==> Quitting PaperVoice..."
      osascript -e 'quit app "PaperVoice"' >/dev/null 2>&1 || true
      for _ in $(seq 1 20); do pgrep -f "/Applications/PaperVoice.app/" >/dev/null || break; sleep 0.5; done
    fi
    echo "==> Installing to /Applications/PaperVoice.app..."
    rm -rf /Applications/PaperVoice.app
    ditto "$APP_PATH" /Applications/PaperVoice.app
    echo "/Applications/PaperVoice.app"
    ;;
  --zip)
    mkdir -p "$BUILD_DIR"
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"
    echo "$ZIP_PATH"
    ;;
  "")
    echo "$APP_PATH"
    ;;
  *)
    echo "usage: $0 [--install|--zip]" >&2; exit 2 ;;
esac
