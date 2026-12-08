#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Darwin || $(uname -m) != x86_64 ]]; then
  echo 'Run this build on an Intel macOS host with Xcode, Flutter, and Rust.' >&2
  exit 1
fi

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_dir"
output=${1:-dist}
mkdir -p -- "$output"
output=$(cd -- "$output" && pwd)
export MACOSX_DEPLOYMENT_TARGET=12.0

target=x86_64-apple-darwin
rust_target_dir="$project_dir/build/macos-rust"
cargo build --release --locked --target "$target" --target-dir "$rust_target_dir" \
  --manifest-path rust-http-engine/Cargo.toml
flutter build macos --release

app="$project_dir/build/macos/Build/Products/Release/lightly.app"
bin="$app/Contents/MacOS"
engine="$bin/clear_http_engine"
install -m 755 "$rust_target_dir/$target/release/clear_http_engine" "$engine"
for component in "$bin/lightly" "$engine"; do
  if [[ $(lipo -archs "$component") != x86_64 ]]; then
    echo "Expected an Intel-only Mach-O executable: $component" >&2
    exit 1
  fi
done
for framework in FlutterMacOS App; do
  lipo "$app/Contents/Frameworks/$framework.framework/$framework" -verify_arch x86_64
done

codesign --force --sign - "$engine"
for specification in "${LIGHTLY_MACOS_FFMPEG:-}:ffmpeg" "${LIGHTLY_MACOS_FFPROBE:-}:ffprobe" \
    "${LIGHTLY_MACOS_YTDLP:-}:yt-dlp" "${LIGHTLY_MACOS_NODE:-}:node"; do
  path=${specification%:*}
  name=${specification##*:}
  if [[ -n $path ]]; then
    lipo "$path" -verify_arch x86_64
    install -m 755 "$path" "$bin/$name"
    codesign --force --sign - "$bin/$name"
  fi
done
if [[ -n ${LIGHTLY_MACOS_VIDEO_LICENSES:-} ]]; then
  ditto "$LIGHTLY_MACOS_VIDEO_LICENSES" "$app/Contents/Resources/MediaToolsLicenses"
fi
# Use Skia for the Intel package to avoid Impeller rendering artifacts on Intel GPUs.
/usr/bin/plutil -replace FLTEnableImpeller -bool false "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"

stage=$(mktemp -d)
trap 'rm -r -- "$stage"' EXIT
ditto "$app" "$stage/轻.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -format UDZO -volname '轻' -srcfolder "$stage" "$output/lightly-macos-x86_64.dmg"
echo "$output/lightly-macos-x86_64.dmg"
