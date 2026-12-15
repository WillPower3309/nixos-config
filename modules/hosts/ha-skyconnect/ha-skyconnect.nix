{ inputs, ... }:

let hostName = "ha-skyconnect"; in {
  flake.nixosConfigurations = inputs.self.lib.mkNixos "aarch64-linux" hostName;

  # TODO: subnet 30?
  flake.networks."10".reservations = [{
    ip-address = "10.1.10.12";
    hostname = hostName;
    hw-address = "d8:3a:dd:4b:ed:01";
  }];

  flake.modules.nixos.${hostName} = { config, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
      nginx
    ];

    powerManagement.cpuFreqGovernor = "powersave";
    nix.settings.auto-optimise-store = false;

    networking = {
      inherit hostName;
      wireless.enable = false;
    };

    hardware = {
      graphics.enable = false;
      bluetooth.enable = false;
    };

    boot = {
      consoleLogLevel = 7;
      kernelParams = [
        "console=ttyS0,115200n8"
        "console=ttyAMA0,115200n8"
        "console=tty0" # last console= is /dev/console, so HDMI gets kernel output and the systemd initrd
      ];

      lanzaboote.enable = false;
      loader = {
        generic-extlinux-compatible.enable = true;
        systemd-boot.enable = false;
        grub.enable = false;
      };
    };

    # zigbee2mqtt needs access to the SkyConnect serial port (root:dialout 0660)
    #users.users.zigbee2mqtt.extraGroups = [ "dialout" ];

    services = {
      zigbee2mqtt = {
        enable = true;
        settings = {
          permit_join = false; # should be toggled in web ui when devices need to be connected
          homeassistant.enabled = true;
          mqtt = {
            base_topic = "zigbee2mqtt";
            server = "mqtt://mosquitto.${config.constants.domain}:1883";
          };
          serial = {
            adapter = "ember";
            port = "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_a6a8d31fa196ed11a888c998a7669f5d-if00-port0";
          };
          frontend = {
            enabled = true;
            port = 8080;
            host = config.constants.loopbackAddr;
          };
          advanced.channel = 25; # to prevent 2.4 GHz wifi AP interference
        };
      };

      nginx.virtualHosts."${config.networking.fqdn}" = {
        forceSSL = true;
        useACMEHost = config.networking.fqdn;
        locations."/" = {
          proxyPass = "http://${config.services.zigbee2mqtt.settings.frontend.host}:${toString config.services.zigbee2mqtt.settings.frontend.port}";
          proxyWebsockets = true;
        };
      };
    };

    environment = {
      persistence.${config.constants.persistentDir}.directories = [
        config.services.zigbee2mqtt.dataDir
      ];
      etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
    };
  };
}
