package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

var validHostRe = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,62}$`)

var (
	errWhoisFailed   = errors.New("tailscale whois lookup failed")
	errNoNode        = errors.New("whois response missing node")
	errTagDenied     = errors.New("peer has no allowed tag")
	errBadHost       = errors.New("verified host invalid")
	errRateLimited   = errors.New("per-host byte rate limit exceeded")
	errMissingOption = errors.New("missing required option")
)

// PeerAuthenticator maps a remote address to a verified fleet hostname.
type PeerAuthenticator interface {
	Verify(ctx context.Context, remoteAddr string) (string, error)
}

// WhoisNode is the subset of tailscale LocalAPI whois Node fields we care about.
// Tailscale's apitype.Node encodes fields in PascalCase, but we accept any casing
// to stay compatible across versions.
type WhoisNode struct {
	ID           string
	StableID     string
	Name         string
	ComputedName string
	Tags         []string
}

func (n *WhoisNode) UnmarshalJSON(data []byte) error {
	var m map[string]json.RawMessage
	if err := json.Unmarshal(data, &m); err != nil {
		return err
	}
	getString := func(keys ...string) string {
		for _, key := range keys {
			for mk, mv := range m {
				if strings.EqualFold(mk, key) {
					var s string
					if json.Unmarshal(mv, &s) == nil {
						return s
					}
				}
			}
		}
		return ""
	}
	n.ID = getString("ID")
	n.StableID = getString("StableID")
	n.Name = getString("Name")
	n.ComputedName = getString("ComputedName")
	for mk, mv := range m {
		if strings.EqualFold(mk, "Tags") {
			var tags []string
			if json.Unmarshal(mv, &tags) == nil {
				n.Tags = tags
			}
		}
	}
	return nil
}

type whoisResponse struct {
	Node *WhoisNode
}

func (w *whoisResponse) UnmarshalJSON(data []byte) error {
	var m map[string]json.RawMessage
	if err := json.Unmarshal(data, &m); err != nil {
		return err
	}
	for mk, mv := range m {
		if strings.EqualFold(mk, "Node") {
			trimmed := strings.TrimSpace(string(mv))
			if trimmed == "null" || trimmed == "" {
				w.Node = nil
				return nil
			}
			var node WhoisNode
			if err := json.Unmarshal(mv, &node); err != nil {
				return err
			}
			w.Node = &node
			return nil
		}
	}
	return nil
}

// TailscaleAuthenticator queries the local tailscaled LocalAPI whois endpoint
// over its unix socket to authenticate a peer by address.
type TailscaleAuthenticator struct {
	SockPath    string
	AllowedTags map[string]struct{}
	Client      *http.Client
}

func NewTailscaleAuthenticator(sockPath string, allowedTags []string) *TailscaleAuthenticator {
	allowed := make(map[string]struct{}, len(allowedTags))
	for _, tag := range allowedTags {
		tag = strings.TrimSpace(tag)
		if tag != "" {
			allowed[tag] = struct{}{}
		}
	}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "unix", sockPath)
		},
	}
	return &TailscaleAuthenticator{
		SockPath:    sockPath,
		AllowedTags: allowed,
		Client:      &http.Client{Transport: transport},
	}
}

func splitCommaList(s string) []string {
	var out []string
	for _, part := range strings.Split(s, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			out = append(out, part)
		}
	}
	return out
}

func (a *TailscaleAuthenticator) Verify(ctx context.Context, remoteAddr string) (string, error) {
	if remoteAddr == "" {
		return "", fmt.Errorf("%w: empty remote addr", errWhoisFailed)
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	query := url.Values{"addr": {remoteAddr}}.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://local-tailscaled.sock/localapi/v0/whois?"+query, nil)
	if err != nil {
		return "", fmt.Errorf("%w: %v", errWhoisFailed, err)
	}
	client := a.Client
	if client == nil {
		client = &http.Client{}
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("%w: %v", errWhoisFailed, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("%w: status %d", errWhoisFailed, resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", fmt.Errorf("%w: read: %v", errWhoisFailed, err)
	}
	var wr whoisResponse
	if err := json.Unmarshal(body, &wr); err != nil {
		return "", fmt.Errorf("%w: decode: %v", errWhoisFailed, err)
	}
	if wr.Node == nil {
		return "", errNoNode
	}
	node := wr.Node
	if node.ID == "" && node.StableID == "" && node.Name == "" && node.ComputedName == "" && len(node.Tags) == 0 {
		return "", errNoNode
	}

	allowed := false
	for _, tag := range node.Tags {
		if _, ok := a.AllowedTags[tag]; ok {
			allowed = true
			break
		}
	}
	if !allowed {
		return "", errTagDenied
	}

	host := strings.ToLower(strings.TrimSpace(node.ComputedName))
	if host == "" {
		name := strings.TrimSuffix(strings.TrimSpace(node.Name), ".")
		if idx := strings.IndexByte(name, '.'); idx >= 0 {
			name = name[:idx]
		}
		host = strings.ToLower(name)
	}
	if !validHostRe.MatchString(host) {
		return "", fmt.Errorf("%w: %q", errBadHost, host)
	}
	return host, nil
}

// CertReloader caches a TLS keypair and reloads it whenever either file's
// mtime or size changes, so certd rotations never drop active upload streams.
type CertReloader struct {
	certPath string
	keyPath  string

	mu        sync.RWMutex
	cert      *tls.Certificate
	certMtime time.Time
	keyMtime  time.Time
	certSize  int64
	keySize   int64
}

func NewCertReloader(certPath, keyPath string) (*CertReloader, error) {
	cr := &CertReloader{certPath: certPath, keyPath: keyPath}
	if err := cr.reloadLocked(); err != nil {
		return nil, err
	}
	return cr, nil
}

func (cr *CertReloader) GetCertificate(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	cr.mu.RLock()
	cert := cr.cert
	certMtime, keyMtime := cr.certMtime, cr.keyMtime
	certSize, keySize := cr.certSize, cr.keySize
	cr.mu.RUnlock()

	certInfo, err := os.Stat(cr.certPath)
	if err != nil {
		return nil, err
	}
	keyInfo, err := os.Stat(cr.keyPath)
	if err != nil {
		return nil, err
	}
	if cert != nil &&
		certInfo.ModTime().Equal(certMtime) &&
		keyInfo.ModTime().Equal(keyMtime) &&
		certInfo.Size() == certSize &&
		keyInfo.Size() == keySize {
		return cert, nil
	}

	cr.mu.Lock()
	defer cr.mu.Unlock()
	if err := cr.reloadLocked(); err != nil {
		return nil, err
	}
	return cr.cert, nil
}

func (cr *CertReloader) reloadLocked() error {
	certInfo, err := os.Stat(cr.certPath)
	if err != nil {
		return err
	}
	keyInfo, err := os.Stat(cr.keyPath)
	if err != nil {
		return err
	}
	if cr.cert != nil &&
		certInfo.ModTime().Equal(cr.certMtime) &&
		keyInfo.ModTime().Equal(cr.keyMtime) &&
		certInfo.Size() == cr.certSize &&
		keyInfo.Size() == cr.keySize {
		return nil
	}
	cert, err := tls.LoadX509KeyPair(cr.certPath, cr.keyPath)
	if err != nil {
		return err
	}
	cr.cert = &cert
	cr.certMtime = certInfo.ModTime()
	cr.keyMtime = keyInfo.ModTime()
	cr.certSize = certInfo.Size()
	cr.keySize = keyInfo.Size()
	return nil
}

func tlsConfigFor(reloader *CertReloader) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13,
		// Force HTTP/1.1 over TLS: systemd-journal-upload + libcurl hit
		// "Buffer space is too small to write entry." over HTTP/2 (systemd#39166).
		NextProtos:     []string{"http/1.1"},
		GetCertificate: reloader.GetCertificate,
	}
}

type tokenBucket struct {
	mu         sync.Mutex
	ratePerSec float64
	capacity   float64
	tokens     float64
	last       time.Time
	now        func() time.Time
}

func newTokenBucket(bytesPerMin int64, now func() time.Time) *tokenBucket {
	capacity := float64(bytesPerMin)
	return &tokenBucket{
		ratePerSec: capacity / 60.0,
		capacity:   capacity,
		tokens:     capacity,
		last:       now(),
		now:        now,
	}
}

func (b *tokenBucket) refillLocked() {
	now := b.now()
	elapsed := now.Sub(b.last).Seconds()
	if elapsed > 0 {
		b.tokens += elapsed * b.ratePerSec
		if b.tokens > b.capacity {
			b.tokens = b.capacity
		}
		b.last = now
	}
}

// Wait reserves n bytes from the token bucket, sleeping with context
// cancellation instead of aborting streaming uploads. When a read exceeds
// remaining tokens, tokens temporarily go negative and subsequent reads pace
// until the debt refills, so systemd-journal-upload finishes backlog catch-ups
// cleanly and saves its cursor instead of replaying in a 429 loop.
func (b *tokenBucket) Wait(ctx context.Context, n int64) error {
	if n <= 0 {
		return nil
	}
	for {
		b.mu.Lock()
		b.refillLocked()
		if b.tokens > 0 {
			b.tokens -= float64(n)
			b.mu.Unlock()
			return nil
		}
		deficit := -b.tokens
		if deficit < 1 {
			deficit = 1
		}
		waitSec := deficit / b.ratePerSec
		b.mu.Unlock()

		waitDur := time.Duration(waitSec * float64(time.Second))
		if waitDur < time.Millisecond {
			waitDur = time.Millisecond
		}
		timer := time.NewTimer(waitDur)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

type rateLimitReader struct {
	ctx    context.Context
	r      io.ReadCloser
	bucket *tokenBucket
}

func (rr *rateLimitReader) Read(p []byte) (int, error) {
	n, err := rr.r.Read(p)
	if n > 0 {
		if waitErr := rr.bucket.Wait(rr.ctx, int64(n)); waitErr != nil {
			return 0, waitErr
		}
	}
	return n, err
}

func (rr *rateLimitReader) Close() error {
	return rr.r.Close()
}

type hostState struct {
	sem    chan struct{}
	bucket *tokenBucket
}

type verifiedHostKey struct{}

type HandlerOptions struct {
	Upstream        *url.URL
	Auth            PeerAuthenticator
	MaxConnsPerHost int
	MaxBytesPerMin  int64
	MaxBodyBytes    int64
	Now             func() time.Time
	ErrorLog        *log.Logger
}

type ProxyHandler struct {
	upstream        *url.URL
	auth            PeerAuthenticator
	maxBodyBytes    int64
	maxConnsPerHost int
	maxBytesPerMin  int64
	now             func() time.Time
	errorLog        *log.Logger
	proxy           *httputil.ReverseProxy

	mu    sync.Mutex
	hosts map[string]*hostState
}

func NewProxyHandler(opts HandlerOptions) (*ProxyHandler, error) {
	if opts.Upstream == nil {
		return nil, fmt.Errorf("%w: upstream", errMissingOption)
	}
	if opts.Auth == nil {
		return nil, fmt.Errorf("%w: peer authenticator", errMissingOption)
	}
	if opts.MaxConnsPerHost <= 0 {
		opts.MaxConnsPerHost = 4
	}
	if opts.MaxBytesPerMin <= 0 {
		opts.MaxBytesPerMin = 20971520
	}
	if opts.MaxBodyBytes <= 0 {
		opts.MaxBodyBytes = 268435456
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}

	h := &ProxyHandler{
		upstream:        opts.Upstream,
		auth:            opts.Auth,
		maxBodyBytes:    opts.MaxBodyBytes,
		maxConnsPerHost: opts.MaxConnsPerHost,
		maxBytesPerMin:  opts.MaxBytesPerMin,
		now:             opts.Now,
		errorLog:        opts.ErrorLog,
		hosts:           make(map[string]*hostState),
	}

	h.proxy = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			host, _ := pr.In.Context().Value(verifiedHostKey{}).(string)
			pr.Out.URL.Scheme = h.upstream.Scheme
			pr.Out.URL.Host = h.upstream.Host
			pr.Out.Host = h.upstream.Host
			pr.Out.URL.RawPath = ""
			// Drop every client query parameter and set only our verified stamp.
			pr.Out.URL.RawQuery = url.Values{
				"extra_fields": {"verified_host=" + host},
			}.Encode()
		},
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			var maxBytesErr *http.MaxBytesError
			switch {
			case errors.Is(err, errRateLimited):
				http.Error(w, "rate limit exceeded", http.StatusTooManyRequests)
			case errors.As(err, &maxBytesErr):
				http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
			default:
				if h.errorLog != nil {
					h.errorLog.Printf("vlogs-ingest-proxy: upstream error: %v", err)
				}
				http.Error(w, "upstream error", http.StatusBadGateway)
			}
		},
	}
	return h, nil
}

var strippedHeaders = map[string]struct{}{
	"vl-extra-fields":  {},
	"vl-stream-fields": {},
	"vl-msg-field":     {},
	"vl-time-field":    {},
	"vl-ignore-fields": {},
}

func sanitizeHeaders(headers http.Header) {
	for key := range headers {
		if _, ok := strippedHeaders[strings.ToLower(key)]; ok {
			delete(headers, key)
		}
	}
}

func (h *ProxyHandler) stateFor(host string) *hostState {
	h.mu.Lock()
	defer h.mu.Unlock()
	st, ok := h.hosts[host]
	if !ok {
		st = &hostState{
			sem:    make(chan struct{}, h.maxConnsPerHost),
			bucket: newTokenBucket(h.maxBytesPerMin, h.now),
		}
		h.hosts[host] = st
	}
	return st
}

func (h *ProxyHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/health":
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "ok\n")
		return
	case "/insert/journald", "/insert/journald/upload":
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
	default:
		http.NotFound(w, r)
		return
	}

	host, err := h.auth.Verify(r.Context(), r.RemoteAddr)
	if err != nil || !validHostRe.MatchString(host) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	sanitizeHeaders(r.Header)
	if r.ContentLength > h.maxBodyBytes {
		http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
		return
	}

	st := h.stateFor(host)
	select {
	case st.sem <- struct{}{}:
		defer func() { <-st.sem }()
	default:
		http.Error(w, "too many concurrent requests", http.StatusTooManyRequests)
		return
	}

	r.Body = &rateLimitReader{ctx: r.Context(), r: r.Body, bucket: st.bucket}
	r.Body = http.MaxBytesReader(w, r.Body, h.maxBodyBytes)

	ctx := context.WithValue(r.Context(), verifiedHostKey{}, host)
	h.proxy.ServeHTTP(w, r.WithContext(ctx))
}

func main() {
	var (
		listenAddr     = flag.String("listen", ":9427", "listen address for TLS ingest endpoint")
		upstreamRaw    = flag.String("upstream", "http://127.0.0.1:9428", "upstream VictoriaLogs base URL")
		certPath       = flag.String("cert", "", "TLS certificate PEM path")
		keyPath        = flag.String("key", "", "TLS private key PEM path")
		tailscaleSock  = flag.String("tailscale-sock", "/run/tailscale/tailscaled.sock", "Tailscale LocalAPI unix socket path")
		allowedTagsRaw = flag.String("allowed-tags", "tag:infra,tag:llm,tag:iris,tag:microvm,tag:nix-builder", "comma-separated Tailscale tags allowed to ingest logs")
		maxConns       = flag.Int("max-conns-per-host", 4, "maximum concurrent ingest requests per verified host")
		maxBytesPerMin = flag.Int64("max-bytes-per-min", 20971520, "maximum ingested bytes per minute per verified host")
		maxBodyBytes   = flag.Int64("max-body-bytes", 268435456, "maximum request body size in bytes")
	)
	flag.Parse()

	if *certPath == "" || *keyPath == "" {
		log.Fatal("vlogs-ingest-proxy: -cert and -key are required")
	}
	upstream, err := url.Parse(*upstreamRaw)
	if err != nil || upstream.Scheme == "" || upstream.Host == "" {
		log.Fatalf("vlogs-ingest-proxy: invalid -upstream %q", *upstreamRaw)
	}
	reloader, err := NewCertReloader(*certPath, *keyPath)
	if err != nil {
		log.Fatalf("vlogs-ingest-proxy: load certificate: %v", err)
	}
	auth := NewTailscaleAuthenticator(*tailscaleSock, splitCommaList(*allowedTagsRaw))
	handler, err := NewProxyHandler(HandlerOptions{
		Upstream:        upstream,
		Auth:            auth,
		MaxConnsPerHost: *maxConns,
		MaxBytesPerMin:  *maxBytesPerMin,
		MaxBodyBytes:    *maxBodyBytes,
		ErrorLog:        log.Default(),
	})
	if err != nil {
		log.Fatalf("vlogs-ingest-proxy: %v", err)
	}

	ln, err := net.Listen("tcp", *listenAddr)
	if err != nil {
		log.Fatalf("vlogs-ingest-proxy: listen %s: %v", *listenAddr, err)
	}

	server := &http.Server{
		Handler:   handler,
		TLSConfig: tlsConfigFor(reloader),
		// Disable HTTP/2 (systemd-journal-upload breaks over h2: systemd#39166).
		TLSNextProto: make(map[string]func(*http.Server, *tls.Conn, http.Handler)),
		// No ReadTimeout/WriteTimeout: journal-upload holds long-lived streaming POSTs.
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = server.Shutdown(shutdownCtx)
	}()

	log.Printf("vlogs-ingest-proxy: listening on %s (TLS 1.3 only), upstream %s", *listenAddr, upstream)
	if err := server.ServeTLS(ln, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("vlogs-ingest-proxy: serve: %v", err)
	}
}
