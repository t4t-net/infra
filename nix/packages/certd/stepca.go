package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

type StepCAClient struct {
	caURL      string
	caHost     string
	httpClient *http.Client
	now        func() time.Time
}

func NewStepCAClient(caURL string, httpClient *http.Client, now func() time.Time) (*StepCAClient, error) {
	u, err := url.Parse(caURL)
	if err != nil {
		return nil, fmt.Errorf("parse ca_url %q: %w", caURL, err)
	}
	host := strings.ToLower(u.Hostname())
	if host == "" {
		return nil, fmt.Errorf("ca_url %q has empty host", caURL)
	}
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if httpClient == nil {
		return nil, fmt.Errorf("httpClient must not be nil")
	}
	if now == nil {
		now = time.Now
	}
	return &StepCAClient{
		caURL:      strings.TrimRight(caURL, "/"),
		caHost:     host,
		httpClient: httpClient,
		now:        now,
	}, nil
}

type stepSSHSignPayload struct {
	Issuer    string          `json:"iss"`
	Subject   string          `json:"sub"`
	Audience  string          `json:"aud"`
	ExpiresAt int64           `json:"exp"`
	NotBefore int64           `json:"nbf"`
	IssuedAt  int64           `json:"iat"`
	ID        string          `json:"jti"`
	Step      *stepSSHWrapper `json:"step,omitempty"`
}

type stepSSHWrapper struct {
	SSH *stepSSHOptions `json:"ssh,omitempty"`
}

type stepSSHOptions struct {
	CertType   string   `json:"certType,omitempty"`
	KeyID      string   `json:"keyID,omitempty"`
	Principals []string `json:"principals,omitempty"`
}

type stepSSHSignRequest struct {
	PublicKey  []byte   `json:"publicKey"`
	OTT        string   `json:"ott"`
	CertType   string   `json:"certType"`
	KeyID      string   `json:"keyID"`
	Principals []string `json:"principals"`
}

type stepSSHRenewRequest struct {
	OTT string `json:"ott"`
}

type stepSSHResponse struct {
	Certificate string `json:"crt"`
}

// SignSSHWithX5C exchanges an X.509 machine cert chain + private key for an SSH host certificate
// via step-ca's x5c provisioner (POST /1.0/ssh/sign).
func (c *StepCAClient) SignSSHWithX5C(
	ctx context.Context,
	chain []*x509.Certificate,
	leafKey crypto.Signer,
	sshPub ssh.PublicKey,
	provisioner string,
	keyID string,
	principals []string,
) (*ssh.Certificate, error) {
	if len(chain) == 0 {
		return nil, fmt.Errorf("x5c certificate chain is empty")
	}
	jti, err := randomJTI()
	if err != nil {
		return nil, err
	}

	// RFC 7515 x5c header contains standard base64 DER-encoded certs starting with leaf.
	x5cHeader := make([]string, len(chain))
	for i, cert := range chain {
		x5cHeader[i] = base64.StdEncoding.EncodeToString(cert.Raw)
	}

	now := c.now().UTC()
	aud := fmt.Sprintf("https://%s/1.0/ssh/sign#x5c/%s", c.caHost, provisioner)
	claims := stepSSHSignPayload{
		Issuer:    provisioner,
		Subject:   keyID,
		Audience:  aud,
		ExpiresAt: now.Add(5 * time.Minute).Unix(),
		NotBefore: now.Add(-1 * time.Minute).Unix(),
		IssuedAt:  now.Unix(),
		ID:        jti,
		Step: &stepSSHWrapper{
			SSH: &stepSSHOptions{
				CertType:   "host",
				KeyID:      keyID,
				Principals: principals,
			},
		},
	}

	ott, err := signCompactJWS(leafKey, map[string]any{"x5c": x5cHeader}, claims)
	if err != nil {
		return nil, fmt.Errorf("sign x5c OTT: %w", err)
	}

	reqBody := stepSSHSignRequest{
		PublicKey:  sshPub.Marshal(),
		OTT:        ott,
		CertType:   "host",
		KeyID:      keyID,
		Principals: principals,
	}
	return c.postSSHCert(ctx, "/1.0/ssh/sign", reqBody)
}

// RenewSSHWithPOP renews a currently valid SSH host certificate via step-ca's sshpop provisioner
// (POST /1.0/ssh/renew), signing the proof-of-possession token with the SSH host private key.
func (c *StepCAClient) RenewSSHWithPOP(
	ctx context.Context,
	currentCert *ssh.Certificate,
	hostKey crypto.Signer,
	provisioner string,
) (*ssh.Certificate, error) {
	if currentCert == nil {
		return nil, fmt.Errorf("current SSH certificate is nil")
	}
	jti, err := randomJTI()
	if err != nil {
		return nil, err
	}

	now := c.now().UTC()
	aud := fmt.Sprintf("https://%s/1.0/ssh/renew#sshpop/%s", c.caHost, provisioner)
	claims := stepSSHSignPayload{
		Issuer:    provisioner,
		Subject:   currentCert.KeyId,
		Audience:  aud,
		ExpiresAt: now.Add(5 * time.Minute).Unix(),
		NotBefore: now.Add(-1 * time.Minute).Unix(),
		IssuedAt:  now.Unix(),
		ID:        jti,
	}

	encodedCert := base64.StdEncoding.EncodeToString(currentCert.Marshal())
	ott, err := signCompactJWS(hostKey, map[string]any{"sshpop": encodedCert}, claims)
	if err != nil {
		return nil, fmt.Errorf("sign sshpop OTT: %w", err)
	}

	return c.postSSHCert(ctx, "/1.0/ssh/renew", stepSSHRenewRequest{OTT: ott})
}

func (c *StepCAClient) postSSHCert(ctx context.Context, path string, body any) (*ssh.Certificate, error) {
	rawReq, err := json.Marshal(body)
	if err != nil {
		return nil, fmt.Errorf("marshal %s request: %w", path, err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.caURL+path, bytes.NewReader(rawReq))
	if err != nil {
		return nil, fmt.Errorf("build %s request: %w", path, err)
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("POST %s: %w", path, err)
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, fmt.Errorf("read %s response: %w", path, err)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("POST %s returned HTTP %d: %s", path, resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}

	var parsed stepSSHResponse
	if err := json.Unmarshal(respBytes, &parsed); err != nil {
		return nil, fmt.Errorf("parse %s response JSON: %w", path, err)
	}
	if parsed.Certificate == "" {
		return nil, fmt.Errorf("POST %s returned empty crt", path)
	}

	wire, err := base64.StdEncoding.DecodeString(parsed.Certificate)
	if err != nil {
		return nil, fmt.Errorf("base64 decode SSH cert from %s: %w", path, err)
	}
	pub, err := ssh.ParsePublicKey(wire)
	if err != nil {
		return nil, fmt.Errorf("parse SSH cert wire format from %s: %w", path, err)
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok {
		return nil, fmt.Errorf("decoded SSH object from %s is %T, want *ssh.Certificate", path, pub)
	}
	return cert, nil
}
