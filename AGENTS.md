# AGENTS.md

## Commands (run from the project root)

| Command | Purpose |
| --- | --- |
| `nix flake check` | Validate the flake: runs deploy-rs checks, the home-manager activation package, and `check-flake-file` (flake.nix is in sync) |
| `nix build .#nixosConfigurations.<host>.config.system.build.toplevel` | Build a host's system |
| `deploy .#<host> --skip-checks` | Deploy a host (deploy-rs) |
| `agenix` | Create/rotate secrets |

## Repository layout

- `flake.nix` — top level nix flake
- `agenix-rules.nix` — agenix secret→public-key mapping, **derived** from the flake (see Secrets below)
- `modules/lib.nix` — helpers: `flake.lib.mkNixos`, `mkHomeManager`
- `modules/constants.nix` — shared constants: `domain`, `sshBootPort`, `persistentDir` (`/persist` on `server`, `/nix/persist` elsewhere)
- `modules/networks.nix` — network definitions
- `modules/checks.nix` — `flake.checks`, derived from `flake.nixosConfigurations` / `homeConfigurations`
- `modules/deploy.nix` — `flake.deploy.nodes`, derived from `flake.nixosConfigurations`
- `modules/common/` — shared NixOS modules (lanzaboote/secure boot in `boot.nix`, `common.nix`, impermanence, nix)
- `modules/features/` — reusable feature modules; each defines `flake.modules.nixos.<name>` and/or `flake.modules.homeManager.<name>`, with `.age` secrets placed next to the module that uses them
- `modules/hosts/<name>/` — one directory per host: `<name>.nix` (the system config), `disks.nix` (disko), `ssh_host_ed25519_key.pub`, plus the host's age identity

## How the flake works

- **import-tree**: every `.nix` file under `modules/` is imported automatically. Adding a new module file requires no registration — just define a unique attribute key (e.g. `flake.modules.nixos.my-feature`). Attribute key collisions break evaluation.
- **Hosts** declare themselves in `modules/hosts/<name>/<name>.nix` with `flake.nixosConfigurations = inputs.self.lib.mkNixos "x86_64-linux" "<name>";` and pull in features via `with inputs.self.modules.nixos; [ ... ]`.
- **Home-manager** is a single user (`will`): `flake.homeConfigurations.will` + `flake.modules.homeManager.will` (defined in `modules/features/graphical/users/will.nix`).
- `modules/deploy.nix`, `modules/checks.nix`, and `agenix-rules.nix` are all **derived** from the host/user configs — never add per-host entries to them by hand.

## Secrets (agenix)

- Encrypted secrets are `.age` files living next to the module that uses them, referenced with `age.secrets.<name>.file = ./name.age;`.
- Create/rotate by running `agenix` from the project root. Identities live in the host folders (`modules/hosts/<name>/`).
- `agenix-rules.nix` automatically collects every `age.secrets` entry across all NixOS and home-manager configs and pairs each with the public keys of the hosts that use it (read from each host's `ssh_host_ed25519_key.pub`) plus the editor key in `modules/features/ssh-client/`.
- **Never commit plaintext secrets or private keys.**
- **Never rekey/re-encrypt a secret that did not change** — this rewrites the `.age` file for no reason and needlessly re-encrypts for all hosts.
