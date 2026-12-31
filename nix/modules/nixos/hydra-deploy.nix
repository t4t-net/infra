{
  config,
  lib,
  pkgs,
  ...
}:

# pull-based deploys: every few minutes, ask hydra for the latest successful build of this machine's
# toplevel and switch to it. no eval and no git on the box (comin did both, and jj pushes wedged its
# clone), and no ssh session that dies when the switch restarts tailscale.
let
  cfg = config.rv32ima.machine.hydraDeploy;
  hostName = config.networking.hostName;
  discordSecret = "hydra-deploy/discord-webhook";
  discordWebhookPath = config.rv32ima.secrets.templates.${discordSecret}.path;
  # node_exporter's textfile collector serves wat th agent writes here, so `zoomies status` reads
  # :9100/metrics instead of ssh'ing in as root every few seconds
  textfileDir = "/var/lib/prometheus-node-exporter-text-files";

  # everything tht differs between th 2 sources goes thru these.
  # zoomies' run ids nd hydra's build ids r different number spaces, so each source gets its own
  # ID_STATE file in th script. th last-applied *path* alone wasnt enough: wen cert-authority moved
  # 2 zoomies on 2026-11-25, zoomies still served an older system (one w source = hydra), so th 2
  # agents kept deploying each other's build back nd forth
  zoomies = cfg.source == "zoomies";
  build = if zoomies then "zoomies run" else "hydra build";
  sourcesBuild = if zoomies then "zoomies run" else "hydra's build";
  urlVar = if zoomies then "ZOOMIES_URL" else "HYDRA_URL";
  buildUrl = if zoomies then "$ZOOMIES_URL/runs/$build_id/" else "$HYDRA_URL/build/$build_id";
  fetchBuild =
    if zoomies then
      # a job tht failed in a later run keeps its old file, so this is always th newest good build
      ''
        build=$(curl -sfL --max-time 30 "''${proxy_args[@]}" "$ZOOMIES_URL/latest/$JOB.json")
        build_id=$(jq -r '.run' <<<"$build")
        path=$(jq -r '.path // empty' <<<"$build")''
    else
      ''
        # latest and not latest-finished: latest-finished only looks at evals where *every* build is
        # done, so we'd sit waiting on some installer or disk image nobody deploys
        build=$(curl -sfL --max-time 30 "''${proxy_args[@]}" -H 'Accept: application/json' "$HYDRA_URL/job/$JOB/latest")
        build_id=$(jq -r '.id' <<<"$build")
        path=$(jq -r 'select(.finished == 1 and .buildstatus == 0) | .buildoutputs.out.path // empty' <<<"$build")'';

  deployScript = pkgs.writeShellApplication {
    name = "hydra-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      config.nix.package
      config.systemd.package
    ];
    text = ''
      ${urlVar}=${lib.escapeShellArg (if zoomies then cfg.zoomiesUrl else cfg.hydraUrl)}
      HYDRA_PROXY=${lib.escapeShellArg (if cfg.proxy == null then "" else cfg.proxy)}
      JOB=${lib.escapeShellArg (if zoomies then cfg.job else "${cfg.project}/${cfg.jobset}/${cfg.job}")}
      HOST=${lib.escapeShellArg hostName}
      ALLOW_REBOOT=${lib.boolToString cfg.allowReboot}
      WINDOW_LOWER=${lib.escapeShellArg cfg.rebootWindow.lower}
      WINDOW_UPPER=${lib.escapeShellArg cfg.rebootWindow.upper}
      DISCORD_WEBHOOK_FILE=${lib.escapeShellArg (lib.optionalString cfg.discord.enable discordWebhookPath)}
      # the last path *we* switched to, so a manual colmena apply sticks until hydra has something
      # newer instead of getting reverted on the next tick (or after a reboot). a gc root and not a
      # file in /var/lib, since impermanence wipes that but /nix always survives
      STATE=/nix/var/nix/gcroots/hydra-deploy-last-applied
      # th newest ${cfg.source} id we've seen. only a strictly newer one can deploy, so a source tht's
      # behind (or 2 sources disagreeing during a move) cant drag th box back 2 an older build
      ID_STATE=/nix/var/nix/hydra-deploy-last-${cfg.source}-id
      METRICS=${textfileDir}/hydra-deploy.prom

      # only ${cfg.source} goes through the proxy. the cache is public and nix-daemon fetches it, not us
      proxy_args=()
      if [[ -n $HYDRA_PROXY ]]; then
        proxy_args=(--proxy "$HYDRA_PROXY")
      fi

      # a failed ping is never a failed deploy. retries on everything since right after a switch
      # tailscale or the network might still be coming back up
      discord() {
        [[ -n $DISCORD_WEBHOOK_FILE ]] || return 1
        curl -sf --max-time 10 --retry 5 --retry-all-errors --retry-delay 3 \
          -H 'Content-Type: application/json' \
          -d "$(jq -n --arg msg "$1" '{content: $msg}')" \
          "$(<"$DISCORD_WEBHOOK_FILE")" >/dev/null
      }

      nixos_release() {
        if [[ -r $1/nixos-version ]]; then
          cut -d. -f1,2 "$1/nixos-version"
        fi
      }

      # wat this tick ended up as, 4 node_exporter. tmp + mv so it never serves half a file.
      # never fails th tick: metrics r nice 2 have, deploys r th job
      write_metrics() {
        local ok=$1 switching=$2 reboot=0 f staged booted_rel staged_rel
        staged=$(readlink -f /nix/var/nix/profiles/system 2>/dev/null || readlink -f /run/current-system)
        for f in kernel initrd kernel-modules; do
          if [[ $(readlink -f "/run/booted-system/$f") != $(readlink -f "$staged/$f") ]]; then
            reboot=1
          fi
        done
        booted_rel=$(nixos_release /run/booted-system)
        staged_rel=$(nixos_release "$staged")
        if [[ -n $booted_rel && -n $staged_rel && $booted_rel != "$staged_rel" ]]; then
          reboot=1
        fi
        {
          echo "# HELP hydra_deploy_info th system this box runs nd th last one th agent applied."
          echo "# TYPE hydra_deploy_info gauge"
          echo "hydra_deploy_info{source=\"${cfg.source}\",current=\"$(readlink -f /run/current-system)\",applied=\"$(readlink "$STATE" || true)\"} 1"
          echo "# TYPE hydra_deploy_last_tick_success gauge"
          echo "hydra_deploy_last_tick_success $ok"
          echo "# TYPE hydra_deploy_last_tick_timestamp_seconds gauge"
          echo "hydra_deploy_last_tick_timestamp_seconds $(date +%s)"
          echo "# TYPE hydra_deploy_last_id gauge"
          echo "hydra_deploy_last_id $(cat "$ID_STATE" 2>/dev/null || echo NaN)"
          echo "# TYPE hydra_deploy_reboot_pending gauge"
          echo "hydra_deploy_reboot_pending $reboot"
          echo "# TYPE hydra_deploy_switching gauge"
          echo "hydra_deploy_switching $switching"
        } >"$METRICS.tmp" && mv "$METRICS.tmp" "$METRICS" || echo "couldn't write $METRICS" >&2
      }
      # shellcheck disable=SC2154 # rc is set inside th trap
      trap 'rc=$?; write_metrics "$((rc == 0))" 0; exit "$rc"' EXIT

      ${fetchBuild}

      # don't trust hydra to hand us the right job: a typo'd job name switching pawpatch to
      # psychoboost's system would be a very bad day
      if [[ ! $path =~ ^/nix/store/[0-9a-z]{32}-nixos-system-"$HOST"-[A-Za-z0-9._+-]+$ ]]; then
        echo "${build} $build_id gave '$path', which isn't a system for $HOST, refusing" >&2
        exit 1
      fi

      current=$(readlink -f /run/current-system)
      last=$(readlink "$STATE" || true)

      # first run on this box: adopt whatever hydra has instead of deploying it. we got here via
      # colmena, so current-system is what someone meant to run, and hydra may well be older (or not
      # have this module at all yet). from here on only builds newer than this one get deployed
      if [[ -z $last ]]; then
        echo "first run, adopting ${build} $build_id as already applied: $path"
        nix-store --realise "$path" >/dev/null
        ln -sfn "$path" "$STATE"
        last=$path
      fi

      if [[ ! $build_id =~ ^[0-9]+$ ]]; then
        echo "${build} id '$build_id' isn't a number, refusing" >&2
        exit 1
      fi
      last_id=$(cat "$ID_STATE" 2>/dev/null || true)
      # first tick on this source (a new box, or one that just moved here): whatever it has is th
      # baseline, not something 2 deploy. it might b older than wat we run
      if [[ ! $last_id =~ ^[0-9]+$ ]]; then
        echo "first tick on ${cfg.source}, ${build} $build_id is th baseline: $path"
        echo "$build_id" >"$ID_STATE"
        last_id=$build_id
      fi

      if [[ $path == "$current" ]]; then
        ln -sfn "$path" "$STATE"
        if ((build_id > last_id)); then echo "$build_id" >"$ID_STATE"; fi
      elif ((build_id <= last_id)); then
        echo "running $current, ${build} $build_id isn't newer than $last_id, leaving it alone"
      elif [[ $path == "$last" ]]; then
        echo "running $current, which isn't ${sourcesBuild} $build_id, but we already applied that one. leaving it alone"
      else
        echo "deploying ${build} $build_id: $path"
        # signatures are still checked here, so hydra can only point us at things cache.t4t.net signed
        nix-store --realise "$path" >/dev/null
        # switching to a system without us in it uninstalls us, and then only colmena can fix it.
        # turning this off is a manual job anyway
        if [[ ! -e $path/etc/systemd/system/hydra-deploy.timer ]]; then
          echo "${build} $build_id doesn't have hydra-deploy in it, refusing to deploy it" >&2
          exit 1
        fi
        nix-env --profile /nix/var/nix/profiles/system --set "$path"
        # written before the switch so a switch that keeps failing doesn't get retried (and restart
        # half the box) every tick. the unit going failed is the signal
        ln -sfn "$path" "$STATE"
        echo "$build_id" >"$ID_STATE"

        # the bit after nixos-system-$HOST-, like 25.11.20261020.abcdef0
        version=''${path#/nix/store/*-nixos-system-"$HOST"-}
        build_link="[$build_id](<${buildUrl}>)"

        current_release=$(nixos_release /run/current-system)
        target_release=$(nixos_release "$path")
        # major NixOS release bumps (e.g. 26.05 -> 26.11) cross glibc/systemd/zfs ABI boundaries;
        # stage them for the next reboot with `boot` instead of hot-switching live.
        switch_action=switch
        if [[ -n $current_release && -n $target_release && $current_release != "$target_release" ]]; then
          switch_action=boot
          echo "NixOS release change ($current_release -> $target_release), using switch-to-configuration boot"
        fi

        write_metrics 1 1
        # a transient unit, so the switch has its own lifetime that switch-to-configuration can't
        # stop out from under itself. a fixed name doubles as a lock
        if systemd-run --unit=hydra-deploy-switch --collect --wait --quiet --service-type=exec \
          -E LOCALE_ARCHIVE -E NIXOS_INSTALL_BOOTLOADER= \
          "$path/bin/switch-to-configuration" "$switch_action"; then
          if [[ $switch_action == boot ]]; then
            discord "**$HOST** staged ${build} $build_link ($version) for next reboot (NixOS $current_release -> $target_release)" ||
              echo "couldn't ping discord about the staged boot" >&2
          else
            discord "**$HOST** switched to ${build} $build_link ($version)" ||
              echo "couldn't ping discord about the switch" >&2
          fi
        else
          discord "**$HOST** failed to $switch_action to ${build} $build_link ($version), check \`journalctl -u hydra-deploy-switch\`" ||
            echo "couldn't ping discord about the failed switch" >&2
          exit 1
        fi
      fi

      # checked every tick, not just after a deploy, so a kernel or release bump that landed outside
      # the window gets its reboot in the next one. compare against the system profile (not just
      # /run/current-system) so `switch-to-configuration boot` triggers reboot tracking too.
      staged=$(readlink -f /nix/var/nix/profiles/system 2>/dev/null || readlink -f /run/current-system)
      booted_release=$(nixos_release /run/booted-system)
      staged_release=$(nixos_release "$staged")
      needs_reboot=false
      for f in kernel initrd kernel-modules; do
        if [[ $(readlink -f "/run/booted-system/$f") != $(readlink -f "$staged/$f") ]]; then
          needs_reboot=true
        fi
      done
      if [[ -n $booted_release && -n $staged_release && $booted_release != "$staged_release" ]]; then
        needs_reboot=true
      fi

      if [[ $needs_reboot == true ]]; then
        now=$(date +%H:%M)
        in_window=false
        if [[ $WINDOW_LOWER < "$WINDOW_UPPER" ]]; then
          if [[ ! $now < "$WINDOW_LOWER" && $now < "$WINDOW_UPPER" ]]; then
            in_window=true
          fi
        # window wraps past midnight, like 23:00-01:00
        elif [[ ! $now < "$WINDOW_LOWER" || $now < "$WINDOW_UPPER" ]]; then
          in_window=true
        fi

        # once per pending kernel/release, not once per tick. /run is a tmpfs, so the reboot itself
        # clears this, and a second bump before then pings again
        pending=$({ readlink -f "$staged"/{kernel,initrd,kernel-modules}; echo "$staged_release"; } | sha256sum | cut -d' ' -f1)
        notified=/run/hydra-deploy/reboot-notified
        if [[ -n $DISCORD_WEBHOOK_FILE && $(cat "$notified" 2>/dev/null || true) != "$pending" ]]; then
          booted_kernel=$(basename "$(dirname "$(readlink -f /run/booted-system/kernel)")")
          new_kernel=$(basename "$(dirname "$(readlink -f "$staged/kernel")")")
          if [[ $ALLOW_REBOOT == true ]]; then
            plan="rebooting itself between $WINDOW_LOWER and $WINDOW_UPPER"
          else
            plan="won't reboot itself, someone has to do it by hand"
          fi
          if [[ -n $booted_release && -n $staged_release && $booted_release != "$staged_release" ]]; then
            what="staged NixOS $staged_release (booted $booted_release, kernel ''${new_kernel#*-})"
          elif [[ $booted_kernel == "$new_kernel" ]]; then
            what="same kernel (''${new_kernel#*-}), but a new initrd or kernel modules"
          else
            what="booted ''${booted_kernel#*-}, now has ''${new_kernel#*-}"
          fi
          # a failed ping just gets retried next tick
          if discord "**$HOST** needs a reboot: $what. $plan"; then
            echo "$pending" >"$notified"
          else
            echo "couldn't ping discord about the pending reboot, trying again next tick" >&2
          fi
        fi

        if [[ $ALLOW_REBOOT == true && $in_window == true ]]; then
          echo "reboot required (kernel or NixOS release changed since boot), rebooting"
          systemctl reboot
        else
          echo "reboot required (kernel or NixOS release changed since boot), pending (allowReboot=$ALLOW_REBOOT, window $WINDOW_LOWER-$WINDOW_UPPER)"
        fi
      fi
    '';
  };
in
{
  options.rv32ima.machine.hydraDeploy = {
    enable = lib.mkEnableOption "pulling this machine's system from hydra and switching to it";

    source = lib.mkOption {
      type = lib.types.enum [
        "hydra"
        "zoomies"
      ];
      default = "hydra";
      description = "Where to get this machine's latest system from. zoomies replaces hydra, boxes move over one at a time.";
    };

    hydraUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hydra.tail09d5b.ts.net";
    };

    zoomiesUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://zoomies.tail09d5b.ts.net";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "http://localhost:1055";
      description = "HTTP proxy for reaching hydra or zoomies, for boxes where tailscale runs in userspace mode and the tailnet isn't routable.";
    };

    project = lib.mkOption {
      type = lib.types.str;
      default = "infra";
    };

    jobset = lib.mkOption {
      type = lib.types.str;
      default = "main";
    };

    job = lib.mkOption {
      type = lib.types.str;
      default = "nixos.${hostName}";
      defaultText = lib.literalExpression ''"nixos.''${config.networking.hostName}"'';
    };

    interval = lib.mkOption {
      type = lib.types.str;
      # zoomies only hands out a static json file, so asking it often is ~free. hydra runs perl nd
      # postgres 4 every request, so it keeps th old pace
      default = if cfg.source == "zoomies" then "30s" else "2min";
      defaultText = lib.literalExpression ''if source == "zoomies" then "30s" else "2min"'';
      description = "How often to ask for a new build (systemd time span).";
    };

    allowReboot = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Reboot inside rebootWindow when the kernel, initrd or kernel modules changed since boot.";
    };

    discord.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Ping discord after every switch, and once when a reboot is pending.";
    };

    discord.secretPath = lib.mkOption {
      type = lib.types.str;
      default = "kv/data/shared/hydra-deploy";
      description = "OpenBao KV v2 data path holding the webhook under `discord_webhook`.";
    };

    rebootWindow = {
      lower = lib.mkOption {
        type = lib.types.strMatching "[[:digit:]]{2}:[[:digit:]]{2}";
        default = "03:00";
      };
      upper = lib.mkOption {
        type = lib.types.strMatching "[[:digit:]]{2}:[[:digit:]]{2}";
        default = "05:00";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.secrets.templates.${discordSecret} = lib.mkIf cfg.discord.enable {
      contents = ''{{- with secret "${cfg.discord.secretPath}" -}}{{ .Data.data.discord_webhook }}{{- end -}}'';
    };

    systemd-nix.units = {
      "hydra-deploy.service" = {
        Unit = {
          Description = "deploy this machine's latest ${build}";
          Wants = [ "network-online.target" ];
          After = [ "network-online.target" ];
          X-StopOnRemoval = false;
        };
        Service = {
          Type = "oneshot";
          # the switch would otherwise restart (i.e. kill) the thing doing the switching
          X-RestartIfChanged = false;
          ExecStart = lib.getExe deployScript;
          # holds the reboot-notified marker; kept between ticks, gone after a reboot
          RuntimeDirectory = "hydra-deploy";
          RuntimeDirectoryPreserve = true;
        };
      };

      "hydra-deploy.timer" = {
        Unit.Description = "Periodic fleet deploy check";
        Timer = {
          OnBootSec = "2min";
          OnUnitInactiveSec = cfg.interval;
        };
        Install.WantedBy = [ "timers.target" ];
      };
    };
  };
}
