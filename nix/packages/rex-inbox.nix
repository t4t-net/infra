{
  lib,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  aws-lc,
  sqlite,
  versionCheckHook,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "rex-inbox";
  version = "0.5.0";

  __structuredAttrs = true;

  src = fetchFromGitHub {
    owner = "captjt";
    repo = "rex-inbox";
    rev = "98c1b5729b4238d45e4144cb92625e5984a5edb8";
    hash = "sha256-JAdAd2/+nRggoRuZFBqwjp0FlfGEshHny+GUMLbXgbc=";
  };

  cargoHash = "sha256-zRaPb8Phr/OI7/p5ZLFbuSJfDuclT15YTSxKniaraS4=";

  patches = [
    ./rex-inbox-antigravity.patch
  ];

  nativeBuildInputs = [
    pkg-config
  ];

  buildInputs = [
    aws-lc
    sqlite
  ];

  # test binary is named rex_inbox-<hash> inside /build/source, so is_ours() checking
  # for "rex-inbox" in current_exe() doesn't match during nix checkPhase
  checkFlags = [
    "--skip=hooks::tests::install_keeps_other_hooks_and_is_idempotent"
  ];

  postInstall = ''
    install -Dm644 skills/rex-inbox/SKILL.md "$out/share/rex-inbox/SKILL.md"
    install -Dm644 rex/init.lua "$out/share/rex-inbox/init.lua"
    substituteInPlace "$out/share/rex-inbox/init.lua" \
      --replace-fail 'HOME .. "/.cargo/bin/rex-inbox",' '"'"$out/bin/rex-inbox"'", HOME .. "/.cargo/bin/rex-inbox",'
  '';

  nativeInstallCheckInputs = [ versionCheckHook ];
  doInstallCheck = true;

  meta = {
    description = "One inbox and inter-agent message bus for coding agents running in Rex";
    homepage = "https://github.com/captjt/rex-inbox";
    license = lib.licenses.mit;
    mainProgram = "rex-inbox";
    platforms = lib.platforms.unix;
  };
})
