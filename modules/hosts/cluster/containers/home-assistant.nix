{ inputs, lib, ... }:

let
  pkgs = inputs.nixpkgs.legacyPackages."x86_64-linux";
  name = "home-assistant";
  port = 8123;
  stateDir = "/var/lib/workloads/${name}";

  configFiles = {
    "configuration.yaml" = ''

      # Loads default set of integrations. Do not remove.
      default_config:

      # Load frontend themes from the themes folder
      frontend:
        themes: !include_dir_merge_named themes

      automation: !include automations.yaml
      script: !include scripts.yaml
      scene: !include scenes.yaml
    '';

    "automations.yaml" = ''
    - alias: "Lights: Dynamic Day/Night Brightness"
      id: dynamic_day_night_brightness
      mode: parallel
      trigger:
        - platform: time
          at: "07:00:00"
        - platform: time
          at: "21:00:00"
        - platform: event
          event_type: state_changed
      variables:
        target_brightness: "{{ 80 if 7 <= now().hour < 21 else 30 }}"
        # If triggered by a light turning on, target just that light; otherwise, target all currently ON lights
        target_lights: >
          {% if trigger.platform == 'event' %}
            {{ [trigger.event.data.entity_id] }}
          {% else %}
            {{ states.light | selectattr('state', 'eq', 'on') | map(attribute='entity_id') | list }}
          {% endif %}
      condition:
        - condition: template
          value_template: >
            {% if trigger.platform == 'event' %}
              {{ trigger.event.data.entity_id.startswith('light.')
                 and trigger.event.data.old_state is not none
                 and trigger.event.data.new_state is not none
                 and trigger.event.data.old_state.state == 'off'
                 and trigger.event.data.new_state.state == 'on' }}
            {% else %}
              {{ target_lights | count > 0 }}
            {% endif %}
      action:
        - service: light.turn_on
          target:
            entity_id: "{{ target_lights }}"
          data:
            brightness_pct: "{{ target_brightness }}"
            transition: "{{ 0 if trigger.platform == 'event' else 5 }}"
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
  flake.modules.nixos.cluster.services.k3s.manifests.${name}.content = {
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

  flake.modules.nixos.cluster.services.k3s.manifests."${name}-config".content = {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = { inherit name; namespace = "default"; };
    data = configFiles;
  };

  flake.modules.nixos.cluster.services.k3s.manifests."${name}-service".content = {
    apiVersion = "v1";
    kind = "Service";
    metadata = { inherit name; namespace = "default"; };
    spec = {
      selector.app = name; # matches the Deployment's pod labels
      ports = [{ inherit port; targetPort = port; }];
    };
  };

  flake.modules.nixos.cluster.services.k3s.manifests."${name}-ingress".content = {
    apiVersion = "traefik.io/v1alpha1";
    kind = "IngressRoute";
    metadata = { inherit name; namespace = "default"; };
    spec = {
      entryPoints = [ "websecure" ];
      routes = [{
        kind = "Rule";
        match = "Host(\`${name}.willmckinnon.com\`)"; # TODO: config.constants.domain
        services = [{ inherit name port; }];
      }];
    };
  };
}
