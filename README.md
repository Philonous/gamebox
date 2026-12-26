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
| `baseTools` | `true` | Put the base userland (coreutils, sed, grep, awk, tar, `getopt`, …) on the sandbox `PATH`, and provide `/bin/sh` and `/usr/bin/env`. |
| `fhs` | `true` | Expose the host's `/bin`, `/usr/bin`, `/lib`, `/lib32` and `/lib64` read-only, for binaries that hardcode them. |
| `mount` | `[ ]` | Host dirs exposed **read-write and persistent**. Created if missing. |
| `roMount` | `[ ]` | Host paths exposed read-only. The source must exist. |
| `env` | `{ }` | Environment set inside the sandbox. |
| `passEnv` | `[ "LANG" "LC_ALL" "TERM" ]` | Host vars forwarded when set. |
| `gui` | `true` | X11/Wayland access (implies `audio` and `gpu`). |
| `audio` / `gpu` | `gui` | PipeWire / GPU (`/dev/dri`, `/dev/nvidia*`, the driver userspace) access. |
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

### What's in the sandbox already

`baseTools` and `fhs` are on by default, and between them they cover what a
program assumes about a Unix without ever being told:

- **`baseTools`** puts a base userland on the sandbox `PATH` — `bash`,
  `coreutils`, `findutils`, `diffutils`, `sed`, `grep`, `awk`, `tar`, `gzip`,
  `bzip2`, `xz`, `file`, `which`, `getopt` — and binds `/bin/sh` and
  `/usr/bin/env`. Nixpkgs has no metapackage for this; the list is `stdenv`'s
  own `initialPath` without the build tools, plus the two lookup helpers.
  Anything that shells out needs it: a launcher script dies on its first
  pipeline otherwise, and umu's `umu-run` in particular fails on a missing
  `getopt`. The app and `runtimeInputs` come first on `PATH`, so a package that
  ships its own `tar` still wins.
- **`fhs`** read-only-binds `/bin`, `/usr/bin`, `/lib`, `/lib32` and `/lib64`
  from the host, where they exist. Prebuilt binaries hardcode these and never
  consult `PATH`: `#!/bin/bash` shebangs, and the ELF interpreter at
  `/lib64/ld-linux-x86-64.so.2` that a foreign `.so` or a game's own launcher
  needs. On NixOS these are a handful of symlinks into the store (`/lib*` only
  exists at all with `programs.nix-ld.enable`); **on another distro they are
  most of the system** — read-only, but visible. Set `fhs = false` there if that
  matters more than running foreign binaries.

Neither one gives the sandbox anything writable, and neither exposes `$HOME`.
If the host already has a `/bin/sh`, `fhs` supplies it and `baseTools` leaves it
alone — bubblewrap can't bind a file over a path inside a read-only bind.

You don't have to list the rest either. Every sandbox already gets the store,
`/etc/ssl` and `/etc/fonts`, `/etc/machine-id`, `/etc/resolv.conf`, and — so
that timezones and name resolution work at all — `/etc/localtime`,
`/etc/zoneinfo`, `/etc/nsswitch.conf`, `/etc/hosts` and `/etc/os-release`, all
read-only. So are `/sys/block`, `/sys/bus`, `/sys/class`, `/sys/dev` and
`/sys/devices` — the same five subtrees flatpak exposes, which is how the Vulkan
loader, libdrm, udev and SDL's gamepad code find hardware at all; the rest of
`/sys` (`kernel`, `module`, `firmware`, `fs`) stays hidden. With `gpu = true` it also gets `/run/opengl-driver` and
`/run/opengl-driver-32`: `/dev/dri` on its own gets you llvmpipe, since libGL,
the Vulkan ICDs and VA-API all live there, and the `-32` tree is what 32-bit
titles and Proton's 32-bit half load. On NVIDIA the device nodes are **not**
under `/dev/dri` at all, so `/dev/nvidiactl`, `/dev/nvidia<N>`,
`/dev/nvidia-modeset`, `/dev/nvidia-uvm*` and `/dev/nvidia-caps` are bound too
where they exist — without them EGL fails to initialise, Chromium/Electron
launchers kill their GPU process, and everything falls back to software
rendering. The EGL/Vulkan/OpenCL vendor configs that live outside
`/run/opengl-driver` (`/etc/egl`, `/etc/vulkan`, `/etc/OpenCL`) come along as
well.

`/etc/passwd` and `/etc/group` are provided too, but **synthesised, not yours**:
a two-line file describing the sandbox user and `nobody`. Apps abort outright if
`getpwuid()` can't resolve their own uid (`uid not found: 1000`), so they have to
exist — but binding the host's would hand the sandbox every account name on the
machine. Inside, `id` reports `uid=1000(user) gid=100(user)` and nothing else.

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

`bash` and coreutils are added to the sandbox `PATH` for `--run` only, on top of
whatever `baseTools` already put there, so a debug shell has the basics even
with `baseTools = false` and a tiny app closure — for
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
nix shell '.#gamebox-trace' 'nixpkgs#firefox' -c gamebox-trace -- firefox
```

Use the app while it runs — click through the features you care about, since the
trace only sees what it actually does — then quit it. Ctrl-C works too; the
report is printed either way.

```
$HOME/.config/mozilla  3962 hits  3962 files  rw
$HOME/.cache/mozilla    410 hits   410 files  rw
$HOME/.cache/dconf        2 hits      2 files  rw

SENSITIVE — touched, but do not bind unless you mean to:
  $HOME/.gnupg  (1 hit, read)

probed but absent on host (it would look here too):
  $HOME/.mozilla  (86 paths)

  mount = [
    "$HOME/.config/mozilla"
    "$HOME/.cache/mozilla"
    "$HOME/.cache/dconf"
  ];

system basics, touched by every program, left out of the snippet:
  /etc/gai.conf  /etc/host.conf

already bound by the base sandbox, left out of the snippet:
  /etc/fonts  /etc/localtime  /etc/resolv.conf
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

Only the top table feeds the snippet. Everything else is held back deliberately:

- **SENSITIVE** — `/etc/shadow`, `/etc/sudoers`, `~/.ssh`, `~/.gnupg`, `~/.aws`
  and friends. Never suggested as a mount, but never hidden either: that an app
  went looking for your SSH keys is the most useful thing a trace can tell you.
- **system basics** — `/etc/passwd`, `/etc/group`, `/etc/gai.conf` and the rest
  of what glibc reads on the way up. Every program touches them, so they are
  never a finding about *this* app.
- **`$XDG_RUNTIME_DIR`** — a fresh tmpfs per run, with only the display and
  audio sockets bound into it, so nothing here can be bound meaningfully. Still
  worth seeing: an app reaching for `bus` wants the D-Bus session bus, which the
  sandbox does not provide.
- **already bound by the base sandbox** — reported so you can confirm the app
  needs them, but there is nothing to paste.

Filtered out entirely: the store, the kernel filesystems, the symlink farms
(Nix profiles, Flatpak exports), `/tmp`, the dynamic linker's configuration,
shell startup files — anything that does not exist on the host, because you
cannot bind what is not there — and anything nothing ever *opened*. A path
reached only by a `stat` is a program asking whether a location exists, not
using it; that one rule is what keeps the directory you launched from, a linker
probing `/usr/lib`, and sockets like `/run/udev/control` out of the list.

Two paths look like findings and usually aren't. `~/.pki/nssdb` is the shared
NSS certificate database; it reads as written because NSS locks those SQLite
files even to read them, and unless you actually use client certificates the app
is fine with the empty one it creates in the tmpfs — ordinary TLS works off
`/etc/ssl`, already bound. And `$XDG_RUNTIME_DIR/dconf` is not your settings,
just a change-notification file the dconf service bumps over D-Bus; the settings
are `~/.config/dconf/user`, and with no bus in the sandbox dconf reads that
directly.

| Flag | What |
|------|------|
| `-t, --threshold N` | Roll a directory up into one entry once its subtree has N accesses (default 10). Raise it for deeper, narrower paths; lower it for shallower, broader ones. |
| `-o, --out FILE` | Keep the raw trace. A long session is expensive to produce. |
| `-r, --raw FILE` | Re-analyse a kept trace at a different `--threshold` without running anything. |
| `-x, --exclude GLOB` | Drop paths matching a glob, for noise the defaults can't know about (`-x '/data/*'`). Repeatable. |

Three caveats. Mozilla apps need `MOZ_DISABLE_CONTENT_SANDBOX=1` for the trace
run or their content processes fight `ptrace` and go unrecorded — the tool says
so when it recognises one. `gamebox-trace` runs the app **unsandboxed**, which
is the point, but means it is not the thing to point at software you don't trust
yet.

And **don't trace an FHS-wrapped launcher** — `steam-run` and anything else
built with `buildFHSEnv` spend their startup constructing a filesystem for
themselves: `mkdir /usr/lib`, a generated `/etc/ld.so.conf`, every top-level
host directory bind-mounted into a private namespace. Those are real writes, so
they land in the trace looking like the app's needs. Most of it drops out on its
own (none of it exists once the launcher exits), but the fix is to trace the
inner binary, or `-x` what is left.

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
| `--no-fhs` | Don't expose the host's `/bin`, `/usr/bin`, `/lib`, `/lib32`, `/lib64` read-only. |
| `--sync` | Run vopono's one-time interactive Mullvad setup, then exit. |

The CLI has no build-time knowledge of the app, so `PATH` inside is
`/run/current-system/sw/bin:/bin` — the command has to be in `environment.systemPackages`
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
