* Sandboxing for potentially badly behaved apps
* You are in an isolated environment without access to user data
* If you hit and work around snags that actually require you to do additional/redo work please leave a note in the Claude Notes section, keep those notes as short as possible

[Claude Notes]
* `vopono exec` takes the whole command as ONE shell-quoted argument (it splits with shell_words); passing argv directly fails with "unexpected argument".
* `vopono sync` is interactive-only — there is no flag for the account number, so wrappers must not run it automatically.
* Generated shell assignments must be explicitly quoted: `lib.escapeShellArg` leaves bare words bare, and shellcheck fails the build (SC1010) when the value is a keyword — Mullvad has `fi`, `do` and `in` regions.
* To keep a literal `$HOME` in generated shell, write `"\$HOME"`, not `'$HOME'` — shellcheck fails the build on the single-quoted form (SC2016). Same in hand-written engine code: `case` patterns need it in a variable (`home_var="\$HOME"`), like the existing `tilde`.
* Don't decide "this path is just the store" by resolving symlinks: on NixOS `/etc/fonts`, `/etc/ssl` and friends resolve into `/nix/store` but are real mount candidates. Deny the profile farms (`~/.nix-profile`, `/etc/profiles/per-user`) by literal prefix instead.
* `strace -y` annotates `AT_FDCWD` with the cwd (`AT_FDCWD</home/you/proj>`), not just numeric fds. A parser that only accepts the bare form silently drops every relative path — make the `<...>` part optional.
* bwrap's fd-based options (`--file FD`, `--bind-data FD`) are unusable here: with a VPN the whole invocation runs under vopono's `sudo`, which closes inherited descriptors. Generate a real host file and `--ro-bind` it instead.
* bwrap cannot create a bind target *inside* an existing read-only bind: `--ro-bind /bin /bin` followed by `--ro-bind <store>/bin/sh /bin/sh` dies with "Can't create file at /bin/sh". Only its own tmpfs root accepts new targets, so check whether the host path already exists and skip the overlay bind.
* pressure-vessel (Proton/umu) binds `/sys` itself and aborts with `bwrap: Can't find source path /sys` if the sandbox has none — the engine now binds flatpak's five `/sys` subtrees read-only. Nested bwrap otherwise works fine inside gamebox, including nixpkgs' `buildFHSEnv`-wrapped `umu-run`.
* Binding `/dev/dri` is not enough for a GPU on NVIDIA: the proprietary stack opens `/dev/nvidiactl`, `/dev/nvidia<N>` and `/dev/nvidia-uvm*` instead. Symptom is EGL failing to init (Chromium kills its GPU process) and everything running on llvmpipe.
