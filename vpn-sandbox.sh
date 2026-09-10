usage() {
  cat <<'EOF'
vpn-sandbox — run an ad-hoc command in a bubblewrap sandbox, optionally with all
egress forced through a Mullvad-only network namespace.

Mount/PID/IPC/user/cgroup namespaces are isolated; the host filesystem is
read-only or hidden except for the dirs you explicitly --keep. With the VPN on
(the default), vopono's killswitch means no LAN, no direct internet, and no
network at all if the tunnel drops.

For an app you run often, build a wrapper instead — see mkSandboxedApp in the
flake's `lib` output.

Usage:
  MULLVAD_ACCOUNT=0000111122223333 vpn-sandbox [options] -- <cmd> [args...]

Options:
  -s, --server PREFIX   Mullvad location prefix (se, gb, us, ...). Random if unset.
  -k, --keep DIR        Expose a host dir read-WRITE and persistent. Repeatable.
                        Dirs under $HOME land at the same path in the sandbox
                        (e.g. -k ~/Downloads -> ~/Downloads inside). Created if
                        missing.
  -r, --ro PATH         Expose a host path read-only. Repeatable.
      --no-vpn          Skip the VPN; use the host network directly.
      --no-net          No network at all.
      --headless        Drop X11/Wayland/PipeWire/GPU access (max isolation).
  -h, --help            Show this help.

GUI apps (X11 or Wayland + PipeWire audio + /dev/dri) work by default. NOTE: X11
has no inter-client isolation — a hostile GUI app could keylog or screenshot your
other windows. For untrusted GUI apps use Wayland, or a nested Xephyr/xpra server.

With no command, drops you into an isolated bash shell.
EOF
}

SB_VPN_PROVIDER=mullvad
SB_VPN_SERVER="${VPN_SERVER:-}"
SB_GUI=1
SB_NET=1
SB_KEEP=()
SB_RO=()
SB_CMD=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--server)  SB_VPN_SERVER="$2"; shift 2 ;;
    -k|--keep)    SB_KEEP+=("$2"); shift 2 ;;
    -r|--ro)      SB_RO+=("$2"); shift 2 ;;
    --no-vpn)     SB_VPN_PROVIDER=""; shift ;;
    --no-net)     SB_VPN_PROVIDER=""; SB_NET=0; shift ;;
    --headless)   SB_GUI=0; shift ;;
    -h|--help)    usage; exit 0 ;;
    --)           shift; SB_CMD=("$@"); break ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

[[ ${#SB_CMD[@]} -eq 0 ]] && SB_CMD=(bash)

# The shared sandbox engine (lib/sandbox-engine.sh) is appended at build time.
