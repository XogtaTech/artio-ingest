// Licensed to the Apache Software Foundation (ASF) under one
// or more contributor license agreements.  See the NOTICE file
// distributed with this work for additional information
// regarding copyright ownership.  The ASF licenses this file
// to you under the Apache License, Version 2.0 (the
// "License"); you may not use this file except in compliance
// with the License.  You may obtain a copy of the License at
//
//   http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

// Package hadoopsec reads the Hadoop client configuration and the Kerberos
// credentials that the Hive catalog and the HDFS FileIO share.
//
// ARTIO PATCH: this package does not exist upstream.
//
// A cluster administrator hands a client three things: the client
// configuration directory (core-site.xml, hdfs-site.xml, hive-site.xml, as a
// gateway host has in /etc/hive/conf), a principal and its keytab, and the
// realm's krb5.conf. Those are the catalog properties this reads:
//
//	hadoop.conf-dir      the directory holding the three XML files
//	kerberos.principal   artio@EXAMPLE.COM (the realm may be left to krb5.conf)
//	kerberos.keytab      the keytab holding that principal's keys
//	kerberos.krb5-conf   krb5.conf; else $KRB5_CONFIG, else /etc/krb5.conf
//
// Of the XML files only the settings below are read. A catalog property with
// the same name overrides the file, so a deployment without the files can
// name them directly:
//
//	fs.defaultFS, hadoop.security.authentication, hadoop.rpc.protection
//	dfs.nameservices, dfs.ha.namenodes.*, dfs.namenode.rpc-address*,
//	dfs.namenode.kerberos.principal, dfs.data.transfer.protection,
//	dfs.encrypt.data.transfer, dfs.client.use.datanode.hostname,
//	dfs.client.socket-timeout
//	hive.metastore.uris, hive.metastore.sasl.enabled,
//	hive.metastore.kerberos.principal, hive.metastore.warehouse.dir,
//	hive.metastore.use.SSL, hive.metastore.transport.mode
//
// Settings this client cannot honour are refused by name rather than
// ignored: TLS or HTTP transport to the metastore, an authentication method
// other than simple or kerberos, an unknown protection level.
package hadoopsec

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	krbclient "github.com/jcmturner/gokrb5/v8/client"
	krbconfig "github.com/jcmturner/gokrb5/v8/config"
	"github.com/jcmturner/gokrb5/v8/keytab"
	"github.com/xogtatech/artio-dr/third_party/hdfs/hadoopconf"
)

// Catalog properties.
const (
	ConfDirProp   = "hadoop.conf-dir"
	PrincipalProp = "kerberos.principal"
	KeytabProp    = "kerberos.keytab"
	Krb5ConfProp  = "kerberos.krb5-conf"
)

// The Hadoop settings read, by file. A property of the same name overrides.
var readKeys = map[string][]string{
	"core-site.xml": {"fs.defaultFS", "hadoop.security.authentication", "hadoop.rpc.protection"},
	"hdfs-site.xml": {
		"dfs.nameservices", "dfs.ha.namenodes.", "dfs.namenode.rpc-address",
		"dfs.namenode.kerberos.principal", "dfs.data.transfer.protection",
		"dfs.encrypt.data.transfer", "dfs.client.use.datanode.hostname",
		"dfs.client.socket-timeout",
	},
	"hive-site.xml": {
		"hive.metastore.uris", "hive.metastore.sasl.enabled",
		"hive.metastore.kerberos.principal", "hive.metastore.warehouse.dir",
		"hive.metastore.use.SSL", "hive.metastore.transport.mode",
	},
}

// wanted reports whether a key is one of readKeys (an entry ending in '.' or
// naming dfs.namenode.rpc-address matches by prefix, for the per-nameservice
// and per-namenode forms).
func wanted(key string) bool {
	for _, keys := range readKeys {
		for _, k := range keys {
			if key == k || (strings.HasSuffix(k, ".") || k == "dfs.namenode.rpc-address") && strings.HasPrefix(key, k) {
				return true
			}
		}
	}

	return false
}

// Settings is the configuration one catalog (and the FileIO it opens) uses.
type Settings struct {
	// Conf holds the settings read, from the files and the properties.
	Conf hadoopconf.HadoopConf
	// origin says where each setting came from, for error messages.
	origin map[string]string

	principal, keytab, krb5conf string
}

// Load resolves the settings from catalog properties. With none of the
// properties above set, it returns empty settings: simple authentication and
// no SASL, as before.
func Load(props map[string]string) (*Settings, error) {
	s := &Settings{Conf: hadoopconf.HadoopConf{}, origin: map[string]string{}}
	if dir := strings.TrimSpace(props[ConfDirProp]); dir != "" {
		info, err := os.Stat(dir)
		if err != nil {
			return nil, fmt.Errorf("HADOOP_CONF: %s %s: %w", ConfDirProp, dir, err)
		}
		if !info.IsDir() {
			return nil, fmt.Errorf("HADOOP_CONF: %s %s is not a directory", ConfDirProp, dir)
		}
		found := false
		for _, name := range []string{"core-site.xml", "hdfs-site.xml", "hive-site.xml"} {
			conf, err := hadoopconf.LoadFile(filepath.Join(dir, name))
			if err != nil {
				return nil, fmt.Errorf("HADOOP_CONF: %w", err)
			}
			if conf == nil {
				continue
			}
			found = true
			for k, v := range conf {
				if wanted(k) {
					s.Conf[k] = strings.TrimSpace(v)
					s.origin[k] = filepath.Join(dir, name)
				}
			}
		}
		if !found {
			return nil, fmt.Errorf("HADOOP_CONF: %s %s holds none of core-site.xml, hdfs-site.xml and hive-site.xml", ConfDirProp, dir)
		}
	}
	for k, v := range props {
		if wanted(k) {
			s.Conf[k] = strings.TrimSpace(v)
			s.origin[k] = "catalog property " + k
		}
	}

	s.principal = strings.TrimSpace(props[PrincipalProp])
	s.keytab = strings.TrimSpace(props[KeytabProp])
	s.krb5conf = strings.TrimSpace(props[Krb5ConfProp])
	if s.krb5conf == "" {
		s.krb5conf = os.Getenv("KRB5_CONFIG")
	}
	if s.krb5conf == "" {
		s.krb5conf = "/etc/krb5.conf"
	}

	if err := s.validate(); err != nil {
		return nil, err
	}

	return s, nil
}

func (s *Settings) from(key string) string {
	if o := s.origin[key]; o != "" {
		return key + " (" + o + ")"
	}

	return key
}

func (s *Settings) isTrue(key string) bool { return strings.EqualFold(s.Conf[key], "true") }

func (s *Settings) validate() error {
	if (s.principal == "") != (s.keytab == "") {
		return fmt.Errorf("HADOOP_CONF: %s and %s are set together: the principal to log in as and the keytab holding its keys", PrincipalProp, KeytabProp)
	}
	switch strings.ToLower(s.Conf["hadoop.security.authentication"]) {
	case "", "simple":
	case "kerberos":
		if s.principal == "" {
			return fmt.Errorf("HADOOP_CONF: %s is kerberos: set %s and %s", s.from("hadoop.security.authentication"), PrincipalProp, KeytabProp)
		}
	default:
		return fmt.Errorf("HADOOP_CONF: %s is %q: only simple and kerberos are supported",
			s.from("hadoop.security.authentication"), s.Conf["hadoop.security.authentication"])
	}
	for _, key := range []string{"hadoop.rpc.protection", "dfs.data.transfer.protection"} {
		if _, err := s.protections(key); err != nil {
			return err
		}
	}
	if s.isTrue("hive.metastore.use.SSL") {
		return fmt.Errorf("HADOOP_CONF: %s is true: TLS to the Hive Metastore is not supported; "+
			"a kerberised metastore is reached over SASL (hive.metastore.sasl.enabled), whose privacy level encrypts the connection",
			s.from("hive.metastore.use.SSL"))
	}
	if m := strings.ToLower(s.Conf["hive.metastore.transport.mode"]); m != "" && m != "binary" {
		return fmt.Errorf("HADOOP_CONF: %s is %q: only the binary Thrift transport is supported",
			s.from("hive.metastore.transport.mode"), s.Conf["hive.metastore.transport.mode"])
	}
	if s.MetastoreSASL() {
		if s.principal == "" {
			return fmt.Errorf("HADOOP_CONF: %s is true: set %s and %s", s.from("hive.metastore.sasl.enabled"), PrincipalProp, KeytabProp)
		}
		if s.Conf["hive.metastore.kerberos.principal"] == "" {
			return fmt.Errorf("HADOOP_CONF: %s is true, but hive.metastore.kerberos.principal (the metastore's own principal, such as hive/_HOST@EXAMPLE.COM) is not set",
				s.from("hive.metastore.sasl.enabled"))
		}
	}
	if s.HDFSKerberos() && s.Conf["dfs.namenode.kerberos.principal"] == "" {
		return fmt.Errorf("HADOOP_CONF: %s is kerberos, but dfs.namenode.kerberos.principal (such as hdfs/_HOST@EXAMPLE.COM) is not set",
			s.from("hadoop.security.authentication"))
	}

	return nil
}

// protections parses a comma-separated protection list.
func (s *Settings) protections(key string) ([]string, error) {
	var out []string
	for _, v := range strings.Split(s.Conf[key], ",") {
		v = strings.ToLower(strings.TrimSpace(v))
		switch v {
		case "":
		case "authentication", "integrity", "privacy":
			out = append(out, v)
		default:
			return nil, fmt.Errorf("HADOOP_CONF: %s lists %q: the levels are authentication, integrity and privacy", s.from(key), v)
		}
	}

	return out, nil
}

// RPCProtection is hadoop.rpc.protection as a list; empty when unset.
func (s *Settings) RPCProtection() []string {
	p, _ := s.protections("hadoop.rpc.protection")

	return p
}

// HDFSKerberos reports whether HDFS is reached with Kerberos.
func (s *Settings) HDFSKerberos() bool {
	return strings.EqualFold(s.Conf["hadoop.security.authentication"], "kerberos")
}

// MetastoreSASL reports whether the Hive Metastore is reached over SASL.
func (s *Settings) MetastoreSASL() bool { return s.isTrue("hive.metastore.sasl.enabled") }

// MetastorePrincipal is the metastore's service principal (hive/_HOST@REALM).
func (s *Settings) MetastorePrincipal() string { return s.Conf["hive.metastore.kerberos.principal"] }

// Principal is the client principal, as configured.
func (s *Settings) Principal() string { return s.principal }

// CacheKey identifies the credentials, for callers that cache connections.
func (s *Settings) CacheKey() string { return s.principal + "|" + s.keytab + "|" + s.krb5conf }

// Kerberos clients are cached for the life of the process by principal,
// keytab and krb5.conf: one login serves the metastore, the namenodes and the
// KMS, and gokrb5 renews the ticket-granting ticket as it nears expiry.
var (
	krbMu      sync.Mutex
	krbClients = map[string]*krbclient.Client{}
)

// KerberosClient returns a logged-in client for the configured principal.
func (s *Settings) KerberosClient() (*krbclient.Client, error) {
	if s.principal == "" {
		return nil, fmt.Errorf("KERBEROS_LOGIN: no %s is set", PrincipalProp)
	}
	key := s.CacheKey()
	krbMu.Lock()
	defer krbMu.Unlock()
	if c, ok := krbClients[key]; ok {
		return c, nil
	}
	c, err := login(s.principal, s.keytab, s.krb5conf)
	if err != nil {
		return nil, err
	}
	krbClients[key] = c

	return c, nil
}

func login(principal, keytabPath, krb5Path string) (*krbclient.Client, error) {
	cfg, err := krbconfig.Load(krb5Path)
	if err != nil {
		return nil, fmt.Errorf("KERBEROS_LOGIN: krb5.conf %s: %w (set %s, or KRB5_CONFIG)", krb5Path, err, Krb5ConfProp)
	}
	kt, err := keytab.Load(keytabPath)
	if err != nil {
		return nil, fmt.Errorf("KERBEROS_LOGIN: keytab %s: %w", keytabPath, err)
	}
	user, realm := splitPrincipal(principal, cfg.LibDefaults.DefaultRealm)
	if realm == "" {
		return nil, fmt.Errorf("KERBEROS_LOGIN: principal %s names no realm and %s sets no default_realm", principal, krb5Path)
	}
	if held := keytabPrincipals(kt); !contains(held, user+"@"+realm) {
		return nil, fmt.Errorf("KERBEROS_LOGIN: keytab %s holds no key for %s@%s; it holds %s",
			keytabPath, user, realm, strings.Join(held, ", "))
	}
	c := krbclient.NewWithKeytab(user, realm, kt, cfg, krbclient.DisablePAFXFAST(true))
	if err := c.Login(); err != nil {
		return nil, LoginError(user+"@"+realm, keytabPath, err)
	}

	return c, nil
}

// LoginError turns a gokrb5 login failure into a message that says what to
// fix. The KDC's error code is kept at the end for whoever searches for it.
func LoginError(principal, keytabPath string, err error) error {
	msg := err.Error()
	code := kdcCode(msg)
	switch {
	case strings.Contains(msg, "KDC_ERR_PREAUTH_FAILED"), strings.Contains(msg, "KRB_AP_ERR_BAD_INTEGRITY"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC refused %s: the key in keytab %s is not the principal's current key "+
			"(a wrong or stale keytab; export it again) [%s]", principal, keytabPath, code)
	case strings.Contains(msg, "KDC_ERR_C_PRINCIPAL_UNKNOWN"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC does not know the principal %s (check kerberos.principal and its realm) [%s]", principal, code)
	case strings.Contains(msg, "KDC_ERR_CLIENT_REVOKED"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC refused %s: the principal is locked or disabled [%s]", principal, code)
	case strings.Contains(msg, "KDC_ERR_KEY_EXPIRED"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC refused %s: its key has expired [%s]", principal, code)
	case strings.Contains(msg, "KDC_ERR_ETYPE_NOSUPP"):
		return fmt.Errorf("KERBEROS_LOGIN: the KDC and keytab %s share no encryption type for %s [%s]", keytabPath, principal, code)
	case strings.Contains(msg, "networking") || strings.Contains(msg, "dial") || strings.Contains(msg, "no KDCs"):
		return fmt.Errorf("KERBEROS_LOGIN: no KDC for %s answered: %v", principal, err)
	}

	return fmt.Errorf("KERBEROS_LOGIN: logging in as %s with keytab %s: %w", principal, keytabPath, err)
}

// kdcCode is the KDC's error name in a gokrb5 message (KDC_ERR_... or
// KRB_AP_ERR_...), or "".
func kdcCode(msg string) string {
	for _, prefix := range []string{"KDC_ERR_", "KRB_AP_ERR_"} {
		if i := strings.Index(msg, prefix); i >= 0 {
			code := msg[i:]
			if j := strings.IndexAny(code, " \t:"); j > 0 {
				code = code[:j]
			}

			return code
		}
	}

	return ""
}

func splitPrincipal(p, defaultRealm string) (string, string) {
	if i := strings.LastIndexByte(p, '@'); i >= 0 {
		return p[:i], p[i+1:]
	}

	return p, defaultRealm
}

func keytabPrincipals(kt *keytab.Keytab) []string {
	seen := map[string]bool{}
	for _, e := range kt.Entries {
		seen[strings.Join(e.Principal.Components, "/")+"@"+e.Principal.Realm] = true
	}
	out := make([]string, 0, len(seen))
	for p := range seen {
		out = append(out, p)
	}
	sort.Strings(out)
	if len(out) == 0 {
		return []string{"no keys"}
	}

	return out
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}

	return false
}

// ErrNoNamenode is returned when nothing names a namenode for a path.
var ErrNoNamenode = errors.New("no namenode")

// Namenodes resolves the authority of an hdfs:// URI to namenode addresses:
// a nameservice declared in dfs.nameservices to its namenodes (both of an HA
// pair), host:port to itself, a bare host to host:8020, and an empty
// authority to fs.defaultFS.
func (s *Settings) Namenodes(authority string) ([]string, error) {
	if authority == "" {
		if nns := s.Conf.Namenodes(); len(nns) > 0 {
			return nns, nil
		}

		return nil, ErrNoNamenode
	}
	for _, ns := range strings.Split(s.Conf["dfs.nameservices"], ",") {
		if strings.TrimSpace(ns) == authority {
			nns := s.Conf.NamenodesForNameservice(authority)
			if len(nns) == 0 {
				return nil, fmt.Errorf("HADOOP_CONF: nameservice %s is declared in %s but no dfs.namenode.rpc-address.%s.* is set",
					authority, s.from("dfs.nameservices"), authority)
			}

			return nns, nil
		}
	}
	if !strings.Contains(authority, ":") {
		return []string{authority + ":8020"}, nil
	}

	return []string{authority}, nil
}
