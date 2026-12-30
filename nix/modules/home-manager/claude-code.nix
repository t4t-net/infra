{
  pkgs,
  config,
  lib,
  inputs,
  ...
}:
let
  lunaVmCfg = config.rv32ima.lunaVm;
in
{
  options.rv32ima.lunaVm = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install luna-vm, its *-vm wrappers, luna-gh, and claude-halogen.";
    };

    opRef = lib.mkOption {
      type = lib.types.str;
      default = "op://Employee/luna-sandbox-sa/credential";
      description = "1Password secret reference for OP_SERVICE_ACCOUNT_TOKEN inside luna-sandbox (empty to disable).";
    };
  };

  config = {
    home-manager.users."${config.system.primaryUser}" =
      { config, lib, ... }:
      let
        lunaVm = pkgs.rv32ima.luna-vm.override {
          defaultOpRef = lunaVmCfg.opRef;
        };
      voiceHooks = pkgs.rv32ima.luna-voice-hooks;
      icmBin = lib.getExe pkgs.rv32ima.icm;
      rexInbox = pkgs.rv32ima.rex-inbox;
      rexInboxBin = lib.getExe rexInbox;
      icmConfigPath =
        if pkgs.stdenv.isDarwin then
          "Library/Application Support/dev.icm.icm/config.toml"
        else
          ".config/icm/config.toml";
      icmConfig = (pkgs.formats.toml { }).generate "icm-config.toml" {
        embeddings.enabled = true;
        extraction.summarizer.provider = "auto";
      };
      icmClaudeEntry = {
        type = "stdio";
        command = icmBin;
        args = [ "serve" ];
      };
      icmAgyEntry = {
        command = icmBin;
        args = [ "serve" ];
        disabled = false;
      };
      pythonTomlkit = pkgs.python3.withPackages (ps: [ ps.tomlkit ]);
      # th hook events this module owns in ~/.claude/settings.json!! other events nd keys r left alone
      managedHooks = {
        UserPromptSubmit = [
          {
            hooks = [
              {
                type = "command";
                command = "${voiceHooks}/bin/luna-voice-reminder";
                timeout = 5;
              }
            ];
          }
        ];
        Stop = [
          {
            hooks = [
              {
                type = "command";
                command = "${voiceHooks}/bin/luna-voice-lint";
                # async: th lint lands w ellie's next prompt instead of making me resend a message she already has
                async = true;
              }
            ];
          }
          {
            hooks = [
              {
                type = "command";
                command = "${rexInboxBin} hook stop";
                timeout = 10;
              }
            ];
          }
        ];
      };
      agyVoiceHook = {
        PreInvocation = [
          {
            type = "command";
            command = "${voiceHooks}/bin/luna-voice-agy";
            timeout = 10;
          }
        ];
      };
    in
    {
      home.packages = [
        (pkgs.rv32ima.claude-code-sandboxed.override { inherit (pkgs.unstable) claude-code; })
        # openai's codex cli,, ~/.dotfiles/bin/codex runs it thru ai-sandbox on th work laptop
        pkgs.unstable.codex
        # google's antigravity tui agent (binary is `agy`),, only in unstable so far
        pkgs.unstable.antigravity-cli
        # shared local sqlite + onnx memory mcp server 4 claude code nd codex
        pkgs.rv32ima.icm
        # agent-native terminal workspace manager (local + remote luna-sandbox over ssh)
        pkgs.rv32ima.herdr
        # inter-agent messaging hub & inbox on top of Rex
        rexInbox
      ]
      ++ lib.optionals lunaVmCfg.enable [
        # luna's own github identity (th luna-t4t app), so her PRs need ellie's approval
        pkgs.rv32ima.luna-gh
        lunaVm
        (pkgs.writeShellScriptBin "claude-vm" ''exec ${lunaVm}/bin/luna-vm "$@"'')
        (pkgs.writeShellScriptBin "agy-vm" ''exec ${lunaVm}/bin/luna-vm --agy --dangerously-skip-permissions "$@"'')
        # in here th vm is th execution boundary
        (pkgs.writeShellScriptBin "codex-vm" ''exec ${lunaVm}/bin/luna-vm --codex -c approval_policy='"never"' -c sandbox_mode='"danger-full-access"' "$@"'')
        (pkgs.writeShellScriptBin "pi-vm" ''exec ${lunaVm}/bin/luna-vm --pi "$@"'')
        (pkgs.writeShellScriptBin "herdr-vm" ''exec ${lunaVm}/bin/luna-vm --herdr "$@"'')
        # claude code on halogen (svc:llm on experimental-skin) instead of anthropic. th key is ellie's own
        # (ellie_api_key in bao kv/experimental-skin.home.t4t.net/llama-cpp), so halogen gives it a prompt cache separate from iris's
        (pkgs.writeShellApplication {
          name = "claude-halogen";
          text = ''
            key_file="''${XDG_CONFIG_HOME:-$HOME/.config}/halogen/api-key"
            if [[ ! -r "$key_file" ]]; then
              echo "claude-halogen: no key at $key_file (ellie_api_key in bao kv/experimental-skin.home.t4t.net/llama-cpp)" >&2
              exit 1
            fi
            unset ANTHROPIC_API_KEY
            export ANTHROPIC_BASE_URL=https://llm.tail09d5b.ts.net
            ANTHROPIC_AUTH_TOKEN=$(<"$key_file")
            export ANTHROPIC_AUTH_TOKEN
            # claude code asks 4 its model's whole output limit, over halogen's 65536 cap
            export CLAUDE_CODE_MAX_OUTPUT_TOKENS=32000
            # halogen answers any name. a non-claude one makes claude code assume a 200k window (measured)
            # instead of opus's 1M, nd halogen caps a request at 262144
            model=qwen3.8-flash-next
            export ANTHROPIC_MODEL=$model
            export ANTHROPIC_DEFAULT_OPUS_MODEL=$model
            export ANTHROPIC_DEFAULT_SONNET_MODEL=$model
            export ANTHROPIC_DEFAULT_HAIKU_MODEL=$model
            exec claude "$@"
          '';
        })
      ];

      home.file.".claude" = {
        enable = true;
        recursive = true;
        source = config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/claude";
      };

      home.file.".codex/AGENTS.md".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/claude/CLAUDE.md";

      # agy custom agents (system-prompt level, avoids GEMINI.md's 24 KB rule cap)
      home.file.".gemini/config/agents".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/agents";

      # settings.json is gitignored runtime state (claude code rewrites it 4 /model, /effort etc), so th hooks
      # get merged in on every switch instead of living in it. a `--settings` flag on th wrapper wud miss th
      # sessions claude code spawns itself, cuz those exec th raw binary
      home.activation.claudeVoiceHooks = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        settings="${config.home.homeDirectory}/.claude/settings.json"
        current=$(cat "$settings" 2>/dev/null || echo '{}')
        merged=$(${pkgs.jq}/bin/jq --argjson managed ${lib.escapeShellArg (builtins.toJSON managedHooks)} \
          '.hooks = ((.hooks // {}) + $managed)' <<<"$current")
        run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$settings"
      '';

      # ~/.gemini/config/hooks.json also holds herdr's hook, so merge only our named "luna-voice" entry
      home.activation.agyVoiceHooks = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        agy_hooks="${config.home.homeDirectory}/.gemini/config/hooks.json"
        run mkdir -p "$(dirname "$agy_hooks")"
        current=$(cat "$agy_hooks" 2>/dev/null || echo '{}')
        [[ -s "$agy_hooks" ]] || current='{}'
        merged=$(${pkgs.jq}/bin/jq --argjson hook ${lib.escapeShellArg (builtins.toJSON agyVoiceHook)} \
          '. + { "luna-voice": $hook }' <<<"$current")
        run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$agy_hooks"
      '';

      home.file.${icmConfigPath}.source = icmConfig;
      # stable path 4 Rex init.lua: dofile(os.getenv("HOME") .. "/.config/rex/rex-inbox.lua")
      home.file.".config/rex/rex-inbox.lua".source = "${rexInbox}/share/rex-inbox/init.lua";

      # install rex-inbox skill (claude, codex, agy) nd codex Stop hook (claude Stop hook is in managedHooks above)
      home.activation.rexInboxSetup = lib.hm.dag.entryAfter [ "linkGeneration" "claudeVoiceHooks" ] ''
        run ${rexInboxBin} skill install >/dev/null 2>&1 || true
        run ${rexInboxBin} hooks install >/dev/null 2>&1 || true
        agy_skill="${config.home.homeDirectory}/.gemini/config/skills/rex-inbox/SKILL.md"
        run mkdir -p "$(dirname "$agy_skill")"
        run cp -f ${lib.escapeShellArg "${rexInbox}/share/rex-inbox/SKILL.md"} "$agy_skill"
      '';

      # ~/.claude.json, ~/.codex/config.toml, nd ~/.gemini/config/mcp_config.json r mutable runtime
      # state, so merge th icm mcp entry on switch instead of owning th whole files
      home.activation.icmMcpServers = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        claude_json="${config.home.homeDirectory}/.claude.json"
        current=$(cat "$claude_json" 2>/dev/null || echo '{}')
        merged=$(${pkgs.jq}/bin/jq --argjson icm ${lib.escapeShellArg (builtins.toJSON icmClaudeEntry)} \
          '.mcpServers = ((.mcpServers // {}) + { icm: $icm })' <<<"$current")
        run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$claude_json"

        agy_json="${config.home.homeDirectory}/.gemini/config/mcp_config.json"
        run mkdir -p "$(dirname "$agy_json")"
        agy_current=$(cat "$agy_json" 2>/dev/null || echo '{}')
        [[ -s "$agy_json" ]] || agy_current='{}'
        agy_merged=$(${pkgs.jq}/bin/jq --argjson icm ${lib.escapeShellArg (builtins.toJSON icmAgyEntry)} \
          '.mcpServers = ((.mcpServers // {}) + { icm: $icm })' <<<"$agy_current")
        run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$agy_merged" "$agy_json"

        codex_toml="${config.home.homeDirectory}/.codex/config.toml"
        run mkdir -p "$(dirname "$codex_toml")"
        run ${pythonTomlkit}/bin/python3 - "$codex_toml" ${lib.escapeShellArg icmBin} <<'PY'
import os, sys, tomlkit

path, icm_bin = sys.argv[1], sys.argv[2]
doc = tomlkit.parse(open(path).read()) if os.path.exists(path) else tomlkit.document()
servers = doc.setdefault("mcp_servers", tomlkit.table(is_super_table=True))
entry = tomlkit.table()
entry["command"] = icm_bin
entry["args"] = ["serve"]
servers["icm"] = entry
with open(path, "w") as f:
    f.write(tomlkit.dumps(doc))
PY
      '';
    };
  };
}
