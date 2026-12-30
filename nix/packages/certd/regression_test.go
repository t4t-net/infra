package main

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"math"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestConfigValidation(t *testing.T) {
	cfg := &Config{
		CAURL:      "http://ca.t4t.net",
		RootCAPath: "/etc/root.crt",
		X509:       &X509Config{Domains: []string{"host.t4t.net"}},
	}
	if err := cfg.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected http:// ca_url to be rejected")
	}

	cfg2 := &Config{
		CAURL:      "https://ca.t4t.net/",
		RootCAPath: "/etc/root.crt",
		X509: &X509Config{
			Domains:         []string{"Host.T4T.Net", "host.t4t.net", "a.ts.net"},
			RenewBeforeFrac: math.NaN(),
		},
		SSH: &SSHConfig{
			HostKeyPath:   "/etc/ssh/ssh_host_ed25519_key",
			HostCAPubPath: "/etc/ssh/ca.pub",
			KeyID:         "host.t4t.net",
			Principals:    []string{"host.t4t.net", "host", "host"},
		},
	}
	if err := cfg2.ApplyDefaultsAndValidate(); err != nil {
		t.Fatalf("unexpected validation err: %v", err)
	}
	if !slices.Equal(cfg2.X509.Domains, []string{"host.t4t.net", "a.ts.net"}) {
		t.Fatalf("domains not normalized/deduped: %v", cfg2.X509.Domains)
	}
	if !slices.Equal(cfg2.SSH.Principals, []string{"host.t4t.net", "host"}) {
		t.Fatalf("principals not deduped: %v", cfg2.SSH.Principals)
	}
	if !(cfg2.X509.RenewBeforeFrac > 0 && cfg2.X509.RenewBeforeFrac < 1) {
		t.Fatalf("NaN renew_before_frac should default to 1/3, got %v", cfg2.X509.RenewBeforeFrac)
	}

	cfg3 := &Config{
		CAURL:      "https://ca.t4t.net",
		RootCAPath: "/etc/root.crt",
		SSH: &SSHConfig{
			HostKeyPath:   "/etc/ssh/ssh_host_ed25519_key",
			HostCAPubPath: "/etc/ssh/ca.pub",
			KeyID:         "host.t4t.net",
			Principals:    []string{"   "},
		},
	}
	if err := cfg3.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected whitespace-only principal to be rejected")
	}
}

func TestX509Validation_RejectsMissingEKUAndCACerts(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	pki := newTestPKI(t, now)
	mgr := NewX509Manager(&X509Config{
		Domains:         []string{"box.sea.t4t.net"},
		RenewBeforeFrac: 1.0 / 3.0,
	}, t.TempDir(), -1, pki.rootPool, nil, func() time.Time { return now }, quietLogger())

	issueCustom := func(isCA bool, ekus []x509.ExtKeyUsage) ([]*x509.Certificate, *ecdsa.PrivateKey) {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		tmpl := &x509.Certificate{
			SerialNumber:          big.NewInt(time.Now().UnixNano()),
			Subject:               pkix.Name{CommonName: "box.sea.t4t.net"},
			DNSNames:              []string{"box.sea.t4t.net"},
			NotBefore:             now.Add(-time.Hour),
			NotAfter:              now.Add(90 * 24 * time.Hour),
			KeyUsage:              x509.KeyUsageDigitalSignature,
			ExtKeyUsage:           ekus,
			BasicConstraintsValid: true,
			IsCA:                  isCA,
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, pki.interCert, &k.PublicKey, pki.interKey)
		if err != nil {
			t.Fatal(err)
		}
		leaf, err := x509.ParseCertificate(der)
		if err != nil {
			t.Fatal(err)
		}
		return []*x509.Certificate{leaf, pki.interCert}, k
	}

	// Missing ClientAuth must be rejected
	chain, key := issueCustom(false, []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth})
	if _, err := mgr.validateChainAndKey(chain, key); err == nil {
		t.Fatal("expected cert lacking ClientAuth EKU to fail validation")
	}

	// Missing ServerAuth must be rejected
	chain, key = issueCustom(false, []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth})
	if _, err := mgr.validateChainAndKey(chain, key); err == nil {
		t.Fatal("expected cert lacking ServerAuth EKU to fail validation")
	}

	// CA cert must be rejected
	chain, key = issueCustom(true, []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth})
	if _, err := mgr.validateChainAndKey(chain, key); err == nil {
		t.Fatal("expected leaf with IsCA=true to fail validation")
	}
}

func TestSSHValidation_RejectsWrongCAUserCertAndInfinity(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return now }
	pki := newTestPKI(t, now)
	otherPKI := newTestPKI(t, now)
	dir := t.TempDir()

	keyPath, pubPath, _, hostPub := writeTestHostSSHKey(t, dir)
	caPubPath := filepath.Join(dir, "ssh-host-ca.pub")
	if err := os.WriteFile(caPubPath, ssh.MarshalAuthorizedKey(pki.sshCAPub), 0o644); err != nil {
		t.Fatal(err)
	}

	cfg := &SSHConfig{
		HostKeyPath:       keyPath,
		HostPubKeyPath:    pubPath,
		CertPath:          keyPath + "-cert.pub",
		HostCAPubPath:     caPubPath,
		KeyID:             "box.sea.t4t.net",
		Principals:        []string{"box.sea.t4t.net"},
		X5CProvisioner:    "x5c",
		SSHPOPProvisioner: "sshpop",
		RenewBeforeFrac:   1.0 / 3.0,
	}
	mgr, err := NewSSHManager(cfg, nil, nowFn, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	// Wrong CA
	wrongCACert := otherPKI.signSSHCert(t, hostPub, "box.sea.t4t.net", []string{"box.sea.t4t.net"}, now.Add(-time.Minute), now.Add(24*time.Hour))
	if _, err := mgr.validateCert(wrongCACert, hostPub); err == nil {
		t.Fatal("expected cert signed by untrusted CA to be rejected")
	}

	// UserCert instead of HostCert
	userCert := &ssh.Certificate{
		Key:             hostPub,
		CertType:        ssh.UserCert,
		KeyId:           "box.sea.t4t.net",
		ValidPrincipals: []string{"box.sea.t4t.net"},
		ValidAfter:      uint64(now.Add(-time.Minute).Unix()),
		ValidBefore:     uint64(now.Add(24 * time.Hour).Unix()),
	}
	if err := userCert.SignCert(rand.Reader, pki.sshCASigner); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.validateCert(userCert, hostPub); err == nil {
		t.Fatal("expected UserCert to be rejected")
	}

	// CertTimeInfinity
	infCert := &ssh.Certificate{
		Key:             hostPub,
		CertType:        ssh.HostCert,
		KeyId:           "box.sea.t4t.net",
		ValidPrincipals: []string{"box.sea.t4t.net"},
		ValidAfter:      uint64(now.Add(-time.Minute).Unix()),
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := infCert.SignCert(rand.Reader, pki.sshCASigner); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.validateCert(infCert, hostPub); err == nil {
		t.Fatal("expected CertTimeInfinity SSH cert to be rejected")
	}
}

func TestSSHReconcile_InvalidPOPFallsBackAndKeepsValidX5C(t *testing.T) {
	curNow := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return curNow }
	pki := newTestPKI(t, curNow)
	otherPKI := newTestPKI(t, curNow)
	dir := t.TempDir()

	keyPath, pubPath, _, hostPub := writeTestHostSSHKey(t, dir)
	caPubPath := filepath.Join(dir, "ssh-host-ca.pub")
	if err := os.WriteFile(caPubPath, ssh.MarshalAuthorizedKey(pki.sshCAPub), 0o644); err != nil {
		t.Fatal(err)
	}

	leafChain, leafKey := pki.issueLeaf(t, "box.sea.t4t.net", []string{"box.sea.t4t.net"}, curNow.Add(-time.Hour), curNow.Add(365*24*time.Hour))
	x509State := &X509State{Chain: leafChain, Leaf: leafChain[0], PrivateKey: leafKey}

	// Post-x5c SSHPOP returns an invalid cert (wrong CA) with longer validity -> must keep valid 8h x5c cert!
	badCert := otherPKI.signSSHCert(t, hostPub, "box.sea.t4t.net", []string{"box.sea.t4t.net"}, curNow.Add(-time.Minute), curNow.Add(60*24*time.Hour))
	ca := &fakeSSHCA{
		t:           t,
		pki:         pki,
		now:         nowFn,
		x5cDuration: 8 * time.Hour,
		popDuration: 30 * 24 * time.Hour,
		badPOPCert:  badCert,
	}
	cfg := &SSHConfig{
		HostKeyPath:       keyPath,
		HostPubKeyPath:    pubPath,
		CertPath:          keyPath + "-cert.pub",
		HostCAPubPath:     caPubPath,
		KeyID:             "box.sea.t4t.net",
		Principals:        []string{"box.sea.t4t.net"},
		X5CProvisioner:    "x5c",
		SSHPOPProvisioner: "sshpop",
		RenewBeforeFrac:   1.0 / 3.0,
	}
	mgr, err := NewSSHManager(cfg, ca, nowFn, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	st, changed, err := mgr.Reconcile(context.Background(), x509State)
	if err != nil || !changed || st == nil {
		t.Fatalf("expected valid x5c cert to be kept despite invalid sshpop upgrade: st=%v changed=%v err=%v", st, changed, err)
	}
	if st.ValidBefore.Sub(curNow) > 9*time.Hour {
		t.Fatalf("should have kept 8h x5c cert, got validBefore=%s", st.ValidBefore)
	}
}

func TestDaemon_ExpiredCertTimestampsStayInMetrics(t *testing.T) {
	curNow := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return curNow }
	pki := newTestPKI(t, curNow)
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "state")

	cfg := &Config{
		CAURL:      "https://ca.t4t.net",
		StateDir:   stateDir,
		CheckEvery: Duration(15 * time.Minute),
		X509: &X509Config{
			Domains:         []string{"box.sea.t4t.net"},
			RenewBeforeFrac: 1.0 / 3.0,
		},
	}

	failObtain := false
	x509Mgr := NewX509Manager(cfg.X509, stateDir, -1, pki.rootPool, nil, nowFn, quietLogger())
	x509Mgr.obtainOverride = func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
		if failObtain {
			return nil, nil, errors.New("ca down")
		}
		chain, key := pki.issueLeaf(t, "box.sea.t4t.net", []string{"box.sea.t4t.net"}, curNow.Add(-time.Minute), curNow.Add(24*time.Hour))
		return chain, key, nil
	}

	d := NewDaemon(cfg, x509Mgr, nil, &fakeReloader{}, &fakeNotifier{}, nowFn, quietLogger())
	if res := d.ReconcileOnce(context.Background()); res.Err != nil {
		t.Fatalf("initial reconcile failed: %v", res.Err)
	}

	// Expire the cert and simulate CA outage
	curNow = curNow.Add(48 * time.Hour)
	failObtain = true
	res := d.ReconcileOnce(context.Background())
	if res.Err == nil {
		t.Fatal("expected error when cert expired and CA is down")
	}

	rec := httptest.NewRecorder()
	d.Metrics().Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	body := rec.Body.String()
	if !strings.Contains(body, "certd_x509_not_after_timestamp_seconds ") {
		t.Fatalf("expired cert timestamp missing from /metrics (alerts would auto-resolve!):\n%s", body)
	}
	if !strings.Contains(body, "certd_last_reconcile_success 0") {
		t.Fatalf("expected certd_last_reconcile_success 0:\n%s", body)
	}
}

func TestDaemon_RunLifecycleAndSIGHUP(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return now }
	pki := newTestPKI(t, now)
	stateDir := t.TempDir()

	cfg := &Config{
		CAURL:             "https://ca.t4t.net",
		StateDir:          stateDir,
		MetricsListenAddr: "127.0.0.1:0",
		ReadyTarget:       "certd-certificates-valid.target",
		CheckEvery:        Duration(15 * time.Minute),
		X509: &X509Config{
			Domains:         []string{"box.sea.t4t.net"},
			RenewBeforeFrac: 1.0 / 3.0,
		},
	}

	x509Mgr := NewX509Manager(cfg.X509, stateDir, -1, pki.rootPool, nil, nowFn, quietLogger())
	x509Mgr.obtainOverride = func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
		chain, key := pki.issueLeaf(t, "box.sea.t4t.net", []string{"box.sea.t4t.net"}, now.Add(-time.Minute), now.Add(90*24*time.Hour))
		return chain, key, nil
	}

	reloader := &fakeReloader{}
	notifier := &fakeNotifier{}
	d := NewDaemon(cfg, x509Mgr, nil, reloader, notifier, nowFn, quietLogger())

	ctx, cancel := context.WithCancel(context.Background())
	reloadCh := make(chan struct{}, 1)
	doneCh := make(chan error, 1)
	go func() {
		doneCh <- d.Run(ctx, reloadCh)
	}()

	// Wait briefly for READY=1, trigger SIGHUP, then cancel cleanly
	time.Sleep(100 * time.Millisecond)
	reloadCh <- struct{}{}
	time.Sleep(50 * time.Millisecond)
	cancel()

	if err := <-doneCh; err != nil {
		t.Fatalf("Daemon.Run returned error: %v", err)
	}
	if !slices.Contains(notifier.states, "READY=1") || !slices.Contains(notifier.states, "STOPPING=1") {
		t.Fatalf("expected READY=1 and STOPPING=1 notifications, got %v", notifier.states)
	}
	if !slices.Equal(reloader.started, []string{"certd-certificates-valid.target"}) {
		t.Fatalf("expected ready target activated once, got %v", reloader.started)
	}
}
