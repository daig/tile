#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT="$SCRIPT_DIR/tile.xcodeproj"
SCHEME="tile"
CONFIGURATION="Release"
BUILD_DIR="$SCRIPT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
INSTALL_DIR="/Applications"
INSTALL=1
CREATE_ZIP=0
ADHOC_SIGN=0
CLEAN=0
OPEN_APP=0

usage() {
    cat <<EOF
Usage: ./build.sh [options]

Builds tile.app (Release) and installs it to /Applications by default.

Options:
  --no-install         Build without copying tile.app to the install directory
  --install-dir DIR    Install destination (default: /Applications)
  --zip                Create a distributable .zip archive in build/
  --adhoc              Use ad-hoc signing instead of the project's team cert
  --clean              Remove build/ before building
  --open               Launch tile.app after installing
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-install)
            INSTALL=0
            shift
            ;;
        --install-dir)
            [[ $# -ge 2 ]] || { echo "Error: --install-dir requires a path" >&2; exit 1; }
            INSTALL_DIR="$2"
            shift 2
            ;;
        --zip)
            CREATE_ZIP=1
            shift
            ;;
        --adhoc)
            ADHOC_SIGN=1
            shift
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        --open)
            OPEN_APP=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ "$CLEAN" -eq 1 ]]; then
    echo "Cleaning $BUILD_DIR..."
    rm -rf "$BUILD_DIR"
fi

VERSION="$(awk -F'= ' '/MARKETING_VERSION =/{gsub(/;/, "", $2); print $2; exit}' "$PROJECT/project.pbxproj")"
VERSION="${VERSION:-1.0}"

XCODEBUILD_ARGS=(
    -project "$PROJECT"
    -scheme "$SCHEME"
    -configuration "$CONFIGURATION"
    -destination "platform=macOS"
    -derivedDataPath "$DERIVED_DATA"
)

if [[ "$ADHOC_SIGN" -eq 1 ]]; then
    XCODEBUILD_ARGS+=(
        CODE_SIGN_IDENTITY="-"
        DEVELOPMENT_TEAM=""
        CODE_SIGN_STYLE=Manual
    )
fi

echo "Building $SCHEME v$VERSION ($CONFIGURATION)..."
xcodebuild "${XCODEBUILD_ARGS[@]}" build

APP_PATH="$DERIVED_DATA/Build/Products/$CONFIGURATION/tile.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Expected app bundle not found at $APP_PATH" >&2
    exit 1
fi

echo "Verifying code signature..."
codesign --verify --deep --strict "$APP_PATH"

if [[ "$CREATE_ZIP" -eq 1 ]]; then
    ZIP_PATH="$BUILD_DIR/tile-v${VERSION}.zip"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
    echo "Created release archive: $ZIP_PATH"
    shasum -a 256 "$ZIP_PATH"
fi

if [[ "$INSTALL" -eq 1 ]]; then
    DEST_APP="$INSTALL_DIR/tile.app"
    if pgrep -x tile >/dev/null 2>&1; then
        echo "Stopping running tile instance..."
        pkill -x tile || true
        sleep 0.5
    fi

    mkdir -p "$INSTALL_DIR"
    rm -rf "$DEST_APP"
    ditto "$APP_PATH" "$DEST_APP"
    echo "Installed $DEST_APP"

    if [[ "$OPEN_APP" -eq 1 ]]; then
        open "$DEST_APP"
    fi
fi
