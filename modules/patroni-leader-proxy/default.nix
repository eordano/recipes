{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.patroni-leader-proxy;

  serverLines = lib.concatStringsSep "\n        " (
    lib.mapAttrsToList (
      name: addr: "server ${name} ${addr}:${toString cfg.pgPort} check port ${toString cfg.restApiPort}"
    ) cfg.nodes
  );

  bindLines =
    port:
    lib.concatStringsSep "\n        " (map (addr: "bind ${addr}:${toString port}") cfg.bindAddresses);

  rwBlock = ''
    listen patroni-rw
        ${bindLines cfg.port}
        option httpchk
        http-check send meth GET uri /primary
        http-check expect status 200
        timeout check ${cfg.checkTimeout}
        default-server init-state down inter ${cfg.checkInter} fastinter ${cfg.checkFastInter} fall ${toString cfg.checkFall} rise ${toString cfg.checkRise} on-marked-down shutdown-sessions
        ${serverLines}
  '';

  readCheckUri = path: path + lib.optionalString (cfg.readMaxLag != null) "?lag=${cfg.readMaxLag}";

  # With readPreference, reads go to the first healthy member in that order
  # (the rest are HAProxy backups, used in the order listed) and the leader
  # counts as readable (/read-only), so a site whose nearest member leads
  # reads from it. Without it, reads round-robin across running replicas.
  preferred = lib.filter (name: cfg.nodes ? ${name}) cfg.readPreference;
  readOrder = preferred ++ lib.filter (name: !(lib.elem name preferred)) (lib.attrNames cfg.nodes);
  preferredServerLines = lib.concatStringsSep "\n        " (
    lib.imap0 (
      i: name:
      "server ${name} ${cfg.nodes.${name}}:${toString cfg.pgPort} check port ${toString cfg.restApiPort}"
      + lib.optionalString (i > 0) " backup"
    ) readOrder
  );

  roBlock = lib.optionalString (cfg.readPort != null) (
    if cfg.readPreference == [ ] then
      ''

        listen patroni-ro
            ${bindLines cfg.readPort}
            balance roundrobin
            option httpchk
            http-check send meth GET uri ${readCheckUri "/replica"}
            http-check expect status 200
            timeout check ${cfg.checkTimeout}
            default-server init-state down inter ${cfg.checkInter} fastinter ${cfg.checkFastInter} fall ${toString cfg.checkFall} rise ${toString cfg.checkRise}
            ${serverLines}
      ''
    else
      ''

        listen patroni-ro
            ${bindLines cfg.readPort}
            balance first
            option httpchk
            http-check send meth GET uri ${readCheckUri "/read-only"}
            http-check expect status 200
            timeout check ${cfg.checkTimeout}
            default-server init-state down inter ${cfg.checkInter} fastinter ${cfg.checkFastInter} fall ${toString cfg.checkFall} rise ${toString cfg.checkRise}
            ${preferredServerLines}
      ''
  );
in
{
  options.services.patroni-leader-proxy = {
    enable = lib.mkEnableOption "Local HAProxy that routes PostgreSQL to the current Patroni leader";

    nodes = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      example = {
        pg1 = "10.0.0.11";
        pg2 = "10.0.0.12";
        pg3 = "10.0.0.13";
      };
      description = ''
        The Patroni members, as an attrset of `name -> address`. `name` is the
        HAProxy server label (shown in logs / stats); `address` is the host or
        IP where that node's PostgreSQL and Patroni REST API listen. Every node
        appears in both the RW and RO pools -- Patroni's REST API decides which
        one is live for each role, so you never edit this on failover.
      '';
    };

    pgPort = lib.mkOption {
      type = lib.types.port;
      default = 5432;
      description = "Port each Patroni node's PostgreSQL listens on (forwarded to by HAProxy).";
    };

    restApiPort = lib.mkOption {
      type = lib.types.port;
      default = 8008;
      description = "Port each Patroni node's REST API listens on (used for the role health check).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 5432;
      description = ''
        Local TCP port for read-write (leader) connections. Set this to
        something other than 5432 (e.g. 15432) if this host itself runs a
        PostgreSQL/Patroni that already owns 5432.
      '';
    };

    readPort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      example = 5433;
      description = "If set, a local TCP port for read-only connections (see `readPreference`).";
    };

    readPreference = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "db-a"
        "db-b"
      ];
      description = ''
        Members of `nodes` to read from, nearest first. When set, the read pool
        sends every connection to the first healthy one -- leader or replica,
        checked with Patroni's `/read-only` (bounded by `readMaxLag`) -- and
        falls back down the list, then to the remaining members. Empty:
        round-robin across replicas.
      '';
    };

    readMaxLag = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "64MB";
      example = "1GB";
      description = ''
        Maximum replication lag a member may carry and still receive reads,
        appended to the read pool's health check as `?lag=<value>` (Patroni
        accepts bytes or `kB`/`MB`/`GB`/`TB`). Without the parameter Patroni
        answers `/replica` and `/read-only` with 200 for any running replica,
        including one whose walreceiver has stalled for days, so the read pool
        keeps routing to a member that serves stale data. With it a member
        further behind than this answers 503 and drops out of the pool until
        it catches up; the leader always passes `/read-only`. `null` sends
        the bare URI and trusts any running replica.
      '';
    };

    bindAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "127.0.0.1" ];
      description = ''
        Addresses HAProxy binds the read-write (and read) pools on. Defaults to
        loopback for host-local consumers. Add bridge / VM gateway IPs (e.g.
        "172.20.0.1" or "192.168.121.1") so containers and microvms on this host
        can reach the proxy. Binding a not-yet-existing bridge IP requires
        `boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;`.
      '';
    };

    checkInter = lib.mkOption {
      type = lib.types.str;
      default = "5s";
      description = ''
        HAProxy `inter` -- how often the Patroni REST health check runs.
        Combined with `checkFall`, a node is marked down after
        `checkInter x checkFall`. Keep this generous over high-latency /
        cross-region links: a too-tight `inter` flaps the pool down on jitter.
      '';
    };

    checkFastInter = lib.mkOption {
      type = lib.types.str;
      default = "500ms";
      description = ''
        HAProxy `fastinter` -- interval while a server is transitioning
        (e.g. from `init-state down` to UP on boot). Keeps steady-state
        `inter x fall` resilience intact while cutting cold-boot leader
        discovery from ~10-20s to ~1s.
      '';
    };

    checkTimeout = lib.mkOption {
      type = lib.types.str;
      default = "8s";
      description = ''
        HAProxy `timeout check`. Must comfortably exceed the worst-case latency
        of a `/primary` REST response over your slowest link (a healthy check
        across a ~150ms RTT WAN can take 1-2s).
      '';
    };

    checkFall = lib.mkOption {
      type = lib.types.int;
      default = 5;
      description = "Consecutive failed checks before a node is marked down (see `checkInter`).";
    };

    checkRise = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Consecutive successful checks before a node is marked up again.";
    };

    extraAfterUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "tailscaled.service" ];
      description = ''
        Extra systemd units to order the HAProxy service `after`. If the health
        checks reach the Patroni nodes over a VPN / overlay network (Tailscale,
        WireGuard, ...), add that unit here: starting before the overlay is up
        trips every server to "No route to host" and leaves the RW pool empty
        for ~30s until checks recover. `network-online.target` is always included.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.haproxy = {
      enable = true;
      config = ''
        global
            maxconn 2000
            log /dev/log local0

        defaults
            mode tcp
            log global
            option tcplog
            option dontlog-normal
            timeout connect 10s
            timeout client 1h
            timeout server 1h

        ${rwBlock}${roBlock}
      '';
    };

    systemd.services.haproxy = {
      after = [ "network-online.target" ] ++ cfg.extraAfterUnits;
      wants = [ "network-online.target" ];
      # nixpkgs' unit doesn't change with /etc/haproxy.cfg, so a switch left
      # the old pools running (a new readPort never listened). Reload is
      # graceful: open connections stay on the old process until they close.
      reloadTriggers = [ config.services.haproxy.config ];
    };
  };
}
