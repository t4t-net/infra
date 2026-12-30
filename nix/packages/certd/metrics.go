package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

// MetricsSnapshot holds only scalar timestamps and counters so the HTTP metrics
// store never retains private key or certificate object references.
type MetricsSnapshot struct {
	LastReconcile time.Time
	Success       bool
	HasX509       bool
	X509NotBefore time.Time
	X509NotAfter  time.Time
	HasSSH        bool
	SSHValidAfter time.Time
	SSHValidBefore time.Time
	X509Errors    uint64
	SSHErrors     uint64
	X509Renewals  uint64
	SSHRenewals   uint64
}

type MetricsStore struct {
	mu   sync.RWMutex
	snap MetricsSnapshot
	set  bool
}

func (m *MetricsStore) Update(snap MetricsSnapshot) {
	m.mu.Lock()
	m.snap = snap
	m.set = true
	m.mu.Unlock()
}

func (m *MetricsStore) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", func(w http.ResponseWriter, r *http.Request) {
		m.mu.RLock()
		snap := m.snap
		set := m.set
		m.mu.RUnlock()

		w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
		if !set {
			_, _ = w.Write([]byte("# certd has not completed its first reconcile yet\n"))
			return
		}
		_, _ = w.Write(RenderMetrics(snap))
	})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = w.Write([]byte("ok\n"))
	})
	return mux
}

type MetricsServer struct {
	ln    net.Listener
	srv   *http.Server
	errCh chan error
}

func StartMetricsServer(addr string, store *MetricsStore, logger *slog.Logger) (*MetricsServer, error) {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("listen metrics %q: %w", addr, err)
	}
	srv := &http.Server{
		Handler:           store.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	errCh := make(chan error, 1)
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("metrics HTTP server failed", "addr", addr, "err", err)
			errCh <- err
		}
	}()
	logger.Info("serving Prometheus metrics", "addr", ln.Addr().String())
	return &MetricsServer{ln: ln, srv: srv, errCh: errCh}, nil
}

func (s *MetricsServer) Addr() string {
	return s.ln.Addr().String()
}

func (s *MetricsServer) Err() <-chan error {
	return s.errCh
}

func (s *MetricsServer) Close() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := s.srv.Shutdown(ctx); err != nil {
		_ = s.srv.Close()
	}
}

func RenderMetrics(s MetricsSnapshot) []byte {
	var b strings.Builder

	b.WriteString("# HELP certd_last_reconcile_timestamp_seconds Unix timestamp of the last reconcile attempt.\n")
	b.WriteString("# TYPE certd_last_reconcile_timestamp_seconds gauge\n")
	fmt.Fprintf(&b, "certd_last_reconcile_timestamp_seconds %d\n", s.LastReconcile.Unix())

	b.WriteString("# HELP certd_last_reconcile_success 1 if the last reconcile succeeded for all enabled certs, 0 otherwise.\n")
	b.WriteString("# TYPE certd_last_reconcile_success gauge\n")
	if s.Success {
		b.WriteString("certd_last_reconcile_success 1\n")
	} else {
		b.WriteString("certd_last_reconcile_success 0\n")
	}

	b.WriteString("# HELP certd_reconcile_errors_total Total reconcile errors by certificate kind.\n")
	b.WriteString("# TYPE certd_reconcile_errors_total counter\n")
	fmt.Fprintf(&b, "certd_reconcile_errors_total{kind=\"x509\"} %d\n", s.X509Errors)
	fmt.Fprintf(&b, "certd_reconcile_errors_total{kind=\"ssh\"} %d\n", s.SSHErrors)

	b.WriteString("# HELP certd_renewals_total Total certificate issuances/renewals written by kind.\n")
	b.WriteString("# TYPE certd_renewals_total counter\n")
	fmt.Fprintf(&b, "certd_renewals_total{kind=\"x509\"} %d\n", s.X509Renewals)
	fmt.Fprintf(&b, "certd_renewals_total{kind=\"ssh\"} %d\n", s.SSHRenewals)

	if s.HasX509 {
		b.WriteString("# HELP certd_x509_not_before_timestamp_seconds Machine X.509 certificate NotBefore unix timestamp.\n")
		b.WriteString("# TYPE certd_x509_not_before_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_x509_not_before_timestamp_seconds %d\n", s.X509NotBefore.Unix())

		b.WriteString("# HELP certd_x509_not_after_timestamp_seconds Machine X.509 certificate NotAfter unix timestamp.\n")
		b.WriteString("# TYPE certd_x509_not_after_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_x509_not_after_timestamp_seconds %d\n", s.X509NotAfter.Unix())
	}

	if s.HasSSH {
		b.WriteString("# HELP certd_ssh_valid_after_timestamp_seconds SSH host certificate ValidAfter unix timestamp.\n")
		b.WriteString("# TYPE certd_ssh_valid_after_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_ssh_valid_after_timestamp_seconds %d\n", s.SSHValidAfter.Unix())

		b.WriteString("# HELP certd_ssh_valid_before_timestamp_seconds SSH host certificate ValidBefore unix timestamp.\n")
		b.WriteString("# TYPE certd_ssh_valid_before_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_ssh_valid_before_timestamp_seconds %d\n", s.SSHValidBefore.Unix())
	}

	return []byte(b.String())
}
