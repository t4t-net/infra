{
  config,
  lib,
  pkgs,
  ...
}:
let
  repo = "unsloth/Qwen3.8-Flash-Next-GGUF";
  revision = "766911a6b7369840a91dbcd95f9f997acaab6cd6";
  quant = "UD-Q4_K_XL";
  modelDir = "/var/lib/llama-models";
  fetchedMarker = "${modelDir}/.${revision}-${quant}";
in
{
  options.rv32ima.services.llamaCpp.enable = lib.mkEnableOption "llama.cpp LLM server";

  config = lib.mkIf config.rv32ima.services.llamaCpp.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/llama-models;
        mode = "0755";
        owner = "root";
        group = "root";
      }
    ];

    # ~111GB, so this only runs when started by hand. if it hung off llama-cpp, a deploy
    # would sit waiting on th download:
    #   systemctl start --no-block llama-model-fetch
    systemd-nix =
      { systemd, ... }:
      {
        units."llama-model-fetch.service" = {
          Unit = {
            Description = "fetch ${repo} ${quant}";
            After = [ "network-online.target" ];
            Wants = [ "network-online.target" ];
            OnSuccess = [ "llama-cpp.service" ];
          };
          Service = {
            Type = "oneshot";
            TimeoutStartSec = "infinity";
            ExecStart = systemd.script {
              inherit pkgs;
              name = "llama-model-fetch";
              runtimeInputs = [ pkgs.python3Packages.huggingface-hub ];
              text = ''
                hf download ${repo} \
                  --revision ${revision} \
                  --include "${quant}/*" \
                  --local-dir ${modelDir}
                touch ${fetchedMarker}
              '';
            };
          };
        };

        dropIns."llama-cpp.service".t4t = {
          Unit.ConditionPathExists = fetchedMarker;
          Service = {
            # DynamicUser cant read root-owned secret files, so systemd hands it over
            LoadCredential = "api-key:${config.rv32ima.secrets.templates."llama-cpp/api-key".path}";
            # th mesa shader cache needs somewhere writable, HOME doesnt exist w DynamicUser
            Environment.XDG_CACHE_HOME = "/var/cache/llama-cpp";
          };
        };
      };

    rv32ima.secrets.templates."llama-cpp/api-key" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/llama-cpp" -}}{{ .Data.data.api_key }}{{- end -}}'';
      restartUnits = [ "llama-cpp.service" ];
    };

    services.llama-cpp = {
      enable = true;
      package = pkgs.unstable.llama-cpp-vulkan;
      settings = {
        # loopback only; tailscale serve (svc:llm) proxies https://llm.tail09d5b.ts.net -> 127.0.0.1:8080
        host = "127.0.0.1";
        port = 8080;
        model = "${modelDir}/${quant}/Qwen3.8-Flash-Next-${quant}-00001-of-00004.gguf";
        api-key-file = "/run/credentials/llama-cpp.service/api-key";
        alias = "qwen3.8-flash-next";
        gpu-layers = 999;
        # auto-fit is reported 2 crash on strix halo w models this big
        fit = "off";
        # auto load mode keeps th ~28GiB n-gram table in ram. reading it off th ssd on demand needs
        # mmap, nd frees th memory th kv cache needs 2 reach th model's native context
        load-mode = "mmap";
        lazy-mode = "on";
        ctx-size = 262144;
        parallel = 1;
        temp = 1.0;
        top-p = 0.95;
        top-k = 20;
        min-p = 0.0;
        # higher efforts spend so long thinking at 23 tok/s that replies come back empty;
        # single-quoted because 26.11's llama-cpp module joins settings into ExecStart without systemd escaping
        chat-template-kwargs = "'{\"reasoning_effort\":\"low\"}'";
      };
    };
  };
}
