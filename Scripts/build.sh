#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
engine="${CUT_ENGINE_DIR:-$root/.engine}"
staging="$(mktemp -d "$root/.build-cut.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/Cut.app"
resources="$app/Contents/Resources"
helpers="$app/Contents/Helpers"
identity="${CUT_SIGNING_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    # Use the same certificate for local releases so macOS can retain capture
    # grants when the app is rebuilt. An ad-hoc signature changes every build.
    identity="$(security find-identity -p codesigning | awk '/"Cut Local Code Signing"/ && !found { print $2; found=1 }')"
fi
identity="${identity:--}"

for dependency in build/bin/whisper-cli build/bin/whisper-vad-speech-segments \
    ggml-large-v3-turbo-q5_0.bin ggml-silero-v5.1.2.bin; do
    if [[ ! -f "$engine/$dependency" ]]; then
        echo "Thiếu $engine/$dependency. Chạy Scripts/prepare-engine.sh để chuẩn bị." >&2
        exit 1
    fi
done

mkdir -p "$app/Contents/MacOS" "$resources" "$helpers"
cp "$engine/build/bin/whisper-cli" "$engine/build/bin/whisper-vad-speech-segments" "$helpers/"
cp "$engine/ggml-large-v3-turbo-q5_0.bin" "$engine/ggml-silero-v5.1.2.bin" \
    "$engine/whisper.cpp-1.8.3/LICENSE" "$resources/"
cp "$root"/Resources/vi.dic "$root"/Resources/*license*.txt "$resources/"
cp -R "$root/Resources/Voice" "$resources/"
if [[ -d "$root/Resources/Podcast" ]]; then
    cp -R "$root/Resources/Podcast" "$resources/"
fi
cp "$root/Resources/Info.plist" "$app/Contents/"
xcrun swiftc -module-cache-path "$engine/swift-cache" "$root/Scripts/Icon.swift" -o "$staging/icon"
"$staging/icon" "$resources/Cut.icns"

xcrun swiftc -O -module-cache-path "$engine/swift-cache" -swift-version 5 \
    -enable-bare-slash-regex -target arm64-apple-macosx15.0 \
    "$root"/Sources/*.swift -o "$app/Contents/MacOS/Cut"

codesign --force --sign - "$helpers/whisper-cli" "$helpers/whisper-vad-speech-segments"
codesign --force --sign "$identity" --timestamp=none --entitlements "$root/Resources/Recording.entitlements" "$app"
codesign --verify --deep --strict "$app"
if [[ -d "$root/Cut.app" ]]; then mv "$root/Cut.app" "$staging/previous.app"; fi
if ! mv "$app" "$root/Cut.app"; then
    if [[ -d "$staging/previous.app" ]]; then mv "$staging/previous.app" "$root/Cut.app"; fi
    exit 1
fi
echo "$root/Cut.app"
