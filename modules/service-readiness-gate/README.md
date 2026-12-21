# Gate systemd consumers on actual service readiness

`After=` orders unit startup; it does not prove that a dependency is ready.
systemd considers a `Type=simple` service started as soon as its process forks,
often before migrations, warmup, socket binding, or an HTTP health check finish.

This module turns a command, TCP connection, or HTTP request into a oneshot
`<name>-ready.service` that dependent units can wait for.

## Use

```nix
{
  imports = [ inputs.recipes.nixosModules.service-readiness-gate ];

  modules.services.readiness-gates = {
    garage = {
      http = "http://127.0.0.1:3903/health";
      after = [ "garage.service" ];
      awaitedBy = [ "garage-init.service" ];
      timeoutSeconds = 120;
    };
  };
}
```

Each gate must set exactly one probe:

- `command`: a shell command that exits zero when ready;
- `tcp`: a `{ host, port }` connection check;
- `http`: a URL that must return a successful HTTP status.

Setting zero or several probe types fails evaluation with the gate's name.

## Contract

For a gate named `foo`, the module:

- creates `foo-ready.service` as a `Type=oneshot` unit;
- orders and requires its own dependencies through `after` and `requires`;
- adds `Wants=foo-ready.service` and `After=foo-ready.service` to every
  unit named by `awaitedBy`;
- adds `Requires=foo-ready.service` and `After=foo-ready.service` to every
  unit named by `requiredBy`;
- keeps the successful gate active with `RemainAfterExit=true`;
- starts a failed gate again after 10 seconds, with no start limit
  (`Restart=on-failure`, `StartLimitIntervalSec=0`).

`awaitedBy` and `requiredBy` accept names with or without the `.service`
suffix; the module removes it when extending `systemd.services`.

Several gates may guard the same consumer. Their dependency lists accumulate:
the implementation uses `lib.mkMerge`, not recursive-update-by-accident.

## Failure behavior

When `timeoutSeconds` expires, the attempt ends and the gate fails. The deadline
is there because a gate is usually on the way to `multi-user.target`, and the
boot must not wait for it for ever. systemd starts the gate again 10 seconds
later, and repeats that until the probe passes.

What a consumer does when the gate fails depends on how it is wired:

- `awaitedBy` (`Wants=`): the consumer starts when the attempt has ended, passed
  or failed. It must check the dependency itself and fail when it is not ready.
  Give it `Restart=on-failure` and `StartLimitIntervalSec=0`: systemd then
  starts it again until its own check passes, and nobody has to start it by
  hand. This is the wiring for a setup step such as `garage-init`.
- `requiredBy` (`Requires=`): the consumer never starts against a dependency
  that failed the probe. The block is final: systemd fails the consumer with the
  result `dependency`, which `Restart=` does not cover, and a later attempt of
  the gate that passes does not start it. Use it only for a unit that has no
  check of its own and that something else starts again (a timer, another unit,
  a person).

Probe attempts repeat every `intervalSeconds`; the default is one second.

## Traps this avoids

### `After=` is not a health check

Ordering against the raw service only waits for systemd's start transition. It
does not wait for the daemon to accept connections.

### Exactly one probe keeps failures legible

Implicit precedence between `command`, `tcp`, and `http` would make a typo look
like a successful configuration. Ambiguous gates fail during evaluation.

### TCP probing needs Bash

The TCP probe uses Bash's `/dev/tcp` support under a short timeout. The generated
waiter carries Bash, curl, and coreutils explicitly and accepts `extraPackages`
for custom command probes.

## Testing

[`test.nix`](./test.nix) is a NixOS VM test. Run it directly:

```console
$ nix-build test.nix --arg pkgs 'import <nixpkgs> { system = "x86_64-linux"; }'
