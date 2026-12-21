// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// sendWebhook POSTs the manifest to --webhook-url.
//
// The receiver is the customer's system (artio-etl ADR 0004): plain http to
// another host is allowed and warned, and the manifest records the origin
// and transport. The client follows the proxy rule every Artio HTTPS client
// does (vault.ProxyTransport) and a redirect only to the same scheme, host
// and port, so the manifest is never replayed to another host. Errors name
// the origin, never the path, which for many webhooks is the token.
func sendWebhook(cfg *config.Config, log *logging.Logger, manifestPath string) error {
	ep, err := cfg.WebhookEndpoint()
	if err != nil {
		return err
	}
	if ep.Transport == "plaintext" && !ep.Loopback {
		log.Warn("--webhook-url is plain http to %s: the manifest is sent unencrypted on the network. Allowed (the receiver is the customer's), and recorded in the manifest.", ep.Origin)
	}
	data, err := os.ReadFile(manifestPath) // #nosec G304 -- manifestPath is manifestResult.Path, the manifest_<job>.json this run just wrote in -log-dir; read to POST it to -webhook-url
	if err != nil {
		return fmt.Errorf("read manifest: %w", err)
	}
	tr, err := vault.ProxyTransport()
	if err != nil {
		return fmt.Errorf("webhook %s: %w", ep.Origin, err)
	}
	client := &http.Client{Timeout: 10 * time.Second, Transport: tr, CheckRedirect: webhookSameOrigin}
	resp, err := client.Post(strings.TrimSpace(cfg.WebhookURL), "application/json", bytes.NewReader(data))
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return fmt.Errorf("webhook %s: %w", ep.Origin, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("webhook %s answered %s", ep.Origin, resp.Status)
	}
	return nil
}

// webhookSameOrigin follows a redirect only when it keeps the scheme, host
// and port of the first request.
func webhookSameOrigin(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	if len(via) == 0 {
		return nil
	}
	from := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, from.Scheme) || webhookOrigin(req.URL) != webhookOrigin(from) {
		return fmt.Errorf("refused a redirect from %s://%s to %s://%s: a redirect is followed only to the same scheme, host and port",
			from.Scheme, from.Host, req.URL.Scheme, req.URL.Host)
	}
	return nil
}

func webhookOrigin(u *url.URL) string {
	port := u.Port()
	if port == "" {
		switch strings.ToLower(u.Scheme) {
		case "https":
			port = "443"
		case "http":
			port = "80"
		}
	}
	return net.JoinHostPort(strings.ToLower(u.Hostname()), port)
}
