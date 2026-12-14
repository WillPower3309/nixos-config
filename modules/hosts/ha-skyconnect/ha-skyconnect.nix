{ inputs, ... }:

let hostName = "ha-skyconnect"; in {
  flake.nixosConfigurations = inputs.self.lib.mkNixos "aarch64-linux" hostName;

  flake.networks."30".reservations = [{
    ip-address = "10.1.10.12";
    hostname = hostName;
    hw-address = "d8:3a:dd:4b:ed:01";
  }];

  flake.modules.nixos.${hostName} = { config, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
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

    services.zigbee2mqtt = {
      enable = true;

      settings = {
        permit_join = false; # should be toggled in web ui when devices need to be connected
        homeassistant.enabled = true;

        mqtt = {
          base_topic = "zigbee2mqtt";
          server = "mqtt://mosquitto.${config.constants.domain}:1883";
          # user = "your_mqtt_username";
          # password = "your_mqtt_password";
        };

        serial.port = "/dev/ttyUSB0";

        # Enables the local web interface
        frontend = {
          enabled = true;
          port = 8080;
          host = "0.0.0.0";
        };
      };
    };

    networking.firewall.allowedTCPPorts = [ config.services.zigbee2mqtt.settings.frontend.port ];

    environment.persistence.${config.constants.persistentDir}.directories = [
      config.services.zigbee2mqtt.dataDir
    ];

    environment.etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
  };
}
