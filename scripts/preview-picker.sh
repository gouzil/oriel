#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app="$root/apps/Oriel"
out="$root/build/picker"
mkdir -p "$out"
compiler=(xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0")
model=("$app/Sources/Sharing/Protocol.swift" "$app/Sources/Sharing/WindowPrivacy.swift"
    "$app/Sources/Picker/WindowCatalog.swift" "$app/Sources/Picker/ApplicationIcon.swift"
    "$app/Preview/PickerExample.swift")
if [[ ${1:-} == --test ]]; then
    "${compiler[@]}" "${model[@]}" "$app/Tests/PickerChecks.swift" -o "$out/picker-checks"
    exec "$out/picker-checks"
fi
bundle="$out/OrielPickerPreview.app"
executable="$bundle/Contents/MacOS/OrielPickerPreview"
mkdir -p "$bundle/Contents/MacOS"
"${compiler[@]}" "${model[@]}" "$app/Sources/Picker/WindowPickerView.swift" \
    "$app/Preview/PickerPreview.swift" -o "$executable"
cp "$app/Preview/Info.plist" "$bundle/Contents/Info.plist"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "$bundle"
if [[ ${1:-} == --build ]]; then
    echo 'Built build/picker/OrielPickerPreview.app'
    exit 0
fi
exec "$executable" "$@"
