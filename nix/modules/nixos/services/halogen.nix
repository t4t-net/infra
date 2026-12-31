{
  config,
  lib,
  pkgs,
  ...
}:
let
  # closed source, so pin th digest nd not just th tag. tags on ghcr can move
  image = "ghcr.io/peonist-ai/halogen-flash-server:0.27.0@sha256:b67fcd841c17e2a478eb76b1baaeae462038b9cdfe24087d14164196f2713f87";
  weightsRepo = "peonist-ai/halogen-qwen3.8-flash-next";
  weightsRevision = "73854aea140ad33cd300912dc89f111f24c3eee8";
  stateDir = "/var/lib/halogen";
  modelDir = "${stateDir}/models";
  # names th file set, not just th revision: th old marker was touched when only mtp/vision/tokenizer
  # were fetched, nd would let podman start without v2 + ngram on disk
  fetchedMarker = "${modelDir}/.${weightsRevision}-v2";
  # halogen's own checkpoint: 62.1GiB pinned, 4.16bpw, carries its draft head nd lookup table beside
  # it. th UD-Q4_K_XL GGUF repacked into RAM is 78-80GiB nd costs ~25-28% decode (its K-quant dense
  # rows stay bigger), so v2 is both faster nd leaves ~16GiB more host ram
  checkpointFile = "qwen38-flash-next-v2.hgn";
  port = 8731;
in
{
  options.rv32ima.services.halogen = {
    enable = lib.mkEnableOption "Halogen LLM inference frontend";
    fetchRateLimit = lib.mkOption {
      type = lib.types.str;
      default = "25M";
      example = "50M";
      description = ''
        curl --limit-rate value for halogen-model-fetch. 25M is ~200 Mbit/s
        (112GiB takes about 75 min) nd leaves room on th gateway CPU for tunneled
        IPv6 (6rd/WG) nd everyone else's wifi. 0 = unlimited.
      '';
    };
  };

  config = lib.mkIf config.rv32ima.services.halogen.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/halogen;
        mode = "0755";
        owner = "root";
        group = "root";
      }
      # podman's image store. th rollback wiped it, so every boot re-pulled th whole image, nd
      # th first boot after this went wrong cuz dns wasnt up yet
      {
        path = /var/lib/containers;
        mode = "0700";
        owner = "root";
        group = "root";
      }
    ];

    # ~112GiB total: v2 checkpoint + its ngram lookup table + th 1.4GiB r2-ht4 draft head (0.20.7 on,
    # picked up beside th checkpoint; HALOGEN_MTP_HEAD is GGUF-only) + vision tower + tokenizer.
    # fetching them here keeps HALOGEN_DOWNLOAD unset, so th container makes no outbound connections.
    # by hand, like llama-model-fetch:
    #   systemctl start --no-block halogen-model-fetch
    systemd-nix =
      { systemd, ... }:
      {
        units."halogen-model-fetch.service" = {
          Unit = {
            Description = "fetch ${weightsRepo} v2 checkpoint, ngram table, draft head, vision tower nd tokenizer";
            After = [ "network-online.target" ];
            Wants = [ "network-online.target" ];
          };
          Service = {
            Type = "oneshot";
            TimeoutStartSec = "infinity";
            ExecStart = systemd.script {
              inherit pkgs;
              name = "halogen-model-fetch";
              # curl --limit-rate instead of hf download (hf has no rate cap): one file at a time,
              # resumable .part files, shaped 2 th house's connection. override with
              # rv32ima.services.halogen.fetchRateLimit
              runtimeInputs = [
                pkgs.curl
                pkgs.coreutils
                pkgs.gawk
              ];
              text = ''
                set -euo pipefail
                base="https://huggingface.co/${weightsRepo}/resolve/${weightsRevision}"
                files=(
                  ${checkpointFile}
                  qwen38-flash-next-ngram.hgn
                  qwen38-flash-next-drafter-r2-ht4.hgn
                  qwen38-flash-next-vision.hgn
                  tokenizer/chat_template.jinja
                  tokenizer/generation_config.json
                  tokenizer/merges.txt
                  tokenizer/tokenizer.json
                  tokenizer/tokenizer_config.json
                  tokenizer/vocab.json
                )
                for f in "''${files[@]}"; do
                  out="${modelDir}/$f"
                  part="$out.part"
                  mkdir -p "$(dirname "$out")"
                  if [ -e "$out" ]; then
                    continue
                  fi
                  size=$(curl -fsIL "$base/$f" | awk 'BEGIN{IGNORECASE=1} /^content-length:/ {n=$2} END{gsub("\r","",n); print n}')
                  if [ -n "$size" ] && [ -f "$part" ] && [ "$(stat -c%s "$part")" -ge "$size" ]; then
                    mv -f "$part" "$out"
                    continue
                  fi
                  echo "fetching $f (rate limit ${config.rv32ima.services.halogen.fetchRateLimit})"
                  curl --fail --location --silent --show-error \
                    --retry 5 --retry-delay 15 --retry-all-errors \
                    --continue-at - \
                    --limit-rate ${config.rv32ima.services.halogen.fetchRateLimit} \
                    --output "$part" "$base/$f"
                  mv -f "$part" "$out"
                done
                mkdir -p ${stateDir}/cache
                touch ${fetchedMarker}
              '';
            };
          };
        };
      };

    # iris's key (shared w llama-cpp) nd ellie's claude-halogen key. halogen takes them comma-separated
    # nd gives each key its own prompt cache, so a long claude code session cant evict iris's prefix
    rv32ima.secrets.templates."halogen/api-keys" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/llama-cpp" -}}{{ .Data.data.api_key }},{{ .Data.data.ellie_api_key }}{{- end -}}'';
      restartUnits = [ "podman-halogen.service" ];
    };

    virtualisation.oci-containers.containers.halogen = {
      inherit image;
      # it cant share th box w llama-cpp, so halogen is th one tht boots nd llama-cpp is a by-hand swap:
      #   systemctl start llama-cpp        (stops halogen)
      #   systemctl start podman-halogen   (stops llama-cpp)
      autoStart = true;
      cmd = [ "all" ];
      volumes = [
        "${modelDir}:/models:ro"
        "${stateDir}/cache:/cache"
        "${config.rv32ima.secrets.templates."halogen/api-keys".path}:/run/secrets/api-keys:ro"
      ];
      environment = {
        HALOGEN_CHECKPOINT = "/models/${checkpointFile}";
        HALOGEN_TOKENIZER = "/models/tokenizer";
        # images. `1` would look beside th checkpoint, which here already is th right place, but name
        # it anyway 2 b explicit. takes ~2GiB of RAM nd adds ~1-4s 2 a request carrying an image
        HALOGEN_VISION_TOWER = "/models/qwen38-flash-next-vision.hgn";
        HALOGEN_API_KEY_FILE = "/run/secrets/api-keys";
        HALOGEN_API_PORT = toString port;
        # turns survive a restart instead of re-reading th whole conversation
        HALOGEN_CACHE_DIR = "/cache";
        # a 2nd request gets its own slot instead of evicting th first one's context
        HALOGEN_KV_SLOTS = "2";
        # one full 262k conversation resident, or both slots at 131k. keeping this at 262144 (19.8GiB
        # device at default MAX_TOK) instead of default 524288 leaves ~7GiB more host page cache for
        # th 47.7GiB ngram table, which never fits in ram anyway
        HALOGEN_KV_POOL_POSITIONS = "262144";
        # th default 32768 now fits: v2 pins 62.1GiB vs th GGUF's 78-80GiB, so no more 16384 cap (which
        # was costing ~9% prefill). a request reserves prompt + max_tokens, so th working memory goes
        # 8.1 -> 12.6GiB, still under th ~122GiB box with host reserve
        HALOGEN_MAX_TOK = "32768";
        # th thinky experiment: request params r decorative on halogen (openai reasoning_effort gave
        # 118 vs 114 chars low-vs-high, nd anthropic thinking budget 0 still emitted a thinking block,
        # measured 2026-11-26), so this env var is th only knob. xhigh thinks thousands of tokens per
        # turn, nd claude code's background utility calls (haiku alias maps 2 qwen 2, ~45k of system
        # prompt + tool schemas each) pay th same tax every 30-60s: w one client connected th shared
        # 262k KV pool still hit 88%. medium keeps main turns thinky without taxin all th busywork
        HALOGEN_REASONING_EFFORT = "medium";
        # mlock th weights. unlocked, th kernel reclaims weight pages 4 lookup table rows nd th gpu
        # has 2 remap them: 1.9-3.1s of "GPU queues evicted" per request on th first bench
        HALOGEN_WEIGHTS_LOCK = "1";
      };
      extraOptions = [
        # host networking so th firewall still applies. podman's published ports get DNAT'd past
        # th INPUT chain, which would put th api on th lan. th unauthenticated engine port (8730)
        # binds 127.0.0.1 by default
        "--network=host"
        "--device=/dev/kfd"
        "--device=/dev/dri"
        "--ipc=host"
        "--ulimit=memlock=-1:-1"
        # th engine flushes th last turn 2 th disk cache on SIGTERM
        "--stop-timeout=60"
        # asks th engine 4 a PONG, a bare tcp connect stays green on a wedged gpu queue
        "--health-cmd=/usr/local/bin/halogen-healthcheck api"
        "--health-interval=10s"
        "--health-timeout=35s"
        "--health-retries=3"
        "--health-start-period=20m"
      ];
    };

    # compaction can still move mlocked pages, which costs th same remap as reclaiming them. only
    # mlocked pages care, nd llama-cpp doesnt mlock, so its fine 2 leave on wen llama-cpp is th one up
    boot.kernel.sysctl."vm.compact_unevictable_allowed" = 0;

    systemd.services.podman-halogen = {
      unitConfig.ConditionPathExists = fetchedMarker;
      conflicts = [ "llama-cpp.service" ];
      # podman pulls th image on first start
      serviceConfig.TimeoutStartSec = lib.mkForce "30min";
      # network-online comes up b4 magicdns answers, nd 3 instant retries used up th start limit.
      # 30s apart never hits it
      serviceConfig.RestartSec = "30s";
      after = [ "llama-cpp.service" ];
    };

    # both on at boot would just race 2 c who gets stopped
    systemd.services.llama-cpp.wantedBy = lib.mkForce [ ];

    # https://llm.tail09d5b.ts.net, so clients dont care which engine or port is behind it
    rv32ima.machine.tailscale.services.llm = {
      inherit port;
      targetUnit = "podman-halogen.service";
    };
  };
}
