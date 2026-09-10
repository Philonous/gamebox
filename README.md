# vpn-sandbox

Run semi-trusted applications on NixOS inside a **Mullvad-only network namespace**
wrapped in a **bubblewrap filesystem/process sandbox**.

- Network: all egress forced through Mullvad WireGuard, with a killswitch. No LAN,
  no direct internet, and *no network at all* if the tunnel drops.
- Filesystem: host is read-only or hidden; only dirs you `--keep` are writable and
  persistent. `/home` and `/tmp` are fresh tmpfs each run.
- Processes: isolated PID/IPC/user/cgroup namespaces — the app can't see or signal
  anything outside the sandbox.

## Requirements

- NixOS with flakes enabled.
- A Mullvad account number.
- `sudo` available: creating the network namespace + WireGuard interface needs root
  (vopono calls sudo for that one step; everything after runs unprivileged).

## Setup

Unzip somewhere, then from that directory:

```sh
# first run: syncs Mullvad servers + generates a WireGuard key (may prompt once)
export MULLVAD_ACCOUNT=0000111122223333
nix run . -- --help
```

## Usage

```sh
# Firefox, Sweden exit, keeping ~/Downloads persistent:
nix run . -- -s se -k ~/Downloads -- firefox

# also persist the Firefox profile across runs:
nix run . -- -s se -k ~/Downloads -k ~/.mozilla -- firefox

# an isolated shell, random exit, no GUI/audio:
nix run . -- --headless

# multiple kept dirs are fine; repeat -k
nix run . -- -k ~/Downloads -k ~/Projects/thing -- some-app
```

Install it permanently with `nix profile install .` (then just run `vpn-sandbox …`),
or add the flake to your system config.

## Options

| Flag | Meaning |
|------|---------|
| `-s, --server PREFIX` | Mullvad location (`se`, `gb`, `us`, …). Random if unset. |
| `-k, --keep DIR` | Expose a host dir read-write + persistent. Repeatable. |
| `--headless` | Drop X11/PipeWire/GPU for maximum isolation. |
| `-h, --help` | Help. |

## Caveats / hardening

- **X11 is the weak point.** X has no inter-client isolation: a hostile GUI app with
  X access can keylog, screenshot, and inject input into your *other* windows. Fine
  for "annoying, not malware"; for genuinely untrusted GUI apps, run against a nested
  `Xephyr`/`xpra` server and point `DISPLAY` at that. Use `--headless` for CLI tools.
- **First run may prompt** during `vopono sync` (protocol/port) — accept WireGuard
  defaults; it's cached afterwards.
- **PATH** inside the sandbox is `/run/current-system/sw/bin`. If your app isn't in
  `environment.systemPackages`, either add it there or also `--keep ~/.nix-profile`
  and prepend it to PATH.
- **DNS/leak check:** on first use, run `--server X -- firefox` and visit
  `mullvad.net/check` to confirm no DNS/WebRTC leak.
- **Further hardening:** add `--seccomp` to the bwrap args, and run really sketchy
  apps as a throwaway user rather than yourself.
- **Sockets bound read-only** (X11/PipeWire): if audio or display fails on your
  setup, change the relevant `--ro-bind-try` to `--bind` in `vpn-sandbox.sh`.
