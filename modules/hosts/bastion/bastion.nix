{ inputs, lib, ... }:

let
  hostName = "bastion";
in
{
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" hostName;

  flake.modules.nixos.${hostName} = { config, lib, pkgs, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
      nginx
      tailscale
    ];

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
      kernel.sysctl = {
        # Reverse-path filter to drop spoofed-source packets.
        "net.ipv4.conf.all.rp_filter" = 1;
        "net.ipv4.conf.default.rp_filter" = 1;

        # Do not accept source-routed packets.
        "net.ipv4.conf.all.accept_source_route" = 0;
        "net.ipv4.conf.default.accept_source_route" = 0;
        "net.ipv6.conf.all.accept_source_route" = 0;
        "net.ipv6.conf.default.accept_source_route" = 0;

        # Do not accept ICMP redirects (prevents route manipulation).
        "net.ipv4.conf.all.accept_redirects" = 0;
        "net.ipv4.conf.default.accept_redirects" = 0;
        "net.ipv6.conf.all.accept_redirects" = 0;
        "net.ipv6.conf.default.accept_redirects" = 0;

        # Do not send ICMP redirects (this host is not a router).
        "net.ipv4.conf.all.send_redirects" = 0;
        "net.ipv4.conf.default.send_redirects" = 0;

        # Enable SYN cookies to resist SYN-flood attacks.
        "net.ipv4.tcp_syncookies" = 1;

        # Ignore ICMP broadcast pings (smurf amplification).
        "net.ipv4.icmp_echo_ignore_broadcasts" = 1;

        # Ignore bogus ICMP error responses.
        "net.ipv4.icmp_ignore_bogus_error_responses" = 1;

        # Log packets with impossible source addresses.
        "net.ipv4.conf.all.log_martians" = 1;
        "net.ipv4.conf.default.log_martians" = 1;
      };
    };

    networking = {
      inherit hostName;
      domain = config.constants.domain;
      useDHCP = lib.mkForce false;
      firewall = {
        allowedTCPPorts = lib.mkForce [ 80 443 ]; # disable all TCP ports except 80 & 443 (HTTPS)
        interfaces.${config.services.tailscale.interfaceName}.allowedTCPPorts = config.services.openssh.ports; # SSH only through tailscale
      };
    };

    security.acme.certs.${config.networking.domain}.domain = "*.${config.networking.domain}";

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

      headscale = {
        enable = true;
        address = config.constants.loopbackAddr;
        port = 8080;
        settings = {
          server_url = "https://${headscaleFQDN}";
          logtail.enabled = false;
          disable_check_updates = true;

          dns = let
            tailnetNodes = {
              "plex.server" = "100.64.0.1";
              "syncthing.server" = "100.64.0.1";
              "radicale.server" = "100.64.0.1";
              "radarr.server" = "100.64.0.1";
              "sonarr.server" = "100.64.0.1";
              "prowlarr.server" = "100.64.0.1";
              "transmission.server" = "100.64.0.1";
              "meshcentral.server" = "100.64.0.1";
              "tandoor.server" = "100.64.0.1";
              server = "100.64.0.1";
              bastion = "100.64.0.2";
              desktop = "100.64.0.3";
              laptop = "100.64.0.4";
              node0 = "100.64.0.5";
            };
          in {
            magic_dns = true;
            base_domain = "ts.${config.networking.domain}";
            override_local_dns = false;
            # TODO: point to a file which is generated dynamically, hooked to DB updates
            extra_records = lib.mapAttrsToList (host: ip: {
              name = "${host}.${config.networking.domain}";
              type = "A";
              value = ip;
            }) tailnetNodes;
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

          # TODO: split brain DNS: use plex.willmckinnon.com as the only domain name for all plex access
          ${config.networking.fqdn} = {
            forceSSL = true;
            useACMEHost = config.networking.fqdn;
            locations."/" = {
              # use `$upstream` to skip DNS resolution at startup, to avoid tailscale / headscale DNS race
              extraConfig = ''
                resolver 100.100.100.100 valid=30s;
                set $upstream "plex.server.${config.networking.domain}";

                proxy_pass https://$upstream;
                proxy_ssl_server_name on;
                proxy_ssl_name $upstream;

                # defining any proxy_set_header at this level drops the inherited recommended* headers, so they are restated
                proxy_set_header Host $upstream;
                proxy_set_header X-Real-IP $remote_addr;
                proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                proxy_set_header X-Forwarded-Proto $scheme;

                client_max_body_size 100M;
                proxy_buffering off;
                proxy_request_buffering off;
              '';
              proxyWebsockets = true;
            };
          };
        };
      };

      fail2ban = let maxretry = 5; in {
        inherit maxretry;
        enable = true;
        bantime = "1h";
        jails = {
          # botsearch matches 404s to known bot paths in the access log
          nginx-botsearch.settings = {
            enabled = true;
            filter = "nginx-botsearch";
            backend = "auto";
            logpath = "/var/log/nginx/access.log";
            inherit maxretry;
          };
        };
      };
    };

    systemd.services = {
      tailscaled.after = [ "headscale.service" ];
      nginx.after = [ "tailscaled.service" ];
    };

    system.autoUpgrade = {
      enable = false; # TODO
      allowReboot = true;
      dates = "04:00";
      flake = "github:willpower3309/nixos-config/auto-update#${hostName}";
      randomizedDelaySec = "45min";
    };

    environment = {
      persistence.${config.constants.persistentDir}.directories = [{
        directory = "/var/lib/headscale";
        user = "headscale";
        group = "headscale";
        mode = "0750";
      }];
      etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
    };
  };
}

