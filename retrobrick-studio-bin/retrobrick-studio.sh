#!/usr/bin/env bash
# Runs Retrobrick Studio through Proton, inside the sandbox.
set -euo pipefail
shopt -s nullglob

data="${XDG_DATA_HOME:-$HOME/.local/share}"

die() {
  echo "retrobrick-studio: $1" >&2
  exit 1
}

decode() {
  [[ ! $1 =~ %($|.$|[^0-9A-Fa-f]|.[^0-9A-Fa-f]) && $1 != *\\* ]] || die "malformed link"
  printf '%b' "${1//%/\\x}"
}

args=(-ide)
if (($#)); then
  (($# == 1)) && [[ $1 == retrobrick-studio:1+* ]] || die "not an Edit link"
  declare -A link=()
  IFS=+ read -ra fields <<< "${1#retrobrick-studio:1+}"
  for field in "${fields[@]}"; do
    link[${field%%:*}]=$(decode "${field#*:}")
  done

  [[ ${link[launchmode]:-} == ide ]] || die "not an Edit link"
  [[ ${link[gameinfo]:-} =~ ^[0-9A-Fa-f]{128}$ ]] || die "invalid ticket in link"
  args+=(-url https://api.retrobrick.net/auth/negotiate -ticket "${link[gameinfo]}")
  script=${link[script]:-}
  if [[ -n $script ]]; then
    [[ ${script,,} =~ ^https://((www|api)\.)?retrobrick\.net/game/edit(\?[^[:space:]]*)?$ ]] ||
      die "the link points somewhere else: $script"
    args+=(-script "$script")
  fi
fi

steams=()
for dir in "$data/Steam" "$HOME/.steam/root" "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"; do
  [[ -d $dir ]] && steams+=("$dir")
done

libraries=()
for dir in "${steams[@]}"; do
  [[ -r $dir/steamapps/libraryfolders.vdf ]] || continue
  while IFS= read -r library; do
    libraries+=("$library/steamapps")
  done < <(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\(.*\)"$/\1/p' "$dir/steamapps/libraryfolders.vdf")
done

# Folders that hold Protons, most preferred first.
proton_dirs() {
  printf '%s\n' "${steams[@]/%//compatibilitytools.d}" /usr/share/steam/compatibilitytools.d "${libraries[@]/%//common}"
}

is_bleeding_edge() {
  [[ -r $1/version ]] && grep -q bleeding-edge "$1/version"
}

# Prints the newest Proton from the first folder that has one. Valve's
# bleeding-edge builds come last, since their DXVK can crash Studio at startup.
find_proton() {
  local dir proton built best newest pass

  for pass in stable any; do
    while IFS= read -r dir; do
      best='' newest=-1
      for proton in "$dir"/*/; do
        proton=${proton%/}
        [[ -x $proton/proton && -f $proton/toolmanifest.vdf ]] || continue
        [[ $pass == any ]] || ! is_bleeding_edge "$proton" || continue
        built=0
        [[ -r $proton/version ]] && read -r built _ < "$proton/version"
        [[ $built =~ ^[0-9]+$ ]] || built=0
        if ((built > newest)); then
          best=$proton newest=$built
        fi
      done
      if [[ -n $best ]]; then
        echo "$best"
        return
      fi
    done < <(proton_dirs)
  done
  return 1
}

# Prints the entry point of the Steam Linux Runtime that a Proton asks for.
find_runtime() {
  local appid library name
  appid=$(sed -n 's/.*"require_tool_appid"[[:space:]]*"\([0-9]*\)".*/\1/p' "$1/toolmanifest.vdf")
  [[ -n $appid ]] || return 0
  for library in "${libraries[@]}"; do
    [[ -r $library/appmanifest_$appid.acf ]] || continue
    name=$(sed -n 's/^[[:space:]]*"installdir"[[:space:]]*"\(.*\)"$/\1/p' "$library/appmanifest_$appid.acf")
    if [[ -x $library/common/$name/run ]]; then
      echo "$library/common/$name"
      return
    fi
  done
  return 1
}

proton="${PROTONPATH:-$(find_proton)}" || die "no Proton found; install one from Steam (Library > Tools)"
[[ -x $proton/proton ]] || die "no Proton in $proton"
runtime=$(find_runtime "$proton") || die "the Steam Linux Runtime that ${proton##*/} needs is missing; install it from Steam"
echo "Using $proton"

# Proton and the runtime lock files in their own folders, so they get throwaway
# copy-on-write views and the real ones stay untouched.
run=(/opt/proton/proton run)
options=(--overlay-src "$proton" --tmp-overlay /opt/proton)
if [[ -n $runtime ]]; then
  run=(/opt/runtime/run -- "${run[@]}")
  options+=(--overlay-src "$runtime" --tmp-overlay /opt/runtime)
fi
# Proton needs these Steam libraries; the rest of Steam, and its login, stay hidden.
for dir in linux64:sdk64 linux32:sdk32 legacycompat:legacycompat; do
  options+=(--ro-bind-try "${steams[0]:-}/${dir%:*}" "/home/sandbox/.steam/${dir#*:}")
done
mkdir -p "$data/retrobrick-studio"/{.runtime,.steam,prefix}

# The runtime makes a fresh copy of itself, and warns about each file it cannot hard link.
exec 2> >(grep --line-buffered -v "^pressure-vessel-wrap.* W: " >&2)

# One virtual desktop holds all of Studio's windows, since the private display shows one at a time.
SANDBOX_NAME=retrobrick-studio exec /usr/lib/retrobrick-studio/sandbox \
  --ro-bind /opt/retrobrick-studio /opt/retrobrick-studio \
  "${options[@]}" \
  --setenv STEAM_COMPAT_DATA_PATH /home/sandbox/prefix \
  --setenv STEAM_COMPAT_INSTALL_PATH /opt/retrobrick-studio \
  --setenv STEAM_COMPAT_CLIENT_INSTALL_PATH /home/sandbox/.steam \
  --setenv STEAM_COMPAT_TOOL_PATHS /opt/proton:/opt/runtime \
  --setenv PRESSURE_VESSEL_VARIABLE_DIR /home/sandbox/.runtime \
  --setenv STEAM_COMPAT_APP_ID 0 \
  --setenv SteamAppId retrobrick-studio --setenv SteamGameId retrobrick-studio \
  --setenv WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS "--in-process-gpu --use-angle=vulkan" \
  -- "${run[@]}" explorer.exe "/desktop=retrobrick-studio,${RETROBRICK_SIZE:-1600x900}" \
  'Z:\opt\retrobrick-studio\RetrobrickStudioBeta.exe' "${args[@]}"
