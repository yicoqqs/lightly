#!/usr/bin/env bash
set -euo pipefail

[[ $(uname -s) == Darwin && $(uname -m) == x86_64 ]]
tools=$1
mkdir -p "$tools/licenses"
cd "$tools"
export MACOSX_DEPLOYMENT_TARGET=12.0

fetch() {
  curl --fail --silent --show-error --location --retry 3 \
    --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 180 \
    "$1" -o "$2"
}

node_version=22.22.1
node_dir="node-v$node_version-darwin-x64"
node_url="https://nodejs.org/dist/v$node_version"
fetch "$node_url/SHASUMS256.txt" node-checksums.txt
fetch "$node_url/$node_dir.tar.gz" "$node_dir.tar.gz"
grep -E "^[a-f0-9]{64}  $node_dir\.tar\.gz$" node-checksums.txt | shasum -a 256 -c
tar -xzf "$node_dir.tar.gz" "$node_dir/bin/node" "$node_dir/LICENSE"
install -m 755 "$node_dir/bin/node" node
install -m 644 "$node_dir/LICENSE" licenses/Node-LICENSE

ytdlp_version=2026.11.23
fetch "https://github.com/yt-dlp/yt-dlp/releases/download/$ytdlp_version/yt-dlp_macos" yt-dlp
printf '%s  %s\n' 57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb yt-dlp | shasum -a 256 -c
chmod 755 yt-dlp
fetch "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$ytdlp_version/LICENSE" licenses/yt-dlp-LICENSE

ffmpeg_version=8.1.3
ffmpeg_archive="ffmpeg-$ffmpeg_version.tar.xz"
fetch "https://ffmpeg.org/releases/$ffmpeg_archive" "$ffmpeg_archive"
fetch "https://ffmpeg.org/releases/$ffmpeg_archive.asc" "$ffmpeg_archive.asc"
fetch https://ffmpeg.org/ffmpeg-devel.asc ffmpeg-key.asc
mkdir -m 700 signing-keys
gpg --homedir "$tools/signing-keys" --batch --import ffmpeg-key.asc
gpg --homedir "$tools/signing-keys" --batch --status-fd 1 \
  --verify "$ffmpeg_archive.asc" "$ffmpeg_archive" |
  grep -E '^\[GNUPG:\] VALIDSIG FCF986EA15E6E293A5644F10B4322F04D67658D8 '
tar -xJf "$ffmpeg_archive"
(
  cd "ffmpeg-$ffmpeg_version"
  ./configure --cc=clang --disable-autodetect --disable-doc --disable-debug \
    --disable-ffplay --disable-x86asm --enable-securetransport \
    --extra-cflags=-mmacosx-version-min=12.0 --extra-ldflags=-mmacosx-version-min=12.0
  make -j "$(sysctl -n hw.logicalcpu)" ffmpeg ffprobe
)
install -m 755 "ffmpeg-$ffmpeg_version/ffmpeg" ffmpeg
install -m 755 "ffmpeg-$ffmpeg_version/ffprobe" ffprobe
install -m 644 "ffmpeg-$ffmpeg_version/COPYING.LGPLv2.1" licenses/FFmpeg-LICENSE
install -m 644 "$ffmpeg_archive" licenses/
printf '%s\n' \
  "FFmpeg $ffmpeg_version: https://ffmpeg.org/releases/$ffmpeg_archive" \
  "Node.js $node_version: $node_url/" \
  "yt-dlp $ytdlp_version: https://github.com/yt-dlp/yt-dlp/releases/tag/$ytdlp_version" \
  > licenses/MediaTools-Sources.txt
