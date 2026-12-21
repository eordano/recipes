_final: prev:
let
  version = "2026.1210.1";
  upstreamSrc = prev.fetchFromGitHub {
    owner = "Nachtalb";
    repo = "redlib";
    rev = version;
    hash = "sha256-k0Bl44D0m+sXaFYTrIHDtWgLnN8KnzngUPb37Ol8SC8=";
  };
  patchedSrc = prev.applyPatches {
    name = "redlib-${version}-source-patched";
    src = upstreamSrc;
    patches = [
      ./redlib-socks-connector.patch
      ./redlib-perf.patch
    ];
  };
in
{
  redlib = prev.redlib.overrideAttrs (old: {
    inherit version;
    src = patchedSrc;
    cargoDeps = prev.rustPlatform.fetchCargoVendor {
      name = "redlib-${version}";
      src = patchedSrc;
      hash = "sha256-nDGwXOIb7JjnV9mvghUoh6qe/3OSiBKL+S1iUASNf90=";
    };
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
      prev.cmake
      prev.git
      prev.perl
      prev.pkg-config
      prev.rustPlatform.bindgenHook
    ];
    buildInputs = (old.buildInputs or [ ]) ++ [ prev.zstd ];
    dontUseCmakeConfigure = true;
    doCheck = false;
  });
}
