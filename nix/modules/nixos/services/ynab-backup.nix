{
  config,
  lib,
  pkgs,
  ...
}:
let
  backupScript = pkgs.writers.writePython3 "ynab-backup" {
    flakeIgnore = [ "E501" ];
  } ''
    import gzip
    import json
    import os
    import sys
    import urllib.request
    from pathlib import Path

    API = "https://api.ynab.com/v1"


    def api_get(token: str, path: str) -> dict:
        req = urllib.request.Request(
            f"{API}{path}",
            headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/json",
                "Accept-Encoding": "gzip",
                "User-Agent": "t4t-ynab-backup/1",
            },
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
            if resp.headers.get("Content-Encoding") == "gzip":
                raw = gzip.decompress(raw)
        return json.loads(raw)


    def write_atomic(path: Path, payload: dict) -> int:
        data = (json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
        tmp = path.with_suffix(".json.tmp")
        with open(tmp, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
        return len(data)


    def main() -> None:
        token = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "token").read_text().strip()
        if not token:
            sys.exit("ynab-backup: empty token credential")

        out_dir = Path(os.environ["STATE_DIRECTORY"])
        plans_resp = api_get(token, "/plans")
        plans = plans_resp.get("data", {}).get("plans", [])
        if not plans:
            sys.exit("ynab-backup: /v1/plans returned no plans")

        write_atomic(out_dir / "plans.json", plans_resp)
        for plan in plans:
            pid = plan["id"]
            name = plan.get("name", pid)
            full = api_get(token, f"/plans/{pid}")
            nbytes = write_atomic(out_dir / f"{pid}.json", full)
            sk = full.get("data", {}).get("server_knowledge")
            print(f"backed up plan {name!r} ({pid}): {nbytes} bytes, server_knowledge={sk}")


    if __name__ == "__main__":
        main()
  '';
in
{
  options.rv32ima.services.ynabBackup.enable = lib.mkEnableOption "Daily YNAB full-plan JSON backup";

  config = lib.mkIf config.rv32ima.services.ynabBackup.enable {
    rv32ima.secrets.templates."ynab-backup/token" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/ynab-backup" -}}{{ .Data.data.token }}{{- end -}}'';
    };

    # writes 2 /var/lib/private/ynab-backup (persisted by impermanence) right b4 restic snapshots /persist.
    # no timer of its own — restic-backups-persist pulls it in via Wants so a ynab outage alerts without
    # blocking th rest of th host's /persist backup
    systemd-nix.units."ynab-backup.service" = {
      Unit = {
        Description = "Dump full YNAB plans to JSON for restic backup";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        Before = [
          "restic-persist-snapshot.service"
          "restic-backups-persist.service"
        ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${backupScript}";
        LoadCredential = [
          "token:${config.rv32ima.secrets.templates."ynab-backup/token".path}"
        ];
        DynamicUser = true;
        StateDirectory = "ynab-backup";
        StateDirectoryMode = "0700";
        UMask = "0077";
        ProtectHome = true;
        PrivateDevices = true;
        CapabilityBoundingSet = [ ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };

    systemd-nix.dropIns = lib.mkIf config.rv32ima.machine.backup.persist.enable {
      "restic-backups-persist.service".ynab-backup.Unit = {
        Wants = [ "ynab-backup.service" ];
        After = [ "ynab-backup.service" ];
      };
    };
  };
}
