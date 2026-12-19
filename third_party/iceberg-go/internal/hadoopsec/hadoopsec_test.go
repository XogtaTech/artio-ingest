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

package hadoopsec

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/jcmturner/gokrb5/v8/iana/etypeID"
	"github.com/jcmturner/gokrb5/v8/keytab"
)

func site(props map[string]string) string {
	var b strings.Builder
	b.WriteString("<?xml version=\"1.0\"?>\n<configuration>\n")
	for k, v := range props {
		b.WriteString("  <property><name>" + k + "</name><value>" + v + "</value></property>\n")
	}
	b.WriteString("</configuration>\n")

	return b.String()
}

// cdpConf writes the client configuration a CDP gateway host has.
func cdpConf(t *testing.T, hive map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	files := map[string]map[string]string{
		"core-site.xml": {
			"fs.defaultFS":                   "hdfs://nameservice1",
			"hadoop.security.authentication": "kerberos",
			"hadoop.rpc.protection":          "privacy",
			"hadoop.security.auth_to_local":  "DEFAULT",
		},
		"hdfs-site.xml": {
			"dfs.nameservices":                                "nameservice1",
			"dfs.ha.namenodes.nameservice1":                   "namenode1,namenode2",
			"dfs.namenode.rpc-address.nameservice1.namenode1": "nn1.example.com:8020",
			"dfs.namenode.rpc-address.nameservice1.namenode2": "nn2.example.com:8020",
			"dfs.namenode.kerberos.principal":                 "hdfs/_HOST@EXAMPLE.COM",
			"dfs.data.transfer.protection":                    "privacy",
			"dfs.client.failover.proxy.provider.nameservice1": "org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider",
		},
		"hive-site.xml": hive,
	}
	for name, props := range files {
		if props == nil {
			continue
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(site(props)), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	return dir
}

var kerberisedHive = map[string]string{
	"hive.metastore.uris":               "thrift://hms1.example.com:9083,thrift://hms2.example.com:9083",
	"hive.metastore.sasl.enabled":       "true",
	"hive.metastore.kerberos.principal": "hive/_HOST@EXAMPLE.COM",
	"hive.metastore.warehouse.dir":      "/warehouse/tablespace/managed/hive",
}

func creds(dir string) map[string]string {
	return map[string]string{
		ConfDirProp: dir, PrincipalProp: "artio@EXAMPLE.COM", KeytabProp: "/keytabs/artio.keytab",
	}
}

func TestLoadCDPClientConfiguration(t *testing.T) {
	s, err := Load(creds(cdpConf(t, kerberisedHive)))
	if err != nil {
		t.Fatal(err)
	}
	if !s.HDFSKerberos() || !s.MetastoreSASL() {
		t.Fatalf("kerberos %v, sasl %v", s.HDFSKerberos(), s.MetastoreSASL())
	}
	if got := s.MetastorePrincipal(); got != "hive/_HOST@EXAMPLE.COM" {
		t.Fatalf("metastore principal %q", got)
	}
	if got := s.RPCProtection(); !reflect.DeepEqual(got, []string{"privacy"}) {
		t.Fatalf("rpc protection %v", got)
	}
	if _, read := s.Conf["hadoop.security.auth_to_local"]; read {
		t.Fatal("a setting the client does not use was read")
	}
	nns, err := s.Namenodes("nameservice1")
	if err != nil || !reflect.DeepEqual(nns, []string{"nn1.example.com:8020", "nn2.example.com:8020"}) {
		t.Fatalf("nameservice1 -> %v, %v", nns, err)
	}
	// hdfs:///path and hdfs:/path resolve through fs.defaultFS.
	if nns, err := s.Namenodes(""); err != nil || len(nns) != 2 {
		t.Fatalf("default fs -> %v, %v", nns, err)
	}
	if nns, _ := s.Namenodes("nn9.example.com"); !reflect.DeepEqual(nns, []string{"nn9.example.com:8020"}) {
		t.Fatalf("bare host -> %v", nns)
	}
}

func TestPropertiesOverrideFiles(t *testing.T) {
	props := creds(cdpConf(t, kerberisedHive))
	props["hadoop.rpc.protection"] = "integrity,privacy"
	s, err := Load(props)
	if err != nil {
		t.Fatal(err)
	}
	if got := s.RPCProtection(); !reflect.DeepEqual(got, []string{"integrity", "privacy"}) {
		t.Fatalf("rpc protection %v", got)
	}
}

func TestNoSettingsIsSimple(t *testing.T) {
	s, err := Load(map[string]string{"uri": "thrift://hms:9083"})
	if err != nil {
		t.Fatal(err)
	}
	if s.HDFSKerberos() || s.MetastoreSASL() {
		t.Fatal("no configuration must mean no Kerberos")
	}
}

func TestRefusedByName(t *testing.T) {
	cases := []struct {
		name string
		edit func(map[string]string, map[string]string)
		want string
	}{
		{"metastore TLS", func(h, _ map[string]string) { h["hive.metastore.use.SSL"] = "true" }, "hive.metastore.use.SSL"},
		{"metastore over HTTP", func(h, _ map[string]string) { h["hive.metastore.transport.mode"] = "http" }, "hive.metastore.transport.mode"},
		{"unknown protection", func(_, p map[string]string) { p["hadoop.rpc.protection"] = "secret" }, "hadoop.rpc.protection"},
		{"unknown data protection", func(_, p map[string]string) { p["dfs.data.transfer.protection"] = "encrypted" }, "dfs.data.transfer.protection"},
		{"unknown authentication", func(_, p map[string]string) { p["hadoop.security.authentication"] = "ldap" }, "only simple and kerberos"},
		{"no metastore principal", func(h, _ map[string]string) { delete(h, "hive.metastore.kerberos.principal") }, "hive.metastore.kerberos.principal"},
		{"principal without keytab", func(_, p map[string]string) { delete(p, KeytabProp) }, "set together"},
		{"kerberos without credentials", func(_, p map[string]string) { delete(p, KeytabProp); delete(p, PrincipalProp) }, "kerberos: set kerberos.principal"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			hive := map[string]string{}
			for k, v := range kerberisedHive {
				hive[k] = v
			}
			props := creds("")
			tc.edit(hive, props)
			props[ConfDirProp] = cdpConf(t, hive)
			_, err := Load(props)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want an error naming %q", err, tc.want)
			}
			if !strings.HasPrefix(err.Error(), "HADOOP_CONF: ") {
				t.Fatalf("error %q has no code", err)
			}
		})
	}
}

func TestSettingOriginIsNamed(t *testing.T) {
	hive := map[string]string{"hive.metastore.use.SSL": "true"}
	dir := cdpConf(t, hive)
	_, err := Load(creds(dir))
	if err == nil || !strings.Contains(err.Error(), filepath.Join(dir, "hive-site.xml")) {
		t.Fatalf("error %v does not name the file", err)
	}
}

func TestConfDirMustHoldConfiguration(t *testing.T) {
	_, err := Load(map[string]string{ConfDirProp: t.TempDir()})
	if err == nil || !strings.Contains(err.Error(), "holds none of") {
		t.Fatalf("got %v", err)
	}
}

func TestKeytabWithoutThePrincipalIsRefusedBeforeTheKDC(t *testing.T) {
	dir := t.TempDir()
	kt := keytab.New()
	if err := kt.AddEntry("someone-else", "EXAMPLE.COM", "pw", time.Now(), 1, etypeID.AES256_CTS_HMAC_SHA1_96); err != nil {
		t.Fatal(err)
	}
	b, err := kt.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	ktPath := filepath.Join(dir, "artio.keytab")
	krb5 := filepath.Join(dir, "krb5.conf")
	if err := os.WriteFile(ktPath, b, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(krb5, []byte("[libdefaults]\n default_realm = EXAMPLE.COM\n[realms]\n EXAMPLE.COM = {\n  kdc = 127.0.0.1:1\n }\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	s, err := Load(map[string]string{PrincipalProp: "artio", KeytabProp: ktPath, Krb5ConfProp: krb5})
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.KerberosClient()
	if err == nil || !strings.Contains(err.Error(), "holds no key for artio@EXAMPLE.COM; it holds someone-else@EXAMPLE.COM") {
		t.Fatalf("got %v", err)
	}
}

func TestLoginErrorsSayWhatToFix(t *testing.T) {
	cases := map[string]string{
		"[Root cause: KDC_Error] KDC_Error: AS Exchange Error: kerberos error response from KDC: KRB Error: (24) KDC_ERR_PREAUTH_FAILED Pre-authentication information was invalid": "is not the principal's current key",
		"KRB Error: (31) KRB_AP_ERR_BAD_INTEGRITY Integrity check on decrypted field failed - PREAUTH_FAILED":                                                                       "[KRB_AP_ERR_BAD_INTEGRITY]",
		"KRB Error: (6) KDC_ERR_C_PRINCIPAL_UNKNOWN Client not found in Kerberos database":                                                                                          "does not know the principal",
	}
	for in, want := range cases {
		err := LoginError("artio@EXAMPLE.COM", "/k/artio.keytab", errors.New(in))
		if !strings.Contains(err.Error(), want) || !strings.HasPrefix(err.Error(), "KERBEROS_LOGIN: ") {
			t.Fatalf("%q -> %v", in, err)
		}
	}
}
