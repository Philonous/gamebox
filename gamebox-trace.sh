usage() {
  cat <<'EOF'
gamebox-trace — find out which files and directories an app actually wants, so
you can write its mount/roMount list instead of guessing at one.

It runs the app UNSANDBOXED, under strace, and reports what it touched. That is
deliberate: a sandboxed run only shows failures, and apps fail silently — a
Firefox with no ~/.mozilla does not complain, it quietly makes a fresh profile,
so the path you wanted to learn about never appears. Traced on the host, where
it is happy, it tells you what it really opens and what it merely looks for.

The raw trace is tens of thousands of lines; the report filters the store and
the kernel filesystems out and rolls dense directory trees up into one entry.

Usage:
  gamebox-trace [options] -- <cmd> [args...]
  gamebox-trace --raw TRACE.log [options]

Options:
  -t, --threshold N  Roll a directory up into a single entry once its subtree
                     has this many accesses. Lower means more, narrower paths.
                     (default: 10)
  -o, --out FILE     Keep the raw strace log at FILE. Without this it goes to a
                     temporary file and is deleted.
  -r, --raw FILE     Analyse an existing log instead of running anything. A long
                     session is expensive to trace, so keep the log with --out
                     and re-read it at a different --threshold.
  -x, --exclude GLOB Drop paths matching GLOB, for noise the defaults cannot
                     know about (-x '/data/*'). Repeatable.
  -h, --help         Show this help.

The report goes to stderr and the app keeps its own stdout and exit status, so
this stays usable in a pipeline.

Exercise the app while it runs: the trace only sees what it actually does, so a
feature you never touch contributes no paths.
EOF
}

THRESHOLD=10
OUT=""
RAW=""
EXCLUDE=()
CMD=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--threshold) THRESHOLD="$2"; shift 2 ;;
    -o|--out)       OUT="$2"; shift 2 ;;
    -r|--raw)       RAW="$2"; shift 2 ;;
    -x|--exclude)   EXCLUDE+=(--exclude "$2"); shift 2 ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift; CMD=("$@"); break ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

[[ "$THRESHOLD" =~ ^[0-9]+$ ]] || { echo "gamebox-trace: --threshold needs a number: $THRESHOLD" >&2; exit 1; }

if [[ -n "$RAW" ]]; then
  [[ -r "$RAW" ]] || { echo "gamebox-trace: cannot read trace log: $RAW" >&2; exit 1; }
  [[ ${#CMD[@]} -eq 0 ]] || { echo "gamebox-trace: --raw analyses an existing log, so it takes no command" >&2; exit 1; }
  exec python3 "$REPORT" --log "$RAW" --threshold "$THRESHOLD" ${EXCLUDE[@]+"${EXCLUDE[@]}"}
fi

[[ ${#CMD[@]} -gt 0 ]] || { echo "gamebox-trace: no command (did you forget --?)" >&2; usage; exit 1; }
command -v "${CMD[0]}" >/dev/null || { echo "gamebox-trace: command not found: ${CMD[0]}" >&2; exit 1; }

# Mozilla's content processes use seccomp-bpf, which fights ptrace: without this
# they die or go untraced, and the trace then misses most of what matters.
case "$(basename "${CMD[0]}")" in
  firefox*|thunderbird*|librewolf*)
    [[ -n "${MOZ_DISABLE_CONTENT_SANDBOX:-}" ]] ||
      echo "gamebox-trace: set MOZ_DISABLE_CONTENT_SANDBOX=1 for this one, or its content processes will not be traced" >&2 ;;
esac

if [[ -n "$OUT" ]]; then
  LOG="$OUT"
else
  LOG="$(mktemp -t gamebox-trace.XXXXXX.log)"
  trap 'rm -f "$LOG"' EXIT
fi

# -s 4096 because strace truncates strings at 32 characters by default, which
# mangles every path we are here to read. -y annotates descriptor arguments with
# their paths, which is the only way an openat() relative to a directory fd can
# be resolved. -f because anything worth tracing forks.
# A GUI app is usually ended with Ctrl-C, which hits this whole process group.
# Survive it so the trace still gets analysed. It has to be a handler rather
# than ignoring the signal: an ignored disposition is inherited by the traced
# app, and Ctrl-C would then stop nothing at all.
trap ':' INT

rc=0
strace -f -qq -y -s 4096 -e trace=%file -o "$LOG" -- "${CMD[@]}" || rc=$?

trap - INT

python3 "$REPORT" --log "$LOG" --threshold "$THRESHOLD" ${EXCLUDE[@]+"${EXCLUDE[@]}"} >&2

if [[ -n "$OUT" ]]; then
  echo "gamebox-trace: raw trace kept at $OUT" >&2
fi

exit "$rc"
