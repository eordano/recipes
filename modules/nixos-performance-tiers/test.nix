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
          networking.hostId = "00000000";
          system.stateVersion = "25.05";
        }
        extra
      ];
    }).config;

  failedAssertions = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  builder = evalFor {
    tuning = {
      enable = true;
      role = "builder";
      memory.arcMaxBytes = 34359738368;
      tradeoffs = {
        smt = true;
        pti = false;
        l1dFlush = "never";
      };
    };
    fileSystems."/data" = {
      device = "tank/data";
      fsType = "zfs";
    };
  };

  workstation = evalFor {
    tuning = {
      enable = true;
      role = "workstation";
      tradeoffs.schedExt = "scx_lavd";
    };
    swapDevices = [ { device = "/dev/null"; } ];
  };

  schedExtNoJit = evalFor {
    tuning = {
      enable = true;
      role = "workstation";
      tradeoffs.schedExt = "scx_lavd";
    };
    boot.kernel.sysctl."net.core.bpf_jit_enable" = false;
  };

  checks = {
    builderGovernor = builder.powerManagement.cpuFreqGovernor == "performance";
    builderZramNoDiskSwap = builder.zramSwap.memoryPercent == 50;
    builderSwappinessNoDiskSwap = builder.boot.kernel.sysctl."vm.swappiness" == 180;
    builderArcKernelParam = lib.elem "zfs.zfs_arc_max=34359738368" builder.boot.kernelParams;
    builderArcModprobe = lib.hasInfix "zfs_arc_max=34359738368" builder.boot.extraModprobeConfig;
    builderArcSysfs = builder.boot.kernel.sysfs.module.zfs.parameters.zfs_arc_max == 34359738368;
    builderZfsScrub = builder.services.zfs.autoScrub.enable && builder.services.zfs.trim.enable;
    builderFstrimOff = !builder.services.fstrim.enable;
    builderAssertionsClean = failedAssertions builder == [ ];

    workstationGovernorNull = workstation.powerManagement.cpuFreqGovernor == null;
    workstationZramWithDiskSwap = workstation.zramSwap.memoryPercent == 25;
    workstationSwappinessWithDiskSwap = workstation.boot.kernel.sysctl."vm.swappiness" == 150;
    workstationUnlockKernelModules = workstation.security.lockKernelModules == false;
    workstationScxLoader =
      workstation.services.scx-loader.enable
      && workstation.services.scx-loader.config.default_sched == "scx_lavd";
    workstationMediumOff = !workstation.tuning.hardeningTier.medium;
    workstationAssertionsClean = failedAssertions workstation == [ ];

    schedExtRequiresBpfJit = lib.any (m: lib.hasInfix "BPF JIT" m) (failedAssertions schedExtNoJit);
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
assert lib.assertMsg (failed == [ ]) "nixos-performance-tiers failed: ${toString failed}";
pkgs.runCommand "nixos-performance-tiers-test" { } ''
  echo "passed ${toString (builtins.length (lib.attrNames checks))} checks"
  touch $out
''
