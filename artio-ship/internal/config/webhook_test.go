// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package config

import (
	"strings"
	"testing"
)

// --webhook-url is http or https with a host and no user info; plain http is
// the receiver's choice and is accepted, recorded as plaintext.
func TestWebhookEndpoint(t *testing.T) {
	for _, tc := range []struct {
		url, origin, transport string
		loopback               bool
		bad                    string
	}{
		{url: "https://hooks.example/services/T0K3N", origin: "https://hooks.example", transport: "tls"},
		{url: "http://hooks.example:8080/x", origin: "http://hooks.example:8080", transport: "plaintext"},
		{url: "http://127.0.0.1:9/x", origin: "http://127.0.0.1:9", transport: "plaintext", loopback: true},
		{url: "ftp://hooks.example/x", bad: "scheme"},
		{url: "hooks.example/x", bad: "scheme"},
		{url: "https:///x", bad: "no host"},
		{url: "https://u:s3cret@hooks.example/x", bad: "user info"},
	} {
		c := &Config{SendWebhook: true, WebhookURL: tc.url}
		w, err := c.WebhookEndpoint()
		if tc.bad != "" {
			if err == nil || !strings.Contains(err.Error(), tc.bad) || strings.Contains(err.Error(), "s3cret") {
				t.Fatalf("%s: err = %v", tc.url, err)
			}
			continue
		}
		if err != nil || w.Origin != tc.origin || w.Transport != tc.transport || w.Loopback != tc.loopback {
			t.Fatalf("%s: %+v, %v", tc.url, w, err)
		}
	}
}
