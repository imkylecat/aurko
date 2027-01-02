#!/usr/bin/env bash
# Runs an untrusted program with its own display, network, process list and home.
#
#   sandbox name wayland|x11 [bwrap options] -- command [arguments]
#
# With wayland, its windows are ordinary windows on the desktop. With x11, it gets
# an X server to itself, which is one window.
#
# The program can use the graphics card, play sound, listen to the microphone and
# reach the internet. It cannot see the real home folder, the clipboard, other
# programs and their windows, services on this computer, or the local network. It
# is stopped when its folder passes 20 GB.
set -euo pipefail

self=$(realpath -- "$0")
here=${self%/*}
stage=start
if [[ $1 == --stage=* ]]; then
  stage=${1#*=}
  shift
fi
name=$1
mode=$2
shift 2

data="${XDG_DATA_HOME:-$HOME/.local/share}/$name"
wayland="${WAYLAND_DISPLAY:-wayland-0}"
[[ $wayland == /* ]] || wayland="$XDG_RUNTIME_DIR/$wayland"
pulse="$XDG_RUNTIME_DIR/pulse/native"
sound=/tmp/sound
display=/tmp/display
uid=1000
user=player
home=/home/$user
host=desktop
disk_limit=$((20 * 1024 * 1024)) # KiB

die() {
  echo "$name: $1" >&2
  exit 1
}

# Disk space used by the program in KiB, including files it deleted but still has open.
disk_used() {
  local total=0 links blocks
  read -r total _ < <(du -sk "$data" 2> /dev/null) || true
  while read -r links blocks; do
    [[ $links == 0 ]] && total=$((total + blocks / 2))
  done < <(find /proc/[0-9]*/fd -lname '*(deleted)' -exec stat -Lc '%h %b' {} + 2> /dev/null)
  echo "$total"
}

# Writes one of our own files in the program's folder. The program could have put a link
# to somewhere else in its place, so this never follows one. While the program runs, it
# only gets to read these files, and cannot replace them.
own_files=(.machine-id desktop.reg log.txt)
write_own() {
  [[ -d $data && ! -L $data ]] || die "$data is not a folder"
  rm -f "$data/$1" && (set -o noclobber; cat > "$data/$1") || die "cannot write $data/$1"
}

notify() {
  echo "$name: $1" >&2
  timeout 5 notify-send --app-name="$name" --icon=dialog-warning "$name" "$1" 2> /dev/null || true
}

# What every jail needs, with no privileges and nothing of the user's.
base=(
  --unshare-user --uid $uid --gid $uid --unshare-pid --unshare-uts --unshare-cgroup
  --cap-drop ALL --new-session --die-with-parent --clearenv
  --symlink usr/bin /bin --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64
  --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --ro-bind-try /etc/fonts /etc/fonts
  --proc /proc --dev /dev --size $((4 << 30)) --tmpfs /tmp
  --setenv PATH /usr/bin --setenv LANG "${LANG:-C.UTF-8}"
)

# The graphics cards, without the other hardware or the serial numbers of the monitors.
graphics=(
  --ro-bind-try /etc/drirc /etc/drirc --ro-bind-try /etc/glvnd /etc/glvnd
  --ro-bind-try /etc/vulkan /etc/vulkan
)
for device in /dev/nvidia*; do
  [[ -e $device ]] && graphics+=(--dev-bind "$device" "$device")
done
for node in /sys/class/drm/card*[0-9] /sys/class/drm/renderD*; do
  [[ -e $node/device && ${node##*/} != *-* ]] || continue
  device=$(realpath "$node/device")
  if [[ " ${graphics[*]} " != *" $device "* ]]; then
    graphics+=(--ro-bind "$device" "$device")
    for connector in "$device"/drm/card*/card*-*; do
      [[ -d $connector ]] && graphics+=(--tmpfs "$connector")
    done
  fi
  path=$(realpath "$node")
  graphics+=(--symlink "../..${path#/sys}" "/sys/dev/char/$(< "$node/dev")")
done

case $stage in
start)
  ((EUID != 0)) || die "refusing to run as root"
  [[ -S $wayland ]] || die "this needs a Wayland session"
  mkdir -p "$data"
  # A machine ID of its own, which also marks the folder as ours for the cleanup on uninstall.
  [[ ! -L $data/.machine-id && $(cat "$data/.machine-id" 2> /dev/null) =~ ^[0-9a-f]{32}$ ]] ||
    tr -d - < /proc/sys/kernel/random/uuid | write_own .machine-id
  [[ -L $data/desktop.reg ]] && die "$data/desktop.reg is a link, which should not be there"
  rm -f "$data/.sandbox" # the marker of earlier versions

  # Keeps a hostile program from using up all process numbers.
  exec systemd-run --user --scope --quiet --collect --property TasksMax=4096 \
    -- "$self" --stage=network "$name" "$mode" "$@"
  ;;

network)
  # An ordinary home network, in a range that leads nowhere on the real one.
  internet=$(ip -4 route get 1.1.1.1 2> /dev/null | grep -o 'via [^ ]* dev [^ ]*') || true
  for subnet in 192.168.1 192.168.0 192.168.178 192.168.50 172.20.10 none; do
    [[ $subnet != none ]] || die "no free private network range"
    [[ $(ip -4 route get "$subnet.1" 2> /dev/null | grep -o 'via [^ ]* dev [^ ]*') == "$internet" ]] && break
  done
  # Nothing is forwarded in either direction, and no address maps to this computer.
  exec pasta --quiet --config-net --ipv4-only --ns-ifname eth0 \
    --address "$subnet.23" --netmask 24 --gateway "$subnet.1" --dns-forward "$subnet.1" \
    --no-map-gw --map-guest-addr none --tcp-ports none --udp-ports none --tcp-ns none --udp-ns none \
    -- "$self" --stage=routes "$name" "$mode" "$@"
  ;;

routes)
  # The router only answers DNS, and every other private address is out of reach.
  read -r _ _ router _ < <(ip -4 route show default)
  ip route add "$router" dev eth0
  ip route flush proto kernel dev eth0
  for net in 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do
    ip route add unreachable "$net"
  done
  ip rule add pref 100 to "$router" ipproto udp dport 53 lookup main
  ip rule add pref 100 to "$router" ipproto tcp dport 53 lookup main
  ip rule add pref 200 to "$router" prohibit
  # no sending spam
  for port in 25 465 587; do
    ip rule add pref 300 ipproto tcp dport $port prohibit
  done
  # The program and its display server draw through shared memory, so they share
  # one private IPC namespace.
  exec bwrap --unshare-user --uid $uid --gid $uid --unshare-ipc --unshare-pid --die-with-parent \
    --dev-bind / / --proc /proc --tmpfs /tmp \
    -- "$self" --stage=session "$name" "$mode" "$@"
  ;;

session)
  # Everything on the screen goes through a filter, which hides the clipboard, screen
  # capture and all else that reaches beyond the program's own windows.
  title=()
  [[ $mode == x11 ]] && title=("$(sed -n 's/^Name=//p' "/usr/share/applications/$name.desktop")")
  mkdir "$display"
  bwrap "${base[@]}" --ro-bind /usr /usr --unshare-net --unshare-ipc \
    --ro-bind "$here/wayland-filter" /run/wayland-filter \
    --bind "$display" /run/display --ro-bind "$wayland" /run/wayland \
    --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /tmp --remount-ro / \
    -- /run/wayland-filter /run/wayland /run/display/wayland "$name" "${title[@]}" < /dev/null &
  screen=$!
  ready="$display/wayland"

  # X11 programs can read and control each other, so this one gets an X server to
  # itself. It starts at four fifths of the smallest monitor.
  if [[ $mode == x11 ]]; then
    for _ in {1..250}; do [[ -S $ready ]] && break; sleep 0.02; done
    size=$(head -qn 1 /sys/class/drm/card*-*/modes 2> /dev/null | sort -V | head -n 1)
    [[ $size =~ ^([0-9]+)x([0-9]+)$ ]] || size=1920x1080
    size="$((${size%x*} * 4 / 5))x$((${size#*x} * 4 / 5))"
    mkdir -p -m 1777 /tmp/.X11-unix
    bwrap "${base[@]}" --ro-bind /usr /usr "${graphics[@]}" --dev-bind-try /dev/dri /dev/dri --unshare-net \
      --bind /tmp/.X11-unix /tmp/.X11-unix --ro-bind "$ready" /run/wayland \
      --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /tmp --setenv WAYLAND_DISPLAY /run/wayland \
      --remount-ro / \
      -- Xwayland :0 -geometry "$size" -decorate -noreset -br -ac -nolisten tcp &> /dev/null < /dev/null &
    screen=$!
    ready=/tmp/.X11-unix/X0
  fi

  # The same goes for sound.
  if [[ -S $pulse ]]; then
    mkdir "$sound"
    bwrap "${base[@]}" --ro-bind /usr /usr --unshare-net --unshare-ipc \
      --bind "$sound" /run/sound --ro-bind "$pulse" /run/pulse \
      --ro-bind "$here/sound.conf" /run/sound.conf --ro-bind "$here/sound.sh" /run/sound.sh \
      --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /run/sound --setenv PULSE_SERVER unix:/run/pulse \
      --remount-ro / \
      -- /bin/bash /run/sound.sh &> /dev/null < /dev/null &
  fi

  for _ in {1..250}; do
    [[ -S $ready ]] && [[ ! -d $sound || -S $sound/pipewire-0 ]] && break
    sleep 0.02
  done
  [[ -S $ready ]] || { notify "Cannot open a window on this desktop."; exit 1; }

  # Stops the program when its folder is full. Someone who is over the limit can
  # still start it, with a little room to work in, to clean up.
  used=$(disk_used)
  if ((used > disk_limit)); then
    notify "Its folder holds more than 20 GB. Please delete files you no longer need: $data"
    disk_limit=$((used + 1024 * 1024))
  fi
  while sleep 1; do
    (($(disk_used) < disk_limit)) || break
  done &
  disk=$!

  # Closing the window ends the program, and the other way around. Files are limited to
  # 4 GB each, and a core size of 1 byte keeps crashes away from the system's crash handler.
  # What it prints goes to a log, for when something goes wrong, without sign-in tickets.
  write_own log.txt < /dev/null
  exec 9>> "$data/log.txt"
  exec 8> >(sed -uE 's/[0-9A-Za-z+\/_.=-]{60,}/(removed)/g' | { head -c 5000000 >&9; cat > /dev/null; })
  logger=$!
  exec 9>&-
  prlimit --fsize=$((4 << 30)) --core=1 "$self" --stage=jail "$name" "$mode" "$@" <&0 >&8 2>&1 8>&- &
  program=$!
  exec 8>&-
  code=0
  wait -n -p ended "$screen" "$disk" "$program" || code=$?
  [[ $ended == "$program" ]] && wait "$logger"
  if [[ $ended == "$disk" ]]; then
    notify "Stopped, because its folder passed the 20 GB limit. Nothing was deleted: $data"
    exit 1
  fi
  # 128 + the number of a signal that stands for a crash
  case $code in
    132 | 134 | 135 | 136 | 139) notify "It crashed. What it printed before that is in $data/log.txt" ;;
  esac
  exit $code
  ;;

jail)
  run=/run/user/$uid
  read -r _ _ router _ < <(ip -4 route show default)
  args=(
    "${base[@]}" "${graphics[@]}" --hostname $host
    --size $((4 << 30)) --tmpfs /dev/shm --size $((1 << 30)) --tmpfs /var/tmp
    --size $((1 << 28)) --perms 0700 --tmpfs "$run" --bind "$data" $home --chdir $home
    --ro-bind /usr/lib /usr/lib --ro-bind-try /usr/lib32 /usr/lib32
    --symlink lib /usr/lib64 --symlink bin /usr/sbin
    --ro-bind-try /sys/devices/system/cpu /sys/devices/system/cpu
    --setenv HOME $home --setenv USER $user --setenv LOGNAME $user --setenv SHELL /bin/sh
    --setenv XDG_RUNTIME_DIR "$run"
  )
  programs=(bash sh sleep pactl pipewire-pulse)
  if [[ $mode == x11 ]]; then
    programs+=(openbox)
    args+=(
      --ro-bind /tmp/.X11-unix/X0 /tmp/.X11-unix/X0 --setenv DISPLAY :0
      --ro-bind "$here/openbox.xml" /etc/xdg/openbox/rc.xml
    )
  else
    args+=(--ro-bind "$display/wayland" "$run/wayland-0" --setenv WAYLAND_DISPLAY wayland-0)
  fi
  # Libraries are all there, but only the programs and data that are needed.
  for file in "${programs[@]}"; do
    args+=(--ro-bind "/usr/bin/$file" "/usr/bin/$file")
  done
  for file in X11 alsa ca-certificates drirc.d egl fontconfig fonts gcc glib-2.0 glvnd gtk-3.0 \
    icons/Adwaita icons/default icons/hicolor libdrm mime p11-kit pipewire themes/Clearlooks themes/Default \
    vulkan webkitgtk-4.1 zoneinfo; do
    args+=(--ro-bind-try "/usr/share/$file" "/usr/share/$file")
  done
  for device in /dev/dri/renderD*; do
    [[ -e $device ]] && args+=(--dev-bind "$device" "$device")
  done
  [[ -e /dev/ntsync ]] && args+=(--dev-bind /dev/ntsync /dev/ntsync)
  [[ -S $sound/pipewire-0 ]] && args+=(--ro-bind "$sound/pipewire-0" "$run/pipewire-0")
  for file in alsa ca-certificates gtk-3.0 ld.so.conf ld.so.conf.d localtime pkcs11 pulse ssl; do
    args+=(--ro-bind-try "/etc/$file" "/etc/$file")
  done

  exec 11< <(echo "$user:x:$uid:$uid::$home:/bin/sh") 12< <(echo "$user:x:$uid:") \
    13< <(echo "nameserver $router") 14< <(echo "127.0.0.1 localhost $host") \
    15< <(printf '%s\n' "passwd: files" "group: files" "hosts: files dns") \
    16< "$data/.machine-id" 17< "$here/seccomp.bpf"
  args+=(
    --file 11 /etc/passwd --file 12 /etc/group
    --file 13 /etc/resolv.conf --file 14 /etc/hosts
    --file 15 /etc/nsswitch.conf --file 16 /etc/machine-id
    --seccomp 17
  )

  for file in "${own_files[@]}"; do
    [[ -f $data/$file && ! -L $data/$file ]] && args+=(--ro-bind "$data/$file" "$home/$file")
  done

  nested=1
  while (($#)) && [[ $1 != -- ]]; do
    [[ $1 == --disable-userns ]] && nested=0
    args+=("$1")
    shift
  done
  shift
  # Details about this computer. The kernel refuses nested containers when these are covered.
  if ((!nested)); then
    for file in cmdline config.gz modules partitions version; do
      [[ -e /proc/$file ]] && args+=(--ro-bind /dev/null "/proc/$file")
    done
  fi
  # Everything outside the home and temporary folders is read-only.
  # The options go through a file descriptor and the environment is emptied, since the
  # program can read both from its parent process.
  # shellcheck disable=SC2016
  exec 18< <(printf '%s\0' "${args[@]}" --remount-ro /)
  exec env -i /usr/bin/bwrap --args 18 -- /bin/bash -c '
    [[ -n ${DISPLAY:-} ]] && openbox --sm-disable &> /dev/null &
    if [[ -S $XDG_RUNTIME_DIR/pipewire-0 ]]; then
      pipewire-pulse &> /dev/null &
      for i in {1..100}; do
        info=$(pactl info 2> /dev/null)
        [[ $info == *"Default Sink: sink-"* ]] && [[ $i -gt 50 || $info == *"Default Source: source-"* ]] && break
        sleep 0.02
      done
    fi
    exec "$@"' bash "$@"
  ;;
esac
