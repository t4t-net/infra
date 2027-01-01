{
  config,
  lib,
  ...
}:
{
  options.rv32ima.services.tailscalesd.enable = lib.mkEnableOption "Tailscale Prometheus service discovery daemon";

  config = lib.mkIf config.rv32ima.services.tailscalesd.enable {
    rv32ima.secrets.templates."tailscalesd/environment" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/tailscalesd" -}}{{ .Data.data.environment }}{{- end -}}'';
      restartUnits = [ "podman-tailscalesd.service" ];
    };

    virtualisation.oci-containers.containers."tailscalesd" = {
      # main
      image = "ghcr.io/cfunkhouser/tailscalesd@sha256:173de0e9cbcacbd536e2b758e77a9a9097bec70ca2620bc725bf1682c4780653";
      hostname = "tailscalesd";
      ports = [ "127.0.0.1:9242:9242" ];
      extraOptions = [
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges:true"
      ];
      environmentFiles = [
        config.rv32ima.secrets.templates."tailscalesd/environment".path
      ];
    };

    services.vmagent.prometheusConfig = {
      scrape_configs = [
        {
          job_name = "tailscale-node-exporter";
          # untrusted tailnet nodes must not be able to redirect vmagent at loopback/IMDS
          # (bare-metal hosts export ~5k-7k node_exporter samples, so cap at 50k not 5k)
          follow_redirects = false;
          sample_limit = 50000;
          http_sd_configs = [
            {
              url = "http://localhost:9242";
            }
          ];
          relabel_configs = [
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              target_label = "tailscale_hostname";
            }
            # only scrape known fleet servers (plus cattle microVMs); drop laptops/phones/unknown devices
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              regex = "(canary|cert-authority|experimental-skin|ghostholding|iris|luna-compute|monitoring|nix-builder|pawpatch|peer2peer|psychoboost|secrets)";
              action = "keep";
            }
            {
              source_labels = [ "__meta_tailscale_device_name" ];
              target_label = "tailscale_name";
            }
            # tag real servers + sites so HostDown nd site inhibitions ignore laptops/phones/tsidp
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              regex = "(ghostholding|pawpatch|peer2peer|psychoboost)";
              target_label = "site";
              replacement = "sea";
            }
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              regex = "(cert-authority|iris|monitoring|secrets)";
              target_label = "site";
              replacement = "sfo";
            }
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              regex = "experimental-skin";
              target_label = "site";
              replacement = "home";
            }
            {
              source_labels = [ "__meta_tailscale_device_hostname" ];
              regex = "(cert-authority|experimental-skin|ghostholding|iris|monitoring|pawpatch|peer2peer|psychoboost|secrets)";
              target_label = "role";
              replacement = "server";
            }
            {
              source_labels = [ "__address__" ];
              regex = "(.*)";
              replacement = "$1:9100";
              target_label = "__address__";
            }
          ];
        }
      ];
    };
  };
}
