{
  mkShell,
  tenv,
  step-cli,
  step-kms-plugin,
  openbao,
  colmena,
  zoomies,
  jq,
  yq-go,
  ...
}:
mkShell {
  packages = [
    tenv
    step-cli
    step-kms-plugin
    openbao
    colmena
    # 4 `zoomies status`
    zoomies
    # for scripts/check-sops-recipients.sh
    jq
    yq-go
  ];
}
