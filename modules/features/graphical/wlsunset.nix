{
  flake.modules.homeManager.will = { pkgs, ... }: {
    systemd.user.services.wlsunset = {
      Unit = {
        Description = "wlsunset";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.wlsunset}/bin/wlsunset -S 7:30 -s 17:30";
        Restart = "on-failure";
        RestartSec = 2;
      };
      Install = {
        WantedBy = [ "graphical-session.target" ];
      };
    };
  };
}
