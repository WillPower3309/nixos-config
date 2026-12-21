{ inputs, lib, ... }:

let
  pkgs = inputs.nixpkgs.legacyPackages."x86_64-linux";
  name = "unifi-os";
  port = 443; # unifi-os serves a self-signed cert (CN=unifi.local)
  stateDir = "/var/lib/workloads/${name}";
  unifiIP = "10.1.10.21"; # UniFi device VIP (vrid 2, follows the unifi pod)

  # Ubiquiti only ships the image inside its installer, use lemker's repackaging
  # update imageDigest (with the tag) from `skopeo inspect docker://ghcr.io/lemker/unifi-os-server:<tag>`,
  # then hash from the build's mismatch error
  image = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/lemker/unifi-os-server";
    imageDigest = "sha256:c0136d42d238b9574d93676aada3f61971ffb6bcbe2a3050627a9fa7ced7c878";
    hash = "sha256-UTntYDj28k/EGHcBqW1j+QvTtvE9AiQN633Dwm3nQ7M=";
    finalImageTag = "v1.8.0";
  };

  state = {
    "/persistent" = "persistent";
    "/var/log" = "log";
    "/data" = "data";
    "/srv" = "srv";
    "/var/lib/unifi" = "unifi";
    "/var/lib/mongodb" = "mongodb";
    "/etc/rabbitmq/ssl" = "rabbitmq-ssl";
  };

  # what the image expects as tmpfs, for systemd and unifi
  tmpfs = [ "/run" "/tmp" "/var/lib/journal" "/var/opt/unifi/tmp" ];
in {
  # LAN DNS: served on the cluster VIP via traefik ingress
  flake.networks."10" = {
    reservations = [{
      hostname = "unifi";
      ip-address = unifiIP;
      hw-address = "00:00:5e:00:01:02";
    }];
    extraDnsRecords = [
      {
        # unadopted UniFi devices default to informing http://unifi:8080/inform
        fqdn = "unifi";
        ip-address = unifiIP;
      }
      {
        fqdn = "${name}.willmckinnon.com";
        ip-address = "10.1.10.20"; # cluster VIP (hosts/cluster/cluster.nix)
      }
    ];
  };

  flake.modules.nixos.cluster = { config, node, ... }: {
    networking.firewall.interfaces."sfp0.10" = { # TODO: lan interface const?
      allowedTCPPorts = [
        8080 # unifi controller /inform (device VIP)
        8443 # unifi device protocol, TLS (device VIP)
      ];
      allowedUDPPorts = [
        3478 # unifi STUN (device VIP)
      ];
    };

    services.keepalived = {
      enableScriptSecurity = true; # required whenever any vrrp_script is present
      vrrpInstances.lan-unifi = {
        interface = "sfp0.10"; # TODO: find a way to pass this?
        virtualRouterId = 2;
        priority = node.priority;
        virtualIps = [{ addr = "${unifiIP}/24"; }];
        trackScripts = [ "check-unifi" ];
      };
      vrrpScripts.check-unifi = {
        script = "${pkgs.writeShellScript "check-unifi" ''
          #!${pkgs.bash}/bin/bash
          [ -n "$(/run/current-system/sw/bin/kubectl get pods -n default -l app=unifi-os \
            --field-selector spec.nodeName=$HOSTNAME,status.phase=Running --no-headers 2>/dev/null)" ]
        ''}";
        user = "root"; # kubectl needs the cluster admin credentials
        interval = 5; # seconds between checks
        weight = 100;
        fall = 3;
        rise = 1;
      };
    };

    services.k3s.manifests = {
      ${name}.content = {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          inherit name;
          namespace = "default";
        };
        spec = {
          replicas = 1;
          strategy.type = "Recreate"; # only one pod can use the hostPath state
          selector.matchLabels.app = name;
          template = {
            metadata.labels.app = name;
            spec = {
              # pinned to node0: the state lives on node0's disk (until ceph)
              affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [{
                matchExpressions = [{
                  key = "kubernetes.io/hostname";
                  operator = "In";
                  values = [ "node0" ];
                }];
              }];

              # the image stops systemd with its STOPSIGNAL; give the services time to shut down
              terminationGracePeriodSeconds = 95;

              containers = [{
                inherit name;
                # nix-snapshotter loads the image from the store path (in every node's closure via this manifest)
                image = "nix:0${image}";
                imagePullPolicy = "IfNotPresent";
                # systemd runs as PID 1 and needs a writable cgroup tree
                securityContext.privileged = true;
                env = [{ name = "TZ"; value = "America/Toronto"; }];
                # one volume each for state and tmpfs, with a subPath per mount (kubelet creates missing subdirectories)
                volumeMounts = lib.mapAttrsToList (path: subPath: { name = "state"; mountPath = path; inherit subPath; }) state
                  ++ map (path: { name = "tmpfs"; mountPath = path; subPath = lib.removePrefix "/" path; }) tmpfs;
              }];

              volumes = [
                { name = "state"; hostPath = { path = stateDir; type = "DirectoryOrCreate"; }; }
                { name = "tmpfs"; emptyDir.medium = "Memory"; }
              ];
            };
          };
        };
      };

      "${name}-service".content = {
        apiVersion = "v1";
        kind = "Service";
        metadata = { inherit name; namespace = "default"; };
        spec = {
          selector.app = name; # matches the Deployment's pod labels
          ports = [{ inherit port; targetPort = port; }];
        };
      };

      # Device-facing load balancer for UniFi hardware
      # k3s's service-lb (klipper-lb) forwards both TCP and UDP; its svclb pod is
      # pinned to the node hosting the unifi pod, and the keepalived VIP (unifiIP
      # in cluster.nix, vrid 2) follows that same node.
      "${name}-device-lb".content = {
        apiVersion = "v1";
        kind = "Service";
        metadata = { name = "${name}-device"; namespace = "default"; };
        spec = {
          type = "LoadBalancer"; # required for k3s's service-lb to create the svclb pod, and for externalTrafficPolicy
          selector.app = name;
          externalTrafficPolicy = "Local"; # preserves device source IPs; pins the svclb pod to the unifi pod's node
          ports = [
            { name = "inform"; port = 8080; targetPort = 8080; protocol = "TCP"; } # /inform: TNBU binary, adoption and re-inform
            { name = "data"; port = 8443; targetPort = 8443; protocol = "TCP"; } # device protocol (TLS): config, stats, video
            { name = "stun"; port = 3478; targetPort = 3478; protocol = "UDP"; } # STUN: device external-IP discovery
          ];
        };
      };

      "${name}-ingress".content = {
        apiVersion = "traefik.io/v1alpha1";
        kind = "IngressRoute";
        metadata = { inherit name; namespace = "default"; };
        spec = {
          entryPoints = [ "websecure" ];
          routes = [{
            kind = "Rule";
            match = "Host(\`${name}.${config.networking.domain}\`)";
            services = [{
              inherit name port;
              scheme = "https";
              serversTransport = name;
            }];
          }];
        };
      };

      "${name}-servers-transport".content = {
        apiVersion = "traefik.io/v1alpha1";
        kind = "ServersTransport";
        metadata = { inherit name; namespace = "default"; };
        spec = { insecureSkipVerify = true; };
      };
    };
  };
}
