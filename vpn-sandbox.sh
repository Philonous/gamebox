set -euo pipefail

usage() {
  cat <<'EOF'
vpn-sandbox — run a command inside a Mullvad-only network namespace, wrapped in a
filesystem/process sandbox.

Egress is forced through Mullvad (WireGuard) with vopono's killswitch: no LAN, no
direct internet, and no network at all if the tunnel drops. Mount/PID/IPC/user/
cgroup namespaces are isolated; the host filesystem is read-only or hidden except
for the dirs you explicitly --keep.

Usage:
  MULLVAD_ACCOUNT=0000111122223333 vpn-sandbox [options] -- <cmd> [args...]

Options:
  -s, --server PREFIX   Mullvad location prefix (se, gb, us, ...). Random if unset.
  -k, --keep DIR        Expose a host dir read-WRITE and persistent. Repeatable.
                        Dirs under $HOME land at the same path in the sandbox
                        (e.g. -k ~/Downloads -> ~/Downloads inside). Created if
                        missing.
      --headless        Drop X11/PipeWire/GPU access (maximum isolation).
  -h, --help            Show this help.

GUI apps (X11 + PipeWire audio + /dev/dri) work by default. NOTE: X11 has no
inter-client isolation — a hostile GUI app could keylog or screenshot your other
windows. For untrusted GUI apps, run against a nested Xephyr/xpra server instead.

With no command, drops you into an isolated bash shell.
EOF
}

SERVER="${VPN_SERVER:-}"
GUI=1
KEEPS=()
CMD=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--server)  SERVER="$2"; shift 2 ;;
    -k|--keep)    KEEPS+=("$2"); shift 2 ;;
    --headless)   GUI=0; shift ;;
    -h|--help)    usage; exit 0 ;;
    --)           shift; CMD=("$@"); break ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

[[ ${#CMD[@]} -eq 0 ]] && CMD=(bash)

# --- Mullvad / vopono config -------------------------------------------------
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

# --- base bubblewrap sandbox -------------------------------------------------
# --unshare-all drops us into fresh namespaces; --share-net RE-JOINS the netns
# vopono set up, so the tunnel stays reachable but nothing else does.
bwrap_args=(
  --unshare-all --share-net
  --cap-drop ALL
  --die-with-parent
  --new-session
  --clearenv
  --setenv PATH /run/current-system/sw/bin:/bin
  --setenv HOME /home/user
  --setenv TERM "${TERM:-xterm}"
  --proc /proc
  --dev /dev
  --tmpfs /tmp
  --tmpfs /home
  --dir /home/user
  --ro-bind /nix/store /nix/store
  --ro-bind /run/current-system/sw /run/current-system/sw
  --ro-bind-try /etc/resolv.conf /etc/resolv.conf
  --ro-bind-try /etc/ssl /etc/ssl
  --ro-bind-try /etc/static/ssl /etc/static/ssl
  --ro-bind-try /etc/fonts /etc/fonts
  --chdir /home/user
)

# --- GUI: X11 + PipeWire + GPU ----------------------------------------------
if [[ "$GUI" -eq 1 ]]; then
  RT="/run/user/$(id -u)"
  XAUTH="${XAUTHORITY:-$HOME/.Xauthority}"
  bwrap_args+=(
    # X11 (socket connect works through a read-only bind)
    --ro-bind-try /tmp/.X11-unix /tmp/.X11-unix
    --ro-bind-try "$XAUTH" /home/user/.Xauthority
    --setenv DISPLAY "${DISPLAY:-:0}"
    --setenv XAUTHORITY /home/user/.Xauthority
    # GPU + shared memory (Firefox/Chromium need /dev/shm)
    --dev-bind-try /dev/dri /dev/dri
    --tmpfs /dev/shm
    # PipeWire + the PulseAudio compatibility socket
    --tmpfs "$RT"
    --dir "$RT/pulse"
    --ro-bind-try "$RT/pipewire-0" "$RT/pipewire-0"
    --ro-bind-try "$RT/pulse/native" "$RT/pulse/native"
    --setenv XDG_RUNTIME_DIR "$RT"
    --setenv PULSE_SERVER "unix:$RT/pulse/native"
  )
fi

# --- persistent kept directories (read-write) --------------------------------
for d in "${KEEPS[@]}"; do
  abs="$(realpath -m "$d")"
  mkdir -p "$abs"
  case "$abs" in
    "$HOME"/*) dest="/home/user/${abs#"$HOME"/}" ;;
    "$HOME")   dest="/home/user" ;;
    *)         dest="$abs" ;;
  esac
  bwrap_args+=( --bind "$abs" "$dest" )
done

server_args=()
[[ -n "$SERVER" ]] && server_args=( --server "$SERVER" )

# vopono creates/enters the VPN netns (via sudo), then runs bwrap inside it.
exec vopono exec \
  --provider mullvad \
  --protocol wireguard \
  "${server_args[@]}" \
  -- bwrap "${bwrap_args[@]}" -- "${CMD[@]}"
