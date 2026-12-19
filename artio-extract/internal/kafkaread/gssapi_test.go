package kafkaread

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jcmturner/gokrb5/v8/gssapi"
	"github.com/jcmturner/gokrb5/v8/iana/etypeID"
	"github.com/jcmturner/gokrb5/v8/iana/keyusage"
	"github.com/jcmturner/gokrb5/v8/keytab"
	"github.com/jcmturner/gokrb5/v8/types"
)

// The client.properties a CDP Kafka client has, as Cloudera documents it.
const cdpGSSAPI = `security.protocol=SASL_SSL
sasl.mechanism=GSSAPI
sasl.kerberos.service.name=kafka
sasl.jaas.config=com.sun.security.auth.module.Krb5LoginModule required \
    useKeyTab=true storeKey=true keyTab="/etc/security/keytabs/artio.keytab" \
    principal="artio@EXAMPLE.COM";
`

func TestCDPKerberosPropertiesAreRead(t *testing.T) {
	s, err := LoadSecurity(writeProps(t, cdpGSSAPI))
	if err != nil {
		t.Fatal(err)
	}
	if s.Mechanism != "GSSAPI" || s.kerberos.principal != "artio@EXAMPLE.COM" ||
		s.kerberos.keytab != "/etc/security/keytabs/artio.keytab" || s.kerberos.service != "kafka" {
		t.Fatalf("parsed %+v %+v", s, s.kerberos)
	}
	if got := s.String(); got != "SASL_SSL GSSAPI as artio@EXAMPLE.COM" {
		t.Fatalf("String() = %q", got)
	}
}

func TestKerberosSettingsThatCannotBeHonouredAreRefused(t *testing.T) {
	for name, c := range map[string]struct{ body, want string }{
		"ticket cache": {strings.Replace(cdpGSSAPI, "useKeyTab=true", "useTicketCache=true useKeyTab=true", 1), "useTicketCache=true"},
		"IBM module":   {strings.Replace(cdpGSSAPI, "com.sun.security.auth.module", "com.ibm.security.auth.module", 1), "com.ibm.security.auth.module.Krb5LoginModule"},
		"no service":   {strings.Replace(cdpGSSAPI, "sasl.kerberos.service.name=kafka\n", "", 1), "sasl.kerberos.service.name"},
		"no keytab":    {strings.Replace(cdpGSSAPI, "useKeyTab=true", "useKeyTab=false", 1), "useKeyTab=true"},
		"odd option":   {strings.Replace(cdpGSSAPI, "storeKey=true", "storeKey=true clearPass=true", 1), "clearPass"},
	} {
		_, err := LoadSecurity(writeProps(t, c.body))
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: got %v, want an error naming %q", name, err, c.want)
		}
	}
}

func TestAKeytabWithoutThePrincipalIsNamed(t *testing.T) {
	dir := t.TempDir()
	kt := keytab.New()
	if err := kt.AddEntry("someone-else", "EXAMPLE.COM", "pw", time.Now(), 1, etypeID.AES256_CTS_HMAC_SHA1_96); err != nil {
		t.Fatal(err)
	}
	b, _ := kt.Marshal()
	ktPath := filepath.Join(dir, "artio.keytab")
	krb5 := filepath.Join(dir, "krb5.conf")
	_ = os.WriteFile(ktPath, b, 0o600)
	_ = os.WriteFile(krb5, []byte("[libdefaults]\n default_realm = EXAMPLE.COM\n[realms]\n EXAMPLE.COM = {\n  kdc = 127.0.0.1:1\n }\n"), 0o600)
	t.Setenv("KRB5_CONFIG", krb5)
	s, err := LoadSecurity(writeProps(t, strings.Replace(cdpGSSAPI, "/etc/security/keytabs/artio.keytab", ktPath, 1)))
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.Dialer()
	if err == nil || !strings.Contains(err.Error(), "holds no key for artio@EXAMPLE.COM; it holds someone-else@EXAMPLE.COM") {
		t.Fatalf("got %v", err)
	}
}

// The broker's side of RFC 4752's last step: it offers "no security layer"
// in a wrap token under the session key, and the client answers with its
// choice in one of its own, which the broker must be able to verify.
func TestTheSecurityLayerExchange(t *testing.T) {
	key := types.EncryptionKey{KeyType: etypeID.AES256_CTS_HMAC_SHA1_96, KeyValue: make([]byte, 32)}
	for i := range key.KeyValue {
		key.KeyValue[i] = byte(i)
	}
	offer := &gssapi.WrapToken{Flags: 0x01, EC: 12, SndSeqNum: 7731, Payload: []byte{0x01, 0, 0x10, 0}}
	if err := offer.SetCheckSum(key, keyusage.GSSAPI_ACCEPTOR_SEAL); err != nil {
		t.Fatal(err)
	}
	challenge, err := offer.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	s := &gssapiSession{key: key, spn: "kafka/broker"}

	// While the broker is still establishing the context, the client waits.
	if done, resp, err := s.Next(context.Background(), nil); done || err != nil || len(resp) != 0 {
		t.Fatalf("empty challenge: %v %v %v", done, resp, err)
	}
	done, resp, err := s.Next(context.Background(), challenge)
	if done || err != nil {
		t.Fatalf("offer: done %v err %v", done, err)
	}
	var answer gssapi.WrapToken
	if err := answer.Unmarshal(resp, false); err != nil {
		t.Fatal(err)
	}
	if ok, err := answer.Verify(key, keyusage.GSSAPI_INITIATOR_SEAL); !ok {
		t.Fatalf("the broker could not verify the answer: %v", err)
	}
	if string(answer.Payload) != "\x01\x00\x00\x00" {
		t.Fatalf("chose %x", answer.Payload)
	}
	if done, _, err := s.Next(context.Background(), []byte{}); !done || err != nil {
		t.Fatalf("final: %v %v", done, err)
	}

	// A tampered offer is refused.
	challenge[len(challenge)-1] ^= 0xff
	if _, _, err := (&gssapiSession{key: key, spn: "kafka/broker"}).Next(context.Background(), challenge); err == nil {
		t.Fatal("a tampered offer was accepted")
	}
}

func TestLoginErrorsSayWhatToFix(t *testing.T) {
	for in, want := range map[string]string{
		"KRB Error: (24) KDC_ERR_PREAUTH_FAILED Pre-authentication information was invalid":                   "is not the principal's current key",
		"KRB Error: (31) KRB_AP_ERR_BAD_INTEGRITY Integrity check on decrypted field failed - PREAUTH_FAILED": "is not the principal's current key",
		"KRB Error: (6) KDC_ERR_C_PRINCIPAL_UNKNOWN Client not found in Kerberos database":                    "does not know the principal",
	} {
		if err := loginError("artio@EXAMPLE.COM", "/k/artio.keytab", errors.New(in)); !strings.Contains(err.Error(), want) {
			t.Errorf("%q -> %v", in, err)
		}
	}
}
