package kafkaread

import (
	"bufio"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/segmentio/kafka-go"
	"github.com/segmentio/kafka-go/sasl"
	"github.com/segmentio/kafka-go/sasl/plain"
	"github.com/segmentio/kafka-go/sasl/scram"
)

// How a secured cluster is reached.
//
// A Kafka cluster in a bank is rarely PLAINTEXT. Cloudera CDP's own Kafka
// (3.4.1 in Cloudera Base 7.3.1 SP3) is secured with TLS and SASL, and the client
// configuration an operator already has for it is a Java client.properties
// file. So that file is what this reads, with the same keys and meanings, and
// the password stays where the operator already keeps it — in a file, never
// on a command line:
//
//	security.protocol   PLAINTEXT | SSL | SASL_PLAINTEXT | SASL_SSL
//	sasl.mechanism      GSSAPI | PLAIN | SCRAM-SHA-256 | SCRAM-SHA-512
//	sasl.jaas.config    ...ScramLoginModule required username="u" password="p";
//	                    or, for GSSAPI, ...Krb5LoginModule required useKeyTab=true
//	                    keyTab="/path/artio.keytab" principal="artio@REALM";
//	sasl.kerberos.service.name   the brokers' principal name (GSSAPI; kafka on CDP)
//	ssl.truststore.location   a PEM file of CA certificates
//	ssl.keystore.location     a PEM file with the client certificate and key
//	                          (or ssl.keystore.certificate.location and
//	                          ssl.keystore.key.location, both PEM)
//	ssl.endpoint.identification.algorithm   https (the default); empty is refused
//	artio.ssl.server.name     the name to verify every broker's certificate
//	                          against, instead of the host each is dialled at
//
// TLS to a broker always verifies both the certificate chain and the broker's
// name; there is no setting that skips either. Kafka's way of skipping the
// name, ssl.endpoint.identification.algorithm set empty, is refused with what
// to do instead: put the name or IP address the brokers are reached at in
// their certificates' subjectAltName, or name the one the certificates carry
// in artio.ssl.server.name, which is still verified.
//
// Java's JKS and PKCS12 stores are refused by name, with the PEM conversion
// to make: Kafka itself has read PEM stores since 2.7, so the same file then
// serves both clients. GSSAPI (Kerberos) is described in gssapi.go.
// OAUTHBEARER is refused by name, rather than connecting unauthenticated.

// Security is a parsed client.properties.
type Security struct {
	Protocol  string
	Mechanism string
	Username  string
	password  string
	TLS       *tls.Config

	kerberos *kerberosLogin
}

// String says what a run connected with, never the password.
func (s *Security) String() string {
	if s == nil {
		return "PLAINTEXT"
	}
	if s.Mechanism != "" {
		return fmt.Sprintf("%s %s as %s", s.Protocol, s.Mechanism, s.Username)
	}
	return s.Protocol
}

// Dialer is the kafka-go dialer for these settings. A nil Security is the
// default dialer: PLAINTEXT, as before.
func (s *Security) Dialer() (*kafka.Dialer, error) {
	d := &kafka.Dialer{Timeout: 10 * time.Second, DualStack: true}
	if s == nil {
		return d, nil
	}
	d.TLS = s.TLS
	if s.Mechanism == "" {
		return d, nil
	}
	var mech sasl.Mechanism
	switch s.Mechanism {
	case "GSSAPI":
		krb, err := s.kerberos.login()
		if err != nil {
			return nil, err
		}
		mech = gssapiMechanism{client: krb, service: s.kerberos.service}
	case "PLAIN":
		mech = plain.Mechanism{Username: s.Username, Password: s.password}
	case "SCRAM-SHA-256", "SCRAM-SHA-512":
		algo := scram.SHA256
		if s.Mechanism == "SCRAM-SHA-512" {
			algo = scram.SHA512
		}
		m, err := scram.Mechanism(algo, s.Username, s.password)
		if err != nil {
			return nil, fmt.Errorf("kafka: %s: %w", s.Mechanism, err)
		}
		mech = m
	}
	d.SASLMechanism = mech
	return d, nil
}

var jaasOption = regexp.MustCompile(`(\w+)\s*=\s*"((?:[^"\\]|\\.)*)"`)

// LoadSecurity reads a client.properties file. An empty path is PLAINTEXT.
func LoadSecurity(path string) (*Security, error) {
	if path == "" {
		return nil, nil
	}
	props, err := readProperties(path)
	if err != nil {
		return nil, fmt.Errorf("kafka properties %s: %w", path, err)
	}
	return securityFrom(props, path)
}

func securityFrom(props map[string]string, path string) (*Security, error) {
	s := &Security{Protocol: strings.ToUpper(props["security.protocol"])}
	if s.Protocol == "" {
		s.Protocol = "PLAINTEXT"
	}
	var useTLS, useSASL bool
	switch s.Protocol {
	case "PLAINTEXT":
	case "SSL":
		useTLS = true
	case "SASL_PLAINTEXT":
		useSASL = true
	case "SASL_SSL":
		useTLS, useSASL = true, true
	default:
		return nil, fmt.Errorf("kafka properties %s: security.protocol %q: want PLAINTEXT, SSL, SASL_PLAINTEXT or SASL_SSL", path, s.Protocol)
	}

	if useSASL {
		s.Mechanism = strings.ToUpper(props["sasl.mechanism"])
		if s.Mechanism == "" {
			s.Mechanism = "GSSAPI" // Kafka's own default
		}
		switch s.Mechanism {
		case "PLAIN", "SCRAM-SHA-256", "SCRAM-SHA-512":
		case "GSSAPI":
			krb, err := kerberosFrom(props, path)
			if err != nil {
				return nil, err
			}
			s.kerberos, s.Username = krb, krb.principal
		default:
			return nil, fmt.Errorf("kafka properties %s: sasl.mechanism %s is not supported; "+
				"use GSSAPI, PLAIN, SCRAM-SHA-256 or SCRAM-SHA-512", path, s.Mechanism)
		}
	}
	if useSASL && s.Mechanism != "GSSAPI" {
		for _, m := range jaasOption.FindAllStringSubmatch(props["sasl.jaas.config"], -1) {
			v := strings.ReplaceAll(strings.ReplaceAll(m[2], `\"`, `"`), `\\`, `\`)
			switch m[1] {
			case "username":
				s.Username = v
			case "password":
				s.password = v
			}
		}
		if s.Username == "" || s.password == "" {
			return nil, fmt.Errorf("kafka properties %s: sasl.jaas.config needs username=\"...\" and password=\"...\"", path)
		}
	}

	if useTLS {
		cfg, err := tlsFrom(props, path)
		if err != nil {
			return nil, err
		}
		s.TLS = cfg
	}
	return s, nil
}

func tlsFrom(props map[string]string, path string) (*tls.Config, error) {
	cfg := &tls.Config{MinVersion: tls.VersionTLS12}
	for _, key := range []string{"ssl.truststore.type", "ssl.keystore.type"} {
		if t := strings.ToUpper(props[key]); t != "" && t != "PEM" {
			return nil, fmt.Errorf("kafka properties %s: %s %s is not readable here; convert the store to PEM "+
				"(keytool -exportcert -rfc, or openssl pkcs12 -nodes) and set %s=PEM, which Kafka's Java client also reads",
				path, key, t, key)
		}
	}
	if ca := props["ssl.truststore.location"]; ca != "" {
		pem, err := os.ReadFile(ca) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
		if err != nil {
			return nil, fmt.Errorf("kafka properties %s: ssl.truststore.location: %w", path, err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("kafka properties %s: ssl.truststore.location %s holds no PEM certificate", path, ca)
		}
		cfg.RootCAs = pool
	}
	certFile, keyFile := props["ssl.keystore.certificate.location"], props["ssl.keystore.key.location"]
	if ks := props["ssl.keystore.location"]; ks != "" && certFile == "" {
		certFile, keyFile = ks, ks
	}
	if certFile != "" {
		if keyFile == "" {
			keyFile = certFile
		}
		cert, err := tls.LoadX509KeyPair(certFile, keyFile)
		if err != nil {
			return nil, fmt.Errorf("kafka properties %s: client certificate: %w", path, err)
		}
		cfg.Certificates = []tls.Certificate{cert}
	}
	// Kafka's own switch for hostname verification. Only https, which
	// verifies the name, is accepted.
	if v, set := props["ssl.endpoint.identification.algorithm"]; set && !strings.EqualFold(v, "https") {
		return nil, fmt.Errorf("kafka properties %s: ssl.endpoint.identification.algorithm=%q would skip the broker hostname check, "+
			"and Artio always verifies it; remove the setting and put the name or IP address the brokers are reached at in their "+
			"certificates' subjectAltName, or set artio.ssl.server.name to the name the certificates carry", path, v)
	}
	if name, set := props["artio.ssl.server.name"]; set {
		if name == "" {
			return nil, fmt.Errorf("kafka properties %s: artio.ssl.server.name is empty; name the host the brokers' certificates carry, or remove it", path)
		}
		cfg.ServerName = name
	}
	return cfg, nil
}

// readProperties reads a Java properties file: key=value or key: value per
// line, # and ! comments, a trailing backslash continuing a line.
func readProperties(path string) (map[string]string, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	defer f.Close()
	props := map[string]string{}
	sc := bufio.NewScanner(f)
	var pending string
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if pending == "" && (line == "" || line[0] == '#' || line[0] == '!') {
			continue
		}
		if strings.HasSuffix(line, `\`) {
			pending += strings.TrimSuffix(line, `\`)
			continue
		}
		line, pending = pending+line, ""
		i := strings.IndexAny(line, "=:")
		if i < 0 {
			props[line] = ""
			continue
		}
		props[strings.TrimSpace(line[:i])] = strings.TrimSpace(line[i+1:])
	}
	return props, sc.Err()
}
