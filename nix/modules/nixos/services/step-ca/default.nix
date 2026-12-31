{
  pkgs,
  config,
  lib,
  ...
}:
let
  configContent = builtins.toJSON (
    config.services.step-ca.settings
    // {
      address = config.services.step-ca.address + ":" + toString config.services.step-ca.port;
    }
  );
in
{
  options.rv32ima.services.stepCa.enable =
    lib.mkEnableOption "step-ca internal certificate authority";

  config = lib.mkIf config.rv32ima.services.stepCa.enable {
    rv32ima.secrets.templates."step-ca/config" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/step-ca" -}}${configContent}{{- end -}}'';
      owner = "step-ca";
      group = "step-ca";
      mode = "0400";
      restartUnits = [ "step-ca.service" ];
    };

    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/postgresql;
        mode = "0700";
        owner = "postgres";
        group = "postgres";
      }
    ];

    systemd.services."step-ca" = {
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [ configContent ];
      unitConfig = {
        ConditionFileNotEmpty = ""; # override upstream
      };
      serviceConfig = {
        User = "step-ca";
        Group = "step-ca";
        UMask = "0077";
        Environment = "HOME=%S/step-ca";
        # purely local on cert-authority (AWS KMS creds 4 CA keys), never committed 2 git
        EnvironmentFile = "/etc/step-ca/environment";
        WorkingDirectory = ""; # override upstream
        ReadWritePaths = ""; # override upstream
        AmbientCapabilities = "CAP_NET_BIND_SERVICE";
        CapabilityBoundingSet = "CAP_NET_BIND_SERVICE";
        NoNewPrivileges = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];

        ExecStart = [
          "" # override upstream
          "${pkgs.unstable.step-ca}/bin/step-ca ${config.rv32ima.secrets.templates."step-ca/config".path}"
        ];

        # ProtectProc = "invisible"; # not supported by upstream yet
        # ProcSubset = "pid"; # not supported by upstream yet
        # PrivateUsers = true; # doesn't work with privileged ports therefore not supported by upstream

        DynamicUser = true;
        StateDirectory = "step-ca";
      };
    };

    # systemd reads EnvironmentFile as root before dropping privileges, so the KMS/CA env
    # file (AWS creds) only needs to be root-readable; enforce 0600 if present.
    systemd.tmpfiles.rules = [
      "z /etc/step-ca/environment 0600 root root -"
    ];

    users.users.step-ca = {
      home = "/var/lib/private/step-ca";
      group = "step-ca";
      isSystemUser = true;
    };

    users.groups.step-ca = { };

    services.step-ca.port = 443;
    services.step-ca.address = "0.0.0.0";
    services.step-ca.settings =
      let
        rootCAPQC = ../../../../../certificates/root-ca-pqc.crt;
        intermediateCAPQC = ../../../../../certificates/intermediate-ca-pqc.crt;
        # x5c takes its sans from th token, not th leaf, so any host could mint a leaf 4 another
        # host's name nd then get that host's ssh cert. google's x509 path skips googleSSHTemplate
        # nd ends up in th same place. acme is th only thing that needs x509, so these get none
        noX509Template = pkgs.writeText "no-x509.tpl" ''
          {{- fail "unauthorized: this provisioner doesnt sign x509 certificates" -}}
        '';
        # x5c puts .Type nd .Principals in th token, nd whoever holds a leaf writes th token. so
        # without this any leaf could mint a user cert 4 "ellie". a host gets th names on its leaf,
        # plus their first label cuz ssh'ing 2 a short name checks th cert 4 that (no san has it nd
        # acme couldnt validate one). wildcards r skipped, th first label of *.sea.t4t.net is "*"
        x5cSSHTemplate = pkgs.writeText "x5c-ssh.tpl" ''
          {{- if ne .Type "host" -}}
          {{- fail "unauthorized: x5c only signs ssh host certificates" -}}
          {{- end -}}
          {{- if eq (len .Principals) 0 -}}
          {{- fail "unauthorized: ssh host cert requires at least one principal" -}}
          {{- end -}}
          {{- $allowed := list -}}
          {{- range .AuthorizationCrt.DNSNames -}}
          {{- if not (contains "*" .) -}}
          {{- $allowed = append $allowed . -}}
          {{- $allowed = append $allowed (first (splitList "." .)) -}}
          {{- end -}}
          {{- end -}}
          {{- range .Principals -}}
          {{- if not (has . $allowed) -}}
          {{- fail "unauthorized: ssh principal isnt on th x5c leaf" -}}
          {{- end -}}
          {{- end -}}
          {
            "type": {{ toJson .Type }},
            "keyId": {{ toJson .AuthorizationCrt.Subject.CommonName }},
            "principals": {{ toJson .Principals }},
            "extensions": {},
            "criticalOptions": {}
          }
        '';
        # sshpop only renews existing ssh host certs; without th type check a user ssh cert
        # could renew itself nd bypass disableRenewal on th google oidc provisioner
        sshTemplate = pkgs.writeText "ssh.tpl" ''
          {{- if ne .Type "host" -}}
          {{- fail "unauthorized: sshpop only renews ssh host certificates" -}}
          {{- end -}}
          {
            "type": {{ toJson .Type }},
            "keyId": {{ toJson .KeyID }},
            "principals": {{ toJson .Principals }},
            "extensions": {{ toJson .Extensions }},
            "criticalOptions": {{ toJson .CriticalOptions }}
          }
        '';
        # only me@ellie.fm, nd only once google says th address is verified. domains below admits all
        # of ellie.fm nd step-ca never looks at email_verified, so this is th check that counts.
        # th claim is a real json bool here. toJson so a missing one is "null" nd not a template error
        # github's org ssh CA maps certs 2 users via th login@github.com extension
        googleSSHTemplate = pkgs.writeText "google-ssh.tpl" ''
          {{- if ne .Type "user" -}}
          {{- fail "unauthorized: google oidc only issues ssh user certificates" -}}
          {{- end -}}
          {{- if or (ne .Token.email "me@ellie.fm") (ne (toJson .Token.email_verified) "true") -}}
          {{- fail "unauthorized: google ssh certificates r only 4 a verified me@ellie.fm" -}}
          {{- end -}}
          {{- if eq (len .Principals) 0 -}}
          {{- fail "unauthorized: ssh user cert requires at least one principal" -}}
          {{- end -}}
          {{- $allowedPrincipals := list "ellie" "me" "me@ellie.fm" -}}
          {{- range .Principals -}}
          {{- if not (has . $allowedPrincipals) -}}
          {{- fail "unauthorized: ssh principal isnt allowed for google oidc" -}}
          {{- end -}}
          {{- end -}}
          {{- $ext := dict -}}
          {{- range $k, $v := .Extensions }}{{ $_ := set $ext $k $v }}{{ end -}}
          {{- $_ := set $ext "login@github.com" "rv32ima" -}}
          {
            "type": {{ toJson .Type }},
            "keyId": {{ toJson .KeyID }},
            "principals": {{ toJson .Principals }},
            "extensions": {{ toJson $ext }},
            "criticalOptions": {{ toJson .CriticalOptions }}
          }
        '';
      in
      {
        authority = {
          provisioners = [
            {
              type = "ACME";
              name = "acme";
              forceCN = true;
              claims = {
                # short-lived 48h machine leaves; certd renews at 1/3 remaining (~32h in, 16h retry buffer)
                maxTLSCertDuration = "48h";
                defaultTLSCertDuration = "48h";
              };
              termsOfService = "";
              website = "";
              caaIdentities = [ ];
              challenges = [
                "http-01"
              ];
            }
            {
              type = "SSHPOP";
              name = "sshpop";
              claims = {
                enableSSHCA = true;
                defaultHostSSHCertDuration = "168h";
                maxHostSSHCertDuration = "720h";
              };
              options = {
                ssh = {
                  templateFile = "${sshTemplate}";
                };
              };
            }
            {
              type = "X5C";
              name = "x5c";
              roots =
                let
                  roots = [
                    (builtins.readFile "${rootCAPQC}")
                    (builtins.readFile "${intermediateCAPQC}")
                  ];
                  rootsStr = pkgs.lib.strings.concatStringsSep "\n" roots;
                in
                pkgs.lib.toBase64 rootsStr;
              claims = {
                defaultHostSSHCertDuration = "4h";
                maxHostSSHCertDuration = "8h";
                disableRenewal = true;
                enableSSHCA = true;
              };
              options = {
                x509 = {
                  templateFile = "${noX509Template}";
                };
                ssh = {
                  templateFile = "${x5cSSHTemplate}";
                };
              };
            }
            {
              type = "OIDC";
              name = "google";
              clientID = "{{ .Data.data.google_oauth_client_id }}";
              clientSecret = "{{ .Data.data.google_oauth_client_secret }}";
              configurationEndpoint = "https://accounts.google.com/.well-known/openid-configuration";
              admins = [ "me@ellie.fm" ];
              domains = [ "ellie.fm" ];
              scopes = [
                "openid"
                "email"
              ];
              claims = {
                enableSSHCA = true;
                defaultUserSSHCertDuration = "8h";
                maxUserSSHCertDuration = "16h";
                disableRenewal = true;
              };
              options = {
                x509 = {
                  templateFile = "${noX509Template}";
                };
                ssh = {
                  templateFile = "${googleSSHTemplate}";
                };
              };
            }
          ];

          policy = {
            x509 = {
              allow = {
                # hosts + ca & openbao's own names, not *.t4t.net: th other names right under t4t.net r cnames 2 third parties
                dns = [
                  "ca.t4t.net"
                  "secrets.t4t.net"
                  "*.sea.t4t.net"
                  "*.tail09d5b.ts.net"
                  "*.sfo.t4t.net"
                ];
              };
              # iris nd experimental-skin r untrusted, so never mint them x509 leaves
              deny = {
                dns = [
                  "iris.sfo.t4t.net"
                  "iris.tail09d5b.ts.net"
                  "experimental-skin.tail09d5b.ts.net"
                ];
              };
              allowWildcardNames = false;
            };
          };
        };
        crt = "${intermediateCAPQC}";
        db = {
          dataSource = "postgresql://step-ca?host=/run/postgresql";
          database = "step-ca";
          type = "postgresql";
        };
        dnsNames = [
          "cert-authority.tail09d5b.ts.net"
          "ca.t4t.net"
        ];
        federatedRoots = null;
        insecureAddress = "";
        # ML-DSA-87 intermediate CA (rotated from legacy P-256 e21f49a2-ef9f-4e87-9291-f5796f88727e)
        key = "awskms:key-id=2ba125c4-5a45-4f08-ae40-6f1a97b23c8a";
        logger = {
          format = "text";
        };
        root = "${rootCAPQC}";
        ssh = {
          # ECDSA P-384 SSH CAs (rotated from legacy P-256 f4f61975-... / a369ada2-...)
          hostKey = "awskms:key-id=5cad9cef-f954-41b4-974e-4fb3a7579ba3";
          userKey = "awskms:key-id=1af75ae2-8499-4a05-880c-6d756a7533b4";
        };
        kms = {
          type = "awskms";
          uri = "awskms:region=us-west-2";
        };
        tls = {
          # ML-DSA certificates require TLS 1.3; every fleet client is Go 1.27 / OpenSSL 3.5+
          maxVersion = 1.3;
          minVersion = 1.3;
          renegotiation = false;
        };
      };

    services.postgresql.enable = true;
    services.postgresql.ensureDatabases = [ "step-ca" ];
    services.postgresql.ensureUsers = [
      {
        name = "step-ca";
        ensureDBOwnership = true;
      }
    ];

    # :443 is Tailscale-only: tailscale0 is in trustedInterfaces, so never open step-ca
    # on the public eth0 interface.

  };
}
