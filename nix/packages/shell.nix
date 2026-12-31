{
  mkShell,
  tenv,
  unstable,
  step-kms-plugin,
  openbao,
  colmena,
  zoomies,
  ...
}:
mkShell {
  packages = [
    tenv
    unstable.step-cli
    step-kms-plugin
    openbao
    colmena
    # 4 `zoomies status`
    zoomies
  ];
}
