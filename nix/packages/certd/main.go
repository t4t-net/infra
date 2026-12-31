package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
)

func main() {
	var (
		configPath   string
		systemctlBin string
		once         bool
	)
	flag.StringVar(&configPath, "config", "", "path to certd JSON configuration file")
	flag.StringVar(&systemctlBin, "systemctl", "systemctl", "path to systemctl binary for reloading units")
	flag.BoolVar(&once, "once", false, "run a single reconcile pass and exit")
	flag.Parse()

	logger := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))

	if configPath == "" {
		logger.Error("--config is required")
		os.Exit(2)
	}

	cfg, err := LoadConfig(configPath)
	if err != nil {
		logger.Error("failed to load config", "err", err)
		os.Exit(1)
	}

	rootPool, err := loadRootPool(cfg.RootCAPath)
	if err != nil {
		logger.Error("failed to load root CA", "err", err)
		os.Exit(1)
	}

	gid, err := resolveGroupID(cfg.Group)
	if err != nil {
		logger.Error("failed to resolve group", "err", err)
		os.Exit(1)
	}

	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = &tls.Config{
		RootCAs:    rootPool,
		MinVersion: tls.VersionTLS13,
	}
	httpClient := &http.Client{
		Timeout:   cfg.HTTPTimeout.Std(),
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	var x509Mgr *X509Manager
	if cfg.X509 != nil {
		x509Mgr = NewX509Manager(cfg.X509, cfg.StateDir, gid, rootPool, httpClient, nil, logger)
	}

	var sshMgr *SSHManager
	if cfg.SSH != nil {
		stepClient, err := NewStepCAClient(cfg.CAURL, httpClient, nil)
		if err != nil {
			logger.Error("failed to initialize step-ca client", "err", err)
			os.Exit(1)
		}
		sshMgr, err = NewSSHManager(cfg.SSH, stepClient, nil, logger)
		if err != nil {
			logger.Error("failed to initialize SSH cert manager", "err", err)
			os.Exit(1)
		}
	}

	reloader := SystemctlReloader{Bin: systemctlBin}
	daemon := NewDaemon(cfg, x509Mgr, sshMgr, reloader, SDNotifier{}, nil, logger)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	if once {
		if x509Mgr != nil {
			if _, err := x509Mgr.SeedIfNeeded(); err != nil {
				logger.Warn("seed from legacy directory failed", "err", err)
			}
		}
		res := daemon.ReconcileOnce(ctx)
		if res.Err != nil {
			logger.Error("reconcile failed", "err", res.Err)
			os.Exit(1)
		}
		return
	}

	sighup := make(chan os.Signal, 1)
	signal.Notify(sighup, syscall.SIGHUP)
	defer signal.Stop(sighup)
	reloadCh := make(chan struct{}, 1)
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-sighup:
				select {
				case reloadCh <- struct{}{}:
				default:
				}
			}
		}
	}()

	if err := daemon.Run(ctx, reloadCh); err != nil {
		logger.Error("daemon exited with error", "err", err)
		os.Exit(1)
	}
}

func loadRootPool(path string) (*x509.CertPool, error) {
	pemBytes, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read root CA %q: %w", path, err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		return nil, fmt.Errorf("no valid PEM certificates found in %q", path)
	}
	return pool, nil
}
