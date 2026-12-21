{ inputs, lib, ... }:

# NOTE: on a fresh install, need to configure reverse proxy access in Settings > System > Network > HTTP server
# - enable "Trust X-Forwarded-For"
# - add `10.42.0.0/16` (the k3s cidr) to "Trusted proxies"

let
  pkgs = inputs.nixpkgs.legacyPackages."x86_64-linux";
  name = "home-assistant";
  port = 8123;
  stateDir = "/var/lib/workloads/${name}";

  configFiles = {
    "configuration.yaml" = ''

      # Loads default set of integrations. Do not remove.
      default_config:

      homeassistant:
        time_zone: America/Toronto

      # Load frontend themes from the themes folder
      frontend:
        themes: !include_dir_merge_named themes

      automation: !include automations.yaml
      script: !include scripts.yaml
      scene: !include scenes.yaml
    '';

    "automations.yaml" = ''
      - alias: "Lights: Dynamic Day/Night Brightness and Temperature"
        id: dynamic_day_night_brightness_temperature
        mode: parallel
        triggers:
          - trigger: time
            at: "07:00:00"
          - trigger: time
            at: "21:00:00"
          - trigger: template
            id: light_on
            value_template: >
              {{ states.light
                 | selectattr('state', 'eq', 'on')
                 | rejectattr('attributes.entity_id', 'defined')
                 | list | count }}
        variables:
          is_day: "{{ 7 <= now().hour < 21 }}"
          target_brightness: "{{ 85 if is_day else 50 }}"
          target_temperature: "{{ 2700 if is_day else 2200 }}"
          target_lights: >
            {% if trigger.id == 'light_on' %}
              {{ [trigger.entity_id] }}
            {% else %}
              {{ states.light
                 | selectattr('state', 'eq', 'on')
                 | rejectattr('attributes.entity_id', 'defined')
                 | map(attribute='entity_id') | list }}
            {% endif %}
        conditions:
          - condition: template
            value_template: >
              {% if trigger.id == 'light_on' %}
                {{ trigger.to_state is not none
                   and trigger.from_state is not none
                   and trigger.from_state.state in ('off', 'unknown', 'unavailable')
                   and trigger.to_state.state == 'on' }}
              {% else %}
                {{ target_lights | count > 0 }}
              {% endif %}
        actions:
          - action: light.turn_on
            target:
              entity_id: "{{ target_lights }}"
            data:
              brightness_pct: "{{ target_brightness }}"
              color_temp_kelvin: "{{ target_temperature }}"
              transition: "{{ 0 if trigger.id == 'light_on' else 5 }}"

      - alias: "Nightside Table Remote: Toggle Bedroom Lights"
        description: "Triggers 'Toggle Area Lights' script with bedroom target_area"
        triggers:
          - trigger: mqtt
            topic: "zigbee2mqtt/Nightside Table Remote/action"
            payload: "on"
          - trigger: mqtt
            topic: "zigbee2mqtt/Nightside Table Remote/action"
            payload: "off"
        actions:
          - action: script.toggle_area_lights
            data:
              target_area: bedroom

      - alias: "Kitchen Switch: Toggle Kitchen Lights"
        description: "Triggers 'Toggle Area Lights' script with kitchen target_area"
        triggers:
          - trigger: mqtt
            topic: "zigbee2mqtt/Kitchen Switch/action"
            payload: "single"
        actions:
          - action: script.toggle_area_lights
            data:
              target_area: kitchen

      - alias: "Living Room Switch: Toggle Living Room Lights"
        description: "Triggers 'Toggle Area Lights' script with living_room target_area"
        triggers:
          - trigger: mqtt
            topic: "zigbee2mqtt/Living Room Switch/action"
            payload: "single"
        actions:
          - action: script.toggle_area_lights
            data:
              target_area: living_room
    '';

    "scripts.yaml" = ''
      toggle_area_lights:
        alias: "Toggle Area Lights"
        fields:
          target_area:
            name: "Target Area"
            description: "The Area ID of the room to toggle"
            required: true
            selector:
              area:
        sequence:
          - service: light.toggle
            target:
              area_id: "{{ target_area }}"
    '';
  };

  image = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/home-assistant/home-assistant";
    imageDigest = "sha256:130241f28d01fa80dfa3b44f7d89781c188d8642ecab9024f079f19f9f82baa0";
    hash = "sha256-CQCZuj+UviNyFQf7d0CFehVlKD+D/etno5Gm0Z6gQFM=";
    finalImageTag = "stable";
  };
in {
  # LAN DNS: served on the cluster VIP via traefik ingress
  flake.networks."10".extraDnsRecords = [{
    fqdn = "${name}.willmckinnon.com";
    ip-address = "10.1.10.20"; # cluster VIP (hosts/cluster/cluster.nix)
  }];

  flake.modules.nixos.cluster = { config, ... }: {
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
            # changing configFiles rewrites this annotation, forcing a rollout (subPath mounts never update in-place)
            metadata.annotations."home-assistant/config-hash" = builtins.hashString "sha256" (builtins.toJSON configFiles);
            spec = {
              # pinned to node0: the state lives on node0's disk (until ceph)
              affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [{
                matchExpressions = [{
                  key = "kubernetes.io/hostname";
                  operator = "In";
                  values = [ "node0" ];
                }];
              }];
              containers = [{
                inherit name;
                # nix-snapshotter loads the image from the store path (in every node's closure via this manifest)
                image = "nix:0${image}";
                imagePullPolicy = "IfNotPresent";
                ports = [{ containerPort = port; }];
                env = [{ name = "TZ"; value = "America/Toronto"; }];
                volumeMounts = [
                  { name = "config"; mountPath = "/config"; }
                ] ++ lib.mapAttrsToList (file: _: {
                  name = "config-files";
                  mountPath = "/config/${file}";
                  subPath = file;
                  readOnly = true;
                }) configFiles;
              }];
              volumes = [
                {
                  name = "config";
                  hostPath = {
                    path = stateDir;
                    type = "DirectoryOrCreate";
                  };
                }
                { name = "config-files"; configMap.name = name; }
              ];
            };
          };
        };
      };

      "${name}-config".content = {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = { inherit name; namespace = "default"; };
        data = configFiles;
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

      "${name}-ingress".content = {
        apiVersion = "traefik.io/v1alpha1";
        kind = "IngressRoute";
        metadata = { inherit name; namespace = "default"; };
        spec = {
          entryPoints = [ "websecure" ];
          routes = [{
            kind = "Rule";
            match = "Host(\`${name}.${config.networking.domain}\`)";
            services = [{ inherit name port; }];
          }];
        };
      };
    };
  };
}
