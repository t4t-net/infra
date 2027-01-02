# alerting rules evaluated by vmalert every 30s against VictoriaMetrics.
# severity="page" -> Better Stack + Discord; severity="warn" -> Discord only.
{
  groups = [
    {
      name = "fleet-hosts";
      rules = [
        {
          alert = "HostDown";
          # exclude experimental-skin (its kvm ethernet flips 2 infohazard wen ellie uses it)
          expr = ''up{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"} == 0'';
          "for" = "3m";
          labels.severity = "page";
          annotations = {
            summary = "{{ $labels.tailscale_hostname }} is down";
            description = "node_exporter on {{ $labels.tailscale_hostname }} ({{ $labels.site }}) has been unreachable for 3 minutes.";
          };
        }
        {
          alert = "ExperimentalSkinDown";
          expr = ''up{job="tailscale-node-exporter", tailscale_hostname="experimental-skin"} == 0'';
          "for" = "6h";
          labels.severity = "warn";
          annotations = {
            summary = "experimental-skin has been offline for >6h";
            description = "experimental-skin (home LLM box) has been unreachable for 6 hours (could just be KVM ethernet on infohazard).";
          };
        }
        {
          alert = "DiskSpaceCritical";
          expr = ''
            (node_filesystem_avail_bytes{job="tailscale-node-exporter", role="server", fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|erofs|nsfs|proc|sysfs|cgroup2?|fuse.*|autofs|mqueue|debugfs|tracefs|securityfs|pstore|efivarfs|configfs|hugetlbfs|bpf|rpc_pipefs", mountpoint!~"/boot.*|/nix.*|/var/lib/.*|/var/log.*|/media"}
            / node_filesystem_size_bytes{job="tailscale-node-exporter", role="server", fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|erofs|nsfs|proc|sysfs|cgroup2?|fuse.*|autofs|mqueue|debugfs|tracefs|securityfs|pstore|efivarfs|configfs|hugetlbfs|bpf|rpc_pipefs", mountpoint!~"/boot.*|/nix.*|/var/lib/.*|/var/log.*|/media"}) < 0.10
          '';
          "for" = "5m";
          labels.severity = "page";
          annotations = {
            summary = "disk <10% free on {{ $labels.tailscale_hostname }}:{{ $labels.mountpoint }}";
            description = "{{ $labels.tailscale_hostname }} mount {{ $labels.mountpoint }} is below 10% free ({{ $value | humanizePercentage }} remaining).";
          };
        }
        {
          alert = "DiskSpaceLow";
          expr = ''
            (node_filesystem_avail_bytes{job="tailscale-node-exporter", role="server", fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|erofs|nsfs|proc|sysfs|cgroup2?|fuse.*|autofs|mqueue|debugfs|tracefs|securityfs|pstore|efivarfs|configfs|hugetlbfs|bpf|rpc_pipefs", mountpoint!~"/boot.*|/nix.*|/var/lib/.*|/var/log.*|/media"}
            / node_filesystem_size_bytes{job="tailscale-node-exporter", role="server", fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|erofs|nsfs|proc|sysfs|cgroup2?|fuse.*|autofs|mqueue|debugfs|tracefs|securityfs|pstore|efivarfs|configfs|hugetlbfs|bpf|rpc_pipefs", mountpoint!~"/boot.*|/nix.*|/var/lib/.*|/var/log.*|/media"}) < 0.20
          '';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "disk <20% free on {{ $labels.tailscale_hostname }}:{{ $labels.mountpoint }}";
            description = "{{ $labels.tailscale_hostname }} mount {{ $labels.mountpoint }} is below 20% free ({{ $value | humanizePercentage }} remaining).";
          };
        }
        {
          alert = "MediaPoolCritical";
          expr = ''
            (node_filesystem_avail_bytes{job="tailscale-node-exporter", role="server", mountpoint="/media"}
            / node_filesystem_size_bytes{job="tailscale-node-exporter", role="server", mountpoint="/media"}) < 0.02
          '';
          "for" = "15m";
          labels.severity = "page";
          annotations = {
            summary = "media pool <2% free on {{ $labels.tailscale_hostname }}:/media";
            description = "{{ $labels.tailscale_hostname }} /media is critically full ({{ $value | humanizePercentage }} remaining).";
          };
        }
        {
          alert = "MediaPoolLow";
          expr = ''
            (node_filesystem_avail_bytes{job="tailscale-node-exporter", role="server", mountpoint="/media"}
            / node_filesystem_size_bytes{job="tailscale-node-exporter", role="server", mountpoint="/media"}) < 0.05
          '';
          "for" = "30m";
          labels.severity = "warn";
          annotations = {
            summary = "media pool <5% free on {{ $labels.tailscale_hostname }}:/media";
            description = "{{ $labels.tailscale_hostname }} /media is below 5% free ({{ $value | humanizePercentage }} remaining).";
          };
        }
        {
          alert = "HighMemoryUsage";
          # count ZFS ARC (MRU + MFU) as reclaimable so ZFS hosts dont false-fire while caching disk
          expr = ''
            (1 - ((node_memory_MemAvailable_bytes{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"}
              + ((node_zfs_arc_mru_size{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"}
                  + node_zfs_arc_mfu_size{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"})
                 or (0 * node_memory_MemAvailable_bytes{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"})))
            / node_memory_MemTotal_bytes{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"})) > 0.90
          '';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "high memory usage on {{ $labels.tailscale_hostname }}";
            description = "{{ $labels.tailscale_hostname }} has used >90% non-ARC memory ({{ $value | humanizePercentage }}) for 15 minutes.";
          };
        }
        {
          alert = "SystemdUnitFailed";
          expr = ''node_systemd_unit_state{job="tailscale-node-exporter", role="server", state="failed"} == 1'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "systemd unit {{ $labels.name }} failed on {{ $labels.tailscale_hostname }}";
            description = "unit {{ $labels.name }} on {{ $labels.tailscale_hostname }} has been in failed state for 5 minutes.";
          };
        }
        {
          alert = "SmartDriveUnhealthy";
          expr = ''smartctl_device_smart_status{job="smartctl"} == 0'';
          "for" = "5m";
          labels.severity = "page";
          annotations = {
            summary = "SMART failure on {{ $labels.host }} ({{ $labels.device }})";
            description = "drive {{ $labels.device }} on {{ $labels.host }} is reporting SMART failure!!";
          };
        }
        {
          alert = "SmartDriveCriticalWarning";
          expr = ''smartctl_device_critical_warning{job="smartctl"} > 0'';
          "for" = "5m";
          labels.severity = "page";
          annotations = {
            summary = "NVMe critical warning on {{ $labels.host }} ({{ $labels.device }})";
            description = "drive {{ $labels.device }} on {{ $labels.host }} raised NVMe critical_warning bitmask {{ $value }}.";
          };
        }
        {
          alert = "SmartDriveHot";
          expr = ''smartctl_device_temperature{job="smartctl", temperature_type="current"} > 65'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "hot drive on {{ $labels.host }} ({{ $labels.device }}: {{ $value }}C)";
            description = "drive {{ $labels.device }} on {{ $labels.host }} has been above 65C ({{ $value }}C) for 10 minutes.";
          };
        }
        {
          alert = "ZfsPoolUnhealthy";
          expr = ''node_zfs_zpool_state{job="tailscale-node-exporter", role="server", state!="online"} == 1'';
          "for" = "2m";
          labels.severity = "page";
          annotations = {
            summary = "ZFS pool {{ $labels.zpool }} is {{ $labels.state }} on {{ $labels.tailscale_hostname }}";
            description = "ZFS pool {{ $labels.zpool }} on {{ $labels.tailscale_hostname }} entered state {{ $labels.state }}!!";
          };
        }
        {
          alert = "HardwareTempNearCritical";
          expr = ''(node_hwmon_temp_celsius{job="tailscale-node-exporter", role="server"} > 0) >= on(instance, chip, sensor) ((node_hwmon_temp_crit_celsius{job="tailscale-node-exporter", role="server"} > 0) - 5)'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "hardware temp near crit on {{ $labels.tailscale_hostname }} ({{ $labels.chip }} {{ $labels.sensor }}: {{ $value }}C)";
            description = "sensor {{ $labels.chip }}/{{ $labels.sensor }} on {{ $labels.tailscale_hostname }} is at {{ $value }}C (within 5C of hardware critical).";
          };
        }
      ];
    }

    {
      name = "ghostholding-bgp";
      rules = [
        {
          alert = "KomoPublicUnreachable";
          expr = ''probe_success{job="blackbox-icmp", service="komo-uplink"} == 0'';
          "for" = "2m";
          labels.severity = "page";
          annotations = {
            summary = "KOMO public uplink (199.255.18.181) unreachable from SFO";
            description = "ICMP probe from monitoring (SFO) to ghostholding's public IP 199.255.18.181 has failed for 2 minutes.";
          };
        }
        {
          alert = "BirdExporterDown";
          expr = ''up{job="bird"} == 0'';
          "for" = "3m";
          labels.severity = "warn";
          annotations = {
            summary = "bird_exporter on ghostholding is unreachable";
            description = "vmagent cannot scrape bird_exporter on ghostholding:9324.";
          };
        }
        {
          alert = "BirdBgpUpstreamDown";
          expr = ''bird_protocol_up{job="bird", proto="BGP", name=~"cofractal.*"} == 0'';
          "for" = "1m";
          labels.severity = "page";
          annotations = {
            summary = "BGP upstream session {{ $labels.name }} (IPv{{ $labels.ip_version }}) is down";
            description = "BIRD BGP session {{ $labels.name }} (IPv{{ $labels.ip_version }}) on ghostholding has been down for >1 minute.";
          };
        }
        {
          alert = "BirdExportedPrefixesDropped";
          expr = ''bird_protocol_prefix_export_count{job="bird", proto="BGP", name=~"cofractal.*"} == 0'';
          "for" = "2m";
          labels.severity = "page";
          annotations = {
            summary = "AS395388 exporting 0 IPv{{ $labels.ip_version }} prefixes on {{ $labels.name }}";
            description = "BIRD is exporting 0 IPv{{ $labels.ip_version }} prefixes to upstream {{ $labels.name }} on ghostholding!!";
          };
        }
        {
          alert = "BirdBgpToolsDown";
          expr = ''bird_protocol_up{job="bird", proto="BGP", name="bgptools"} == 0'';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "bgp.tools feed session down on ghostholding";
            description = "BIRD session bgptools (IPv{{ $labels.ip_version }}) has been down for 15 minutes.";
          };
        }
        {
          alert = "BirdRpkiSessionDown";
          expr = ''bird_protocol_up{job="bird", proto="RPKI"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "BIRD RPKI RTR session to routinator is down";
            description = "BIRD's RTR session {{ $labels.name }} to local routinator has been down for 5 minutes (failing open).";
          };
        }
        {
          alert = "RoutinatorStale";
          expr = ''routinator_last_update_done{job="routinator"} > 7200'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "routinator RPKI cache on ghostholding is stale";
            description = "routinator hasn't completed an RPKI update in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "RoutinatorLowVrps";
          expr = ''routinator_vrps_final{job="routinator"} < 100000'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "routinator VRP count abnormally low ({{ $value }})";
            description = "routinator on ghostholding has fewer than 100k VRPs ({{ $value }}).";
          };
        }
      ];
    }

    {
      name = "services-and-deploys";
      rules = [
        {
          alert = "CertAuthorityDown";
          expr = ''probe_success{job="blackbox-http", service="step-ca"} == 0'';
          "for" = "2m";
          labels.severity = "page";
          annotations = {
            summary = "step-ca (cert-authority.tail09d5b.ts.net/health) is down";
            description = "HTTPS probe to https://cert-authority.tail09d5b.ts.net/health from monitoring has failed for 2 minutes.";
          };
        }
        {
          alert = "OpenBaoDown";
          expr = ''probe_success{job="blackbox-http", service="openbao"} == 0'';
          "for" = "2m";
          labels.severity = "page";
          annotations = {
            summary = "OpenBao (secrets.t4t.net/v1/sys/health) is down or sealed";
            description = "HTTPS probe to https://secrets.t4t.net/v1/sys/health from monitoring has failed for 2 minutes (down or sealed).";
          };
        }
        {
          alert = "TlsCertExpiringCritical";
          # step-ca (24h) and openbao (48h) use short-lived auto-renewing internal certs below
          expr = ''(probe_ssl_earliest_cert_expiry{job="blackbox-http", service!~"step-ca|openbao"} - time()) < 3 * 86400'';
          "for" = "10m";
          labels.severity = "page";
          annotations = {
            summary = "TLS cert for {{ $labels.service }} expires in <3 days";
            description = "certificate on {{ $labels.instance }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "TlsCertExpiringSoon";
          expr = ''(probe_ssl_earliest_cert_expiry{job="blackbox-http", service!~"step-ca|openbao"} - time()) < 14 * 86400'';
          "for" = "1h";
          labels.severity = "warn";
          annotations = {
            summary = "TLS cert for {{ $labels.service }} expires in <14 days";
            description = "certificate on {{ $labels.instance }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "StepCaCertExpiring";
          expr = ''(probe_ssl_earliest_cert_expiry{job="blackbox-http", service="step-ca"} - time()) < 6 * 3600'';
          "for" = "10m";
          labels.severity = "page";
          annotations = {
            summary = "step-ca short-lived TLS cert expires in <6h (auto-renewal stuck?)";
            description = "certificate on {{ $labels.instance }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "OpenBaoCertExpiring";
          # 48h machine leaf renews at 16h remaining; <12h means certd missed renewal for 4h
          expr = ''(probe_ssl_earliest_cert_expiry{job="blackbox-http", service="openbao"} - time()) < 12 * 3600'';
          "for" = "10m";
          labels.severity = "page";
          annotations = {
            summary = "OpenBao 48h TLS cert expires in <12h (certd renewal stuck?)";
            description = "certificate on {{ $labels.instance }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "CertdDown";
          expr = ''up{job="certd"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "certd /metrics unreachable on {{ $labels.host }}";
            description = "vmagent cannot scrape certd on {{ $labels.host }} ({{ $labels.instance }}) for 5 minutes.";
          };
        }
        {
          alert = "CertdReconcileFailed";
          expr = ''certd_last_reconcile_success{job="certd"} == 0'';
          "for" = "30m";
          labels.severity = "warn";
          annotations = {
            summary = "certd failing on {{ $labels.host }}";
            description = "certd on {{ $labels.host }} has failed to reconcile machine/SSH certificates for 30 minutes.";
          };
        }
        {
          alert = "MachineX509CertExpiringCritical";
          # 48h machine leaf renews at 16h remaining; <6h means certd failed for >10h
          expr = ''(certd_x509_not_after_timestamp_seconds{job="certd"} - time()) < 6 * 3600'';
          "for" = "10m";
          labels.severity = "page";
          annotations = {
            summary = "machine X.509 cert on {{ $labels.host }} expires in <6h";
            description = "certd machine certificate on {{ $labels.host }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "MachineX509CertExpiringSoon";
          expr = ''(certd_x509_not_after_timestamp_seconds{job="certd"} - time()) < 12 * 3600'';
          "for" = "1h";
          labels.severity = "warn";
          annotations = {
            summary = "machine X.509 cert on {{ $labels.host }} expires in <12h";
            description = "certd machine certificate on {{ $labels.host }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "MachineSSHCertExpiringCritical";
          expr = ''(certd_ssh_valid_before_timestamp_seconds{job="certd"} - time()) < 2 * 86400'';
          "for" = "10m";
          labels.severity = "page";
          annotations = {
            summary = "SSH host cert on {{ $labels.host }} expires in <2 days";
            description = "certd SSH host certificate on {{ $labels.host }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "MachineSSHCertExpiringSoon";
          expr = ''(certd_ssh_valid_before_timestamp_seconds{job="certd"} - time()) < 5 * 86400'';
          "for" = "1h";
          labels.severity = "warn";
          annotations = {
            summary = "SSH host cert on {{ $labels.host }} expires in <5 days";
            description = "certd SSH host certificate on {{ $labels.host }} expires in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "ServiceProbeDown";
          expr = ''probe_success{job="blackbox-http", service!~"step-ca|openbao"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "{{ $labels.service }} HTTP probe failed";
            description = "HTTPS probe to {{ $labels.instance }} has been failing for 5 minutes.";
          };
        }
        {
          alert = "HydraDeployFailed";
          expr = ''hydra_deploy_last_tick_success{job="tailscale-node-exporter", role="server"} == 0'';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "hydra-deploy failing on {{ $labels.tailscale_hostname }}";
            description = "hydra-deploy agent on {{ $labels.tailscale_hostname }} has failed its ticks for 15 minutes.";
          };
        }
        {
          alert = "HydraDeployStale";
          expr = ''(time() - hydra_deploy_last_tick_timestamp_seconds{job="tailscale-node-exporter", role="server", tailscale_hostname!="experimental-skin"}) > 1800'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "hydra-deploy hasn't ticked on {{ $labels.tailscale_hostname }}";
            description = "hydra-deploy on {{ $labels.tailscale_hostname }} hasn't recorded a tick in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "RebootPendingLong";
          expr = ''hydra_deploy_reboot_pending{job="tailscale-node-exporter", role="server"} == 1'';
          "for" = "48h";
          labels.severity = "warn";
          annotations = {
            summary = "{{ $labels.tailscale_hostname }} has had a kernel reboot pending for >48h";
            description = "new kernel/initrd is waiting on a manual reboot on {{ $labels.tailscale_hostname }}.";
          };
        }
      ];
    }

    {
      name = "media-and-pawsoul";
      rules = [
        {
          alert = "PawsoulDisconnected";
          expr = ''pawsoul_logged_in{job="pawsoul"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "pawsoul on {{ $labels.host }} is logged out of Soulseek";
            description = "pawsoul ({{ $labels.instance }}) has been logged out for 5 minutes.";
          };
        }
        {
          alert = "PawsoulSilentTempBan";
          expr = ''pawsoul_consecutive_empty_searches{job="pawsoul"} >= 10'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "pawsoul on {{ $labels.host }} looks silently temp-banned ({{ $value }} empty searches)";
            description = "pawsoul on {{ $labels.host }} had {{ $value }} consecutive empty searches.";
          };
        }
        {
          alert = "CratehoundCircuitBreakerOpen";
          expr = ''cratehound_circuit_breaker_open{job="cratehound"} == 1'';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "cratehound {{ $labels.source }} circuit breaker open on {{ $labels.host }}";
            description = "cratehound on {{ $labels.host }} has had its {{ $labels.source }} circuit breaker tripped for 15 minutes.";
          };
        }
        {
          alert = "CratehoundLidarrSyncStale";
          expr = ''(cratehound_sync_last_success_timestamp_seconds{job="cratehound", source="lidarr"} > 0) and ((time() - cratehound_sync_last_success_timestamp_seconds{job="cratehound", source="lidarr"}) > 1800)'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "cratehound Lidarr sync stale on {{ $labels.host }}";
            description = "cratehound on {{ $labels.host }} hasn't synced Lidarr in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "CratehoundBandcampSyncStale";
          expr = ''(cratehound_source_enabled{job="cratehound", source="bandcamp"} == 1) and (cratehound_sync_last_success_timestamp_seconds{job="cratehound", source="bandcamp"} > 0) and ((time() - cratehound_sync_last_success_timestamp_seconds{job="cratehound", source="bandcamp"}) > 7200)'';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "cratehound Bandcamp sync stale on {{ $labels.host }} (cookie expired?)";
            description = "cratehound on {{ $labels.host }} hasn't synced Bandcamp in {{ $value | humanizeDuration }}.";
          };
        }
      ];
    }

    {
      name = "nocturne";
      rules = [
        {
          alert = "NocturnePodDown";
          expr = ''up{job="nocturne"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "Nocturne Pod 4 daemon (eight-pod:3000) is unreachable";
            description = "vmagent hasn't been able to scrape eight-pod:3000/metrics for 5 minutes.";
          };
        }
        {
          alert = "NocturneFrozenLinkDown";
          expr = ''nocturne_hardware_frozen_link_up{job="nocturne"} == 0'';
          "for" = "3m";
          labels.severity = "warn";
          annotations = {
            summary = "Pod 4 Frozen thermal MCU UART link is down";
            description = "Nocturne lost serial communication with the Frozen thermal MCU for >3 minutes.";
          };
        }
        {
          alert = "NocturneSensorLinkDown";
          expr = ''nocturne_hardware_sensor_link_up{job="nocturne"} == 0'';
          "for" = "3m";
          labels.severity = "warn";
          annotations = {
            summary = "Pod 4 cover Sensor MCU UART link is down";
            description = "Nocturne lost serial communication with the cover Sensor MCU for >3 minutes.";
          };
        }
        {
          alert = "NocturneWaterTankMissing";
          expr = ''nocturne_hardware_water_tank_present{job="nocturne"} == 0'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "Pod 4 water tank is unseated/missing";
            description = "Pod 4 Frozen MCU reports water tank removed for >10 minutes.";
          };
        }
        {
          alert = "NocturneWaterLow";
          expr = ''nocturne_hardware_capwater_level_ratio{job="nocturne"} < 0.15'';
          "for" = "30m";
          labels.severity = "warn";
          annotations = {
            summary = "Pod 4 water tank is low ({{ $value | humanizePercentage }})";
            description = "Pod 4 capacitive water level has been below 15% for 30 minutes — time for a refill.";
          };
        }
        {
          alert = "NocturneHeatsinkHot";
          expr = ''nocturne_hardware_heatsink_temp_celsius{job="nocturne"} > 55'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "Pod 4 heatsink is hot ({{ $value }}C)";
            description = "Pod 4 shared Peltier heatsink has been above 55C (safety limit 62C) for 5 minutes — check hub vents/fans.";
          };
        }
        {
          alert = "NocturneBrainPodDisconnected";
          expr = ''nocturne_brain_pod_ws_connected{job="nocturne-brain"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "nocturne-brain disconnected from eight-pod /ws/raw";
            description = "Companion brain on {{ $labels.host }} hasn't been connected to eight-pod's raw telemetry stream for 5 minutes.";
          };
        }
        {
          alert = "NocturneBrainHealthError";
          expr = ''nocturne_brain_health_has_token{job="nocturne-brain"} == 1 and nocturne_brain_health_error{job="nocturne-brain"} == 1'';
          "for" = "30m";
          labels.severity = "warn";
          annotations = {
            summary = "nocturne-brain Google Health sync error ({{ $labels.side }} side)";
            description = "Google Health background sync for {{ $labels.side }} side has been in error state for 30 minutes (OAuth token expired?).";
          };
        }
        {
          alert = "NocturneRecorderDown";
          expr = ''node_systemd_unit_state{job="tailscale-node-exporter", name="nocturne-recorder.service", state="active"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "nocturne-recorder.service is not active on {{ $labels.tailscale_hostname }}";
            description = "nocturne-recorder.service has been down or crash-looping for 5 minutes — raw Pod 4 telemetry is not being archived.";
          };
        }
        {
          alert = "NocturneRecorderArchivesUnreadable";
          expr = ''up{job="nocturne-brain"} == 1 and nocturne_recorder_archive_files{job="nocturne-brain"} == 0'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "nocturne-brain sees 0 raw telemetry archives";
            description = "nocturne-brain is up but reports 0 readable .jsonl.gz files in /run/nocturne-recorder for 10 minutes (bind-mount or permission regression?).";
          };
        }
        {
          alert = "NocturneRecorderArchiveStale";
          expr = ''(nocturne_recorder_latest_archive_mtime_timestamp_seconds{job="nocturne-brain"} > 0) and ((time() - nocturne_recorder_latest_archive_mtime_timestamp_seconds{job="nocturne-brain"}) > 300)'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "nocturne-recorder raw telemetry archive is stale";
            description = "Newest raw .jsonl.gz archive hasn't been flushed in {{ $value | humanizeDuration }} (recorder normally flushes every 60s).";
          };
        }
      ];
    }

    {
      name = "backups";
      rules = [
        {
          alert = "ResticBackupFailed";
          expr = ''node_systemd_unit_state{job="tailscale-node-exporter", name=~"restic-backups-.*\\.service", state="failed"} == 1'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "{{ $labels.name }} failed on {{ $labels.tailscale_hostname }}";
            description = "systemd backup unit {{ $labels.name }} on {{ $labels.tailscale_hostname }} is in failed state.";
          };
        }
        {
          alert = "ResticBackupStale";
          expr = ''(time() - restic_backup_last_success_timestamp_seconds{job="tailscale-node-exporter"}) > 36 * 3600'';
          "for" = "15m";
          labels.severity = "warn";
          annotations = {
            summary = "restic backup {{ $labels.repo }} stale on {{ $labels.tailscale_hostname }}";
            description = "restic repo {{ $labels.repo }} on {{ $labels.tailscale_hostname }} hasn't recorded a fresh snapshot in {{ $value | humanizeDuration }}.";
          };
        }
        {
          alert = "ResticBackupMetricsMissing";
          expr = ''node_systemd_unit_state{job="tailscale-node-exporter", name=~"restic-backups-.*\\.timer", state="active"} == 1 unless on(tailscale_hostname) count by (tailscale_hostname) (restic_backup_last_success_timestamp_seconds{job="tailscale-node-exporter"}) > 0'';
          "for" = "30m";
          labels.severity = "warn";
          annotations = {
            summary = "restic timers active on {{ $labels.tailscale_hostname }} but no restic backup metrics found";
            description = "{{ $labels.name }} is active on {{ $labels.tailscale_hostname }}, but node_exporter has no restic_backup_last_success_timestamp_seconds series for that host (metrics script broken or never ran since boot?).";
          };
        }
      ];
    }

    {
      name = "switch-tc-flower";
      rules = [
        {
          alert = "TcFlowerRuleNotOffloaded";
          expr = ''tc_flower_rule_in_hw{job="tailscale-node-exporter"} == 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "tc flower rule {{ $labels.rule }} not offloaded on {{ $labels.tailscale_hostname }}";
            description = "tc flower rule {{ $labels.rule }} (block {{ $labels.block }} / pref {{ $labels.pref }}) on {{ $labels.tailscale_hostname }} has in_hw=0.";
          };
        }
      ];
    }

    {
      name = "monitoring-self";
      rules = [
        {
          alert = "MonitoringComponentDown";
          expr = ''up{job="monitoring-self"} == 0'';
          "for" = "3m";
          labels.severity = "warn";
          annotations = {
            summary = "monitoring component {{ $labels.component }} is down";
            description = "self-scrape of {{ $labels.component }} ({{ $labels.instance }}) failed for 3 minutes.";
          };
        }
        {
          alert = "VmalertRuleEvalErrors";
          expr = ''increase(vmalert_execution_errors_total{job="monitoring-self"}[5m]) > 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "vmalert rule evaluation errors";
            description = "vmalert hit rule evaluation errors in the last 5 minutes; check journalctl -u vmalert-main.";
          };
        }
        {
          alert = "TailscalesdDiscoveryErrors";
          expr = ''increase(promscrape_discovery_http_errors_total{job="monitoring-self"}[5m]) > 0'';
          "for" = "5m";
          labels.severity = "warn";
          annotations = {
            summary = "vmagent tailscalesd HTTP SD discovery errors";
            description = "vmagent failed to fetch targets from {{ $labels.url }} (check podman-tailscalesd / Tailscale OAuth token).";
          };
        }
        {
          alert = "JournalUploadInactive";
          expr = ''node_systemd_unit_state{job="tailscale-node-exporter", name="systemd-journal-upload.service", state="active"} == 0'';
          "for" = "10m";
          labels.severity = "warn";
          annotations = {
            summary = "journal-upload inactive on {{ $labels.tailscale_hostname }}";
            description = "systemd-journal-upload.service on {{ $labels.tailscale_hostname }} has not been active for 10 minutes; SIEM logs from this host may be missing.";
          };
        }
      ];
    }
  ];
}
