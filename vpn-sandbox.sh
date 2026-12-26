usage() {
  cat <<'EOF'
vpn-sandbox — run an ad-hoc command in a bubblewrap sandbox, optionally with all
egress forced through a Mullvad-only network namespace.

Mount/PID/IPC/user/cgroup namespaces are isolated; the host filesystem is
read-only or hidden except for the paths you explicitly --mount. With the VPN on
(the default), vopono's killswitch means no LAN, no direct internet, and no
network at all if the tunnel drops.

For an app you run often, build a wrapper instead — see mkSandboxedApp in the
flake's `lib` output.

Usage:
  vpn-sandbox [options] -- <cmd> [args...]

The VPN needs vopono set up once, interactively (it asks for your account
number and caches the server list and keys):

  vpn-sandbox --sync

Options:
  -s, --server PREFIX   Mullvad location prefix (se, gb, us, ...). Random if unset.
  -m, --mount SRC[:DEST]  Expose the host path SRC read-WRITE and persistent,
                        created if missing. SRC is a host path; DEST is a path
                        inside the sandbox, where ~/ and $HOME/ mean the sandbox
                        home. DEST defaults to the same path under the sandbox
                        home for sources under your $HOME (so -m ~/Downloads ->
                        ~/Downloads inside), else the same absolute path.
                        Repeatable.
      --ro-mount SRC[:DEST]      The same, read-only. The source must exist.
      --ro-mount-try SRC[:DEST]  The same, but skipped if SRC does not exist.
      --sync            Run vopono's one-time interactive Mullvad setup, then exit.
      --no-vpn          Skip the VPN; use the host network directly.
      --no-net          No network at all.
      --headless        Drop X11/Wayland/PipeWire/GPU access (max isolation).
      --no-fhs          Do not expose the host's /bin, /usr/bin, /lib, /lib32
                        and /lib64 read-only. They are needed by prebuilt
                        binaries (ELF interpreter, #!/bin/bash) and are a few
                        store symlinks on NixOS, but most of the system
                        elsewhere.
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
SB_FHS=1
SB_MOUNT=()
SB_RO_MOUNT=()
SB_RO_MOUNT_TRY=()
SB_CMD=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--server)     SB_VPN_SERVER="$2"; shift 2 ;;
    -m|--mount)      SB_MOUNT+=("$2"); shift 2 ;;
    --ro-mount)      SB_RO_MOUNT+=("$2"); shift 2 ;;
    --ro-mount-try)  SB_RO_MOUNT_TRY+=("$2"); shift 2 ;;
    --sync)          exec vopono sync mullvad ;;
    --no-vpn)        SB_VPN_PROVIDER=""; shift ;;
    --no-net)        SB_VPN_PROVIDER=""; SB_NET=0; shift ;;
    --headless)      SB_GUI=0; shift ;;
    --no-fhs)        SB_FHS=0; shift ;;
    -h|--help)       usage; exit 0 ;;
    --)              shift; SB_CMD=("$@"); break ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

[[ ${#SB_CMD[@]} -eq 0 ]] && SB_CMD=(bash)

# The shared sandbox engine (lib/sandbox-engine.sh) is appended at build time.
