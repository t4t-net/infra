# t4t-net/infra

Declarative NixOS and Terraform config for our Seattle colo rack, cloud control plane, and home machines. Built scrappy and DIY on NixOS, `systemd-nix`, `cloud-hypervisor`, Tailscale, `step-ca`, and OpenBao — no Kubernetes, no Ansible, no pets that can't be rebuilt from scratch.

## Repo layout

```text
nix/
  flake.nix           Root flake wiring hosts, overlays, and custom packages
  machines/nixos/     Per-host NixOS configurations (bare metal + droplets)
  modules/nixos/      Shared NixOS modules (base, certd, openbao-agent, microvm-host, services)
  modules/users/      User definitions
  packages/           In-repo tools (certd, zoomies, tailscale-acl-sync, microvm-ts-authkey, luna-vm, ...)
  lib/                Shared helpers (tailscalePolicy.nix, ...)
  vars/               Fleet topology and cattle microVM registry (microvms.nix)
certificates/         Public root/intermediate CA certs and SSH user/host CA pubkeys
terraform/            AWS (KMS for step-ca) and OpenBao roles/policies
```

## Fleet

| Host | Location | Role |
| --- | --- | --- |
| `ghostholding` | Seattle colo (KOMO) | Mellanox SN2410 ToR switch/router running NixOS, BGP uplink, LACP LAGs, VLANs, DHCP/PXE |
| `peer2peer` | Seattle colo | Minisforum MS-01 (E810-XXVDA2 2x25G active-active VF-LAG), cattle microVM host, media stack, iPXE bootstrapper |
| `psychoboost` | Seattle colo | Build/deploy server (`zoomies`, `rex`, `forever-ah`) |
| `pawpatch` | Seattle colo | Media/storage host |
| `cert-authority` | DigitalOcean | `step-ca` internal X.509 + SSH CA backed by AWS KMS + PostgreSQL |
| `secrets` | DigitalOcean | OpenBao (Raft) + `tailscale-acl-sync` reconciler |
| `monitoring` | DigitalOcean | VictoriaMetrics, VictoriaLogs, Grafana, alerting, `tsidp` |
| `iris` | DigitalOcean | Agent/MCP services (`hermes-agent`, `hevy-mcp`, `ynab-mcp`) |
| `experimental-skin` | Home | Workstation + local LLM host (`llama-cpp`, `halogen`) |

## How the pieces fit together

**Impermanent roots + backups:** Bare-metal hosts boot off ZFS with an ephemeral root (`zroot/root@blank`) and keep real state under `/persist`. Restic sweeps `/persist` automatically.

**Certificates (`step-ca` + `certd`):** `cert-authority` runs `step-ca` with ML-DSA-87 root/intermediate keys and ECDSA P-384 SSH CA keys in AWS KMS (`certificates/root-ca-pqc.crt` and `certificates/intermediate-ca-pqc.crt`). Every machine runs our Go daemon `certd` (`nix/packages/certd`), which ACME-mints a 48h dual-SAN P-384 machine cert (`<host>.<domain>` + `<host>.tail09d5b.ts.net`), uses that cert over `x5c` to bootstrap an OpenSSH host cert, renews both automatically, and exports Prometheus metrics on `:9402`.

**Secrets (`openbao` + `openbao-agent`):** Machines authenticate to `https://secrets.t4t.net` using their `certd` X.509 cert against the shared `fleet` auth role (`terraform/openbao/policies.tf`), which grants read access strictly to `kv/data/shared/*` and `kv/data/<fqdn>/*`. `openbao-agent` caches rendered templates under `/var/lib/openbao-agent/secrets` so reboots still work if OpenBao is unreachable.

**Tailnet ACLs (`tailscale-acl-sync`):** Hosts (and cattle microVMs) declare their own Tailscale tags, grants, and services right in their NixOS modules. `nix/lib/tailscalePolicy.nix` compiles the whole fleet into one Tailscale policy and `tailscale-acl-sync` reconciles both policy and device tags.

**Deploys (`zoomies`):** `zoomies` (`nix/packages/zoomies`) on `psychoboost` watches `main`, builds changed hosts, and rolls them out automatically.

## Cattle microVMs + E810 SR-IOV VF-LAG

Services on colo compute hosts are moving into declarative `cloud-hypervisor` cattle microVMs managed by `rv32ima.microvmHost` (`nix/modules/nixos/microvm-host.nix`) with `nix/vars/microvms.nix` as the single source of truth for host SR-IOV topologies, VM slots, MACs, PCI VF BDFs, management IPs, vsock CIDs, and public IPv4/IPv6 leases (also consumed directly by `ghostholding/switch.nix` for dnsmasq `dhcp-host` pinning and by `nix/lib/tailscalePolicy.nix`).

Each microVM gets:

- An ephemeral tmpfs `/` and read-only host `/nix/store` over `virtiofs` (`tag = "store"`).
- Persisted state in plain host directories at `/persist/microvms/<name>` (covered automatically by the host's restic `/persist` backup).
- A private host-only management tap (`mgmt0` on `microvm0`, `10.10.<hostIndex>.0/24`, no NAT).
- A passthrough SR-IOV VF (`pub0`) with a deterministic MAC (`02:74:34:<hostHex>:<vmHex>:01`) talking directly to `ghostholding` for DHCPv4/v6 and line-rate public traffic.

### Intel E810 active-active VF-LAG notes

On `peer2peer` (Intel E810-XXVDA2, 2x25G `802.3ad` LACP to `ghostholding`), a single VF per VM gets hardware-offloaded active-active failover across both physical ports — no in-guest bonding and no custom kernel required, provided a few strict prerequisites are met:

1. **NVM >= 4.80** (`peer2peer` runs 5.20 / `80022A51`) — older E810 NVM only allows active-backup SR-IOV LAG.
2. **`ice_lag` DDP package** — copied (not symlinked, so NixOS `compressFirmwareZstd` compresses cleanly) from `linux-firmware`'s `intel/ice/ddp-lag/ice_lag-1.3.2.0.pkg` to a per-serial path `intel/ice/ddp/ice-<serial>.pkg`.
3. **Strict bringup order** (`e810-vf-lag-setup.service` in `nix/machines/nixos/peer2peer/network.nix`) — disable `sriov_drivers_autoprobe`, switch PF0 to `switchdev`, pre-allocate the entire VF pool (32 VFs) *before* forming `bond0`, enslave `eno1np0` first then `eno2np1` into `bond0`, and bridge `bond0` + `eno1r*` representors onto `br0` (`extern_learn offload`).
4. **VT-d address width** — `peer2peer`'s Intel Core VT-d IOMMU has `MGAW=42bit` even though the CPU reports 46-bit physical addressing, so `cloud-hypervisor` runs with `--cpus max_phys_bits=39` (`maxPhysBits = 39` in `nix/vars/microvms.nix`) to avoid `VFIO_IOMMU_MAP_DMA` `EINVAL`.

Legacy dual-port NICs without hardware A/A VF-LAG (such as ConnectX-4 Lx) are supported via `vfMode = "dual-vf-bond"` (1 VF per port with the same MAC + in-guest `balance-xor` bond).

### Zero-touch Tailscale + certd enrollment

Brand-new cattle microVMs join Tailscale and mint X.509 + SSH host certs with zero manual SSH steps and without ever seeing Tailscale OAuth secrets:

- The host renders `kv/data/<host-fqdn>/microvm-tailscale` (`oauth_client_id`, `oauth_client_secret`) via `openbao-agent` (`0400 root:root`, host-only path unreadable by microVMs).
- `tailscalePolicy.nix` declares `tag:microvm-host` (owned by `autogroup:admin`) and grants it ownership strictly over tags actually declared on cattle microVMs.
- Before `microvm-virtiofsd@<vm>` and `microvm@<vm>` start, `microvm-ts-authkey` (`nix/packages/microvm-ts-authkey`) inspects `/persist/microvms/<vm>/var/lib/tailscale/tailscaled.state`. If unenrolled, it mints a single-use, non-ephemeral, preauthorized, 300s auth key scoped to the VM's tags and writes it to `/run/microvms/<vm>/ts-authkey` (mounted read-only into the guest at `/run/microvm-creds`). On already-enrolled boots it removes any stale key and exits cleanly; `tailscaled-autoconnect.service` skips via `ConditionPathExists`.
- `certd.service` starts after `tailscaled-autoconnect.service`, so both `<vm>.sea.t4t.net` and `<vm>.tail09d5b.ts.net` validate cleanly on first boot.

### Adding a new cattle microVM

1. Register the VM's slot, `machineID`, and public IPv4/IPv6 in `nix/vars/microvms.nix`.
2. Declare the VM under `rv32ima.microvmHost.vms.<name>` on its host (for example `nix/machines/nixos/peer2peer/default.nix`).
3. Add Cloudflare `A` and `AAAA` records for `<name>.sea.t4t.net` (needed for `certd` HTTP-01).
4. Push to `main` and let `zoomies` deploy `ghostholding`, `secrets` (ACL sync), and the microVM host.

One-time setup when bringing up a new microVM host: create a Tailscale OAuth client (`Devices -> Auth Keys (Write)`, tagged `tag:microvm-host`) and write it to OpenBao:

```bash
bao kv put kv/<host-fqdn>/microvm-tailscale \
  oauth_client_id=<id> \
  oauth_client_secret=<secret>
```

## Bootstrapping a new bare-metal machine

New bare-metal NixOS hosts bootstrap over iPXE netboot instead of fighting IPMI virtual media.

### PXE boot in KOMO

Set `rv32ima.machine.bootstrapTarget` on `peer2peer` and deploy so its web server serves the target machine's netboot image. Anything plugged into `ghostholding` in KOMO will PXE boot into iPXE and chain-load from `peer2peer` automatically.

If you need to netboot manually outside KOMO, build the installer netboot image on a Linux host, serve `result/` over HTTP, and chain-load `autoexec.ipxe` from an iPXE shell:

```bash
MACHINE="peer2peer"
nix build "github:t4t-net/infra?dir=nix#nixosConfigurations.${MACHINE}-installer.config.system.build.netboot"
```

```text
ifopen net0
set net0/ip <ip>
set net0/netmask <netmask>
set net0/gateway <gateway>
set dns 1.1.1.1
set hostname <hostname>
chain http://<bootstrap-host>:8000/autoexec.ipxe
```

### Install, persist, and Secure Boot

Once SSH is up on the netbooted machine, run all steps below **before rebooting** (do not reboot halfway through or you'll lock yourself out). Note that `nixos-install` may complain about missing Secure Boot keys — that's expected and fixed right after.

```bash
MACHINE="peer2peer"
disko --mode destroy,format,mount --flake "github:t4t-net/infra?dir=nix#${MACHINE}"
sudo nixos-install --no-root-password --flake "github:t4t-net/infra?dir=nix#${MACHINE}"
nixos-enter
zfs snapshot zroot/root@blank
ssh-keygen -t rsa -f /persist/etc/ssh/ssh_host_rsa_key
ssh-keygen -t ed25519 -f /persist/etc/ssh/ssh_host_ed25519_key
exit
```

Make sure any host-specific secrets exist under `kv/<fqdn>/*` in OpenBao before first boot.

Next, enroll Secure Boot keys (assuming firmware is in Setup Mode):

```bash
nixos-enter
mkdir -p /var/lib/sbctl
mount --bind /persist/var/lib/sbctl /var/lib/sbctl
sbctl create-keys
sbctl enroll-keys --microsoft
/run/current-system/bin/switch-to-configuration switch
exit
```

Unmount, export the ZFS pool, and reboot:

```bash
umount -R /mnt
zpool export -a
sync
reboot
```
