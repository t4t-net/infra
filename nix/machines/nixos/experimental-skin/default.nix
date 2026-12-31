{
  config,
  lib,
  pkgs,
  self,
  inputs,
  ...
}:
{
  imports = [
    self.nixosModules.home-manager
    self.nixosModules.home-manager-agy
    self.nixosModules.user-root
    self.nixosModules.user-ellie

    ./network.nix
    ./disk-config.nix

    inputs.nixos-hardware.nixosModules.framework-desktop-amd-ai-max-300-series
  ];

  config = {
    # Automatically authorize any new Thunderbolt devices plugged into our system.
    # This is totally not secure.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"
    '';

    rv32ima.profiles.bareMetal.enable = true;
    rv32ima.machine.audioProduction.enable = true;
    # No machine-certificate since this lives at home and is behind NAT.
    rv32ima.machine.certificate.enable = false;
    services.prometheus.exporters.smartctl.enable = false;
    rv32ima.services = {
      llamaCpp.enable = true;
      halogen.enable = true;
    };
    # untrusted approle host: allowSharedSecrets defaults 2 false, so every secret stays
    # under its own per-host prefix instead of kv/data/shared/*
    rv32ima.secrets.authMethod = "approle";
    rv32ima.secrets.userPasswords.root.secretPath = "kv/data/${config.networking.fqdn}/users";
    rv32ima.secrets.userPasswords.ellie.secretPath = "kv/data/${config.networking.fqdn}/users";
    rv32ima.machine.hydraDeploy.discord.secretPath = "kv/data/${config.networking.fqdn}/hydra-deploy";
    rv32ima.machine.impermanence.extraPersistDirectories = [
      # vm definitions, nvram, networks nd th default image pool all live here
      {
        path = /var/lib/libvirt;
        mode = "0755";
        owner = "root";
        group = "root";
      }
    ];

    boot.loader.limine.extraEntries = ''
      /Windows 11
        protocol: efi
        path: guid(6835-BA6A):/EFI/Microsoft/Boot/bootmgfw.efi
        comment: Boot into Windows 11
    '';

    boot.kernelParams = [
      # 120GiB of gtt. in-tree amdgpu, so ttm.* and not th dkms amdttm.* names!!
      "ttm.pages_limit=31457280"
      "ttm.page_pool_size=31457280"
      # 2GiB. arc defaults 2 nearly all of ram nd fights gtt while big models load. both llama-cpp
      # nd halogen mmap th n-gram table, so its rows live in th page cache nd arc only holds a 2nd
      # copy (measured: a repeat prefill touched arc ~350 times 4 240k rows). th min has 2 move 2,
      # its default is 1/32 of ram (~3.9GiB) nd a max below it doesnt take
      "zfs.zfs_arc_max=2147483648"
      "zfs.zfs_arc_min=1073741824"
      # worth 13-16% of halogen's prefill. vms here only get usb passthru (qemu/libusb, no vfio), so
      # nothing needs dma translation. it does mean thunderbolt devices get full dma too
      "amd_iommu=off"
    ];

    boot.initrd.availableKernelModules = [ "nvme" ];
    boot.kernelModules = [ "kvm-amd" ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "5a05f268";

    hardware.graphics = {
      enable = true;
      enable32Bit = true;
    };

    services.displayManager.gdm.enable = true;
    services.desktopManager.gnome.enable = true;
    # gdm's greeter suspended th box 15min after boot (2026-11-26) nd took halogen + svc:llm w it.
    # autoSuspend only covers th login screen, so th sleep targets go 2, 4 a logged-in session
    services.displayManager.gdm.autoSuspend = false;
    systemd.targets = lib.genAttrs [ "sleep" "suspend" "hibernate" "hybrid-sleep" ] (_: {
      enable = false;
    });

    programs.virt-manager.enable = true;
    virtualisation.libvirtd.enable = true;
    # th stock unit seals this key w /var/lib/systemd/credential.secret, which th root rollback
    # wipes, so a persisted key goes undecryptable on th next boot. tpm-only has no such file!!
    # if pcr 7 ever changes libvirtd wont start: delete th key nd restart it 2 make a new one
    systemd.services.virt-secret-init-encryption.serviceConfig.ExecStart = [
      ""
      (pkgs.writeShellScript "virt-secret-init-encryption" ''
        set -euo pipefail
        umask 0077
        ${pkgs.coreutils}/bin/dd if=/dev/random status=none bs=32 count=1 |
          ${config.systemd.package}/bin/systemd-creds encrypt \
            --with-key=tpm2 --tpm2-pcrs=7 --name=secrets-encryption-key - \
            /var/lib/libvirt/secrets/secrets-encryption-key
      '')
    ];

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [ "tag:llm" ];
      policy = {
        tagOwners."tag:llm" = [ "autogroup:admin" ];
        hosts."experimental-skin" = "100.123.106.62";
        # th llama box reads whatever iris sends it, so it only gets zoomies (deploys), bao (secrets), nd monitoring (logs)
        grants = [
          {
            src = [ "tag:llm" ];
            dst = [ "tag:zoomies" ];
            ip = [ "tcp:443" ];
          }
        ];
        tests = [
          {
            src = "tag:llm";
            accept = [
              "tag:bao:443"
              "tag:zoomies:443"
            ];
            deny = [
              "tag:bao:22"
              "tag:bao:8201"
              "tag:monitoring:22"
              "tag:monitoring:9100"
              "tag:monitoring:3000"
              "tag:monitoring:8427"
              "tag:idp:22"
              "tag:idp:443"
              "tag:media-services:443"
              "tag:pod4:3000"
              "100.94.133.98:22" # peer2peer
              "100.115.168.56:22" # psychoboost
              "100.122.142.89:22" # pawpatch
              "100.122.142.89:443" # pawpatch
              "100.93.234.52:22" # cert-authority
              "100.93.234.52:9100" # cert-authority
              "100.78.41.86:22" # ghostholding
              "100.91.104.17:22" # infohazard
            ];
          }
        ];
      };
    };

    # luks unlocks itself from th tpm2, so it can reboot for kernels on its own
    rv32ima.machine.hydraDeploy.allowReboot = true;

    hardware.amdgpu.initrd.enable = true;

    networking.domain = "home.t4t.net";
  };
}
