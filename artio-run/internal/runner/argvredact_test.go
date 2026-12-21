package runner

import (
	"strings"
	"testing"
)

// A secret URI query option in the connector options never reaches run.json;
// everything else in argv is recorded as it was.
func TestRedactArgvHidesSecretURIOptions(t *testing.T) {
	argv := []string{"/bin/artio-extract", "connect", "-kind", "mongodb",
		"-options", `{"uri":"mongodb://db.example:27017/?tls=true&tlsCertificateKeyFile=/etc/k.pem&tlsCertificateKeyFilePassword=k3y-s3cret;authSource=admin","database":"crm"}`,
		"-location", "crm.customers"}
	got := redactArgv(argv)
	joined := strings.Join(got, " ")
	if strings.Contains(joined, "k3y-s3cret") {
		t.Fatalf("argv keeps the key password: %s", joined)
	}
	for _, want := range []string{"tlsCertificateKeyFilePassword=REDACTED", "tlsCertificateKeyFile=/etc/k.pem", "authSource=admin", "crm.customers", `"database":"crm"`} {
		if !strings.Contains(joined, want) {
			t.Fatalf("argv lost %q: %s", want, joined)
		}
	}
	if !strings.Contains(argv[5], "k3y-s3cret") {
		t.Fatal("the step's own argv was changed")
	}

	plain := []string{"connect", "-options", `{"uri":"mongodb://db.example:27017/?tls=true"}`}
	if r := redactArgv(plain); r[2] != plain[2] {
		t.Fatalf("a URI with no secret changed: %s", r[2])
	}
}
