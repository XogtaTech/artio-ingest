package tokclient

import (
	"os"
	"testing"
)

// The tests here talk to httptest servers on plain http to 127.0.0.1, the
// development exception New allows only with ARTIO_ALLOW_LOOPBACK_HTTP=1.
// endpoint_rule_test.go unsets it where the refusal is what is tested.
func TestMain(m *testing.M) {
	if err := os.Setenv(AllowLoopbackHTTPEnv, "1"); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}
