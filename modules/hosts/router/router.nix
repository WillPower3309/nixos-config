{ inputs, lib, ... }:

# TODO: prometheus and grafana, map Prometheus metrics collection exporters to trace live CAKE drop rates and queue latencies onto Grafana
let
  wanInterface = "wan0";
  lanInterface = "lan0";

  # should be 90-95% of the true limit (needed for cake)
  wanBandwidth = "900M";

  networks = inputs.self.networks;

  allReservations = lib.pipe networks [
    (networks: lib.mapAttrsToList (_: net: net.reservations) networks)
    (reservations: lib.lists.flatten reservations)
  ];

  # the cluster's floating VIP (features/cluster/vip.nix): wildcard DNS points
  # every unknown subdomain at it
  clusterVip = lib.findFirst (reservation: reservation.hostname == "cluster") null allReservations;

  # UniFi device VIP (cluster.nix): target of the unifi A/SRV records
  unifiReservation = lib.findFirst (reservation: reservation.hostname == "unifi") null allReservations;

  # dynamic leases start here, so a new reservation (below it) can't collide with an address already leased
  poolStart = 100;
  hostPart = ipAddress: lib.toInt (lib.last (lib.splitString "." ipAddress));

in {
  flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" "router";

  flake.modules.nixos.router = { config, pkgs, lib, ... }: {
    networking.hostName = "router";

    assertions = map (reservation: {
      assertion = hostPart reservation.ip-address < poolStart;
      message = "reservation ${reservation.hostname} (${reservation.ip-address}) must be below the DHCP pool (.${toString poolStart})";
    }) allReservations ++ [
      {
        assertion = clusterVip != null;
        message = "the 'cluster' reservation (floating VIP for wildcard DNS) is missing from flake.networks";
      }
      {
        assertion = unifiReservation != null;
        message = "the 'unifi' reservation (UniFi device VIP) is missing from flake.networks";
      }
    ];

    imports = with inputs.self.modules.nixos; [
      common
      ssh-server
    ] ++ [ inputs.agenix.nixosModules.age ];

    powerManagement.cpuFreqGovernor = "powersave";

    hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;

    boot = {
      lanzaboote.enable = false; # TODO: enable
      initrd.availableKernelModules = [ "ahci" "xhci_pci" "usbhid" "usb_storage" "sd_mod" ];
      kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;

        # not using IPv6 yet
        "net.ipv6.conf.all.forwarding" = 0;
        "net.ipv6.conf.all.accept_ra" = 0;
        "net.ipv6.conf.all.autoconf" = 0;
        "net.ipv6.conf.all.use_tempaddr" = 0;

        "net.core.rmem_max" = 1048576; # Fix Unbound socket receive buffer warnings safely
        "net.ipv4.ip_nonlocal_bind" = 1; # Allow applications to bind to any IP address without waiting for the interface link to be up

        # deny martian packets
        "net.ipv4.conf.default.rp_filter" = 1;
        "net.ipv4.conf.all.rp_filter" = 1;

        # On WAN, allow IPv6 autoconfiguration and tempory address use.
        "net.ipv6.conf.${wanInterface}.accept_ra" = 2;
        "net.ipv6.conf.${wanInterface}.autoconf" = 1;

        # Softirq budget tuning — CAKE + IFB ingress adds per-packet overhead
        "net.core.netdev_budget" = 600;         # default 300
        "net.core.netdev_budget_usecs" = 8000;  # default 2000

        # RPS flow table — spreads RX processing across CPUs
        "net.core.rps_sock_flow_entries" = 32768;
      };
    };

    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="60:be:b4:00:85:28", NAME="${wanInterface}"
      ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="60:be:b4:00:85:29", NAME="${lanInterface}"
      ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="60:be:b4:00:85:2a", NAME="opt0"
      ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="60:be:b4:00:85:2b", NAME="opt1"
    '';

    systemd.network = {
      enable = true;
      wait-online = {
        enable = true;
        anyInterface = false;
        extraArgs = [ "-i" "${wanInterface}" ];
      };

      netdevs = (lib.mapAttrs' (id: net: lib.nameValuePair "30-vlan${id}" {
        netdevConfig = {
          Kind = "vlan";
          Name = "${lanInterface}.${id}";
        };
        vlanConfig.Id = lib.toInt id;
      }) networks) // {
        "40-ifb-wan" = {
          netdevConfig = {
            Kind = "ifb";
            Name = "ifb-wan";
          };
        };
      };

      networks = {
        "10-${wanInterface}" = {
          matchConfig.Name = wanInterface;
          networkConfig = {
            DHCP = "ipv4";
            IPv6PrivacyExtensions = "no";
          };
          linkConfig.RequiredForOnline = "yes";
          qdiscConfig.Parent = "ingress";
          cakeConfig = {
            Bandwidth = wanBandwidth;
            PriorityQueueingPreset = "besteffort";
            FlowIsolationMode = "dual-src-host";
            NAT = true;
          };
        };

        "20-${lanInterface}" = {
          matchConfig.Name = lanInterface;
          networkConfig = {
            VLAN = map (id: "${lanInterface}.${id}") (builtins.attrNames networks);
            ConfigureWithoutCarrier = true;
          };
          linkConfig.RequiredForOnline = "no";
        };

        "50-ifb-${wanInterface}" = {
          matchConfig.Name = "ifb-wan";
          linkConfig.RequiredForOnline = "no";
          cakeConfig = {
            Bandwidth = wanBandwidth;
            PriorityQueueingPreset = "besteffort";
            FlowIsolationMode = "dual-dst-host";
          };
        };
      } // (lib.mapAttrs' (id: net: lib.nameValuePair "25-vlan${id}" {
        matchConfig.Name = "${lanInterface}.${id}";
        networkConfig.Address = "10.1.${id}.1/24";
        linkConfig.RequiredForOnline = "no";
      }) networks);
    };

    boot.kernelModules = [ "ifb" ];

    # use cake to fix bufferbloat
    # systemd.network above handles: ifb-wan device, ingress qdisc on wan0, CAKE on both interfaces
    # This service only adds the tc filter to redirect ingress traffic from wan0 -> ifb-wan
    # CAKE man page: "In Linux, ingress shaping is performed on the ifb device."
    systemd.services.sqm-cake = {
      description = "CAKE SQM — Ingress redirect filter";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
      };

      script = ''
        # Spread RX processing across all CPUs so CAKE doesn't bottleneck on one core
        ncpus=$(${pkgs.coreutils}/bin/nproc)
        mask=$(${pkgs.coreutils}/bin/printf '%x' "$((2**ncpus - 1))")
        for q in /sys/class/net/${wanInterface}/queues/rx-*/rps_cpus; do
          echo "$mask" > "$q" 2>/dev/null || true
        done
        for q in /sys/class/net/${wanInterface}/queues/rx-*/rps_flow_cnt; do
          echo 32768 > "$q" 2>/dev/null || true
        done

        # Redirect wan0 ingress to ifb-wan where CAKE (declared in systemd.network) shapes it
        ${pkgs.iproute2}/bin/tc filter replace dev ${wanInterface} parent ffff: matchall \
          action mirred egress redirect dev ifb-wan || true
      '';

      postStop = ''
        ${pkgs.iproute2}/bin/tc filter del dev ${wanInterface} parent ffff: 2>/dev/null || true
      '';
    };

    networking = {
      usePredictableInterfaceNames = false; # set interface names via services.udev.extraRules above
      useDHCP = false; # define per interface instead
      networkmanager.enable = lib.mkForce false;
      firewall.enable = false; # use nftables instead

      # TODO: read https://www.mankier.com/8/nft
      # TODO: from above, make sure I know what the following are: address families, hooks, tables, chains, rules, and sets
      nftables = {
        enable = true;
        ruleset = let
          dnsPort = toString config.services.unbound.settings.server.port;

          interface = id: "${lanInterface}.${id}";

          allInterfaces = map interface (builtins.attrNames networks);
          dnsInterfaces = map interface (builtins.attrNames (lib.filterAttrs (id: net: net.dns) networks));
          internetInterfaces = map interface (builtins.attrNames (lib.filterAttrs (id: net: net.internet) networks));
          trustedInterfaces = map interface (builtins.attrNames (lib.filterAttrs (id: net: net.trusted) networks));

          fmt = interfaces:
            if interfaces == [] then ""
            else if builtins.length interfaces == 1 then "${builtins.head interfaces}"
            else "{ ${lib.concatStringsSep ", " interfaces} }";
        in ''
          table ip filter {
            chain input {
              type filter hook input priority 0; policy drop;

              iifname ${fmt allInterfaces} udp dport 67 accept comment "Allow DHCP"

              ${lib.optionalString (dnsInterfaces != []) ''
                iifname ${fmt dnsInterfaces} udp dport ${dnsPort} accept comment "Allow DNS"
                iifname ${fmt dnsInterfaces} tcp dport ${dnsPort} accept comment "Allow DNS over TCP"
              ''}

              ${lib.optionalString (trustedInterfaces != []) ''
                iifname ${fmt trustedInterfaces} tcp dport 22 accept comment "Allow SSH"
              ''}

              iifname "${wanInterface}" ct state { established, related } accept comment "Allow established traffic"
              iifname "${wanInterface}" icmp type { echo-request, destination-unreachable, time-exceeded } counter accept comment "Allow select ICMP"
              iifname "${wanInterface}" counter drop comment "Drop all other unsolicited traffic from wan"

              iifname "lo" accept comment "allow loopback"
            }

            chain forward {
              type filter hook forward priority 0; policy drop;

              ${lib.optionalString (internetInterfaces != []) ''
                iifname ${fmt internetInterfaces} oifname "${wanInterface}" accept comment "Allow internet enabled VLANs to WAN"
                iifname "${wanInterface}" oifname ${fmt internetInterfaces} ct state { established, related } accept comment "Allow established back to internet enabled VLANs"
              ''}

              ${lib.optionalString (trustedInterfaces != []) ''
                iifname ${fmt trustedInterfaces} oifname != ${fmt trustedInterfaces} counter accept comment "Allow trusted to any other interface"
                iifname != ${fmt trustedInterfaces} oifname ${fmt trustedInterfaces} ct state { established, related } counter accept comment "Allow established back to trusted"
              ''}
            }
          }

          table ip nat {
            chain postrouting {
              type nat hook postrouting priority 100; policy accept;
              oifname "${wanInterface}" masquerade
            }
          }

          table ip6 filter {
            chain input {
              type filter hook input priority 0; policy drop;
            }
            chain forward {
              type filter hook forward priority 0; policy drop;
            }
          }
        '';
      };
    };

    services.kea.dhcp4 = {
      enable = true;
      settings = {
        interfaces-config = {
          interfaces = map (id: "${lanInterface}.${id}") (builtins.attrNames networks);
          re-detect = true; # actively re-detect interfaces if they are re-created by networkd
          dhcp-socket-type = "raw"; # capture packets at the link-layer, surviving interface toggles
        };

        lease-database = {
          name = "/var/lib/kea/kea-dhcp4-leases.csv";
          type = "memfile";
          persist = true;
          lfc-interval = 3600;
        };

        valid-lifetime = 4000;
        renew-timer = 1000;
        rebind-timer = 2000;

        subnet4 = lib.mapAttrsToList (id: net: {
          id = lib.toInt id;
          subnet = "10.1.${id}.0/24";
          pools = [{ pool = "10.1.${id}.${toString poolStart} - 10.1.${id}.254"; }];

          reservations-in-subnet = true;
          reservations-global = false;
          reservations-out-of-pool = true;
          reservations = net.reservations;

          option-data = [
            { name = "routers"; data = "10.1.${id}.1"; }
            { name = "domain-name-servers"; data = "10.1.${id}.1"; }
            { name = "domain-name"; data = config.networking.domain; } # search domain so the bare "unifi" resolves
          ];
        }) networks;
      };
    };

    services.resolved.enable = false;
    services.unbound = {
      enable = true;
      resolveLocalQueries = true;

      settings = {
        server = {
          interface = [ config.constants.loopbackAddr ] ++ (map (id: "10.1.${id}.1") (builtins.attrNames networks));
          access-control = [ "0.0.0.0/0 refuse" "127.0.0.0/8 allow" ] ++
            (map (id: "10.1.${id}.0/24 allow") (builtins.attrNames (lib.filterAttrs (id: net: net.dns) networks)));

          port = 53;
          hide-identity = true;
          hide-version = true;
          qname-minimisation = true;
          harden-glue = true;
          harden-dnssec-stripped = true;
          use-caps-for-id = false;
          prefetch = true;
          edns-buffer-size = 1232;
          ip-freebind = true;
          so-reuseport = true;
          so-rcvbuf = "1m"; # Safe to use with net.core.rmem_max elevated via sysctl

          private-domain = config.networking.domain;

          local-zone = [
            "${config.networking.domain} redirect"
            "router.${config.networking.domain} redirect"
            "bastion.${config.networking.domain} transparent" # publicly hosted, use public DNS
            "unifi static" # bare hostname: unadopted UniFi devices default to informing http://unifi:8080/inform
          ] ++ map (reservation: "${reservation.hostname}.${config.networking.domain} redirect") allReservations;

          local-data = [
            ''"router.${config.networking.domain} IN A 10.1.10.1"'' # TODO: 10.1.10.${id}.1?
            ''"${config.networking.domain} IN A ${clusterVip.ip-address}"'' # the wildcard target

            # bare "unifi" at the root, so it resolves even without the DHCP search domain
            ''"unifi IN A ${unifiReservation.ip-address}"''
          ] ++ map (reservation:
            ''"${reservation.hostname}.${config.networking.domain} IN A ${reservation.ip-address}"''
          ) allReservations;
        };

        forward-zone = [{
          name = ".";
          forward-first = false;
          forward-tls-upstream = true;
          forward-addr = [
            "194.242.2.6@853#family.dns.mullvad.net"
            "194.242.2.4@853#base.dns.mullvad.net"
          ];
        }];
      };
    };

    environment.etc."ssh/ssh_host_ed25519_key.pub".source = ./ssh_host_ed25519_key.pub;
  };
}
