#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

feed=$(curl -fsSL --retry 3 --max-time 30 https://api.retrobrick.net/setup/WindowsStudio/app)
parts=(app content platform)

current=$(sed -n 's/^pkgver=//p' PKGBUILD)
latest=$(jq -er .buildNumber <<< "$feed")
[[ $latest =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echo "unexpected version: '$latest'" >&2; exit 1; }

if [[ $(jq -r '.packages[].name' <<< "$feed" | sort | xargs) != "${parts[*]}" ]]; then
  # exit cleanly so the other packages still get updated
  echo "::warning::retrobrick-studio-bin $latest has a different set of archives; update the PKGBUILD by hand"
  exit 0
fi

edits=()
for part in "${parts[@]}"; do
  old=$(sed -n "s/^_$part=//p" PKGBUILD)
  read -r new url < <(jq -er --arg part "$part" '.packages[] | select(.name == $part) | "\(.sha256) \(.url)"' <<< "$feed")
  [[ $new =~ ^[0-9a-f]{64}$ ]] || { echo "unexpected checksum: '$new'" >&2; exit 1; }
  [[ $url == "https://cdn.retrobrick.net/setup/packages/$new.zip" ]] || { echo "unexpected address: '$url'" >&2; exit 1; }
  [[ $old == "$new" ]] || edits+=(-e "s/$old/$new/g")
done

if [[ $latest == "$current" ]] && ((${#edits[@]} == 0)); then
  echo "already at $current"
  exit 0
fi
if [[ $(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1) != "$latest" ]]; then
  echo "feed has $latest, older than $current; leaving it alone"
  exit 0
fi

rel=1
if [[ $latest == "$current" ]]; then
  rel=$(($(sed -n 's/^pkgrel=//p' PKGBUILD) + 1))
fi
sed -i -e "s/^pkgver=.*/pkgver=$latest/" -e "s/^pkgrel=.*/pkgrel=$rel/" "${edits[@]}" PKGBUILD
sed -i -e "s/${current//./\\.}/$latest/g" -e "s/^\(\tpkgrel = \).*/\1$rel/" "${edits[@]}" .SRCINFO
echo "updated $current -> $latest"
