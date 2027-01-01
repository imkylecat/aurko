#!/usr/bin/env bash
# Runs an untrusted program with its own display, network, process list and home.
#
#   sandbox name [bwrap options] -- command [arguments]
#
# The program can use the graphics card, play sound, listen to the microphone and
# reach the internet. It cannot see the real home folder, the clipboard, other
# programs and their windows, services on this computer, or the local network.
set -euo pipefail

self=$(realpath -- "$0")
here=${self%/*}
stage=start
if [[ $1 == --stage=* ]]; then
  stage=${1#*=}
  shift
fi
name=$1
shift

data="${XDG_DATA_HOME:-$HOME/.local/share}/$name"
wayland="${WAYLAND_DISPLAY:-wayland-0}"
[[ $wayland == /* ]] || wayland="$XDG_RUNTIME_DIR/$wayland"
pulse="$XDG_RUNTIME_DIR/pulse/native"
sound=/tmp/sandbox-sound
uid=1000

die() {
  echo "$name: $1" >&2
  exit 1
}

# What every jail needs: programs and libraries, but no privileges and nothing of the user's.
base=(
  --unshare-user --uid $uid --gid $uid --unshare-pid --unshare-uts --unshare-cgroup
  --cap-drop ALL --new-session --die-with-parent --clearenv
  --ro-bind /usr /usr
  --symlink usr/bin /bin --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64
  --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --ro-bind-try /etc/fonts /etc/fonts
  --proc /proc --dev /dev --tmpfs /tmp
  --setenv PATH /usr/bin --setenv LANG "${LANG:-C.UTF-8}"
)

graphics=(
  --dev-bind-try /dev/dri /dev/dri
  --ro-bind-try /sys/dev/char /sys/dev/char --ro-bind-try /sys/class/drm /sys/class/drm
  --ro-bind-try /etc/drirc /etc/drirc --ro-bind-try /etc/glvnd /etc/glvnd
  --ro-bind-try /etc/vulkan /etc/vulkan
)
for device in /dev/nvidia*; do
  [[ -e $device ]] && graphics+=(--dev-bind "$device" "$device")
done
for device in /sys/devices/pci*; do
  graphics+=(--ro-bind "$device" "$device")
done

case $stage in
start)
  ((EUID != 0)) || die "refusing to run as root"
  [[ -S $wayland ]] || die "this needs a Wayland session"
  mkdir -p "$data"
  # marks the folder as ours, for the cleanup on uninstall
  touch "$data/.sandbox"

  # Keeps a runaway or hostile program from using up memory or process numbers.
  exec systemd-run --user --scope --quiet --collect \
    --property MemoryMax=50% --property MemorySwapMax=1G --property TasksMax=4096 \
    -- "$self" --stage=network "$name" "$@"
  ;;

network)
  # Nothing is forwarded in either direction, and no address maps to this computer.
  exec pasta --quiet --config-net --ipv4-only \
    --address 10.0.2.15 --netmask 24 --gateway 10.0.2.2 --dns-forward 10.0.2.3 \
    --no-map-gw --map-guest-addr none --tcp-ports none --udp-ports none --tcp-ns none --udp-ns none \
    -- "$self" --stage=routes "$name" "$@"
  ;;

routes)
  for net in 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do
    ip route add unreachable "$net"
  done
  # The program and its display server draw through shared memory, so they share
  # one private IPC namespace.
  exec bwrap --unshare-user --uid $uid --gid $uid --unshare-ipc --unshare-pid --die-with-parent \
    --dev-bind / / --proc /proc --tmpfs /tmp \
    -- "$self" --stage=session "$name" "$@"
  ;;

session)
  # X11 programs can read and control each other, so this one gets an X server to
  # itself. That server is one ordinary window, and does not share the clipboard (-clipboard would). It
  # starts at four fifths of the smallest monitor.
  size=$(head -qn 1 /sys/class/drm/card*-*/modes 2> /dev/null | sort -V | head -n 1)
  [[ $size =~ ^([0-9]+)x([0-9]+)$ ]] || size=1920x1080
  size="$((${size%x*} * 4 / 5))x$((${size#*x} * 4 / 5))"
  mkdir -p -m 1777 /tmp/.X11-unix
  bwrap "${base[@]}" "${graphics[@]}" --unshare-net \
    --bind /tmp/.X11-unix /tmp/.X11-unix --ro-bind "$wayland" /run/wayland \
    --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /tmp --setenv WAYLAND_DISPLAY /run/wayland \
    --remount-ro / \
    -- Xwayland :0 -geometry "$size" -decorate -noreset -br -ac -nolisten tcp &> /dev/null < /dev/null &
  display=$!

  # The same goes for sound: one speaker and one microphone, from a server of its own.
  if [[ -S $pulse ]]; then
    mkdir "$sound"
    # shellcheck disable=SC2016
    bwrap "${base[@]}" --unshare-net --unshare-ipc \
      --bind "$sound" /run/sound --ro-bind "$pulse" /run/pulse \
      --ro-bind "$here/sound.conf" /run/sound.conf \
      --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /run/sound --setenv PULSE_SERVER unix:/run/pulse \
      --remount-ro / \
      -- /bin/bash -c 'pipewire -c /run/sound.conf &
        until [[ -S /run/sound/pipewire-0 ]]; do sleep 0.02; done
        exec wireplumber -p policy' &> /dev/null < /dev/null &
  fi

  for _ in {1..250}; do
    [[ -S /tmp/.X11-unix/X0 ]] && [[ ! -d $sound || -S $sound/pipewire-0 ]] && break
    sleep 0.02
  done
  [[ -S /tmp/.X11-unix/X0 ]] || die "the private display did not start"

  # Closing the window ends the program, and the other way around.
  "$self" --stage=jail "$name" "$@" <&0 &
  wait -n "$display" $!
  ;;

jail)
  home=/home/sandbox
  run=/run/user/$uid
  args=(
    "${base[@]}" "${graphics[@]}" --hostname sandbox
    --tmpfs /var/tmp --perms 0700 --tmpfs "$run" --bind "$data" $home --chdir $home
    --ro-bind-try /sys/devices/system/cpu /sys/devices/system/cpu
    --ro-bind /tmp/.X11-unix/X0 /tmp/.X11-unix/X0
    --ro-bind "$here/openbox.xml" /run/openbox.xml
    --setenv HOME $home --setenv USER sandbox --setenv LOGNAME sandbox --setenv SHELL /bin/sh
    --setenv XDG_RUNTIME_DIR "$run" --setenv DISPLAY :0
  )
  [[ -e /dev/ntsync ]] && args+=(--dev-bind /dev/ntsync /dev/ntsync)
  [[ -S $sound/pipewire-0 ]] && args+=(--ro-bind "$sound/pipewire-0" "$run/pipewire-0")
  for file in alsa ca-certificates gtk-3.0 ld.so.conf ld.so.conf.d localtime pulse ssl; do
    args+=(--ro-bind-try "/etc/$file" "/etc/$file")
  done

  exec 11< <(echo "sandbox:x:$uid:$uid::$home:/bin/sh") 12< <(echo "sandbox:x:$uid:") \
    13< <(echo "nameserver 10.0.2.3") 14< <(echo "127.0.0.1 localhost sandbox") \
    15< <(printf '%s\n' "passwd: files" "group: files" "hosts: files dns") \
    16< <(echo 00000000000000000000000000000001) 17< "$here/seccomp.bpf"
  args+=(
    --file 11 /etc/passwd --file 12 /etc/group
    --file 13 /etc/resolv.conf --file 14 /etc/hosts
    --file 15 /etc/nsswitch.conf --file 16 /etc/machine-id
    --seccomp 17
  )

  while (($#)) && [[ $1 != -- ]]; do
    args+=("$1")
    shift
  done
  shift
  # Everything outside the home and temporary folders is read-only.
  # shellcheck disable=SC2016
  exec bwrap "${args[@]}" --remount-ro / -- /bin/bash -c '
    openbox --sm-disable --config-file /run/openbox.xml &> /dev/null &
    if [[ -S $XDG_RUNTIME_DIR/pipewire-0 ]]; then
      pipewire-pulse &> /dev/null &
      for _ in {1..100}; do [[ $(pactl info 2> /dev/null) == *"Default Sink: speaker"* ]] && break; sleep 0.02; done
    fi
    exec "$@"' sandbox "$@"
  ;;
esac
