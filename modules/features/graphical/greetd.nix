{
  flake.modules.nixos.greetd = { config, lib, pkgs, ... }: {
    # TODO: https://github.com/NixOS/nixpkgs/issues/357201

    services.greetd = {
      enable = true;
      greeterManagesPlymouth = true;
      settings = rec {
        initial_session = {
          command = "${pkgs.swayfx}/bin/sway";
          user = "will";
        };
        default_session = initial_session;
        terminal.switch = false; # avoids clearing the retained Plymouth splash
      };
    };

    # Retain the last splash frame on screen until the compositor renders its first frame
    systemd.services = lib.mkIf config.boot.plymouth.enable {
      "plymouth-quit".wantedBy = lib.mkForce [];
      "plymouth-quit-wait".wantedBy = lib.mkForce [];

      greetd = {
        wants = [ "plymouth-start.service" ];
        after = [ "plymouth-start.service" ];
        onFailure = [ "plymouth-quit.service" ];
        serviceConfig = {
          ExecStartPre = "+-${config.boot.plymouth.package}/bin/plymouth deactivate";
          ExecStartPost = "+${config.boot.plymouth.package}/bin/plymouth quit --retain-splash";
        };
      };
    };
  };
}
