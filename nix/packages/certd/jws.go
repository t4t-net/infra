package main

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
)

func randomJTI() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate jti: %w", err)
	}
	return hex.EncodeToString(b[:]), nil
}

// signCompactJWS produces an RFC 7515 compact JWS token using the given signer,
// extra protected header fields (e.g. "x5c" or "sshpop"), and JSON payload.
func signCompactJWS(signer crypto.Signer, extraHeaders map[string]any, payload any) (string, error) {
	alg, hashAlg, ecSize, err := jwsAlgorithmFor(signer)
	if err != nil {
		return "", err
	}

	header := make(map[string]any, len(extraHeaders)+2)
	for k, v := range extraHeaders {
		header[k] = v
	}
	header["alg"] = alg
	header["typ"] = "JWT"

	headerJSON, err := json.Marshal(header)
	if err != nil {
		return "", fmt.Errorf("marshal jws header: %w", err)
	}
	payloadJSON, err := json.Marshal(payload)
	if err != nil {
		return "", fmt.Errorf("marshal jws payload: %w", err)
	}

	encHeader := base64.RawURLEncoding.EncodeToString(headerJSON)
	encPayload := base64.RawURLEncoding.EncodeToString(payloadJSON)
	signingInput := encHeader + "." + encPayload

	var sig []byte
	switch k := signer.(type) {
	case *ecdsa.PrivateKey:
		h := hashAlg.New()
		h.Write([]byte(signingInput))
		r, s, err := ecdsa.Sign(rand.Reader, k, h.Sum(nil))
		if err != nil {
			return "", fmt.Errorf("ecdsa sign jws: %w", err)
		}
		sig = encodeECDSAJWS(r, s, ecSize)
	case ed25519.PrivateKey:
		sig = ed25519.Sign(k, []byte(signingInput))
	case *ed25519.PrivateKey:
		sig = ed25519.Sign(*k, []byte(signingInput))
	case *rsa.PrivateKey:
		h := hashAlg.New()
		h.Write([]byte(signingInput))
		sig, err = rsa.SignPKCS1v15(rand.Reader, k, hashAlg, h.Sum(nil))
		if err != nil {
			return "", fmt.Errorf("rsa sign jws: %w", err)
		}
	default:
		return "", fmt.Errorf("unsupported JWS signer type %T", signer)
	}

	encSig := base64.RawURLEncoding.EncodeToString(sig)
	return signingInput + "." + encSig, nil
}

func jwsAlgorithmFor(signer crypto.Signer) (alg string, hashAlg crypto.Hash, ecSize int, err error) {
	switch k := signer.(type) {
	case *ecdsa.PrivateKey:
		if k == nil || k.Curve == nil {
			return "", 0, 0, fmt.Errorf("ECDSA private key or curve is nil")
		}
		switch k.Curve {
		case elliptic.P256():
			return "ES256", crypto.SHA256, 32, nil
		case elliptic.P384():
			return "ES384", crypto.SHA384, 48, nil
		case elliptic.P521():
			return "ES512", crypto.SHA512, 66, nil
		default:
			return "", 0, 0, fmt.Errorf("unsupported ECDSA curve %s", k.Curve.Params().Name)
		}
	case ed25519.PrivateKey:
		if len(k) != ed25519.PrivateKeySize {
			return "", 0, 0, fmt.Errorf("invalid Ed25519 private key length %d", len(k))
		}
		return "EdDSA", 0, 0, nil
	case *ed25519.PrivateKey:
		if k == nil || len(*k) != ed25519.PrivateKeySize {
			return "", 0, 0, fmt.Errorf("invalid *Ed25519 private key")
		}
		return "EdDSA", 0, 0, nil
	case *rsa.PrivateKey:
		if k == nil {
			return "", 0, 0, fmt.Errorf("RSA private key is nil")
		}
		return "RS256", crypto.SHA256, 0, nil
	default:
		return "", 0, 0, fmt.Errorf("unsupported signer type %T", signer)
	}
}

func encodeECDSAJWS(r, s *big.Int, keyBytes int) []byte {
	out := make([]byte, keyBytes*2)
	r.FillBytes(out[:keyBytes])
	s.FillBytes(out[keyBytes:])
	return out
}
