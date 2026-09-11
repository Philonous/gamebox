{
  description = "Build sandboxed wrappers for semi-trusted apps: bubblewrap FS/PID isolation, optionally inside a Mullvad-only netns";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in
    {
      # --- the library -------------------------------------------------------
      # gamebox.lib.mkSandboxedApp { pkgs; package; mount; ... } -> wrapped binary
      lib = import ./lib { lib = nixpkgs.lib; };

      # Same thing as an overlay, so `pkgs.mkSandboxedApp { package = ...; }`
      # works from a NixOS/home-manager config.
      overlays.default = final: _prev: {
        mkSandboxedApp = args: self.lib.mkSandboxedApp ({ pkgs = final; } // args);
      };

      packages = forAll (pkgs: rec {
        default = vpn-sandbox;

        # --- example: a sandboxed Firefox ------------------------------------
        # Downloads and the browser profile persist on the host; everything else
        # the browser touches lives in a tmpfs that dies with the process.
        firefox = self.lib.mkSandboxedApp {
          inherit pkgs;
          package = pkgs.firefox;
          mount = [
            "$HOME/Downloads"
            "$HOME/.mozilla"
          ];
        };

        # The same Firefox, with all egress forced through Mullvad and a
        # killswitch: no network at all if the tunnel drops. It gets its own
        # profile directory on the host, mounted where Firefox looks for one,
        # so the two wrappers never share a session.
        # `firefox-vpn --vpn-sync` once first; `--vpn-servers` lists locations.
        firefox-vpn = self.lib.mkSandboxedApp {
          inherit pkgs;
          name = "firefox-vpn";
          package = pkgs.firefox;
          mount = [
            "$HOME/Downloads"
            { src = "$HOME/.mozilla-vpn"; dest = "$HOME/.mozilla"; }
          ];
          vpn = {
            provider = "mullvad";
            server = "fi";
          };
        };

        # --- the ad-hoc CLI ----------------------------------------------------
        # `vpn-sandbox -m ~/Downloads -- some-app` for one-offs; the library is
        # the better answer for anything you run more than once.
        vpn-sandbox = pkgs.writeShellApplication {
          name = "vpn-sandbox";
          runtimeInputs = with pkgs; [
            vopono
            wireguard-tools
            bubblewrap
            iproute2
            coreutils
            findutils
          ];
          text = builtins.readFile ./vpn-sandbox.sh + builtins.readFile ./lib/sandbox-engine.sh;
          meta.mainProgram = "vpn-sandbox";
        };
      });

      apps = forAll (pkgs: {
        default = self.apps.${pkgs.system}.vpn-sandbox;
        vpn-sandbox = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${pkgs.system}.vpn-sandbox;
        };
        firefox = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${pkgs.system}.firefox;
        };
        firefox-vpn = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${pkgs.system}.firefox-vpn;
        };
      });

      # `nix develop` gives you the raw tools if you'd rather compose by hand.
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            vopono
            wireguard-tools
            bubblewrap
            iproute2
            shellcheck
          ];
        };
      });
    };
}
