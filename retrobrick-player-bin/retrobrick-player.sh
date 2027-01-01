#!/usr/bin/env bash
# Opens a Play link from the Retrobrick website in the sandboxed player.
set -euo pipefail

die() {
  echo "retrobrick-player: $1" >&2
  exit 1
}

decode() {
  [[ ! $1 =~ %($|.$|[^0-9A-Fa-f]|.[^0-9A-Fa-f]) && $1 != *\\* ]] || die "malformed link"
  printf '%b' "${1//%/\\x}"
}

# Games are started from the website.
(($#)) || exec xdg-open https://www.retrobrick.net/games

(($# == 1)) && [[ $1 == retrobrick-player:1+* ]] || die "not a Play link"
declare -A link=()
IFS=+ read -ra fields <<< "${1#retrobrick-player:1+}"
for field in "${fields[@]}"; do
  link[${field%%:*}]=$(decode "${field#*:}")
done

[[ ${link[launchmode]:-} == play ]] || die "not a Play link"
[[ ${link[gameinfo]:-} =~ ^[0-9A-Fa-f]{128}$ ]] || die "invalid ticket in link"
script=${link[placelauncherurl]:-}
[[ ${script,,} =~ ^https://((www|api)\.)?retrobrick\.net/game/(place-launcher|placelauncher\.ashx)(\?[^[:space:]]*)?$ ]] ||
  die "the link points somewhere else: $script"

args=(
  --play
  --authenticationUrl https://api.retrobrick.net/auth/negotiate
  --authenticationTicket "${link[gameinfo]}"
  --joinScriptUrl "$script"
)
[[ ${link[browsertrackerid]:-} =~ ^[0-9]{1,32}$ ]] && args+=(--browserTrackerId "${link[browsertrackerid]}")

SANDBOX_NAME=retrobrick-player exec /usr/lib/retrobrick-player/sandbox \
  --ro-bind /opt/retrobrick-player /opt/retrobrick-player \
  --disable-userns \
  --setenv SDL_VIDEODRIVER x11 \
  --chdir /opt/retrobrick-player/bin \
  -- /opt/retrobrick-player/bin/UniversalClient "${args[@]}"
