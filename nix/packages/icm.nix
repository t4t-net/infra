{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,
  gitMinimal,
  makeBinaryWrapper,
  pkg-config,
  openssl,
  onnxruntime,
  oniguruma,
  sqlite,
  versionCheckHook,
}:
# nixpkgs' icm is pinned to 0.10.63 nd marked badPlatforms = darwin, while upstream's flake only
# lists linux systems. build 0.11.6 w embeddings-dynamic + nixpkgs' onnxruntime via ORT_DYLIB_PATH
# so darwin nd linux both work w/o build-time ort-sys downloads
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "icm";
  version = "0.11.6";

  __structuredAttrs = true;

  src = fetchFromGitHub {
    owner = "rtk-ai";
    repo = "icm";
    tag = "icm-v${finalAttrs.version}";
    hash = "sha256-Kzl5RyXhYuKKjt/LqtLV0VRZLFXRxx0APEtkr9qIaOw=";
  };

  cargoHash = "sha256-AEQNwW/TnFREKYXZeklPGsOkukgrBX6xVsCYVuB3vtQ=";

  cargoBuildFlags = [
    "-p"
    "icm-cli"
  ];
  buildNoDefaultFeatures = true;
  buildFeatures = [
    "embeddings-dynamic"
    "backend-sqlite"
    "tui"
    "http-api"
    "web"
  ];

  nativeBuildInputs = [
    makeBinaryWrapper
    pkg-config
  ];

  buildInputs = [
    openssl
    oniguruma
    sqlite
  ];

  env = {
    OPENSSL_NO_VENDOR = "1";
    RUSTONIG_SYSTEM_LIBONIG = "1";
  };

  # upstream's test suite hits writable HOME / model downloads in places
  doCheck = false;

  postInstall = ''
    wrapProgram $out/bin/icm \
      --set-default ORT_DYLIB_PATH "${lib.getLib onnxruntime}/lib/libonnxruntime${stdenv.hostPlatform.extensions.sharedLibrary}" \
      --suffix PATH : ${lib.makeBinPath [ gitMinimal ]}
  '';

  nativeInstallCheckInputs = [ versionCheckHook ];
  doInstallCheck = true;

  meta = {
    description = "Permanent memory system for AI agents with MCP integration";
    homepage = "https://github.com/rtk-ai/icm";
    changelog = "https://github.com/rtk-ai/icm/releases/tag/icm-v${finalAttrs.version}";
    license = lib.licenses.asl20;
    mainProgram = "icm";
    platforms = lib.platforms.unix;
  };
})
