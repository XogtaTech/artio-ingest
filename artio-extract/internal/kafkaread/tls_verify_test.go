package kafkaread

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TLS to a broker verifies the chain and the broker's name, always. These
// tests make a real handshake through the kafka-go dialer a run uses,
// against a listener whose certificate names only broker.internal.

// tlsBroker makes a CA and a TLS listener on 127.0.0.1 that
// presents a certificate for dnsName only, signed by that CA.
func tlsBroker(t *testing.T, dnsName string) (caFile, addr string) {
	t.Helper()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "artio-test-ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	ca, _ := x509.ParseCertificate(caDER)
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: dnsName},
		DNSNames:  []string{dnsName},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, ca, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caFile = filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(caFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0o600); err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				_ = c.(*tls.Conn).Handshake()
				time.Sleep(time.Second)
				c.Close()
			}()
		}
	}()
	return caFile, ln.Addr().String()
}

func dialWith(t *testing.T, props, addr string) error {
	t.Helper()
	s, err := LoadSecurity(writeProps(t, props))
	if err != nil {
		t.Fatalf("properties refused: %v", err)
	}
	d, err := s.Dialer()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := d.DialContext(ctx, "tcp", addr)
	if err == nil {
		c.Close()
	}
	return err
}

func TestBrokerHostnameIsVerified(t *testing.T) {
	ca, addr := tlsBroker(t, "broker.internal")
	base := "security.protocol=SSL\nssl.truststore.type=PEM\nssl.truststore.location=" + ca + "\n"

	// Reached at 127.0.0.1, which the certificate does not name: refused,
	// although the chain is good.
	err := dialWith(t, base, addr)
	if err == nil || !strings.Contains(err.Error(), "127.0.0.1") {
		t.Fatalf("a broker whose certificate does not name the address it was dialled at was accepted: %v", err)
	}
	if err := dialWith(t, base+"ssl.endpoint.identification.algorithm=https\n", addr); err == nil {
		t.Fatal("algorithm=https: a certificate for another name was accepted")
	}

	// The override names what the certificate carries, and is verified.
	if err := dialWith(t, base+"artio.ssl.server.name=broker.internal\n", addr); err != nil {
		t.Fatalf("artio.ssl.server.name=broker.internal: %v", err)
	}
	if err := dialWith(t, base+"artio.ssl.server.name=other.internal\n", addr); err == nil {
		t.Fatal("artio.ssl.server.name=other.internal: a certificate for broker.internal was accepted")
	}

	// The chain is verified too: another CA's certificate is refused even
	// under the right name.
	other, _ := tlsBroker(t, "broker.internal")
	if err := dialWith(t, "security.protocol=SSL\nssl.truststore.location="+other+"\nartio.ssl.server.name=broker.internal\n", addr); err == nil {
		t.Fatal("a certificate from a CA outside the truststore was accepted")
	}
}

func TestHostnameCheckCannotBeTurnedOff(t *testing.T) {
	for name, body := range map[string]string{
		"empty algorithm":   "security.protocol=SSL\nssl.endpoint.identification.algorithm=\n",
		"unknown algorithm": "security.protocol=SASL_SSL\nsasl.mechanism=PLAIN\nsasl.jaas.config=x required username=\"u\" password=\"p\";\nssl.endpoint.identification.algorithm=none\n",
		"empty server name": "security.protocol=SSL\nartio.ssl.server.name=\n",
	} {
		_, err := LoadSecurity(writeProps(t, body))
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if name != "empty server name" && !strings.Contains(err.Error(), "subjectAltName") {
			t.Errorf("%s: the refusal does not say what to do instead: %v", name, err)
		}
	}
	s, err := LoadSecurity(writeProps(t, "security.protocol=SSL\nssl.endpoint.identification.algorithm=HTTPS\n"))
	if err != nil {
		t.Fatalf("algorithm=HTTPS refused: %v", err)
	}
	if s.TLS.InsecureSkipVerify || s.TLS.VerifyConnection != nil {
		t.Fatal("a TLS configuration skips verification")
	}
}

