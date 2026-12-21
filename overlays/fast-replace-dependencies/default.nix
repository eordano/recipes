final: prev: {
  replaceDirectDependencies = final.callPackage (
    {
      lib,
      runCommandLocal,
      nix,
    }:
    {
      drv,
      replacements ? [ ],
    }:
    let
      isNonCaStorePath =
        x:
        lib.isStringLike x
        && builtins.substring 0 1 (toString x) == "/"
        && dirOf (toString x) == builtins.storeDir;
      drvName =
        if isNonCaStorePath drv then
          builtins.substring 33 (lib.stringLength (baseNameOf drv)) (baseNameOf drv)
        else if drv ? drvAttrs.name then
          drv.drvAttrs.name + lib.optionalString ((drv.outputName or "out") != "out") "-${drv.outputName}"
        else
          throw "cannot reconstruct the derivation name from ${drv}";
    in
    if replacements == [ ] then
      drv
    else
      runCommandLocal drvName { nativeBuildInputs = [ nix.out ]; } ''
        createRewriteScript() {
          while [ $# -ne 0 ]; do
            oldBasename="$(basename "$1")"
            newBasename="$(basename "$2")"
            shift 2
            if [ ''${#oldBasename} -ne ''${#newBasename} ]; then
              echo "cannot rewrite $oldBasename to $newBasename: length does not match" >&2
              exit 1
            fi
            echo "s|$oldBasename|$newBasename|g" >> rewrite.sed
            echo "s|''${oldBasename:0:32}|''${newBasename:0:32}|g" >> hashes.sed
          done
        }
        createRewriteScript ${
          lib.escapeShellArgs (
            [
              drv
              (placeholder "out")
            ]
            ++ lib.concatMap (
              { oldDependency, newDependency }:
              [
                oldDependency
                newDependency
              ]
            ) replacements
          )
        }
        cat hashes.sed >> rewrite.sed
        nix-store --dump ${drv} | sed -f rewrite.sed | nix-store --restore $out
      ''
  ) { };
  replaceDependencies =
    let
      referencesGraphToNix = ''
        awk '
          BEGIN { print "{"; state = 0 }
          state == 0 { path = $0; printf "  \"%s\" = [\n", path; state = 1; next }
          state == 1 { state = 2; next }
          state == 2 { n = $0 + 0; if (n == 0) { print "  ];"; state = 0 } else state = 3; next }
          state == 3 {
            if ($0 != path) printf "    \"%s\"\n", $0
            if (--n == 0) { print "  ];"; state = 0 }
            next
          }
          END { print "}" }
        ' graph > $out
      '';
      fast = prev.replaceDependencies.override {
        runCommandLocal =
          name: env: buildCommand:
          prev.runCommandLocal name env (
            if name == "references.nix" then referencesGraphToNix else buildCommand
          );
      };
      wrap = f: {
        __functor = _: args: f ({ verbose = false; } // args);
        override = overrides: wrap (f.override overrides);
      };
    in
    wrap fast;
}
