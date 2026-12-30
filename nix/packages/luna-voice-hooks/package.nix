{
  writers,
  writeShellApplication,
  symlinkJoin,
}:
# voice hooks that keep luna sounding like luna in long tool-heavy sessions!!
# wired up in nix/modules/home-manager/claude-code.nix nd nix/packages/luna-vm.nix
let
  # claude code async Stop hook (also supports --lint FILE, --reminder, nd --agy)
  lint = writers.writePython3Bin "luna-voice-lint" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./luna_voice_lint.py);

  # claude code UserPromptSubmit hook: its stdout lands in context right next 2 where luna writes, every turn
  reminder = writeShellApplication {
    name = "luna-voice-reminder";
    text = ''
      exec ${lint}/bin/luna-voice-lint --reminder
    '';
  };

  # agy PreInvocation hook: injects per-turn reminder, lints prev turn's reply, nd re-nudges mid-turn on long streaks
  agy = writeShellApplication {
    name = "luna-voice-agy";
    text = ''
      exec ${lint}/bin/luna-voice-lint --agy "$@"
    '';
  };
in
symlinkJoin {
  name = "luna-voice-hooks";
  paths = [
    lint
    reminder
    agy
  ];
}
