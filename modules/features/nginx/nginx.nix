{ inputs, ... }:

{
  flake.modules.nixos.nginx = { config, ... }: let
    acmeDataDir = "/var/lib/acme";

  in {
    age.secrets.acme.file = ./acme.age;

    security.acme = {
      acceptTerms = true;
      defaults = {
        email = "contact@${config.networking.domain}";
        environmentFile = config.age.secrets.acme.path;
        dnsProvider = "cloudflare";
      };

      certs.${config.networking.fqdn}.domain = config.networking.fqdn;
    };

    services.nginx = {
      enable = true;
      recommendedOptimisation = true;
      recommendedProxySettings = true;
      recommendedTlsSettings = true;
      recommendedGzipSettings = true;

      virtualHosts."_" = {
        default = true;
        rejectSSL = true;
        locations."/".return = "444"; # nginx code: closes with no response
      };
    };


    environment.persistence."${config.constants.persistentDir}".directories = [
      { directory = acmeDataDir; user = "acme"; group = "acme"; }
    ];

    users.groups.acme.members = [ "nginx" ];

    networking.firewall.allowedTCPPorts = [ 80 443 ];
  };
}
