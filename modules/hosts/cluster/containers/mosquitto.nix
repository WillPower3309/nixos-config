{ inputs, lib, ... }:

let
  pkgs = import inputs.nixpkgs {
    system = "x86_64-linux";
    overlays = [ inputs.nix-snapshotter.overlays.default ];
  };

  name = "mosquitto";
  port = 1883;
  stateDir = "/var/lib/workloads/${name}";

  # TODO: To make an external Mosquitto instance auto-discoverable on your network, advertise _mqtt._tcp.local using Avahi on the host (e.g., /etc/avahi/services/mqtt.service). then migrate unifi-os to this too? IDK maybe DNS there is cleaner
  # If you run Home Assistant in Docker, set network_mode: host on the Home Assistant container. Bridge networking blocks mDNS/Zeroconf multicast packets (224.0.0.251), which prevents Home Assistant from seeing auto-discovered devices.

  # TODO: allow_anonymous false and use password_file, where each line follows: username:hashed_password
  # it should be owned by the mosquitto user/group (mosquitto:mosquitto) with 0700 permissions (chmod 0700), otherwise Mosquitto logs a warning or refuses to read it depending on the version
  # you can generate a password file declaratively using mosquitto_passwd -b -c /mosquitto/config/passwd <username> <password> and point password_file to it in mosquitto.conf
  # we can then use agenix and / or some k3s secret feature
  # find a way to let ha-skyconnect use this secret too for its module parameters
  mosquittoConf = pkgs.writeTextFile {
    name = "mosquitto-conf";
    destination = "/mosquitto.conf";
    # NOTE: the container runs as the mosquitto uid (see `user` in the image
    # config below), so no pid_file (only written when starting as root), and
    # all state paths must be writable by 1883 (tmpfiles rules in cluster.nix).
    text = ''
      listener ${toString port}
      protocol mqtt
      allow_anonymous true

      persistence true
      persistence_location /mosquitto/data

      log_dest stderr
      log_dest file /mosquitto/log/mosquitto.log
    '';
  };

  # WORKAROUND for https://github.com/pdtpartners/nix-snapshotter/issues/183
  sortLast = pkgs.runCommand "nix-snapshotter-sort-last-2175170" {
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = "sha256-pQpattmS9VmO3ZIQUFn66az8GSmB4IvYhTTCFn6SUmo=";
  } "mkdir $out";

  # TODO: -c or configMap?
  mosquittoImage = pkgs.nix-snapshotter.buildImage {
    inherit name;
    resolvedByNix = true;
    copyToRoot = [ mosquittoConf sortLast ];
    config = {
      # run as the mosquitto user, not root (uid/gid matches the ownership of
      # the hostPath state dirs, see the tmpfiles rules in cluster.nix)
      user = "1883:1883";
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
  # LAN DNS: served on the cluster VIP (fixed port 1883, no ingress)
  flake.networks."10".extraDnsRecords = [{
    fqdn = "${name}.willmckinnon.com";
    ip-address = "10.1.10.20"; # cluster VIP (hosts/cluster/cluster.nix)
  }];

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
              ports = [
                { name = "mqtt"; containerPort = port; }
              ];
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
      ports = [
        { inherit port; name = "mqtt"; targetPort = port; }
      ];
    };
  };

  # LAN access (for ha-skyconnect)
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
