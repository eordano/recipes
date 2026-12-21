{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.system.runtimeLibraryReplacement;

  evaluable = pkg: (builtins.tryEval pkg.drvPath).success;
  attrsOf = set: names: map (n: set.${n}) (lib.filter (n: set ? ${n}) names);

  pythonSets =
    set:
    map (n: set.${n}) (
      lib.filter (n: builtins.match "python3[0-9]+Packages" n != null) (builtins.attrNames set)
    );

  guestSystem =
    name: vm:
    if vm.evaluatedConfig != null then
      vm.evaluatedConfig.config.system.build.toplevel
    else if vm.config != null then
      vm.config.config.system.build.toplevel
    else if vm.flake != null then
      vm.flake.nixosConfigurations.${name}.config.system.build.toplevel
    else
      null;

  guestSystems = lib.optionals (
    cfg.autoMicrovmCutoffs && options ? microvm && options.microvm ? vms
  ) (lib.filter (g: g != null) (lib.mapAttrsToList guestSystem config.microvm.vms));

  sets = [
    {
      set = pkgs;
      python = true;
      label = "pkgs";
    }
  ]
  ++ lib.optional cfg.includeI686 {
    set = pkgs.pkgsi686Linux;
    python = false;
    label = "pkgsi686Linux";
  }
  ++ lib.imap0 (i: set: {
    inherit set;
    python = true;
    label = "extraPackageSets.${toString i}";
  }) cfg.extraPackageSets;

  buildFnFor =
    entry:
    if entry.transform != null then
      entry.transform
    else if entry.src != null then
      pkg:
      pkg.overrideAttrs {
        version = entry.new;
        inherit (entry) src;
      }
    else
      pkg:
      pkg.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ entry.patches;
      });

  swap =
    version: bump: pkg:
    lib.optionals ((pkg.version or null) == version) (
      let
        fixed = bump pkg;
      in
      map (output: {
        oldDependency = pkg.${output};
        newDependency = fixed.${output};
      }) (pkg.outputs or [ "out" ])
    );

  topLevelEntries = lib.filterAttrs (_: e: e.scope == "topLevel") cfg.entries;
  pythonEntries = lib.filterAttrs (_: e: e.scope == "python") cfg.entries;

  forSet =
    set:
    lib.concatLists (
      lib.mapAttrsToList (
        _: e:
        lib.concatMap (swap e.old (buildFnFor e)) (lib.filter evaluable (attrsOf set e.attrs))
        ++ lib.concatMap (
          extra:
          lib.concatMap (swap e.old (extra.transform set)) (lib.filter evaluable (attrsOf set extra.attrs))
        ) e.extraSwaps
      ) topLevelEntries
    );

  forPythonSet =
    ps:
    lib.concatLists (
      lib.mapAttrsToList (
        _: e: lib.concatMap (swap e.old (buildFnFor e)) (lib.filter evaluable (attrsOf ps e.attrs))
      ) pythonEntries
    );

  probe = s: name: entry: packages: {
    inherit name;
    inherit (entry) old new;
    set = s.label;
    versions = map (p: p.version) (lib.filter (p: evaluable p && p ? version) packages);
  };

  probeAttrsOf = entry: if entry.probeAttrs != null then entry.probeAttrs else entry.attrs;

  probes =
    s:
    lib.mapAttrsToList (name: e: probe s name e (attrsOf s.set (probeAttrsOf e))) topLevelEntries
    ++ lib.optionals s.python (
      lib.concatMap (
        ps: lib.mapAttrsToList (name: e: probe s name e (attrsOf ps (probeAttrsOf e))) pythonEntries
      ) (pythonSets s.set)
    );

  ownSets = [
    "pkgs"
    "pkgsi686Linux"
  ];

  status = lib.mapAttrs (
    _: probed:
    let
      inherit (lib.head probed) old new;
      bySet = lib.mapAttrs (_: ps: lib.unique (lib.concatMap (x: x.versions) ps)) (
        lib.groupBy (x: x.set) probed
      );
      versions = lib.unique (lib.concatLists (lib.attrValues bySet));
      staleIn = lib.attrNames (
        lib.filterAttrs (_: lib.any (v: v != old && lib.versionOlder v new)) bySet
      );
    in
    {
      inherit old new versions;
      sets = bySet;
      staleElsewhere = lib.subtractLists ownSets staleIn;
      verdict =
        if versions == [ ] then
          "absent"
        else if lib.intersectLists ownSets staleIn != [ ] then
          "stale"
        else if lib.elem old versions then
          "needed"
        else
          "obsolete";
    }
  ) (lib.groupBy (x: x.name) (lib.concatMap probes sets));

  replacements = lib.attrValues (
    lib.listToAttrs (
      map
        (r: {
          name = builtins.unsafeDiscardStringContext (toString r.oldDependency);
          value = r;
        })
        (
          lib.concatMap (
            s: forSet s.set ++ lib.optionals s.python (lib.concatMap forPythonSet (pythonSets s.set))
          ) sets
        )
    )
  );

  extraSwapType = lib.types.submodule {
    options = {
      attrs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Additional attribute names in the same package set to swap alongside the primary entry (for example wrapper packages like `nodejs_22`).";
      };
      transform = lib.mkOption {
        type = lib.types.functionTo (lib.types.functionTo lib.types.package);
        description = "Function `set: pkg: ...` returning the replacement derivation for each attribute in `attrs`.";
      };
    };
  };

  entryType = lib.types.submodule (
    { name, ... }:
    {
      options = {
        old = lib.mkOption {
          type = lib.types.str;
          description = "Exact vulnerable version string in nixpkgs to match before swapping.";
        };
        new = lib.mkOption {
          type = lib.types.str;
          description = "Fixed version string. Used as the new derivation version when `src` is set, and as the target release for staleness verdicts.";
        };
        attrs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ name ];
          description = "Attribute names in each package set (or Python package set when `scope = \"python\"`) whose outputs should be swapped.";
        };
        probeAttrs = lib.mkOption {
          type = lib.types.nullOr (lib.types.listOf lib.types.str);
          default = null;
          description = "Optional subset of `attrs` to inspect when computing `status`. Defaults to `attrs`.";
        };
        scope = lib.mkOption {
          type = lib.types.enum [
            "topLevel"
            "python"
          ];
          default = "topLevel";
          description = "Look up `attrs` in each package set root (`topLevel`) or in every `python3NNPackages` set (`python`).";
        };
        patches = lib.mkOption {
          type = lib.types.listOf lib.types.path;
          default = [ ];
          description = "Patch files applied in place (preserving `old` version length so store path basenames stay equal length).";
        };
        src = lib.mkOption {
          type = lib.types.nullOr lib.types.package;
          default = null;
          description = "Replacement source for a same-length version bump (`strlen old == strlen new`).";
        };
        transform = lib.mkOption {
          type = lib.types.nullOr (lib.types.functionTo lib.types.package);
          default = null;
          description = "Custom `pkg: ...` override function when `patches` or `src` alone is not enough (e.g. disabling sandbox-incompatible tests or patching build scripts).";
        };
        extraSwaps = lib.mkOption {
          type = lib.types.listOf extraSwapType;
          default = [ ];
          description = "Additional dependent wrappers in the same package set to swap alongside the primary package.";
        };
      };
    }
  );
in
{
  options.system.runtimeLibraryReplacement = {
    enable = lib.mkEnableOption "in-place runtime library replacement via system.replaceDependencies without rebuilding reverse dependencies";

    includeI686 = lib.mkOption {
      type = lib.types.bool;
      default = pkgs.stdenv.hostPlatform.isx86_64;
      defaultText = lib.literalExpression "pkgs.stdenv.hostPlatform.isx86_64";
      description = "Also scan `pkgs.pkgsi686Linux` so 32-bit FHS/Steam closures get the same library swaps.";
    };

    extraPackageSets = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [ ];
      description = "Additional nixpkgs instances (beyond the host's `pkgs` and `pkgsi686Linux`) whose packages reach the system closure.";
    };

    autoMicrovmCutoffs = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Automatically add `config.microvm.vms` guest toplevels to `system.replaceDependencies.cutoffPackages` so host rewrites never corrupt guest `init=` paths.";
    };

    cutoffPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Extra derivations (such as OCI image streams or guest toplevels) that `system.replaceDependencies` must not rewrite across.";
    };

    entries = lib.mkOption {
      type = lib.types.attrsOf entryType;
      default = { };
      description = "Declarative table of vulnerable library releases and their same-length bumps or in-place patches.";
    };

    status = lib.mkOption {
      type = lib.types.attrsOf lib.types.raw;
      readOnly = true;
      internal = true;
      default = status;
      defaultText = lib.literalMD "computed from this host's package sets";
      description = "Per-entry verdict (`needed`, `obsolete`, `stale`, or `absent`) across all scanned package sets.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.replaceDependencies.cutoffPackages = guestSystems ++ cfg.cutoffPackages;
    system.replaceDependencies.replacements = replacements;
  };
}
