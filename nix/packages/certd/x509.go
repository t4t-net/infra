package main

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/acme"
)

type X509State struct {
	Chain      []*x509.Certificate
	Leaf       *x509.Certificate
	PrivateKey crypto.Signer
	NotBefore  time.Time
	NotAfter   time.Time
	RenewAt    time.Time
}

type X509Manager struct {
	cfg        *X509Config
	stateDir   string
	gid        int
	rootPool   *x509.CertPool
	httpClient *http.Client
	now        func() time.Time
	logger     *slog.Logger
	// optional test hook to override ACME order execution
	obtainOverride func(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error)
}

func NewX509Manager(cfg *X509Config, stateDir string, gid int, rootPool *x509.CertPool, httpClient *http.Client, now func() time.Time, logger *slog.Logger) *X509Manager {
	if now == nil {
		now = time.Now
	}
	if logger == nil {
		logger = slog.Default()
	}
	return &X509Manager{
		cfg:        cfg,
		stateDir:   stateDir,
		gid:        gid,
		rootPool:   rootPool,
		httpClient: httpClient,
		now:        now,
		logger:     logger,
	}
}

func (m *X509Manager) FullchainPath() string { return filepath.Join(m.stateDir, "fullchain.pem") }
func (m *X509Manager) CertPath() string      { return filepath.Join(m.stateDir, "cert.pem") }
func (m *X509Manager) KeyPath() string       { return filepath.Join(m.stateDir, "key.pem") }
func (m *X509Manager) AccountKeyPath() string {
	return filepath.Join(m.stateDir, "account.key")
}

// SeedIfNeeded performs a one-time migration from a legacy directory (e.g. /var/lib/acme/<fqdn>)
// when stateDir has no cert/key yet and the legacy cert is currently valid and matches config.
func (m *X509Manager) SeedIfNeeded() (bool, error) {
	if m.cfg.SeedFromDir == "" {
		return false, nil
	}
	if fileExists(m.FullchainPath()) && fileExists(m.KeyPath()) {
		return false, nil
	}
	srcChain := filepath.Join(m.cfg.SeedFromDir, "fullchain.pem")
	srcKey := filepath.Join(m.cfg.SeedFromDir, "key.pem")
	if !fileExists(srcChain) || !fileExists(srcKey) {
		return false, nil
	}

	state, err := m.loadAndValidate(srcChain, srcKey)
	if err != nil {
		m.logger.Warn("ignoring legacy seed cert", "dir", m.cfg.SeedFromDir, "err", err)
		return false, nil
	}
	if err := ensureDir(m.stateDir, 0o750, m.gid); err != nil {
		return false, err
	}
	if err := m.writePair(state.Chain, state.PrivateKey); err != nil {
		return false, fmt.Errorf("write seeded x509 cert: %w", err)
	}
	m.logger.Info("seeded x509 certificate from legacy directory",
		"from", m.cfg.SeedFromDir,
		"cn", state.Leaf.Subject.CommonName,
		"not_after", state.NotAfter.Format(time.RFC3339),
	)
	return true, nil
}

// CheckDisk inspects the on-disk x509 cert and key.
// state is non-nil whenever a currently valid, matching cert+key exists on disk
// (even if it is inside the renewal window).
func (m *X509Manager) CheckDisk() (state *X509State, needsRenew bool, reason string) {
	if !fileExists(m.FullchainPath()) || !fileExists(m.KeyPath()) {
		return nil, true, "certificate or key missing"
	}
	st, err := m.loadAndValidate(m.FullchainPath(), m.KeyPath())
	if err != nil {
		return nil, true, err.Error()
	}
	now := m.now()
	if !now.Before(st.RenewAt) {
		return st, true, fmt.Sprintf("within renewal window (expires %s, renew_at %s)", st.NotAfter.Format(time.RFC3339), st.RenewAt.Format(time.RFC3339))
	}
	return st, false, ""
}

// Reconcile ensures a valid, up-to-date x509 cert is on disk.
func (m *X509Manager) Reconcile(ctx context.Context) (state *X509State, changed bool, err error) {
	st, needsRenew, reason := m.CheckDisk()
	if !needsRenew {
		return st, false, nil
	}

	m.logger.Info("obtaining x509 certificate via ACME", "reason", reason, "domains", m.cfg.Domains)
	newState, err := m.obtainAndSave(ctx)
	if err != nil {
		return st, false, err
	}
	m.logger.Info("installed x509 certificate",
		"cn", newState.Leaf.Subject.CommonName,
		"sans", newState.Leaf.DNSNames,
		"not_after", newState.NotAfter.Format(time.RFC3339),
	)
	return newState, true, nil
}

func (m *X509Manager) loadAndValidate(chainPath, keyPath string) (*X509State, error) {
	chainPEM, err := os.ReadFile(chainPath)
	if err != nil {
		return nil, fmt.Errorf("read chain %q: %w", chainPath, err)
	}
	chain, err := parseCertChainPEM(chainPEM)
	if err != nil {
		return nil, fmt.Errorf("parse chain %q: %w", chainPath, err)
	}

	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("read key %q: %w", keyPath, err)
	}
	key, err := parsePrivateKeyPEM(keyPEM)
	if err != nil {
		return nil, fmt.Errorf("parse key %q: %w", keyPath, err)
	}

	return m.validateChainAndKey(chain, key)
}

func (m *X509Manager) validateChainAndKey(chain []*x509.Certificate, key crypto.Signer) (*X509State, error) {
	if len(chain) == 0 {
		return nil, errors.New("empty certificate chain")
	}
	leaf := chain[0]

	if !publicKeysEqual(key.Public(), leaf.PublicKey) {
		return nil, errors.New("private key does not match leaf certificate public key")
	}

	interPool := x509.NewCertPool()
	for _, c := range chain[1:] {
		interPool.AddCert(c)
	}

	now := m.now()
	if _, err := leaf.Verify(x509.VerifyOptions{
		Roots:         m.rootPool,
		Intermediates: interPool,
		CurrentTime:   now,
		KeyUsages:     []x509.ExtKeyUsage{x509.ExtKeyUsageAny},
	}); err != nil {
		return nil, fmt.Errorf("verify certificate chain: %w", err)
	}

	if leaf.KeyUsage&x509.KeyUsageDigitalSignature == 0 {
		return nil, errors.New("leaf certificate lacks DigitalSignature key usage")
	}

	wantCN := strings.ToLower(m.cfg.Domains[0])
	if !strings.EqualFold(leaf.Subject.CommonName, wantCN) {
		return nil, fmt.Errorf("common name mismatch: got %q, want %q", leaf.Subject.CommonName, wantCN)
	}

	gotSANs := normalizeStringSet(leaf.DNSNames, true)
	wantSANs := normalizeStringSet(m.cfg.Domains, true)
	if !slices.Equal(gotSANs, wantSANs) {
		return nil, fmt.Errorf("DNS SANs mismatch: got %v, want %v", gotSANs, wantSANs)
	}

	lifetime := leaf.NotAfter.Sub(leaf.NotBefore)
	renewBefore := time.Duration(float64(lifetime) * m.cfg.RenewBeforeFrac)
	renewAt := leaf.NotAfter.Add(-renewBefore)

	return &X509State{
		Chain:      chain,
		Leaf:       leaf,
		PrivateKey: key,
		NotBefore:  leaf.NotBefore,
		NotAfter:   leaf.NotAfter,
		RenewAt:    renewAt,
	}, nil
}

func (m *X509Manager) obtainAndSave(ctx context.Context) (*X509State, error) {
	if err := ensureDir(m.stateDir, 0o750, m.gid); err != nil {
		return nil, err
	}

	var (
		chain []*x509.Certificate
		key   crypto.Signer
		err   error
	)
	if m.obtainOverride != nil {
		chain, key, err = m.obtainOverride(ctx)
	} else {
		chain, key, err = m.obtainViaACME(ctx)
	}
	if err != nil {
		return nil, err
	}

	state, err := m.validateChainAndKey(chain, key)
	if err != nil {
		return nil, fmt.Errorf("newly obtained certificate failed validation: %w", err)
	}
	if err := m.writePair(chain, key); err != nil {
		return nil, err
	}
	return state, nil
}

func (m *X509Manager) obtainViaACME(ctx context.Context) ([]*x509.Certificate, crypto.Signer, error) {
	acctKey, err := m.loadOrCreateAccountKey()
	if err != nil {
		return nil, nil, err
	}

	client := &acme.Client{
		Key:          acctKey,
		HTTPClient:   m.httpClient,
		DirectoryURL: m.cfg.DirectoryURL,
	}

	acct := &acme.Account{}
	if m.cfg.Email != "" {
		acct.Contact = []string{"mailto:" + m.cfg.Email}
	}
	if _, err := client.Register(ctx, acct, acme.AcceptTOS); err != nil && !errors.Is(err, acme.ErrAccountAlreadyExists) {
		return nil, nil, fmt.Errorf("register ACME account: %w", err)
	}

	order, err := client.AuthorizeOrder(ctx, acme.DomainIDs(m.cfg.Domains...))
	if err != nil {
		return nil, nil, fmt.Errorf("create ACME order: %w", err)
	}

	var pending []*acme.Authorization
	for _, authzURL := range order.AuthzURLs {
		authz, err := client.GetAuthorization(ctx, authzURL)
		if err != nil {
			return nil, nil, fmt.Errorf("get ACME authorization %s: %w", authzURL, err)
		}
		if authz.Status == acme.StatusValid {
			continue
		}
		if authz.Status != acme.StatusPending {
			return nil, nil, fmt.Errorf("unexpected ACME authorization status %q for %s", authz.Status, authz.Identifier.Value)
		}
		pending = append(pending, authz)
	}

	if len(pending) > 0 {
		srv, err := startHTTP01Server(m.cfg.HTTP01ListenAddr, m.logger)
		if err != nil {
			return nil, nil, fmt.Errorf("start HTTP-01 challenge server on %s: %w", m.cfg.HTTP01ListenAddr, err)
		}
		defer srv.Close()

		for _, authz := range pending {
			var chal *acme.Challenge
			for _, c := range authz.Challenges {
				if c.Type == "http-01" {
					chal = c
					break
				}
			}
			if chal == nil {
				return nil, nil, fmt.Errorf("no http-01 challenge offered for %s", authz.Identifier.Value)
			}
			resp, err := client.HTTP01ChallengeResponse(chal.Token)
			if err != nil {
				return nil, nil, fmt.Errorf("compute http-01 response for %s: %w", authz.Identifier.Value, err)
			}
			srv.Set(chal.Token, resp)

			if _, err := client.Accept(ctx, chal); err != nil {
				return nil, nil, fmt.Errorf("accept http-01 challenge for %s: %w", authz.Identifier.Value, err)
			}
			if _, err := client.WaitAuthorization(ctx, authz.URI); err != nil {
				return nil, nil, fmt.Errorf("wait http-01 authorization for %s: %w", authz.Identifier.Value, err)
			}
		}
	}

	order, err = client.WaitOrder(ctx, order.URI)
	if err != nil {
		return nil, nil, fmt.Errorf("wait for ACME order ready: %w", err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, fmt.Errorf("generate leaf ECDSA key: %w", err)
	}

	csrTemplate := &x509.CertificateRequest{
		Subject:  pkix.Name{CommonName: m.cfg.Domains[0]},
		DNSNames: m.cfg.Domains,
	}
	csrDER, err := x509.CreateCertificateRequest(rand.Reader, csrTemplate, leafKey)
	if err != nil {
		return nil, nil, fmt.Errorf("create CSR: %w", err)
	}

	derChain, _, err := client.CreateOrderCert(ctx, order.FinalizeURL, csrDER, true)
	if err != nil {
		return nil, nil, fmt.Errorf("finalize ACME order: %w", err)
	}
	if len(derChain) == 0 {
		return nil, nil, errors.New("ACME CA returned empty certificate chain")
	}

	chain := make([]*x509.Certificate, 0, len(derChain))
	for i, der := range derChain {
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return nil, nil, fmt.Errorf("parse returned cert[%d]: %w", i, err)
		}
		chain = append(chain, cert)
	}
	return chain, leafKey, nil
}

func (m *X509Manager) loadOrCreateAccountKey() (crypto.Signer, error) {
	path := m.AccountKeyPath()
	if raw, err := os.ReadFile(path); err == nil {
		if k, err := parsePrivateKeyPEM(raw); err == nil {
			return k, nil
		}
		m.logger.Warn("corrupt ACME account key, generating a fresh one", "path", path)
	}
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate ACME account key: %w", err)
	}
	pemBytes, err := encodePrivateKeyPEM(k)
	if err != nil {
		return nil, err
	}
	if err := atomicWriteFile(path, pemBytes, 0o600, -1); err != nil {
		return nil, fmt.Errorf("write ACME account key: %w", err)
	}
	return k, nil
}

func (m *X509Manager) writePair(chain []*x509.Certificate, key crypto.Signer) error {
	keyPEM, err := encodePrivateKeyPEM(key)
	if err != nil {
		return err
	}
	leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: chain[0].Raw})
	var fullPEM []byte
	for _, c := range chain {
		fullPEM = append(fullPEM, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw})...)
	}

	if err := atomicWriteFile(m.KeyPath(), keyPEM, 0o640, m.gid); err != nil {
		return fmt.Errorf("write key.pem: %w", err)
	}
	if err := atomicWriteFile(m.CertPath(), leafPEM, 0o644, m.gid); err != nil {
		return fmt.Errorf("write cert.pem: %w", err)
	}
	if err := atomicWriteFile(m.FullchainPath(), fullPEM, 0o644, m.gid); err != nil {
		return fmt.Errorf("write fullchain.pem: %w", err)
	}
	return nil
}

type http01Server struct {
	ln     net.Listener
	srv    *http.Server
	mu     sync.RWMutex
	tokens map[string]string
}

func startHTTP01Server(addr string, logger *slog.Logger) (*http01Server, error) {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, err
	}
	s := &http01Server{
		ln:     ln,
		tokens: make(map[string]string),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/.well-known/acme-challenge/", func(w http.ResponseWriter, r *http.Request) {
		token := strings.TrimPrefix(r.URL.Path, "/.well-known/acme-challenge/")
		s.mu.RLock()
		resp, ok := s.tokens[token]
		s.mu.RUnlock()
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte(resp))
	})
	s.srv = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		if err := s.srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Warn("ephemeral HTTP-01 server error", "err", err)
		}
	}()
	return s, nil
}

func (s *http01Server) Set(token, response string) {
	s.mu.Lock()
	s.tokens[token] = response
	s.mu.Unlock()
}

func (s *http01Server) Close() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = s.srv.Shutdown(ctx)
}

func parseCertChainPEM(data []byte) ([]*x509.Certificate, error) {
	var chain []*x509.Certificate
	rest := data
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			break
		}
		if blk.Type != "CERTIFICATE" {
			continue
		}
		c, err := x509.ParseCertificate(blk.Bytes)
		if err != nil {
			return nil, err
		}
		chain = append(chain, c)
	}
	if len(chain) == 0 {
		return nil, errors.New("no CERTIFICATE blocks found in PEM")
	}
	return chain, nil
}

func parsePrivateKeyPEM(data []byte) (crypto.Signer, error) {
	rest := data
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			return nil, errors.New("no private key block found in PEM")
		}
		switch blk.Type {
		case "EC PRIVATE KEY":
			return x509.ParseECPrivateKey(blk.Bytes)
		case "RSA PRIVATE KEY":
			return x509.ParsePKCS1PrivateKey(blk.Bytes)
		case "PRIVATE KEY":
			k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
			if err != nil {
				return nil, err
			}
			signer, ok := k.(crypto.Signer)
			if !ok {
				return nil, fmt.Errorf("PKCS8 key type %T is not a crypto.Signer", k)
			}
			return signer, nil
		}
	}
}

func encodePrivateKeyPEM(key crypto.Signer) ([]byte, error) {
	switch k := key.(type) {
	case *ecdsa.PrivateKey:
		der, err := x509.MarshalECPrivateKey(k)
		if err != nil {
			return nil, fmt.Errorf("marshal EC private key: %w", err)
		}
		return pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}), nil
	case *rsa.PrivateKey:
		return pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(k)}), nil
	default:
		der, err := x509.MarshalPKCS8PrivateKey(k)
		if err != nil {
			return nil, fmt.Errorf("marshal PKCS8 private key: %w", err)
		}
		return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), nil
	}
}

func publicKeysEqual(a, b crypto.PublicKey) bool {
	eq, ok := a.(interface{ Equal(crypto.PublicKey) bool })
	if !ok {
		return false
	}
	return eq.Equal(b)
}

func normalizeStringSet(in []string, lower bool) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		if lower {
			s = strings.ToLower(s)
		}
		out = append(out, s)
	}
	slices.Sort(out)
	return slices.Compact(out)
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}
