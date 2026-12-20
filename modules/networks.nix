{ lib, ... }:

let
  reservationType = lib.types.submodule {
    options = {
      ip-address = lib.mkOption { type = lib.types.str; };
      hostname = lib.mkOption { type = lib.types.str; };
      hw-address = lib.mkOption { type = lib.types.str; };
    };
  };

  dnsRecordType = lib.types.submodule {
    options = {
      ip-address = lib.mkOption { type = lib.types.str; };
      fqdn = lib.mkOption { type = lib.types.str; };
    };
  };

  networkType = lib.types.submodule {
    options = {
      internet = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
      trusted = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
      reservations = lib.mkOption {
        type = lib.types.listOf reservationType;
        default = [];
      };
      extraDnsRecords = lib.mkOption {
        type = lib.types.listOf dnsRecordType;
        default = [];
      };
    };
  };
in {
  options.flake.networks = lib.mkOption {
    type = lib.types.lazyAttrsOf networkType;
  };

  config.flake.networks = {
    # trusted
    "10" = {
      internet = true;
      trusted = true;
      reservations = [
        { ip-address = "10.1.10.5"; hw-address = "6c:63:f8:ae:e3:d7"; hostname = "access-point"; }
        { ip-address = "10.1.10.6"; hw-address = "9c:6b:00:19:ed:ff"; hostname = "server"; }
        { ip-address = "10.1.10.8"; hw-address = "04:7c:16:76:a9:9c"; hostname = "desktop"; }
        { ip-address = "10.1.10.10"; hw-address = "c0:f5:35:f4:95:bd"; hostname = "3d-printer"; }
        { ip-address = "10.1.10.11"; hw-address = "00:06:78:ff:86:2c"; hostname = "denon-avr"; }
      ];
    };
    # guest
    "20" = { internet = true; };
    # iot
    "30" = { };
    # management (TODO: remove this when moved to VMs)
    "100" = { };
  };
}
