#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

api=https://api2.cursor.sh/updates/api/download/dev
field() { jq -er ".$2" <<< "$1"; }

current=$(sed -n 's/^pkgver=//p' PKGBUILD)
commit=$(sed -n 's/^_commit=//p' PKGBUILD)
x64=$(curl -fsSL --retry 3 --max-time 30 "$api/linux-x64/cursor")
arm64=$(curl -fsSL --retry 3 --max-time 30 "$api/linux-arm64/cursor")
latest=$(field "$x64" version)
new=$(field "$x64" commitSha)
[[ $latest =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "unexpected version: '$latest'" >&2; exit 1; }
[[ $new =~ ^[0-9a-f]{40}$ ]] || { echo "unexpected commit: '$new'" >&2; exit 1; }

if [[ $(field "$arm64" commitSha) != "$new" ]]; then
  echo "x86_64 and aarch64 are on different builds; waiting"
  exit 0
fi
if [[ $latest == "$current" && $new == "$commit" ]]; then
  echo "already at $current"
  exit 0
fi
if [[ $(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1) != "$latest" ]]; then
  echo "feed has $latest, older than $current; leaving it alone"
  exit 0
fi

base=https://downloads.cursor.com/production/$new/linux
hash() { curl -fsSL --retry 3 --max-time 600 "$1" | sha256sum | cut -d' ' -f1; }
sum_x86_64=$(hash "$base/x64/deb/amd64/deb/cursor_${latest}_amd64.deb")
sum_aarch64=$(hash "$base/arm64/deb/arm64/deb/cursor_${latest}_arm64.deb")

rel=1
if [[ $latest == "$current" ]]; then
  rel=$(($(sed -n 's/^pkgrel=//p' PKGBUILD) + 1))
fi
sed -i -e "s/^pkgver=.*/pkgver=$latest/" -e "s/^pkgrel=.*/pkgrel=$rel/" -e "s/^_commit=.*/_commit=$new/" \
  -e "s/^sha256sums_x86_64=.*/sha256sums_x86_64=('$sum_x86_64')/" \
  -e "s/^sha256sums_aarch64=.*/sha256sums_aarch64=('$sum_aarch64')/" PKGBUILD
sed -i -e "s/${current//./\\.}/$latest/g" -e "s/$commit/$new/g" -e "s/^\(\tpkgrel = \).*/\1$rel/" \
  -e "s/^\(\tsha256sums_x86_64 = \).*/\1$sum_x86_64/" \
  -e "s/^\(\tsha256sums_aarch64 = \).*/\1$sum_aarch64/" .SRCINFO
echo "updated $current -> $latest"
