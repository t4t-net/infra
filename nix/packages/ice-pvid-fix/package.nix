{
  lib,
  stdenv,
  linuxPackages,
  kernel ? linuxPackages.kernel,
  kernelModuleMakeFlags ? linuxPackages.kernelModuleMakeFlags,
}:

stdenv.mkDerivation {
  pname = "ice-pvid-fix";
  version = kernel.version;

  src = kernel.src;

  hardeningDisable = [ "pic" ];

  nativeBuildInputs = kernel.moduleBuildDependencies;

  patches = [ ./ice-eswitch-pvid-persist.patch ];

  # Only unpack drivers/net/ethernet/intel/ice instead of the whole kernel tree.
  unpackPhase = ''
    runHook preUnpack
    sourceRoot=drivers/net/ethernet/intel/ice
    mkdir -p "$(dirname "$sourceRoot")"
    tar -xJf "$src" --strip-components=1 --wildcards '*/drivers/net/ethernet/intel/ice/*'
    runHook postUnpack
  '';

  makeFlags = kernelModuleMakeFlags ++ [
    "INSTALL_MOD_PATH=${placeholder "out"}"
    "INSTALL_MOD_DIR=updates"
  ];

  buildFlags = [
    "-C"
    "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "M=$(PWD)"
    "modules"
  ];

  installFlags = [
    "-C"
    "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "M=$(PWD)"
  ];

  installTargets = [ "modules_install" ];

  meta = {
    description = "Intel E800 (ice) driver with switchdev VF representor PVID persistence fixes";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
