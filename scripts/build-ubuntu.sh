#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_dir"
export CEF_ROOT
CEF_ROOT=$(realpath -- "${CEF_ROOT:?Set CEF_ROOT to the Linux x64 CEF SDK}")
output_dir=$(realpath -m -- "${1:-dist}")
mkdir -p -- "$output_dir"

cargo build --release --locked --manifest-path rust-http-engine/Cargo.toml
flutter build linux --release

bundle="$project_dir/build/linux/x64/release/bundle"
stage=$(mktemp -d)
trap 'rm -r -- "$stage"' EXIT
application="$stage/opt/lightly"
install -d "$application" "$stage/DEBIAN" "$stage/usr/bin" \
  "$stage/usr/share/applications" "$stage/usr/share/icons/hicolor/256x256/apps"
cp -a "$bundle/." "$application"
install -m755 rust-http-engine/target/release/clear_http_engine "$application/"
install -d "$application/licenses"
install -m644 "$CEF_ROOT/LICENSE.txt" "$CEF_ROOT/CREDITS.html" "$application/licenses/"
ln -s /opt/lightly/lightly "$stage/usr/bin/lightly"
install -m644 assets/red-pony-swallow.png "$stage/usr/share/icons/hicolor/256x256/apps/lightly.png"

version=$(tr -d '\r' < pubspec.yaml | sed -n -E 's/^version: ([[:alnum:].+-]+)$/\1/p')
test -n "$version"
cat >"$stage/DEBIAN/control" <<EOF
Package: lightly
Version: $version
Architecture: amd64
Section: net
Priority: optional
Depends: libasound2 | libasound2t64, libatk-bridge2.0-0 | libatk-bridge2.0-0t64, libc6, libcups2 | libcups2t64, libdbus-1-3, libdrm2, libgbm1, libgtk-3-0 | libgtk-3-0t64, libnss3, libsecret-1-0, gnome-keyring | keepassxc, libstdc++6, libx11-6, libxcb1, libxcomposite1, libxdamage1, libxext6, libxfixes3, libxkbcommon0, libxrandr2, mpv, xdg-utils
Recommends: ffmpeg
Maintainer: Lightly
Description: Lightly browser and download manager
EOF
cat >"$stage/usr/share/applications/lightly.desktop" <<'EOF'
[Desktop Entry]
Name=轻
GenericName=Browser and download manager
Exec=lightly
Icon=lightly
Terminal=false
Type=Application
Categories=Network;WebBrowser;FileTransfer;
EOF

if [[ -f "$application/chrome-sandbox" ]]; then
  chmod 4755 "$application/chrome-sandbox"
fi
dpkg-deb --build --root-owner-group "$stage" "$output_dir/lightly-ubuntu-amd64.deb"
