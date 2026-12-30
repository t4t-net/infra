package main

import (
	"fmt"
	"strings"
	"time"
)

type MetricsSnapshot struct {
	LastReconcile time.Time
	Success       bool
	X509          *X509State
	SSH           *SSHState
	X509Errors    uint64
	SSHErrors     uint64
	X509Renewals  uint64
	SSHRenewals   uint64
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

	if s.X509 != nil {
		b.WriteString("# HELP certd_x509_not_before_timestamp_seconds Machine X.509 certificate NotBefore unix timestamp.\n")
		b.WriteString("# TYPE certd_x509_not_before_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_x509_not_before_timestamp_seconds %d\n", s.X509.NotBefore.Unix())

		b.WriteString("# HELP certd_x509_not_after_timestamp_seconds Machine X.509 certificate NotAfter unix timestamp.\n")
		b.WriteString("# TYPE certd_x509_not_after_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_x509_not_after_timestamp_seconds %d\n", s.X509.NotAfter.Unix())
	}

	if s.SSH != nil {
		b.WriteString("# HELP certd_ssh_valid_after_timestamp_seconds SSH host certificate ValidAfter unix timestamp.\n")
		b.WriteString("# TYPE certd_ssh_valid_after_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_ssh_valid_after_timestamp_seconds %d\n", s.SSH.ValidAfter.Unix())

		b.WriteString("# HELP certd_ssh_valid_before_timestamp_seconds SSH host certificate ValidBefore unix timestamp.\n")
		b.WriteString("# TYPE certd_ssh_valid_before_timestamp_seconds gauge\n")
		fmt.Fprintf(&b, "certd_ssh_valid_before_timestamp_seconds %d\n", s.SSH.ValidBefore.Unix())
	}

	return []byte(b.String())
}

func WriteMetricsFile(path string, snap MetricsSnapshot) error {
	if path == "" {
		return nil
	}
	return atomicWriteFile(path, RenderMetrics(snap), 0o644, -1)
}
