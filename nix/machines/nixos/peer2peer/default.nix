{
  inputs,
  config,
  pkgs,
  self,
  ...
}:
{
  imports = [
    (self.lib.nixosModule "nixos/impermanence")
    (self.lib.nixosModule "nixos/home-manager")
    (self.lib.nixosModule "nixos/update-dotfiles")
    (self.lib.nixosModule "nixos/remote-builder")
    (self.lib.nixosModule "nixos/bootstrapper")
    (self.lib.nixosModule "nixos/machine-certificate")
    (self.lib.nixosModule "nixos/backup")
    (self.lib.nixosModule "nixos/services/soulseek")
    (self.lib.nixosModule "nixos/services/plex")
    (self.lib.nixosModule "nixos/services/qbittorrent")
    (self.lib.nixosModule "nixos/services/radarr")
    (self.lib.nixosModule "nixos/services/lidarr")
    (self.lib.nixosModule "nixos/services/beets")
    (self.lib.nixosModule "nixos/services/sonarr")
    (self.lib.nixosModule "nixos/services/prowlarr")
    (self.lib.nixosModule "nixos/services/overseerr")
    (self.lib.nixosModule "nixos/services/unpackerr")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/nzbget")
    (self.lib.nixosModule "nixos/services/copyparty")
    (self.lib.nixosModule "nixos/services/soularr")

    (self.lib.nixosModule "users/root")
    (self.lib.nixosModule "users/ellie")

    ./network.nix
    ./disk-config.nix
  ];

  config = {
    rv32ima.machine.impermanence.enable = true;
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/sbctl;
        mode = "0644";
        owner = "root";
        group = "root";
      }
    ];

    rv32ima.machine.bootstrapper.baseUrl = "http://peer2peer.sea.t4t.net:8787";
    rv32ima.machine.bootstrapper.source = "zoomies";
    rv32ima.machine.bootstrapper.clientInterface = "bond0";
    rv32ima.machine.bootstrapper.clientNetwork = "23.190.72.0/24";

    boot.loader.limine.enable = true;
    boot.loader.limine.secureBoot.enable = true;
    boot.loader.limine.efiInstallAsRemovable = true;

    boot.initrd.availableKernelModules = [
      "ahci"
      "xhci_pci"
      "megaraid_sas"
      "usbhid"
      "usb_storage"
      "sd_mod"
      "sr_mod"
    ];
    boot.initrd.kernelModules = [ ];
    boot.kernelModules = [ "kvm-intel" ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "a41ae525";

    rv32ima.machine.tailscale.enable = true;

    # luks w/o tpm2 or initrd ssh yet, so a reboot hangs at the password prompt. it still
    # switches on its own and logs "reboot pending", reboot it by hand for now
    rv32ima.machine.hydraDeploy = {
      enable = true;
      source = "zoomies";
    };

    services.prometheus.exporters.node.enable = true;

    services.openssh.enable = true;
    services.openssh.openFirewall = false;

    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    networking.useNetworkd = true;
    networking.firewall.allowedTCPPorts = [ ];
    networking.firewall.logRefusedConnections = false;

    rv32ima.machine.backup = {
      enable = true;
      secretsFile = ./secrets/restic.yaml;
      metrics.directory = "media";
      directories."media".path = "/media";
      persist.enable = true;
    };

    sops.secrets."services/msmtp/password" = {
      sopsFile = ./secrets/msmtp.yaml;
      mode = "0444";
    };

    services.mail.sendmailSetuidWrapper.enable = true;

    programs.msmtp = {
      enable = true;
      setSendmail = true;
      defaults = {
        aliases = "/etc/aliases";
        port = 587;
        auth = "plain";
        tls = "on";
        tls_starttls = "on";
      };
      accounts.default = {
        host = "smtp.fastmail.com";
        passwordeval = "cat ${config.sops.secrets."services/msmtp/password".path}";
        from = "admin@t4t.net";
        user = "me@ellie.fm";
      };
    };

    environment.etc.aliases.text = ''
      root: admin@t4t.net
    '';

    services.zfs.autoScrub.enable = true;
    services.zfs.autoScrub.interval = "weekly";

    networking.domain = "sea.t4t.net";
    system.primaryUser = "ellie";

    home-manager.users.ellie =
      { config, lib, ... }:
      {
        home.packages = [
          pkgs.unstable.antigravity-cli
          pkgs.ffmpeg
        ];

        # agy custom agents (system-prompt level, avoids GEMINI.md's 24 KB rule cap)
        home.file.".gemini/config/agents".source =
          config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/agents";

        # _EXEBOX (agy's terminal sandbox) bind-mounts /usr nd /nix/store, not /run/current-system/sw/bin
        # or ~/.nix-profile/bin, so default it off on nixos while leaving ellie's other settings alone
        home.activation.agyNixOsSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
          settings="${config.home.homeDirectory}/.gemini/antigravity-cli/settings.json"
          run mkdir -p "$(dirname "$settings")"
          current=$([ -s "$settings" ] && cat "$settings" || echo '{}')
          merged=$(${pkgs.jq}/bin/jq 'if has("enableTerminalSandbox") then . else .enableTerminalSandbox = false end' <<<"$current")
          run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$settings"
        '';
      };
  };
}
