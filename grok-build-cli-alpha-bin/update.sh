#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

feed=https://x.ai/cli/unified-alpha
fetch() { curl -fsSL --retry 3 --max-time 30 "$1"; }

current=$(sed -n 's/^pkgver=//p' PKGBUILD)
latest=$(fetch "$feed/latest" | tr -d '[:space:]')
[[ $latest =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "unexpected version: '$latest'" >&2; exit 1; }

if [[ $latest == "$current" ]]; then
  echo "already at $current"
  exit 0
fi
if [[ $(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1) != "$latest" ]]; then
  echo "feed has $latest, older than $current; leaving it alone"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
declare -A sums
for arch in x86_64 aarch64; do
  url=$feed/agent-host-$latest-linux-$arch
  want=$(fetch "$url.sha256" | cut -d' ' -f1)
  [[ $want =~ ^[0-9a-f]{64}$ ]] || { echo "bad checksum for $arch: '$want'" >&2; exit 1; }
  curl -fsSL --retry 3 --max-time 600 -o "$tmp/$arch.zst" "$url.zst"
  got=$(zstd -dc "$tmp/$arch.zst" | sha256sum | cut -d' ' -f1)
  [[ $got == "$want" ]] || { echo "$arch build does not match its published checksum" >&2; exit 1; }
  sums[$arch]=$(sha256sum "$tmp/$arch.zst" | cut -d' ' -f1)
done

sed -i -e "s/^pkgver=.*/pkgver=$latest/" -e 's/^pkgrel=.*/pkgrel=1/' PKGBUILD
sed -i -e "s/${current//./\\.}/$latest/g" -e 's/^\(\tpkgrel = \).*/\11/' .SRCINFO
for arch in "${!sums[@]}"; do
  sed -i "s/^sha256sums_$arch=.*/sha256sums_$arch=('${sums[$arch]}')/" PKGBUILD
  sed -i "s/^\(\tsha256sums_$arch = \).*/\1${sums[$arch]}/" .SRCINFO
done
echo "updated $current -> $latest"
