{ inputs, ... }:

{
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" "desktop";

  flake.modules.nixos.desktop = { config, lib, pkgs, ... }: {
    networking.hostName = "desktop";

    imports = with inputs.self.modules.nixos; [
      common
      graphical
      polkit
      syncthing
      tailscale
    ];

    boot.initrd = {
      availableKernelModules = [ "nvme" ];
      kernelModules = [ "amdgpu" ];
    };

    boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

    environment.etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;

    hardware = {
      enableAllFirmware = true;
      cpu.amd.updateMicrocode = config.hardware.enableRedistributableFirmware;
      amdgpu.initrd.enable = true;
    };

    users.users.llamacpp = {
      isSystemUser = true;
      group = "llamacpp";
      # ROCm needs /dev/dri which is gated by the video/render groups
      extraGroups = [ "video" "render" ];
    };
    users.groups.llamacpp = { };

    services.llama-cpp = {
      # TODO: api-key (age secret) + real apiKey in pi, server has no auth otherwise
      enable = true;
      package = pkgs.llama-cpp-rocm;
      openFirewall = true;
      settings = {
        host = "0.0.0.0";
        models-preset = (pkgs.formats.ini { }).generate "llama-models.ini" {
          "qwen4" = {
            hf-repo = "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS";
            alias = "qwen4";
          };
        };

        sleep-idle-seconds = 300;
        n-gpu-layers = "-1";
        n-cpu-moe = 0;
        ctx-size = 64000;
        parallel = 1; # Gives all of the context to the active coding session
        flash-attn = "on";
        cache-type-k = "q8_0";
        cache-type-v = "q8_0";
        override-tensor = "per_layer_token_embd=CPU";
        spec-type = "draft-mtp";
        spec-draft-n-max = 2;
        temp = 1.0;
        top-p = 0.95;
        top-k = 20;
        min-p = 0.0;
        repeat-penalty = 1.0;
        presence-penalty = 0.0;
      };
    };

    # persist the module's state/cache dirs across boot (impermanence)
    environment.persistence."${config.constants.persistentDir}".directories = [
      { directory = "/var/lib/llama-cpp"; user = "llamacpp"; group = "llamacpp"; }
      { directory = "/var/cache/llama-cpp"; user = "llamacpp"; group = "llamacpp"; }
    ];

    # the module hardens with a DynamicUser; ROCm needs the video/render
    # groups for /dev/dri, so run as our system user instead
    systemd.services.llama-cpp = {
      serviceConfig = {
        User = "llamacpp";
        Group = "llamacpp";
        DynamicUser = lib.mkForce false;
        # the 7900xtx is not officially supported by ROCm, point at the closest arch
        Environment = [
          "HSA_OVERRIDE_GFX_VERSION=11.0.0"
          "ROC_ENABLE_PRE_VEGA=0"
        ];
      };
    };

    # TODO: convert to systemd.mounts as described in https://nixos.wiki/wiki/NFS ?
    # TODO: move to photography module
    fileSystems."/mnt/photos" = {
      device = "10.1.10.6:/photos";
      fsType = "nfs";
      # lazy mount, disconnect after 10 minutes
      options = [ "x-systemd.automount" "noauto" "x-systemd.idle-timeout=600" ];
    };

    # find the device.name with `wpctl status` followed by `wpctl inspect <id>`
    services.pipewire.wireplumber = {
      enable = true;
      extraConfig = {
        "51-alsa-disable"."monitor.alsa.rules" = [{
          matches = [{ "device.name" = "~alsa_card.pci-*"; }];
          actions.update-props."device.disabled" = "true";
        }];
        "52-topping-profile"."monitor.alsa.rules" = [{
          matches = [{ "device.name" = "alsa_card.usb-Topping_DX5_II-00"; }];
          actions.update-props."device.profile" = "pro-audio";
        }];
        "53-topping-default"."monitor.audio.rules" = [{
          matches = [{ "node.name" = "~alsa_output.usb-Topping_DX5_II*"; }];
          actions.update-props."priority.session" = 2000;
        }];
        "54-scarlett-profile"."monitor.alsa.rules" = [{
          matches = [{ "device.name" = "alsa_card.usb-Focusrite_Scarlett_Solo_4th_Gen_S18HY203300821-00"; }];
          actions.update-props."device.profile" = "pro-audio";
        }];
      };
    };
  };
}
