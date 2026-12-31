{
  lib,
  buildGoModule,
  unstable,
}:
# unified machine X.509 (ACME HTTP-01) and SSH host certificate (x5c + sshpop) daemon
buildGoModule {
  pname = "certd";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      (lib.fileset.fileFilter (f: f.hasExt "go") ./.)
    ];
  };

  vendorHash = "sha256-cb7Ozrh4im89OkaFkOVG9seDVcG5VA/jwENYaNgNupc=";

  env.CGO_ENABLED = 0;

  nativeCheckInputs = [
    unstable.step-ca
  ];

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Machine X.509 (ACME) and SSH host certificate daemon for step-ca";
    mainProgram = "certd";
  };
}
