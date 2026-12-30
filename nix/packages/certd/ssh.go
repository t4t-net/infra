package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ed25519"
	"crypto/x509"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"slices"
	"time"

	"golang.org/x/crypto/ssh"
)

type SSHState struct {
	Cert        *ssh.Certificate
	ValidAfter  time.Time
	ValidBefore time.Time
	RenewAt     time.Time
}

type SSHCA interface {
	SignSSHWithX5C(ctx context.Context, chain []*x509.Certificate, leafKey crypto.Signer, sshPub ssh.PublicKey, provisioner, keyID string, principals []string) (*ssh.Certificate, error)
	RenewSSHWithPOP(ctx context.Context, currentCert *ssh.Certificate, hostKey crypto.Signer, provisioner string) (*ssh.Certificate, error)
}

type SSHManager struct {
	cfg       *SSHConfig
	ca        SSHCA
	hostCAPub ssh.PublicKey
	now       func() time.Time
	logger    *slog.Logger
}

func NewSSHManager(cfg *SSHConfig, ca SSHCA, now func() time.Time, logger *slog.Logger) (*SSHManager, error) {
	if now == nil {
		now = time.Now
	}
	if logger == nil {
		logger = slog.Default()
	}
	caBytes, err := os.ReadFile(cfg.HostCAPubPath)
	if err != nil {
		return nil, fmt.Errorf("read SSH host CA pubkey %q: %w", cfg.HostCAPubPath, err)
	}
	hostCAPub, _, _, _, err := ssh.ParseAuthorizedKey(caBytes)
	if err != nil {
		return nil, fmt.Errorf("parse SSH host CA pubkey %q: %w", cfg.HostCAPubPath, err)
	}
	return &SSHManager{
		cfg:       cfg,
		ca:        ca,
		hostCAPub: hostCAPub,
		now:       now,
		logger:    logger,
	}, nil
}

// CheckDisk inspects the on-disk SSH host certificate.
// validForPOP is true iff the cert is currently valid, signed by hostCAPub, and matches
// the current host key, keyID, and exact desired principals (so SSHPOP renewal is safe).
func (m *SSHManager) CheckDisk() (state *SSHState, validForPOP bool, needsRenew bool, reason string) {
	if !fileExists(m.cfg.CertPath) {
		return nil, false, true, "SSH host certificate missing"
	}
	hostPub, err := m.readHostPublicKey()
	if err != nil {
		return nil, false, true, fmt.Sprintf("read host pubkey: %v", err)
	}

	raw, err := os.ReadFile(m.cfg.CertPath)
	if err != nil {
		return nil, false, true, fmt.Sprintf("read SSH cert: %v", err)
	}
	pub, _, _, _, err := ssh.ParseAuthorizedKey(raw)
	if err != nil {
		return nil, false, true, fmt.Sprintf("parse SSH cert: %v", err)
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok {
		return nil, false, true, fmt.Sprintf("file %q is %T, not an SSH certificate", m.cfg.CertPath, pub)
	}

	st, err := m.validateCert(cert, hostPub)
	if err != nil {
		return nil, false, true, err.Error()
	}

	now := m.now()
	if !now.Before(st.RenewAt) {
		return st, true, true, fmt.Sprintf("within renewal window (expires %s, renew_at %s)", st.ValidBefore.Format(time.RFC3339), st.RenewAt.Format(time.RFC3339))
	}
	return st, true, false, ""
}

// Reconcile ensures a valid, up-to-date SSH host certificate is written to disk.
// When the existing cert is valid and matches config, it attempts SSHPOP renewal first
// and automatically falls back to X5C bootstrap (with optional SSHPOP duration upgrade)
// if SSHPOP fails or the cert is missing/expired/drifted.
func (m *SSHManager) Reconcile(ctx context.Context, x509State *X509State) (state *SSHState, changed bool, err error) {
	st, validForPOP, needsRenew, reason := m.CheckDisk()
	if !needsRenew {
		return st, false, nil
	}

	hostPub, err := m.readHostPublicKey()
	if err != nil {
		return st, false, err
	}
	hostKey, err := m.readHostPrivateKey()
	if err != nil {
		return st, false, err
	}

	var newCert *ssh.Certificate

	if validForPOP && st != nil {
		m.logger.Info("renewing SSH host certificate via sshpop", "reason", reason, "principals", m.cfg.Principals)
		renewed, renewErr := m.ca.RenewSSHWithPOP(ctx, st.Cert, hostKey, m.cfg.SSHPOPProvisioner)
		if renewErr == nil {
			newCert = renewed
		} else {
			m.logger.Warn("sshpop renewal failed, falling back to x5c bootstrap", "err", renewErr)
		}
	}

	if newCert == nil {
		if x509State == nil || len(x509State.Chain) == 0 || x509State.PrivateKey == nil {
			return st, false, errors.New("cannot bootstrap SSH host certificate via x5c: no valid machine x509 certificate available")
		}
		m.logger.Info("bootstrapping SSH host certificate via x5c", "reason", reason, "principals", m.cfg.Principals)
		signed, signErr := m.ca.SignSSHWithX5C(
			ctx,
			x509State.Chain,
			x509State.PrivateKey,
			hostPub,
			m.cfg.X5CProvisioner,
			m.cfg.KeyID,
			m.cfg.Principals,
		)
		if signErr != nil {
			return st, false, fmt.Errorf("x5c SSH sign: %w", signErr)
		}
		newCert = signed

		// If x5c issued a short-lived bootstrap cert (<24h), immediately upgrade it via SSHPOP
		// to get a full-duration host cert. Keep the x5c cert if SSHPOP fails so we never regress.
		x5cDur := time.Unix(int64(newCert.ValidBefore), 0).Sub(time.Unix(int64(newCert.ValidAfter), 0))
		if x5cDur < 24*time.Hour {
			upgraded, upErr := m.ca.RenewSSHWithPOP(ctx, newCert, hostKey, m.cfg.SSHPOPProvisioner)
			if upErr != nil {
				m.logger.Warn("post-x5c sshpop duration upgrade failed, keeping x5c cert", "err", upErr)
			} else if upgraded.ValidBefore > newCert.ValidBefore {
				newCert = upgraded
			}
		}
	}

	newState, err := m.validateCert(newCert, hostPub)
	if err != nil {
		return st, false, fmt.Errorf("newly obtained SSH host certificate failed validation: %w", err)
	}

	line := ssh.MarshalAuthorizedKey(newCert)
	if err := atomicWriteFile(m.cfg.CertPath, line, 0o644, -1); err != nil {
		return st, false, fmt.Errorf("write SSH host certificate %q: %w", m.cfg.CertPath, err)
	}

	m.logger.Info("installed SSH host certificate",
		"key_id", newCert.KeyId,
		"principals", newCert.ValidPrincipals,
		"valid_before", newState.ValidBefore.Format(time.RFC3339),
	)
	return newState, true, nil
}

func (m *SSHManager) validateCert(cert *ssh.Certificate, hostPub ssh.PublicKey) (*SSHState, error) {
	if cert.CertType != ssh.HostCert {
		return nil, fmt.Errorf("SSH cert type is %d, want HostCert (%d)", cert.CertType, ssh.HostCert)
	}
	if !bytes.Equal(cert.Key.Marshal(), hostPub.Marshal()) {
		return nil, errors.New("SSH cert public key does not match host public key")
	}
	if cert.KeyId != m.cfg.KeyID {
		return nil, fmt.Errorf("SSH cert key ID mismatch: got %q, want %q", cert.KeyId, m.cfg.KeyID)
	}
	gotPrincipals := normalizeStringSet(cert.ValidPrincipals, false)
	wantPrincipals := normalizeStringSet(m.cfg.Principals, false)
	if !slices.Equal(gotPrincipals, wantPrincipals) {
		return nil, fmt.Errorf("SSH cert principals mismatch: got %v, want %v", gotPrincipals, wantPrincipals)
	}

	checker := &ssh.CertChecker{
		IsHostAuthority: func(auth ssh.PublicKey, _ string) bool {
			return bytes.Equal(auth.Marshal(), m.hostCAPub.Marshal())
		},
		Clock: m.now,
	}
	if err := checker.CheckCert(m.cfg.Principals[0], cert); err != nil {
		return nil, fmt.Errorf("verify SSH cert against host CA: %w", err)
	}
	if cert.SignatureKey == nil || !bytes.Equal(cert.SignatureKey.Marshal(), m.hostCAPub.Marshal()) {
		return nil, errors.New("SSH cert not signed by configured host CA")
	}

	validAfter := time.Unix(int64(cert.ValidAfter), 0).UTC()
	validBefore := time.Unix(int64(cert.ValidBefore), 0).UTC()
	lifetime := validBefore.Sub(validAfter)
	renewBefore := time.Duration(float64(lifetime) * m.cfg.RenewBeforeFrac)
	renewAt := validBefore.Add(-renewBefore)

	return &SSHState{
		Cert:        cert,
		ValidAfter:  validAfter,
		ValidBefore: validBefore,
		RenewAt:     renewAt,
	}, nil
}

func (m *SSHManager) readHostPublicKey() (ssh.PublicKey, error) {
	raw, err := os.ReadFile(m.cfg.HostPubKeyPath)
	if err != nil {
		return nil, fmt.Errorf("read SSH host pubkey %q: %w", m.cfg.HostPubKeyPath, err)
	}
	pub, _, _, _, err := ssh.ParseAuthorizedKey(raw)
	if err != nil {
		return nil, fmt.Errorf("parse SSH host pubkey %q: %w", m.cfg.HostPubKeyPath, err)
	}
	return pub, nil
}

func (m *SSHManager) readHostPrivateKey() (crypto.Signer, error) {
	raw, err := os.ReadFile(m.cfg.HostKeyPath)
	if err != nil {
		return nil, fmt.Errorf("read SSH host private key %q: %w", m.cfg.HostKeyPath, err)
	}
	k, err := ssh.ParseRawPrivateKey(raw)
	if err != nil {
		return nil, fmt.Errorf("parse SSH host private key %q: %w", m.cfg.HostKeyPath, err)
	}
	// ssh.ParseRawPrivateKey returns *ed25519.PrivateKey (pointer), whereas crypto/ed25519
	// implements crypto.Signer on value ed25519.PrivateKey.
	if edPtr, ok := k.(*ed25519.PrivateKey); ok {
		return *edPtr, nil
	}
	signer, ok := k.(crypto.Signer)
	if !ok {
		return nil, fmt.Errorf("SSH host private key %T is not a crypto.Signer", k)
	}
	return signer, nil
}
