#!/bin/bash
# Builds TouchBarToys.app. Command Line Tools are enough, no Xcode required.
#
#   ./build.sh               this Mac's architecture only (fast, for development)
#   UNIVERSAL=1 ./build.sh   Intel and Apple Silicon in one binary, for releases
#
# Touch Bars shipped on Intel MacBook Pros and on the M1 and M2 13" MacBook
# Pros, so a release has to carry both slices.
set -euo pipefail
cd "$(dirname "$0")"

# Pinned rather than left to the toolchain, which defaults to the host's own
# OS. That once produced a binary needing macOS 26 inside an Info.plist that
# claimed 11.0, so older Macs got a launch failure instead of a clear message.
# 14.4 is the floor anyway: the Audio Waveform scene's process tap needs it.
MIN_MACOS="14.4"

APP="build/TouchBarToys.app"
BIN="$APP/Contents/MacOS/TouchBarToys"

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCHS=(x86_64 arm64)
else
  ARCHS=("$(uname -m)")
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/en.lproj" build/obj

SLICES=()
for arch in "${ARCHS[@]}"; do
  out="build/obj/TouchBarToys-$arch"
  swiftc -O \
    -target "$arch-apple-macos$MIN_MACOS" \
    -import-objc-header Sources/App/PrivateAPI.h \
    -o "$out" \
    Sources/Toys/*.swift Sources/App/*.swift
  SLICES+=("$out")
done

if (( ${#SLICES[@]} > 1 )); then
  lipo -create "${SLICES[@]}" -output "$BIN"
else
  cp "${SLICES[0]}" "$BIN"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>              <string>TouchBarToys</string>
  <key>CFBundleDevelopmentRegion</key>  <string>en</string>
  <key>CFBundleDisplayName</key>       <string>Touch Bar Toys</string>
  <key>CFBundleExecutable</key>        <string>TouchBarToys</string>
  <key>CFBundleIdentifier</key>        <string>com.touchbartoys.app</string>
  <key>CFBundlePackageType</key>       <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.0</string>
  <key>CFBundleVersion</key>           <string>2</string>
  <key>LSMinimumSystemVersion</key>    <string>$MIN_MACOS</string>
  <key>LSUIElement</key>               <true/>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Touch Bar Toys draws a waveform of whatever is playing.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Touch Bar Toys reads what Spotify is playing so it can show it on the Touch Bar.</string>
  <key>NSHighResolutionCapable</key>   <true/>
</dict>
</plist>
PLIST

# A signing failure used to be swallowed by '|| true', which would ship an
# unsigned bundle without a word. Let it fail the build instead.
codesign --force --sign - --timestamp=none "$APP"
echo "built $APP ($(lipo -archs "$BIN"), macOS $MIN_MACOS+)"
