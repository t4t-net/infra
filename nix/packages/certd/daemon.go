package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"
)

type Daemon struct {
	cfg      *Config
	x509Mgr  *X509Manager
	sshMgr   *SSHManager
	reloader UnitReloader
	notifier Notifier
	metrics  *MetricsStore
	now      func() time.Time
	logger   *slog.Logger

	x509Errors      uint64
	sshErrors       uint64
	x509Renewals    uint64
	sshRenewals     uint64
	consecutiveErrs int
	targetActivated bool
}

type ReconcileResult struct {
	X509        *X509State
	SSH         *SSHState
	X509Changed bool
	SSHChanged  bool
	Err         error
}

func NewDaemon(cfg *Config, x509Mgr *X509Manager, sshMgr *SSHManager, reloader UnitReloader, notifier Notifier, now func() time.Time, logger *slog.Logger) *Daemon {
	if now == nil {
		now = time.Now
	}
	if logger == nil {
		logger = slog.Default()
	}
	if notifier == nil {
		notifier = SDNotifier{}
	}
	return &Daemon{
		cfg:      cfg,
		x509Mgr:  x509Mgr,
		sshMgr:   sshMgr,
		reloader: reloader,
		notifier: notifier,
		metrics:  &MetricsStore{},
		now:      now,
		logger:   logger,
	}
}

func (d *Daemon) Metrics() *MetricsStore {
	return d.metrics
}

// ReconcileOnce runs a single pass across x509 and ssh cert managers, reloads downstream
// units when certificates change, and updates the Prometheus textfile metrics.
func (d *Daemon) ReconcileOnce(ctx context.Context) ReconcileResult {
	var res ReconcileResult
	var errs []error

	if d.x509Mgr != nil {
		st, changed, err := d.x509Mgr.Reconcile(ctx)
		res.X509 = st
		res.X509Changed = changed
		if err != nil {
			d.x509Errors++
			d.logger.Error("x509 reconcile failed", "err", err)
			errs = append(errs, fmt.Errorf("x509: %w", err))
		} else if changed {
			d.x509Renewals++
			d.reloadUnits(ctx, d.cfg.X509.ReloadUnits)
		}
	}

	if d.sshMgr != nil {
		st, changed, err := d.sshMgr.Reconcile(ctx, res.X509)
		res.SSH = st
		res.SSHChanged = changed
		if err != nil {
			d.sshErrors++
			d.logger.Error("ssh reconcile failed", "err", err)
			errs = append(errs, fmt.Errorf("ssh: %w", err))
		} else if changed {
			d.sshRenewals++
			d.reloadUnits(ctx, d.cfg.SSH.ReloadUnits)
		}
	}

	res.Err = errors.Join(errs...)
	if d.x509Mgr == nil || res.X509 != nil {
		d.activateReadyTarget(ctx)
	}
	d.writeMetrics(res)
	return res
}

func (d *Daemon) activateReadyTarget(ctx context.Context) {
	if d.targetActivated || d.cfg.ReadyTarget == "" || d.reloader == nil {
		return
	}
	if err := d.reloader.Start(ctx, d.cfg.ReadyTarget); err != nil {
		d.logger.Warn("failed to activate ready target", "target", d.cfg.ReadyTarget, "err", err)
		return
	}
	d.targetActivated = true
	d.logger.Info("activated ready target", "target", d.cfg.ReadyTarget)
}

func (d *Daemon) reloadUnits(ctx context.Context, units []string) {
	if d.reloader == nil {
		return
	}
	for _, unit := range units {
		if unit == "" {
			continue
		}
		if err := d.reloader.Reload(ctx, unit); err != nil {
			d.logger.Warn("failed to reload downstream unit", "unit", unit, "err", err)
		} else {
			d.logger.Info("reloaded downstream unit", "unit", unit)
		}
	}
}

func (d *Daemon) writeMetrics(res ReconcileResult) {
	d.metrics.Update(MetricsSnapshot{
		LastReconcile: d.now(),
		Success:       res.Err == nil,
		X509:          res.X509,
		SSH:           res.SSH,
		X509Errors:    d.x509Errors,
		SSHErrors:     d.sshErrors,
		X509Renewals:  d.x509Renewals,
		SSHRenewals:   d.sshRenewals,
	})
}

// Run executes the long-running daemon loop:
//  1. Optionally starts the HTTP /metrics + /healthz server if metrics_listen_addr is set.
//  2. Optionally seeds x509 cert from legacy SeedFromDir.
//  3. If valid x509 certs are already on disk, activates ReadyTarget immediately before
//     signalling systemd READY=1. Otherwise signals READY=1 immediately so boot/switch never
//     stalls waiting on the CA, and activates ReadyTarget as soon as valid x509 certs land.
//  4. Periodically reconciles and handles reloadCh (SIGHUP) until ctx is cancelled.
func (d *Daemon) Run(ctx context.Context, reloadCh <-chan struct{}) error {
	if d.cfg.MetricsListenAddr != "" {
		srv, err := StartMetricsServer(d.cfg.MetricsListenAddr, d.metrics, d.logger)
		if err != nil {
			return err
		}
		defer srv.Close()
	}

	if d.x509Mgr != nil {
		if _, err := d.x509Mgr.SeedIfNeeded(); err != nil {
			d.logger.Warn("seed from legacy directory failed", "err", err)
		}
		if st, _, _ := d.x509Mgr.CheckDisk(); st != nil {
			d.activateReadyTarget(ctx)
		}
	} else {
		d.activateReadyTarget(ctx)
	}

	if err := d.notifier.Notify("READY=1"); err != nil {
		d.logger.Warn("sd_notify READY=1 failed", "err", err)
	}

	// Run an initial reconcile right away on startup.
	res := d.ReconcileOnce(ctx)
	if res.Err == nil {
		d.consecutiveErrs = 0
	} else {
		d.consecutiveErrs++
	}

	for {
		wait := d.nextWait()
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			_ = d.notifier.Notify("STOPPING=1")
			return nil
		case <-reloadCh:
			timer.Stop()
			d.logger.Info("received SIGHUP, triggering immediate reconcile")
		case <-timer.C:
		}

		res := d.ReconcileOnce(ctx)
		if res.Err == nil {
			d.consecutiveErrs = 0
		} else {
			d.consecutiveErrs++
		}
	}
}

func (d *Daemon) errorBackoff() time.Duration {
	shift := min(max(d.consecutiveErrs-1, 0), 10)
	b := (5 * time.Second) << shift
	maxWait := d.cfg.CheckEvery.Std()
	if maxWait < 5*time.Second {
		maxWait = 5 * time.Second
	}
	return min(b, maxWait)
}

func (d *Daemon) nextWait() time.Duration {
	if d.consecutiveErrs > 0 {
		return d.errorBackoff()
	}

	wait := d.cfg.CheckEvery.Std()
	now := d.now()
	if d.x509Mgr != nil {
		if st, needsRenew, _ := d.x509Mgr.CheckDisk(); needsRenew {
			return 5 * time.Second
		} else if st != nil {
			if until := st.RenewAt.Sub(now); until > 0 && until < wait {
				wait = until
			}
		}
	}
	if d.sshMgr != nil {
		if st, _, needsRenew, _ := d.sshMgr.CheckDisk(); needsRenew {
			return 5 * time.Second
		} else if st != nil {
			if until := st.RenewAt.Sub(now); until > 0 && until < wait {
				wait = until
			}
		}
	}
	if wait < 5*time.Second {
		wait = 5 * time.Second
	}
	return wait
}
