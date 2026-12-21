// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package config

import (
	"fmt"
	"net"
	"net/url"
	"strings"
)

// Webhook is the checked --webhook-url, as the manifest records it.
//
// The webhook receiver is the customer's system, so it falls on the
// customer side of the boundary in artio-etl docs/adr/0004: plain http to it
// is the owner's choice and is allowed, warned and recorded, never refused.
// What is Artio's own rule is checked strictly: the URL is http or https and
// names a host, and it carries no user info (a credential is never put in a
// URL). The path is not recorded: a webhook path often is the token.
type Webhook struct {
	// Origin is scheme://host[:port].
	Origin string `json:"origin"`
	// Transport is "tls" for https and "plaintext" for http.
	Transport string `json:"transport"`
	// Loopback is true when the host is localhost or a loopback address.
	Loopback bool `json:"-"`
}

// WebhookEndpoint checks --webhook-url. It never echoes the URL.
func (c *Config) WebhookEndpoint() (Webhook, error) {
	u, err := url.Parse(strings.TrimSpace(c.WebhookURL))
	if err != nil {
		return Webhook{}, fmt.Errorf("--webhook-url is not a URL")
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return Webhook{}, fmt.Errorf("--webhook-url has scheme %q; use https (or http)", u.Scheme)
	}
	if u.Hostname() == "" {
		return Webhook{}, fmt.Errorf("--webhook-url names no host")
	}
	if u.User != nil {
		return Webhook{}, fmt.Errorf("--webhook-url carries user info; a credential is never put in a URL")
	}
	w := Webhook{Origin: scheme + "://" + u.Host, Transport: "tls"}
	if scheme == "http" {
		w.Transport = "plaintext"
	}
	host := u.Hostname()
	ip := net.ParseIP(host)
	w.Loopback = strings.EqualFold(host, "localhost") || (ip != nil && ip.IsLoopback())
	return w, nil
}
