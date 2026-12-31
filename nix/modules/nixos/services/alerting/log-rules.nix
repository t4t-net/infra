# SIEM / audit log alerting rules evaluated by vmalert-logs every 1m against VictoriaLogs.
# severity="page" -> Better Stack + Discord; severity="warn" -> Discord only.
{
  groups = [
    {
      name = "openbao-audit";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          alert = "OpenBaoRootTokenUsed";
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" _HOSTNAME:"secrets" _msg:"{" | unpack_json | filter type:"response" auth.policies:"root" | stats by (request.path, request.operation, request.remote_address) count() as hits | filter hits:>0'';
          labels = {
            severity = "page";
            site = "sfo";
          };
          annotations = {
            summary = "OpenBao root token used on {{ index .Labels \"request.path\" }}";
            description = "Root token performed {{ index .Labels \"request.operation\" }} on {{ index .Labels \"request.path\" }} from {{ index .Labels \"request.remote_address\" }} ({{ $value }} hits in 5m).";
          };
        }
        {
          alert = "OpenBaoPermissionDeniedSpike";
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" _HOSTNAME:"secrets" _msg:"{" | unpack_json | filter type:"response" error:"permission denied" | stats by (request.remote_address, request.path, auth.display_name) count() as denied | filter denied:>=5'';
          labels = {
            severity = "warn";
            site = "sfo";
          };
          annotations = {
            summary = "OpenBao permission-denied spike from {{ index .Labels \"request.remote_address\" }}";
            description = "{{ $value }} permission-denied responses in 5m for {{ index .Labels \"auth.display_name\" }} ({{ index .Labels \"request.remote_address\" }}) on {{ index .Labels \"request.path\" }}.";
          };
        }
        {
          alert = "OpenBaoPolicyOrAuthChanged";
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" _HOSTNAME:"secrets" _msg:"{" | unpack_json | filter type:"response" request.operation:in("create","update","delete","patch") (request.path:~"^sys/(policy|policies|audit|auth|mounts|generate-root|rekey|seal)" OR request.path:~"^identity/" OR request.path:~"^auth/(cert/certs/|cert/config|approle/role/|oidc/config|oidc/role/|token/roles/|token/create-orphan)") error:"" | stats by (request.path, request.operation, auth.display_name) count() as changes | filter changes:>0'';
          labels = {
            severity = "page";
            site = "sfo";
          };
          annotations = {
            summary = "OpenBao policy/auth modified: {{ index .Labels \"request.operation\" }} {{ index .Labels \"request.path\" }}";
            description = "{{ index .Labels \"auth.display_name\" }} performed {{ index .Labels \"request.operation\" }} on {{ index .Labels \"request.path\" }} ({{ $value }} events in 5m).";
          };
        }
      ];
    }
    {
      name = "fleet-auth";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          alert = "Tier0SshLogin";
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" _HOSTNAME:in("secrets","cert-authority") _msg:"Accepted " | stats by (_HOSTNAME, _msg) count() as logins | filter logins:>0'';
          labels = {
            severity = "page";
            site = "sfo";
          };
          annotations = {
            summary = "SSH login on Tier-0 host {{ index .Labels \"_HOSTNAME\" }}";
            description = "{{ index .Labels \"_HOSTNAME\" }}: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "InfraSshLogin";
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" _HOSTNAME:in("psychoboost","monitoring","ghostholding") _msg:"Accepted " | stats by (_HOSTNAME, _msg) count() as logins | filter logins:>0'';
          labels = {
            severity = "warn";
            site = "sfo";
          };
          annotations = {
            summary = "SSH login on infra host {{ index .Labels \"_HOSTNAME\" }}";
            description = "{{ index .Labels \"_HOSTNAME\" }}: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "SshAuthFailureSpike";
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" (_msg:"Failed " OR _msg:"Invalid user " OR _msg:"Connection closed by authenticating user") | stats by (_HOSTNAME) count() as failures | filter failures:>=10'';
          labels.severity = "warn";
          annotations = {
            summary = "SSH auth failure spike on {{ index .Labels \"_HOSTNAME\" }}";
            description = "{{ $value }} SSH authentication failures in 5m on {{ index .Labels \"_HOSTNAME\" }}.";
          };
        }
      ];
    }
  ];
}
