{ inputs, lib, ... }:

let
  pkgs = import inputs.nixpkgs {
    system = "x86_64-linux";
    overlays = [ inputs.nix-snapshotter.overlays.default ];
  };

  name = "mosquitto";
  port = 1883;
  stateDir = "/var/lib/workloads/${name}";

  mosquittoConf = pkgs.writeTextFile {
    name = "mosquitto-conf";
    destination = "/mosquitto.conf";
    text = ''
    pid_file /run/mosquitto.pid

    listener ${toString port}
    protocol mqtt
    allow_anonymous true

    persistence true
    persistence_location /mosquitto/data

    log_dest stderr
    plog_dest file /mosquitto/log/mosquitto.log
    '';
  };

  mosquittoImage = pkgs.nix-snapshotter.buildImage {
    inherit name;
    resolvedByNix = true;
    copyToRoot = [ mosquittoConf ];
    config = {
      entrypoint = [ "${pkgs.mosquitto}/bin/mosquitto" "-c" "/mosquitto.conf" ];
      env = [ "TZ=America/Toronto" ];
      volumes = {
        "/mosquitto/data" = { };
        "/mosquitto/log" = { };
      };
    };
  };
in
{
  # MQTT broker for zigbee2mqtt (ha-skyconnect) and Home Assistant.

  flake.modules.nixos.cluster.services.k3s.manifests.${name}.content = {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {
      inherit name;
      labels.name = name;
    };
    spec = {
      replicas = 1;
      strategy.type = "Recreate";
      selector.matchLabels.name = name;
      template = {
        metadata.labels.name = name;
        spec = {
          containers = [
            {
              inherit name;
              image = "nix:0${mosquittoImage}";
              ports = [{
                name = "mqtt";
                containerPort = port;
              }];
              volumeMounts = [
                {
                  name = "state";
                  mountPath = "/mosquitto/data";
                  subPath = "data";
                }
                {
                  name = "state";
                  mountPath = "/mosquitto/log";
                  subPath = "log";
                }
              ];
            }
          ];
          volumes = [{
            name = "state";
            hostPath = {
              path = stateDir;
              type = "DirectoryOrCreate";
            };
          }];
          affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
            {
              matchExpressions = [
                {
                  key = "kubernetes.io/hostname";
                  operator = "In";
                  values = [ "node0" ];
                }
              ];
            }
          ];
        };
      };
    };
  };

  # in-cluster access (Home Assistant's MQTT integration)
  flake.modules.nixos.cluster.services.k3s.manifests."${name}-service".content = {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "${name}-service";
      labels.name = name;
    };
    spec = {
      type = "ClusterIP";
      selector.name = name;
      ports = [{
        inherit port;
        name = "mqtt";
        targetPort = port;
      }];
    };
  };

  # LAN access (zigbee2mqtt on ha-skyconnect, via mosquitto.${domain} →
  # floating VIP → node0 → svclb)
  flake.modules.nixos.cluster.services.k3s.manifests."${name}-lb".content = {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "${name}-lb";
      labels.name = name;
    };
    spec = {
      type = "LoadBalancer";
      externalTrafficPolicy = "Local";
      selector.name = name;
      ports = [{
        inherit port;
        name = "mqtt";
        targetPort = port;
      }];
    };
  };
}
