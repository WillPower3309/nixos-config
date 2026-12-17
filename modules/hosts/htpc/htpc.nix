{ inputs, lib, ... }:

let hostName = "htpc"; in {
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" hostName;

  flake.networks."10".reservations = [{
    ip-address = "10.1.10.9";
    hostname = hostName;
    hw-address = "54:b2:03:93:42:2e";
  }];

  flake.modules.nixos.htpc = { config, pkgs, lib, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      sound
      ssh-server
    ];

    boot = {
      lanzaboote.enable = false; # TODO: enable
      initrd = {
        availableKernelModules = [ "xhci_pci" "nvme" "usb_storage" ];
        kernelModules = [ "i915" ];
      };
      kernelParams = [ "i915.enable_psr=0" ];
      # tune network for high-bitrate game streaming
      kernel.sysctl = {
        "net.core.rmem_max" = 16777216;
        "net.core.wmem_max" = 16777216;
        "net.ipv4.tcp_low_latency" = 1;
      };
    };

    hardware = {
      cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
      enableAllFirmware = true;
      bluetooth.enable = false;

      graphics = {
        enable = true;
        enable32Bit = true; # needed for steam
        extraPackages = with pkgs; [
          intel-media-driver
          intel-vaapi-driver
        ];
      };
    };
    powerManagement.cpuFreqGovernor = "performance";

    networking = {
      inherit hostName;
      wireless.enable = lib.mkForce false;
    };

    users.users."${hostName}" = {
      isNormalUser = true;
      extraGroups = [ "video" "audio" "input" "render" ];
    };

    services.greetd = {
      enable = true;
      settings = rec {
        initial_session = {
          command = "steam-gamescope";
          user = hostName;
        };
        default_session = initial_session;
      };
    };

    programs = {
      steam = {
        enable = true;
        gamescopeSession = {
          enable = true;
          args = [
            "-W" "3840"
            "-H" "2160"
            "-r" "60"
            "--rt" # enable realtime thread priority
          ];
        };
      };
      gamescope.capSysNice = true;
    };

    environment = {
      persistence."${config.constants.persistentDir}".directories = [{
        user = hostName;
        directory = "/home/${hostName}";
      }];
      etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
    };

    system.userActivationScripts.steamShortcuts = let
      plex-htpc-nosandbox = pkgs.symlinkJoin {
        name = "plex-htpc-nosandbox";
        paths = [ pkgs.plex-htpc ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram $out/bin/plex-htpc \
            --add-flags "--no-sandbox" \
            --set QTWEBENGINE_DISABLE_SANDBOX 1 \
            --unset LD_PRELOAD \
            --set FONTCONFIG_FILE ${pkgs.fontconfig.out}/etc/fonts/fonts.conf \
            --set FONTCONFIG_PATH ${pkgs.fontconfig.out}/etc/fonts
        '';
      };
      steamId = "167534337";
      games = [
        [ "Plex" "${plex-htpc-nosandbox}/bin/plex-htpc" ]
        [ "YouTube" "${pkgs.vacuum-tube}/bin/VacuumTube" ]
      ];
      vdfGen = pkgs.writers.writePython3 "vdf-gen" { } ''
        import json
        import struct
        import sys
        import zlib
        games = json.loads(sys.argv[1])
        out = bytearray(b"\x00shortcuts\x00")
        for i, (name, exe) in enumerate(games):
            qexe = f'"{exe}"'
            appid = (zlib.crc32((qexe + name).encode()) | 0x80000000) & 0xFFFFFFFF
            out += b"\x00" + str(i).encode() + b"\x00"
            out += b"\x02appid\x00" + struct.pack("<I", appid)
            for k, v in [("AppName", name), ("Exe", qexe)]:
                out += b"\x01" + k.encode() + b"\x00" + v.encode() + b"\x00"
            out += b"\x00tags\x00\x08\x08"
        open(sys.argv[2], "wb").write(out + b"\x08\x08")
      '';
      shortcutsVdf = pkgs.runCommand "shortcuts.vdf" { } ''
        ${vdfGen} '${builtins.toJSON games}' $out
      '';
    in ''
      dir="$HOME/.local/share/Steam/userdata/${steamId}/config"
      [ -d "$HOME/.local/share/Steam/userdata/${steamId}" ] && mkdir -p "$dir" && install -m 644 ${shortcutsVdf} "$dir/shortcuts.vdf"
    '';
  };
}

