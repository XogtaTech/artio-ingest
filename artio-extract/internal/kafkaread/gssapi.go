package kafkaread

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"

	krbclient "github.com/jcmturner/gokrb5/v8/client"
	krbconfig "github.com/jcmturner/gokrb5/v8/config"
	"github.com/jcmturner/gokrb5/v8/gssapi"
	"github.com/jcmturner/gokrb5/v8/iana/keyusage"
	"github.com/jcmturner/gokrb5/v8/keytab"
	"github.com/jcmturner/gokrb5/v8/spnego"
	"github.com/jcmturner/gokrb5/v8/types"
	"github.com/segmentio/kafka-go/sasl"
)

// Kerberos (SASL GSSAPI), the mechanism a CDP Kafka listener runs.
//
// The client.properties a CDP client already has names everything:
//
//	security.protocol=SASL_SSL
//	sasl.mechanism=GSSAPI
//	sasl.kerberos.service.name=kafka
//	sasl.jaas.config=com.sun.security.auth.module.Krb5LoginModule required \
//	    useKeyTab=true storeKey=true keyTab="/etc/security/keytabs/artio.keytab" \
//	    principal="artio@EXAMPLE.COM";
//
// The realm's krb5.conf is $KRB5_CONFIG, else /etc/krb5.conf, the file a Java
// client reads too unless told otherwise. The login is pure Go (gokrb5): no
// libkrb5 and no kinit. Only a keytab login is offered; a ticket cache
// (useTicketCache=true) is refused by name.
//
// Kafka's GSSAPI negotiates authentication only: the SASL security layer is
// "none", and the connection's confidentiality is TLS's (SASL_SSL).

// kerberosLogin is the parsed Krb5LoginModule configuration.
type kerberosLogin struct {
	principal, keytab, service, krb5conf string
}

// knownJAASOptions are the Krb5LoginModule options read or knowingly ignored.
var knownJAASOptions = map[string]bool{
	"useKeyTab": true, "keyTab": true, "principal": true, "storeKey": true,
	"doNotPrompt": true, "debug": true, "useTicketCache": true, "renewTGT": true,
	"refreshKrb5Config": true, "isInitiator": true,
}

// jaasKV matches key=value and key="value" in a JAAS entry.
var jaasKV = regexp.MustCompile(`(\w+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s;"]+))`)

func kerberosFrom(props map[string]string, path string) (*kerberosLogin, error) {
	jaas := strings.TrimSpace(props["sasl.jaas.config"])
	if jaas == "" {
		return nil, fmt.Errorf("kafka properties %s: GSSAPI needs sasl.jaas.config naming the Krb5LoginModule, its keyTab and principal", path)
	}
	module := strings.Fields(jaas)[0]
	if module != "com.sun.security.auth.module.Krb5LoginModule" {
		return nil, fmt.Errorf("kafka properties %s: sasl.jaas.config login module %s is not supported for GSSAPI; use com.sun.security.auth.module.Krb5LoginModule", path, module)
	}
	opts := map[string]string{}
	for _, m := range jaasKV.FindAllStringSubmatch(jaas, -1) {
		v := m[3]
		if m[2] != "" || m[3] == "" {
			v = strings.ReplaceAll(strings.ReplaceAll(m[2], `\"`, `"`), `\\`, `\`)
		}
		opts[m[1]] = v
	}
	var unknown []string
	for k := range opts {
		if !knownJAASOptions[k] {
			unknown = append(unknown, k)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return nil, fmt.Errorf("kafka properties %s: sasl.jaas.config option %s is not supported", path, strings.Join(unknown, ", "))
	}
	if strings.EqualFold(opts["useTicketCache"], "true") {
		return nil, fmt.Errorf("kafka properties %s: sasl.jaas.config useTicketCache=true is not supported; log in from a keytab (useKeyTab=true keyTab=\"...\")", path)
	}
	if !strings.EqualFold(opts["useKeyTab"], "true") || opts["keyTab"] == "" || opts["principal"] == "" {
		return nil, fmt.Errorf("kafka properties %s: sasl.jaas.config needs useKeyTab=true, keyTab=\"...\" and principal=\"...\"", path)
	}
	service := strings.TrimSpace(props["sasl.kerberos.service.name"])
	if service == "" {
		return nil, fmt.Errorf("kafka properties %s: GSSAPI needs sasl.kerberos.service.name, the brokers' principal name (kafka on CDP)", path)
	}
	krb5 := os.Getenv("KRB5_CONFIG")
	if krb5 == "" {
		krb5 = "/etc/krb5.conf"
	}

	return &kerberosLogin{principal: opts["principal"], keytab: opts["keyTab"], service: service, krb5conf: krb5}, nil
}

// login logs in from the keytab, with a message that says what to fix.
func (k *kerberosLogin) login() (*krbclient.Client, error) {
	cfg, err := krbconfig.Load(k.krb5conf)
	if err != nil {
		return nil, fmt.Errorf("KERBEROS_LOGIN: krb5.conf %s: %w (set KRB5_CONFIG)", k.krb5conf, err)
	}
	kt, err := keytab.Load(k.keytab)
	if err != nil {
		return nil, fmt.Errorf("KERBEROS_LOGIN: keytab %s: %w", k.keytab, err)
	}
	user, realm := k.principal, cfg.LibDefaults.DefaultRealm
	if i := strings.LastIndexByte(user, '@'); i >= 0 {
		user, realm = user[:i], user[i+1:]
	}
	if realm == "" {
		return nil, fmt.Errorf("KERBEROS_LOGIN: principal %s names no realm and %s sets no default_realm", k.principal, k.krb5conf)
	}
	held := map[string]bool{}
	for _, e := range kt.Entries {
		held[strings.Join(e.Principal.Components, "/")+"@"+e.Principal.Realm] = true
	}
	if !held[user+"@"+realm] {
		names := make([]string, 0, len(held))
		for p := range held {
			names = append(names, p)
		}
		sort.Strings(names)
		return nil, fmt.Errorf("KERBEROS_LOGIN: keytab %s holds no key for %s@%s; it holds %s", k.keytab, user, realm, strings.Join(names, ", "))
	}
	c := krbclient.NewWithKeytab(user, realm, kt, cfg, krbclient.DisablePAFXFAST(true))
	if err := c.Login(); err != nil {
		return nil, loginError(user+"@"+realm, k.keytab, err)
	}

	return c, nil
}

func loginError(principal, keytabPath string, err error) error {
	msg := err.Error()
	switch {
	case strings.Contains(msg, "KDC_ERR_PREAUTH_FAILED"), strings.Contains(msg, "KRB_AP_ERR_BAD_INTEGRITY"):
		// MIT and Active Directory say PREAUTH_FAILED; some KDCs say the
		// pre-authentication's integrity check failed, which is the same.
		code := "KDC_ERR_PREAUTH_FAILED"
		if strings.Contains(msg, "KRB_AP_ERR_BAD_INTEGRITY") {
			code = "KRB_AP_ERR_BAD_INTEGRITY"
		}
		return fmt.Errorf("KERBEROS_LOGIN: the KDC refused %s: the key in keytab %s is not the principal's current key "+
			"(a wrong or stale keytab; export it again) [%s]", principal, keytabPath, code)
	case strings.Contains(msg, "KDC_ERR_C_PRINCIPAL_UNKNOWN"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC does not know the principal %s (check principal= in sasl.jaas.config) [KDC_ERR_C_PRINCIPAL_UNKNOWN]", principal)
	case strings.Contains(msg, "KDC_ERR_CLIENT_REVOKED"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC refused %s: the principal is locked or disabled [KDC_ERR_CLIENT_REVOKED]", principal)
	}

	return fmt.Errorf("KERBEROS_LOGIN: logging in as %s with keytab %s: %w", principal, keytabPath, err)
}

// gssapiMechanism is SASL GSSAPI (RFC 4752) for kafka-go, on a logged-in
// gokrb5 client.
type gssapiMechanism struct {
	client  *krbclient.Client
	service string
}

func (m gssapiMechanism) Name() string { return "GSSAPI" }

func (m gssapiMechanism) Start(ctx context.Context) (sasl.StateMachine, []byte, error) {
	md := sasl.MetadataFromContext(ctx)
	if md == nil || md.Host == "" {
		return nil, nil, errors.New("kafka GSSAPI: the broker's host is not known, so its service principal cannot be named")
	}
	spn := m.service + "/" + md.Host
	tkt, key, err := m.client.GetServiceTicket(spn)
	if err != nil {
		return nil, nil, fmt.Errorf("kafka GSSAPI: no service ticket for %s (is %s the broker's principal in the KDC?): %w", spn, spn, err)
	}
	token, err := spnego.NewKRB5TokenAPREQ(m.client, tkt, key,
		[]int{gssapi.ContextFlagInteg, gssapi.ContextFlagConf}, []int{})
	if err != nil {
		return nil, nil, fmt.Errorf("kafka GSSAPI: %w", err)
	}
	ir, err := token.Marshal()
	if err != nil {
		return nil, nil, fmt.Errorf("kafka GSSAPI: %w", err)
	}

	return &gssapiSession{key: key, spn: spn}, ir, nil
}

// gssapiSession is one connection's negotiation: the AP-REQ has gone in the
// initial response; the broker answers with a wrap token offering security
// layers, the client chooses "none" in a wrap token of its own, and the
// broker's empty reply ends it.
type gssapiSession struct {
	key  types.EncryptionKey
	spn  string
	sent bool
}

func (s *gssapiSession) Next(_ context.Context, challenge []byte) (bool, []byte, error) {
	if s.sent {
		return true, nil, nil
	}
	// An empty challenge, or an AP-REP (a GSS initial-context token, 0x60):
	// the context is still being established on the broker's side.
	if len(challenge) == 0 || challenge[0] == 0x60 {
		return false, []byte{}, nil
	}
	var offer gssapi.WrapToken
	if err := offer.Unmarshal(challenge, true); err != nil {
		return false, nil, fmt.Errorf("kafka GSSAPI: %s sent an unreadable security-layer offer: %w", s.spn, err)
	}
	if ok, err := offer.Verify(s.key, keyusage.GSSAPI_ACCEPTOR_SEAL); !ok {
		return false, nil, fmt.Errorf("kafka GSSAPI: the security-layer offer from %s does not verify: %v", s.spn, err)
	}
	if len(offer.Payload) != 4 || offer.Payload[0]&0x01 == 0 {
		return false, nil, fmt.Errorf("kafka GSSAPI: %s does not offer the no-security-layer option Kafka uses", s.spn)
	}
	// Layer 1 (none) and a maximum message size of 0, as RFC 4752 asks
	// when no layer is chosen.
	reply, err := gssapi.NewInitiatorWrapToken([]byte{0x01, 0, 0, 0}, s.key)
	if err != nil {
		return false, nil, fmt.Errorf("kafka GSSAPI: %w", err)
	}
	out, err := reply.Marshal()
	if err != nil {
		return false, nil, fmt.Errorf("kafka GSSAPI: %w", err)
	}
	s.sent = true

	return false, bytes.Clone(out), nil
}
