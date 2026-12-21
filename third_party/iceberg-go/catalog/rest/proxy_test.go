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
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
)

// The catalog's own transport asks the proxy function SetProxy set, for
// every request, and nil restores http.ProxyFromEnvironment.
func TestSetProxyRoutesTheCatalogTransport(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"defaults":{},"overrides":{}}`))
	}))
	defer srv.Close()

	var asked atomic.Int32
	SetProxy(func(r *http.Request) (*url.URL, error) {
		asked.Add(1)
		return nil, nil // direct
	})
	t.Cleanup(func() { SetProxy(nil) })

	cat, err := NewCatalog(context.Background(), "t", srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	_ = cat
	if asked.Load() == 0 {
		t.Fatal("the catalog transport did not use the proxy function SetProxy set")
	}

	SetProxy(nil)
	if p := proxyFunc(); p == nil {
		t.Fatal("SetProxy(nil) left no proxy function")
	}
}
