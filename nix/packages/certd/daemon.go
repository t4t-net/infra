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
	now      func() time.Time
	logger   *slog.Logger

	x509Errors      uint64
	sshErrors       uint64
	x509Renewals    uint64
	sshRenewals     uint64
	consecutiveErrs int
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
		now:      now,
		logger:   logger,
	}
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
	d.writeMetrics(res)
	return res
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
	if d.cfg.MetricsPath == "" {
		return
	}
	snap := MetricsSnapshot{
		LastReconcile: d.now(),
		Success:       res.Err == nil,
		X509:          res.X509,
		SSH:           res.SSH,
		X509Errors:    d.x509Errors,
		SSHErrors:     d.sshErrors,
		X509Renewals:  d.x509Renewals,
		SSHRenewals:   d.sshRenewals,
	}
	if err := WriteMetricsFile(d.cfg.MetricsPath, snap); err != nil {
		d.logger.Warn("failed to write metrics file", "path", d.cfg.MetricsPath, "err", err)
	}
}

// Run executes the long-running daemon loop:
//  1. Optionally seeds x509 cert from legacy SeedFromDir.
//  2. Ensures a valid machine x509 cert is on disk (retrying with backoff on fresh bootstrap)
//     before signalling systemd READY=1 so downstream services (openbao, openbao-agent) never
//     race missing cert files, while booting immediately offline when valid certs already exist.
//  3. Periodically reconciles and handles reloadCh (SIGHUP) until ctx is cancelled.
func (d *Daemon) Run(ctx context.Context, reloadCh <-chan struct{}) error {
	if d.x509Mgr != nil {
		if _, err := d.x509Mgr.SeedIfNeeded(); err != nil {
			d.logger.Warn("seed from legacy directory failed", "err", err)
		}
	}

	// Startup reconcile: if x509 is enabled and no valid cert exists on disk yet, keep retrying
	// until we obtain one before calling READY=1. If a valid x509 is already present, run one
	// pass (e.g. to catch up SSH cert or renewals) and signal READY=1 even if CA is offline.
	ready := false
	for !ready {
		res := d.ReconcileOnce(ctx)
		if res.Err == nil {
			d.consecutiveErrs = 0
		} else {
			d.consecutiveErrs++
		}
		if d.x509Mgr == nil || res.X509 != nil {
			if err := d.notifier.Notify("READY=1"); err != nil {
				d.logger.Warn("sd_notify READY=1 failed", "err", err)
			}
			ready = true
			break
		}

		wait := d.errorBackoff()
		d.logger.Warn("waiting for initial machine x509 certificate before signalling READY=1", "retry_in", wait)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-reloadCh:
		case <-time.After(wait):
		}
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
