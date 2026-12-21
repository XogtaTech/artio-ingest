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

package rest

// Artio patch (ARTIO-PATCHES.md, 6): what the server's /v1/config may change.
//
// The config response's defaults and overrides are merged into the client's
// properties, and upstream lets them set anything: an override moving
// oauth2-server-uri to a plain-http host of the server's choosing sends the
// client's credential there on the next token request, and an override of
// rest.tls.skip-verify true turns off verifying the catalog's certificate
// without the operator ever having written it. The credential and the trust
// decision belong to the client. A server-provided layer may therefore not:
//
//   - set rest.tls.skip-verify to true (any other value is dropped: whether
//     the certificate is verified is the operator's setting alone);
//   - point oauth2-server-uri (or its rest.authorization-url alias) at a
//     different scheme or host than the token endpoint the operator
//     configured, or, when none was configured, than the catalog's own uri;
//   - point uri at a different scheme or host than the operator's.
//
// Each is refused with an error naming the key and both values; a path
// change on the same scheme and host is accepted.

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"strings"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
)

// ErrServerConfigRefused is wrapped by every refusal of a server-provided
// config value.
var ErrServerConfigRefused = errors.New("catalog server config refused")

// checkServerConfig vets one server-provided layer (defaults or overrides,
// after alias resolution) against the operator's options, dropping a
// rest.tls.skip-verify it does not refuse.
func checkServerConfig(layer string, props iceberg.Properties, opts *options, catalogURI *url.URL) error {
	if v, ok := props[keyTlsSkipVerify]; ok {
		if strings.EqualFold(strings.TrimSpace(v), "true") {
			return fmt.Errorf("%w: the server's %s set %s to true; whether the catalog's certificate is "+
				"verified is the client's setting, not the server's", ErrServerConfigRefused, layer, keyTlsSkipVerify)
		}
		delete(props, keyTlsSkipVerify)
	}
	if v, ok := props[keyOAuth2ServerURI]; ok {
		want := catalogURI
		if opts.authUri != nil {
			want = opts.authUri
		}
		got, err := url.Parse(v)
		if err != nil || got.Host == "" || !sameOrigin(got, want) {
			return fmt.Errorf("%w: the server's %s moved %s to %q; the token endpoint stays on %s://%s, "+
				"where the client's credential is sent", ErrServerConfigRefused, layer, keyOAuth2ServerURI,
				redactURL(v), want.Scheme, want.Host)
		}
	}
	if v, ok := props["uri"]; ok {
		got, err := url.Parse(v)
		if err != nil || got.Host == "" || !sameOrigin(got, catalogURI) {
			return fmt.Errorf("%w: the server's %s moved uri to %q; the catalog stays on %s://%s",
				ErrServerConfigRefused, layer, redactURL(v), catalogURI.Scheme, catalogURI.Host)
		}
	}
	return nil
}

// redactURL drops userinfo and the query from a URL for an error message.
func redactURL(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "(unparseable)"
	}
	u.User = nil
	u.RawQuery = ""
	u.Fragment = ""
	if h := u.Hostname(); h != "" && u.Port() != "" {
		u.Host = net.JoinHostPort(h, u.Port())
	}
	return u.String()
}
