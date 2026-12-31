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

// EnsureStateDir guarantees stateDir exists with the configured permissions and group.
func (m *X509Manager) EnsureStateDir() error {
	return ensureDir(m.stateDir, 0o750, m.gid)
}

// SeedIfNeeded performs a one-time migration from a legacy directory (e.g. /var/lib/acme/<fqdn>)
// when stateDir does not yet hold a valid cert+key and the legacy cert is currently valid and matches config.
func (m *X509Manager) SeedIfNeeded() (bool, error) {
	if m.cfg.SeedFromDir == "" {
		return false, nil
	}
	if st, _, _ := m.CheckDisk(); st != nil && fileExists(m.CertPath()) {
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
	if err := m.EnsureStateDir(); err != nil {
		return false, err
	}
	if _, err := m.writePair(state.Chain, state.PrivateKey); err != nil {
		return false, fmt.Errorf("write seeded x509 cert: %w", err)
	}
	m.logger.Info("seeded x509 certificate from legacy directory",
		"from", m.cfg.SeedFromDir,
		"cn", state.Leaf.Subject.CommonName,
		"not_after", state.NotAfter.Format(time.RFC3339),
	)
	return true, nil
}

// DiskTimestamps reads NotBefore/NotAfter from fullchain.pem even if the cert is
// expired or mismatched, so Prometheus expiry alerts keep firing when a cert expires.
func (m *X509Manager) DiskTimestamps() (notBefore, notAfter time.Time, ok bool) {
	raw, err := os.ReadFile(m.FullchainPath())
	if err != nil {
		return time.Time{}, time.Time{}, false
	}
	chain, err := parseCertChainPEM(raw)
	if err != nil || len(chain) == 0 {
		return time.Time{}, time.Time{}, false
	}
	return chain[0].NotBefore, chain[0].NotAfter, true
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
	newState, partialRename, err := m.obtainAndSave(ctx)
	if err != nil {
		// If a write failed mid-rename, disk state may be torn — do not report old st as valid.
		if partialRename {
			return nil, false, err
		}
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
	clear(keyPEM)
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

	if leaf.IsCA {
		return nil, errors.New("leaf certificate must not be a CA certificate")
	}

	if !publicKeysEqual(key.Public(), leaf.PublicKey) {
		return nil, errors.New("private key does not match leaf certificate public key")
	}

	interPool := x509.NewCertPool()
	for _, c := range chain[1:] {
		interPool.AddCert(c)
	}

	now := m.now()
	// Machine certs are used for both TLS servers (openbao) and mTLS clients (openbao-agent, x5c).
	// x509.VerifyOptions.KeyUsages has OR semantics, so verify ServerAuth and ClientAuth separately.
	for _, eku := range []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth} {
		if _, err := leaf.Verify(x509.VerifyOptions{
			Roots:         m.rootPool,
			Intermediates: interPool,
			CurrentTime:   now,
			KeyUsages:     []x509.ExtKeyUsage{eku},
		}); err != nil {
			return nil, fmt.Errorf("verify certificate chain (eku=%d): %w", eku, err)
		}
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
	if lifetime <= 0 {
		return nil, errors.New("certificate has non-positive validity lifetime")
	}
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

func (m *X509Manager) obtainAndSave(ctx context.Context) (state *X509State, partialRename bool, err error) {
	if err := m.EnsureStateDir(); err != nil {
		return nil, false, err
	}

	var (
		chain []*x509.Certificate
		key   crypto.Signer
	)
	if m.obtainOverride != nil {
		chain, key, err = m.obtainOverride(ctx)
	} else {
		chain, key, err = m.obtainViaACME(ctx)
	}
	if err != nil {
		return nil, false, err
	}

	state, err = m.validateChainAndKey(chain, key)
	if err != nil {
		return nil, false, fmt.Errorf("newly obtained certificate failed validation: %w", err)
	}
	partialRename, err = m.writePair(chain, key)
	if err != nil {
		return nil, partialRename, err
	}
	return state, false, nil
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

	leafKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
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
	raw, err := os.ReadFile(path)
	if err == nil {
		k, parseErr := parsePrivateKeyPEM(raw)
		clear(raw)
		if parseErr == nil {
			if ec, ok := k.(*ecdsa.PrivateKey); ok && ec.Curve == elliptic.P384() {
				return k, nil
			}
			m.logger.Warn("legacy or non-P-384 ACME account key, rotating to a fresh ECDSA P-384 key", "path", path, "type", fmt.Sprintf("%T", k))
		} else {
			m.logger.Warn("corrupt ACME account key, generating a fresh one", "path", path, "err", parseErr)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("read ACME account key %q: %w", path, err)
	}

	k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate ACME account key: %w", err)
	}
	pemBytes, err := encodePrivateKeyPEM(k)
	if err != nil {
		return nil, err
	}
	defer clear(pemBytes)
	if err := atomicWriteFile(path, pemBytes, 0o600, -1); err != nil {
		return nil, fmt.Errorf("write ACME account key: %w", err)
	}
	return k, nil
}

func (m *X509Manager) writePair(chain []*x509.Certificate, key crypto.Signer) (bool, error) {
	keyPEM, err := encodePrivateKeyPEM(key)
	if err != nil {
		return false, err
	}
	defer clear(keyPEM)
	leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: chain[0].Raw})
	var fullPEM []byte
	for _, c := range chain {
		fullPEM = append(fullPEM, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw})...)
	}

	if err := ensureDir(m.stateDir, 0o750, m.gid); err != nil {
		return false, err
	}

	genName, genDir, err := createGenerationDir(m.stateDir, m.gid)
	if err != nil {
		return false, err
	}
	cleanupGen := true
	defer func() {
		if cleanupGen {
			_ = os.RemoveAll(genDir)
		}
	}()

	if _, err := atomicWriteFileSet([]fileSpec{
		{path: filepath.Join(genDir, "key.pem"), data: keyPEM, mode: 0o640, gid: m.gid},
		{path: filepath.Join(genDir, "cert.pem"), data: leafPEM, mode: 0o644, gid: m.gid},
		{path: filepath.Join(genDir, "fullchain.pem"), data: fullPEM, mode: 0o644, gid: m.gid},
	}); err != nil {
		return false, err
	}

	// Atomically point the "current" symlink at the freshly written generation.
	currentPath := filepath.Join(m.stateDir, "current")
	currentTmp := filepath.Join(m.stateDir, fmt.Sprintf(".current.tmp-%d", time.Now().UnixNano()))
	if err := os.Symlink(genName, currentTmp); err != nil {
		return false, fmt.Errorf("create temp current symlink: %w", err)
	}
	if err := os.Rename(currentTmp, currentPath); err != nil {
		_ = os.Remove(currentTmp)
		return false, fmt.Errorf("swap current symlink: %w", err)
	}
	cleanupGen = false
	syncDir(m.stateDir)

	// Ensure the stable top-level paths resolve through current/ so subsequent swaps update
	// key.pem, cert.pem, and fullchain.pem as one matched pair.
	partialRename := false
	for _, name := range []string{"key.pem", "cert.pem", "fullchain.pem"} {
		linkPath := filepath.Join(m.stateDir, name)
		target := filepath.Join("current", name)
		if cur, err := os.Readlink(linkPath); err == nil && cur == target {
			continue
		}
		tmpLink := filepath.Join(m.stateDir, fmt.Sprintf(".%s.tmp-%d", name, time.Now().UnixNano()))
		if err := os.Symlink(target, tmpLink); err != nil {
			m.cleanupOldGenerations(genName)
			return partialRename, fmt.Errorf("create temp %s symlink: %w", name, err)
		}
		if err := os.Rename(tmpLink, linkPath); err != nil {
			_ = os.Remove(tmpLink)
			m.cleanupOldGenerations(genName)
			return partialRename, fmt.Errorf("replace %s symlink: %w", name, err)
		}
		partialRename = true
	}
	syncDir(m.stateDir)

	m.cleanupOldGenerations(genName)
	return false, nil
}

func createGenerationDir(stateDir string, gid int) (string, string, error) {
	base := time.Now().UnixNano()
	for i := 0; i < 100; i++ {
		name := fmt.Sprintf("gen-%d", base+int64(i))
		path := filepath.Join(stateDir, name)
		if err := os.Mkdir(path, 0o750); err != nil {
			if errors.Is(err, os.ErrExist) {
				continue
			}
			return "", "", fmt.Errorf("mkdir generation %q: %w", path, err)
		}
		if gid >= 0 {
			if err := os.Chown(path, -1, gid); err != nil {
				_ = os.Remove(path)
				return "", "", fmt.Errorf("chown generation %q to gid %d: %w", path, gid, err)
			}
		}
		if err := os.Chmod(path, 0o750); err != nil {
			_ = os.Remove(path)
			return "", "", fmt.Errorf("chmod generation %q: %w", path, err)
		}
		return name, path, nil
	}
	return "", "", errors.New("failed to allocate unique generation directory")
}

// cleanupOldGenerations removes stale generation directories, keeping the active one and the
// most recent previous generation for rollback/debugging.
func (m *X509Manager) cleanupOldGenerations(active string) {
	entries, err := os.ReadDir(m.stateDir)
	if err != nil {
		return
	}
	var gens []string
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), "gen-") {
			gens = append(gens, e.Name())
		}
	}
	slices.Sort(gens)
	keptPrevious := false
	for i := len(gens) - 1; i >= 0; i-- {
		name := gens[i]
		if name == active {
			continue
		}
		if !keptPrevious {
			keptPrevious = true
			continue
		}
		_ = os.RemoveAll(filepath.Join(m.stateDir, name))
	}
}

type http01Server struct {
	ln         net.Listener
	srv        *http.Server
	socketPath string
	mu         sync.RWMutex
	tokens     map[string]string
}

func startHTTP01Server(addr string, logger *slog.Logger) (*http01Server, error) {
	var (
		ln         net.Listener
		socketPath string
		err        error
	)
	if strings.HasPrefix(addr, "unix:") {
		socketPath = strings.TrimPrefix(addr, "unix:")
		if socketPath == "" {
			return nil, errors.New("empty unix socket path")
		}
		if dir := filepath.Dir(socketPath); dir != "" && dir != "." {
			if err := os.MkdirAll(dir, 0o750); err != nil {
				return nil, fmt.Errorf("create socket directory %q: %w", dir, err)
			}
		}
		if err := os.Remove(socketPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("remove stale socket %q: %w", socketPath, err)
		}
		ln, err = net.Listen("unix", socketPath)
		if err != nil {
			return nil, err
		}
		// The containing directory is 0750 root:nginx (see machine-certificate.nix), so only
		// root and nginx can traverse it and reach the socket. 0666 lets the nginx worker connect
		// even though certd runs as root:root and cannot chown the socket to nginx's group.
		if err := os.Chmod(socketPath, 0o666); err != nil {
			_ = ln.Close()
			_ = os.Remove(socketPath)
			return nil, fmt.Errorf("chmod socket %q: %w", socketPath, err)
		}
	} else {
		ln, err = net.Listen("tcp", addr)
		if err != nil {
			return nil, err
		}
	}
	s := &http01Server{
		ln:         ln,
		socketPath: socketPath,
		tokens:     make(map[string]string),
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
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       30 * time.Second,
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
	if err := s.srv.Shutdown(ctx); err != nil {
		_ = s.srv.Close()
	}
	if s.socketPath != "" {
		_ = os.Remove(s.socketPath)
	}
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
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}
