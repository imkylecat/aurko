#!/usr/bin/env bash
# Runs an untrusted program with its own display, network, process list and home.
#
#   SANDBOX_NAME=name sandbox [bwrap options] -- command [arguments]
#
# The program can use the graphics card, play sound and reach the internet. It
# cannot see the real home folder, other programs and their windows, services on
# this computer, or the local network.
set -euo pipefail

self=$(realpath -- "$0")
data="${XDG_DATA_HOME:-$HOME/.local/share}/$SANDBOX_NAME"
size="${RETROBRICK_SIZE:-1600x900}"
uid=1000
sound=/tmp/sandbox-sound

case "${SANDBOX_STAGE:-start}" in
start)
  ((EUID != 0)) || { echo "refusing to run as root" >&2; exit 1; }
  [[ $size =~ ^[0-9]+x[0-9]+$ ]] || { echo "RETROBRICK_SIZE must look like 1600x900" >&2; exit 1; }
  mkdir -p "$data"
  # marks the folder as ours, for the cleanup on uninstall
  touch "$data/.sandbox"

  SANDBOX_STAGE=network exec "$self" "$@"
  ;;

network)
  # Nothing is forwarded in either direction, and no address maps to this computer.
  SANDBOX_STAGE=display exec pasta --quiet --config-net --ipv4-only \
    --address 10.0.2.15 --netmask 24 --gateway 10.0.2.2 --dns-forward 10.0.2.3 \
    --no-map-gw --map-guest-addr none --tcp-ports none --udp-ports none --tcp-ns none --udp-ns none \
    -- "$self" "$@"
  ;;

display)
  for net in 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do
    ip route add unreachable "$net"
  done

  # X11 programs can read and control each other, so this one gets an X server to
  # itself. They draw through shared memory, so both share one private IPC namespace.
  private=(
    --unshare-user --uid $uid --gid $uid --unshare-ipc --unshare-pid --die-with-parent
    --dev-bind / / --proc /proc --tmpfs /tmp
  )
  if [[ -z ${WAYLAND_DISPLAY:-} && ${DISPLAY:-} =~ ^:([0-9]+) ]]; then
    socket="/tmp/.X11-unix/X${BASH_REMATCH[1]}"
    private+=(--ro-bind "$socket" "$socket")
  fi
  SANDBOX_STAGE=session exec bwrap "${private[@]}" -- "$self" "$@"
  ;;

session)
  # The program gets a sound server to itself as well, which is jailed too.
  pulse="${XDG_RUNTIME_DIR:-}/pulse/native"
  if [[ ${RETROBRICK_AUDIO:-1} == 1 && -S $pulse ]]; then
    mkdir -p "$sound"
    bwrap --unshare-all --die-with-parent --cap-drop ALL --clearenv \
      --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib /lib64 \
      --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --proc /proc --dev /dev --tmpfs /tmp \
      --bind "$sound" /run/sound --ro-bind "$pulse" /run/pulse \
      --ro-bind "${self%/*}/sound.conf" /run/sound.conf --remount-ro / \
      --setenv HOME /tmp --setenv PATH /usr/bin --setenv PIPEWIRE_RUNTIME_DIR /run/sound \
      --setenv XDG_RUNTIME_DIR /run/sound --setenv PULSE_SERVER unix:/run/pulse \
      -- /bin/bash -c 'pipewire -c /run/sound.conf & until [[ -S /run/sound/pipewire-0 ]]; do sleep 0.05; done
        exec wireplumber -p policy' &> /dev/null < /dev/null &
  fi

  read -ra extra <<< "${RETROBRICK_GAMESCOPE_ARGS:-}"
  SANDBOX_STAGE=jail exec gamescope -W "${size%x*}" -H "${size#*x}" -w "${size%x*}" -h "${size#*x}" \
    "${extra[@]}" -- "$self" "$@"
  ;;

jail)
  [[ $DISPLAY =~ ^:([0-9]+) ]] || { echo "no private display" >&2; exit 1; }
  x11="/tmp/.X11-unix/X${BASH_REMATCH[1]}"
  home=/home/sandbox
  run=/run/user/$uid

  args=(
    --unshare-user --uid $uid --gid $uid
    --unshare-pid --unshare-uts --unshare-cgroup --hostname sandbox
    --cap-drop ALL --new-session --die-with-parent --clearenv

    --ro-bind /usr /usr
    --symlink usr/bin /bin --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64
    --proc /proc --dev /dev --tmpfs /tmp --tmpfs /var/tmp
    --perms 0700 --tmpfs "$run"
    --bind "$data" $home --chdir $home

    --dev-bind-try /dev/dri /dev/dri
    --ro-bind-try /sys/dev/char /sys/dev/char
    --ro-bind-try /sys/class/drm /sys/class/drm
    --ro-bind-try /sys/devices/system/cpu /sys/devices/system/cpu

    --ro-bind "$x11" "$x11"

    --setenv HOME $home --setenv USER sandbox --setenv LOGNAME sandbox --setenv SHELL /bin/sh
    --setenv PATH /usr/bin --setenv XDG_RUNTIME_DIR "$run"
    --setenv LANG "${LANG:-C.UTF-8}" --setenv DISPLAY "$DISPLAY"
  )

  for device in /dev/nvidia* /dev/ntsync; do
    [[ -e $device ]] && args+=(--dev-bind "$device" "$device")
  done
  for device in /sys/devices/pci*; do
    args+=(--ro-bind "$device" "$device")
  done
  for file in alsa ca-certificates drirc fonts glvnd gtk-3.0 ld.so.cache ld.so.conf ld.so.conf.d \
    localtime pulse ssl vulkan; do
    args+=(--ro-bind-try "/etc/$file" "/etc/$file")
  done

  start=()
  if [[ -d $sound ]]; then
    for _ in {1..40}; do [[ -S $sound/pipewire-0 ]] && break; sleep 0.05; done
    args+=(--ro-bind "$sound/pipewire-0" "$run/pipewire-0")
    # shellcheck disable=SC2016
    start=(/bin/bash -c 'pipewire-pulse &> /dev/null &
      for _ in {1..40}; do [[ -S $XDG_RUNTIME_DIR/pulse/native ]] && break; sleep 0.05; done
      exec "$@"' sandbox)
  fi

  exec 11< <(echo "sandbox:x:$uid:$uid::$home:/bin/sh") 12< <(echo "sandbox:x:$uid:") \
    13< <(echo "nameserver 10.0.2.3") 14< <(echo "127.0.0.1 localhost sandbox") \
    15< <(printf '%s\n' "passwd: files" "group: files" "hosts: files dns") \
    16< <(echo 00000000000000000000000000000001)
  args+=(
    --file 11 /etc/passwd --file 12 /etc/group
    --file 13 /etc/resolv.conf --file 14 /etc/hosts
    --file 15 /etc/nsswitch.conf --file 16 /etc/machine-id
  )

  while (($#)) && [[ $1 != -- ]]; do
    args+=("$1")
    shift
  done
  # Everything outside the home and temporary folders is read-only.
  shift
  exec bwrap "${args[@]}" --remount-ro / -- "${start[@]}" "$@"
  ;;
esac
