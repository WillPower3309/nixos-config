{ inputs, ... }:

{
  flake.modules.homeManager.will = { pkgs, config, lib, nixosConfig, ... }: {
    programs.ssh = {
      enable = true;
      enableDefaultConfig = false;

      settings = builtins.listToAttrs (lib.concatMap
        (net: lib.concatMap (reservation: let
          HostName = "${reservation.hostname}.${config.constants.domain}";
          User = "root";
        in [
          {
            name = "${reservation.hostname}";
            value = { inherit HostName User; };
          }
        ]) net.reservations)
        (builtins.attrValues inputs.self.networks)
      ) // {
        # bastion has no public SSH, use its mesh VPN IP
        # TODO: split horizon DNS instead?
        "bastion.${config.constants.domain}" = {
          HostName = "192.168.100.1";
          User = "root";
        };
      };
    };

    home = {
      persistence."${config.constants.persistentDir}".files = [
        ".ssh/id_ed25519"
        ".ssh/known_hosts"
      ];
      file.".ssh/id_ed25519.pub".source = ./id_ed25519.pub;
    };
  };
}
