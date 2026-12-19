package kafkaread

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeProps(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "client.properties")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestNoPropertiesIsPlaintext(t *testing.T) {
	s, err := LoadSecurity("")
	if err != nil || s != nil {
		t.Fatalf("got %v, %v", s, err)
	}
	d, err := s.Dialer()
	if err != nil || d.TLS != nil || d.SASLMechanism != nil {
		t.Fatalf("a PLAINTEXT dialer carries TLS or SASL: %+v %v", d, err)
	}
}

// The file a CDP operator already has for Kafka's Java client, continuation
// line and all.
func TestAJavaClientPropertiesFileIsRead(t *testing.T) {
	p := writeProps(t, `# CDP client
security.protocol=SASL_PLAINTEXT
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required \
    username="etl" password="p\"w";
`)
	s, err := LoadSecurity(p)
	if err != nil {
		t.Fatal(err)
	}
	if s.Protocol != "SASL_PLAINTEXT" || s.Mechanism != "SCRAM-SHA-512" || s.Username != "etl" || s.password != `p"w` {
		t.Fatalf("parsed %+v (password %q)", s, s.password)
	}
	if strings.Contains(s.String(), `p"w`) {
		t.Errorf("String() shows the password: %s", s)
	}
	d, err := s.Dialer()
	if err != nil {
		t.Fatal(err)
	}
	if d.SASLMechanism == nil || d.SASLMechanism.Name() != "SCRAM-SHA-512" || d.TLS != nil {
		t.Errorf("dialer: %+v", d)
	}
}

func TestWhatCannotBeHonouredIsRefused(t *testing.T) {
	for name, body := range map[string]string{
		"kerberos":                    "security.protocol=SASL_SSL\nsasl.mechanism=GSSAPI\n",
		"default mechanism is GSSAPI": "security.protocol=SASL_PLAINTEXT\n",
		"jks":                         "security.protocol=SSL\nssl.truststore.type=JKS\nssl.truststore.location=/x.jks\n",
		"no password":                 "security.protocol=SASL_SSL\nsasl.mechanism=PLAIN\nsasl.jaas.config=x required username=\"u\";\n",
		"protocol":                    "security.protocol=SASL_TLS\n",
		"no CA file":                  "security.protocol=SSL\nssl.truststore.location=/nonexistent.pem\n",
	} {
		if _, err := LoadSecurity(writeProps(t, body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
