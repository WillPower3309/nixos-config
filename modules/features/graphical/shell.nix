{ inputs, ... }:

{
  flake.modules.homeManager.will = { pkgs, ... }: {
    systemd.user.services.rapidshell = {
      Unit = {
        Description = "rapidshell (Quickshell)";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "${inputs.rapidshell.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/rapidshell";
        Restart = "on-failure";
        RestartSec = "2";
      };
      Install = {
        WantedBy = [ "graphical-session.target" ];
      };
    };
  };
}
