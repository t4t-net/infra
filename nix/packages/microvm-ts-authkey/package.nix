{
  lib,
  python3Packages,
}:
# Mints single-use, short-lived, pre-tagged Tailscale auth keys on a microVM host
# using host-only OpenBao OAuth credentials so cattle microVMs auto-enroll without
# ever seeing the OAuth client secret.
python3Packages.buildPythonApplication {
  pname = "microvm-ts-authkey";
  version = "0.1.0";
  format = "other";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.fileFilter (f: f.hasExt "py") ./.;
  };

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    ${python3Packages.python.interpreter} -m unittest discover -s tests -v
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 microvm_ts_authkey.py $out/bin/microvm-ts-authkey
    runHook postInstall
  '';

  meta.mainProgram = "microvm-ts-authkey";
}
