{ config, inputs, lib, ... }:

{
  # TODO: iterate networks instead
  flake.deploy.nodes = lib.mapAttrs (name: cfg: {
    hostname = cfg.config.networking.fqdn;
    profiles.system = {
      user = "root";
      sshUser = "root";
      path = lib.pipe cfg [
        (c: c.pkgs.stdenv.targetPlatform.system)
        (arch: inputs.deploy-rs.lib.${arch}.activate.nixos or (throw "Unsupported architecture: ${arch}"))
        (activate: activate cfg)
      ];
    };
  }) config.flake.nixosConfigurations;
}
