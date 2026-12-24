#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
core="$root/crates/oriel-core"
generated="$root/build/generated"
app="$root/build/Oriel.app/Contents"
profile=${PROFILE:-debug}
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$core/target"
case "$profile" in
    debug) cargo_profile=dev ;;
    release) cargo_profile=release ;;
    *) echo "PROFILE must be debug or release" >&2; exit 2 ;;
esac
mkdir -p "$generated"
if [[ ${1:-} != --benchmark-encoder ]]; then mkdir -p "$app/MacOS"; fi
(
    cd "$core"
    cargo build --locked --features bindings --bin oriel-bindgen
    cargo build --locked --profile "$cargo_profile" --lib
    target/debug/oriel-bindgen generate --metadata-no-deps "target/$profile/liboriel_core.dylib" \
        --language swift --out-dir "$generated" --no-format
)
src="$root/apps/Oriel/Sources"
common=("$generated/oriel_core.swift" "$src"/CoreBridge/*.swift "$src"/Sharing/*.swift
    "$src"/Picker/*.swift "$src/App/Discovery.swift" "$src/App/ViewerWindow.swift")
compiler=(xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0"
    -Xcc "-fmodule-map-file=$generated/oriel_coreFFI.modulemap" -I "$generated"
    "$core/target/$profile/liboriel_core.a" -framework Security -framework SystemConfiguration
    -Xlinker -dead_strip)
if [[ $profile == release ]]; then compiler+=(-O); fi
if [[ ${1:-} == --benchmark-encoder ]]; then
    "${compiler[@]}" "${common[@]}" -D ORIEL_ENCODER_BENCHMARK \
        apps/Oriel/Tests/EncoderBenchmark.swift apps/Oriel/Tests/EncoderSoak.swift \
            -o build/oriel-encoder-benchmark
    exit 0
fi
"${compiler[@]}" "${common[@]}" "$src/App/LiveWindowPicker.swift" \
    "$src/App/OrielApp.swift" "$src/App/DevicesView.swift" -o "$app/MacOS/Oriel"
cp apps/Oriel/Info.plist "$app/Info.plist"
mkdir -p "$app/Resources"
for variant in Light Dark; do
    icon="AppIcon-$variant"
    source_png="apps/Oriel/Resources/$icon.png"
    iconset="$generated/$icon.iconset"
    mkdir -p "$iconset"
    for size in 16 32 128 256 512; do
        sips -Z "$size" "$source_png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        sips -Z "$((size * 2))" "$source_png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$iconset" -o "$app/Resources/$icon.icns"
done
dot_clean -m "$root/build/Oriel.app"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "$root/build/Oriel.app"
echo "Built build/Oriel.app"

if [[ ${1:-} == --test ]]; then
    "${compiler[@]}" "${common[@]}" -D ORIEL_TESTING apps/Oriel/Tests/AccessChecks.swift -o build/access-checks
    "${compiler[@]}" "${common[@]}" -D ORIEL_ENCODER_BENCHMARK -D ORIEL_DECODER_CHECKS \
        apps/Oriel/Tests/DecoderChecks.swift -o build/decoder-checks
    xcrun swiftc -swift-version 5 -parse-as-library "$src/CoreBridge/VideoMetrics.swift" \
        apps/Oriel/Tests/VideoMetricsChecks.swift -o build/video-metrics-checks
    xcrun swiftc -swift-version 5 -parse-as-library \
        "$src/Sharing/VideoQualityQueue.swift" "$src/Sharing/AutoQualityPolicy.swift" \
        apps/Oriel/Tests/VideoQualityChecks.swift -o build/video-quality-checks
    xcrun swiftc -swift-version 5 -parse-as-library "$src/Sharing/ScopedVideoState.swift" \
        apps/Oriel/Tests/SourceScopeChecks.swift -o build/source-scope-checks
    xcrun swiftc -swift-version 5 -parse-as-library "$src/Sharing/ScopedVideoState.swift" \
        apps/Oriel/Tests/ViewerScopeChecks.swift -o build/viewer-scope-checks
fi
