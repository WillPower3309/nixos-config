{ inputs, lib, ... }:

let
  clusterInterface = "eth0";
  lanInterface = "sfp0";
  lanVlan = 10; # TODO: understand why we have to tag when the trunk port default is 10
  lanVlanInterface = "${lanInterface}.${toString lanVlan}";

  # TODO: pass host key too
  nodes = {
    node0 = {
      lanIpAddress = "10.1.10.3";
      lanMacAddress = "38:05:25:31:58:aa";
      clusterIpAddress = "10.1.90.1";
      clusterMacAddress = "38:05:25:31:58:ac";
      priority = 101;
    };
#    node1 = {
#      lanIpAddress = "10.1.10.4";
#      lanMacAddress = "";
#      clusterIpAddress = "10.1.90.2";
#      clusterMacAddress = "";
#      priority = 100;
#    };
#    node2 = {
#      lanIpAddress = "10.1.10.5";
#      lanMacAddress = "";
#      clusterIpAddress = "10.1.90.3";
#      clusterMacAddress = "";
#      priority = 99;
#    };
  };

  initNode = "node0";
  virtualIP = "10.1.10.20";
  unifiIP = "10.1.10.21"; # UniFi device VIP (vrid 2, follows the unifi pod)
  traefikGID = "65532";

# TODO: NTP?
in {
  flake.nixosConfigurations = lib.concatMapAttrs (hostName: _:
    inputs.self.lib.mkNixos "x86_64-linux" hostName
  ) nodes;

  flake.networks."10".reservations = [
    # keepalived's VRRPv2 virtual MAC is 00:00:5e:00:01:<vrid>
    {
      hostname = "cluster";
      ip-address = virtualIP;
      hw-address = "00:00:5e:00:01:01";
    }
    {
      hostname = "unifi";
      ip-address = unifiIP;
      hw-address = "00:00:5e:00:01:02";
    }
  ] ++ lib.mapAttrsToList (hostName: node: {
    hostname = hostName;
    ip-address = node.lanIpAddress;
    hw-address = node.lanMacAddress;
  }) nodes;

  flake.networks."10".extraDnsRecords = [{
    # bare "unifi" at the root, so it resolves even without the DHCP search
    # domain (unadopted UniFi devices default to informing http://unifi:8080/inform)
    fqdn = "unifi";
    ip-address = unifiIP;
  }];

  flake.modules.nixos = lib.mapAttrs (hostName: node: { config, pkgs, lib, ... }: {
    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
      tailscale
      cluster # the pods (home-assistant.nix, unifi-os.nix) TODO: better name
    ];

    # authorize connected USB4 devices so their network interfaces auto appear
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"
    '';

    networking = {
      inherit hostName;
      usePredictableInterfaceNames = false; # TODO: needed given the systemd.network.links?
      useDHCP = false;
      firewall = {
        # pods on flannel (coredns, metrics-server) reach the API server and kubelet through these
        trustedInterfaces = [ "cni0" "flannel.1" ];
        interfaces = {
          "${lanVlanInterface}" = {
            allowedTCPPorts = [
              80
              443
              6443 # kubectl from the LAN
              8080 # unifi controller /inform (device VIP)
              8443 # unifi device protocol, TLS (device VIP)
              1883 # mosquitto for home assistant MQTT
            ];
            allowedUDPPorts = [
              3478 # unifi STUN (device VIP)
            ];
          };
          "${clusterInterface}" = {
            allowedTCPPorts = [
              6443 # API server
              2379 2380 # etcd
              10250 # kubelet
            ];
            allowedUDPPorts = [ 8472 ]; # flannel vxlan
          };
        };
      };
    };

    # TODO: seaweedfs USB4 mesh network: https://fangpenlin.com/posts/2024/01/14/high-speed-usb4-mesh-network/
    # TODO: fallback routing for mesh network: https://pve.proxmox.com/wiki/Full_Mesh_Network_for_Ceph_Server#Routed_Setup_(with_Fallback)
    systemd.network = {
      enable = true;
      links = {
        "10-${lanInterface}" = {
          matchConfig.PermanentMACAddress = node.lanMacAddress;
          linkConfig.Name = lanInterface;
        };
        "10-${clusterInterface}" = {
          matchConfig.PermanentMACAddress = node.clusterMacAddress;
          linkConfig.Name = clusterInterface;
        };
      };
      netdevs."20-${lanVlanInterface}" = {
        netdevConfig = {
          Kind = "vlan";
          Name = lanVlanInterface;
        };
        vlanConfig.Id = lanVlan;
      };
      networks = {
        "10-${lanInterface}" = {
          matchConfig.Name = lanInterface;
          networkConfig = {
            VLAN = [ lanVlanInterface ];
            LinkLocalAddressing = "no";
          };
          linkConfig.RequiredForOnline = "carrier";
        };
        "15-${lanVlanInterface}" = {
          matchConfig.Name = lanVlanInterface;
          DHCP = "no";
          address = [ "${node.lanIpAddress}/24" ];
          gateway = [ "10.1.10.1" ];
        };
        "20-${clusterInterface}" = {
          matchConfig.Name = clusterInterface;
          DHCP = "no";
          address = [ "${node.clusterIpAddress}/24" ];
        };
      };
    };

    boot = {
      kernelModules = [ "thunderbolt_net" ];

      # the LUKS2 volume is unlocked by the TPM (enrolled against PCR 7, the Secure Boot state)
      initrd = {
        luks.devices.crypted.crypttabExtraOpts = [ "tpm2-device=auto" ];
        systemd.tpm2.enable = true;
      };
    };

    hardware.enableAllFirmware = true;

    age.secrets.cloudflare-token = {
      file = ./cloudflare-token.age;
      group = traefikGID;
      mode = "0440";
    };

    services = {
      # TODO: joining needs a shared token (agenix tokenFile)
      k3s = {
        enable = true;
        role = "server";
        clusterInit = hostName == initNode;
        serverAddr = lib.mkIf (hostName != initNode) "https://${nodes.${initNode}.clusterIpAddress}:6443";
        nodeIP = node.clusterIpAddress;
        extraFlags = [
          "--snapshotter nix"
          "--flannel-iface=${clusterInterface}"
          "--kube-controller-manager-arg=terminated-pod-gc-threshold=20"
          "--tls-san=${node.lanIpAddress}" # kubectl from the LAN
          "--tls-san=${virtualIP}"
        ];
        gracefulNodeShutdown.enable = true;

        manifests = {
          # systemd-resolved runs on loopback, which CoreDNS can't reach, making K3s
          # fallback to public DNS. Override the DNS to point to the router's DNS
          coredns-custom = {
            content = {
              apiVersion = "v1";
              kind = "ConfigMap";
              metadata = { name = "coredns-custom"; namespace = "kube-system"; };
              data."lan-dns.override" = "forward ${config.constants.domain} 10.1.10.1";
            };
          };
          traefik-acme = {
            content = {
              apiVersion = "helm.cattle.io/v1";
              kind = "HelmChartConfig";
              metadata = {
                name = "traefik";
                namespace = "kube-system";
              };
              spec.valuesContent = ''
                ports:
                  web:
                    http:
                      redirections:
                        entryPoint:
                          to: websecure
                          scheme: https
                          permanent: true
                additionalArguments:
                  - "--entrypoints.websecure.http.tls=true"
                  - "--entrypoints.websecure.http.tls.certResolver=letsencrypt"
                  - "--certificatesresolvers.letsencrypt.acme.email=contact@${config.constants.domain}"
                  - "--certificatesresolvers.letsencrypt.acme.storage=/data/acme.json"
                  - "--certificatesresolvers.letsencrypt.acme.dnschallenge.provider=cloudflare"
                  - "--certificatesresolvers.letsencrypt.acme.dnschallenge.resolvers=1.1.1.1:53"
                persistence:
                  enabled: true
                  path: /data
                env:
                  - name: CLOUDFLARE_DNS_API_TOKEN_FILE
                    value: /etc/traefik/cloudflare-token
                podSecurityContext:
                  runAsGroup: ${traefikGID}
                additionalVolumeMounts:
                  - name: cloudflare-token
                    mountPath: /etc/traefik/cloudflare-token
                    readOnly: true
                deployment:
                  additionalVolumes:
                    - name: cloudflare-token
                      hostPath:
                        path: ${config.age.secrets.cloudflare-token.path}
                        type: File
              '';
            };
          };
        };
      };

      keepalived = {
        enable = true;
        openFirewall = true;
        enableScriptSecurity = true; # required whenever any vrrp_script is present
        vrrpInstances.lan = {
          interface = "${lanInterface}.${toString lanVlan}";
          virtualRouterId = 1;
          priority = node.priority;
          virtualIps = [{ addr = "${virtualIP}/24"; }];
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
        vrrpInstances.lan-unifi = {
          interface = "${lanInterface}.${toString lanVlan}";
          virtualRouterId = 2;
          priority = node.priority;
          virtualIps = [{ addr = "${unifiIP}/24"; }];
          trackScripts = [ "check-unifi" ];
        };
      };
    };

    # the nix snapshotter shells out to nix-store; keep it on the k3s service PATH
    systemd.services.k3s.path = [ pkgs.nix ];

    # mosquitto runs as uid/gid 1883 (OCI image `User`), so
    # the hostPath state dirs it writes to must be owned by that uid/gid.
    # "Z" recursively chowns existing root-owned files (e.g. mosquitto.db).
    systemd.tmpfiles.rules = [
      "d /var/lib/workloads/mosquitto/data 0770 1883 1883 -"
      "d /var/lib/workloads/mosquitto/log 0770 1883 1883 -"
      "Z /var/lib/workloads/mosquitto/data 0770 1883 1883"
      "Z /var/lib/workloads/mosquitto/log 0770 1883 1883"
    ];

    environment = {
      etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
      persistence.${config.constants.persistentDir}.directories = [
        "/etc/rancher" # includes the node password the cluster knows this node by
        "/var/lib/rancher" # etcd, containerd images and snapshots
        "/var/lib/cni"
        "/var/lib/workloads" # pod state (hostPath volumes)
      ];
    };
  }) nodes;
}
