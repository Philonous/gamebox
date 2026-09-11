# gamebox

A Nix library that turns a package into a **sandboxed wrapper binary**: same
command name, but it runs inside bubblewrap with the host filesystem hidden
except for the directories you name — and, if you ask for it, with all egress
forced through a Mullvad-only network namespace.

- **Filesystem:** the host is hidden or read-only; only the dirs you `mount` are
  writable and persistent, and you choose where in the sandbox each one lands.
  `$HOME` and `/tmp` are a fresh tmpfs each run.
- **Processes:** isolated PID/IPC/user/cgroup namespaces — the app can't see or
  signal anything outside the sandbox. All capabilities dropped.
- **Network (optional):** `vpn = { … }` routes everything through Mullvad
  WireGuard with vopono's killswitch — no LAN, no direct internet, and no
  network at all if the tunnel drops. `net = false` gives no network at all.

## Quick start

```sh
nix run github:you/gamebox#firefox        # the bundled example
```

The VPN variants need `vopono sync` run once first — see [one-time VPN
setup](#one-time-vpn-setup).

## Using the library

```nix
{
  inputs.gamebox.url = "github:you/gamebox";

  outputs = { nixpkgs, gamebox, ... }:
    let pkgs = nixpkgs.legacyPackages.x86_64-linux; in {
      packages.x86_64-linux.firefox = gamebox.lib.mkSandboxedApp {
        inherit pkgs;
        package = pkgs.firefox;
        mount = [ "$HOME/Downloads" "$HOME/.mozilla" ];
      };
    };
}
```

That produces a `firefox` binary you can `nix profile install`, drop into
`environment.systemPackages`, or run directly. Arguments are passed through, so
`firefox --new-window https://example.com` works as usual — plus a few sandbox
flags of its own, below.

There's also an overlay, if you'd rather work from `pkgs`:

```nix
nixpkgs.overlays = [ gamebox.overlays.default ];
environment.systemPackages = [
  (pkgs.mkSandboxedApp { package = pkgs.firefox; mount = [ "$HOME/Downloads" ]; })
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
| `mount` | `[ ]` | Host dirs exposed **read-write and persistent**. Created if missing. |
| `roMount` | `[ ]` | Host paths exposed read-only. The source must exist. |
| `env` | `{ }` | Environment set inside the sandbox. |
| `passEnv` | `[ "LANG" "LC_ALL" "TERM" ]` | Host vars forwarded when set. |
| `gui` | `true` | X11/Wayland access (implies `audio` and `gpu`). |
| `audio` / `gpu` | `gui` | PipeWire / `/dev/dri` access. |
| `net` | `true` | Whether the sandbox has a network at all. |
| `vpn` | `null` | `{ provider = "mullvad"; server = "se"; }` to force egress through a VPN netns. |
| `runtimeOverrides` | `true` | Accept `--mount`/`--server`/`--run` at run time (see below). |
| `home` | `"/home/user"` | Home directory inside the sandbox. |
| `extraBwrapArgs` | `[ ]` | Raw extra `bwrap` arguments, e.g. `[ "--seccomp" … ]`. |

### Mounts

An entry in `mount` or `roMount` is either a path — the same place on both sides
— or `{ src; dest ? src; try ? false; }` to put a host directory somewhere else
inside the sandbox:

```nix
mount = [
  "$HOME/Downloads"
  { src = "$HOME/.mozilla-vpn"; dest = "$HOME/.mozilla"; }
];
```

Entries are expanded by a shell **at run time**, so `"$HOME/Downloads"` resolves
per user rather than being baked into the store — but the two halves are
expanded against different home directories:

- **`src` is a host path.** `$HOME` and `~` mean *your* home.
- **`dest` is a path inside the sandbox.** `$HOME` and `~` mean the sandbox
  `home` (`/home/user` by default), so the entry above gives the VPN wrapper its
  own profile directory on the host while Firefox still finds it at `~/.mozilla`.

So a bare string means "the same place in both worlds": `"$HOME/.mozilla"` is
`/home/you/.mozilla` bound at `/home/user/.mozilla`. Paths outside `$HOME` keep
their absolute path. A path may not contain a `:` — that separates `src` from
`dest`.

`mount` sources are created on the host if they don't exist. A missing `roMount`
source is an error, unless the entry sets `try = true`, which skips the bind
instead — useful for optional system paths.

### Runtime overrides

A wrapper is a fixed sandbox, but you don't have to rebuild it to poke a hole in
it or change the exit node for one run. These are handled by the wrapper itself
when they come **first** on the command line; everything after the first
unrecognised argument goes to the app untouched:

```sh
nix run '.#firefox-vpn' -- --server gb                     # different Mullvad exit
nix run '.#firefox-vpn' -- --mount ~/tmp:~/tmp             # extra read-write dir
nix run '.#firefox' -- --ro-mount ~/Pictures https://…     # …and normal app args
nix run '.#firefox-vpn' -- --run bash                       # a shell in the sandbox
nix run '.#firefox' -- --sandbox-help                      # list these
```

(The first `--` is `nix run`'s, separating flags for `nix` from arguments to the
program. Installed wrappers just take `firefox --mount …`.)

| Flag | Meaning |
|------|---------|
| `--mount SRC[:DEST]` | Bind `SRC` read-write. Repeatable. Created if missing. |
| `--ro-mount SRC[:DEST]` | The same, read-only. Repeatable. |
| `--server PREFIX` | Override the VPN exit location. Only on wrappers with a `vpn`. |
| `--run CMD [args...]` | Run `CMD` instead of the app, in the same sandbox. |
| `--vpn-sync` | Run vopono's one-time interactive setup. VPN wrappers only. |
| `--vpn-servers [args]` | List the locations `--server` accepts. VPN wrappers only. |
| `--sandbox-help` | List the above (the app keeps its own `--help`). |
| `--` | Stop parsing; pass everything else to the app. |

`SRC` and `DEST` follow the same two-scope rule as the `mount` option above, and
`DEST` defaults the same way. Note that your shell expands a leading `~` but not
one after the colon, so `--mount ~/tmp:~/tmp` gives you `/home/you/tmp` at
`/home/user/tmp`; quote the second half (`'$HOME/tmp'`) if you would rather be
explicit about which home you mean.

`--run` runs a command in place of the app with the same binds, environment and
VPN namespace, which is the quick way to see what the app is really looking at:

```sh
nix run '.#firefox' -- --run ls -la /home/user
nix run '.#firefox-vpn' -- --run cat /etc/resolv.conf
```

`bash` and coreutils are added to the sandbox `PATH` for `--run` only, so a
debug shell has the basics even when the app's own closure is tiny — for
anything else (`curl`, `strace`, …) add it to `runtimeInputs`, or call it by
store path. Everything after `--run` goes to that command, not to the wrapper.

An interactive `--run bash` reports `no job control in this shell`: the sandbox
runs with `--new-session`, which is what stops a process inside from injecting
keystrokes into your real terminal. The shell works; only `fg`/`bg`/`^Z` don't.

To see the resulting `bwrap`/`vopono` command line instead of running it — handy
when a mount doesn't land where you expected — set `GAMEBOX_DRY_RUN=1`:

```sh
GAMEBOX_DRY_RUN=1 nix run '.#firefox-vpn' -- --mount ~/tmp:~/scratch
```

**These flags are as trusted as whoever invokes the wrapper.** That's fine when
you type the command, but a wrapper registered as a `.desktop` handler or a
URL handler gets its argv from other programs, and `--mount /:/host` would be a
way out of the sandbox. Build those with `runtimeOverrides = false`, which
compiles the whole parser out; the wrapper then passes every argument to the app.

## Finding out what an app needs

Writing the `mount` list for a new app is otherwise guesswork. `gamebox-trace`
runs it under `strace` and reports the paths it actually touched, rolled up to
directories and split into read-write and read-only:

```sh
nix run '.#gamebox-trace' -- -- firefox
```

Use the app while it runs — click through the features you care about, since the
trace only sees what it actually does — then quit it. Ctrl-C works too; the
report is printed either way.

```
$HOME/.config/mozilla  3962 hits  3962 files  rw
$HOME/.cache/mozilla    410 hits   410 files  rw
/etc/localtime            1 hit      1 file   ro

probed but absent on host (it would look here too):
  $HOME/.mozilla  (86 paths)

  mount = [
    "$HOME/.config/mozilla"
    "$HOME/.cache/mozilla"
  ];
  roMount = [
    "/etc/localtime"
  ];
```

The snippet at the bottom goes straight into `mkSandboxedApp`, `$HOME` and all.

Note what the report above actually says: this Firefox wanted
`$HOME/.config/mozilla`, not the `$HOME/.mozilla` everyone assumes. That is the
whole reason to trace on the **host** rather than inside the sandbox. A
sandboxed run only shows you failures, and an app denied its profile usually
doesn't fail — Firefox quietly creates a fresh one in the tmpfs and reports
nothing. Traced where it is happy, it tells you which of several conventional
locations it really uses, and the "probed but absent" list tells you where else
it would have looked.

The store, the kernel filesystems, the Nix profile symlink farms, `/tmp` and the
paths the base sandbox already binds are all filtered out. What is left is
either a candidate or worth a second look.

| Flag | What |
|------|------|
| `-t, --threshold N` | Roll a directory up into one entry once its subtree has N accesses (default 10). Raise it for deeper, narrower paths; lower it for shallower, broader ones. |
| `-o, --out FILE` | Keep the raw trace. A long session is expensive to produce. |
| `-r, --raw FILE` | Re-analyse a kept trace at a different `--threshold` without running anything. |

Two caveats. Mozilla apps need `MOZ_DISABLE_CONTENT_SANDBOX=1` for the trace run
or their content processes fight `ptrace` and go unrecorded — the tool says so
when it recognises one. And `gamebox-trace` runs the app **unsandboxed**, which
is the point, but means it is not the thing to point at software you don't
trust yet.

Before tracing anything, it's worth checking whether someone has already done
the work: `flatpak info --show-permissions org.mozilla.firefox` and firejail's
`/etc/firejail/<app>.profile` are both curated filesystem lists.

## The bundled examples

```nix
packages.firefox      # Downloads + browser profile persist, everything else is tmpfs
packages.firefox-vpn  # the same, but Mullvad-only (Sweden exit) with a killswitch
```

### Choosing a VPN location

`--server` (and the `vpn.server` build option) takes a **prefix** of a vopono
server config name, so `se`, `se-mma`, and `se-mma-wg-001` are all valid and
increasingly specific. The list comes from the synced server list:

```sh
nix run '.#firefox-vpn' -- --vpn-servers                  # everything
nix run '.#firefox-vpn' -- --vpn-servers --country finland
nix run '.#firefox-vpn' -- --vpn-servers --prefix fi
```

(that's `vopono servers mullvad …`, run with the vopono the wrapper itself uses;
it needs the one-time sync below to have happened first.)

### One-time VPN setup

vopono keeps its provider config (server list, WireGuard keys, account number)
in `~/.config/vopono`, and there is no way to hand it an account number
non-interactively — so run its sync once, by hand:

```sh
nix run '.#firefox-vpn' -- --vpn-sync     # == vopono sync mullvad
```

It asks for your Mullvad account number, generates and uploads a WireGuard
keypair, and caches the server list. Everything after that is non-interactive.
A wrapper that finds no synced config says so and points at this command rather
than starting a sync mid-launch.

Each run then uses `sudo` once to create the network namespace; the app itself
runs unprivileged.

```sh
nix run '.#firefox-vpn'
```

## Ad-hoc use: the `vpn-sandbox` CLI

For one-offs, where building a wrapper isn't worth it:

```sh
nix run . -- --sync                               # one-time vopono setup
nix run . -- -s se -m ~/Downloads -- some-app     # Mullvad, Sweden exit
nix run . -- --no-vpn -m ~/Projects/thing -- some-app
nix run . -- --no-net --headless                  # isolated offline shell
```

| Flag | Meaning |
|------|---------|
| `-s, --server PREFIX` | Mullvad location (`se`, `gb`, `us`, …). Random if unset. |
| `-m, --mount SRC[:DEST]` | Expose a host path read-write + persistent, created if missing. Repeatable. |
| `--ro-mount SRC[:DEST]` | The same, read-only. The source must exist. Repeatable. |
| `--ro-mount-try SRC[:DEST]` | The same, but skipped if the source doesn't exist. |
| `--no-vpn` | Use the host network directly. |
| `--no-net` | No network at all. |
| `--headless` | Drop X11/Wayland/PipeWire/GPU for maximum isolation. |
| `--sync` | Run vopono's one-time interactive Mullvad setup, then exit. |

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
- **`vopono sync` is interactive and must be run once** per provider before any
  VPN wrapper works (`--vpn-sync`, or `vpn-sandbox --sync`). Wrappers never run
  it for you: a sync prompting halfway through a launch is how you end up
  re-entering your account number every time.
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
| `lib/wrapper-args.sh` | The `--mount`/`--server`/`--run` parser compiled into each wrapper. |
| `vpn-sandbox.sh` | Argument parsing for the ad-hoc CLI; the engine is appended at build time. |
| `gamebox-trace.sh` | The `strace` driver for `gamebox-trace`. |
| `lib/trace-report.py` | Turns a trace into a candidate `mount`/`roMount` list. |
