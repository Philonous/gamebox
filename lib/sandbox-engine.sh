# gamebox sandbox engine.
#
# Shared by the wrappers that mkSandboxedApp generates and by the vpn-sandbox
# CLI. The caller sets the SB_* variables below, then this code builds the
# bubblewrap argv and execs the app (optionally inside a VPN netns).
#
# Required:
#   SB_CMD          argv to run inside the sandbox (array)
# Optional:
#   SB_MOUNT        "SRC[:DEST]" read-write binds, source created if missing
#   SB_RO_MOUNT     "SRC[:DEST]" read-only binds, missing source is an error
#   SB_RO_MOUNT_TRY "SRC[:DEST]" read-only binds, missing source is skipped
#   SB_ENV          "NAME=VALUE" pairs set inside the sandbox (array)
#   SB_PASS_ENV     host env var names to forward if they are set (array)
#   SB_BWRAP_EXTRA  extra raw bwrap arguments (array)
#   SB_PATH         PATH inside the sandbox
#   SB_HOME         home dir inside the sandbox, and what "$HOME" in a DEST
#                   means                                 (default /home/user)
#   SB_GUI          1/0 X11 + Wayland access              (default 1)
#   SB_AUDIO        1/0 PipeWire/Pulse access             (default $SB_GUI)
#   SB_GPU          1/0 GPU: /dev/dri, /dev/nvidia*, and
#                   the driver userspace                 (default $SB_GUI)
#   SB_NET          1/0 network at all                    (default 1)
#   SB_FHS          1/0 ro-bind the host's /bin, /usr/bin,
#                   /lib, /lib32, /lib64 where they exist  (default 1)
#   SB_SH           host path bound at /bin/sh, empty = leave it out
#   SB_ENV_EXE      host path bound at /usr/bin/env, empty = leave it out
#   SB_VPN_PROVIDER vopono provider, empty = no VPN       (default empty)
#   SB_VPN_SERVER   vopono server/location prefix
#   SB_BWRAP        path to bwrap                          (default: on PATH)

[[ ${SB_CMD+x}          ]] || { echo "sandbox: SB_CMD is unset" >&2; exit 1; }
[[ ${SB_MOUNT+x}        ]] || SB_MOUNT=()
[[ ${SB_RO_MOUNT+x}     ]] || SB_RO_MOUNT=()
[[ ${SB_RO_MOUNT_TRY+x} ]] || SB_RO_MOUNT_TRY=()
[[ ${SB_ENV+x}          ]] || SB_ENV=()
[[ ${SB_PASS_ENV+x}     ]] || SB_PASS_ENV=(LANG LC_ALL TERM)
[[ ${SB_BWRAP_EXTRA+x}  ]] || SB_BWRAP_EXTRA=()

: "${SB_PATH:=/run/current-system/sw/bin:/bin}"
: "${SB_HOME:=/home/user}"
: "${SB_GUI:=1}"
: "${SB_AUDIO:=$SB_GUI}"
: "${SB_GPU:=$SB_GUI}"
: "${SB_NET:=1}"
: "${SB_FHS:=1}"
: "${SB_SH:=}"
: "${SB_ENV_EXE:=}"
: "${SB_VPN_PROVIDER:=}"
: "${SB_VPN_SERVER:=}"
: "${SB_BWRAP:=$(command -v bwrap || echo bwrap)}"

if [[ -n "$SB_VPN_PROVIDER" && "$SB_NET" -eq 0 ]]; then
  echo "sandbox: a VPN was requested but networking is disabled" >&2
  exit 1
fi

# Map a host path to its location inside the sandbox: anything under the host
# $HOME lands at the same relative path under the sandbox home (so ~/Downloads
# shows up as ~/Downloads inside), everything else keeps its absolute path.
# This is what a mount spec with no explicit DEST falls back to.
sandbox_dest() {
  local abs
  abs="$(realpath -m "$1")"
  case "$abs" in
    "$HOME") printf '%s\n' "$SB_HOME" ;;
    "$HOME"/*) printf '%s\n' "$SB_HOME/${abs#"$HOME"/}" ;;
    *) printf '%s\n' "$abs" ;;
  esac
}

# --- a minimal passwd/group --------------------------------------------------
# getpwuid() has to resolve or apps abort outright ("uid not found: 1000").
# Binding the host's /etc/passwd would hand the sandbox every account name on
# the machine, so generate a one-user file instead. It has to be a real file on
# the host rather than bwrap's --file FD: with a VPN the whole invocation runs
# under vopono's sudo, which closes inherited descriptors.
sb_uid="$(id -u)"
sb_gid="$(id -g)"
sb_etc="${XDG_RUNTIME_DIR:-/tmp}/gamebox-etc-$sb_uid"
mkdir -p "$sb_etc"
chmod 700 "$sb_etc"
# The uid is the real one: bwrap maps it through unchanged, so a made-up number
# here would not match the uid the app actually runs as. The shell field points
# at /bin/sh, which SB_SH/SB_FHS below actually put there.
printf 'user:x:%s:%s:user:%s:/bin/sh\nnobody:x:65534:65534:nobody:/:/bin/sh\n' \
  "$sb_uid" "$sb_gid" "$SB_HOME" > "$sb_etc/passwd"
printf 'user:x:%s:\nnogroup:x:65534:\n' "$sb_gid" > "$sb_etc/group"

# --- base bubblewrap sandbox -------------------------------------------------
# --unshare-all drops us into fresh namespaces. With a VPN, --share-net RE-JOINS
# the netns vopono set up, so the tunnel stays reachable but nothing else does.
bwrap_args=(
  --unshare-all
  --cap-drop ALL
  --die-with-parent
  --new-session
  --clearenv
  --setenv PATH "$SB_PATH"
  --setenv HOME "$SB_HOME"
  --setenv USER user
  --proc /proc
  --dev /dev
  --tmpfs /tmp
  --tmpfs /home
  --dir "$SB_HOME"
  --ro-bind /nix/store /nix/store
  --ro-bind-try /run/current-system/sw /run/current-system/sw
  --ro-bind-try /etc/resolv.conf /etc/resolv.conf
  --ro-bind-try /etc/ssl /etc/ssl
  --ro-bind-try /etc/static/ssl /etc/static/ssl
  --ro-bind-try /etc/fonts /etc/fonts
  --ro-bind-try /etc/static/fonts /etc/static/fonts
  --ro-bind-try /etc/machine-id /etc/machine-id
  # The synthesised account database from above, not the host's.
  --ro-bind "$sb_etc/passwd" /etc/passwd
  --ro-bind "$sb_etc/group" /etc/group
  # Timezones and name resolution. Every program wants these, they are the same
  # on every machine, and they say nothing about who you are.
  --ro-bind-try /etc/localtime /etc/localtime
  --ro-bind-try /etc/zoneinfo /etc/zoneinfo
  --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf
  --ro-bind-try /etc/hosts /etc/hosts
  --ro-bind-try /etc/os-release /etc/os-release
  # Hardware topology. Anything that enumerates devices reads it: the Vulkan
  # loader, libdrm, udev, SDL's gamepad code -- and pressure-vessel (Proton,
  # umu) binds /sys itself and dies outright without it. These are the five
  # subtrees flatpak exposes; the rest of /sys (kernel, module, firmware, fs)
  # stays hidden.
  --ro-bind-try /sys/block /sys/block
  --ro-bind-try /sys/bus /sys/bus
  --ro-bind-try /sys/class /sys/class
  --ro-bind-try /sys/dev /sys/dev
  --ro-bind-try /sys/devices /sys/devices
  --chdir "$SB_HOME"
)

[[ "$SB_NET" -eq 1 ]] && bwrap_args+=( --share-net )

# --- /bin, /lib and friends --------------------------------------------------
# Prebuilt binaries hardcode these: the ELF interpreter lives at
# /lib64/ld-linux-x86-64.so.2, scripts start with #!/bin/bash, and neither goes
# looking on PATH. On NixOS the whole lot is a few symlinks into the store (or
# absent, unless programs.nix-ld is on); on another distro it is most of the
# system -- read-only, but visible, so SB_FHS=0 if that matters more than
# running foreign binaries.
if [[ "$SB_FHS" -eq 1 ]]; then
  for d in /bin /usr/bin /lib /lib32 /lib64; do
    bwrap_args+=( --ro-bind-try "$d" "$d" )
  done
fi

# The two the store can supply itself, so a `#!/bin/sh` or `#!/usr/bin/env`
# shebang resolves even with no host /bin. bwrap creates the target file, but
# ONLY in its own tmpfs root: binding one over a path inside a read-only bind
# fails outright ("Can't create file at /bin/sh"), so where the FHS bind above
# already covers the path, leave it alone -- it is the host's /bin/sh, which on
# NixOS is this same bash anyway.
sb_add_shim() {
  local exe="$1" dest="$2"
  [[ -n "$exe" ]] || return 0
  [[ "$SB_FHS" -eq 1 && -e "$dest" ]] && return 0
  bwrap_args+=( --ro-bind "$exe" "$dest" )
}
sb_add_shim "$SB_SH" /bin/sh
sb_add_shim "$SB_ENV_EXE" /usr/bin/env

for var in "${SB_PASS_ENV[@]}"; do
  [[ -n "${!var:-}" ]] && bwrap_args+=( --setenv "$var" "${!var}" )
done

# --- GUI: X11 / Wayland, GPU, audio -----------------------------------------
RT="/run/user/$(id -u)"
if [[ "$SB_GUI" -eq 1 || "$SB_AUDIO" -eq 1 ]]; then
  # A private XDG_RUNTIME_DIR; only the sockets below are bound into it.
  bwrap_args+=(
    --tmpfs "$RT"
    --setenv XDG_RUNTIME_DIR "$RT"
  )
fi

if [[ "$SB_GUI" -eq 1 ]]; then
  XAUTH="${XAUTHORITY:-$HOME/.Xauthority}"
  if [[ -n "${DISPLAY:-}" ]]; then
    # X11 (socket connect works through a read-only bind)
    bwrap_args+=(
      --ro-bind-try /tmp/.X11-unix /tmp/.X11-unix
      --ro-bind-try "$XAUTH" "$SB_HOME/.Xauthority"
      --setenv DISPLAY "$DISPLAY"
      --setenv XAUTHORITY "$SB_HOME/.Xauthority"
    )
  fi
  if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    case "$WAYLAND_DISPLAY" in
      /*) wl_sock="$WAYLAND_DISPLAY" ;;
      *)  wl_sock="$RT/$WAYLAND_DISPLAY" ;;
    esac
    bwrap_args+=(
      --ro-bind-try "$wl_sock" "$RT/$(basename "$WAYLAND_DISPLAY")"
      --setenv WAYLAND_DISPLAY "$(basename "$WAYLAND_DISPLAY")"
    )
  fi
  # Firefox/Chromium and friends need a writable /dev/shm.
  bwrap_args+=( --tmpfs /dev/shm )
fi

if [[ "$SB_GPU" -eq 1 ]]; then
  # The device node on its own gets you llvmpipe: the driver userspace has to
  # come with it -- libGL, the Vulkan ICDs, VA-API. The -32 tree is what 32-bit
  # titles and Proton's 32-bit half load. Both are store symlinks, so their
  # targets resolve through the /nix/store bind that is already there.
  bwrap_args+=(
    --dev-bind-try /dev/dri /dev/dri
    --ro-bind-try /run/opengl-driver /run/opengl-driver
    --ro-bind-try /run/opengl-driver-32 /run/opengl-driver-32
    # EGL external platforms (nvidia's Wayland EGLStream backend registers
    # itself here, outside /run/opengl-driver).
    --ro-bind-try /etc/egl /etc/egl
    --ro-bind-try /etc/static/egl /etc/static/egl
    --ro-bind-try /etc/vulkan /etc/vulkan
    --ro-bind-try /etc/OpenCL /etc/OpenCL
    --ro-bind-try /etc/static/OpenCL /etc/static/OpenCL
  )
  # The proprietary NVIDIA stack does NOT go through /dev/dri: libEGL_nvidia,
  # libGLX_nvidia, CUDA and the Vulkan driver all open /dev/nvidiactl and
  # /dev/nvidia<N> directly, and nvidia-uvm on top of that. Without them EGL
  # fails to initialise at all -- Chromium/Electron log "Could not create a
  # backing OpenGL context" and kill their GPU process, everything lands on
  # llvmpipe, and the app and any game it launches crawl. The glob covers
  # nvidiactl, nvidia-modeset, nvidia-uvm{,-tools} and the nvidia-caps
  # directory; which of them exist depends on the driver and what has already
  # been opened, so each is guarded rather than assumed.
  for sb_gpu_dev in /dev/nvidia*; do
    [[ -e "$sb_gpu_dev" ]] && bwrap_args+=( --dev-bind "$sb_gpu_dev" "$sb_gpu_dev" )
  done
fi

if [[ "$SB_AUDIO" -eq 1 ]]; then
  # PipeWire plus the PulseAudio compatibility socket.
  bwrap_args+=(
    --dir "$RT/pulse"
    --ro-bind-try "$RT/pipewire-0" "$RT/pipewire-0"
    --ro-bind-try "$RT/pulse/native" "$RT/pulse/native"
    --setenv PULSE_SERVER "unix:$RT/pulse/native"
  )
fi

# --- binds: "SRC[:DEST]" -----------------------------------------------------
# Split on the first colon; a path may not contain one. SRC is resolved against
# the HOST filesystem and DEST against the SANDBOX home, so "~" and "$HOME" mean
# different directories on either side of the colon and
# "$HOME/.mozilla-vpn:$HOME/.mozilla" binds one host dir where the app looks for
# another. An empty or missing DEST falls back to sandbox_dest's mapping.
add_mount() {
  # The literals live in variables because a bare ~ would not survive quoting
  # and a literal $HOME in the source trips shellcheck (SC2016).
  local spec="$1" flag="$2" src dest tilde='~' home_var="\$HOME" home_brace="\${HOME}"
  src="${spec%%:*}"
  dest="${spec#*:}"
  [[ "$dest" == "$spec" ]] && dest=""
  [[ -n "$src" ]] || { echo "sandbox: mount spec has no source: $spec" >&2; exit 1; }
  case "$src" in
    "$tilde")   src="$HOME" ;;
    "$tilde"/*) src="$HOME/${src#"$tilde"/}" ;;
  esac
  src="$(realpath -m "$src")"
  case "$dest" in
    "")                                 dest="$(sandbox_dest "$src")" ;;
    "$tilde"|"$home_var"|"$home_brace") dest="$SB_HOME" ;;
    "$tilde"/*)                         dest="$SB_HOME/${dest#"$tilde"/}" ;;
    "$home_var"/*)                      dest="$SB_HOME/${dest#"$home_var"/}" ;;
    "$home_brace"/*)                    dest="$SB_HOME/${dest#"$home_brace"/}" ;;
    /*)                                 ;;
    *) echo "sandbox: mount target must be absolute, ~/... or \$HOME/...: $dest" >&2; exit 1 ;;
  esac
  if [[ ! -e "$src" ]]; then
    case "$flag" in
      # A read-write mount is a place to put things, so create it.
      --bind)        mkdir -p "$src" ;;
      # `try` asked for a missing source to be skipped rather than reported.
      --ro-bind-try) return ;;
      *) echo "sandbox: no such path to mount read-only: $src" >&2; exit 1 ;;
    esac
  fi
  bwrap_args+=( "$flag" "$src" "$dest" )
}

for m in "${SB_MOUNT[@]}"; do
  add_mount "$m" --bind
done

for m in "${SB_RO_MOUNT[@]}"; do
  add_mount "$m" --ro-bind
done

for m in "${SB_RO_MOUNT_TRY[@]}"; do
  add_mount "$m" --ro-bind-try
done

for kv in "${SB_ENV[@]}"; do
  bwrap_args+=( --setenv "${kv%%=*}" "${kv#*=}" )
done

bwrap_args+=( "${SB_BWRAP_EXTRA[@]}" )

# --- VPN ---------------------------------------------------------------------
# `vopono exec` takes the application as ONE argument and splits it itself with
# shell_words, so the whole bwrap command line has to be quoted into a single
# string. POSIX single quotes, because that is what shell_words understands
# (printf %q can emit $'...', which it does not).
sq() {
  local out="" a
  for a in "$@"; do
    out+="'${a//\'/\'\\\'\'}' "
  done
  printf '%s' "${out% }"
}

# GAMEBOX_DRY_RUN=1 prints what would run instead of running it. The sandbox
# uses --clearenv, so this never reaches the app.
sandbox_exec() {
  if [[ -n "${GAMEBOX_DRY_RUN:-}" ]]; then
    # One argument per line: with a VPN the whole sandbox is a single argument
    # to vopono, and %q on one line makes that unreadable.
    printf '%s\n' "$@"
    exit 0
  fi
  exec "$@"
}

if [[ -z "$SB_VPN_PROVIDER" ]]; then
  sandbox_exec "$SB_BWRAP" "${bwrap_args[@]}" -- "${SB_CMD[@]}"
fi

# vopono keeps its provider config (server lists, keys, credentials) in
# ~/.config/vopono/<provider>. There is no way to hand it an account number
# non-interactively, so `vopono sync` has to be run once by hand -- doing it
# from here would just prompt in the middle of every launch.
if [[ -z "${GAMEBOX_DRY_RUN:-}" ]]; then
  # vopono abbreviates the provider in its config layout; only check the
  # provider subdirectory for the ones whose name we actually know.
  case "$SB_VPN_PROVIDER" in
    mullvad) vpn_dir="/mv" ;;
    *)       vpn_dir="" ;;
  esac
  CFGDIR="${XDG_CONFIG_HOME:-$HOME/.config}/vopono$vpn_dir"
  if ! find "$CFGDIR" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
    cat >&2 <<EOF
sandbox: vopono has no synced $SB_VPN_PROVIDER config ($CFGDIR is empty or missing).

Run this once, interactively -- it asks for your account and caches the server
list and keys, and everything after that is non-interactive:

    $(command -v vopono || echo vopono) sync $SB_VPN_PROVIDER
EOF
    exit 1
  fi
fi

server_args=()
[[ -n "$SB_VPN_SERVER" ]] && server_args=( --server "$SB_VPN_SERVER" )

# vopono creates/enters the VPN netns (via sudo), then runs bwrap inside it.
# sudo resets PATH, so bwrap is given as an absolute path.
sandbox_exec vopono exec \
  --provider "$SB_VPN_PROVIDER" \
  --protocol wireguard \
  "${server_args[@]}" \
  -- "$(sq "$SB_BWRAP" "${bwrap_args[@]}" -- "${SB_CMD[@]}")"
