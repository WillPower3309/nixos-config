{ inputs, ... }:

{
  flake.modules.nixos.plex = { config, lib, pkgs, ... }: let
    plexPort = 32400;
    localAddress = "${config.constants.loopbackAddr}:${toString plexPort}";
    baseDomain = config.networking.fqdn;

  in {
    services = {
      plex = {
        enable = true;
        dataDir = "/data/plex";
      };

      nginx.virtualHosts."plex.${baseDomain}" = {
        useACMEHost = baseDomain;
        forceSSL = true;
        kTLS = true;
        locations."/".proxyPass = "http://${localAddress}";

        # 1. clears the headers that plex uses to determine remote access
        # 2. enables proxying of websockets
        # 3. turns off buffering to reduce latency when watching video
        extraConfig = ''
          proxy_set_header Host "${localAddress}";
          proxy_set_header Referer "";
          proxy_set_header Origin "http://${localAddress}";

          proxy_set_header Sec-WebSocket-Extensions $http_sec_websocket_extensions;
          proxy_set_header Sec-WebSocket-Key $http_sec_websocket_key;
          proxy_set_header Sec-WebSocket-Version $http_sec_websocket_version;
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection "Upgrade";

          proxy_redirect off;
          proxy_buffering off;
        '';
      };
    };
  };
}
