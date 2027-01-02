#!/usr/bin/env bash
# Runs Retrobrick Studio through Proton, inside the sandbox.
set -euo pipefail
shopt -s nullglob

data="${XDG_DATA_HOME:-$HOME/.local/share}"

die() {
  echo "retrobrick-studio: $1" >&2
  notify-send --app-name "Retrobrick Studio" --icon retrobrick-studio "Retrobrick Studio" "$1" || true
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

# Prints the newest GE-Proton. Valve's Proton cannot use Wayland.
find_proton() {
  local dir proton built name best='' newest=-1
  for dir in /usr/share/steam "${steams[@]}"; do
    for proton in "$dir"/compatibilitytools.d/*/; do
      proton=${proton%/}
      [[ -x $proton/proton && -r $proton/version ]] || continue
      read -r built name < "$proton/version" || true
      [[ $name == GE-Proton* && $built =~ ^[0-9]+$ ]] || continue
      if ((built > newest)); then
        best=$proton newest=$built
      fi
    done
  done
  [[ -n $best ]] && echo "$best"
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

proton=$(find_proton) || die "GE-Proton is missing. Install proton-ge-custom-bin."
runtime=$(find_runtime "$proton") || die "The Steam Linux Runtime that ${proton##*/} needs is missing. Start Steam once, or install it from Library > Tools."
echo "Using $proton"

portal() {
  busctl --user call org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop \
    org.freedesktop.portal.Settings ReadOne ss "$1" "$2" 2> /dev/null || true
}

# What Studio does not draw itself follows the Windows settings. Proton's are those of
# Windows 2000, so this sets the colors of current Windows, and the desktop's font, font
# smoothing and theme. The colors stay light: Studio has its own dark theme, and assumes
# light ones without it. The sandbox only gets the result.
desktop_settings() {
  local light=1 order font size logfont='' hex i key
  [[ $(portal org.freedesktop.appearance color-scheme) == *"u 1" ]] && light=0
  IFS=, read -r font size _ <<< "$(portal org.kde.kdeglobals.General font | sed -n 's/^v s "\(.*\)"$/\1/p')"
  [[ $font =~ ^[A-Za-z0-9\ ._-]{1,31}$ && $(fc-match -f '%{family}' "$font") == *"$font"* ]] ||
    font=$(fc-match -f '%{family[0]}' sans-serif)
  [[ $size =~ ^[0-9]{1,2}$ ]] || size=10
  order=$(xrdb -query 2> /dev/null | sed -n 's/^Xft.rgba:[[:space:]]*//p') || true

  # a Windows LOGFONT: height in pixels, regular weight, ClearType, then the name in UTF-16
  printf -v logfont '%02x,ff,ff,ff,00,00,00,00,00,00,00,00,00,00,00,00,90,01,00,00,00,00,00,01,00,00,05,00' \
    $((256 - (size * 96 + 36) / 72))
  for ((i = 0; i < 32; i++)); do
    hex=00
    ((i < ${#font})) && printf -v hex '%02x' "'${font:i:1}"
    logfont+=",$hex,00"
  done

  # Fusion is Qt's own style, which looks the same everywhere. Wine does not pass on
  # variables that start with QT_, so it is set here.
  printf '%s\r\n' 'Windows Registry Editor Version 5.00' '' \
    '[HKEY_CURRENT_USER\Environment]' '"QT_STYLE_OVERRIDE"="fusion"' '' \
    '[HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize]' \
    "\"AppsUseLightTheme\"=dword:0000000$light" "\"SystemUsesLightTheme\"=dword:0000000$light" '' \
    '[HKEY_CURRENT_USER\Control Panel\Colors]' \
    '"ActiveBorder"="180 180 180"' '"AppWorkspace"="171 171 171"' '"Background"="0 0 0"' \
    '"ButtonAlternateFace"="240 240 240"' '"ButtonDkShadow"="105 105 105"' '"ButtonFace"="240 240 240"' \
    '"ButtonHilight"="255 255 255"' '"ButtonLight"="227 227 227"' '"ButtonShadow"="160 160 160"' \
    '"ButtonText"="0 0 0"' '"GrayText"="109 109 109"' '"Hilight"="0 120 215"' '"HilightText"="255 255 255"' \
    '"HotTrackingColor"="0 102 204"' '"InactiveBorder"="244 247 252"' '"InfoText"="0 0 0"' \
    '"InfoWindow"="255 255 225"' '"Menu"="240 240 240"' '"MenuBar"="240 240 240"' '"MenuHilight"="0 120 215"' \
    '"MenuText"="0 0 0"' '"Scrollbar"="200 200 200"' '"Window"="255 255 255"' '"WindowFrame"="100 100 100"' \
    '"WindowText"="0 0 0"' '' \
    '[HKEY_LOCAL_MACHINE\Software\Microsoft\Windows NT\CurrentVersion\FontSubstitutes]' \
    "\"MS Shell Dlg\"=\"$font\"" "\"MS Shell Dlg 2\"=\"$font\"" "\"Segoe UI\"=\"$font\"" '' \
    '[HKEY_CURRENT_USER\Control Panel\Desktop\WindowMetrics]'
  for key in CaptionFont IconFont MenuFont MessageFont SmCaptionFont StatusFont; do
    printf '%s\r\n' "\"$key\"=hex:$logfont"
  done
  printf '%s\r\n' '' '[HKEY_CURRENT_USER\Control Panel\Desktop]' '"FontSmoothing"="2"' \
    '"FontSmoothingType"=dword:00000002' '"FontSmoothingGamma"=dword:000003e8' \
    "\"FontSmoothingOrientation\"=dword:0000000$([[ $order == bgr ]] && echo 0 || echo 1)" ''
}

# Studio can write here, and could have put links to somewhere else in place of these.
for file in "$data/retrobrick-studio"/{desktop.reg,.runtime,.steam,prefix} "$data/retrobrick-studio/.steam"/*; do
  [[ -L $file ]] && rm -f "$file"
done
mkdir -p "$data/retrobrick-studio"/{.runtime,.steam,prefix}
rm -f "$data/retrobrick-studio/desktop.reg"
(set -o noclobber; desktop_settings > "$data/retrobrick-studio/desktop.reg")

# Proton and the runtime lock files in their own folders, so they get throwaway
# copy-on-write views and the real ones stay untouched.
options=(--overlay-src "$proton" --tmp-overlay /opt/proton)
run=()
if [[ -n $runtime ]]; then
  run=(/opt/runtime/run --)
  options+=(--overlay-src "$runtime" --tmp-overlay /opt/runtime)
fi
# The runtime's own scripts use these.
for program in env readlink true; do
  options+=(--ro-bind "/usr/bin/$program" "/usr/bin/$program")
done
# Proton needs these Steam libraries; the rest of Steam, and its login, stay hidden.
for dir in linux64:sdk64 linux32:sdk32 legacycompat:legacycompat; do
  options+=(--ro-bind-try "${steams[0]:-}/${dir%:*}" "/home/player/.steam/${dir#*:}")
done

# The runtime makes a fresh copy of itself, and warns about each file it cannot hard link.
exec 2> >(grep --line-buffered -v "^pressure-vessel-wrap.* W: " >&2)

# Proton names its windows steam_app_$SteamAppId, which the desktop entry matches.
# shellcheck disable=SC2016
exec /usr/lib/retrobrick-studio/sandbox retrobrick-studio wayland \
  --ro-bind /opt/retrobrick-studio /opt/retrobrick-studio \
  "${options[@]}" \
  --setenv PROTON_ENABLE_WAYLAND 1 \
  --setenv STEAM_COMPAT_DATA_PATH /home/player/prefix \
  --setenv STEAM_COMPAT_INSTALL_PATH /opt/retrobrick-studio \
  --setenv STEAM_COMPAT_CLIENT_INSTALL_PATH /home/player/.steam \
  --setenv STEAM_COMPAT_TOOL_PATHS /opt/proton:/opt/runtime \
  --setenv PRESSURE_VESSEL_VARIABLE_DIR /home/player/.runtime \
  --setenv STEAM_COMPAT_APP_ID 0 \
  --setenv SteamAppId retrobrick-studio --setenv SteamGameId retrobrick-studio \
  --setenv WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS "--in-process-gpu --use-angle=vulkan" \
  -- "${run[@]}" /bin/bash -c '
    if [[ $(< ~/desktop.reg) != "$(cat ~/desktop.applied 2> /dev/null)" ]]; then
      /opt/proton/proton run regedit.exe /S "Z:\\home\\player\\desktop.reg" && cp ~/desktop.reg ~/desktop.applied
    fi
    exec /opt/proton/proton run "$@"' bash /opt/retrobrick-studio/RetrobrickStudioBeta.exe "${args[@]}"
