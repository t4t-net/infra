package main

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type localStepCA struct {
	dir              string
	caURL            string
	rootPath         string
	sshHostCAPubPath string
	pki              *testPKI
	httpClient       *http.Client
	logs             *safeBuffer
}

func startLocalStepCA(t *testing.T) *localStepCA {
	t.Helper()
	stepCABin, err := exec.LookPath("step-ca")
	if err != nil {
		t.Skip("step-ca not in PATH; skipping real step-ca integration test")
	}

	now := time.Now().UTC()
	pki := newTestPKI(t, now)
	dir := t.TempDir()

	rootPath := filepath.Join(dir, "root_ca.crt")
	interPath := filepath.Join(dir, "intermediate_ca.crt")
	interKeyPath := filepath.Join(dir, "intermediate_ca_key")
	sshHostCAKeyPath := filepath.Join(dir, "ssh_host_ca_key")
	sshHostCAPubPath := filepath.Join(dir, "ssh_host_ca_key.pub")
	sshUserCAKeyPath := filepath.Join(dir, "ssh_user_ca_key")

	rootPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: pki.rootCert.Raw})
	interPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: pki.interCert.Raw})
	interKeyDER, err := x509.MarshalECPrivateKey(pki.interKey)
	if err != nil {
		t.Fatal(err)
	}
	interKeyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: interKeyDER})

	sshHostPEMBlock, err := ssh.MarshalPrivateKey(pki.sshCAKey, "")
	if err != nil {
		t.Fatal(err)
	}
	sshHostKeyPEM := pem.EncodeToMemory(sshHostPEMBlock)

	writeFile := func(p string, b []byte, mode os.FileMode) {
		t.Helper()
		if err := os.WriteFile(p, b, mode); err != nil {
			t.Fatal(err)
		}
	}
	writeFile(rootPath, rootPEM, 0o644)
	writeFile(interPath, interPEM, 0o644)
	writeFile(interKeyPath, interKeyPEM, 0o600)
	writeFile(sshHostCAKeyPath, sshHostKeyPEM, 0o600)
	writeFile(sshHostCAPubPath, ssh.MarshalAuthorizedKey(pki.sshCAPub), 0o644)
	writeFile(sshUserCAKeyPath, sshHostKeyPEM, 0o600)

	x5cX509Tpl := filepath.Join(dir, "x5c-x509.tpl")
	writeFile(x5cX509Tpl, []byte(`{{- fail "unauthorized: x5c only signs ssh host certificates" -}}`), 0o644)

	x5cSSHTpl := filepath.Join(dir, "x5c-ssh.tpl")
	writeFile(x5cSSHTpl, []byte(`{{- if ne .Type "host" -}}
{{- fail "unauthorized: x5c only signs ssh host certificates" -}}
{{- end -}}
{{- if eq (len .Principals) 0 -}}
{{- fail "unauthorized: ssh host cert requires at least one principal" -}}
{{- end -}}
{{- $allowed := list -}}
{{- range .AuthorizationCrt.DNSNames -}}
{{- if not (contains "*" .) -}}
{{- $allowed = append $allowed . -}}
{{- $allowed = append $allowed (first (splitList "." .)) -}}
{{- end -}}
{{- end -}}
{{- range .Principals -}}
{{- if not (has . $allowed) -}}
{{- fail "unauthorized: ssh principal isnt on th x5c leaf" -}}
{{- end -}}
{{- end -}}
{
  "type": {{ toJson .Type }},
  "keyId": {{ toJson .AuthorizationCrt.Subject.CommonName }},
  "principals": {{ toJson .Principals }},
  "extensions": {},
  "criticalOptions": {}
}`), 0o644)

	sshTpl := filepath.Join(dir, "ssh.tpl")
	writeFile(sshTpl, []byte(`{{- if ne .Type "host" -}}
{{- fail "unauthorized: sshpop only renews ssh host certificates" -}}
{{- end -}}
{
  "type": {{ toJson .Type }},
  "keyId": {{ toJson .KeyID }},
  "principals": {{ toJson .Principals }},
  "extensions": {{ toJson .Extensions }},
  "criticalOptions": {{ toJson .CriticalOptions }}
}`), 0o644)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()

	rootsB64 := base64.StdEncoding.EncodeToString(append(append([]byte{}, rootPEM...), interPEM...))
	caCfg := map[string]any{
		"root":     rootPath,
		"crt":      interPath,
		"key":      interKeyPath,
		"address":  addr,
		"dnsNames": []string{"127.0.0.1", "localhost"},
		"logger":   map[string]any{"format": "text"},
		"db": map[string]any{
			"type":       "badgerv2",
			"dataSource": filepath.Join(dir, "db"),
		},
		"ssh": map[string]any{
			"hostKey": sshHostCAKeyPath,
			"userKey": sshUserCAKeyPath,
		},
		"authority": map[string]any{
			"provisioners": []any{
				map[string]any{
					"type":    "ACME",
					"name":    "acme",
					"forceCN": true,
					"claims": map[string]any{
						"maxTLSCertDuration":     "8760h",
						"defaultTLSCertDuration": "8760h",
					},
					"challenges": []string{"http-01"},
				},
				map[string]any{
					"type": "SSHPOP",
					"name": "sshpop",
					"claims": map[string]any{
						"enableSSHCA":                true,
						"defaultHostSSHCertDuration": "168h",
						"maxHostSSHCertDuration":     "720h",
					},
					"options": map[string]any{
						"ssh": map[string]any{"templateFile": sshTpl},
					},
				},
				map[string]any{
					"type":  "X5C",
					"name":  "x5c",
					"roots": rootsB64,
					"claims": map[string]any{
						"defaultHostSSHCertDuration": "4h",
						"maxHostSSHCertDuration":     "8h",
						"disableRenewal":             true,
						"enableSSHCA":                true,
					},
					"options": map[string]any{
						"x509": map[string]any{"templateFile": x5cX509Tpl},
						"ssh":  map[string]any{"templateFile": x5cSSHTpl},
					},
				},
			},
		},
	}
	caCfgBytes, err := json.MarshalIndent(caCfg, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	caCfgPath := filepath.Join(dir, "ca.json")
	writeFile(caCfgPath, caCfgBytes, 0o600)

	ctx, cancel := context.WithCancel(context.Background())
	cmd := exec.CommandContext(ctx, stepCABin, caCfgPath)
	logs := &safeBuffer{}
	cmd.Stdout = logs
	cmd.Stderr = logs
	if err := cmd.Start(); err != nil {
		cancel()
		t.Fatalf("start step-ca: %v", err)
	}
	t.Cleanup(func() {
		cancel()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})

	httpClient := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{
				RootCAs:    pki.rootPool,
				MinVersion: tls.VersionTLS12,
			},
		},
	}

	caURL := "https://" + addr
	ready := false
	for range 50 {
		resp, err := httpClient.Get(caURL + "/health")
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("step-ca never became healthy; logs:\n%s", logs.String())
	}

	return &localStepCA{
		dir:              dir,
		caURL:            caURL,
		rootPath:         rootPath,
		sshHostCAPubPath: sshHostCAPubPath,
		pki:              pki,
		httpClient:       httpClient,
		logs:             logs,
	}
}

// TestRealStepCA_X5CAndSSHPOP spins up a real step-ca process configured with
// the exact x5c (including x5c-ssh.tpl) and sshpop provisioners from our infra,
// and verifies certd's native Go JWS + HTTP calls against it end-to-end.
func TestRealStepCA_X5CAndSSHPOP(t *testing.T) {
	ca := startLocalStepCA(t)
	now := time.Now().UTC()

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// Issue a leaf cert for testbox.sea.t4t.net + testbox.tail09d5b.ts.net
	leafChain, leafKey := ca.pki.issueLeaf(t, "testbox.sea.t4t.net", []string{"testbox.sea.t4t.net", "testbox.tail09d5b.ts.net"}, now.Add(-time.Minute), now.Add(365*24*time.Hour))
	hostKeyPath, hostPubPath, _, _ := writeTestHostSSHKey(t, ca.dir)

	stepClient, err := NewStepCAClient(ca.caURL, ca.httpClient, nil)
	if err != nil {
		t.Fatal(err)
	}

	principals := []string{"testbox.sea.t4t.net", "testbox", "testbox.tail09d5b.ts.net"}
	sshCfg := &SSHConfig{
		HostKeyPath:       hostKeyPath,
		HostPubKeyPath:    hostPubPath,
		CertPath:          hostKeyPath + "-cert.pub",
		HostCAPubPath:     ca.sshHostCAPubPath,
		KeyID:             "testbox.sea.t4t.net",
		Principals:        principals,
		X5CProvisioner:    "x5c",
		SSHPOPProvisioner: "sshpop",
		RenewBeforeFrac:   1.0 / 3.0,
	}
	sshMgr, err := NewSSHManager(sshCfg, stepClient, nil, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	x509State := &X509State{Chain: leafChain, Leaf: leafChain[0], PrivateKey: leafKey}

	// 1. Bootstrap SSH host cert via real step-ca x5c!
	st1, changed, err := sshMgr.Reconcile(ctx, x509State)
	if err != nil || !changed || st1 == nil {
		t.Fatalf("real step-ca x5c bootstrap failed: changed=%v err=%v\nstep-ca logs:\n%s", changed, err, ca.logs.String())
	}
	t.Logf("x5c signed cert: keyID=%s principals=%v validAfter=%s validBefore=%s dur=%s",
		st1.Cert.KeyId, st1.Cert.ValidPrincipals, st1.ValidAfter, st1.ValidBefore, st1.ValidBefore.Sub(st1.ValidAfter))

	if !slices.Equal(normalizeStringSet(st1.Cert.ValidPrincipals, false), normalizeStringSet(principals, false)) {
		t.Fatalf("principals mismatch: got %v, want %v", st1.Cert.ValidPrincipals, principals)
	}

	// 2. Directly exercise real step-ca sshpop renewal!
	hostKey, err := sshMgr.readHostPrivateKey()
	if err != nil {
		t.Fatal(err)
	}
	renewed, err := stepClient.RenewSSHWithPOP(ctx, st1.Cert, hostKey, "sshpop")
	if err != nil {
		t.Fatalf("real step-ca sshpop renew failed: %v\nstep-ca logs:\n%s", err, ca.logs.String())
	}
	t.Logf("sshpop renewed cert: serial=%d validAfter=%s validBefore=%s dur=%s",
		renewed.Serial,
		time.Unix(int64(renewed.ValidAfter), 0).UTC(),
		time.Unix(int64(renewed.ValidBefore), 0).UTC(),
		time.Unix(int64(renewed.ValidBefore), 0).Sub(time.Unix(int64(renewed.ValidAfter), 0)),
	)
	if renewed.Serial == st1.Cert.Serial {
		t.Fatalf("expected renewed cert to have a fresh serial number, got same %d", renewed.Serial)
	}

	// 3. Verify x5c-ssh.tpl still blocks unauthorized principals
	hostPub, err := sshMgr.readHostPublicKey()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := stepClient.SignSSHWithX5C(ctx, leafChain, leafKey, hostPub, "x5c", "testbox.sea.t4t.net", []string{"otherbox.sea.t4t.net"}); err == nil {
		t.Fatal("expected step-ca x5c-ssh.tpl to reject unauthorized principal, but it succeeded")
	} else {
		t.Logf("unauthorized principal properly rejected: %v", err)
	}
}

// TestRealStepCA_MLDSA87_X5CAndSSHPOP exercises our PQC target topology against a real
// step-ca 0.31+ process: ML-DSA-87 Root CA + ML-DSA-87 Intermediate CA, TLS 1.3 only,
// ECDSA P-384 leaf cert (for x5c ES384 JWS compatibility), and ECDSA P-384 SSH Host CA.
func TestRealStepCA_MLDSA87_X5CAndSSHPOP(t *testing.T) {
	stepCABin, err := exec.LookPath("step-ca")
	if err != nil {
		t.Skip("step-ca not in PATH; skipping real step-ca ML-DSA-87 integration test")
	}

	now := time.Now().UTC()
	dir := t.TempDir()

	rootKey, err := mldsa.GenerateKey(mldsa.MLDSA87())
	if err != nil {
		t.Fatal(err)
	}
	rootTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test-mldsa87-root-ca"},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootTmpl, rootTmpl, rootKey.Public(), rootKey)
	if err != nil {
		t.Fatal(err)
	}
	rootCert, err := x509.ParseCertificate(rootDER)
	if err != nil {
		t.Fatal(err)
	}

	interKey, err := mldsa.GenerateKey(mldsa.MLDSA87())
	if err != nil {
		t.Fatal(err)
	}
	interTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(2),
		Subject:               pkix.Name{CommonName: "test-mldsa87-intermediate-ca"},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	interDER, err := x509.CreateCertificate(rand.Reader, interTmpl, rootCert, interKey.Public(), rootKey)
	if err != nil {
		t.Fatal(err)
	}
	interCert, err := x509.ParseCertificate(interDER)
	if err != nil {
		t.Fatal(err)
	}

	sshHostCAKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sshHostCASigner, err := ssh.NewSignerFromKey(sshHostCAKey)
	if err != nil {
		t.Fatal(err)
	}
	sshHostCAPub := sshHostCASigner.PublicKey()

	rootPath := filepath.Join(dir, "root_ca.crt")
	interPath := filepath.Join(dir, "intermediate_ca.crt")
	interKeyPath := filepath.Join(dir, "intermediate_ca_key")
	sshHostCAKeyPath := filepath.Join(dir, "ssh_host_ca_key")
	sshHostCAPubPath := filepath.Join(dir, "ssh_host_ca_key.pub")
	sshUserCAKeyPath := filepath.Join(dir, "ssh_user_ca_key")

	rootPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootCert.Raw})
	interPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: interCert.Raw})
	interKeyDER, err := x509.MarshalPKCS8PrivateKey(interKey)
	if err != nil {
		t.Fatal(err)
	}
	interKeyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: interKeyDER})

	sshHostPEMBlock, err := ssh.MarshalPrivateKey(crypto.PrivateKey(sshHostCAKey), "")
	if err != nil {
		t.Fatal(err)
	}
	sshHostKeyPEM := pem.EncodeToMemory(sshHostPEMBlock)

	writeFile := func(p string, b []byte, mode os.FileMode) {
		t.Helper()
		if err := os.WriteFile(p, b, mode); err != nil {
			t.Fatal(err)
		}
	}
	writeFile(rootPath, rootPEM, 0o644)
	writeFile(interPath, interPEM, 0o644)
	writeFile(interKeyPath, interKeyPEM, 0o600)
	writeFile(sshHostCAKeyPath, sshHostKeyPEM, 0o600)
	writeFile(sshHostCAPubPath, ssh.MarshalAuthorizedKey(sshHostCAPub), 0o644)
	writeFile(sshUserCAKeyPath, sshHostKeyPEM, 0o600)

	x5cX509Tpl := filepath.Join(dir, "x5c-x509.tpl")
	writeFile(x5cX509Tpl, []byte(`{{- fail "unauthorized: x5c only signs ssh host certificates" -}}`), 0o644)

	x5cSSHTpl := filepath.Join(dir, "x5c-ssh.tpl")
	writeFile(x5cSSHTpl, []byte(`{{- if ne .Type "host" -}}
{{- fail "unauthorized: x5c only signs ssh host certificates" -}}
{{- end -}}
{{- if eq (len .Principals) 0 -}}
{{- fail "unauthorized: ssh host cert requires at least one principal" -}}
{{- end -}}
{{- $allowed := list -}}
{{- range .AuthorizationCrt.DNSNames -}}
{{- if not (contains "*" .) -}}
{{- $allowed = append $allowed . -}}
{{- $allowed = append $allowed (first (splitList "." .)) -}}
{{- end -}}
{{- end -}}
{{- range .Principals -}}
{{- if not (has . $allowed) -}}
{{- fail "unauthorized: ssh principal isnt on th x5c leaf" -}}
{{- end -}}
{{- end -}}
{
  "type": {{ toJson .Type }},
  "keyId": {{ toJson .AuthorizationCrt.Subject.CommonName }},
  "principals": {{ toJson .Principals }},
  "extensions": {},
  "criticalOptions": {}
}`), 0o644)

	sshTpl := filepath.Join(dir, "ssh.tpl")
	writeFile(sshTpl, []byte(`{{- if ne .Type "host" -}}
{{- fail "unauthorized: sshpop only renews ssh host certificates" -}}
{{- end -}}
{
  "type": {{ toJson .Type }},
  "keyId": {{ toJson .KeyID }},
  "principals": {{ toJson .Principals }},
  "extensions": {{ toJson .Extensions }},
  "criticalOptions": {{ toJson .CriticalOptions }}
}`), 0o644)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()

	rootsB64 := base64.StdEncoding.EncodeToString(append(append([]byte{}, rootPEM...), interPEM...))
	caCfg := map[string]any{
		"root":     rootPath,
		"crt":      interPath,
		"key":      interKeyPath,
		"address":  addr,
		"dnsNames": []string{"127.0.0.1", "localhost"},
		"logger":   map[string]any{"format": "text"},
		"tls": map[string]any{
			"minVersion":    1.3,
			"maxVersion":    1.3,
			"renegotiation": false,
		},
		"db": map[string]any{
			"type":       "badgerv2",
			"dataSource": filepath.Join(dir, "db"),
		},
		"ssh": map[string]any{
			"hostKey": sshHostCAKeyPath,
			"userKey": sshUserCAKeyPath,
		},
		"authority": map[string]any{
			"provisioners": []any{
				map[string]any{
					"type": "SSHPOP",
					"name": "sshpop",
					"claims": map[string]any{
						"enableSSHCA":                true,
						"defaultHostSSHCertDuration": "168h",
						"maxHostSSHCertDuration":     "720h",
					},
					"options": map[string]any{
						"ssh": map[string]any{"templateFile": sshTpl},
					},
				},
				map[string]any{
					"type":  "X5C",
					"name":  "x5c",
					"roots": rootsB64,
					"claims": map[string]any{
						"defaultHostSSHCertDuration": "4h",
						"maxHostSSHCertDuration":     "8h",
						"disableRenewal":             true,
						"enableSSHCA":                true,
					},
					"options": map[string]any{
						"x509": map[string]any{"templateFile": x5cX509Tpl},
						"ssh":  map[string]any{"templateFile": x5cSSHTpl},
					},
				},
			},
		},
	}
	caCfgBytes, err := json.MarshalIndent(caCfg, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	caCfgPath := filepath.Join(dir, "ca.json")
	writeFile(caCfgPath, caCfgBytes, 0o600)

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	cmd := exec.CommandContext(ctx, stepCABin, caCfgPath)
	logs := &safeBuffer{}
	cmd.Stdout = logs
	cmd.Stderr = logs
	if err := cmd.Start(); err != nil {
		t.Fatalf("start ML-DSA-87 step-ca: %v", err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})

	rootPool := x509.NewCertPool()
	rootPool.AddCert(rootCert)
	httpClient := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{
				RootCAs:    rootPool,
				MinVersion: tls.VersionTLS13,
			},
		},
	}

	caURL := "https://" + addr
	ready := false
	for range 50 {
		resp, err := httpClient.Get(caURL + "/health")
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("ML-DSA-87 step-ca never became healthy; logs:\n%s", logs.String())
	}

	// Issue a P-384 leaf cert signed by the ML-DSA-87 Intermediate CA
	leafKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(100),
		Subject:      pkix.Name{CommonName: "pqcbox.sea.t4t.net"},
		DNSNames:     []string{"pqcbox.sea.t4t.net", "pqcbox.tail09d5b.ts.net"},
		NotBefore:    now.Add(-time.Minute),
		NotAfter:     now.Add(90 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, interCert, &leafKey.PublicKey, interKey)
	if err != nil {
		t.Fatal(err)
	}
	leafCert, err := x509.ParseCertificate(leafDER)
	if err != nil {
		t.Fatal(err)
	}
	if leafCert.SignatureAlgorithm != x509.MLDSA87 {
		t.Fatalf("expected ML-DSA-87 signature on leaf cert, got %v", leafCert.SignatureAlgorithm)
	}
	leafChain := []*x509.Certificate{leafCert, interCert}

	hostKeyPath, hostPubPath, _, _ := writeTestHostSSHKey(t, dir)
	stepClient, err := NewStepCAClient(caURL, httpClient, nil)
	if err != nil {
		t.Fatal(err)
	}

	principals := []string{"pqcbox.sea.t4t.net", "pqcbox", "pqcbox.tail09d5b.ts.net"}
	sshCfg := &SSHConfig{
		HostKeyPath:       hostKeyPath,
		HostPubKeyPath:    hostPubPath,
		CertPath:          hostKeyPath + "-cert.pub",
		HostCAPubPath:     sshHostCAPubPath,
		KeyID:             "pqcbox.sea.t4t.net",
		Principals:        principals,
		X5CProvisioner:    "x5c",
		SSHPOPProvisioner: "sshpop",
		RenewBeforeFrac:   1.0 / 3.0,
	}
	sshMgr, err := NewSSHManager(sshCfg, stepClient, nil, quietLogger())
	if err != nil {
		t.Fatal(err)
	}

	st1, changed, err := sshMgr.Reconcile(ctx, &X509State{Chain: leafChain, Leaf: leafCert, PrivateKey: leafKey})
	if err != nil || !changed || st1 == nil {
		t.Fatalf("ML-DSA-87 CA + P-384 leaf x5c bootstrap failed: changed=%v err=%v\nstep-ca logs:\n%s", changed, err, logs.String())
	}
	if st1.Cert.SignatureKey.Type() != ssh.KeyAlgoECDSA384 {
		t.Fatalf("expected P-384 SSH host CA signature key, got %s", st1.Cert.SignatureKey.Type())
	}

	x5cDur := time.Unix(int64(st1.Cert.ValidBefore), 0).Sub(time.Unix(int64(st1.Cert.ValidAfter), 0))
	if x5cDur < 3*time.Hour || x5cDur > 4*time.Hour+5*time.Minute {
		t.Fatalf("expected x5c ssh host cert duration ~4h, got %s", x5cDur)
	}

	hostKey, err := sshMgr.readHostPrivateKey()
	if err != nil {
		t.Fatal(err)
	}
	renewed, err := stepClient.RenewSSHWithPOP(ctx, st1.Cert, hostKey, "sshpop")
	if err != nil {
		t.Fatalf("ML-DSA-87 step-ca sshpop renew failed: %v\nstep-ca logs:\n%s", err, logs.String())
	}
	renewedDur := time.Unix(int64(renewed.ValidBefore), 0).Sub(time.Unix(int64(renewed.ValidAfter), 0))
	if renewedDur <= 0 || renewedDur > 720*time.Hour {
		t.Fatalf("expected sshpop ssh host cert duration within max 720h, got %s", renewedDur)
	}

	hostPub, err := sshMgr.readHostPublicKey()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := stepClient.SignSSHWithX5C(ctx, leafChain, leafKey, hostPub, "x5c", "pqcbox.sea.t4t.net", []string{"otherbox.sea.t4t.net"}); err == nil {
		t.Fatal("expected ML-DSA-87 step-ca x5c-ssh.tpl to reject unauthorized principal")
	}

	// A user SSH cert must not be renewable through sshpop (would bypass disableRenewal on google OIDC)
	userCert := &ssh.Certificate{
		Key:             hostPub,
		Serial:          999,
		CertType:        ssh.UserCert,
		KeyId:           "ellie",
		ValidPrincipals: []string{"ellie"},
		ValidAfter:      uint64(now.Add(-time.Minute).Unix()),
		ValidBefore:     uint64(now.Add(time.Hour).Unix()),
	}
	if err := userCert.SignCert(rand.Reader, sshHostCASigner); err != nil {
		t.Fatal(err)
	}
	if _, err := stepClient.RenewSSHWithPOP(ctx, userCert, hostKey, "sshpop"); err == nil {
		t.Fatal("expected sshpop to reject ssh user certificate renewal")
	}
}

// TestRealStepCA_FullACMEHTTP01 runs the entire Daemon (ACME HTTP-01 on :80 -> x509 cert ->
// x5c SSH host cert -> metrics -> no-op second pass) against a real step-ca process.
// Requires binding :80, so opt-in via CERTD_TEST_ACME_PORT80=1.
func TestRealStepCA_FullACMEHTTP01(t *testing.T) {
	if os.Getenv("CERTD_TEST_ACME_PORT80") != "1" {
		t.Skip("set CERTD_TEST_ACME_PORT80=1 (with :80 bind permissions) to run live ACME HTTP-01 test")
	}
	ca := startLocalStepCA(t)

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	stateDir := filepath.Join(ca.dir, "certd-state")
	hostKeyPath, hostPubPath, _, _ := writeTestHostSSHKey(t, ca.dir)

	cfg := &Config{
		CAURL:       ca.caURL,
		RootCAPath:  ca.rootPath,
		StateDir:    stateDir,
		CheckEvery:  Duration(15 * time.Minute),
		HTTPTimeout: Duration(15 * time.Second),
		X509: &X509Config{
			DirectoryURL:     ca.caURL + "/acme/acme/directory",
			Email:            "ellie@t4t.net",
			Domains:          []string{"localhost"},
			HTTP01ListenAddr: "127.0.0.1:80",
			RenewBeforeFrac:  1.0 / 3.0,
			ReloadUnits:      []string{"openbao.service"},
		},
		SSH: &SSHConfig{
			HostKeyPath:       hostKeyPath,
			HostPubKeyPath:    hostPubPath,
			CertPath:          hostKeyPath + "-cert.pub",
			HostCAPubPath:     ca.sshHostCAPubPath,
			KeyID:             "localhost",
			Principals:        []string{"localhost"},
			X5CProvisioner:    "x5c",
			SSHPOPProvisioner: "sshpop",
			RenewBeforeFrac:   1.0 / 3.0,
			ReloadUnits:       []string{"sshd.service"},
		},
	}

	x509Mgr := NewX509Manager(cfg.X509, stateDir, -1, ca.pki.rootPool, ca.httpClient, nil, quietLogger())
	stepClient, err := NewStepCAClient(ca.caURL, ca.httpClient, nil)
	if err != nil {
		t.Fatal(err)
	}
	sshMgr, err := NewSSHManager(cfg.SSH, stepClient, nil, quietLogger())
	if err != nil {
		t.Fatal(err)
	}
	reloader := &fakeReloader{}
	d := NewDaemon(cfg, x509Mgr, sshMgr, reloader, &fakeNotifier{}, nil, quietLogger())

	res := d.ReconcileOnce(ctx)
	if res.Err != nil {
		t.Fatalf("full ACME+SSH reconcile failed: %v\nstep-ca logs:\n%s", res.Err, ca.logs.String())
	}
	if !res.X509Changed || !res.SSHChanged {
		t.Fatalf("expected both certs changed on first pass: x509=%v ssh=%v", res.X509Changed, res.SSHChanged)
	}
	if res.X509.Leaf.Subject.CommonName != "localhost" {
		t.Fatalf("expected CN=localhost, got %q", res.X509.Leaf.Subject.CommonName)
	}
	t.Logf("ACME issued x509 cert: CN=%s SANs=%v notAfter=%s", res.X509.Leaf.Subject.CommonName, res.X509.Leaf.DNSNames, res.X509.NotAfter)
	t.Logf("x5c issued SSH cert: keyID=%s principals=%v validBefore=%s", res.SSH.Cert.KeyId, res.SSH.Cert.ValidPrincipals, res.SSH.ValidBefore)

	// Confirm ephemeral HTTP-01 listener is closed after ACME finishes!
	ln, err := net.Listen("tcp", "127.0.0.1:80")
	if err != nil {
		t.Fatalf("expected :80 to be free after ACME completed, got: %v", err)
	}
	_ = ln.Close()

	// Second pass must be a complete no-op with zero reloads
	reloader.units = nil
	res2 := d.ReconcileOnce(ctx)
	if res2.Err != nil || res2.X509Changed || res2.SSHChanged || len(reloader.units) != 0 {
		t.Fatalf("second pass should be no-op: err=%v x509=%v ssh=%v reloads=%v", res2.Err, res2.X509Changed, res2.SSHChanged, reloader.units)
	}
}

type safeBuffer struct {
	mu sync.Mutex
	b  []byte
}

func (s *safeBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.b = append(s.b, p...)
	return len(p), nil
}

func (s *safeBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return string(s.b)
}
