{
  lib,
  buildGoModule,
}:
# merge OpenBao's private base tailscale policy (HuJSON) w NixOS fleet declarations,
# validate + push via Tailscale API v2, nd reconcile device tags by hostname
buildGoModule {
  pname = "tailscale-acl-sync";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      (lib.fileset.fileFilter (f: f.hasExt "go") ./.)
    ];
  };

  vendorHash = "sha256-BPpDRic8qmm0RCyvwOkVE6E06HTu1gR4z3aUBkutgc8=";

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Merge OpenBao base Tailscale ACL with NixOS fleet policy and reconcile device tags";
    mainProgram = "tailscale-acl-sync";
  };
}
