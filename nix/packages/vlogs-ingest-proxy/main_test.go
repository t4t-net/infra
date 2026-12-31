package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func generateCert(t *testing.T, cn string, serial int64) ([]byte, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(serial),
		Subject:      pkix.Name{CommonName: cn},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{"localhost"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("create certificate: %v", err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatalf("marshal key: %v", err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	return certPEM, keyPEM
}

func writeCertPair(t *testing.T, certPath, keyPath, cn string, serial int64) {
	t.Helper()
	certPEM, keyPEM := generateCert(t, cn, serial)
	if err := os.WriteFile(certPath, certPEM, 0o600); err != nil {
		t.Fatalf("write cert: %v", err)
	}
	if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
		t.Fatalf("write key: %v", err)
	}
	stamp := time.Now().Add(time.Duration(serial) * time.Second)
	if err := os.Chtimes(certPath, stamp, stamp); err != nil {
		t.Fatalf("chtimes cert: %v", err)
	}
	if err := os.Chtimes(keyPath, stamp, stamp); err != nil {
		t.Fatalf("chtimes key: %v", err)
	}
}

func certSerial(t *testing.T, cert *tls.Certificate) *big.Int {
	t.Helper()
	if cert == nil || len(cert.Certificate) == 0 {
		t.Fatalf("certificate has no DER bytes")
	}
	parsed, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		t.Fatalf("parse cert: %v", err)
	}
	return parsed.SerialNumber
}

func TestCertReloaderHotReload(t *testing.T) {
	dir := t.TempDir()
	certPath := filepath.Join(dir, "fullchain.pem")
	keyPath := filepath.Join(dir, "key.pem")
	writeCertPair(t, certPath, keyPath, "first", 1)

	reloader, err := NewCertReloader(certPath, keyPath)
	if err != nil {
		t.Fatalf("NewCertReloader: %v", err)
	}
	first, err := reloader.GetCertificate(nil)
	if err != nil {
		t.Fatalf("GetCertificate: %v", err)
	}
	if got := certSerial(t, first).Int64(); got != 1 {
		t.Fatalf("initial serial = %d, want 1", got)
	}

	// Rewrite both files; mtime advances so reloader must pick up the new pair.
	writeCertPair(t, certPath, keyPath, "second", 2)
	second, err := reloader.GetCertificate(nil)
	if err != nil {
		t.Fatalf("GetCertificate after rotation: %v", err)
	}
	if got := certSerial(t, second).Int64(); got != 2 {
		t.Fatalf("rotated serial = %d, want 2", got)
	}

	// Concurrent callers while rotating must be race-free and never return nil.
	writeCertPair(t, certPath, keyPath, "third", 3)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				if _, err := reloader.GetCertificate(nil); err != nil {
					t.Errorf("concurrent GetCertificate: %v", err)
				}
			}
		}()
	}
	wg.Wait()
}

func TestTLS13EnforcementAndLiveReload(t *testing.T) {
	dir := t.TempDir()
	certPath := filepath.Join(dir, "fullchain.pem")
	keyPath := filepath.Join(dir, "key.pem")
	writeCertPair(t, certPath, keyPath, "first", 1)

	reloader, err := NewCertReloader(certPath, keyPath)
	if err != nil {
		t.Fatalf("NewCertReloader: %v", err)
	}
	upstream, err := url.Parse("http://127.0.0.1:1")
	if err != nil {
		t.Fatalf("parse upstream: %v", err)
	}
	handler, err := NewProxyHandler(HandlerOptions{
		Upstream: upstream,
		Auth:     &fakeAuthenticator{},
	})
	if err != nil {
		t.Fatalf("NewProxyHandler: %v", err)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	srv := &http.Server{
		Handler:   handler,
		TLSConfig: tlsConfigFor(reloader),
		ErrorLog:  log.New(io.Discard, "", 0),
	}
	go func() {
		_ = srv.ServeTLS(ln, "", "")
	}()
	defer srv.Close()

	addr := ln.Addr().String()

	// TLS 1.2 client must be rejected.
	if conn, err := tls.Dial("tcp", addr, &tls.Config{
		InsecureSkipVerify: true,
		MaxVersion:         tls.VersionTLS12,
	}); err == nil {
		conn.Close()
		t.Fatalf("expected TLS 1.2 handshake to be rejected")
	}

	// TLS 1.3 client works and /health responds locally.
	client := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{
				InsecureSkipVerify: true,
				MinVersion:         tls.VersionTLS13,
			},
		},
	}
	resp, err := client.Get("https://" + addr + "/health")
	if err != nil {
		t.Fatalf("TLS 1.3 request: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "ok\n" {
		t.Fatalf("GET /health = %d %q, want 200 %q", resp.StatusCode, string(body), "ok\n")
	}

	conn, err := tls.Dial("tcp", addr, &tls.Config{
		InsecureSkipVerify: true,
		MinVersion:         tls.VersionTLS13,
	})
	if err != nil {
		t.Fatalf("tls dial: %v", err)
	}
	if conn.ConnectionState().Version != tls.VersionTLS13 {
		conn.Close()
		t.Fatalf("connection version = %x, want TLS 1.3", conn.ConnectionState().Version)
	}
	if got := conn.ConnectionState().PeerCertificates[0].SerialNumber.Int64(); got != 1 {
		conn.Close()
		t.Fatalf("initial TLS serial = %d, want 1", got)
	}
	conn.Close()

	// Rotate the cert on disk; a brand-new TLS connection must present the new cert.
	writeCertPair(t, certPath, keyPath, "second", 2)
	conn2, err := tls.Dial("tcp", addr, &tls.Config{
		InsecureSkipVerify: true,
		MinVersion:         tls.VersionTLS13,
	})
	if err != nil {
		t.Fatalf("tls dial after rotation: %v", err)
	}
	if got := conn2.ConnectionState().PeerCertificates[0].SerialNumber.Int64(); got != 2 {
		conn2.Close()
		t.Fatalf("rotated TLS serial = %d, want 2", got)
	}
	conn2.Close()
}

type fakeAuthenticator struct {
	mu     sync.Mutex
	hosts  map[string]string
	err    error
	calls  int
	lastTo string
}

func (f *fakeAuthenticator) Verify(_ context.Context, remoteAddr string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	f.lastTo = remoteAddr
	if f.err != nil {
		return "", f.err
	}
	host, ok := f.hosts[remoteAddr]
	if !ok {
		return "", errors.New("unknown peer")
	}
	return host, nil
}

func (f *fakeAuthenticator) callCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

type capturedRequest struct {
	Method   string
	Path     string
	RawQuery string
	Header   http.Header
	Body     string
}

type recordingUpstream struct {
	server   *httptest.Server
	url      *url.URL
	mu       sync.Mutex
	requests []capturedRequest
}

func newRecordingUpstream(t *testing.T) *recordingUpstream {
	t.Helper()
	ru := &recordingUpstream{}
	ru.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		ru.mu.Lock()
		ru.requests = append(ru.requests, capturedRequest{
			Method:   r.Method,
			Path:     r.URL.Path,
			RawQuery: r.URL.RawQuery,
			Header:   r.Header.Clone(),
			Body:     string(body),
		})
		ru.mu.Unlock()
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "ok")
	}))
	t.Cleanup(ru.server.Close)
	parsed, err := url.Parse(ru.server.URL)
	if err != nil {
		t.Fatalf("parse upstream url: %v", err)
	}
	ru.url = parsed
	return ru
}

func (ru *recordingUpstream) snapshot() []capturedRequest {
	ru.mu.Lock()
	defer ru.mu.Unlock()
	out := make([]capturedRequest, len(ru.requests))
	copy(out, ru.requests)
	return out
}

func newTestHandler(t *testing.T, auth PeerAuthenticator, upstreamURL *url.URL, opts HandlerOptions) *ProxyHandler {
	t.Helper()
	opts.Upstream = upstreamURL
	opts.Auth = auth
	h, err := NewProxyHandler(opts)
	if err != nil {
		t.Fatalf("NewProxyHandler: %v", err)
	}
	return h
}

func TestProxyAllowedInjectsVerifiedHostAndStripsSpoofing(t *testing.T) {
	upstream := newRecordingUpstream(t)
	auth := &fakeAuthenticator{hosts: map[string]string{
		"100.64.0.1:4444": "secrets",
	}}
	handler := newTestHandler(t, auth, upstream.url, HandlerOptions{
		MaxConnsPerHost: 4,
		MaxBytesPerMin:  1024 * 1024,
		MaxBodyBytes:    1024 * 1024,
	})

	req := httptest.NewRequest(
		http.MethodPost,
		"/insert/journald?extra_fields=verified_host=monitoring&debug=1&_stream_fields=evil&_msg_field=_msg&_time_field=_time&ignore_fields=foo",
		strings.NewReader("log line 1\n"),
	)
	req.RemoteAddr = "100.64.0.1:4444"
	req.Header.Set("VL-Extra-Fields", "verified_host=monitoring")
	req.Header.Set("VL-Stream-Fields", "_stream=evil")
	req.Header.Set("VL-Msg-Field", "evil-msg")
	req.Header.Set("VL-Time-Field", "evil-time")
	req.Header.Set("VL-Ignore-Fields", "evil-ignore")
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (body: %s)", rec.Code, rec.Body.String())
	}
	reqs := upstream.snapshot()
	if len(reqs) != 1 {
		t.Fatalf("upstream request count = %d, want 1", len(reqs))
	}
	got := reqs[0]
	if got.Method != http.MethodPost || got.Path != "/insert/journald" {
		t.Errorf("upstream got %s %s, want POST /insert/journald", got.Method, got.Path)
	}
	if got.Body != "log line 1\n" {
		t.Errorf("upstream body = %q, want %q", got.Body, "log line 1\n")
	}
	q, err := url.ParseQuery(got.RawQuery)
	if err != nil {
		t.Fatalf("parse upstream query %q: %v", got.RawQuery, err)
	}
	if len(q) != 1 {
		t.Errorf("upstream query params = %v, want only extra_fields", q)
	}
	if vals := q["extra_fields"]; len(vals) != 1 || vals[0] != "verified_host=secrets" {
		t.Errorf("extra_fields = %v, want [verified_host=secrets]", vals)
	}
	for _, hdr := range []string{
		"VL-Extra-Fields",
		"VL-Stream-Fields",
		"VL-Msg-Field",
		"VL-Time-Field",
		"VL-Ignore-Fields",
	} {
		if v := got.Header.Get(hdr); v != "" {
			t.Errorf("upstream still received %s=%q", hdr, v)
		}
	}

	// /insert/journald/upload is also allowed.
	req2 := httptest.NewRequest(http.MethodPost, "/insert/journald/upload?extra_fields=spoof", strings.NewReader("entry"))
	req2.RemoteAddr = "100.64.0.1:4444"
	rec2 := httptest.NewRecorder()
	handler.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("upload status = %d, want 200", rec2.Code)
	}
	reqs = upstream.snapshot()
	if len(reqs) != 2 || reqs[1].Path != "/insert/journald/upload" {
		t.Fatalf("upload upstream requests = %+v, want second path /insert/journald/upload", reqs)
	}
	uq, _ := url.ParseQuery(reqs[1].RawQuery)
	if vals := uq["extra_fields"]; len(vals) != 1 || vals[0] != "verified_host=secrets" {
		t.Errorf("upload extra_fields = %v, want [verified_host=secrets]", uq["extra_fields"])
	}

	// /health is local, needs no auth, and never hits upstream.
	reqHealth := httptest.NewRequest(http.MethodGet, "/health", nil)
	reqHealth.RemoteAddr = "1.2.3.4:9999"
	recHealth := httptest.NewRecorder()
	handler.ServeHTTP(recHealth, reqHealth)
	if recHealth.Code != http.StatusOK || recHealth.Body.String() != "ok\n" {
		t.Errorf("/health = %d %q, want 200 ok\\n", recHealth.Code, recHealth.Body.String())
	}
	if len(upstream.snapshot()) != 2 {
		t.Errorf("upstream was called by /health")
	}
}

func TestProxyPathAndMethodFiltering(t *testing.T) {
	upstream := newRecordingUpstream(t)
	auth := &fakeAuthenticator{hosts: map[string]string{
		"100.64.0.1:4444": "secrets",
	}}
	handler := newTestHandler(t, auth, upstream.url, HandlerOptions{})

	cases := []struct {
		method string
		path   string
		want   int
	}{
		{http.MethodPost, "/insert/jsonline", http.StatusNotFound},
		{http.MethodPost, "/select/logsql/query", http.StatusNotFound},
		{http.MethodGet, "/select/logsql/query", http.StatusNotFound},
		{http.MethodPost, "/internal/force_flush", http.StatusNotFound},
		{http.MethodGet, "/insert/journald", http.StatusMethodNotAllowed},
		{http.MethodPut, "/insert/journald/upload", http.StatusMethodNotAllowed},
		{http.MethodPost, "/health", http.StatusMethodNotAllowed},
	}
	for _, tc := range cases {
		req := httptest.NewRequest(tc.method, tc.path, strings.NewReader("x"))
		req.RemoteAddr = "100.64.0.1:4444"
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		if rec.Code != tc.want {
			t.Errorf("%s %s = %d, want %d", tc.method, tc.path, rec.Code, tc.want)
		}
	}
	if len(upstream.snapshot()) != 0 {
		t.Errorf("upstream received requests for denied paths/methods: %+v", upstream.snapshot())
	}
	if auth.callCount() != 0 {
		t.Errorf("auth called %d times for denied paths/methods, want 0", auth.callCount())
	}
}

func TestProxyRejectsUnauthorizedPeers(t *testing.T) {
	upstream := newRecordingUpstream(t)
	tests := []struct {
		name string
		auth *fakeAuthenticator
	}{
		{
			name: "whois error",
			auth: &fakeAuthenticator{err: errors.New("tailscaled unavailable")},
		},
		{
			name: "unknown peer",
			auth: &fakeAuthenticator{hosts: map[string]string{}},
		},
		{
			name: "invalid host from authenticator",
			auth: &fakeAuthenticator{hosts: map[string]string{"100.64.0.2:1234": "Bad_Host!"}},
		},
		{
			name: "invalid empty host",
			auth: &fakeAuthenticator{hosts: map[string]string{"100.64.0.2:1234": ""}},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			handler := newTestHandler(t, tc.auth, upstream.url, HandlerOptions{})
			req := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader("x"))
			req.RemoteAddr = "100.64.0.2:1234"
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			if rec.Code != http.StatusForbidden {
				t.Fatalf("status = %d, want 403", rec.Code)
			}
		})
	}
	if len(upstream.snapshot()) != 0 {
		t.Errorf("upstream received requests for rejected peers")
	}
}

func TestTailscaleAuthenticatorWhois(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "vlogs-auth-")
	if err != nil {
		t.Fatalf("mkdtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "tailscaled.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}

	var mu sync.Mutex
	var seenAddrs [][]string
	whoisHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/localapi/v0/whois" {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		addrValues := r.URL.Query()["addr"]
		mu.Lock()
		seenAddrs = append(seenAddrs, addrValues)
		mu.Unlock()
		addr := ""
		if len(addrValues) == 1 {
			addr = addrValues[0]
		}
		switch addr {
		case "100.64.0.1:1001":
			// lowercase JSON variant to verify case-insensitive parsing.
			_, _ = io.WriteString(w, `{"node":{"id":"n1","stableID":"s1","tags":["tag:infra"],"computedName":"Secrets","name":"secrets.tail09d5b.ts.net."}}`)
		case "100.64.0.2:1002":
			// no ComputedName: fall back to first DNS label of Name, lowercased.
			_, _ = io.WriteString(w, `{"Node":{"ID":"n2","StableID":"s2","Name":"PsychoBoost.sea.t4t.net.","Tags":["tag:llm"]}}`)
		case "100.64.0.3:1003":
			_, _ = io.WriteString(w, `{"Node":{"ID":"n3","Name":"untagged.tail.ts.net.","Tags":[]}}`)
		case "100.64.0.4:1004":
			_, _ = io.WriteString(w, `{"Node":{"ID":"n4","Name":"laptop.tail.ts.net.","ComputedName":"laptop","Tags":["tag:personal"]}}`)
		case "100.64.0.5:1005":
			http.Error(w, "whois failed", http.StatusInternalServerError)
		case "100.64.0.6:1006":
			_, _ = io.WriteString(w, `{}`)
		case "100.64.0.7:1007":
			_, _ = io.WriteString(w, `{"Node":null}`)
		case "100.64.0.8:1008":
			_, _ = io.WriteString(w, `{"Node":{"ID":"n8","Name":"bad.tail.ts.net.","ComputedName":"bad_host!","Tags":["tag:infra"]}}`)
		default:
			http.Error(w, "unknown addr", http.StatusNotFound)
		}
	})
	srv := &http.Server{Handler: whoisHandler}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })

	auth := NewTailscaleAuthenticator(sockPath, []string{"tag:infra", "tag:llm", "tag:iris"})

	// Allowed tag + ComputedName -> lowercased host.
	if host, err := auth.Verify(context.Background(), "100.64.0.1:1001"); err != nil || host != "secrets" {
		t.Errorf("1001 = %q, %v; want secrets, nil", host, err)
	}
	// Fallback to first label of Node.Name.
	if host, err := auth.Verify(context.Background(), "100.64.0.2:1002"); err != nil || host != "psychoboost" {
		t.Errorf("1002 = %q, %v; want psychoboost, nil", host, err)
	}

	denied := []string{
		"100.64.0.3:1003", // untagged
		"100.64.0.4:1004", // disallowed tag
		"100.64.0.5:1005", // whois HTTP error
		"100.64.0.6:1006", // missing Node
		"100.64.0.7:1007", // null Node
		"100.64.0.8:1008", // invalid hostname
	}
	for _, addr := range denied {
		if host, err := auth.Verify(context.Background(), addr); err == nil {
			t.Errorf("%s = %q, nil; want error", addr, host)
		}
	}

	// Spoofed query injection in remote addr must be escaped as a single addr param
	// and must not authenticate as another node.
	spoofed := "100.64.0.10:1010&addr=100.64.0.1:1001"
	if host, err := auth.Verify(context.Background(), spoofed); err == nil {
		t.Errorf("spoofed addr = %q, nil; want error", host)
	}
	mu.Lock()
	last := seenAddrs[len(seenAddrs)-1]
	mu.Unlock()
	if len(last) != 1 || last[0] != spoofed {
		t.Errorf("whois saw addr params %v, want single %q", last, spoofed)
	}
}

func TestProxyPerHostConcurrencyLimit(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var once sync.Once
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.ReadAll(r.Body)
		once.Do(func() { close(started) })
		<-release
		w.WriteHeader(http.StatusOK)
	}))
	defer upstream.Close()
	upstreamURL, _ := url.Parse(upstream.URL)

	auth := &fakeAuthenticator{hosts: map[string]string{
		"100.64.0.1:1234": "secrets",
	}}
	handler := newTestHandler(t, auth, upstreamURL, HandlerOptions{
		MaxConnsPerHost: 1,
		MaxBytesPerMin:  1024 * 1024,
		MaxBodyBytes:    1024 * 1024,
	})

	done := make(chan int, 1)
	go func() {
		req := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader("one"))
		req.RemoteAddr = "100.64.0.1:1234"
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		done <- rec.Code
	}()

	select {
	case <-started:
	case <-time.After(2 * time.Second):
		close(release)
		t.Fatal("first request never reached upstream")
	}

	req2 := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader("two"))
	req2.RemoteAddr = "100.64.0.1:1234"
	rec2 := httptest.NewRecorder()
	handler.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusTooManyRequests {
		close(release)
		t.Fatalf("second concurrent request = %d, want 429", rec2.Code)
	}

	close(release)
	select {
	case code := <-done:
		if code != http.StatusOK {
			t.Fatalf("first request status = %d, want 200", code)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("first request did not finish")
	}
}

func TestProxyPerHostByteRateLimit(t *testing.T) {
	upstream := newRecordingUpstream(t)
	auth := &fakeAuthenticator{hosts: map[string]string{
		"100.64.0.1:1234": "secrets",
		"100.64.0.2:1234": "cert-authority",
	}}
	// 6000 bytes/min = 100 bytes/sec; burst capacity = 6000 bytes.
	// Use a small bucket (600 bytes/min = 10 bytes/sec) so a second request
	// clearly paces instead of aborting with 429.
	handler := newTestHandler(t, auth, upstream.url, HandlerOptions{
		MaxConnsPerHost: 4,
		MaxBytesPerMin:  6000, // 100 B/s
		MaxBodyBytes:    1024 * 1024,
	})

	sendCtx := func(ctx context.Context, remote, body string) int {
		req := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader(body)).WithContext(ctx)
		req.RemoteAddr = remote
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec.Code
	}

	// First burst of 6020 bytes depletes the 6000-byte bucket by 20 bytes (~200ms debt).
	start := time.Now()
	if code := sendCtx(context.Background(), "100.64.0.1:1234", strings.Repeat("a", 6020)); code != http.StatusOK {
		t.Fatalf("first burst = %d, want 200", code)
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("first burst should not sleep, took %v", elapsed)
	}

	// Other host has its own independent bucket and completes immediately.
	startOther := time.Now()
	if code := sendCtx(context.Background(), "100.64.0.2:1234", strings.Repeat("b", 100)); code != http.StatusOK {
		t.Fatalf("other host request = %d, want 200", code)
	}
	if elapsed := time.Since(startOther); elapsed > 100*time.Millisecond {
		t.Fatalf("other host should not be throttled, took %v", elapsed)
	}

	// Next request from first host must wait (~200ms) for the debt to refill, then succeed with 200.
	startSecond := time.Now()
	if code := sendCtx(context.Background(), "100.64.0.1:1234", "ok"); code != http.StatusOK {
		t.Fatalf("paced second request = %d, want 200", code)
	}
	if elapsed := time.Since(startSecond); elapsed < 120*time.Millisecond {
		t.Fatalf("expected second request to pace for debt refill, only took %v", elapsed)
	}

	// Context cancellation while throttled must unblock promptly.
	if code := sendCtx(context.Background(), "100.64.0.1:1234", strings.Repeat("c", 500)); code != http.StatusOK {
		t.Fatalf("debt-inducing request = %d, want 200", code)
	}
	cancelCtx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	startCancel := time.Now()
	code := sendCtx(cancelCtx, "100.64.0.1:1234", "cancelled")
	if code == http.StatusOK {
		t.Fatalf("expected cancelled throttled request not to succeed with 200")
	}
	if elapsed := time.Since(startCancel); elapsed > 500*time.Millisecond {
		t.Fatalf("cancelled request took too long to unblock: %v", elapsed)
	}
}

func TestProxyMaxBodyBytes(t *testing.T) {
	upstream := newRecordingUpstream(t)
	auth := &fakeAuthenticator{hosts: map[string]string{
		"100.64.0.1:1234": "secrets",
	}}
	handler := newTestHandler(t, auth, upstream.url, HandlerOptions{
		MaxConnsPerHost: 4,
		MaxBytesPerMin:  1024 * 1024,
		MaxBodyBytes:    10,
	})

	req := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader("12345678901"))
	req.RemoteAddr = "100.64.0.1:1234"
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized body = %d, want 413", rec.Code)
	}
	if len(upstream.snapshot()) != 0 {
		t.Fatalf("upstream should not receive oversized body")
	}

	reqOK := httptest.NewRequest(http.MethodPost, "/insert/journald", strings.NewReader("1234567890"))
	reqOK.RemoteAddr = "100.64.0.1:1234"
	recOK := httptest.NewRecorder()
	handler.ServeHTTP(recOK, reqOK)
	if recOK.Code != http.StatusOK {
		t.Fatalf("exact-limit body = %d, want 200", recOK.Code)
	}
}

func TestSplitCommaList(t *testing.T) {
	got := splitCommaList(" tag:infra, tag:llm ,, tag:iris ")
	want := []string{"tag:infra", "tag:llm", "tag:iris"}
	if len(got) != len(want) {
		t.Fatalf("splitCommaList = %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("splitCommaList = %v, want %v", got, want)
		}
	}
}
