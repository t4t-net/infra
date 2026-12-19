{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.machine.audioProduction;
  primaryUser = config.system.primaryUser;
  # Link REAPER directly against PipeWire's JACK library so JACK works natively
  # under PipeWire without needing a `pw-jack` wrapper.
  reaperPipewire = pkgs.reaper.override {
    jackLibrary = pkgs.pipewire.jack;
  };
in
{
  options.rv32ima.machine.audioProduction = {
    enable = lib.mkEnableOption "REAPER + yabridge audio production";
  };

  config = lib.mkIf cfg.enable {
    security.rtkit.enable = true;

    services.pulseaudio.enable = false;
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
      jack.enable = true;
      extraConfig.pipewire."92-low-latency" = {
        "context.properties" = {
          "default.clock.rate" = 48000;
          "default.clock.allowed-rates" = [
            44100
            48000
            88200
            96000
          ];
          "default.clock.quantum" = 256;
          "default.clock.min-quantum" = 64;
          "default.clock.max-quantum" = 2048;
        };
      };
    };

    users.users.${primaryUser}.extraGroups = [ "audio" ];

    security.pam.loginLimits = [
      {
        domain = "@audio";
        item = "memlock";
        type = "-";
        value = "unlimited";
      }
      {
        domain = "@audio";
        item = "rtprio";
        type = "-";
        value = "95";
      }
      {
        domain = "@audio";
        item = "nice";
        type = "-";
        value = "-19";
      }
    ];

    # Matches nixpkgs's yabridge + yabridgectl (both pin wineWow64Packages.yabridge = Wine 9.21
    # and patch NIX_PROFILES lookup for libyabridge so no hardcoded store path is needed).
    environment.systemPackages = [
      reaperPipewire
      pkgs.yabridge
      pkgs.yabridgectl
      pkgs.wineWow64Packages.yabridge
      pkgs.winetricks
      pkgs.xvfb-run
      # Native open-source synths & FX
      pkgs.vital
      pkgs.surge-xt
      pkgs.lsp-plugins
      pkgs.dragonfly-reverb
      pkgs.chow-tape-model
      # CLI audio tooling
      pkgs.ffmpeg
      pkgs.sox
      pkgs.rubberband
    ];

    environment.sessionVariables = {
      VST_PATH = "$HOME/.vst:$HOME/.vst/yabridge:/run/current-system/sw/lib/vst:/etc/profiles/per-user/${primaryUser}/lib/vst";
      VST3_PATH = "$HOME/.vst3:$HOME/.vst3/yabridge:/run/current-system/sw/lib/vst3:/etc/profiles/per-user/${primaryUser}/lib/vst3";
      LV2_PATH = "$HOME/.lv2:/run/current-system/sw/lib/lv2:/etc/profiles/per-user/${primaryUser}/lib/lv2";
      CLAP_PATH = "$HOME/.clap:/run/current-system/sw/lib/clap:/etc/profiles/per-user/${primaryUser}/lib/clap";
    };
  };
}
