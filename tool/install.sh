#!/bin/sh
set -eu

repo=https://github.com/mylxsw/flutter-agent-harness
release=$repo/releases/latest/download
if [ "$#" -gt 1 ]; then
  echo 'Usage: install.sh [vMAJOR.MINOR.PATCH]' >&2
  exit 1
fi
if [ "$#" -eq 1 ]; then
  case "$1" in
    *[!a-zA-Z0-9.-]*) echo 'Invalid release tag.' >&2; exit 1 ;;
  esac
  if ! printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$'; then
    echo 'Expected a release tag such as v0.5.0.' >&2
    exit 1
  fi
  release=$repo/releases/download/$1
fi

case "$(uname -s):$(uname -m)" in
  Darwin:arm64) target=macos-arm64 ;;
  Darwin:x86_64) target=macos-x64 ;;
  Linux:aarch64|Linux:arm64) target=linux-arm64 ;;
  Linux:x86_64) target=linux-x64 ;;
  *) echo 'Unsupported OS or architecture. On Windows x64, use install.ps1.' >&2; exit 1 ;;
esac

asset=harness-$target.tar.gz
bin=${HARNESS_INSTALL_DIR:-"${HOME:?Set HOME or HARNESS_INSTALL_DIR}/.local/bin"}
tmp=$(mktemp -d)
staged=
cleanup() {
  rm -rf "$tmp"
  if [ -n "$staged" ]; then rm -f "$staged"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

fetch() {
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 "$release/$1" -o "$tmp/$1"
}
fetch SHA256SUMS
fetch "$asset"
expected=$(awk -v asset="$asset" '$2 == asset {print $1; count++} END {if (count != 1) exit 1}' "$tmp/SHA256SUMS") || {
  echo "Expected one checksum for $asset." >&2
  exit 1
}
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum < "$tmp/$asset")
elif command -v shasum >/dev/null 2>&1; then
  actual=$(shasum -a 256 < "$tmp/$asset")
else
  echo 'Install sha256sum or shasum to verify the download.' >&2
  exit 1
fi
if [ "${actual%% *}" != "$expected" ]; then
  echo "Checksum mismatch for $asset." >&2
  exit 1
fi

tar -xzf "$tmp/$asset" -C "$tmp" harness
mkdir -p "$bin"
if [ -d "$bin/harness" ]; then
  echo 'Cannot install over a directory named harness.' >&2
  exit 1
fi
staged=$(mktemp "$bin/.harness.XXXXXX")
install -m 755 "$tmp/harness" "$staged"
"$staged" --version
mv -f "$staged" "$bin/harness"
printf 'Installed %s/harness. Add %s to PATH if needed.\n' "$bin" "$bin"
