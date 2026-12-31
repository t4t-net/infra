{
  config,
  lib,
  pkgs,
  ...
}:
{
  options.rv32ima.services.grafana.enable = lib.mkEnableOption "Grafana dashboards and alerting UI";

  config = lib.mkIf config.rv32ima.services.grafana.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/grafana;
        mode = "0770";
        owner = "grafana";
        group = "grafana";
      }
      {
        path = /var/lib/postgresql;
        mode = "0770";
        owner = "postgres";
        group = "postgres";
      }
    ];

    rv32ima.secrets.templates."grafana/client_secret" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/grafana" -}}{{ .Data.data.client_secret }}{{- end -}}'';
      owner = config.users.users.grafana.name;
      group = config.users.users.grafana.group;
      restartUnits = [ "grafana.service" ];
    };

    rv32ima.secrets.templates."grafana/secret_key" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/grafana" -}}{{ .Data.data.secret_key }}{{- end -}}'';
      owner = config.users.users.grafana.name;
      group = config.users.users.grafana.group;
      restartUnits = [ "grafana.service" ];
    };

    services.grafana.enable = true;
    services.grafana.package = pkgs.unstable.grafana;
    # Grafana 13.4 split prometheus out of bundled core plugins into preinstalled plugins,
    # and setting declarativePlugins sets preinstall_disabled = true, so declare both from unstable.
    services.grafana.declarativePlugins = with pkgs.unstable.grafanaPlugins; [
      prometheus
      victoriametrics-logs-datasource
    ];
    services.grafana.settings = {
      server = {
        root_url = "https://grafana.tail09d5b.ts.net";
        domain = "grafana.tail09d5b.ts.net";
        enforce_domain = true;
        enable_gzip = true;
      };

      security = {
        secret_key = "$__file{${config.rv32ima.secrets.templates."grafana/secret_key".path}}";
        cookie_secure = true;
      };

      "auth.basic".enabled = false;
      auth.disable_login_form = true;
      "auth.generic_oauth" = {
        enabled = true;
        # safe with role_attribute_strict = true below: non-me@ellie.fm logins are rejected
        # before signup, while allowing me@ellie.fm to bootstrap on a fresh grafana DB
        allow_sign_up = true;
        auto_login = true;
        client_id = "dd4efe4bf9d92db1e95231ae158d4adc";
        client_secret = "$__file{${config.rv32ima.secrets.templates."grafana/client_secret".path}}";
        scopes = "openid profile email";
        allow_assign_grafana_admin = true;
        auth_url = "https://tsidp.tail09d5b.ts.net/authorize";
        token_url = "https://tsidp.tail09d5b.ts.net/token";
        api_url = "https://tsidp.tail09d5b.ts.net/userinfo";
        login_attribute_path = "email";
        # tsidp doesn't provide a role claim; map only me@ellie.fm to GrafanaAdmin
        role_attribute_path = "email == 'me@ellie.fm' && 'GrafanaAdmin'";
        role_attribute_strict = true;
      };

      database = {
        type = "postgres";
        name = "grafana";
        host = "/run/postgresql";
        user = "grafana";
      };
    };

    services.grafana.provision.datasources.settings.datasources = [
      {
        name = "Victoria Metrics";
        uid = "victoriametrics";
        type = "prometheus";
        isDefault = true;
        url = "http://127.0.0.1:8428";
        jsonData.manageAlerts = true;
      }
      {
        name = "VictoriaLogs";
        uid = "victorialogs";
        type = "victoriametrics-logs-datasource";
        access = "proxy";
        url = "http://127.0.0.1:9428";
      }
      {
        name = "Alertmanager";
        uid = "alertmanager";
        type = "alertmanager";
        url = "http://127.0.0.1:9093";
        jsonData.implementation = "prometheus";
      }
    ];

    services.grafana.provision.dashboards.settings.providers = [
      {
        name = "t4t-net";
        folder = "t4t.net";
        type = "file";
        disableDeletion = true;
        updateIntervalSeconds = 30;
        allowUiUpdates = false;
        options.path = ./dashboards;
      }
    ];

    rv32ima.machine.tailscale.services.grafana = {
      port = 3000;
    };

    services.postgresql.enable = true;
    services.postgresql.ensureDatabases = [ "grafana" ];
    services.postgresql.ensureUsers = [
      {
        name = "grafana";
        ensureDBOwnership = true;
      }
    ];
  };
}
