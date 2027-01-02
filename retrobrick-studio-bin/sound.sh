#!/usr/bin/env bash
# The sandboxed program's own sound server, in a jail of its own. It has the same
# speakers and microphones as the real one, and follows its defaults. Other
# programs, their streams and recordings of the speakers are not passed on.
#
# PULSE_SERVER is the real server here, and XDG_RUNTIME_DIR holds the new one.
set -uo pipefail
export LC_ALL=C

pipewire -c /run/sound.conf &
until [[ -S $XDG_RUNTIME_DIR/pipewire-0 ]]; do sleep 0.02; done
wireplumber -p policy &

declare -A tunnels=()

# The real names hold serial numbers, so devices get a name that only stays the same.
id_of() {
  local sum
  read -r sum _ < <(md5sum <<< "$2")
  echo "$1-${sum::12}"
}

# Prints kind, name and description, without the recordings of speakers.
devices() {
  local kind
  for kind in sink source; do
    pactl list "${kind}s" | awk -v kind=$kind '
      function flush() { if (name != "") print kind "\t" name "\t" text; name = "" }
      /^(Sink|Source) #/ { flush() }
      /^\tName: / { name = $2 }
      /^\tDescription: / { text = substr($0, index($0, ": ") + 2); gsub(/["\\{}\[\]]/, "", text) }
      /^\tMonitor of Sink: / && $4 != "n/a" { name = "" }
      END { flush() }'
  done
}

update() {
  local kind name text id default
  local -A present=()
  while IFS=$'\t' read -r kind name text; do
    id=$(id_of "$kind" "$name")
    present[$id]=1
    [[ -n ${tunnels[$id]:-} ]] && kill -0 "${tunnels[$id]}" 2> /dev/null && continue
    printf '%s\n' \
      'context.properties = { support.dbus = false }' \
      'context.spa-libs = {' \
      '  audio.convert.* = audioconvert/libspa-audioconvert' \
      '  support.* = support/libspa-support' \
      '}' \
      'context.modules = [' \
      '  { name = libpipewire-module-protocol-native }' \
      '  { name = libpipewire-module-client-node }' \
      '  { name = libpipewire-module-adapter }' \
      '  { name = libpipewire-module-pulse-tunnel' \
      '    args = {' \
      "      tunnel.mode = $kind" \
      "      target.object = \"$name\"" \
      '      pulse.latency = 50' \
      '      reconnect.interval.ms = 1000' \
      "      stream.props = { node.name = \"$id\" node.description = \"$text\" }" \
      '    }' \
      '  }' \
      ']' > "/tmp/$id.conf"
    pipewire -c "/tmp/$id.conf" &
    tunnels[$id]=$!
  done < <(devices)

  for id in "${!tunnels[@]}"; do
    [[ -n ${present[$id]:-} ]] && continue
    kill "${tunnels[$id]}" 2> /dev/null
    unset "tunnels[$id]"
  done

  for kind in sink source; do
    default=$(id_of $kind "$(pactl "get-default-$kind")")
    [[ -n ${present[$default]:-} ]] &&
      pw-metadata 0 "default.configured.audio.$kind" "{ \"name\": \"$default\" }" Spa:String:JSON
  done
}

while :; do
  update
  while read -r event; do
    [[ $event == *" on server"* || $event == *"'new' on s"[io][nu][kr]*" #"* || $event == *"'remove' on s"[io][nu][kr]*" #"* ]] || continue
    [[ $event == *-input* || $event == *-output* ]] && continue
    # several usually come at once
    while read -r -t 0.3 _; do :; done
    update
  done < <(pactl subscribe)
  sleep 1
done
