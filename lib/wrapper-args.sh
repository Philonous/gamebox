# Runtime overrides for a wrapper built by mkSandboxedApp.
#
# These are only recognised while they appear at the FRONT of the command line;
# the first unrecognised argument ends parsing and everything from there on is
# passed to the app untouched. `--` also ends parsing, for an app whose own
# first argument collides with one of these.
#
# Set SB_ALLOW_FLAGS=0 at build time (runtimeOverrides = false) to compile the
# whole thing out, so nothing on the command line can reshape the sandbox.

sb_die() { echo "$SB_NAME: $*" >&2; exit 1; }

sb_sandbox_help() {
  cat <<EOF
$SB_NAME is sandboxed with bubblewrap$([[ -n "$SB_VPN_PROVIDER" ]] && echo ", inside a $SB_VPN_PROVIDER VPN namespace").
These arguments are handled by the sandbox when they come first; everything else
goes to the app.

  --mount SRC[:DEST]     Bind SRC into the sandbox read-write. SRC is a host
                         path; DEST is a path inside the sandbox, where ~/ and
                         \$HOME/ mean the sandbox home ($SB_HOME). DEST defaults
                         to the same path under the sandbox home for sources
                         under your \$HOME, else the same absolute path.
  --ro-mount SRC[:DEST]  The same, read-only. The source must exist.$(
  [[ -n "$SB_VPN_PROVIDER" ]] && printf '\n%s' \
    "  --server PREFIX        Override the VPN exit location (se, gb, us, ...).")
  --run CMD [args...]    Run CMD instead of the app, in the same sandbox.$(
  [[ -n "$SB_VPN_PROVIDER" ]] && printf '\n%s' \
    "  --vpn-sync             Run vopono's one-time interactive $SB_VPN_PROVIDER setup.
  --vpn-servers [args]   List the locations --server accepts (vopono servers).")
  --sandbox-help         This message.
  --                     Stop parsing; pass everything else to the app.

App: ${SB_ARGV[*]}
EOF
}

SB_CMD=()

if [[ "$SB_ALLOW_FLAGS" -eq 1 ]]; then
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mount)
        [[ $# -ge 2 ]] || sb_die "--mount needs SRC[:DEST]"
        SB_MOUNT+=( "$2" ); shift 2 ;;
      --ro-mount)
        [[ $# -ge 2 ]] || sb_die "--ro-mount needs SRC[:DEST]"
        SB_RO_MOUNT+=( "$2" ); shift 2 ;;
      --server)
        [[ $# -ge 2 ]] || sb_die "--server needs a location prefix"
        [[ -n "$SB_VPN_PROVIDER" ]] || sb_die "--server: this wrapper has no VPN"
        SB_VPN_SERVER="$2"; shift 2 ;;
      --vpn-servers)
        [[ -n "$SB_VPN_PROVIDER" ]] || sb_die "--vpn-servers: this wrapper has no VPN"
        shift
        # Location prefixes accepted by --server, from the synced server list.
        exec vopono servers "$SB_VPN_PROVIDER" "$@" ;;
      --vpn-sync)
        [[ -n "$SB_VPN_PROVIDER" ]] || sb_die "--vpn-sync: this wrapper has no VPN"
        # One-time interactive setup: server list, keys, account number.
        exec vopono sync "$SB_VPN_PROVIDER" ;;
      --run)
        shift
        [[ $# -gt 0 ]] || sb_die "--run needs a command"
        # Give the debug command a shell and coreutils to work with.
        SB_CMD=( "$@" )
        SB_PATH="$SB_PATH:$SB_DEBUG_PATH"
        set --
        break ;;
      --sandbox-help)
        sb_sandbox_help; exit 0 ;;
      --)
        shift; break ;;
      *)
        break ;;
    esac
  done
fi

# No --run: run the app itself, with whatever is left over as its arguments.
[[ ${#SB_CMD[@]} -eq 0 ]] && SB_CMD=( "${SB_ARGV[@]}" "$@" )
