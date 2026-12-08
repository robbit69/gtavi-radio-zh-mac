#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-"$root/dist/macos"}
mkdir -p "$out"
out=$(cd "$out" && pwd)
staging=$(mktemp -d "$out/.build.XXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/GTAVI Radio Subtitles.app"
core="$root/app/src/main/cpp"

bash "$root/macos/bundle-resources.sh" "$app/Contents"
compile_executable() {
    xcrun --sdk macosx clang++ -arch "$1" -mmacosx-version-min=12.0 -std=c++20 -O3 \
        -fobjc-arc -fblocks -pthread -I "$core" \
        "$core/audfprint_extractor.cpp" "$core/fp_index.cpp" "$core/mic_array_dsp.cpp" \
        "$core/spectral_denoiser.cpp" "$core/conversation_engine.cpp" "$core/police_matcher.cpp" \
        "$core/tracker.cpp" "$core/recognition_session.cpp" \
        "$root/macos/Recognition.cpp" "$root/macos/PolicePack.mm" "$root/macos/SubtitleShare.cpp" "$root/macos/main.mm" \
        -framework AppKit -framework Foundation -framework AVFoundation -framework AVFAudio \
        -framework UniformTypeIdentifiers -framework SystemConfiguration \
        -lsqlite3 -lz -o "$2"
}

executable="$app/Contents/MacOS/GTAVIRadioSubtitles"
compile_executable arm64 "$executable"
xcrun lipo "$executable" -verify_arch arm64
codesign --force --sign - "$app"
codesign --verify --strict "$app"

if [[ $(uname -m) == arm64 ]]; then
    "$executable" --verify-packs
else
    smoke="$staging/Verify.app/Contents"
    mkdir -p "$smoke/MacOS"
    cp "$app/Contents/Info.plist" "$smoke/"
    ln -s "$app/Contents/Resources" "$smoke/Resources"
    compile_executable x86_64 "$smoke/MacOS/GTAVIRadioSubtitles"
    "$smoke/MacOS/GTAVIRadioSubtitles" --verify-packs
fi

archive="$staging/GTAVI-Radio-Subtitles-macOS-arm64.zip"
ditto -c -k --keepParent "$app" "$archive"
if [[ -e "$out/GTAVI Radio Subtitles.app" ]]; then
    mv "$out/GTAVI Radio Subtitles.app" "$staging/previous.app"
fi
if ! mv "$app" "$out/"; then
    if [[ -e "$staging/previous.app" ]]; then mv "$staging/previous.app" "$out/GTAVI Radio Subtitles.app"; fi
    exit 1
fi
mv -f "$archive" "$out/"
printf 'App: %s\nZIP: %s\n' "$out/GTAVI Radio Subtitles.app" "$out/GTAVI-Radio-Subtitles-macOS-arm64.zip"
