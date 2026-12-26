{ lib }:

let
  # Mount sources and targets are expanded by a shell at runtime, so
  # "$HOME/Downloads" resolves per-user instead of being baked in at build time.
  # Everything that would let a path break out of its double quotes is rejected,
  # along with ":", which separates SRC from DEST.
  unsafeBits = [ "\"" "\\" "`" "$(" ";" ":" "\n" ];
  checkPath = attr: p:
    assert lib.assertMsg (lib.all (bad: !lib.hasInfix bad p) unsafeBits)
      "mkSandboxedApp: ${attr} entry ${lib.strings.escapeNixString p} contains characters that are not allowed in a sandbox path";
    p;

  mountKeys = [ "src" "dest" "try" ];

  # A leading ~ is a synonym for $HOME on both sides. It has to become one here:
  # a tilde inside the double quotes of a generated assignment would not expand,
  # and shellcheck fails the build over it (SC2088).
  expandTilde = p:
    if p == "~" then "$HOME"
    else if lib.hasPrefix "~/" p then "$HOME/" + lib.removePrefix "~/" p
    else p;

  # A mount entry is either a plain string -- the same path on both sides -- or
  # { src; dest ? src; try ? false; }. Unknown keys are an error: a typo in a
  # sandbox definition must not fail open.
  mountEntry = attr: e:
    if lib.isString e then { src = expandTilde e; dest = expandTilde e; try = false; }
    else if !(lib.isAttrs e) then
      throw "mkSandboxedApp: ${attr} entry must be a string or an attrset, got ${builtins.typeOf e}"
    else
      let unknown = lib.subtractLists mountKeys (lib.attrNames e); in
      assert lib.assertMsg (unknown == [ ])
        "mkSandboxedApp: ${attr} entry has unknown key(s) ${lib.concatStringsSep ", " unknown}; expected one of ${lib.concatStringsSep ", " mountKeys}";
      assert lib.assertMsg (e ? src) "mkSandboxedApp: ${attr} entry has no `src`";
      {
        src = expandTilde e.src;
        dest = expandTilde (e.dest or e.src);
        try = e.try or false;
      };

  # The whole SRC:DEST spec is one double-quoted word, but the two halves are
  # expanded in different places: "$HOME" in SRC is expanded by the wrapper's
  # shell and so means the HOST home, while "$HOME" in DEST is escaped to reach
  # the engine literally, which expands it against the SANDBOX home instead.
  # (Escaping beats single-quoting DEST: shellcheck flags a literal $ inside
  # single quotes as SC2016 and writeShellApplication fails the build.)
  mountSpec = attr: m:
    ''"${checkPath attr m.src}:${lib.replaceStrings [ "$" ] [ "\\$" ] (checkPath attr m.dest)}"'';

  bashArray = name: values: "${name}=( ${lib.concatStringsSep " " values} )";

  # Always quote. lib.escapeShellArg leaves "safe" words bare, and shellcheck
  # then reads a value that happens to be a shell keyword as one -- "fi", "do"
  # and "in" are all Mullvad locations, and SB_VPN_SERVER=fi fails the build
  # with SC1010.
  shQuote = v: "'" + lib.replaceStrings [ "'" ] [ "'\\''" ] (toString v) + "'";
in

rec {
  # vopono and the host tools it shells out to. nixpkgs ships the bare binary
  # with no wrapper, so everything has to come from PATH: `wg`, `ip`, `sysctl`,
  # and a firewall for the killswitch -- it refuses to start with neither. It
  # picks iptables when both are there; nft is for `firewall = "NfTables"` in
  # the user's vopono config.
  vpnTools = pkgs: with pkgs; [
    vopono wireguard-tools iproute2 iptables nftables procps
  ];

  /* Build a wrapped binary that runs `package` inside a bubblewrap sandbox:
     fresh PID/IPC/user/cgroup/mount namespaces, a tmpfs $HOME, the host
     filesystem hidden except for the store and the paths you list, and
     optionally all egress forced through a VPN.

     Example:
       mkSandboxedApp {
         inherit pkgs;
         package = pkgs.firefox;
         mount = [
           "$HOME/Downloads"
           { src = "$HOME/.mozilla-vpn"; dest = "$HOME/.mozilla"; }
         ];
       }
  */
  mkSandboxedApp =
    { pkgs
    , # Name of the wrapper binary. Defaults to the package's main program.
      name ? null
    , # The application to sandbox. Optional if you pass `command` yourself.
      package ? null
    , # argv prefix run inside the sandbox. Defaults to `package`'s main program.
      # Arguments given to the wrapper are appended to it.
      command ? null
    , # Extra packages to put on PATH *inside* the sandbox.
      runtimeInputs ? [ ]
    , # Put the base userland (coreutils, grep, sed, awk, tar, getopt, ...) on
      # PATH inside the sandbox, and bind /bin/sh and /usr/bin/env. Scripts
      # assume all of this exists; without it a wrapper around anything that
      # shells out dies on its first pipeline. `runtimeInputs` and the package
      # itself come first, so this never shadows the app's own tools.
      baseTools ? true
    , # Read-only binds of the host's FHS directories -- /bin, /usr/bin, /lib,
      # /lib32, /lib64 -- for prebuilt binaries that hardcode them (an ELF
      # interpreter at /lib64/ld-linux-x86-64.so.2, a `#!/bin/bash` shebang).
      # On NixOS these hold a handful of symlinks into the store; on another
      # distro they are most of the system, read-only. `baseTools` covers the
      # common cases on its own, so turn this off if you want neither.
      fhs ? true
    , # Host dirs exposed read-write and persistent, e.g. "$HOME/Downloads".
      # Each entry is a path, or { src; dest ? src; } to put it somewhere else
      # inside the sandbox. `src` is resolved against the HOST home and `dest`
      # against the SANDBOX home, so "$HOME" and "~" mean different directories
      # on either side. Sources are created on the host if missing.
      mount ? [ ]
    , # Host paths exposed read-only. Same shape and mapping as `mount`, but a
      # source that does not exist is an error unless the entry sets
      # `try = true`, which skips the bind instead.
      roMount ? [ ]
    , # Home directory inside the sandbox, and what "$HOME" in a `dest` means.
      home ? "/home/user"
    , # Environment set inside the sandbox: { VAR = "value"; }.
      env ? { }
    , # Host environment variables forwarded into the sandbox when they are set.
      passEnv ? [ "LANG" "LC_ALL" "TERM" ]
    , # X11/Wayland access. Implies `audio` and `gpu` unless they are set.
      gui ? true
    , audio ? gui
    , gpu ? gui
    , # Whether the sandbox gets a network at all.
      net ? true
    , # null, or { provider = "mullvad"; server = "se"; } to force all egress
      # through a vopono-managed VPN namespace with a killswitch.
      vpn ? null
    , # Whether the wrapper accepts --mount/--ro-mount/--server/--run at the
      # front of its command line. See the README before turning this off (or
      # leaving it on for a wrapper that other programs invoke).
      runtimeOverrides ? true
    , # Raw extra arguments appended to the bwrap invocation.
      extraBwrapArgs ? [ ]
    , meta ? { }
      # Removed. Silently ignoring these would build a wrapper with no binds.
    , keep ? null
    , readOnly ? null
    }:
    assert lib.assertMsg (keep == null)
      "mkSandboxedApp: `keep` is now `mount`, which also takes { src; dest; } to bind a host dir somewhere else in the sandbox";
    assert lib.assertMsg (readOnly == null)
      "mkSandboxedApp: `readOnly` is now `roMount`, which also takes { src; dest; try; }";
    let
      mainProgram =
        if command != null then builtins.head command
        else if package != null then lib.getExe package
        else throw "mkSandboxedApp: pass either `package` or `command`";

      wrapperName =
        if name != null then name
        else if package != null then (package.meta.mainProgram or (lib.getName package))
        else baseNameOf mainProgram;

      argv = if command != null then command else [ mainProgram ];

      # The set a shell script expects to find: nixpkgs' own stdenv.initialPath,
      # minus the build tools, plus the argument parsing and lookup helpers that
      # scripts reach for (umu-run, for one, needs `getopt`).
      baseToolPkgs = with pkgs; [
        bashInteractive coreutils findutils diffutils
        gnused gnugrep gawk gnutar gzip bzip2 xz file
        which getopt
      ];

      innerPath = lib.makeBinPath (lib.optional (package != null) package
        ++ runtimeInputs
        ++ lib.optionals baseTools baseToolPkgs);

      # Only put on PATH by --run, so a debug shell has the basics to hand.
      debugPath = lib.makeBinPath (with pkgs; [ bashInteractive coreutils ]);

      mountEntries = map (mountEntry "mount") mount;
      roEntries = map (mountEntry "roMount") roMount;

      # `try` entries go in their own array because they need --ro-bind-try
      # rather than --ro-bind. That puts them after the strict ones whatever the
      # list order, which only shows up if two read-only binds overlap.
      rwSpec = m:
        assert lib.assertMsg (!m.try)
          "mkSandboxedApp: mount entry ${lib.strings.escapeNixString m.src} sets `try`, which only applies to roMount -- read-write sources are created if they are missing";
        mountSpec "mount" m;

      vpnProvider = if vpn == null then "" else vpn.provider or "mullvad";
      vpnServer = if vpn == null then "" else (vpn.server or "");

      bool = b: if b then "1" else "0";

      preamble = lib.concatStringsSep "\n" [
        "# --- generated by gamebox mkSandboxedApp ---"
        "SB_NAME=${shQuote wrapperName}"
        (bashArray "SB_ARGV" (map shQuote argv))
        (bashArray "SB_MOUNT" (map rwSpec mountEntries))
        (bashArray "SB_RO_MOUNT" (map (mountSpec "roMount") (lib.filter (m: !m.try) roEntries)))
        (bashArray "SB_RO_MOUNT_TRY" (map (mountSpec "roMount") (lib.filter (m: m.try) roEntries)))
        (bashArray "SB_ENV" (lib.mapAttrsToList (k: v: shQuote "${k}=${toString v}") env))
        (bashArray "SB_PASS_ENV" (map shQuote passEnv))
        (bashArray "SB_BWRAP_EXTRA" (map shQuote extraBwrapArgs))
        "SB_PATH=${shQuote innerPath}"
        # /bin/sh is bash here for the same reason NixOS makes it bash: that is
        # what a `#!/bin/sh` script on this machine was written against.
        "SB_SH=${shQuote (lib.optionalString baseTools "${pkgs.bashInteractive}/bin/sh")}"
        "SB_ENV_EXE=${shQuote (lib.optionalString baseTools (lib.getExe' pkgs.coreutils "env"))}"
        "SB_FHS=${bool fhs}"
        "SB_HOME=${shQuote home}"
        "SB_GUI=${bool gui}"
        "SB_AUDIO=${bool audio}"
        "SB_GPU=${bool gpu}"
        "SB_NET=${bool net}"
        "SB_VPN_PROVIDER=${shQuote vpnProvider}"
        "SB_VPN_SERVER=${shQuote vpnServer}"
        "SB_BWRAP=${shQuote (lib.getExe' pkgs.bubblewrap "bwrap")}"
        "SB_DEBUG_PATH=${shQuote debugPath}"
        "SB_ALLOW_FLAGS=${bool runtimeOverrides}"
        ""
      ];
    in
    pkgs.writeShellApplication {
      name = wrapperName;
      runtimeInputs = with pkgs; [ bubblewrap coreutils findutils ]
        ++ lib.optionals (vpn != null) (vpnTools pkgs);
      text = preamble
        + builtins.readFile ./wrapper-args.sh
        + builtins.readFile ./sandbox-engine.sh;
      meta = {
        mainProgram = wrapperName;
        description = "${wrapperName}, sandboxed with bubblewrap"
          + lib.optionalString (vpn != null) " and a ${vpnProvider} VPN namespace";
      } // meta;
    };

  # Convenience for `nix run`: an app that launches the wrapper.
  mkSandboxedNixApp = args:
    let drv = mkSandboxedApp args; in
    { type = "app"; program = lib.getExe drv; };
}
