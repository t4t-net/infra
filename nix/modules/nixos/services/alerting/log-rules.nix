# SIEM / audit log alerting rules evaluated by vmalert-logs every 1m against VictoriaLogs.
# severity="page" -> Better Stack + Discord; severity="warn" -> Discord only.
# All host scoping uses verified_host stamped by vlogs-ingest-proxy (authenticated
# tailscale whois), never the client-spoofable _HOSTNAME journald field.
{
  groups = [
    {
      name = "openbao-audit";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          alert = "OpenBaoRootTokenUsed";
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" verified_host:"secrets" _msg:"{" | unpack_json | filter type:"response" auth.policies:"root" | stats by (request.path, request.operation, request.remote_address) count() as hits | filter hits:>0'';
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
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" verified_host:"secrets" _msg:"{" | unpack_json | filter type:"response" error:"permission denied" | stats by (request.remote_address, request.path, auth.display_name) count() as denied | filter denied:>=5'';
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
          expr = ''_time:5m _SYSTEMD_UNIT:"openbao.service" verified_host:"secrets" _msg:"{" | unpack_json | filter type:"response" request.operation:in("create","update","delete","patch") (request.path:~"^sys/(policy|policies|audit|auth|mounts|generate-root|rekey|seal)" OR request.path:~"^identity/" OR request.path:~"^auth/(cert/certs/|cert/config|approle/role/|oidc/config|oidc/role/|token/roles/|token/create-orphan)") error:"" | stats by (request.path, request.operation, auth.display_name) count() as changes | filter changes:>0'';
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
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" verified_host:in("secrets","cert-authority") _msg:"Accepted " | stats by (verified_host, _msg) count() as logins | filter logins:>0'';
          labels = {
            severity = "page";
            site = "sfo";
          };
          annotations = {
            summary = "SSH login on Tier-0 host {{ index .Labels \"verified_host\" }}";
            description = "{{ index .Labels \"verified_host\" }}: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "InfraSshLogin";
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" verified_host:in("psychoboost","monitoring","ghostholding") _msg:"Accepted " | stats by (verified_host, _msg) count() as logins | filter logins:>0'';
          labels = {
            severity = "warn";
            site = "sfo";
          };
          annotations = {
            summary = "SSH login on infra host {{ index .Labels \"verified_host\" }}";
            description = "{{ index .Labels \"verified_host\" }}: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "SshAuthFailureSpike";
          expr = ''_time:5m _SYSTEMD_UNIT:"sshd.service" (_msg:"Failed " OR _msg:"Invalid user " OR _msg:"Connection closed by authenticating user") | stats by (verified_host) count() as failures | filter failures:>=10'';
          labels.severity = "warn";
          annotations = {
            summary = "SSH auth failure spike on {{ index .Labels \"verified_host\" }}";
            description = "{{ $value }} SSH authentication failures in 5m on {{ index .Labels \"verified_host\" }}.";
          };
        }
      ];
    }
    {
      name = "host-audit";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          alert = "StepCaAuthOrIssuanceError";
          expr = ''_time:5m verified_host:"cert-authority" _SYSTEMD_UNIT:"step-ca.service" (_msg:"error" OR _msg:"denied" OR _msg:"unauthorized" OR _msg:"forbidden" OR _msg:"provisioner not found") | stats by (_msg) count() as errors | filter errors:>=3'';
          labels.severity = "warn";
          annotations = {
            summary = "repeated step-ca auth/issuance errors on cert-authority";
            description = "{{ $value }} occurrences of step-ca error in 5m: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "StepCaUnexpectedProvisioner";
          expr = ''_time:5m verified_host:"cert-authority" _SYSTEMD_UNIT:"step-ca.service" (_msg:"unknown provisioner" OR _msg:"provisioner not found" OR _msg:"invalid provisioner" OR _msg:"unauthorized provisioner" OR _msg:"provisioner is not authorized") | stats by (_msg) count() as attempts | filter attempts:>0'';
          labels.severity = "page";
          annotations = {
            summary = "unauthorized/unknown step-ca provisioner attempt on cert-authority";
            description = "{{ $value }} step-ca provisioner rejection(s) in 5m: {{ index .Labels \"_msg\" }}";
          };
        }
        {
          alert = "StepCaHighIssuanceRate";
          expr = ''_time:10m verified_host:"cert-authority" _SYSTEMD_UNIT:"step-ca.service" (_msg:"certificate issued" OR _msg:"issued certificate" OR _msg:"certificate signed" OR _msg:"authority.Sign") | stats count() as issued | filter issued:>=20'';
          labels.severity = "page";
          annotations = {
            summary = "step-ca issuing certs at high rate on cert-authority ({{ $value }} in 10m)";
            description = "{{ $value }} step-ca issuance events in 10m; investigate possible certd loop or stolen ACME/X5C credentials.";
          };
        }
        {
          alert = "UnexpectedSudoOrSu";
          expr = ''_time:5m verified_host:in("secrets","cert-authority","monitoring","ghostholding","psychoboost","peer2peer","pawpatch") SYSLOG_IDENTIFIER:in("sudo","su") (_msg:"COMMAND=" OR _msg:"session opened for user root") !_msg:"restic" | stats by (verified_host, _msg) count() as events | filter events:>0'';
          labels.severity = "warn";
          annotations = {
            summary = "sudo/su privilege escalation on {{ index .Labels \"verified_host\" }}";
            description = "{{ index .Labels \"verified_host\" }}: {{ index .Labels \"_msg\" }} ({{ $value }} events in 5m)";
          };
        }
      ];
    }
  ];
}
