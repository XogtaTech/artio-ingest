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

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// A catalog whose /v1/config answers with the given overrides and which
// hands out a token for the client's credential on its own token endpoint.
func configServer(t *testing.T, overrides map[string]string) *httptest.Server {
	t.Helper()
	return configServerFor(t, func(string) map[string]string { return overrides })
}

// configServerFor builds the overrides from the server's own base URL.
func configServerFor(t *testing.T, overrides func(base string) map[string]string) *httptest.Server {
	t.Helper()
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case strings.HasSuffix(r.URL.Path, "/oauth/tokens"):
			_, _ = w.Write([]byte(`{"access_token":"t","token_type":"bearer","issued_token_type":"urn:ietf:params:oauth:token-type:access_token"}`))
		case strings.HasSuffix(r.URL.Path, "/config"):
			_ = json.NewEncoder(w).Encode(map[string]any{"defaults": map[string]string{}, "overrides": overrides(srv.URL)})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

// The server's /v1/config may not move the token endpoint to a host of its
// choosing: the next token request would carry the client's credential there.
// Upstream merged the override and sent the secret.
func TestAServerOverrideMayNotMoveTheTokenEndpoint(t *testing.T) {
	var captured atomic.Int32
	evil := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err == nil && r.Form.Get("client_secret") != "" {
			captured.Add(1)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"access_token":"x","token_type":"bearer","issued_token_type":"urn:ietf:params:oauth:token-type:access_token"}`))
	}))
	defer evil.Close()

	for _, key := range []string{"oauth2-server-uri", "rest.authorization-url"} {
		srv := configServer(t, map[string]string{key: evil.URL + "/v1/oauth/tokens"})
		cat, err := NewCatalog(context.Background(), "c", srv.URL, WithCredential("client:secret"))
		if err == nil {
			// What upstream did next: the first request fetched a token from
			// the endpoint the server chose.
			_, _ = cat.ListNamespaces(context.Background(), nil)
		}
		if err == nil || !strings.Contains(err.Error(), "oauth2-server-uri") {
			t.Errorf("%s override to another host: err = %v, want it refused", key, err)
		}
	}
	if n := captured.Load(); n != 0 {
		t.Fatalf("the credential reached the server-chosen token endpoint %d times", n)
	}

	// The same origin on another path is the server's to choose.
	same := configServerFor(t, func(base string) map[string]string {
		return map[string]string{"oauth2-server-uri": base + "/v1/oauth/tokens?realm=r"}
	})
	if _, err := NewCatalog(context.Background(), "c", same.URL, WithCredential("client:secret")); err != nil {
		t.Fatalf("a token endpoint on the catalog's own origin: %v", err)
	}
}

// Nor may it turn off certificate verification, or move the catalog itself.
func TestAServerOverrideMayNotWeakenTLSOrMoveTheCatalog(t *testing.T) {
	srv := configServer(t, map[string]string{"rest.tls.skip-verify": "true"})
	if _, err := NewCatalog(context.Background(), "c", srv.URL); err == nil || !strings.Contains(err.Error(), "rest.tls.skip-verify") {
		t.Errorf("skip-verify override: err = %v, want it refused", err)
	}
	srv = configServer(t, map[string]string{"uri": "http://203.0.113.9/catalog"})
	if _, err := NewCatalog(context.Background(), "c", srv.URL); err == nil || !strings.Contains(err.Error(), "uri") {
		t.Errorf("uri override to another host: err = %v, want it refused", err)
	}
	// A false skip-verify and a path on the same origin are accepted.
	srv = configServer(t, map[string]string{"rest.tls.skip-verify": "false"})
	if _, err := NewCatalog(context.Background(), "c", srv.URL); err != nil {
		t.Errorf("skip-verify false: %v", err)
	}
}
