{ inputs, lib, ... }:

# TODO: headscale, create restricted plex tunnel user
let
  hostName = "bastion";
in
{
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" hostName;

  flake.modules.nixos.${hostName} = { config, lib, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
      nginx
    ] ++ [ inputs.agenix.nixosModules.age ];

    boot = {
      lanzaboote.enable = false;
      kernelParams = [
        "console=ttyS0" # DO serial/web console
        "panic=1"
        "boot.panic_on_fail"
      ];
      initrd.availableKernelModules = [
        "virtio_pci" # virtio transport
        "virtio_blk" # /dev/vda (holds /nix)
        "virtio_net" # droplet NIC
      ];
      loader = {
        systemd-boot.enable = false;
        grub.devices = lib.mkForce [ "/dev/vda" ];
      };
    };

    networking = {
      inherit hostName;
      domain = config.constants.domain;
      useDHCP = lib.mkForce false;
      firewall = {
        allowedTCPPorts = lib.mkForce [ 80 443 ]; # disable all TCP ports except 80 & 443 (HTTPS)
        allowedUDPPorts = [ 4242 3478 ]; # headscale STUN
        # TODO: use headscale interface once nebula is replaced with headscale
        interfaces."nebula.home".allowedTCPPorts = config.services.openssh.ports; # SSH only through mesh VPN
      };
    };

    security.acme.certs.${config.networking.domain}.domain = "*.${config.networking.domain}";

    age.secrets = {
      nebulaCaCert = {
        file = ../../features/nebula/nebulaCaCert.age;
        owner = "nebula-home";
        group = "nebula-home";
      };
      lighthouseNebulaCert = {
        file = ../../features/nebula/lighthouseNebulaCert.age;
        owner = "nebula-home";
        group = "nebula-home";
      };
      lighthouseNebulaKey = {
        file = ../../features/nebula/lighthouseNebulaKey.age;
        owner = "nebula-home";
        group = "nebula-home";
      };
    };

    users.users.root.openssh.authorizedKeys.keys = [
      (builtins.readFile ../server/ssh_host_ed25519_key.pub)
    ];

    services = let headscaleFQDN = "tailscale.${config.networking.domain}"; in {
      qemuGuest.enable = true;

      # Based on https://github.com/canonical/cloud-init/blob/main/config/cloud.cfg.tmpl
      cloud-init = {
        enable = true;
        network.enable = true;
        settings = {
          datasource_list = [ "ConfigDrive" "Digitalocean" ];
          datasource.ConfigDrive = { };
          datasource.Digitalocean = { };
          cloud_init_modules = [
            "seed_random" "bootcmd" "write_files" "growpart" "resizefs"
            "set_hostname" "update_hostname" "set_password"
          ];
          cloud_config_modules = [
            "ssh-import-id" "keyboard" "runcmd" "disable_ec2_metadata"
            ];
          cloud_final_modules = [
            "write_files_deferred" "puppet" "chef" "ansible" "mcollective"
            "salt_minion" "reset_rmc" "scripts_per_once" "scripts_per_boot"
            "scripts_user" "ssh_authkey_fingerprints" "keys_to_console"
            "install_hotplug" "phone_home" "final_message"
          ];
        };
      };

      nebula.networks.home = {
        enable = true;
        isLighthouse = true;
        isRelay = true;
        cert = config.age.secrets.lighthouseNebulaCert.path; # lighthouse.crt
        key = config.age.secrets.lighthouseNebulaKey.path; # lighthouse.key
        ca = config.age.secrets.nebulaCaCert.path; # ca.crt
        firewall.inbound = lib.lists.forEach config.networking.firewall.interfaces."nebula.home".allowedTCPPorts (port: {
          inherit port;
          proto = "tcp";
          host = "any";
        });
      };

      headscale = {
        enable = true;
        address = config.constants.loopbackAddr;
        port = 8080;
        settings = {
          server_url = "https://${headscaleFQDN}";
          dns = {
            magic_dns = false;
            nameservers.global = [ "1.1.1.1" ]; # TODO: make nameservers constant
          };
        };
      };

      nginx = {
        virtualHosts = {
          ${headscaleFQDN} = {
            forceSSL = true;
            useACMEHost = config.networking.domain;
            locations = {
              "/" = {
                proxyPass = "http://${config.constants.loopbackAddr}:${toString config.services.headscale.port}";
                proxyWebsockets = true;
              };
              "/metrics".return = "403";
              "/api/v1/docs".return = "403";
              "/api/v1/openapi.yaml".return = "403";
            };
          };

          ${config.networking.fqdn} = {
            forceSSL = true;
            useACMEHost = config.networking.fqdn;
            locations."/" = {
              proxyPass = "http://${config.constants.loopbackAddr}:32400";
              proxyWebsockets = true;

              extraConfig = ''
                client_max_body_size 100M;
                proxy_buffering off;
                proxy_request_buffering off;
              '';
            };
          };
        };
      };

      fail2ban = let maxretry = 5; in {
        inherit maxretry;
        enable = true;
        bantime = "1h";
        jails = lib.genAttrs [ "nginx-botsearch" "nginx-forbidden" ] (filter: {
          settings = {
            inherit filter maxretry;
            enabled = true;
            logpath = "/var/log/nginx/error.log";
          };
        });
      };
    };

    # TODO: move to module for servers?
    system.autoUpgrade = {
      enable = false; # disabled: 512MB droplet OOMs while evaluating a rebuild
      allowReboot = false; # TODO: set with maintenance window?
      dates = "04:00";
      flake = "github:willpower3309/nixos-config#${hostName}";
      randomizedDelaySec = "45min";
    };

    environment.etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
  };
}
