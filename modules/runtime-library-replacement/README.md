# runtime-library-replacement

Patch or bump foundational libraries (FFmpeg, OpenSSL, Node.js, OpenEXR,
Unbound, OpenJDK, Git, Go, Python modules) **in place** in a finished NixOS
system closure via `system.replaceDependencies` -- **without rebuilding
Chromium, Electron, LLVM, KWin, OpenCV, Blender, or any other reverse
dependency**.

Pair this module with the
[`fast-replace-dependencies`](../../overlays/fast-replace-dependencies/README.md)
overlay to avoid mangled-path reference leaks and multi-minute evaluation stalls.

## The problem

When a CVE drops in a foundational library (`ffmpeg`, `openexr`, `openssl`,
`nodejs`, `unbound`, `brotli`, `curl`), patching it in a standard nixpkgs
overlay invalidates the input hash of every package that depends on it:

- Patching `ffmpeg` or `openexr` forces local rebuilds of `opencv`, `kwin`,
  `blender`, `wireplumber`, `pipewire`, `electron`, and media stacks.
- Patching `nodejs` or `brotli` moves thousands of derivations off
  `cache.nixos.org` (including Chromium itself).
- Uncached packages often have tests that fail under local sandboxes, turning an
  emergency CVE fix into hours of yak-shaving.

NixOS ships `system.replaceDependencies`, which instead rewrites store-path
references directly in the finished NARs of a system closure so **zero reverse
dependencies are recompiled** -- only the fixed library itself is built.

## Traps (all handled here)

### 1. Store basename length must stay identical

`replaceDirectDependencies` rewrites references in place inside compiled
binaries and scripts, so `strlen(basename old) == strlen(basename new)` is a
hard requirement:

- **Same-length bump** (`ffmpeg-8.1.3` -> `ffmpeg-8.1.4`, `openexr-3.5.2` ->
  `3.5.3`, `openssl-4.1.0` -> `4.1.1`): set `src` and `new`, and Nix builds the
  new version directly.
- **Different-length version** (`ffmpeg-9.0.2` -> `9.1`, `openssl-3.5.9` ->
  `3.5.10`, `openjdk-21.0.13.0.2+1` -> `21.0.13.1`): keep `old`'s version string
  and pass upstream fix commits via `patches` (or `transform`) instead.

### 2. Mangled self-paths pin the old library unless you use the companion overlay

Some binaries embed their own store path in mangled form (e.g. doubled dots or
typoed names). Stock nixpkgs `replaceDirectDependencies` only rewrites full
basenames, leaving the old 32-character hash intact and keeping the vulnerable
library in the closure. Apply
[`fast-replace-dependencies`](../../overlays/fast-replace-dependencies/README.md)
so a second pass rewrites any remaining bare 32-character store hashes and so
`references.nix` runs in one `awk` pass instead of a slow bash loop.

### 3. Multi-output, multi-arch, and extra package sets

A single desktop closure frequently contains:

- multiple outputs (`out`, `lib`, `bin`, `dev`) of the same package,
- multiple variants (`ffmpeg`, `ffmpeg-headless`, `ffmpeg-full`;
  `openssl`, `openssl_3_5`, `openssl_legacy`),
- 32-bit copies from `pkgs.pkgsi686Linux` (e.g. Steam / Wine FHS environments),
- packages from secondary nixpkgs instances imported by flake modules
  (`extraPackageSets`), and
- Python modules across multiple `python3NNPackages` interpreters.

This module pairs every output 1-to-1 across `pkgs`, `pkgsi686Linux` (when
`includeI686` is enabled), and every entry in `extraPackageSets`, skipping
attributes that cannot evaluate on a given platform (for example 32-bit OpenJDK)
via `builtins.tryEval`.

### 4. MicroVM guests and OCI images need `cutoffPackages`

A MicroVM guest's root erofs image is built from the guest's own toplevel; the
host holds only the runner script whose kernel command line names that toplevel
path (`init=/nix/store/...`). If `system.replaceDependencies` rewrites the host
runner without stopping at the guest boundary, `init=` points at a rewritten
store path absent from the guest's erofs image and the guest drops into the
initrd emergency shell.

With `autoMicrovmCutoffs = true` (the default), every `config.microvm.vms`
guest toplevel is automatically added to `cutoffPackages`. Pass OCI image
streams or custom guest toplevels via `cutoffPackages`.

### 5. Retire swaps automatically when nixpkgs catches up

A hardcoded version match silently stops matching when nixpkgs bumps to a
*different* still-vulnerable version, or lingers forever once nixpkgs fixes the
bug. Every entry is tracked in the read-only `system.runtimeLibraryReplacement.status`
option with a computed verdict:

- `needed`: at least one scanned package set still ships `old`, so the swap is active.
- `obsolete`: every scanned set ships `new` or newer -- drop the entry.
- `stale`: the host's own `pkgs` or `pkgsi686Linux` moved to a version `!= old`
  that is still older than `new` -- the swap no longer matches and the host is
  unpatched; update `old`.
- `absent`: none of the scanned sets define the attribute.

### 6. Cost & limitations

- **IFD at evaluation time**: `system.replaceDependencies` imports the reference
  graph of the finished system closure, so evaluating a host triggers building
  its unrewritten closure on the evaluating machine.
- **Bundled copies are not reached**: libraries statically linked or vendored
  inside one binary (Chromium's bundled BoringSSL/FFmpeg, vendored Rust crates,
  jlink'd minimal JREs) are not separate store paths and cannot be swapped this
  way.

## Usage

### Patch FFmpeg in place without rebuilding Chromium or reverse dependencies

```nix
{ pkgs, ... }:
{
  imports = [ ./runtime-library-replacement ];

  nixpkgs.overlays = [
    (import ../../overlays/fast-replace-dependencies)
  ];

  system.runtimeLibraryReplacement = {
    enable = true;

    entries = {
      # Same-length patch bump (8.1.3 -> 8.1.4): swap ffmpeg, headless, and full
      # in place without rebuilding opencv, blender, kwin, or browser stacks.
      "ffmpeg 8.1" = {
        old = "8.1.3";
        new = "8.1.4";
        attrs = [
          "ffmpeg_8"
          "ffmpeg_8-headless"
          "ffmpeg_8-full"
        ];
        patches = [ ./patches/ffmpeg-8.1-cve-fix.patch ];
      };

      # Different-length version (3.5.9 -> 3.5.10): keep the 3.5.9 derivation
      # name and apply upstream security commits so basename lengths stay equal.
      openssl = {
        old = "3.5.9";
        new = "3.5.10";
        attrs = [
          "openssl"
          "openssl_3_5"
          "openssl_legacy"
        ];
        patches = [ ./patches/openssl-3.5-cve.patch ];
      };

      # Same-length tarball bump (3.5.2 -> 3.5.3): OpenEXR without rebuilding
      # FFmpeg, OpenCV, KWin, or Electron.
      openexr = {
        old = "3.5.2";
        new = "3.5.3";
        src = pkgs.fetchFromGitHub {
          owner = "AcademySoftwareFoundation";
          repo = "openexr";
          tag = "v3.5.3";
          hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
        };
      };
    };
  };
}
```

Inspect verdicts from the CLI (for CI or a periodic canary):

```sh
nix eval .#nixosConfigurations.myhost.config.system.runtimeLibraryReplacement.status --json
```

## Testing

[`test.nix`](./test.nix) runs both pure evaluation assertions (verdict state
machine, `evaluable` guard, multi-output pairing, `python` scope, and
`autoMicrovmCutoffs`) and a real Nix build test that swaps a mock `ffmpeg`
dependency inside a mock `chromium` consumer (including a mangled self-path and
a cutoff boundary) and proves zero consumer rebuilds, zero stale references, and
patched runtime behavior.
