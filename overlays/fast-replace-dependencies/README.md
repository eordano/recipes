# fast-replace-dependencies

Fixes two production failure modes in nixpkgs' `replaceDirectDependencies` and
`replaceDependencies` so `system.replaceDependencies` can swap vulnerable shared
libraries (FFmpeg, OpenSSL, Node.js, OpenEXR, Unbound, curl) in place without
leaving stale references or stalling every evaluation for minutes.

Pairs with
[`runtime-library-replacement`](../../modules/runtime-library-replacement/README.md).

## Problem

### 1. Mangled self-paths pin the old library in the closure

nixpkgs' `replaceDirectDependencies` rewrites each path's NAR stream with one
`sed` rule per dependency: `oldBasename -> newBasename`.

Nix determines store references by scanning outputs for 32-character Nix store
hashes, not full basenames. Some binaries embed their own store path in mangled
form -- for example `sane-backends` (`...-<hash>-sane-backends-1.4..4.0/etc/sane.d`)
or wrapper scripts with typoed or truncated basenames. When `sed` rewrites only
the exact basename, the mangled occurrence keeps the old 32-character hash, Nix
still records a reference to the old (pre-rewrite) derivation, and the
vulnerable library stays alive in the system closure.

### 2. `references.nix` burns minutes in bash on large closures

nixpkgs' `replaceDependencies` converts `exportReferencesGraph` into a Nix
attrset (`references.nix`) using a pure-bash `while read` loop. On a full
desktop closure with thousands of paths and tens of thousands of edges, that
single loop takes minutes during every host evaluation.

It also defaults to `verbose = true`, printing a warning for every candidate
replacement that a given host's closure does not happen to contain.

## Fix

1. **Second-pass bare-hash rewrite** in `replaceDirectDependencies`: keep the
   exact basename length check and basename rewrite pass first, then append a
   second pass rewriting any remaining 32-character store hash
   (`${oldBasename:0:32}` -> `${newBasename:0:32}`). Any mangled self-path turns
   into an equally nonexistent mangled path under the new hash, eliminating the
   stale reference cleanly.
2. **Single-pass `awk` `references.nix`** in `replaceDependencies`: override
   `runCommandLocal` so the `references.nix` step runs one `awk` pass instead of
   bash `while read` (minutes -> milliseconds).
3. **Quiet default preserved across `.override`**: wrap both `__functor` and
   `override` with `{ verbose = false; } // args`. NixOS's `top-level.nix`
   invokes `pkgs.replaceDependencies.override { replaceDirectDependencies = ...; }`,
   so overriding `override` ensures the NixOS module keeps both the `awk`
   speedup and the quiet default.

## Usage

Add the overlay to `nixpkgs.overlays`:

```nix
{
  nixpkgs.overlays = [
    (import ./overlays/fast-replace-dependencies)
  ];
}
```

Or consume `overlays.fast-replace-dependencies` from this flake.

## Verification

Covered by
[`runtime-library-replacement/test.nix`](../../modules/runtime-library-replacement/test.nix),
which builds a binary with an intentionally mangled self-path referencing a
swapped library and asserts:

- the old store path is completely absent from the rewritten closure's reference
  graph, and
- `pkgs.replaceDependencies.override { }` keeps both the fast `awk`
  `references.nix` builder and `verbose = false`.
