{ inputs, ... }:

{
  flake.modules.nixos.nix = {
    nix = {
      settings.experimental-features = [ "nix-command" "flakes" ];

      gc = {
        automatic = true;
        dates = "weekly";
        options = "--delete-older-than 7d";
      };
    };

    nixpkgs = {
      config = {
        allowUnfree = true;
        oraclejdk.accept_license = true;
      };
    };
  };
}

