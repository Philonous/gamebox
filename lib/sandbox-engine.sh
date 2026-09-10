# gamebox sandbox engine.
#
# Shared by the wrappers that mkSandboxedApp generates and by the vpn-sandbox
# CLI. The caller sets the SB_* variables below, then this code builds the
# bubblewrap argv and execs the app (optionally inside a VPN netns).
#
# Required:
#   SB_CMD          argv to run inside the sandbox (array)
# Optional:
#   SB_KEEP         host dirs exposed read-WRITE and persistent (array)
#   SB_RO           host paths exposed read-only (array)
#   SB_ENV          "NAME=VALUE" pairs set inside the sandbox (array)
#   SB_PASS_ENV     host env var names to forward if they are set (array)
#   SB_BWRAP_EXTRA  extra raw bwrap arguments (array)
#   SB_PATH         PATH inside the sandbox
#   SB_HOME         home dir inside the sandbox           (default /home/user)
#   SB_GUI          1/0 X11 + Wayland access              (default 1)
#   SB_AUDIO        1/0 PipeWire/Pulse access             (default $SB_GUI)
#   SB_GPU          1/0 /dev/dri access                   (default $SB_GUI)
#   SB_NET          1/0 network at all                    (default 1)
#   SB_VPN_PROVIDER vopono provider, empty = no VPN       (default empty)
#   SB_VPN_SERVER   vopono server/location prefix

[[ ${SB_CMD+x}         ]] || { echo "sandbox: SB_CMD is unset" >&2; exit 1; }
[[ ${SB_KEEP+x}        ]] || SB_KEEP=()
[[ ${SB_RO+x}          ]] || SB_RO=()
[[ ${SB_ENV+x}         ]] || SB_ENV=()
[[ ${SB_PASS_ENV+x}    ]] || SB_PASS_ENV=(LANG LC_ALL TERM)
[[ ${SB_BWRAP_EXTRA+x} ]] || SB_BWRAP_EXTRA=()

: "${SB_PATH:=/run/current-system/sw/bin:/bin}"
: "${SB_HOME:=/home/user}"
: "${SB_GUI:=1}"
: "${SB_AUDIO:=$SB_GUI}"
: "${SB_GPU:=$SB_GUI}"
: "${SB_NET:=1}"
: "${SB_VPN_PROVIDER:=}"
: "${SB_VPN_SERVER:=}"

if [[ -n "$SB_VPN_PROVIDER" && "$SB_NET" -eq 0 ]]; then
  echo "sandbox: a VPN was requested but networking is disabled" >&2
  exit 1
fi

# Map a host path to its location inside the sandbox: anything under the host
# $HOME lands at the same relative path under the sandbox home (so -k ~/Downloads
# shows up as ~/Downloads inside), everything else keeps its absolute path.
sandbox_dest() {
  local abs
  abs="$(realpath -m "$1")"
  case "$abs" in
    "$HOME") printf '%s\n' "$SB_HOME" ;;
    "$HOME"/*) printf '%s\n' "$SB_HOME/${abs#"$HOME"/}" ;;
    *) printf '%s\n' "$abs" ;;
  esac
}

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
  --chdir "$SB_HOME"
)

[[ "$SB_NET" -eq 1 ]] && bwrap_args+=( --share-net )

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

[[ "$SB_GPU" -eq 1 ]] && bwrap_args+=( --dev-bind-try /dev/dri /dev/dri )

if [[ "$SB_AUDIO" -eq 1 ]]; then
  # PipeWire plus the PulseAudio compatibility socket.
  bwrap_args+=(
    --dir "$RT/pulse"
    --ro-bind-try "$RT/pipewire-0" "$RT/pipewire-0"
    --ro-bind-try "$RT/pulse/native" "$RT/pulse/native"
    --setenv PULSE_SERVER "unix:$RT/pulse/native"
  )
fi

# --- read-only host paths ----------------------------------------------------
for p in "${SB_RO[@]}"; do
  bwrap_args+=( --ro-bind-try "$p" "$(sandbox_dest "$p")" )
done

# --- persistent kept directories (read-write) --------------------------------
for d in "${SB_KEEP[@]}"; do
  abs="$(realpath -m "$d")"
  mkdir -p "$abs"
  bwrap_args+=( --bind "$abs" "$(sandbox_dest "$abs")" )
done

for kv in "${SB_ENV[@]}"; do
  bwrap_args+=( --setenv "${kv%%=*}" "${kv#*=}" )
done

bwrap_args+=( "${SB_BWRAP_EXTRA[@]}" )

# --- VPN ---------------------------------------------------------------------
if [[ -z "$SB_VPN_PROVIDER" ]]; then
  exec bwrap "${bwrap_args[@]}" -- "${SB_CMD[@]}"
fi

if [[ "$SB_VPN_PROVIDER" == "mullvad" ]]; then
  CFGDIR="${XDG_CONFIG_HOME:-$HOME/.config}/vopono"
  mkdir -p "$CFGDIR/mv/wireguard"

  # Export MULLVAD_ACCOUNT so vopono can generate + upload a WireGuard keypair.
  # The first `vopono sync` may still prompt for protocol/port once, then caches.
  if [[ -n "${MULLVAD_ACCOUNT:-}" ]]; then
    printf '%s\n' "$MULLVAD_ACCOUNT" > "$CFGDIR/mv/mullvad_account.txt"
    chmod 600 "$CFGDIR/mv/mullvad_account.txt"
  fi

  # Refresh server list + keys on first use, then weekly.
  if ! find "$CFGDIR/mv/wireguard" -name '*.conf' -mtime -7 2>/dev/null | grep -q .; then
    vopono sync mullvad
  fi
fi

server_args=()
[[ -n "$SB_VPN_SERVER" ]] && server_args=( --server "$SB_VPN_SERVER" )

# vopono creates/enters the VPN netns (via sudo), then runs bwrap inside it.
exec vopono exec \
  --provider "$SB_VPN_PROVIDER" \
  --protocol wireguard \
  "${server_args[@]}" \
  -- bwrap "${bwrap_args[@]}" -- "${SB_CMD[@]}"
