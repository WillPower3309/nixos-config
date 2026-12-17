{ inputs, ... }:

{
  flake.modules.nixos.tailscale = { config, ... }: {
    age.secrets.tailscaleAuthKeyFile.file = ./tailscaleAuthKey.age;

    services.tailscale = {
      enable = true;
      openFirewall = true;
      authKeyFile = config.age.secrets.tailscaleAuthKeyFile.path;
      extraUpFlags = [
        "--login-server=https://tailscale.${config.networking.domain}"
      ];
    };

    environment.persistence.${config.constants.persistentDir}.directories = [ "/var/lib/tailscale" ];
  };
}

