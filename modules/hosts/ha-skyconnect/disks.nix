{ inputs, ... }:

let
  hostName = "ha-skyconnect";
  x86Pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux; # image builder runs as a VM on the x86_64 build host
in {
  flake.modules.nixos.${hostName} = { pkgs, ... }: {
    imports = [ inputs.disko.nixosModules.disko ];

    disko = {
      imageBuilder = {
        enableBinfmt = true;
        pkgs = x86Pkgs;
        kernelPackages = x86Pkgs.linuxPackages_latest;
      };
      devices = {
        disk.main = {
          device = "/dev/mmcblk0"; # SD Card
          type = "disk";
          imageSize = "6G"; # this is the minimum size needed, expand the /nix partition to fill the extra space on the disk afterwards
          imageName = "pi-${hostName}";
          content = {
            type = "gpt";
            partitions = {
              firmware = {
                size = "30M";
                priority = 1;
                type = "0700";
                content = {
                  type = "filesystem";
                  format = "vfat";
                  mountpoint = "/firmware";
                  postMountHook = let configTxt = pkgs.writeText "config.txt" ''
                    [pi4]
                    kernel=u-boot-rpi4.bin
                    enable_gic=1
                    armstub=armstub8-gic.bin
                    disable_overscan=1
                    arm_boost=1

                    [all]
                    arm_64bit=1

                    # U-Boot needs this to work, regardless of whether UART is actually used or not.
                    # Look in arch/arm/mach-bcm283x/Kconfig in the U-Boot tree to see if this is still
                    # a requirement in the future.
                    enable_uart=1
                    avoid_warnings=1
                  ''; in
                  toString (pkgs.writeScript "postMountHook.sh" ''
                    cd ${pkgs.raspberrypifw}/share/raspberrypi/boot && cp bootcode.bin fixup*.dat start*.elf *.dtb /mnt/firmware/
                    cp ${pkgs.raspberrypi-armstubs}/armstub8-gic.bin /mnt/firmware/armstub8-gic.bin
                    cp ${pkgs.ubootRaspberryPi4_64bit}/u-boot.bin /mnt/firmware/u-boot-rpi4.bin
                    cp ${configTxt} /mnt/firmware/config.txt
                  '');
                };
              };
              boot = {
                size = "1G";
                type = "EF00";
                attributes = [ 2 ]; # legacy BIOS bootable, so U-Boot scans this partition for extlinux.conf
                content = {
                  type = "filesystem";
                  format = "vfat";
                  mountpoint = "/boot";
                  mountOptions = [ "umask=0077" ];
                };
              };
              nix = {
                name = "root";
                size = "100%";
                content = {
                  type = "filesystem";
                  format = "ext4";
                  mountpoint = "/nix";
                };
              };
            };
          };
        };
        nodev."/" = {
          fsType = "tmpfs";
          mountOptions = [
            "size=128M"
            "defaults"
            "noatime"
            "mode=755"
          ];
        };
      };
    };
  };
}
