package cmd

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"time"
)

// caMetadata fills in a CA certificate's subject, issuer, dates, serial,
// fingerprint and key from its cert_pem: the install takes them as fields
// of their own rather than reading the PEM. Fields the file states stay.
func caMetadata(attrs map[string]any) error {
	text, ok := attrs["cert_pem"].(string)
	if !ok || text == "" {
		return usagef("a CA certificate needs cert_pem (--file-value cert_pem=ca.crt)")
	}
	block, _ := pem.Decode([]byte(text))
	if block == nil || block.Type != "CERTIFICATE" {
		return usagef("cert_pem holds no PEM certificate")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return usagef("cert_pem: %v", err)
	}
	sum := sha256.Sum256(cert.Raw)
	keyType, keySize := publicKey(cert)
	derived := map[string]any{
		"subject":            cert.Subject.String(),
		"issuer":             cert.Issuer.String(),
		"valid_from":         cert.NotBefore.UTC().Format(time.RFC3339),
		"valid_until":        cert.NotAfter.UTC().Format(time.RFC3339),
		"serial_number":      fmt.Sprintf("%X", cert.SerialNumber),
		"fingerprint_sha256": hex.EncodeToString(sum[:]),
		"key_type":           keyType,
		"key_size":           keySize,
	}
	for k, v := range derived {
		if _, set := attrs[k]; !set {
			attrs[k] = v
		}
	}
	return nil
}

func publicKey(cert *x509.Certificate) (string, int) {
	switch key := cert.PublicKey.(type) {
	case *rsa.PublicKey:
		return "RSA", key.N.BitLen()
	case *ecdsa.PublicKey:
		return "EC", key.Curve.Params().BitSize
	case ed25519.PublicKey:
		return "Ed25519", 256
	default:
		return cert.PublicKeyAlgorithm.String(), 0
	}
}
