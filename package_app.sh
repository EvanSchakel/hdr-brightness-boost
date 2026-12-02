#!/usr/bin/env bash
set -euo pipefail

# HDRBrightnessBoost packaging script
# Builds the SwiftPM target and wraps it as a macOS .app bundle.

readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly APP_NAME="HDRBrightnessBoost"
readonly BUNDLE_ID="com.evan.hdr-brightness-boost"
readonly APP="${SCRIPT_DIR}/dist/${APP_NAME}.app"
readonly MIN_MACOS="13.0"
readonly VERSION="2.0"

cd "${SCRIPT_DIR}"

if [[ -e "${APP}" || -L "${APP}" ]]; then
    echo "Move the existing bundle before packaging: ${APP}" >&2
    exit 1
fi

mkdir -p "${SCRIPT_DIR}/dist"
STAGE="$(mktemp -d "${SCRIPT_DIR}/dist/.build.XXXXXX")"
readonly STAGE
readonly BUNDLE="${STAGE}/${APP_NAME}.app"
trap 'rm -rf "${STAGE}"' EXIT

# 1. Compile in Release mode
echo "Building ${APP_NAME} in release mode..."
swift build -c release

# 2. Verify the binary exists
readonly BINARY=".build/release/${APP_NAME}"
if [[ ! -f "${BINARY}" ]]; then
    echo "ERROR: Expected binary not found at ${BINARY}" >&2
    exit 1
fi

# 3. Prepare app bundle
echo "Packaging ${APP_NAME}..."
mkdir -p "${BUNDLE}/Contents/MacOS"

# 4. Create Info.plist (LSUIElement = true → menu bar accessory, no Dock icon)
cat > "${BUNDLE}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

# 5. Install the compiled binary
cp "${BINARY}" "${BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${BUNDLE}/Contents/MacOS/${APP_NAME}"

# 6. Verify the binary is valid
if ! file "${BUNDLE}/Contents/MacOS/${APP_NAME}" | grep -q "Mach-O"; then
    echo "ERROR: Installed binary is not a valid Mach-O executable" >&2
    exit 1
fi

# 7. Strip extended attributes and ad-hoc sign
xattr -cr "${BUNDLE}"
codesign --force --sign "-" "${BUNDLE}"
codesign --verify --strict "${BUNDLE}"
mv -n "${BUNDLE}" "${APP}"
if [[ -e "${BUNDLE}" ]]; then
    echo "An app bundle already exists at ${APP}" >&2
    exit 1
fi

echo "Successfully built and packaged ${APP}"
echo "Launch via Spotlight or: open ${APP}"
