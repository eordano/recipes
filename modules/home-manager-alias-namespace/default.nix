{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.enable-home-manager;
  hm = config.home-manager-alias;

  mkOpt' =
    type: default: description:
    lib.mkOption { inherit type default description; };

  xdgConfig = {
    enable = true;
    configFile."user-dirs.conf".text = "enabled=False\n";
    userDirs = {
      enable = true;
      createDirectories = false;
      setSessionVariables = true;
      desktop = "${hm.xdg.archiveRoot}/desktop";
      download = "${hm.xdg.archiveRoot}/downloads";
      documents = "$HOME";
      music = "$HOME";
      pictures = "${hm.xdg.archiveRoot}/pictures";
      publicShare = "$HOME/.public";
      templates = "$HOME";
      videos = "${hm.xdg.archiveRoot}/videos";
    };
  };

  mkUser =
    _name:
    lib.mkMerge [
      {
        home = {
          inherit (config.system) stateVersion;
          enableNixpkgsReleaseCheck = false;
          file = lib.mkAliasDefinitions options.home.file;
          activation = lib.mkAliasDefinitions options.home.activation;
          sessionVariables = lib.mkAliasDefinitions options.home.env;
        };
        programs = (lib.mkAliasDefinitions options.home.programs) // {
          man.generateCaches = false;
          ssh.enableDefaultConfig = false;
        };
        services =
          (lib.mkAliasDefinitions options.home.services)
          // lib.optionalAttrs hm.enableLorri {
            lorri.enable = true;
          };
      }
      (lib.mkIf hm.xdg.enable { xdg = xdgConfig; })
    ];
in
{
  options = {
    enable-home-manager = lib.mkEnableOption "the top-level home.* alias namespace";

    home = {
      programs = lib.mkOption {
        description = "Home Manager programs.* (contributed by other modules).";
        default = { };
      };
      services = lib.mkOption {
        description = "Home Manager services.* (contributed by other modules).";
        default = { };
      };
      file = mkOpt' lib.types.attrs { } "Files to place directly in $HOME.";
      activation = mkOpt' lib.types.attrs { } "Activation scripts to run on home-manager switch.";
      env =
        mkOpt' lib.types.attrs { }
          "Environment variables to set on shells (aliased to home.sessionVariables).";
    };

    home-manager-alias = {
      users = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "user" ];
        example = [
          "alice"
          "bob"
        ];
        description = ''
          Users whose Home Manager config receives the aliased home.*
          namespace. Every listed user gets the same definitions.
        '';
      };

      enableLorri = lib.mkEnableOption "the lorri services.lorri.enable for each user";

      xdg = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Redirect XDG user-dirs into an archive/ subtree.";
        };
        archiveRoot = lib.mkOption {
          type = lib.types.str;
          default = "$HOME/archive";
          description = "Base directory the archived XDG dirs live under.";
        };
      };

      sharedModules = lib.mkOption {
        type = lib.types.listOf lib.types.unspecified;
        default = [ ];
        description = "Home Manager modules applied to every managed user.";
      };

      nixIndex = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Install a nightly nix-index rebuild timer.";
        };
        user = lib.mkOption {
          type = lib.types.str;
          default = lib.head hm.users;
          defaultText = lib.literalExpression "builtins.head config.home-manager-alias.users";
          description = "User the nix-index rebuild runs as (its ~/.cache is written).";
        };
        home = lib.mkOption {
          type = lib.types.str;
          default = "/home/${hm.nixIndex.user}";
          defaultText = lib.literalExpression ''"/home/''${config.home-manager-alias.nixIndex.user}"'';
          description = "HOME for the rebuild service (nix-index writes ~/.cache/nix-index there).";
        };
        nixPath = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "nixpkgs=/nix/var/nix/profiles/per-user/root/channels/nixos";
          description = "Optional NIX_PATH override for the rebuild (null = inherit system default).";
        };
        extraScopes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "haskellPackages"
            "rPackages"
            "rocqPackages"
            "texlive.pkgs"
          ];
          description = "Non-recursed package sets nix-index also indexes. Its built-in default still names coqPackages, which nixpkgs removed, and nix-env then fails the whole run.";
        };
      };
    };
  };

  config = lib.mkIf cfg {
    systemd.services.nix-index-update = lib.mkIf hm.nixIndex.enable {
      description = "Rebuild the nix-index files database (nix-locate / command-not-found)";
      restartIfChanged = false;
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [
        config.nix.package
        pkgs.nix-index
      ];
      environment = {
        HOME = hm.nixIndex.home;
      }
      // lib.optionalAttrs (hm.nixIndex.nixPath != null) {
        NIX_PATH = hm.nixIndex.nixPath;
      };
      serviceConfig = {
        Type = "oneshot";
        User = hm.nixIndex.user;
        ExecStart = pkgs.writeShellScript "nix-index-update" ''
          set -euo pipefail
          if ! ${pkgs.curl}/bin/curl -sf --max-time 5 -o /dev/null https://cache.nixos.org/nix-cache-info; then
            echo "nix-index-update: cache.nixos.org unreachable, skipping"
            exit 0
          fi
          exec ${
            lib.concatStringsSep " " (
              [ "${pkgs.nix-index}/bin/nix-index" ]
              ++ map (scope: "--extra-scopes ${lib.escapeShellArg scope}") hm.nixIndex.extraScopes
            )
          }
        '';
        TimeoutStartSec = "25min";
        CPUWeight = "idle";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    };

    systemd.timers.nix-index-update = lib.mkIf hm.nixIndex.enable {
      description = "Nightly rebuild of the nix-index files database";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "30m";
        Unit = "nix-index-update.service";
      };
    };

    home-manager = {
      backupFileExtension = ".bak";
      # The suffix is fixed, so a second unmanaged copy of the same file (a
      # `git config --global` turning ~/.config/git/config back into a plain
      # file, a KCM rewriting mimeapps.list) collides with the first one's
      # backup and aborts the whole activation on every later deploy. Keep the
      # newest copy instead; the older .bak is a stale snapshot of the same file.
      overwriteBackup = true;
      useGlobalPkgs = true;
      useUserPackages = true;
      inherit (hm) sharedModules;
      users = lib.genAttrs hm.users mkUser;
    };
  };
}
