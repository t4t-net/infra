{
  lib,
  stdenv,
  unstable,
  fetchFromGitHub,
  pkg-config,
  pcsclite,
  softhsm,
  opensc,
  yubihsm-shell,
}:
# bump step-kms-plugin to 0.18.0 (Go 1.27 + go.step.sm/crypto v0.96.1) for ML-DSA AWS KMS support
# until nixpkgs catches up from 0.17.0
unstable.buildGoModule rec {
  pname = "step-kms-plugin";
  version = "0.18.0";

  src = fetchFromGitHub {
    owner = "smallstep";
    repo = "step-kms-plugin";
    rev = "v${version}";
    hash = "sha256-sYLprBUcdRwam78PknbySS9NDRI+bK2JWU3HZuvOkZk=";
  };

  vendorHash = "sha256-WC4O5luv7ISySpBoLZL/XRhxXlOys4nmoxU9tbMNR24=";

  proxyVendor = true;

  nativeBuildInputs = [
    pkg-config
  ];

  buildInputs = [
    opensc
    pcsclite
    softhsm
    yubihsm-shell
  ];

  ldflags = [
    "-w"
    "-s"
    "-X github.com/smallstep/step-kms-plugin/cmd.Version=${version}"
  ];

  env.CGO_CFLAGS = "-I${lib.getDev pcsclite}/include/PCSC/";

  meta = {
    description = "Step plugin to manage keys and certificates on cloud KMSs and HSMs";
    homepage = "https://smallstep.com/cli/";
    license = lib.licenses.asl20;
    mainProgram = "step-kms-plugin";
  };
}
