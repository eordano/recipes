{ pkgs, ... }:
let
  inherit (pkgs) lib;

  # Apply the companion overlay so replaceDirectDependencies does the bare-hash
  # second pass and replaceDependencies uses the fast awk references.nix.
  pkgsWithOverlay = pkgs.extend (import ../../overlays/fast-replace-dependencies/default.nix);

  # Mock "ffmpeg" library (version 8.1.3) that ships a runtime script/data output
  # and a separate "lib" output to verify multi-output replacement.
  mockFfmpeg = pkgsWithOverlay.stdenvNoCC.mkDerivation {
    pname = "mock-ffmpeg";
    version = "8.1.3";
    outputs = [
      "out"
      "lib"
    ];
    dontUnpack = true;
    patches = [ ];
    patchPhase = ''
      runHook prePatch
      cat > version.txt <<'EOF'
      unpatched-8.1.3
      EOF
      for p in $patches; do
        # Minimal patch marker check: each patch file contributes a line.
        cat "$p" >> version.txt
      done
      runHook postPatch
    '';
    installPhase = ''
      mkdir -p $out/bin $lib/share
      cp version.txt $lib/share/codec-state
      cat > $out/bin/mock-ffmpeg <<EOF
      #!${pkgsWithOverlay.runtimeShell}
      cat $lib/share/codec-state
      EOF
      chmod +x $out/bin/mock-ffmpeg
    '';
  };

  cvePatch = pkgsWithOverlay.writeText "mock-ffmpeg-CVE-2026-0001.patch" ''
    patched-CVE-2026-0001
  '';

  # Mock "heavy consumer" (stands in for chromium/electron/kwin). It references
  # mock-ffmpeg's out + lib AND embeds a mangled self-path containing
  # mock-ffmpeg's 32-char store hash (like sane-backends / blender wrappers) to
  # prove the bare-hash second pass removes every reference to the old store path.
  mockChromium = pkgsWithOverlay.runCommand "mock-chromium-1.0" { } ''
    mkdir -p $out/bin $out/share
    # Record a build token so the test can prove this derivation was NEVER
    # recompiled -- only NAR-rewritten by replaceDependencies.
    printf 'built-once-for-original-closure\n' > $out/share/build-token

    # Embed a mangled path carrying mockFfmpeg's 32-char hash but a broken
    # basename (stock nixpkgs replaceDirectDependencies misses this!).
    oldBase="$(basename ${mockFfmpeg.out})"
    oldHash="''${oldBase:0:32}"
    printf '/nix/store/%s-mangled..basename/etc/codec.cfg\n' "$oldHash" > $out/share/mangled-ref

    cat > $out/bin/mock-chromium <<EOF
    #!${pkgsWithOverlay.runtimeShell}
    exec ${mockFfmpeg.out}/bin/mock-ffmpeg
    EOF
    chmod +x $out/bin/mock-chromium
  '';

  # Mock MicroVM guest boundary that also references mockFfmpeg. Because it is
  # placed in cutoffPackages, rewriting the host wrapper must NOT rewrite the
  # guest derivation path.
  mockGuest = pkgsWithOverlay.runCommand "mock-microvm-guest" { } ''
    mkdir -p $out
    printf '%s\n' "${mockFfmpeg.out}/bin/mock-ffmpeg" > $out/init-ref
  '';

  # Host closure referencing both mockChromium and mockGuest.
  mockHostClosure = pkgsWithOverlay.runCommand "mock-host-closure" { } ''
    mkdir -p $out/bin $out/share
    ln -s ${mockChromium}/bin/mock-chromium $out/bin/mock-chromium
    ln -s ${mockChromium}/share/mangled-ref $out/share/mangled-ref
    ln -s ${mockChromium}/share/build-token $out/share/build-token
    printf '%s\n' "${mockGuest}" > $out/share/guest-toplevel
  '';

  # Build a synthetic package set to exercise the module's verdict machine,
  # multi-output pairing, python scope, evaluable guard, and cutoff wiring.
  fakePkgs = pkgsWithOverlay.extend (
    _: _: {
      inherit mockFfmpeg;
      alreadyFixed = pkgsWithOverlay.runCommand "already-fixed-2.0.0" { } "touch $out" // {
        version = "2.0.0";
      };
      stalePkg = pkgsWithOverlay.runCommand "stale-pkg-1.0.1" { } "touch $out" // {
        version = "1.0.1";
      };
      unbuildablePkg = {
        version = "1.0.0";
        drvPath = throw "platform lacks bootstrap";
      };
      python399Packages = {
        mockPy =
          (pkgsWithOverlay.stdenvNoCC.mkDerivation {
            pname = "mock-py";
            version = "0.6.4";
            dontUnpack = true;
            installPhase = "mkdir -p $out; echo old > $out/v";
          })
          // {
            overridePythonAttrs =
              fn:
              pkgsWithOverlay.stdenvNoCC.mkDerivation {
                pname = "mock-py";
                version = (fn { }).version or "0.6.4";
                dontUnpack = true;
                installPhase = "mkdir -p $out; echo fixed > $out/v";
              };
          };
      };
    }
  );

  evalMod =
    (import (pkgs.path + "/nixos/lib/eval-config.nix") {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        ./default.nix
        {
          # Exercise autoMicrovmCutoffs with a stub microvm.vms option.
          options.microvm.vms = lib.mkOption {
            type = lib.types.attrsOf lib.types.raw;
            default = { };
          };
          config = {
            nixpkgs.pkgs = fakePkgs;
            boot.loader.grub.enable = false;
            system.stateVersion = "25.05";
            fileSystems."/" = {
              device = "/dev/vda";
              fsType = "ext4";
            };
            microvm.vms.demo = {
              evaluatedConfig.config.system.build.toplevel = mockGuest;
              config = null;
              flake = null;
            };

            system.runtimeLibraryReplacement = {
              enable = true;
              includeI686 = false;
              entries = {
                ffmpeg = {
                  old = "8.1.3";
                  new = "8.1.4";
                  attrs = [ "mockFfmpeg" ];
                  patches = [ cvePatch ];
                };
                obsolete-entry = {
                  old = "1.9.0";
                  new = "2.0.0";
                  attrs = [ "alreadyFixed" ];
                  patches = [ cvePatch ];
                };
                stale-entry = {
                  old = "1.0.0";
                  new = "1.0.2";
                  attrs = [ "stalePkg" ];
                  patches = [ cvePatch ];
                };
                absent-entry = {
                  old = "1.0.0";
                  new = "1.0.1";
                  attrs = [ "doesNotExistAnywhere" ];
                  patches = [ cvePatch ];
                };
                unevaluable-entry = {
                  old = "1.0.0";
                  new = "1.0.1";
                  attrs = [ "unbuildablePkg" ];
                  patches = [ cvePatch ];
                };
                py-entry = {
                  old = "0.6.4";
                  new = "0.6.5";
                  scope = "python";
                  attrs = [ "mockPy" ];
                  transform =
                    pkg:
                    pkg.overridePythonAttrs (_: {
                      version = "0.6.5";
                    });
                };
              };
            };
          };
        }
      ];
    }).config;

  modStatus = evalMod.system.runtimeLibraryReplacement.status;
  modReplacements = evalMod.system.replaceDependencies.replacements;
  modCutoffs = evalMod.system.replaceDependencies.cutoffPackages;

  # Evaluate the real overlay-backed replaceDependencies over mockHostClosure
  # using the exact replacements and cutoffPackages computed by ./default.nix,
  # invoked via `.override { }` just like NixOS top-level.nix does.
  rewrittenClosure = (pkgsWithOverlay.replaceDependencies.override { }) {
    drv = mockHostClosure;
    replacements = modReplacements;
    cutoffPackages = modCutoffs;
  };
  rewrittenChromium = (pkgsWithOverlay.replaceDependencies.override { }) {
    drv = mockChromium;
    replacements = modReplacements;
  };
in
assert modStatus.ffmpeg.verdict == "needed";
assert modStatus.obsolete-entry.verdict == "obsolete";
assert modStatus.stale-entry.verdict == "stale";
assert modStatus.absent-entry.verdict == "absent";
assert modStatus.unevaluable-entry.verdict == "absent";
assert modStatus.py-entry.verdict == "needed";
# Multi-output mockFfmpeg (out + lib) + python mockPy (out) = 3 pairs;
# unevaluable-entry was skipped cleanly by `evaluable`.
assert builtins.length modReplacements == 3;
assert builtins.elem mockGuest modCutoffs;
pkgsWithOverlay.runCommand "test-runtime-library-replacement"
  {
    exportReferencesGraph = [
      "rewrittenChromium"
      rewrittenChromium
    ];
    nativeBuildInputs = [ pkgsWithOverlay.gnugrep ];
  }
  ''
    set -euo pipefail

    # 1. Consumer was NAR-rewritten, not rebuilt; its build token is intact.
    grep -qx 'built-once-for-original-closure' "${rewrittenClosure}/share/build-token"

    # 2. Executing the rewritten consumer runs the PATCHED mock-ffmpeg.
    output="$("${rewrittenClosure}/bin/mock-chromium")"
    echo "mock-chromium output:"
    echo "$output"
    printf '%s\n' "$output" | grep -qx 'patched-CVE-2026-0001'

    # 3. Cutoff boundary: mockGuest path in host closure was NOT rewritten,
    #    proving MicroVM guest init= paths remain intact.
    guestPath="$(cat "${rewrittenClosure}/share/guest-toplevel")"
    test "$guestPath" = "${mockGuest}"

    # 4. Zero references to the old unpatched mockFfmpeg (out OR lib) in the
    #    rewritten consumer's reference graph -- even though mockChromium
    #    embedded a mangled self-path carrying the old 32-char hash!
    oldOutHash="$(basename "${mockFfmpeg.out}" | cut -c1-32)"
    oldLibHash="$(basename "${mockFfmpeg.lib}" | cut -c1-32)"
    if grep -q "$oldOutHash" "${rewrittenClosure}/share/mangled-ref"; then
      echo "FAIL: mangled-ref still carries old hash $oldOutHash" >&2
      cat "${rewrittenClosure}/share/mangled-ref" >&2
      exit 1
    fi
    if grep -q "$oldOutHash" "${rewrittenClosure}/bin/mock-chromium"; then
      echo "FAIL: mock-chromium still references old out hash $oldOutHash" >&2
      exit 1
    fi
    if grep -q "$oldOutHash" rewrittenChromium; then
      echo "FAIL: rewrittenChromium closure still references old out hash $oldOutHash" >&2
      exit 1
    fi
    if grep -q "$oldLibHash" rewrittenChromium; then
      echo "FAIL: rewrittenChromium closure still references old lib hash $oldLibHash" >&2
      exit 1
    fi

    touch "$out"
  ''
