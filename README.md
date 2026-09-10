# gamebox

A Nix library that turns a package into a **sandboxed wrapper binary**: same
command name, but it runs inside bubblewrap with the host filesystem hidden
except for the directories you name — and, if you ask for it, with all egress
forced through a Mullvad-only network namespace.

- **Filesystem:** the host is hidden or read-only; only the dirs you `keep` are
  writable and persistent. `$HOME` and `/tmp` are a fresh tmpfs each run.
- **Processes:** isolated PID/IPC/user/cgroup namespaces — the app can't see or
  signal anything outside the sandbox. All capabilities dropped.
- **Network (optional):** `vpn = { … }` routes everything through Mullvad
  WireGuard with vopono's killswitch — no LAN, no direct internet, and no
  network at all if the tunnel drops. `net = false` gives no network at all.

## Quick start

```sh
nix run github:you/gamebox#firefox        # the bundled example
```

## Using the library

```nix
{
  inputs.gamebox.url = "github:you/gamebox";

  outputs = { nixpkgs, gamebox, ... }:
    let pkgs = nixpkgs.legacyPackages.x86_64-linux; in {
      packages.x86_64-linux.firefox = gamebox.lib.mkSandboxedApp {
        inherit pkgs;
        package = pkgs.firefox;
        keep = [ "$HOME/Downloads" "$HOME/.mozilla" ];
      };
    };
}
```

That produces a `firefox` binary you can `nix profile install`, drop into
`environment.systemPackages`, or run directly. Arguments are passed through, so
`firefox --new-window https://example.com` works as usual.

There's also an overlay, if you'd rather work from `pkgs`:

```nix
nixpkgs.overlays = [ gamebox.overlays.default ];
environment.systemPackages = [
  (pkgs.mkSandboxedApp { package = pkgs.firefox; keep = [ "$HOME/Downloads" ]; })
];
```

### `mkSandboxedApp` options

| Option | Default | Meaning |
|--------|---------|---------|
| `pkgs` | — | Your nixpkgs instance (not needed via the overlay). |
| `package` | — | The app to sandbox. |
| `name` | package's main program | Name of the wrapper binary. |
| `command` | `[ (getExe package) ]` | argv prefix, if you need more than the main program. |
| `runtimeInputs` | `[ ]` | Extra packages on `PATH` *inside* the sandbox. |
| `keep` | `[ ]` | Host dirs exposed **read-write and persistent**. Created if missing. |
| `readOnly` | `[ ]` | Host paths exposed read-only. |
| `env` | `{ }` | Environment set inside the sandbox. |
| `passEnv` | `[ "LANG" "LC_ALL" "TERM" ]` | Host vars forwarded when set. |
| `gui` | `true` | X11/Wayland access (implies `audio` and `gpu`). |
| `audio` / `gpu` | `gui` | PipeWire / `/dev/dri` access. |
| `net` | `true` | Whether the sandbox has a network at all. |
| `vpn` | `null` | `{ provider = "mullvad"; server = "se"; }` to force egress through a VPN netns. |
| `extraBwrapArgs` | `[ ]` | Raw extra `bwrap` arguments, e.g. `[ "--seccomp" … ]`. |

`keep` and `readOnly` entries are expanded by the wrapper's shell **at run time**,
so `"$HOME/Downloads"` resolves per user rather than being baked into the store.
Paths under `$HOME` appear at the same relative path inside the sandbox
(`$HOME/.mozilla` → `/home/user/.mozilla`); anything else keeps its absolute path.

## The bundled examples

```nix
packages.firefox      # Downloads + browser profile persist, everything else is tmpfs
packages.firefox-vpn  # the same, but Mullvad-only (Sweden exit) with a killswitch
```

`firefox-vpn` needs a Mullvad account on first run; it syncs the server list and
generates a WireGuard key, and `sudo` is used once to create the namespace
(everything after that runs unprivileged):

```sh
export MULLVAD_ACCOUNT=0000111122223333
nix run .#firefox-vpn
```

## Ad-hoc use: the `vpn-sandbox` CLI

For one-offs, where building a wrapper isn't worth it:

```sh
nix run . -- -s se -k ~/Downloads -- some-app     # Mullvad, Sweden exit
nix run . -- --no-vpn -k ~/Projects/thing -- some-app
nix run . -- --no-net --headless                  # isolated offline shell
```

| Flag | Meaning |
|------|---------|
| `-s, --server PREFIX` | Mullvad location (`se`, `gb`, `us`, …). Random if unset. |
| `-k, --keep DIR` | Expose a host dir read-write + persistent. Repeatable. |
| `-r, --ro PATH` | Expose a host path read-only. Repeatable. |
| `--no-vpn` | Use the host network directly. |
| `--no-net` | No network at all. |
| `--headless` | Drop X11/Wayland/PipeWire/GPU for maximum isolation. |

The CLI has no build-time knowledge of the app, so `PATH` inside is
`/run/current-system/sw/bin` — the command has to be in `environment.systemPackages`
(wrappers built with the library don't have this problem; their closure is on
`PATH` by construction).

## Caveats / hardening

- **X11 is the weak point.** X has no inter-client isolation: a hostile GUI app
  with X access can keylog, screenshot, and inject input into your *other*
  windows. Wayland is used in preference when `WAYLAND_DISPLAY` is set. For
  genuinely untrusted X11 apps, run against a nested `Xephyr`/`xpra` server and
  point `DISPLAY` at that; use `gui = false` for CLI tools.
- **No D-Bus** is exposed. Some apps lose portals, notifications, or
  single-instance behaviour; add a bind via `extraBwrapArgs` if you need it, and
  understand that a session bus is a large hole in the sandbox.
- **First VPN run may prompt** during `vopono sync` (protocol/port) — accept the
  WireGuard defaults; it's cached afterwards.
- **DNS/leak check:** with a `vpn`, visit `mullvad.net/check` on first use to
  confirm there's no DNS/WebRTC leak.
- **Further hardening:** `extraBwrapArgs = [ "--seccomp" … ]`, and run really
  sketchy apps as a throwaway user rather than as yourself.
- **Sockets are bound read-only** (X11/Wayland/PipeWire). If display or audio
  fails on your setup, switch the relevant `--ro-bind-try` in
  `lib/sandbox-engine.sh` to `--bind`.
- **Desktop entries** aren't generated; the wrapper is just a binary.

## Layout

| Path | What |
|------|------|
| `lib/default.nix` | `mkSandboxedApp` — builds the wrapper derivation. |
| `lib/sandbox-engine.sh` | Shared runtime: turns the `SB_*` config into a `bwrap`/`vopono` invocation. |
| `vpn-sandbox.sh` | Argument parsing for the ad-hoc CLI; the engine is appended at build time. |
