{
  description = "own-ci: an AWS nix remote builder that deletes itself when idle";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-darwin" "x86_64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in
    {
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [ opentofu awscli2 openssh curl gawk shellcheck bats ];
        };
      });

      checks = forAll (pkgs: {
        shellcheck = pkgs.runCommand "shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
          shellcheck -s bash ${./box.sh} ${./terraform/idle.sh}
          touch $out
        '';
        specs = pkgs.runCommand "specs" { nativeBuildInputs = with pkgs; [ bats bash coreutils findutils ]; } ''
          cp -r ${./.} src && chmod -R u+w src && cd src
          bats test
          touch $out
        '';
      });
    };
}
