{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.wireguardExits;
  inherit (cfg) naming;
  num = cfg.numbering;

  exitNames = lib.attrNames cfg.exits;
  declarationOrder = lib.imap0 (i: name: { inherit i name; }) exitNames;
  autoIndex = name: (lib.findFirst (x: x.name == name) null declarationOrder).i;

  mkExit =
    name:
    let
      e = cfg.exits.${name};
      i = if e.index != null then e.index else autoIndex name;
    in
    rec {
      inherit name i;
      exit = e;
      iface = "${naming.interfacePrefix}${name}";
      runDir = "/run/${naming.runtimeDirectory}/${name}";
      runtimeDirectory = "${naming.runtimeDirectory}/${name}";
      setupUnit = "${naming.setupUnitPrefix}-${name}";
      relayUnit = "${naming.relayUnitPrefix}-${name}";
      relayUser = "${naming.relayUserPrefix}-${name}";

      rtTable = num.routeTableBase + i;
      fwmark = num.fwmarkBase + i;
      tunnelFwmark = num.tunnelFwmarkBase + i;
      rulePriority = num.rulePriorityBase + i;
      relayUid = num.relayUidBase + i;

      pinList = lib.mapAttrsToList (pinName: pin: {
        inherit pinName;
        exitName = name;
        inherit (pin) uid uidRangeRule;
      }) e.pins;

      markEntries =
        lib.optional e.socksRelay.enable {
          uid = relayUid;
          inherit fwmark tunnelFwmark;
        }
        ++ map (p: {
          inherit (p) uid;
          inherit fwmark tunnelFwmark;
        }) pinList;
    };

  exits = map mkExit exitNames;

  allPins = lib.concatMap (e: e.pinList) exits;
  uidRangePins = lib.imap0 (j: p: p // { inherit j; }) (
    lib.filter (p: p.uidRangeRule.enable) allPins
  );

  markEntries = lib.concatMap (e: e.markEntries) exits;

  markRule =
    m:
    "meta skuid ${toString m.uid} meta mark != ${toString m.tunnelFwmark} meta mark set ${toString m.fwmark}";

  nftRuleset = ''
    table inet ${naming.nftTable} {
      chain output {
        type route hook output priority mangle;
        ${lib.concatMapStringsSep "\n          " markRule markEntries}
      }
    }
  '';

  iptablesMarkRule =
    m:
    "ip46tables -t mangle -A OUTPUT -m owner --uid-owner ${toString m.uid} "
    + "-m mark ! --mark ${toString m.tunnelFwmark} -j MARK --set-mark ${toString m.fwmark}";

  iptablesUnmarkRule =
    m:
    "ip46tables -t mangle -D OUTPUT -m owner --uid-owner ${toString m.uid} "
    + "-m mark ! --mark ${toString m.tunnelFwmark} -j MARK --set-mark ${toString m.fwmark} || true";

  setupTail = l: ''
    bring_up() {
    echo "$CONF" | grep -oP 'PrivateKey\s*=\s*\K.*' > "$RUN/private-key"
    chmod 400 "$RUN/private-key"

    ADDRESSES=$(echo "$CONF" | grep -oP 'Address\s*=\s*\K.*')
    IPV4=$(echo "$ADDRESSES" | tr ',' '\n' | grep -v ':' | head -1 | tr -d ' ')

    PEER_PUB=$(echo "$CONF" | grep -oP 'PublicKey\s*=\s*\K.*' | tr -d ' ')
    ENDPOINT=$(echo "$CONF" | grep -oP 'Endpoint\s*=\s*\K.*' | tr -d ' ')

    echo "$PEER_PUB" > "$RUN/peer-public-key"
    echo "$ENDPOINT" > "$RUN/endpoint"
    echo "$IPV4" > "$RUN/ipv4"

    ip link del "$IFACE" 2>/dev/null || true
    ip link add "$IFACE" type wireguard

    wg set "$IFACE" \
      fwmark ${toString l.tunnelFwmark} \
      private-key "$RUN/private-key" \
      peer "$PEER_PUB" \
        endpoint "$ENDPOINT" \
        allowed-ips "${l.exit.allowedIPs}" \
        persistent-keepalive ${toString l.exit.persistentKeepalive}

    ip addr add "$IPV4" dev "$IFACE"
    ip link set "$IFACE" up mtu ${toString l.exit.mtu}

    IPV4_BARE="''${IPV4%%/*}"
    TABLE=${toString l.rtTable}
    FWMARK=${toString l.fwmark}
    PRIO=${toString l.rulePriority}

    while ip -4 rule del priority "$PRIO" 2>/dev/null; do :; done
    ip route flush table "$TABLE" 2>/dev/null || true

    ip route add default dev "$IFACE" table "$TABLE"
    ip rule add fwmark "$FWMARK" lookup "$TABLE" priority "$PRIO"

    echo "wg interface $IFACE up (peer $ENDPOINT, src $IPV4_BARE, fwmark $FWMARK -> table $TABLE)"
    }

    wait_handshake() {
      i=0
      while [ "$i" -lt "$1" ]; do
        if [ "$(wg show "$IFACE" latest-handshakes | awk '{ print $2; exit }')" != "0" ]; then
          return 0
        fi
        sleep 1
        i=$((i + 1))
      done
      return 1
    }
  '';

  bundleLoop = l: ''
    ORDER=$(echo "$FILTERED" | tr ' ' '\n' | shuf)
    CHOSEN=""
    for candidate in $ORDER; do
      CHOSEN="$candidate"
      echo "selected ${cfg.providerLabel} config: $CHOSEN"
      CONF=$(unzip -p "$ZIP" "$CHOSEN")
      if [ -n "$ACTIVE" ]; then
        h="$(basename "$CHOSEN" .conf)"
        NEWIP=$(printf '%s\n' "$ACTIVE" | awk -v h="$h" '$1 == h { print $2; exit }')
        if [ -n "$NEWIP" ]; then
          CONF=$(printf '%s\n' "$CONF" | sed -E "s/^(Endpoint[[:space:]]*=[[:space:]]*)[^:]+(:[0-9]+)/\1$NEWIP\2/")
        fi
      fi
      bring_up
      if wait_handshake ${toString l.exit.configBundle.handshakeTimeout}; then
        exit 0
      fi
      echo "no handshake from $CHOSEN within ${toString l.exit.configBundle.handshakeTimeout}s; trying the next entry" >&2
    done
    echo "every candidate failed to handshake; leaving $CHOSEN configured for the watchdog to re-roll" >&2
  '';

  fileOnce = _: ''
    bring_up
  '';

  dynamicSetup = l: ''
    set -euo pipefail

    IFACE_FILE="${l.exit.dynamicRelays.interfaceFile}"
    RUN="${l.runDir}"
    IFACE="${l.iface}"

    if [ ! -s "$IFACE_FILE" ]; then
      echo "interface file missing or empty: $IFACE_FILE" >&2
      exit 1
    fi

    IFACE_RAW=$(tr -d '\r' < "$IFACE_FILE")
    PRIVKEY=$(printf '%s\n' "$IFACE_RAW" | grep -oP 'PrivateKey\s*=\s*\K.*' | head -1 | tr -d ' \t')
    ADDRESSES=$(printf '%s\n' "$IFACE_RAW" | grep -oP 'Address\s*=\s*\K.*' | head -1 | tr -d ' \t')
    if [ -z "$PRIVKEY" ] || [ -z "$ADDRESSES" ]; then
      echo "interface file $IFACE_FILE must define PrivateKey and Address" >&2
      exit 1
    fi

    RELAYS_JSON=""
    ${lib.optionalString (l.exit.dynamicRelays.relayListFile != null) ''
      if [ -s "${l.exit.dynamicRelays.relayListFile}" ]; then
        RELAYS_JSON=$(cat "${l.exit.dynamicRelays.relayListFile}")
      fi
    ''}
    ${lib.optionalString (l.exit.dynamicRelays.relayListUrl != null) ''
      if [ -z "$RELAYS_JSON" ]; then
        RELAYS_JSON=$(curl -fsS -m 20 "${l.exit.dynamicRelays.relayListUrl}" || true)
      fi
    ''}

    if [ -z "$RELAYS_JSON" ]; then
      echo "no relay list available for ${l.name}" >&2
      exit 1
    fi

    CANDIDATES=""
    while IFS=' ' read -r rhost rendpoint rpub; do
      [ -n "$rhost" ] && [ -n "$rendpoint" ] && [ -n "$rpub" ] || continue
      matched=0
      ${lib.concatMapStringsSep "\n      " (pattern: ''
        case "$rhost" in
          ${pattern}) matched=1 ;;
        esac
      '') l.exit.dynamicRelays.select}
      if [ "$matched" = 1 ]; then
        CANDIDATES="$CANDIDATES$rhost $rendpoint $rpub"$'\n'
      fi
    done < <(printf '%s' "$RELAYS_JSON" | jq -r '${l.exit.dynamicRelays.relayListJq}')

    CANDIDATES=$(printf '%s' "$CANDIDATES" | sed '/^$/d')
    if [ -z "$CANDIDATES" ]; then
      echo "no active relays matched ${toString l.exit.dynamicRelays.select}" >&2
      exit 1
    fi
  '';

  dynamicLoop = l: ''
    CHOSEN=""
    while IFS=' ' read -r rhost rendpoint rpub; do
      [ -n "$rhost" ] || continue
      CHOSEN="$rhost"
      echo "selected ${cfg.providerLabel} relay: $CHOSEN ($rendpoint)"
      CONF=$(printf '[Interface]\nPrivateKey = %s\nAddress = %s\n\n[Peer]\nPublicKey = %s\nEndpoint = %s\n' \
        "$PRIVKEY" "$ADDRESSES" "$rpub" "$rendpoint")
      bring_up
      if wait_handshake ${toString l.exit.dynamicRelays.handshakeTimeout}; then
        exit 0
      fi
      echo "no handshake from $CHOSEN within ${toString l.exit.dynamicRelays.handshakeTimeout}s; trying the next relay" >&2
    done < <(printf '%s\n' "$CANDIDATES" | shuf)
    echo "every relay candidate failed to handshake; leaving $CHOSEN configured for the watchdog to re-roll" >&2
  '';

  bundleSetup = l: ''
    set -euo pipefail

    ZIP="${l.exit.configBundle.zipPath}"
    RUN="${l.runDir}"
    IFACE="${l.iface}"

    CONFIGS=$(unzip -l "$ZIP" '*.conf' | awk '/\.conf$/{print $NF}')

    FILTERED=""
    for conf in $CONFIGS; do
      base="$(basename "$conf")"
      ${lib.concatMapStringsSep "\n      " (pattern: ''
        case "$base" in
          ${pattern}.conf) FILTERED="$FILTERED $conf" ;;
        esac
      '') l.exit.configBundle.select}
    done
    FILTERED="''${FILTERED## }"

    if [ -z "$FILTERED" ]; then
      echo "no configs matched ${toString l.exit.configBundle.select}; available: $CONFIGS" >&2
      exit 1
    fi

    ACTIVE=""
    ${lib.optionalString (l.exit.configBundle.activeListUrl != null) ''
      if ACTIVE=$(curl -sS -m 20 "${l.exit.configBundle.activeListUrl}" | jq -r '${l.exit.configBundle.activeListJq}' 2>/dev/null) && [ -n "$ACTIVE" ]; then
        LIVE=""
        for conf in $FILTERED; do
          h="$(basename "$conf" .conf)"
          if printf '%s\n' "$ACTIVE" | grep -q "^$h "; then
            LIVE="$LIVE $conf"
          fi
        done
        LIVE="''${LIVE## }"
        if [ -n "$LIVE" ]; then
          FILTERED="$LIVE"
        else
          echo "no zip entry is in the provider's active list; using the zip as-is" >&2
        fi
      else
        ACTIVE=""
        echo "active list unavailable; using the zip as-is" >&2
      fi
    ''}
  '';

  fileSetup = l: ''
    set -euo pipefail

    RUN="${l.runDir}"
    IFACE="${l.iface}"

    CONF=$(cat "${l.exit.configFile}")
  '';

  setupScript =
    l:
    (
      if l.exit.configBundle != null then
        bundleSetup l
      else if l.exit.dynamicRelays != null then
        dynamicSetup l
      else
        fileSetup l
    )
    + "\n"
    + setupTail l
    + "\n"
    + (
      if l.exit.configBundle != null then
        bundleLoop l
      else if l.exit.dynamicRelays != null then
        dynamicLoop l
      else
        fileOnce l
    );

  pinOpts = _: {
    options = {
      uid = lib.mkOption {
        type = lib.types.int;
        example = 870;
        description = ''
          Numeric uid whose egress is pinned to this exit. It must be a
          *static* uid: the packet-marking rule is compiled into the
          firewall ruleset, so `DynamicUser = true` (whose uid is picked at
          unit start) can never be pinned this way.
        '';
      };

      uidRangeRule = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Also install `ip rule add uidrange <uid>-<uid> lookup <table>`.

            The mark rule alone is not enough for a daemon that does not bind
            to the tunnel interface itself: source-address selection happens
            during the route lookup at `connect()` time, *before* the output
            hook has stamped the mark, so the socket picks the host's normal
            source address and the packet then leaves the tunnel with a
            source the peer will not answer. A uid-matching policy rule makes
            the *route lookup itself* uid-aware, so the source address comes
            out of the tunnel too.

            Leave this off for processes that are told which interface to
            bind (`SO_BINDTODEVICE`, or an application-level `interface=`
            setting) -- the mark rule is then sufficient.
          '';
        };
        priority = lib.mkOption {
          type = lib.types.nullOr lib.types.int;
          default = null;
          description = ''
            `ip rule` priority for the uidrange rule. Defaults to
            `numbering.uidRangeRulePriorityBase` plus an allocation index.
            Must be numerically lower (= consulted earlier) than the fwmark
            rules, and must not collide with another rule you manage.
          '';
        };
      };
    };
  };

  exitOpts = _: {
    options = {
      index = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        example = 3;
        description = ''
          Explicit slot number for this exit. Every derived number (routing
          table, fwmark, tunnel fwmark, rule priority, relay uid) is
          `<base> + index`.

          When `null` the index is the exit's position in the *alphabetically
          sorted* attribute set -- which means adding an exit whose name sorts
          early silently renumbers every exit after it. Pin the index by hand
          on any deployment where a number leaks into something durable
          (file ownership, an external module, a firewall rule you wrote).
        '';
      };

      configFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/credentials/wireguard-exit-ams.service/conf";
        description = ''
          Runtime path of a WireGuard `.conf` file (INI: `PrivateKey`,
          `Address`, `PublicKey`, `Endpoint`).

          Deliberately `types.str`, not `types.path`: a `path` would be
          copied into the world-readable Nix store, taking the tunnel's
          private key with it. Point this at a decrypted secret,
          a `LoadCredential` destination, or a mount.
        '';
      };

      configBundle = lib.mkOption {
        default = null;
        description = ''
          Alternative to `configFile`: a provider-supplied zip of `.conf`
          files, one per server. One entry is picked at random on every
          (re)start of the setup unit, so restarting the unit re-rolls the
          server without changing any configuration.
        '';
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              zipPath = lib.mkOption {
                type = lib.types.str;
                example = "/run/secrets/vpn-region.zip";
                description = "Runtime path of the zip. `types.str` for the same reason as `configFile`.";
              };
              select = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ "*" ];
                example = [ "xx-yyy-wg-*" ];
                description = ''
                  Shell glob patterns (matched against the entry basename
                  minus the `.conf` suffix) narrowing which servers may be
                  picked. Defaults to every entry in the zip.
                '';
              };
              activeListUrl = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "https://api.mullvad.net/www/relays/all/";
                description = ''
                  Provider relay list fetched before an entry is chosen. A zip
                  goes stale: servers move to a new address or retire while
                  the zip still names them, and a tunnel to a stale endpoint
                  never handshakes. Entries missing from the list are skipped
                  and the chosen entry's endpoint host is replaced by the
                  listed address. If the list cannot be fetched the zip is
                  used as-is.
                '';
              };
              activeListJq = lib.mkOption {
                type = lib.types.str;
                default = ''.[] | select(.type == "wireguard" and .active) | "\(.hostname) \(.ipv4_addr_in)"'';
                description = ''
                  jq program turning the fetched list into `<hostname> <ipv4>`
                  lines, hostname being the entry basename minus `.conf`.
                '';
              };
              handshakeTimeout = lib.mkOption {
                type = lib.types.int;
                default = 12;
                description = ''
                  Seconds to wait for the first handshake before the next
                  entry is tried. Persistent keepalive makes the kernel
                  initiate immediately, so a live server answers within a
                  couple of seconds.
                '';
              };
            };
          }
        );
      };

      dynamicRelays = lib.mkOption {
        default = null;
        description = ''
          Alternative to `configFile` and `configBundle`: synthesize WireGuard
          peer configs at runtime from a single account `[Interface]` file
          (`PrivateKey` and `Address`) plus a provider relay list JSON (either
          staged on disk by the host or fetched from a URL). Prevents retired
          server zips from stranding tunnels.
        '';
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              interfaceFile = lib.mkOption {
                type = lib.types.str;
                example = "/var/lib/fp-secrets/mullvad-interface.conf";
                description = "Runtime path to a file defining `[Interface]` `PrivateKey` and `Address`. `types.str` to keep keys out of the Nix store.";
              };
              relayListFile = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "/var/lib/fp-secrets/mullvad-relays.json";
                description = "Optional path to a host-staged JSON relay list, checked before `relayListUrl` so kill-switched guests need no direct API egress.";
              };
              relayListUrl = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "https://api.mullvad.net/www/relays/all/";
                description = "Fallback URL to fetch the provider relay list JSON when `relayListFile` is unset or empty.";
              };
              relayListJq = lib.mkOption {
                type = lib.types.str;
                default = ''.[] | select(.type == "wireguard" and .active and .ipv4_addr_in and .pubkey) | "\(.hostname) \(.ipv4_addr_in):51820 \(.pubkey)"'';
                description = "jq program turning the relay list JSON into `<hostname> <endpoint> <pubkey>` lines.";
              };
              select = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ "*" ];
                example = [ "de-dus-*" ];
                description = "Shell glob patterns matched against relay hostnames.";
              };
              handshakeTimeout = lib.mkOption {
                type = lib.types.int;
                default = 12;
                description = "Seconds to wait for the first handshake before trying the next relay.";
              };
            };
          }
        );
      };

      allowedIPs = lib.mkOption {
        type = lib.types.str;
        default = "0.0.0.0/0";
        description = ''
          `AllowedIPs` for the peer. The default makes the tunnel a full
          exit. It is a *cryptographic routing* statement, not a route: the
          module never adds a default route to the main table, only to this
          exit's own table.
        '';
      };

      mtu = lib.mkOption {
        type = lib.types.int;
        default = 1280;
        description = ''
          Interface MTU. 1280 (the IPv6 minimum) is the value that survives
          every path; 1420 is the usual maximum for WireGuard over a 1500
          byte v4 path. If you raise it, expect the classic "TLS handshake
          completes, large responses hang" PMTU black hole.
        '';
      };

      persistentKeepalive = lib.mkOption {
        type = lib.types.int;
        default = 25;
        description = "Peer `PersistentKeepalive`, in seconds. Keeps the provider's NAT mapping alive.";
      };

      trustInterface = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Add the interface to `networking.firewall.trustedInterfaces`.

          Off by default on purpose: a commercial exit is an *untrusted*
          network, and `trustedInterfaces` accepts everything arriving on it
          without consulting the input chain. Turn it on only when something
          has to accept inbound connections through the tunnel (a torrent
          client with a forwarded port, for example) and you have accounted
          for every listening socket on the host.
        '';
      };

      socksRelay = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Run a SOCKS5 listener on loopback whose own uid is pinned to this
            exit, turning the tunnel into an address that unprivileged,
            unmodified clients can point at. This is the cheapest way to hand
            *one* exit to many consumers without giving each of them a uid.
          '';
        };
        port = lib.mkOption {
          type = lib.types.nullOr lib.types.port;
          default = null;
          example = 10810;
          description = "Loopback port for the relay. Required when `socksRelay.enable` is set; must be unique across exits.";
        };
        package = lib.mkPackageOption pkgs "gost" { };
      };

      pins = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule pinOpts);
        default = { };
        example = lib.literalExpression ''
          {
            torrent = {
              uid = 870;
              uidRangeRule.enable = true;
            };
          }
        '';
        description = "Extra uids pinned to this exit, beyond the relay's own.";
      };

      extraSetupServiceConfig = lib.mkOption {
        type = lib.types.attrs;
        default = { };
        example = lib.literalExpression ''{ LoadCredential = "conf:/run/agenix/vpn-ams"; }'';
        description = ''
          Merged into the setup unit's `serviceConfig`. The intended use is
          `LoadCredential`, paired with a `configFile` pointing at
          `/run/credentials/<unit>/<id>`.
        '';
      };
    };
  };
in
{
  options.services.wireguardExits = {
    enable = lib.mkEnableOption "N simultaneous WireGuard exits with per-uid egress pinning";

    watchdog = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Per-exit timer that restarts the setup unit (re-rolling the server
          when a bundle is used) once the tunnel's last handshake is older
          than `maxHandshakeAge`. With persistent keepalive a healthy tunnel
          handshakes at least every two minutes, so a stale one is dead.
        '';
      };
      interval = lib.mkOption {
        type = lib.types.str;
        default = "2min";
        description = "OnUnitActiveSec between checks.";
      };
      maxHandshakeAge = lib.mkOption {
        type = lib.types.int;
        default = 180;
        description = "Seconds since the last handshake after which the exit is re-rolled.";
      };
    };

    providerLabel = lib.mkOption {
      type = lib.types.str;
      default = "VPN";
      example = "AcmeVPN";
      description = ''
        Human label for the tunnel provider. It appears in unit `Description=`
        strings and in log lines. Unit descriptions are part of the unit file,
        so changing this produces a system-closure diff -- pick it once when
        adopting the module.
      '';
    };

    markBackend = lib.mkOption {
      type = lib.types.enum [
        "nftables"
        "iptables"
        "manual"
      ];
      default = if config.networking.nftables.enable then "nftables" else "iptables";
      defaultText = lib.literalExpression ''if config.networking.nftables.enable then "nftables" else "iptables"'';
      description = ''
        Which firewall backend carries the uid -> fwmark rules.

        `nftables` appends an own table to `networking.nftables.ruleset`.
        `iptables` uses `networking.firewall.extraCommands`, which the
        nftables-based firewall hard-rejects
        (`nixos/modules/services/networking/firewall-nftables.nix:65`), so the
        two are mutually exclusive and an assertion enforces it.

        `manual` emits no firewall rules at all and leaves `nftRuleset` for you
        to place. Use it when another module on the host also appends to
        `networking.nftables.ruleset`: `mkAfter` chunks are concatenated in
        module *collection* order, so a table emitted from an imported module
        lands after every table emitted by the importing module's siblings.
        The resulting ruleset behaves identically but is a different file, and
        therefore a different system closure.
      '';
    };

    naming = {
      interfacePrefix = lib.mkOption {
        type = lib.types.str;
        default = "wg-";
        description = "Prefix for the WireGuard link name. `prefix + exit name` must be <= 15 characters (`IFNAMSIZ`).";
      };
      setupUnitPrefix = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exit";
        description = "Prefix for the per-exit setup unit (`<prefix>-<exit>.service`).";
      };
      relayUnitPrefix = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exit-relay";
        description = "Prefix for the per-exit SOCKS relay unit.";
      };
      relayUserPrefix = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exit-relay";
        description = "Prefix for the per-exit relay's system user.";
      };
      relayGroup = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exit-relay";
        description = "Group shared by every relay user.";
      };
      runtimeDirectory = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exits";
        description = "`RuntimeDirectory` prefix; the per-exit state lives in `/run/<this>/<exit>`.";
      };
      nftTable = lib.mkOption {
        type = lib.types.str;
        default = "wireguard-exits-mark";
        description = "Name of the `table inet` holding the marking chain.";
      };
    };

    numbering = {
      routeTableBase = lib.mkOption {
        type = lib.types.int;
        default = 200;
        description = "Routing table id of exit *i* is `base + i`. Stay clear of 253-255 (default/main/local) and of anything in `/etc/iproute2/rt_tables`.";
      };
      fwmarkBase = lib.mkOption {
        type = lib.types.int;
        default = 200;
        description = "Packet mark that selects exit *i* is `base + i`.";
      };
      tunnelFwmarkBase = lib.mkOption {
        type = lib.types.int;
        default = 400;
        description = ''
          Mark that WireGuard itself stamps on the *encrypted outer* packets of
          exit *i* (`wg set <if> fwmark`). Must not overlap the `fwmarkBase`
          block: the marking rule's recursion guard is precisely
          `meta mark != <this>`.
        '';
      };
      rulePriorityBase = lib.mkOption {
        type = lib.types.int;
        default = 2000;
        description = "`ip rule` priority for exit *i* is `base + i`.";
      };
      relayUidBase = lib.mkOption {
        type = lib.types.int;
        default = 850;
        description = "Static uid of exit *i*'s relay user is `base + i`. Pick a free block; NixOS's own static ids are listed in `nixos/modules/misc/ids.nix`.";
      };
      uidRangeRulePriorityBase = lib.mkOption {
        type = lib.types.int;
        default = 1500;
        description = "First `ip rule` priority handed to `pins.*.uidRangeRule`. Must be lower than `rulePriorityBase`.";
      };
    };

    exits = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule exitOpts);
      default = { };
      description = ''
        Named exits. Each one becomes an interface, a routing table, a fwmark,
        an `ip rule`, and (optionally) a SOCKS relay and a set of pinned uids.
        Traffic that is not pinned to any exit is untouched and leaves by the
        host's normal default route.
      '';
    };

    nftRuleset = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      visible = false;
      description = ''
        The computed `table inet <naming.nftTable>` holding the marking chain.
        Emitted automatically unless `markBackend = "manual"`, in which case
        assign it yourself, e.g.
        `networking.nftables.ruleset = lib.mkAfter config.services.wireguardExits.nftRuleset;`.
      '';
    };

    slots = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      readOnly = true;
      visible = false;
      description = ''
        Computed numbering, keyed by exit name: `index`, `interface`,
        `routeTable`, `fwmark`, `tunnelFwmark`, `rulePriority`, `relayUid`,
        `runtimeDir`, `setupUnit`.

        Read these from other modules instead of recomputing `base + index` by
        hand -- an out-of-tree copy of that arithmetic is how a service ends up
        silently routed through the wrong country after someone adds an exit.
      '';
    };
  };

  config = lib.mkMerge [
    {
      services.wireguardExits.nftRuleset = nftRuleset;

      services.wireguardExits.slots = lib.listToAttrs (
        map (
          l:
          lib.nameValuePair l.name {
            inherit (l)
              fwmark
              tunnelFwmark
              rulePriority
              relayUid
              setupUnit
              ;
            index = l.i;
            interface = l.iface;
            routeTable = l.rtTable;
            runtimeDir = l.runDir;
          }
        ) exits
      );
    }

    (lib.mkIf (cfg.enable && cfg.exits != { }) {
      assertions =
        map (l: {
          assertion = builtins.stringLength l.iface <= 15;
          message = "services.wireguardExits: interface '${l.iface}' exceeds the 15-character IFNAMSIZ limit; shorten the exit name '${l.name}' or the interfacePrefix.";
        }) exits
        ++ map (l: {
          assertion =
            lib.count (x: x != null) [
              l.exit.configFile
              l.exit.configBundle
              l.exit.dynamicRelays
            ] == 1;
          message = "services.wireguardExits.exits.${l.name}: set exactly one of configFile, configBundle, or dynamicRelays.";
        }) exits
        ++ map (l: {
          assertion = !l.exit.socksRelay.enable || l.exit.socksRelay.port != null;
          message = "services.wireguardExits.exits.${l.name}: socksRelay.enable requires socksRelay.port.";
        }) exits
        ++ [
          {
            assertion = cfg.markBackend != "nftables" || config.networking.nftables.enable;
            message = "services.wireguardExits: markBackend = \"nftables\" requires networking.nftables.enable = true.";
          }
          {
            assertion = cfg.markBackend != "iptables" || !config.networking.nftables.enable;
            message = "services.wireguardExits: markBackend = \"iptables\" cannot be used with the nftables firewall (see firewall-nftables.nix:65).";
          }
          {
            assertion = lib.length (lib.unique (map (m: m.uid) markEntries)) == lib.length markEntries;
            message = "services.wireguardExits: a uid is pinned to more than one exit; each uid can only have one egress.";
          }
          {
            assertion =
              let
                indices = map (l: l.i) exits;
              in
              lib.length (lib.unique indices) == lib.length indices;
            message = "services.wireguardExits: two exits share the same index; every derived number would collide.";
          }
          {
            assertion =
              let
                ports = map (l: l.exit.socksRelay.port) (lib.filter (l: l.exit.socksRelay.enable) exits);
              in
              lib.length (lib.unique ports) == lib.length ports;
            message = "services.wireguardExits: two exits share a socksRelay.port.";
          }
        ];

      networking.firewall.trustedInterfaces = map (l: l.iface) (
        lib.filter (l: l.exit.trustInterface) exits
      );

      users.groups = lib.mkIf (lib.any (l: l.exit.socksRelay.enable) exits) {
        ${naming.relayGroup} = { };
      };

      users.users = lib.listToAttrs (
        map (
          l:
          lib.nameValuePair l.relayUser {
            isSystemUser = true;
            uid = l.relayUid;
            group = naming.relayGroup;
          }
        ) (lib.filter (l: l.exit.socksRelay.enable) exits)
      );

      networking.nftables.ruleset = lib.mkIf (cfg.markBackend == "nftables") (lib.mkAfter cfg.nftRuleset);

      networking.firewall.extraCommands = lib.mkIf (cfg.markBackend == "iptables") (
        lib.mkAfter (lib.concatMapStringsSep "\n" iptablesMarkRule markEntries)
      );

      networking.firewall.extraStopCommands = lib.mkIf (cfg.markBackend == "iptables") (
        lib.mkAfter (lib.concatMapStringsSep "\n" iptablesUnmarkRule markEntries)
      );

      systemd.services = lib.mkMerge (
        map (
          l:
          {
            ${l.setupUnit} = {
              description = "${cfg.providerLabel} config extract + WireGuard setup (${l.name})";
              after = [ "network-online.target" ];
              wants = [ "network-online.target" ];
              wantedBy = [ "multi-user.target" ];

              path =
                lib.optional (l.exit.configBundle != null) pkgs.unzip
                ++ lib.optionals (
                  (l.exit.configBundle != null && l.exit.configBundle.activeListUrl != null)
                  || (l.exit.dynamicRelays != null && l.exit.dynamicRelays.relayListUrl != null)
                ) [ pkgs.curl ]
                ++ lib.optionals (
                  (l.exit.configBundle != null && l.exit.configBundle.activeListUrl != null)
                  || l.exit.dynamicRelays != null
                ) [ pkgs.jq ]
                ++ (with pkgs; [
                  coreutils
                  wireguard-tools
                  iproute2
                  gawk
                  gnugrep
                  gnused
                ]);

              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                RuntimeDirectory = l.runtimeDirectory;
                RuntimeDirectoryMode = "0700";
              }
              // l.exit.extraSetupServiceConfig;

              script = setupScript l;
            };
          }
          // lib.optionalAttrs l.exit.socksRelay.enable {
            ${l.relayUnit} = {
              description = "SOCKS5 relay through ${l.iface} (${cfg.providerLabel} ${l.name})";
              after = [ "${l.setupUnit}.service" ];
              requires = [ "${l.setupUnit}.service" ];
              wantedBy = [ "multi-user.target" ];

              serviceConfig = {
                ExecStart = "${l.exit.socksRelay.package}/bin/gost -L 'socks5://127.0.0.1:${toString l.exit.socksRelay.port}?interface=${l.iface}'";
                User = l.relayUser;
                Group = naming.relayGroup;
                Restart = "always";
                RestartSec = 3;
              };
            };
          }
          // lib.optionalAttrs cfg.watchdog.enable {
            "${l.setupUnit}-watchdog" = {
              description = "Re-roll ${cfg.providerLabel} ${l.name} when ${l.iface} stops handshaking";
              after = [ "${l.setupUnit}.service" ];
              path = with pkgs; [
                wireguard-tools
                gawk
                coreutils
                systemd
              ];
              serviceConfig.Type = "oneshot";
              script = ''
                set -u
                last=$(wg show ${l.iface} latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
                last=''${last:-0}
                now=$(date +%s)
                age=$((now - last))
                if [ "$last" = 0 ] || [ "$age" -gt ${toString cfg.watchdog.maxHandshakeAge} ]; then
                  echo "${l.iface}: last handshake $last (age ''${age}s) -- restarting ${l.setupUnit}"
                  systemctl restart ${l.setupUnit}.service
                fi
              '';
            };
          }
        ) exits
        ++ map (
          p:
          let
            l = lib.findFirst (x: x.name == p.exitName) null exits;
            prio =
              if p.uidRangeRule.priority != null then
                p.uidRangeRule.priority
              else
                num.uidRangeRulePriorityBase + p.j;
          in
          {
            "${naming.setupUnitPrefix}-pin-${p.exitName}-${p.pinName}" = {
              description = "uidrange ip rule pinning uid ${toString p.uid} to ${l.iface}";
              wantedBy = [ "multi-user.target" ];
              after = [ "${l.setupUnit}.service" ];
              requires = [ "${l.setupUnit}.service" ];
              path = [ pkgs.iproute2 ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = ''
                set -eu
                while ip -4 rule del priority ${toString prio} 2>/dev/null; do :; done
                ip -4 rule add uidrange ${toString p.uid}-${toString p.uid} \
                  lookup ${toString l.rtTable} priority ${toString prio}
              '';
            };
          }
        ) uidRangePins
      );

      systemd.timers = lib.mkIf cfg.watchdog.enable (
        lib.listToAttrs (
          map (
            l:
            lib.nameValuePair "${l.setupUnit}-watchdog" {
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnBootSec = "3min";
                OnUnitActiveSec = cfg.watchdog.interval;
                RandomizedDelaySec = "20s";
              };
            }
          ) exits
        )
      );
    })
  ];
}
