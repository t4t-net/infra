{
  lib,
  buildGoModule,
}:
# authenticated TLS 1.3 write-only ingest proxy for VictoriaLogs: verifies the
# tailscale peer via LocalAPI whois, enforces allowlisted tags + paths, strips
# client-supplied field overrides, and stamps unspoofable verified_host.
buildGoModule {
  pname = "vlogs-ingest-proxy";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (f: f.hasExt "go") ./.)
    ];
  };

  vendorHash = null;

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Authenticated TLS 1.3 write-only ingest proxy for VictoriaLogs";
    mainProgram = "vlogs-ingest-proxy";
  };
}
