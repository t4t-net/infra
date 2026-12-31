package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"slices"
	"strings"
	"time"
)

// Duration wraps time.Duration for clean JSON string decoding (e.g. "15m", "30s").
type Duration time.Duration

func (d *Duration) UnmarshalJSON(b []byte) error {
	if string(b) == "null" {
		return nil
	}
	var s string
	if err := json.Unmarshal(b, &s); err == nil {
		if s == "" {
			*d = 0
			return nil
		}
		parsed, err := time.ParseDuration(s)
		if err != nil {
			return fmt.Errorf("invalid duration %q: %w", s, err)
		}
		*d = Duration(parsed)
		return nil
	}
	var ns int64
	if err := json.Unmarshal(b, &ns); err != nil {
		return fmt.Errorf("duration must be a string or integer nanoseconds: %w", err)
	}
	*d = Duration(ns)
	return nil
}

func (d Duration) Std() time.Duration {
	return time.Duration(d)
}

type Config struct {
	CAURL             string      `json:"ca_url"`
	RootCAPath        string      `json:"root_ca_path"`
	StateDir          string      `json:"state_dir"`
	Group             string      `json:"group"`
	MetricsListenAddr string      `json:"metrics_listen_addr"`
	ReadyTarget       string      `json:"ready_target"`
	CheckEvery        Duration    `json:"check_every"`
	HTTPTimeout       Duration    `json:"http_timeout"`
	X509              *X509Config `json:"x509"`
	SSH               *SSHConfig  `json:"ssh"`
}

type X509Config struct {
	DirectoryURL     string   `json:"directory_url"`
	Email            string   `json:"email"`
	Domains          []string `json:"domains"`
	HTTP01ListenAddr string   `json:"http01_listen_addr"`
	RenewBeforeFrac  float64  `json:"renew_before_frac"`
	SeedFromDir      string   `json:"seed_from_dir"`
	ReloadUnits      []string `json:"reload_units"`
}

type SSHConfig struct {
	HostKeyPath       string   `json:"host_key_path"`
	HostPubKeyPath    string   `json:"host_pub_key_path"`
	CertPath          string   `json:"cert_path"`
	HostCAPubPath     string   `json:"host_ca_pub_path"`
	KeyID             string   `json:"key_id"`
	Principals        []string `json:"principals"`
	X5CProvisioner    string   `json:"x5c_provisioner"`
	SSHPOPProvisioner string   `json:"sshpop_provisioner"`
	RenewBeforeFrac   float64  `json:"renew_before_frac"`
	ReloadUnits       []string `json:"reload_units"`
}

func LoadConfig(path string) (*Config, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read config %q: %w", path, err)
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return nil, fmt.Errorf("parse config %q: %w", path, err)
	}
	if err := cfg.ApplyDefaultsAndValidate(); err != nil {
		return nil, err
	}
	return &cfg, nil
}

func validateHTTPSURL(raw, field string) error {
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("%s %q: %w", field, raw, err)
	}
	if u.Scheme != "https" || u.Hostname() == "" {
		return fmt.Errorf("%s %q must be an https:// URL with a host", field, raw)
	}
	return nil
}

func dedupPreservingOrder(in []string, lower bool, field string) ([]string, error) {
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for i, s := range in {
		s = strings.TrimSpace(s)
		if lower {
			s = strings.ToLower(s)
		}
		if s == "" {
			return nil, fmt.Errorf("%s[%d] is empty", field, i)
		}
		if _, dup := seen[s]; dup {
			continue
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("%s must contain at least one entry", field)
	}
	return out, nil
}

func (c *Config) ApplyDefaultsAndValidate() error {
	c.CAURL = strings.TrimRight(strings.TrimSpace(c.CAURL), "/")
	if c.CAURL == "" {
		return fmt.Errorf("ca_url is required")
	}
	if err := validateHTTPSURL(c.CAURL, "ca_url"); err != nil {
		return err
	}
	if c.RootCAPath == "" {
		return fmt.Errorf("root_ca_path is required")
	}
	if c.StateDir == "" {
		c.StateDir = "/var/lib/certd"
	}
	if c.CheckEvery.Std() <= 0 {
		c.CheckEvery = Duration(15 * time.Minute)
	}
	if c.HTTPTimeout.Std() <= 0 {
		c.HTTPTimeout = Duration(30 * time.Second)
	}

	if c.X509 != nil {
		if c.X509.DirectoryURL == "" {
			c.X509.DirectoryURL = c.CAURL + "/acme/acme/directory"
		}
		if err := validateHTTPSURL(c.X509.DirectoryURL, "x509.directory_url"); err != nil {
			return err
		}
		domains, err := dedupPreservingOrder(c.X509.Domains, true, "x509.domains")
		if err != nil {
			return err
		}
		c.X509.Domains = domains
		if c.X509.HTTP01ListenAddr == "" {
			c.X509.HTTP01ListenAddr = ":80"
		}
		if strings.HasPrefix(c.X509.HTTP01ListenAddr, "unix:") && strings.TrimPrefix(c.X509.HTTP01ListenAddr, "unix:") == "" {
			return fmt.Errorf("x509.http01_listen_addr unix socket path is empty")
		}
		// !(frac > 0 && frac < 1) also catches NaN.
		if !(c.X509.RenewBeforeFrac > 0 && c.X509.RenewBeforeFrac < 1) {
			c.X509.RenewBeforeFrac = 1.0 / 3.0
		}
		c.X509.ReloadUnits = slices.Compact(c.X509.ReloadUnits)
	}

	if c.SSH != nil {
		if c.SSH.HostKeyPath == "" {
			return fmt.Errorf("ssh.host_key_path is required")
		}
		if c.SSH.HostPubKeyPath == "" {
			c.SSH.HostPubKeyPath = c.SSH.HostKeyPath + ".pub"
		}
		if c.SSH.CertPath == "" {
			c.SSH.CertPath = c.SSH.HostKeyPath + "-cert.pub"
		}
		if c.SSH.HostCAPubPath == "" {
			return fmt.Errorf("ssh.host_ca_pub_path is required")
		}
		c.SSH.KeyID = strings.TrimSpace(c.SSH.KeyID)
		if c.SSH.KeyID == "" {
			return fmt.Errorf("ssh.key_id is required")
		}
		principals, err := dedupPreservingOrder(c.SSH.Principals, false, "ssh.principals")
		if err != nil {
			return err
		}
		c.SSH.Principals = principals
		if c.SSH.X5CProvisioner == "" {
			c.SSH.X5CProvisioner = "x5c"
		}
		if c.SSH.SSHPOPProvisioner == "" {
			c.SSH.SSHPOPProvisioner = "sshpop"
		}
		if !(c.SSH.RenewBeforeFrac > 0 && c.SSH.RenewBeforeFrac < 1) {
			c.SSH.RenewBeforeFrac = 1.0 / 3.0
		}
		c.SSH.ReloadUnits = slices.Compact(c.SSH.ReloadUnits)
	}

	if c.X509 == nil && c.SSH == nil {
		return fmt.Errorf("at least one of x509 or ssh must be configured")
	}
	return nil
}
