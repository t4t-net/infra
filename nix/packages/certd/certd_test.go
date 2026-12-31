package main

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha512"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type testPKI struct {
	rootCert  *x509.Certificate
	rootKey   *ecdsa.PrivateKey
	interCert *x509.Certificate
	interKey  *ecdsa.PrivateKey
	rootPool  *x509.CertPool

	sshCAKey    ed25519.PrivateKey
	sshCASigner ssh.Signer
	sshCAPub    ssh.PublicKey
}

func newTestPKI(t *testing.T, now time.Time) *testPKI {
	t.Helper()

	rootKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	rootTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test-root-ca"},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootTmpl, rootTmpl, &rootKey.PublicKey, rootKey)
	if err != nil {
		t.Fatal(err)
	}
	rootCert, err := x509.ParseCertificate(rootDER)
	if err != nil {
		t.Fatal(err)
	}

	interKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	interTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(2),
		Subject:               pkix.Name{CommonName: "test-intermediate-ca"},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	interDER, err := x509.CreateCertificate(rand.Reader, interTmpl, rootCert, &interKey.PublicKey, rootKey)
	if err != nil {
		t.Fatal(err)
	}
	interCert, err := x509.ParseCertificate(interDER)
	if err != nil {
		t.Fatal(err)
	}

	pool := x509.NewCertPool()
	pool.AddCert(rootCert)

	_, sshCAKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sshCASigner, err := ssh.NewSignerFromKey(sshCAKey)
	if err != nil {
		t.Fatal(err)
	}

	return &testPKI{
		rootCert:    rootCert,
		rootKey:     rootKey,
		interCert:   interCert,
		interKey:    interKey,
		rootPool:    pool,
		sshCAKey:    sshCAKey,
		sshCASigner: sshCASigner,
		sshCAPub:    sshCASigner.PublicKey(),
	}
}

func (p *testPKI) issueLeaf(t *testing.T, cn string, sans []string, notBefore, notAfter time.Time) ([]*x509.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()),
		Subject:      pkix.Name{CommonName: cn},
		DNSNames:     sans,
		NotBefore:    notBefore,
		NotAfter:     notAfter,
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, p.interCert, &key.PublicKey, p.interKey)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return []*x509.Certificate{leaf, p.interCert}, key
}

func (p *testPKI) signSSHCert(t *testing.T, pub ssh.PublicKey, keyID string, principals []string, validAfter, validBefore time.Time) *ssh.Certificate {
	t.Helper()
	cert := &ssh.Certificate{
		Key:             pub,
		Serial:          uint64(time.Now().UnixNano()),
		CertType:        ssh.HostCert,
		KeyId:           keyID,
		ValidPrincipals: principals,
		ValidAfter:      uint64(validAfter.Unix()),
		ValidBefore:     uint64(validBefore.Unix()),
	}
	if err := cert.SignCert(rand.Reader, p.sshCASigner); err != nil {
		t.Fatal(err)
	}
	return cert
}

func writeTestHostSSHKey(t *testing.T, dir string) (keyPath, pubPath string, priv ed25519.PrivateKey, pub ssh.PublicKey) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pemBlock, err := ssh.MarshalPrivateKey(priv, "")
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	pub = signer.PublicKey()

	keyPath = filepath.Join(dir, "ssh_host_ed25519_key")
	pubPath = keyPath + ".pub"
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(pemBlock), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(pubPath, ssh.MarshalAuthorizedKey(pub), 0o644); err != nil {
		t.Fatal(err)
	}
	return keyPath, pubPath, priv, pub
}

func quietLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

func TestSignCompactJWS_StrongAlgsOnly(t *testing.T) {
	// ES384
	ec384, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tok384, err := signCompactJWS(ec384, map[string]any{"x5c": []string{"Zm9v"}}, map[string]any{"sub": "p384"})
	if err != nil {
		t.Fatalf("ES384 signCompactJWS: %v", err)
	}
	p384 := strings.Split(tok384, ".")
	if len(p384) != 3 {
		t.Fatalf("want 3 JWS parts, got %d", len(p384))
	}
	headerBytes, err := base64.RawURLEncoding.DecodeString(p384[0])
	if err != nil {
		t.Fatal(err)
	}
	var hdr map[string]any
	if err := json.Unmarshal(headerBytes, &hdr); err != nil {
		t.Fatal(err)
	}
	if hdr["alg"] != "ES384" {
		t.Fatalf("want alg=ES384, got %v", hdr["alg"])
	}
	sig384, err := base64.RawURLEncoding.DecodeString(p384[2])
	if err != nil || len(sig384) != 96 {
		t.Fatalf("ES384 sig len=%d err=%v", len(sig384), err)
	}
	sum384 := sha512.Sum384([]byte(p384[0] + "." + p384[1]))
	if !ecdsa.Verify(&ec384.PublicKey, sum384[:], new(big.Int).SetBytes(sig384[:48]), new(big.Int).SetBytes(sig384[48:])) {
		t.Fatal("ES384 verification failed")
	}

	// ES512
	ec521, err := ecdsa.GenerateKey(elliptic.P521(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tok521, err := signCompactJWS(ec521, nil, map[string]any{"sub": "p521"})
	if err != nil {
		t.Fatalf("ES512 signCompactJWS: %v", err)
	}
	p521 := strings.Split(tok521, ".")
	if len(p521) != 3 {
		t.Fatalf("want 3 JWS parts, got %d", len(p521))
	}
	headerBytes521, err := base64.RawURLEncoding.DecodeString(p521[0])
	if err != nil {
		t.Fatal(err)
	}
	var hdr521 map[string]any
	if err := json.Unmarshal(headerBytes521, &hdr521); err != nil {
		t.Fatal(err)
	}
	if hdr521["alg"] != "ES512" {
		t.Fatalf("want alg=ES512, got %v", hdr521["alg"])
	}
	sig521, err := base64.RawURLEncoding.DecodeString(p521[2])
	if err != nil || len(sig521) != 132 {
		t.Fatalf("ES512 sig len=%d err=%v", len(sig521), err)
	}
	sum512 := sha512.Sum512([]byte(p521[0] + "." + p521[1]))
	if !ecdsa.Verify(&ec521.PublicKey, sum512[:], new(big.Int).SetBytes(sig521[:66]), new(big.Int).SetBytes(sig521[66:])) {
		t.Fatal("ES512 verification failed")
	}

	edPub, edPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	edTok, err := signCompactJWS(edPriv, map[string]any{"sshpop": "YmFy"}, map[string]any{"sub": "host.t4t.net"})
	if err != nil {
		t.Fatalf("EdDSA signCompactJWS: %v", err)
	}
	edParts := strings.Split(edTok, ".")
	edSig, err := base64.RawURLEncoding.DecodeString(edParts[2])
	if err != nil {
		t.Fatal(err)
	}
	if !ed25519.Verify(edPub, []byte(edParts[0]+"."+edParts[1]), edSig) {
		t.Fatal("EdDSA signature verification failed")
	}

	// Pointer *ed25519.PrivateKey (as returned by ssh.ParseRawPrivateKey) must also work.
	ptrTok, err := signCompactJWS(&edPriv, map[string]any{"sshpop": "YmFy"}, map[string]any{"sub": "host.t4t.net"})
	if err != nil {
		t.Fatalf("*ed25519.PrivateKey signCompactJWS: %v", err)
	}
	ptrParts := strings.Split(ptrTok, ".")
	ptrSig, err := base64.RawURLEncoding.DecodeString(ptrParts[2])
	if err != nil {
		t.Fatal(err)
	}
	if !ed25519.Verify(edPub, []byte(ptrParts[0]+"."+ptrParts[1]), ptrSig) {
		t.Fatal("*ed25519.PrivateKey signature verification failed")
	}

	// ES256 (P-256) must be rejected.
	p256, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := signCompactJWS(p256, nil, map[string]any{"sub": "p256"}); err == nil {
		t.Fatal("expected ES256/P-256 JWS signing to be rejected")
	}

	// RS256 (RSA) must be rejected.
	rsaKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := signCompactJWS(rsaKey, nil, map[string]any{"sub": "rsa"}); err == nil {
		t.Fatal("expected RS256/RSA JWS signing to be rejected")
	}
}

func TestX509Manager_AtomicPairGenerations(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	pki := newTestPKI(t, now)
	stateDir := t.TempDir()
	domains := []string{"box.sea.t4t.net", "box.tail09d5b.ts.net"}
	cfg := &X509Config{Domains: domains, RenewBeforeFrac: 1.0 / 3.0}
	mgr := NewX509Manager(cfg, stateDir, -1, pki.rootPool, nil, func() time.Time { return now }, quietLogger())

	countGens := func() int {
		entries, err := os.ReadDir(stateDir)
		if err != nil {
			t.Fatal(err)
		}
		n := 0
		for _, e := range entries {
			if e.IsDir() && strings.HasPrefix(e.Name(), "gen-") {
				n++
			}
		}
		return n
	}
	checkLinks := func() {
		cur, err := os.Readlink(filepath.Join(stateDir, "current"))
		if err != nil {
			t.Fatalf("readlink current: %v", err)
		}
		if !strings.HasPrefix(cur, "gen-") {
			t.Fatalf("current should point to gen-*, got %q", cur)
		}
		for _, name := range []string{"key.pem", "cert.pem", "fullchain.pem"} {
			if got, err := os.Readlink(filepath.Join(stateDir, name)); err != nil || got != "current/"+name {
				t.Fatalf("%s symlink: got %q err=%v, want current/%s", name, got, err, name)
			}
		}
		keyInfo, err := os.Stat(mgr.KeyPath())
		if err != nil {
			t.Fatal(err)
		}
		if keyInfo.Mode().Perm() != 0o640 {
			t.Fatalf("key.pem mode=%o, want 0640", keyInfo.Mode().Perm())
		}
		genInfo, err := os.Stat(filepath.Join(stateDir, cur))
		if err != nil {
			t.Fatal(err)
		}
		if genInfo.Mode().Perm() != 0o750 {
			t.Fatalf("gen dir mode=%o, want 0750", genInfo.Mode().Perm())
		}
	}

	for i := 0; i < 3; i++ {
		chain, key := pki.issueLeaf(t, domains[0], domains, now.Add(-time.Minute), now.Add(90*24*time.Hour))
		if _, err := mgr.writePair(chain, key); err != nil {
			t.Fatalf("writePair #%d: %v", i, err)
		}
		checkLinks()
		if st, needsRenew, reason := mgr.CheckDisk(); needsRenew || st == nil {
			t.Fatalf("writePair #%d: CheckDisk needsRenew=%v reason=%q", i, needsRenew, reason)
		}
		// Keep active + previous generation only.
		if got := countGens(); got > 2 {
			t.Fatalf("after writePair #%d expected <=2 gen dirs, got %d", i, got)
		}
	}
	if got := countGens(); got != 2 {
		t.Fatalf("after 3 writePairs expected 2 gen dirs (active + previous), got %d", got)
	}
}

func TestStartMetricsServer_InterfaceAddr(t *testing.T) {
	srv, err := StartMetricsServer("lo:0", &MetricsStore{}, quietLogger())
	if err != nil {
		t.Fatalf("StartMetricsServer(lo:0): %v", err)
	}
	defer srv.Close()
	if !strings.HasPrefix(srv.Addr(), "127.0.0.1:") {
		t.Fatalf("lo:0 should resolve to loopback IPv4, got %s", srv.Addr())
	}

	oldTimeout, oldInterval := metricsInterfaceRetryTimeout, metricsInterfaceRetryInterval
	metricsInterfaceRetryTimeout = time.Millisecond
	metricsInterfaceRetryInterval = time.Millisecond
	defer func() {
		metricsInterfaceRetryTimeout = oldTimeout
		metricsInterfaceRetryInterval = oldInterval
	}()

	fallbackSrv, err := StartMetricsServer("definitely-not-an-iface99:0", &MetricsStore{}, quietLogger())
	if err != nil {
		t.Fatalf("fallback StartMetricsServer: %v", err)
	}
	fallbackSrv.Close()
}

func TestX509Manager_LifecycleAndSANDrift(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	pki := newTestPKI(t, now)
	stateDir := t.TempDir()

	cfg := &X509Config{
		DirectoryURL:    "https://ca.t4t.net/acme/acme/directory",
		Domains:         []string{"secrets.sfo.t4t.net", "secrets.tail09d5b.ts.net"},
		RenewBeforeFrac: 1.0 / 3.0,
	}
	curNow := now
	mgr := NewX509Manager(cfg, stateDir, -1, pki.rootPool, nil, func() time.Time { return curNow }, quietLogger())

	obtainCalls := 0
	mgr.obtainOverride = func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
		obtainCalls++
		chain, key := pki.issueLeaf(t, cfg.Domains[0], cfg.Domains, curNow.Add(-time.Minute), curNow.Add(90*24*time.Hour))
		return chain, key, nil
	}

	// Initial bootstrap
	st, changed, err := mgr.Reconcile(context.Background())
	if err != nil || !changed || st == nil {
		t.Fatalf("initial reconcile: st=%v changed=%v err=%v", st, changed, err)
	}
	if obtainCalls != 1 {
		t.Fatalf("want 1 obtain call, got %d", obtainCalls)
	}

	// Immediate second reconcile is a no-op
	_, changed, err = mgr.Reconcile(context.Background())
	if err != nil || changed {
		t.Fatalf("second reconcile should be no-op: changed=%v err=%v", changed, err)
	}
	if obtainCalls != 1 {
		t.Fatalf("want still 1 obtain call, got %d", obtainCalls)
	}

	// Adding a SAN triggers immediate re-issuance even though cert isn't near expiry
	cfg.Domains = append(cfg.Domains, "secrets.t4t.net")
	_, changed, err = mgr.Reconcile(context.Background())
	if err != nil || !changed {
		t.Fatalf("SAN drift reconcile: changed=%v err=%v", changed, err)
	}
	if obtainCalls != 2 {
		t.Fatalf("want 2 obtain calls after SAN drift, got %d", obtainCalls)
	}

	// Advancing clock into the final 1/3 triggers renewal
	curNow = now.Add(65 * 24 * time.Hour)
	_, changed, err = mgr.Reconcile(context.Background())
	if err != nil || !changed {
		t.Fatalf("renew window reconcile: changed=%v err=%v", changed, err)
	}
	if obtainCalls != 3 {
		t.Fatalf("want 3 obtain calls after entering renew window, got %d", obtainCalls)
	}
}

func TestX509Manager_SeedFromLegacyDir(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	pki := newTestPKI(t, now)
	legacyDir := t.TempDir()
	stateDir := t.TempDir()

	domains := []string{"peer2peer.sea.t4t.net", "peer2peer.tail09d5b.ts.net"}
	chain, key := pki.issueLeaf(t, domains[0], domains, now.Add(-time.Hour), now.Add(300*24*time.Hour))

	// Write legacy cert + key into legacyDir
	legacyMgr := NewX509Manager(&X509Config{Domains: domains, RenewBeforeFrac: 1.0 / 3.0}, legacyDir, -1, pki.rootPool, nil, func() time.Time { return now }, quietLogger())
	if _, err := legacyMgr.writePair(chain, key); err != nil {
		t.Fatal(err)
	}

	cfg := &X509Config{
		Domains:         domains,
		RenewBeforeFrac: 1.0 / 3.0,
		SeedFromDir:     legacyDir,
	}
	mgr := NewX509Manager(cfg, stateDir, -1, pki.rootPool, nil, func() time.Time { return now }, quietLogger())
	seeded, err := mgr.SeedIfNeeded()
	if err != nil || !seeded {
		t.Fatalf("SeedIfNeeded: seeded=%v err=%v", seeded, err)
	}

	st, needsRenew, reason := mgr.CheckDisk()
	if needsRenew || st == nil {
		t.Fatalf("seeded cert should be valid without renewal: needsRenew=%v reason=%q", needsRenew, reason)
	}
}

type fakeSSHCA struct {
	mu           sync.Mutex
	t            *testing.T
	pki          *testPKI
	now          func() time.Time
	x5cDuration  time.Duration
	popDuration  time.Duration
	failPOP      bool
	failX5C      bool
	badPOPCert   *ssh.Certificate
	x5cCalls     int
	popCalls     int
	lastX5CPrins []string
}

func (f *fakeSSHCA) SignSSHWithX5C(_ context.Context, _ []*x509.Certificate, _ crypto.Signer, sshPub ssh.PublicKey, _, keyID string, principals []string) (*ssh.Certificate, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.x5cCalls++
	f.lastX5CPrins = slices.Clone(principals)
	if f.failX5C {
		return nil, errors.New("simulated x5c error")
	}
	n := f.now()
	return f.pki.signSSHCert(f.t, sshPub, keyID, principals, n.Add(-time.Minute), n.Add(f.x5cDuration)), nil
}

func (f *fakeSSHCA) RenewSSHWithPOP(_ context.Context, currentCert *ssh.Certificate, _ crypto.Signer, _ string) (*ssh.Certificate, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.popCalls++
	if f.failPOP {
		return nil, errors.New("simulated sshpop error")
	}
	if f.badPOPCert != nil {
		return f.badPOPCert, nil
	}
	n := f.now()
	return f.pki.signSSHCert(f.t, currentCert.Key, currentCert.KeyId, currentCert.ValidPrincipals, n.Add(-time.Minute), n.Add(f.popDuration)), nil
}

func TestSSHManager_BootstrapRenewAndFallback(t *testing.T) {
	curNow := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return curNow }
	pki := newTestPKI(t, curNow)
	dir := t.TempDir()

	keyPath, pubPath, _, _ := writeTestHostSSHKey(t, dir)
	caPubPath := filepath.Join(dir, "ssh-host-ca.pub")
	if err := os.WriteFile(caPubPath, ssh.MarshalAuthorizedKey(pki.sshCAPub), 0o644); err != nil {
		t.Fatal(err)
	}

	principals := []string{"peer2peer.sea.t4t.net", "peer2peer", "peer2peer.tail09d5b.ts.net"}
	leafChain, leafKey := pki.issueLeaf(t, "peer2peer.sea.t4t.net", []string{"peer2peer.sea.t4t.net", "peer2peer.tail09d5b.ts.net"}, curNow.Add(-time.Hour), curNow.Add(365*24*time.Hour))
	x509State := &X509State{Chain: leafChain, Leaf: leafChain[0], PrivateKey: leafKey}

	ca := &fakeSSHCA{
		t:           t,
		pki:         pki,
		now:         nowFn,
		x5cDuration: 8 * time.Hour,
		popDuration: 30 * 24 * time.Hour,
	}

	cfg := &SSHConfig{
		HostKeyPath:       keyPath,
		HostPubKeyPath:    pubPath,
		CertPath:          keyPath + "-cert.pub",
		HostCAPubPath:     caPubPath,
		KeyID:             "peer2peer.sea.t4t.net",
		Principals:        principals,
		X5CProvisioner:    "x5c",
		SSHPOPProvisioner: "sshpop",
		RenewBeforeFrac:   1.0 / 3.0,
	}
	mgr, err := NewSSHManager(cfg, ca, nowFn, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	// 1. Missing cert -> x5c (8h) + automatic sshpop upgrade (30d)
	st, changed, err := mgr.Reconcile(context.Background(), x509State)
	if err != nil || !changed {
		t.Fatalf("bootstrap reconcile: changed=%v err=%v", changed, err)
	}
	if ca.x5cCalls != 1 || ca.popCalls != 1 {
		t.Fatalf("want x5c=1 pop=1, got x5c=%d pop=%d", ca.x5cCalls, ca.popCalls)
	}
	if st.ValidBefore.Sub(curNow) < 29*24*time.Hour {
		t.Fatalf("expected upgraded 30d cert, got validBefore=%s", st.ValidBefore)
	}

	// 2. Immediately valid -> no-op
	_, changed, err = mgr.Reconcile(context.Background(), x509State)
	if err != nil || changed {
		t.Fatalf("expected no-op, got changed=%v err=%v", changed, err)
	}

	// 3. Advance into renew window (21d later) -> renews via sshpop ONLY
	curNow = curNow.Add(21 * 24 * time.Hour)
	_, changed, err = mgr.Reconcile(context.Background(), x509State)
	if err != nil || !changed {
		t.Fatalf("sshpop renew: changed=%v err=%v", changed, err)
	}
	if ca.x5cCalls != 1 || ca.popCalls != 2 {
		t.Fatalf("want x5c=1 pop=2, got x5c=%d pop=%d", ca.x5cCalls, ca.popCalls)
	}

	// 4. Advance past expiry (40d later, offline box!) -> skips sshpop and re-bootstraps via x5c + pop upgrade
	curNow = curNow.Add(40 * 24 * time.Hour)
	_, changed, err = mgr.Reconcile(context.Background(), x509State)
	if err != nil || !changed {
		t.Fatalf("expired fallback reconcile: changed=%v err=%v", changed, err)
	}
	if ca.x5cCalls != 2 || ca.popCalls != 3 {
		t.Fatalf("want x5c=2 pop=3 after expiry fallback, got x5c=%d pop=%d", ca.x5cCalls, ca.popCalls)
	}

	// 5. Enter renew window with sshpop broken -> falls back to x5c and keeps the valid 8h cert
	curNow = curNow.Add(25 * 24 * time.Hour)
	ca.failPOP = true
	st, changed, err = mgr.Reconcile(context.Background(), x509State)
	if err != nil || !changed || st == nil {
		t.Fatalf("sshpop failure fallback: st=%v changed=%v err=%v", st, changed, err)
	}
	if ca.x5cCalls != 3 {
		t.Fatalf("want x5c=3 after sshpop failure, got %d", ca.x5cCalls)
	}
}

type fakeReloader struct {
	mu      sync.Mutex
	units   []string
	started []string
}

func (r *fakeReloader) Reload(_ context.Context, unit string) error {
	r.mu.Lock()
	r.units = append(r.units, unit)
	r.mu.Unlock()
	return nil
}

func (r *fakeReloader) Start(_ context.Context, unit string) error {
	r.mu.Lock()
	r.started = append(r.started, unit)
	r.mu.Unlock()
	return nil
}

type fakeNotifier struct {
	mu     sync.Mutex
	states []string
}

func (n *fakeNotifier) Notify(state string) error {
	n.mu.Lock()
	n.states = append(n.states, state)
	n.mu.Unlock()
	return nil
}

func TestDaemon_ReconcileReloadsAndMetrics(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return now }
	pki := newTestPKI(t, now)
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "state")

	keyPath, pubPath, _, _ := writeTestHostSSHKey(t, dir)
	caPubPath := filepath.Join(dir, "ssh-host-ca.pub")
	if err := os.WriteFile(caPubPath, ssh.MarshalAuthorizedKey(pki.sshCAPub), 0o644); err != nil {
		t.Fatal(err)
	}

	cfg := &Config{
		CAURL:       "https://ca.t4t.net",
		StateDir:    stateDir,
		ReadyTarget: "certd-certificates-valid.target",
		CheckEvery:  Duration(15 * time.Minute),
		X509: &X509Config{
			Domains:         []string{"secrets.sfo.t4t.net", "secrets.tail09d5b.ts.net", "secrets.t4t.net"},
			RenewBeforeFrac: 1.0 / 3.0,
			ReloadUnits:     []string{"openbao.service"},
		},
		SSH: &SSHConfig{
			HostKeyPath:       keyPath,
			HostPubKeyPath:    pubPath,
			CertPath:          keyPath + "-cert.pub",
			HostCAPubPath:     caPubPath,
			KeyID:             "secrets.sfo.t4t.net",
			Principals:        []string{"secrets.sfo.t4t.net", "secrets", "secrets.tail09d5b.ts.net"},
			X5CProvisioner:    "x5c",
			SSHPOPProvisioner: "sshpop",
			RenewBeforeFrac:   1.0 / 3.0,
			ReloadUnits:       []string{"sshd.service"},
		},
	}

	x509Mgr := NewX509Manager(cfg.X509, stateDir, -1, pki.rootPool, nil, nowFn, quietLogger())
	x509Mgr.obtainOverride = func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
		chain, key := pki.issueLeaf(t, cfg.X509.Domains[0], cfg.X509.Domains, now.Add(-time.Minute), now.Add(365*24*time.Hour))
		return chain, key, nil
	}
	sshCA := &fakeSSHCA{t: t, pki: pki, now: nowFn, x5cDuration: 8 * time.Hour, popDuration: 30 * 24 * time.Hour}
	sshMgr, err := NewSSHManager(cfg.SSH, sshCA, nowFn, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	reloader := &fakeReloader{}
	notifier := &fakeNotifier{}
	d := NewDaemon(cfg, x509Mgr, sshMgr, reloader, notifier, nowFn, quietLogger())

	res := d.ReconcileOnce(context.Background())
	if res.Err != nil {
		t.Fatalf("first reconcile err: %v", res.Err)
	}
	if !slices.Equal(reloader.units, []string{"openbao.service", "sshd.service"}) {
		t.Fatalf("unexpected reloads: %v", reloader.units)
	}
	if !slices.Equal(reloader.started, []string{"certd-certificates-valid.target"}) {
		t.Fatalf("expected ready target activated once, got: %v", reloader.started)
	}

	// Second reconcile should not reload anything or re-start the ready target
	reloader.units = nil
	res = d.ReconcileOnce(context.Background())
	if res.Err != nil {
		t.Fatalf("second reconcile err: %v", res.Err)
	}
	if len(reloader.units) != 0 {
		t.Fatalf("expected no reloads on no-op reconcile, got %v", reloader.units)
	}
	if len(reloader.started) != 1 {
		t.Fatalf("expected ready target started only once, got %v", reloader.started)
	}

	rec := httptest.NewRecorder()
	d.Metrics().Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /metrics status=%d", rec.Code)
	}
	m := rec.Body.String()
	for _, want := range []string{
		"certd_last_reconcile_success 1",
		"certd_renewals_total{kind=\"x509\"} 1",
		"certd_renewals_total{kind=\"ssh\"} 1",
		"certd_x509_not_after_timestamp_seconds ",
		"certd_ssh_valid_before_timestamp_seconds ",
	} {
		if !strings.Contains(m, want) {
			t.Errorf("metrics output missing %q:\n%s", want, m)
		}
	}

	hz := httptest.NewRecorder()
	d.Metrics().Handler().ServeHTTP(hz, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if hz.Code != http.StatusOK || strings.TrimSpace(hz.Body.String()) != "ok" {
		t.Fatalf("GET /healthz status=%d body=%q", hz.Code, hz.Body.String())
	}
}

func TestDaemon_ReadyTargetWaitsUntilX509Valid(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time { return now }
	pki := newTestPKI(t, now)
	stateDir := t.TempDir()

	cfg := &Config{
		CAURL:       "https://ca.t4t.net",
		StateDir:    stateDir,
		ReadyTarget: "certd-certificates-valid.target",
		CheckEvery:  Duration(15 * time.Minute),
		X509: &X509Config{
			Domains:         []string{"secrets.sfo.t4t.net"},
			RenewBeforeFrac: 1.0 / 3.0,
		},
	}

	fail := true
	x509Mgr := NewX509Manager(cfg.X509, stateDir, -1, pki.rootPool, nil, nowFn, quietLogger())
	x509Mgr.obtainOverride = func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
		if fail {
			return nil, nil, errors.New("ca unreachable")
		}
		chain, key := pki.issueLeaf(t, cfg.X509.Domains[0], cfg.X509.Domains, now.Add(-time.Minute), now.Add(365*24*time.Hour))
		return chain, key, nil
	}

	reloader := &fakeReloader{}
	d := NewDaemon(cfg, x509Mgr, nil, reloader, &fakeNotifier{}, nowFn, quietLogger())

	// First attempt fails -> ready target MUST NOT be started
	res := d.ReconcileOnce(context.Background())
	if res.Err == nil {
		t.Fatal("expected error when CA unreachable")
	}
	if len(reloader.started) != 0 {
		t.Fatalf("ready target must not start before x509 cert exists, got %v", reloader.started)
	}

	// CA recovers -> cert lands -> ready target activates!
	fail = false
	res = d.ReconcileOnce(context.Background())
	if res.Err != nil {
		t.Fatalf("unexpected error after CA recovery: %v", res.Err)
	}
	if !slices.Equal(reloader.started, []string{"certd-certificates-valid.target"}) {
		t.Fatalf("expected ready target activated after recovery, got %v", reloader.started)
	}
}

func TestStartHTTP01Server_UnixSocket(t *testing.T) {
	sockPath := filepath.Join(t.TempDir(), "run", "http01.sock")
	if err := os.MkdirAll(filepath.Dir(sockPath), 0o750); err != nil {
		t.Fatal(err)
	}
	// simulate a stale socket/file left behind by an unclean exit
	if err := os.WriteFile(sockPath, []byte("stale"), 0o600); err != nil {
		t.Fatal(err)
	}

	srv, err := startHTTP01Server("unix:"+sockPath, quietLogger())
	if err != nil {
		t.Fatalf("startHTTP01Server(unix): %v", err)
	}
	t.Cleanup(srv.Close)

	info, err := os.Stat(sockPath)
	if err != nil {
		t.Fatalf("stat socket: %v", err)
	}
	if info.Mode()&os.ModeSocket == 0 {
		t.Fatalf("expected unix socket at %s, got mode %v", sockPath, info.Mode())
	}
	if info.Mode().Perm() != 0o666 {
		t.Fatalf("expected socket mode 0666, got %o", info.Mode().Perm())
	}

	srv.Set("test-token", "test-key-authorization")

	client := &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, "unix", sockPath)
			},
		},
	}
	resp, err := client.Get("http://unix/.well-known/acme-challenge/test-token")
	if err != nil {
		t.Fatalf("GET over unix socket: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "test-key-authorization" {
		t.Fatalf("unexpected challenge response: status=%d body=%q", resp.StatusCode, body)
	}

	notFound, err := client.Get("http://unix/.well-known/acme-challenge/missing")
	if err != nil {
		t.Fatalf("GET missing token over unix socket: %v", err)
	}
	_ = notFound.Body.Close()
	if notFound.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for missing token, got %d", notFound.StatusCode)
	}

	srv.Close()
	if _, err := os.Stat(sockPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected socket to be removed on Close, stat err=%v", err)
	}
}
