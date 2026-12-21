{ inputs, lib, ... }:

let
  pkgs = import inputs.nixpkgs {
    system = "x86_64-linux";
    overlays = [ inputs.nix-snapshotter.overlays.default ];
  };

  name = "mosquitto";
  port = 1883;
  uid = 1883;
  stateDir = "/var/lib/workloads/${name}";

  # TODO: allow_anonymous false and use password_file, where each line follows: username:hashed_password
  # it should be owned by the mosquitto user/group with 0700 permissions (chmod 0700)
  # generate a password file declaratively using mosquitto_passwd -b -c /mosquitto/config/passwd <username> <password> and point password_file to it in mosquitto.conf
  # find a way to let ha-skyconnect use this secret too for its module parameters
  mosquittoConf = pkgs.writeTextFile {
    name = "mosquitto-conf";
    destination = "/mosquitto.conf";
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

  mosquittoImage = pkgs.nix-snapshotter.buildImage {
    inherit name;
    resolvedByNix = true;
    copyToRoot = [ mosquittoConf sortLast ];
    config = {
      user = "${toString uid}:${toString uid}";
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
  flake.networks."10".extraDnsRecords = [{
    fqdn = "${name}.willmckinnon.com";
    ip-address = "10.1.10.20"; # cluster VIP (hosts/cluster/cluster.nix)
  }];

  flake.modules.nixos.cluster = { config, ... }: {
    systemd.tmpfiles.rules = [
      "d ${stateDir}/data 0770 ${toString uid} ${toString uid} -"
      "d ${stateDir}/log 0770 ${toString uid} ${toString uid} -"
    ];

    networking.firewall.interfaces."sfp0.10".allowedTCPPorts = [ port ];

    services.k3s.manifests = {
      ${name}.content = {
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
      "${name}-service".content = {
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

      # LAN access (for ha-skyconnect)
      "${name}-lb".content = {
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
    };
  };
}
