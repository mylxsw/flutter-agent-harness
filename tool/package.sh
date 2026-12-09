#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

case ${1:-} in
  build|dist|package|dist-all|install) action=$1 ;;
  *) fail "Usage: $0 {build|dist|package|dist-all|install}" ;;
esac

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
cli_dir=packages/harness_cli
out_dir=${OUT_DIR:-dist}
linux_targets=(linux-x64 linux-arm64 linux-arm linux-riscv64)

command -v dart >/dev/null || fail 'Dart is required to build Harness.'
sdk=$(dart --version 2>&1)
host=${sdk##* on \"}
host=${host%$'\r'}
host=${host%\"}
host=${host/_/-}
case $host in
  macos-arm64|macos-x64|linux-x64|linux-arm64|linux-arm|linux-riscv64|windows-x64|windows-arm64) ;;
  *) fail "Unsupported native Dart SDK: $sdk" ;;
esac

case $action in
  build|dist|package)
    targets=("${TARGET:-$host}")
    if [[ ${targets[0]} != "$host" ]]; then
      if [[ ${targets[0]} == *' '* || " ${linux_targets[*]} " != *" ${targets[0]} "* ]]; then
        fail "Cannot build ${targets[0]} with the $host Dart SDK. Dart supports native builds and cross-compilation to Linux x64, ARM64, ARM, and RISC-V 64. Build on the target platform or use the GitHub Actions Standalone release workflow."
      fi
      [[ $host != linux-arm ]] || fail 'Linux cross-compilation requires a 64-bit Dart SDK.'
    fi
    ;;
  dist-all)
    targets=("$host")
    if [[ $host != linux-arm ]]; then
      for target in "${linux_targets[@]}"; do
        if [[ $target != "$host" ]]; then targets+=("$target"); fi
      done
    fi
    ;;
  install)
    targets=("$host")
    out_dir=${INSTALL_DIR:-$HOME/.local/bin}
    ;;
esac

version=${VERSION:-}
if [[ -z $version ]]; then
  version=$(awk '/^version:/ { print $2; exit }' "$cli_dir/pubspec.yaml")
  [[ -n $version ]] || fail "No version found in $cli_dir/pubspec.yaml."
  if short_sha=$(git rev-parse --short HEAD 2>/dev/null) &&
     [[ $(git rev-parse HEAD) != "$(git rev-parse --verify --quiet "refs/tags/v$version^{commit}")" ]]; then
    version="$version-dev.$short_sha"
  fi
fi

pub_get() (
  cd -- "$1"
  dart pub get --enforce-lockfile --offline || dart pub get --enforce-lockfile
)

pub_get .
pub_get "$cli_dir"

mkdir -p -- "$out_dir"
out_dir=$(cd -- "$out_dir" && pwd -P)
stage=$(mktemp -d "$out_dir/.harness-package.XXXXXX")
lock=
cleanup() {
  rm -rf -- "$stage"
  if [[ -n $lock ]]; then rmdir -- "$lock"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

compile() {
  local target=$1 binary=$2 actual_version
  local flags=("-DHARNESS_VERSION=$version")
  if [[ $target != "$host" ]]; then
    flags+=(--target-os=linux "--target-arch=${target#linux-}")
  fi
  dart compile exe "${flags[@]}" -o "$binary" "$cli_dir/bin/harness.dart"
  [[ -s $binary ]] || fail "No binary produced for $target."
  chmod 0755 "$binary"
  if [[ $target == "$host" ]]; then
    actual_version=$("$binary" --version)
    actual_version=${actual_version%$'\r'}
    [[ $actual_version == "harness $version" ]] || fail "Unexpected version: $actual_version"
    printf '%s\n' "$actual_version"
  elif command -v file >/dev/null; then
    file "$binary"
  fi
}

shopt -s nullglob
publish_archives() {
  local checksum=(sha256sum) archive filename source hash
  if ! command -v sha256sum >/dev/null; then checksum=(shasum -a 256); fi

  # Serialize archive and checksum updates when builds share an output directory.
  mkdir -- "$out_dir/.harness-package-lock" ||
    fail "Another process is publishing archives in $out_dir."
  lock=$out_dir/.harness-package-lock
  local staged=("$stage"/harness-*.tar.gz "$stage"/harness-*.zip)
  local archives=("${staged[@]}" "$out_dir"/harness-*.tar.gz "$out_dir"/harness-*.zip)
  [[ ! -d $out_dir/SHA256SUMS ]] || fail "$out_dir/SHA256SUMS is a directory."

  printf '%s\n' "${archives[@]##*/}" | LC_ALL=C sort -u |
    while IFS= read -r filename; do
      source=$stage/$filename
      if [[ ! -f $source ]]; then source=$out_dir/$filename; fi
      hash=$("${checksum[@]}" < "$source")
      printf '%s  %s\n' "${hash%% *}" "$filename"
    done > "$stage/SHA256SUMS"

  for archive in "${staged[@]}"; do
    mv -f -- "$archive" "$out_dir/"
    printf 'Packaged %s/%s\n' "$out_dir" "${archive##*/}"
  done
  mv -f -- "$stage/SHA256SUMS" "$out_dir/"
}

for target in "${targets[@]}"; do
  name=harness
  if [[ $target == windows-* ]]; then name=harness.exe; fi

  case $action in
    build|install)
      if [[ $target != "$host" ]]; then name=harness-$target; fi
      compile "$target" "$stage/$name"
      [[ ! -d $out_dir/$name ]] || fail "$out_dir/$name is a directory."
      mv -f -- "$stage/$name" "$out_dir/$name"
      if [[ $action == install ]]; then
        printf 'Installed %s/%s\n' "$out_dir" "$name"
        "$out_dir/$name" --version
      else
        printf 'Built %s/%s\n' "$out_dir" "$name"
      fi
      ;;
    *)
      compile "$target" "$stage/$name"
      if [[ $target == windows-* ]]; then
        (cd -- "$stage" && zip -q "harness-$target.zip" "$name")
      else
        COPYFILE_DISABLE=1 tar -czf "$stage/harness-$target.tar.gz" -C "$stage" "$name"
      fi
      ;;
  esac
done

case $action in dist|package|dist-all) publish_archives ;; esac
