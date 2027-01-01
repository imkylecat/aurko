#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

cdn=https://setup.rbxcdn.com
fetch() { curl -fsSL --retry 3 --max-time 30 "$1"; }

current=$(sed -n 's/^pkgver=//p' PKGBUILD)
guid=$(sed -n 's/^_guid=//p' PKGBUILD)
feed=$(fetch https://clientsettingscdn.roblox.com/v2/client-version/WindowsStudio64)
latest=$(jq -er .version <<< "$feed")
new=$(jq -er .clientVersionUpload <<< "$feed")
[[ $latest =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echo "unexpected version: '$latest'" >&2; exit 1; }
[[ $new =~ ^version-[0-9a-f]{16}$ ]] || { echo "unexpected guid: '$new'" >&2; exit 1; }

if [[ $latest == "$current" && $new == "$guid" ]]; then
  echo "already at $current"
  exit 0
fi
if [[ $(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1) != "$latest" ]]; then
  echo "feed has $latest, older than $current; leaving it alone"
  exit 0
fi

# name, md5, compressed size and size, one per line after the format version
manifest=$(fetch "$cdn/$new-rbxPkgManifest.txt" | tr -d '\r' | tail -n +2 | paste - - - - | awk 'NF == 4 {print $1, $2}')
mapfile -t packages < <(sed -n "s/^  '\([A-Za-z0-9_-]*\):.*'$/\1.zip/p" PKGBUILD)
mapfile -t old_sums < <(sed -n "s/^  '\([0-9a-f]\{64\}\)'$/\1/p" PKGBUILD)

if [[ $(cut -d' ' -f1 <<< "$manifest" | sort) != "$(printf '%s\n' "${packages[@]}" | sort)" ]]; then
  # exit cleanly so the other packages still get updated
  echo "::warning::roblox-studio-bin $latest has a different set of archives; update _packages by hand"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
edits=()
for i in "${!packages[@]}"; do
  name=${packages[i]}
  want=$(awk -v name="$name" '$1 == name {print $2}' <<< "$manifest")
  curl -fsSL --retry 3 --max-time 600 -o "$tmp/$name" "$cdn/$new-$name"
  got=$(md5sum "$tmp/$name" | cut -d' ' -f1)
  [[ $got == "$want" ]] || { echo "$name does not match its published checksum" >&2; exit 1; }
  edits+=(-e "s/${old_sums[i]}/$(sha256sum "$tmp/$name" | cut -d' ' -f1)/")
  rm "$tmp/$name"
done

rel=1
if [[ $latest == "$current" ]]; then
  rel=$(($(sed -n 's/^pkgrel=//p' PKGBUILD) + 1))
fi
sed -i -e "s/^pkgver=.*/pkgver=$latest/" -e "s/^pkgrel=.*/pkgrel=$rel/" -e "s/^_guid=.*/_guid=$new/" \
  "${edits[@]}" PKGBUILD
sed -i -e "s/^\(\tpkgver = \).*/\1$latest/" -e "s/^\(\tpkgrel = \).*/\1$rel/" -e "s/$guid/$new/g" \
  "${edits[@]}" .SRCINFO
echo "updated $current -> $latest"
