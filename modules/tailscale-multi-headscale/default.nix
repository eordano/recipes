{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.modules.tailscale;

  logLevelType = lib.types.enum [
    "verbose"
    "debug"
    "info"
    "warn"
    "error"
  ];

  logLevelToVerbosity =
    level:
    if level == "verbose" then
      2
    else if level == "debug" then
      1
    else if level == "info" then
      0
    else if level == "warn" then
      -1
    else
      -2;

  allRoutes =
    (lib.optionals cfg.exitNode [
      "0.0.0.0/0"
      "::/0"
    ])
    ++ cfg.advertiseRoutes;
  routesFlag = lib.optionalString (
    allRoutes != [ ]
  ) "--advertise-routes=${lib.concatStringsSep "," allRoutes}";

  mkInitScript =
    {
      scriptName,
      tailscaleCmd,
      authKeyPath,
      notConnectedMsg,
      loginServer,
      preAuthFlags ? [ ],
      extraFlags,
      useExitNode,
      readyTimeoutSeconds ? 30,
    }:
    let
      upFlags =
        preAuthFlags
        ++ [
          "--authkey=file:${authKeyPath}"
          "\${FORCE_REAUTH:+$FORCE_REAUTH}"
        ]
        ++ extraFlags;
    in
    pkgs.writeShellScript scriptName ''
      set -euo pipefail

      # After= only orders unit starts, not readiness, so this can run while the
      # daemon is still coming up. Wait for it to actually answer before judging
      # the login state.
      BACKEND_STATE=""
      HAVE_NODE_KEY=""
      for _ in $(seq 1 ${toString (readyTimeoutSeconds * 5)}); do
        CURRENT_STATUS=$(${tailscaleCmd} status --json 2>/dev/null || echo "")
        if [[ -n "$CURRENT_STATUS" ]]; then
          BACKEND_STATE=$(echo "$CURRENT_STATUS" | ${pkgs.jq}/bin/jq -r '.BackendState // ""')
          HAVE_NODE_KEY=$(echo "$CURRENT_STATUS" | ${pkgs.jq}/bin/jq -r '.HaveNodeKey // false')
          if [[ -n "$BACKEND_STATE" && "$BACKEND_STATE" != "NoState" ]]; then
            break
          fi
        fi
        sleep 0.2
      done

      # Re-authenticating with a preauth key mints a NEW node: on a fleet whose
      # keys are per-region, the host reappears under the region's user without
      # its tags, as a duplicate of itself, and the ACLs then refuse it. Only do
      # that when the daemon positively reports it needs a login. An unreachable
      # daemon tells us nothing, so leave the existing registration alone.
      #
      # NoState is not such a report. A registered node reads NoState from the
      # moment its daemon answers until the control server has: for the whole
      # wait above on a boot with no network, or while the control server is
      # down. A node that holds a node key is registered; it gets a plain
      # `tailscale up`, which reconnects it as itself when the server answers.
      # NoState forces a login only on a node with no key, which has no
      # registration to lose.
      FORCE_REAUTH=""
      if [[ -z "$BACKEND_STATE" ]]; then
        echo "tailscaled did not become responsive; leaving the existing registration untouched"
      elif [[ "$BACKEND_STATE" == "NoState" && "$HAVE_NODE_KEY" == "true" ]]; then
        echo "tailscaled holds a node key and has no answer from the control server yet; leaving the existing registration untouched"
      elif [[ "$BACKEND_STATE" == "NeedsLogin" || "$BACKEND_STATE" == "NoState" ]]; then
        echo "${notConnectedMsg}"
        FORCE_REAUTH="--force-reauth"
      fi

      ${tailscaleCmd} up \
        --reset \
        --login-server=${loginServer} \
        --accept-dns=false \
        --host-routes=true \
        --snat-subnet-routes=true \
        --stateful-filtering=true \
        ${lib.concatStringsSep " \\\n  " upFlags}

      ${lib.optionalString (useExitNode != null) ''
        for i in $(seq 1 30); do
          if ${tailscaleCmd} set --exit-node=${useExitNode} 2>/dev/null; then
            echo "Exit node set to ${useExitNode}"
            break
          fi
          echo "Waiting for exit node ${useExitNode} to appear (attempt $i/30)..."
          sleep 0.5
        done
      ''}
    '';

in
{
  options.modules.tailscale = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the primary Tailscale/Headscale connection.";
    };

    authKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Runtime path to a file containing the primary instance's preauth key.
        Required when `enable = true`. Point this at whatever your secret
        manager decrypts to (agenix/sops-nix path, systemd credential, or a
        plain root-owned file).
      '';
      example = "/run/secrets/headscale-preauth-key";
    };

    loginServer = lib.mkOption {
      type = lib.types.str;
      default = "https://headscale.example.com";
      description = "Headscale login server URL for the primary instance.";
    };

    exitNode = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Advertise this node as a Tailscale exit node.";
    };

    trustTailnet = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Put tailscale0 in `networking.firewall.trustedInterfaces`, so every
        listener on the host is reachable from any tailnet peer the Headscale
        ACL admits. With `false` the firewall judges tailnet packets like any
        other: only `allowedTCPPorts`/`allowedUDPPorts` and
        `networking.firewall.interfaces.tailscale0.*` get through. sshd stays
        reachable either way when its port is in `allowedTCPPorts`.
      '';
    };

    ssh = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable Tailscale SSH -- tailscaled listens on the tailnet IP:22 and
        authenticates incoming connections by tailnet identity (governed by the
        Headscale ACL). Off by default; enable only where you trust tailnet
        identity as an auth path.
      '';
    };

    useExitNode = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Route this node's traffic through the named exit node.";
      example = "my-exit-node";
    };

    acceptRoutes = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Accept subnet routes advertised by other nodes.";
    };

    derperDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public domain for a co-located DERP server (optional; requires an exit node).";
      example = "derp.example.com";
    };

    derperAcmeHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "ACME host whose certificate the DERP server should use. Defaults to `derperDomain` when null.";
      example = "example.com";
    };

    withoutDerp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run as an exit node without a co-located DERP server.";
    };

    advertiseRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Subnet routes to advertise to the tailnet.";
      example = [
        "10.0.0.0/24"
        "fd00::/64"
      ];
    };

    logLevel = lib.mkOption {
      type = logLevelType;
      default = "warn";
      description = "Log verbosity for the primary tailscaled service.";
    };

    extraInstances = lib.mkOption {
      default = { };
      description = ''
        Additional tailscaled instances, each joined to its own Headscale
        server. Every instance gets a dedicated UDP port, TUN interface
        (`ts-<name>`), state directory and control socket. A `tailscale-<name>`
        wrapper is installed on PATH so you can run
        `tailscale-<name> status` against that instance's socket.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              loginServer = lib.mkOption {
                type = lib.types.str;
                description = "Headscale login server URL for this instance.";
                example = "https://other-headscale.example.com";
              };

              authKeyFile = lib.mkOption {
                type = lib.types.str;
                description = "Runtime path to a file containing this instance's preauth key.";
                example = "/run/secrets/other-headscale-preauth-key";
              };

              port = lib.mkOption {
                type = lib.types.port;
                default = 41642;
                description = "UDP port for this tailscaled instance (must not conflict with the primary or another instance).";
              };

              exitNode = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Advertise this instance as an exit node.";
              };

              useExitNode = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Route this instance through the named exit node.";
              };

              acceptRoutes = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Accept subnet routes advertised by other nodes on this instance's tailnet.";
              };

              logLevel = lib.mkOption {
                type = logLevelType;
                default = "warn";
                description = "Log verbosity for this tailscaled instance.";
              };

              hostname = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Override the hostname registered in Headscale for this instance.";
                example = "my-second-tailnet-node";
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    {
      assertions = lib.mkMerge [
        (lib.mkIf cfg.enable [
          {
            assertion = cfg.authKeyFile != null;
            message = "modules.tailscale.authKeyFile must be set when the module is enabled.";
          }
          {
            assertion = !cfg.exitNode || cfg.derperDomain != null || cfg.withoutDerp;
            message = "modules.tailscale.derperDomain must be set (or withoutDerp = true) when exitNode is true.";
          }
        ])

        (lib.mkMerge (
          map (
            name:
            let
              icfg = cfg.extraInstances.${name};
              interfaceName = "ts-${name}";
            in
            [
              {
                assertion = builtins.stringLength interfaceName <= 15;
                message = "modules.tailscale.extraInstances.${name}: interface name '${interfaceName}' exceeds 15 characters (Linux limit). Use a shorter instance name.";
              }
              {
                assertion = icfg.port != config.services.tailscale.port;
                message = "modules.tailscale.extraInstances.${name}: port ${toString icfg.port} conflicts with primary tailscale port ${toString config.services.tailscale.port}.";
              }
            ]
          ) (lib.attrNames cfg.extraInstances)
        ))
      ];

      networking.firewall = lib.mkMerge [
        (lib.mkIf cfg.enable {
          allowedUDPPorts = [ config.services.tailscale.port ];
          trustedInterfaces = lib.optional cfg.trustTailnet "tailscale0";
        })
        (lib.mkIf (cfg.enable && cfg.exitNode) {
          allowedUDPPorts = [ 3478 ];
          allowedTCPPorts = [
            443
            80
          ];
        })

        (lib.mkMerge (
          map (
            name:
            let
              icfg = cfg.extraInstances.${name};
              interfaceName = "ts-${name}";
            in
            {
              allowedUDPPorts = [ icfg.port ];
              trustedInterfaces = [ interfaceName ];
            }
          ) (lib.attrNames cfg.extraInstances)
        ))
      ];

      boot.kernel.sysctl =
        let
          anyForwarding =
            (cfg.enable && (cfg.exitNode || cfg.advertiseRoutes != [ ]))
            || lib.any (name: cfg.extraInstances.${name}.exitNode) (lib.attrNames cfg.extraInstances);
        in
        lib.mkIf anyForwarding {
          "net.ipv4.ip_forward" = lib.mkForce true;
          "net.ipv6.conf.all.forwarding" = lib.mkForce true;
        };

      environment.systemPackages = lib.mkMerge [
        (map (
          name:
          let
            socketPath = "/run/tailscale-${name}/tailscaled.sock";
          in
          pkgs.writeShellScriptBin "tailscale-${name}" ''
            exec ${pkgs.tailscale}/bin/tailscale --socket=${socketPath} "$@"
          ''
        ) (lib.attrNames cfg.extraInstances))
      ];

      services.tailscale = lib.mkIf cfg.enable {
        enable = true;
        openFirewall = true;
        useRoutingFeatures = lib.mkDefault (
          if cfg.exitNode then
            "both"
          else if cfg.advertiseRoutes != [ ] then
            "server"
          else if cfg.useExitNode != null then
            "client"
          else
            "none"
        );
        extraDaemonFlags = [
          "-verbose=${toString (logLevelToVerbosity cfg.logLevel)}"
        ];
      };

      systemd.services = lib.mkMerge [
        (lib.mkIf
          (
            cfg.enable
            && cfg.useExitNode != null
            && (config.virtualisation.docker.enable || config.virtualisation.libvirtd.enable)
          )
          {
            local-network-tailscale-routing-fix = {
              description = "Route local bridge/VM subnets via main table instead of Tailscale exit node";
              after = [
                "tailscale-init.service"
              ];
              wantedBy = [ "tailscale-init.service" ];

              path = [ pkgs.iproute2 ];

              script = ''
                ip rule add to 172.16.0.0/12 lookup main priority 5269 2>/dev/null || true
                ip rule add to 192.168.0.0/16 lookup main priority 5269 2>/dev/null || true
              '';

              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
            };
          }
        )

        (lib.mkIf cfg.enable {
          tailscaled.stopIfChanged = false;

          tailscale-init = {
            description = "Tailscale initialization service";
            after = [
              "network-online.target"
              "tailscaled.service"
            ];
            wants = [ "network-online.target" ];
            wantedBy = [ "tailscaled.service" ];
            startLimitIntervalSec = 0;

            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              TimeoutStartSec = "60s";
              Restart = "on-failure";
              RestartSec = 30;
              ExecStart = mkInitScript {
                scriptName = "tailscale-init";
                tailscaleCmd = "${pkgs.tailscale}/bin/tailscale";
                authKeyPath = cfg.authKeyFile;
                notConnectedMsg = "Not connected to Headscale server, forcing reauthentication...";
                inherit (cfg) loginServer;
                extraFlags = [
                  (lib.optionalString cfg.ssh "--ssh")
                  (lib.optionalString cfg.acceptRoutes "--accept-routes")
                  (lib.optionalString cfg.exitNode "--advertise-exit-node")
                  routesFlag
                ];
                inherit (cfg) useExitNode;
              };
            };
          };
        })

        (lib.mkMerge (
          map (
            name:
            let
              interfaceName = "ts-${name}";
            in
            lib.mkIf cfg.enable {
              "tailscale-firewall-fix-${name}" = {
                description = "Accept ${interfaceName} traffic in INPUT before ts-input CGNAT drop";
                after = [
                  "tailscaled.service"
                  "tailscale-init.service"
                  "tailscaled-${name}.service"
                ];
                wants = [ "tailscaled-${name}.service" ];
                partOf = [ "tailscaled.service" ];
                wantedBy = [
                  "multi-user.target"
                  "tailscaled.service"
                ];

                path = [
                  pkgs.iptables
                  pkgs.nftables
                  pkgs.gawk
                ];

                script = ''
                  find_ts_input() {
                    if iptables -L ts-input -n &>/dev/null 2>&1; then
                      echo "iptables"
                      return
                    fi
                    nft list tables 2>/dev/null | while IFS= read -r line; do
                      family=$(echo "$line" | awk '{print $2}')
                      table=$(echo "$line" | awk '{print $3}')
                      if nft list chain "$family" "$table" ts-input &>/dev/null 2>&1; then
                        echo "nft:$family:$table"
                        return
                      fi
                    done
                  }

                  FW_MODE=""
                  for i in $(seq 1 15); do
                    FW_MODE=$(find_ts_input)
                    if [ -n "$FW_MODE" ]; then
                      break
                    fi
                    echo "Waiting for ts-input chain (attempt $i/15)..."
                    sleep 1
                  done

                  case "$FW_MODE" in
                    iptables)
                      iptables -C ts-input -i ${interfaceName} -j ACCEPT 2>/dev/null || \
                        iptables -I ts-input 1 -i ${interfaceName} -j ACCEPT
                      echo "Inserted iptables ACCEPT rule for ${interfaceName}"
                      ;;
                    nft:*)
                      NFT_FAMILY=$(echo "$FW_MODE" | cut -d: -f2)
                      NFT_TABLE=$(echo "$FW_MODE" | cut -d: -f3)
                      if ! nft list chain "$NFT_FAMILY" "$NFT_TABLE" ts-input 2>/dev/null | grep -q 'iifname "${interfaceName}"'; then
                        nft insert rule "$NFT_FAMILY" "$NFT_TABLE" ts-input iifname "${interfaceName}" accept
                      fi
                      echo "Inserted nftables ACCEPT rule for ${interfaceName} in $NFT_FAMILY $NFT_TABLE"
                      ;;
                    *)
                      echo "ts-input chain not found -- primary tailscale likely running with --netfilter-mode=off, no CGNAT drop rule to work around"
                      exit 0
                      ;;
                  esac
                '';

                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  TimeoutStartSec = "45s";
                };
              };
            }
          ) (lib.attrNames cfg.extraInstances)
        ))

        (lib.mkMerge (
          map (
            name:
            let
              icfg = cfg.extraInstances.${name};
              interfaceName = "ts-${name}";
              statePath = "/var/lib/tailscale-${name}";
              socketPath = "/run/tailscale-${name}/tailscaled.sock";
            in
            {
              "tailscaled-${name}" = {
                description = "Tailscale daemon for ${name} instance";
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                wantedBy = [ "multi-user.target" ];

                serviceConfig = {
                  Type = "notify";
                  ExecStart = lib.concatStringsSep " " [
                    "${pkgs.tailscale}/bin/tailscaled"
                    "--tun=${interfaceName}"
                    "--state=${statePath}/tailscaled.state"
                    "--socket=${socketPath}"
                    "--port=${toString icfg.port}"
                    "-verbose=${toString (logLevelToVerbosity icfg.logLevel)}"
                  ];
                  RuntimeDirectory = "tailscale-${name}";
                  StateDirectory = "tailscale-${name}";
                  Restart = "on-failure";
                };
              };

              "tailscale-init-${name}" = {
                description = "Tailscale initialization for ${name} instance";
                after = [
                  "network-online.target"
                  "tailscaled-${name}.service"
                ];
                wants = [ "network-online.target" ];
                wantedBy = [ "multi-user.target" ];

                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = mkInitScript {
                    scriptName = "tailscale-init-${name}";
                    tailscaleCmd = "${pkgs.tailscale}/bin/tailscale --socket=${socketPath}";
                    authKeyPath = icfg.authKeyFile;
                    notConnectedMsg = "Not connected to login server, forcing reauthentication...";
                    inherit (icfg) loginServer;
                    preAuthFlags = [ "--netfilter-mode=off" ];
                    extraFlags = [
                      (lib.optionalString icfg.acceptRoutes "--accept-routes")
                      (lib.optionalString (icfg.hostname != null) "--hostname=${icfg.hostname}")
                      (lib.optionalString icfg.exitNode "--advertise-exit-node --advertise-routes=0.0.0.0/0,::/0")
                    ];
                    inherit (icfg) useExitNode;
                  };
                };
              };
            }
          ) (lib.attrNames cfg.extraInstances)
        ))

        (lib.mkIf (cfg.enable && cfg.useExitNode != null) {
          tailscale-exit-node-ensure = {
            description = "Re-apply exit node ${cfg.useExitNode} when it is not active";
            after = [ "tailscale-init.service" ];
            path = [
              pkgs.tailscale
              pkgs.jq
            ];
            script = ''
              status=$(tailscale status --json 2>/dev/null || echo '{}')
              if [ "$(echo "$status" | jq -r '.BackendState // ""')" != "Running" ]; then
                echo "tailscale backend not running; nothing to do"
                exit 0
              fi
              if [ "$(echo "$status" | jq -r '.ExitNodeStatus.ID // ""')" != "" ]; then
                exit 0
              fi
              echo "no exit node active; setting ${cfg.useExitNode}"
              tailscale set --exit-node=${cfg.useExitNode}
            '';
            serviceConfig.Type = "oneshot";
          };
        })
      ];

      systemd.timers.tailscale-exit-node-ensure = lib.mkIf (cfg.enable && cfg.useExitNode != null) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "2min";
          RandomizedDelaySec = "20s";
        };
      };
    }

    (lib.optionalAttrs (options.services ? derp-server) {
      services.derp-server = lib.mkIf (cfg.enable && cfg.exitNode && cfg.derperDomain != null) {
        enable = lib.mkDefault true;
        hostname = lib.mkDefault cfg.derperDomain;
        port = lib.mkDefault 8443;
        stunPort = lib.mkDefault 3478;
        verifyClients = lib.mkDefault true;
        acmeHost = lib.mkDefault (
          if cfg.derperAcmeHost != null then cfg.derperAcmeHost else cfg.derperDomain
        );
      };
    })
  ];
}
