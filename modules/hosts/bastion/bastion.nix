{ inputs, lib, ... }:

# TODO: headscale, create restricted plex tunnel user
let
  hostName = "bastion";
  authorizedKey = builtins.readFile ../../features/ssh-client/id_ed25519.pub;
in
{
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" hostName;

  flake.modules.nixos.${hostName} = { config, pkgs, lib, ... }: {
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
        allowedTCPPorts = lib.mkForce [ 443 ]; # disable all TCP ports except 443 (HTTPS)
        allowedUDPPorts = [ 4242 ];
        # TODO: use headscale interface once nebula is replaced with headscale
        interfaces."nebula.home".allowedTCPPorts = config.services.openssh.ports; # SSH only through mesh VPN
      };
    };

    security.acme.certs."${config.networking.fqdn}".domain = lib.mkForce config.networking.fqdn;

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

    services = {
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

      nginx.virtualHosts = {
        "_" = {
          default = true;
          rejectSSL = true;
          locations."/".return = "444"; # nginx code: closes with no response
        };
        "${config.networking.fqdn}" = {
          forceSSL = true;
          useACMEHost = config.networking.fqdn;

          locations."/" = {
            proxyPass = "http://${config.constants.loopbackAddr}:32400";
            proxyWebsockets = true;

            extraConfig = ''
              client_max_body_size 100M;
              proxy_buffering off;
              proxy_request_buffering off;

              proxy_read_timeout 3600s;
              proxy_send_timeout 3600s;
            '';
          };
        };
      };

      fail2ban = {
        enable = true;
        maxretry = 2;
        bantime = "24h";
        bantime-increment = {
          enable = true;
          multipliers = "1 2 4 8 16 32 64";
          overalljails = true;
        };
        jails.nginx-plex-auth.settings = {
          enabled = true;
          filter = "nginx-http-auth";
          port = "http,https";
          logPath = "/var/log/nginx/access.log";
          findtime = 600;
          bantime = 3600;
        };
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
