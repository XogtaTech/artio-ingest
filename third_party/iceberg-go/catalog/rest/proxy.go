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

// Artio patch (ARTIO-PATCHES.md, 5): the proxy the catalog's own transports
// use is settable, so a program can route the catalog through its own proxy
// rule (always-direct hosts, a malformed variable refused, a proxy in use
// announced and recorded) instead of http.ProxyFromEnvironment.

import (
	"net/http"
	"net/url"
	"sync/atomic"
)

// ProxyFunc is the http.Transport.Proxy shape.
type ProxyFunc = func(*http.Request) (*url.URL, error)

var proxy atomic.Pointer[ProxyFunc]

// SetProxy sets the proxy function for the transports a catalog builds
// itself: the catalog transport (when neither WithCustomTransport nor
// WithTransportFactory is given) and the OAuth token transport made for
// WithOAuthTLSConfig. It applies to catalogs created after the call; set it
// once, before the first catalog is loaded. nil restores the default,
// http.ProxyFromEnvironment.
func SetProxy(f ProxyFunc) {
	if f == nil {
		proxy.Store(nil)
		return
	}
	proxy.Store(&f)
}

func proxyFunc() ProxyFunc {
	if p := proxy.Load(); p != nil {
		return *p
	}
	return http.ProxyFromEnvironment
}
