#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

studio=/opt/roblox-studio
data="${XDG_DATA_HOME:-$HOME/.local/share}"
prefix="${ROBLOX_STUDIO_PREFIX:-$data/roblox-studio}"

die() {
  echo "roblox-studio: $1" >&2
  exit 1
}

wayland=0
[[ -n ${WAYLAND_DISPLAY:-} ]] && wayland="${PROTON_ENABLE_WAYLAND:-1}"
# Without these the embedded browser freezes Studio on Wayland.
export WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="${WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS:---in-process-gpu --use-angle=vulkan}"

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

# Studio freezes on the Wayland driver of other Protons, such as CachyOS's.
has_wayland() {
  [[ -r $1/version ]] && grep -q GE-Proton "$1/version" || return 1
  local driver=("$1"/files/lib*/wine/x86_64-unix/winewayland.so)
  ((${#driver[@]}))
}

is_bleeding_edge() {
  [[ -r $1/version ]] && grep -q bleeding-edge "$1/version"
}

# Prints the newest Proton from the first folder that has one. On Wayland, one
# with a working Wayland driver comes first; the others run through XWayland. Valve's
# bleeding-edge builds come last, since their DXVK can crash Studio at startup.
find_proton() {
  local dir proton built best newest pass
  local passes=(stable any)
  [[ $wayland == 1 ]] && passes=(wayland stable any)

  for pass in "${passes[@]}"; do
    while IFS= read -r dir; do
      best='' newest=-1
      for proton in "$dir"/*/; do
        proton=${proton%/}
        [[ -x $proton/proton && -f $proton/toolmanifest.vdf ]] || continue
        case $pass in
          wayland) has_wayland "$proton" || continue ;;
          stable) ! is_bleeding_edge "$proton" || continue ;;
        esac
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
    if [[ -x $library/common/$name/_v2-entry-point ]]; then
      echo "$library/common/$name/_v2-entry-point"
      return
    fi
  done
  return 1
}

proton="${PROTONPATH:-$(find_proton)}" || die "no Proton found; install one from Steam (Library > Tools)"
[[ -x $proton/proton ]] || die "no Proton in $proton"
runtime=$(find_runtime "$proton") || die "the Steam Linux Runtime that ${proton##*/} needs is missing; install it from Steam"
if [[ $wayland == 1 ]] && has_wayland "$proton"; then
  export PROTON_ENABLE_WAYLAND=1
fi
echo "Using $proton"

# "run" lets sign-in links start a second instance without waiting for the first.
run=("$proton/proton" run)
[[ -n $runtime ]] && run=("$runtime" --verb=run -- "${run[@]}")

export STEAM_COMPAT_DATA_PATH="$prefix"
export STEAM_COMPAT_INSTALL_PATH="$studio"
export STEAM_COMPAT_CLIENT_INSTALL_PATH="${steams[0]:-}"
export STEAM_COMPAT_APP_ID=0
# Proton names its windows steam_app_$SteamAppId, which the desktop entry matches.
export SteamAppId=roblox-studio SteamGameId=roblox-studio
mkdir -p "$prefix"

notify() {
  echo "$1"
  notify-send --app-name "Roblox Studio" --icon roblox-studio "Roblox Studio" "$1" || true
}

has_webview() {
  local exe=("$prefix/pfx/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application"/*/msedgewebview2.exe)
  ((${#exe[@]}))
}

# The first launch installs WebView2, which Studio needs to sign in.
if ! has_webview; then
  exec {lock}> "$prefix/setup.lock"
  if ! flock --nonblock "$lock"; then
    notify "Still setting up. Studio opens by itself when that is done."
    (($#)) || exit 0
    flock "$lock"
  fi
  if ! has_webview; then
    notify "Setting up for the first launch. This can take a few minutes, and Studio then opens by itself."
    # Proton keeps running in the background, so it must not hold on to the lock.
    "${run[@]}" "$studio/WebView2RuntimeInstaller/MicrosoftEdgeWebview2Setup.exe" /silent /install {lock}>&- || true
    has_webview || notify "Setup did not finish. Sign in through the browser, or close Studio and try again."
  fi
  exec {lock}>&-
fi

# Studio follows the Windows theme and font smoothing, so pass on the desktop's.
desktop_settings() {
  local light=1 order=1
  [[ $(busctl --user call org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop \
    org.freedesktop.portal.Settings ReadOne ss org.freedesktop.appearance color-scheme 2> /dev/null) == *"u 1" ]] && light=0
  printf '%s\r\n' 'Windows Registry Editor Version 5.00' '' \
    '[HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize]' \
    "\"AppsUseLightTheme\"=dword:0000000$light" "\"SystemUsesLightTheme\"=dword:0000000$light" ''

  case $(xrdb -query 2> /dev/null | sed -n 's/^Xft.rgba:[[:space:]]*//p') in
    rgb) ;;
    bgr) order=0 ;;
    *) return 0 ;;
  esac
  printf '%s\r\n' '[HKEY_CURRENT_USER\Control Panel\Desktop]' \
    '"FontSmoothing"="2"' '"FontSmoothingType"=dword:00000002' '"FontSmoothingGamma"=dword:00000578' \
    "\"FontSmoothingOrientation\"=dword:0000000$order" ''
}

settings=$(desktop_settings)
if [[ $settings != "$(cat "$prefix/desktop.reg" 2> /dev/null)" ]]; then
  printf '%s\n' "$settings" > "$prefix/desktop.reg"
  "${run[@]}" regedit.exe /S "Z:${prefix//\//\\}\\desktop.reg" || rm -f "$prefix/desktop.reg"
fi

args=()
for arg in "$@"; do
  if [[ -e $arg ]]; then
    arg=$(realpath -- "$arg")
    arg="Z:${arg//\//\\}"
  fi
  args+=("$arg")
done

exec "${run[@]}" "$studio/RobloxStudioBeta.exe" "${args[@]}"
