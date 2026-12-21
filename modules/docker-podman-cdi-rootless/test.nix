{ pkgs, ... }:
let
  inherit (pkgs) lib;
  evalConfig = import (pkgs.path + "/nixos/lib/eval-config.nix");

  evalFor =
    extra:
    (evalConfig {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        ./default.nix
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
          system.stateVersion = "25.05";
        }
        extra
      ];
    }).config;

  dockerCfg = evalFor {
    modules.virtualisation.containers = {
      enable = true;
      storageDriver = "btrfs";
      rootlessExcludeUsers = [ "sddm" ];
    };
  };

  podmanCfg = evalFor {
    modules.virtualisation.containers = {
      enable = true;
      usePodman = true;
      podmanExtraPackages = [ pkgs.zfs ];
    };
  };

  checks = {
    dockerEnabled = dockerCfg.virtualisation.docker.enable && !dockerCfg.virtualisation.podman.enable;
    dockerCdiBoth =
      dockerCfg.virtualisation.docker.daemon.settings.features.cdi == true
      && dockerCfg.virtualisation.docker.rootless.daemon.settings.features.cdi == true;
    dockerStorageDriver = dockerCfg.virtualisation.docker.storageDriver == "btrfs";
    dockerExcludeSddm =
      dockerCfg.systemd.user.services.docker.unitConfig.ConditionUser == [
        "!root"
        "!sddm"
      ];
    podmanEnabled =
      podmanCfg.virtualisation.podman.enable
      && podmanCfg.virtualisation.podman.dockerCompat
      && !podmanCfg.virtualisation.docker.enable;
    podmanExtraPkg = lib.elem pkgs.zfs podmanCfg.virtualisation.podman.extraPackages;
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
assert lib.assertMsg (failed == [ ]) "docker-podman-cdi-rootless failed: ${toString failed}";
pkgs.runCommand "docker-podman-cdi-rootless-test" { } ''
  echo "passed ${toString (builtins.length (lib.attrNames checks))} checks"
  touch $out
''
