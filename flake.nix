{
  description = "Run semi-trusted apps in a Mullvad-only netns with a bubblewrap FS/PID sandbox";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in {
      packages = forAll (pkgs: {
        default = pkgs.writeShellApplication {
          name = "vpn-sandbox";
          runtimeInputs = with pkgs; [
            vopono
            wireguard-tools
            bubblewrap
            iproute2
            coreutils
            findutils
          ];
          text = builtins.readFile ./vpn-sandbox.sh;
        };
      });

      apps = forAll (pkgs: {
        default = {
          type = "app";
          program = "${self.packages.${pkgs.system}.default}/bin/vpn-sandbox";
        };
      });

      # `nix develop` gives you the raw tools if you'd rather compose by hand.
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [ vopono wireguard-tools bubblewrap iproute2 ];
        };
      });
    };
}
