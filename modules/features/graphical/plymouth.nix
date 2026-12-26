{
  flake.modules.nixos.plymouth = {
    boot = {
      plymouth.enable = true;

      kernelParams = [
        "quiet"
        "plymouth.use-simpledrm"
        "amdgpu.seamless=1"
        "vt.global_cursor_default=0"
        "plymouth.ignore-serial-consoles"
      ];
      consoleLogLevel = 0;
      loader.timeout = 0;
    };
  };
}
