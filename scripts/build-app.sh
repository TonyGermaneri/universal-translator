#!/usr/bin/env bash
# Builds "Universal Translator.app" into ./build and signs it.
#
#   scripts/build-app.sh            build only
#   scripts/build-app.sh --run      build and launch
#   scripts/build-app.sh --install  build, copy to /Applications, and launch
#
# Environment:
#   SIGN_IDENTITY     codesigning identity, or "-" for ad-hoc (default: first "Developer ID Application" or
#                     "Apple Development" identity in the keychain, else ad-hoc)
#   SECURE_TIMESTAMP  1 to timestamp the signature with Apple's server, which notarization requires (needs the
#                     network, so it's off for everyday builds)
#   VERSION           marketing version (default: the most recent reachable release tag, or the source plist)
#   ALLOW_DOWNGRADE   1 to deliberately replace a newer version with --install
#   OUT_DIR           where the app goes (default: build)
#   BUNDLE_ID         bundle identifier (default: com.germaneri.UniversalTranslator)
#   MACOS_TARGET      26.4 (default) or 15: which of the two Mac builds to make (see Package.swift). 26.4 needs
#                     macOS 26.4 and has Apple Translation's low-latency model; 15 runs on macOS 15 without it.
#                     Xcode 26.3 and earlier (Swift < 6.3) can only make the 15 build, so that's their default.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Universal Translator"
BUNDLE_ID="${BUNDLE_ID:-com.germaneri.UniversalTranslator}"
OUT_DIR="${OUT_DIR:-build}"
APP="$OUT_DIR/$APP_NAME.app"

SWIFT_VERSION="$(xcrun swift -version 2>&1 | sed -nE 's/.*Apple Swift version ([0-9]+)\.([0-9]+).*/\1 \2/p')"
read -r SWIFT_MAJOR SWIFT_MINOR <<< "$SWIFT_VERSION"
LEGACY_SWIFT=0
(( SWIFT_MAJOR < 6 || (SWIFT_MAJOR == 6 && SWIFT_MINOR < 3) )) && LEGACY_SWIFT=1

if (( LEGACY_SWIFT )); then MACOS_TARGET="${MACOS_TARGET:-15}"; else MACOS_TARGET="${MACOS_TARGET:-26.4}"; fi
case "$MACOS_TARGET" in
    26.4) MIN_SYSTEM=26.4 ;;
    15) MIN_SYSTEM=15.0 ;;
    *) echo "MACOS_TARGET must be 26.4 or 15, not $MACOS_TARGET" >&2; exit 1 ;;
esac
if (( LEGACY_SWIFT )) && [[ "$MACOS_TARGET" != 15 ]]; then
    echo "Swift $SWIFT_MAJOR.$SWIFT_MINOR ships the macOS 26.2 SDK, which can only make the macOS 15 build (MACOS_TARGET=15)" >&2
    exit 1
fi
export MACOS_TARGET   # read by Package.swift, and by Tests/tier2/check.sh
echo "==> macOS $MACOS_TARGET build"

# xcodebuild rather than `swift build`: only xcodebuild compiles MLX's Metal shaders. (On a fresh Xcode, run
# `sudo xcodebuild -runFirstLaunch` and `xcodebuild -downloadComponent MetalToolchain` once.)
# Each build has its own derived data, so neither reuses the other's evaluated manifest or objects; the fetched
# packages are shared (and cached by CI at .build/xcode/SourcePackages).
DERIVED=".build/xcode"
[[ "$MACOS_TARGET" == 15 ]] && DERIVED=".build/xcode-macos15"
# Swift < 6.3 (Xcode 26.3 and earlier, e.g. on macOS 15) needs the patched mlx-swift copy Package.swift points at.
if (( LEGACY_SWIFT )); then
    scripts/vendor-mlx-swift.sh
    # With the local override, resolution drops the mlx-swift pin from Package.resolved; put the checked-in file back.
    RESOLVED_BACKUP="$(mktemp)"
    cp Package.resolved "$RESOLVED_BACKUP"
    trap 'cp "$RESOLVED_BACKUP" Package.resolved; rm -f "$RESOLVED_BACKUP"' EXIT
fi
xcodebuild build -scheme UniversalTranslator -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DERIVED" -clonedSourcePackagesDirPath .build/xcode/SourcePackages -skipMacroValidation -skipPackagePluginValidation -quiet
# Restored now rather than at exit, so the health check below sees the checked-in file.
if [[ -n "${RESOLVED_BACKUP:-}" ]]; then cp "$RESOLVED_BACKUP" Package.resolved; fi
BIN_DIR="$DERIVED/Build/Products/Release"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN_DIR/UniversalTranslator" "$APP/Contents/MacOS/UniversalTranslator"
# llama.cpp (on-device translation models) and whisper.cpp (the second listening pass) are dynamic frameworks;
# embed them and point the binary at them. ditto keeps the frameworks' Versions/Current symlinks.
for framework in llama whisper; do
    ditto "$BIN_DIR/$framework.framework" "$APP/Contents/Frameworks/$framework.framework"
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/UniversalTranslator"
# The packages' resource bundles (MLX's compiled shaders, FluidAudio's and swift-transformers' data files). Their
# Bundle.module looks in Contents/Resources and stops the app if a bundle isn't there, so every one is copied,
# including those only read on rare paths.
for bundle in "$BIN_DIR"/*.bundle; do
    ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
done
# Use the release line this source descends from, including for a local build with uncommitted changes.
SHORT_VERSION="${VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)}"
SHORT_VERSION="${SHORT_VERSION#v}"
SHORT_VERSION="${SHORT_VERSION%%-*}"
SHORT_VERSION="${SHORT_VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)}"
if [[ ! "$SHORT_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "VERSION must look like 1.2.3 or v1.2.3, not ${VERSION:-}" >&2
    exit 1
fi
sed -e "s/__BUNDLE_ID__/$BUNDLE_ID/" -e "s/__BUILD_NUMBER__/$(date +%Y%m%d%H%M)/" \
    Resources/Info.plist > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $SHORT_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MIN_SYSTEM" "$APP/Contents/Info.plist"
# Which build this is, for Settings → Permissions & About and the zip's name: "v0.1.0-23-gd7ab774" (23 commits after
# the v0.1.0 tag, at d7ab774; "-dirty" with uncommitted changes). Every build since v0.1.0 said only "0.1.0".
BUILD_DESCRIBE="${BUILD_DESCRIBE:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}"
export BUILD_DESCRIBE   # Tests/tier2/check.sh compares the app's stamp with it
/usr/libexec/PlistBuddy -c "Add :UTBuildDescription string $BUILD_DESCRIBE" "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -E '"(Developer ID Application|Apple Development):' | head -1 | sed -E 's/.*"(.*)"/\1/' || true)"
fi
TIMESTAMP=--timestamp=none
[[ "${SECURE_TIMESTAMP:-}" == 1 ]] && TIMESTAMP=--timestamp
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]]; then
    echo "Signing with: $IDENTITY"
    # Inside out: the frameworks first, then the app, whose signature seals them.
    for framework in llama whisper; do
        codesign --force --options runtime "$TIMESTAMP" --sign "$IDENTITY" "$APP/Contents/Frameworks/$framework.framework"
    done
    codesign --force --options runtime "$TIMESTAMP" \
        --entitlements Resources/UniversalTranslator.entitlements --sign "$IDENTITY" "$APP"
else
    echo "No signing identity found; signing ad-hoc (macOS will re-ask for permissions after each rebuild)."
    for framework in llama whisper; do codesign --force --sign - "$APP/Contents/Frameworks/$framework.framework"; done
    codesign --force --sign - --entitlements Resources/UniversalTranslator.entitlements "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP ($SHORT_VERSION, macOS $MACOS_TARGET build)"
# Tier 2: deployment target, weak links, bundled shaders, pins (Tests/tier2/check.sh).
Tests/tier2/check.sh "$APP"

case "${1:-}" in
    --run)
        pkill -x UniversalTranslator 2>/dev/null || true
        open "$APP"
        ;;
    --install)
        installed_app="/Applications/$APP_NAME.app"
        if [[ -d "$installed_app" && "${ALLOW_DOWNGRADE:-0}" != 1 ]]; then
            installed_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$installed_app/Contents/Info.plist")"
            # The installed version must sort before or equal to this one, by numeric major, minor and patch.
            if ! printf '%s\n' "$installed_version" "$SHORT_VERSION" | LC_ALL=C sort -s -c -t . -k1,1n -k2,2n -k3,3n 2>/dev/null; then
                echo "Keeping $installed_app: installed version $installed_version is newer than $SHORT_VERSION." >&2
                exit 1
            fi
        fi
        pkill -x UniversalTranslator 2>/dev/null || true
        rm -rf "$installed_app"
        cp -R "$APP" /Applications/
        open "$installed_app"
        ;;
esac
