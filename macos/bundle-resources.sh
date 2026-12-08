#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
    echo "Usage: $0 APP_CONTENTS_DIRECTORY" >&2
    exit 2
fi

source_dir=$(cd "$(dirname "$0")" && pwd)
contents=$1
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
apk=${GTAVI_RELEASE_APK:-"$temporary/app-release.apk"}

if [[ -z ${GTAVI_RELEASE_APK:-} ]]; then
    curl --fail --location --silent --show-error --retry 3 \
        https://github.com/cuicui-V5/gtavi-radio-zh-android/releases/download/v1.1.1/app-release.apk \
        --output "$apk"
fi

expected=1b4ff124e47bf4b78bbee18cd8a14187361c84529fb506fef36c69823db6cfd5
actual=$(shasum -a 256 "$apk" | awk '{print $1}')
if [[ $actual != "$expected" ]]; then
    echo 'The v1.1.1 APK checksum did not match.' >&2
    exit 1
fi

mkdir -p "$contents/MacOS" "$contents/Resources/packs"
cp "$source_dir/Info.plist" "$contents/Info.plist"
cp "$source_dir/iphone.html" "$contents/Resources/iphone.html"
for pack in radio music npc; do
    mkdir -p "$contents/Resources/packs/$pack"
    for entry in manifest.json fp_index.bin subtitles.sqlite; do
        unzip -p "$apk" "assets/packs/$pack/$entry" > "$contents/Resources/packs/$pack/$entry"
    done
done
unzip -p "$apk" assets/packs/npc/conversations.bin > "$contents/Resources/packs/npc/conversations.bin"
