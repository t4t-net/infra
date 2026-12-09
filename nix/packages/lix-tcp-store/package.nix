{
  stdenv,
  pkg-config,
  lixPackageSets,
  boost,
  boehmgc,
  capnproto,
  nlohmann_json,
}:
let
  lix = lixPackageSets.latest.lix;
in
stdenv.mkDerivation {
  pname = "lix-tcp-store";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    lix.dev
    boost.dev
    boehmgc
    capnproto
    nlohmann_json
  ];

  buildPhase = ''
    runHook preBuild
    $CXX -std=c++23 -O2 -fPIC -shared \
      -DLIX_UR_COMPILER_UWU=1 \
      -DSYSTEM='"${stdenv.hostPlatform.system}"' \
      ${if stdenv.hostPlatform.isDarwin then "-undefined dynamic_lookup" else ""} \
      $(pkg-config --cflags lix-store) \
      tcp-store.cc -o liblix-tcp-store${stdenv.hostPlatform.extensions.sharedLibrary}

    $CXX -std=c++23 -O2 -Wall -Wextra \
      nix-socket-proxy.cc -o nix-socket-proxy
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 liblix-tcp-store${stdenv.hostPlatform.extensions.sharedLibrary} \
      $out/lib/liblix-tcp-store${stdenv.hostPlatform.extensions.sharedLibrary}
    install -Dm755 nix-socket-proxy $out/bin/nix-socket-proxy
    runHook postInstall
  '';
}
