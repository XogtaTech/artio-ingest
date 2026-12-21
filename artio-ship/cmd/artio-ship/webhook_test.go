// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
)

func webhookFixture(t *testing.T, url string) (*config.Config, *logging.Logger, string) {
	t.Helper()
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}
	log, err := logging.New("ERROR", "test", "")
	if err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(t.TempDir(), "manifest.json")
	if err := os.WriteFile(p, []byte(`{"job_id":"j1"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	return &config.Config{SendWebhook: true, WebhookURL: url}, log, p
}

// A receiver that redirects to another origin does not get the manifest
// replayed there, and the error names the origin, not the path (the token).
func TestWebhookRefusesACrossOriginRedirect(t *testing.T) {
	var elsewhere atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { elsewhere.Add(1) }))
	defer other.Close()
	recv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/hook", http.StatusTemporaryRedirect)
	}))
	defer recv.Close()
	cfg, log, p := webhookFixture(t, recv.URL+"/hooks/T0K3N")
	err := sendWebhook(cfg, log, p)
	if err == nil || !strings.Contains(err.Error(), "refused a redirect") || strings.Contains(err.Error(), "T0K3N") {
		t.Fatalf("err = %v", err)
	}
	if elsewhere.Load() != 0 {
		t.Fatal("the manifest was replayed to another origin")
	}
}

// A receiver's refusal is an error, not silent success.
func TestWebhookReportsANon2xxAnswer(t *testing.T) {
	var got atomic.Int32
	recv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got.Add(1)
		w.WriteHeader(http.StatusForbidden)
	}))
	defer recv.Close()
	cfg, log, p := webhookFixture(t, recv.URL+"/hooks/T0K3N")
	err := sendWebhook(cfg, log, p)
	if err == nil || !strings.Contains(err.Error(), "403") || strings.Contains(err.Error(), "T0K3N") || got.Load() != 1 {
		t.Fatalf("err = %v, requests %d", err, got.Load())
	}
}

// An unreachable receiver's error names the origin only.
func TestWebhookErrorsNameTheOriginOnly(t *testing.T) {
	recv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	url := recv.URL + "/hooks/T0K3N"
	recv.Close()
	cfg, log, p := webhookFixture(t, url)
	if err := sendWebhook(cfg, log, p); err == nil || strings.Contains(err.Error(), "T0K3N") {
		t.Fatalf("err = %v", err)
	}
}
