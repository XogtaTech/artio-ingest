package metrics

import (
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-obs/internal/egress"
	"github.com/xogtatech/artio-ingest/artio-obs/internal/endpoint"
)

// Push sends the registry to a Prometheus Pushgateway.
//
// A single-run tool has no port for Prometheus to scrape and is gone before
// the next scrape interval anyway. The Pushgateway is Prometheus's own answer
// to that: the run pushes its final metrics under a job name, the gateway
// holds them, and Prometheus scrapes the gateway. Grouping labels keep runs
// of different pipelines apart; without them a second pipeline's push would
// replace the first's.
//
// The request is a PUT, which replaces every metric in the group. A POST
// would merge, and a run that stopped reporting a metric would then leave
// the old value standing forever.
//
// The gateway is the customer's observability infrastructure: plain http to
// it is allowed and warned once (artio-etl ADR 0004), user info in the
// address is refused, and a redirect is followed only to the same scheme,
// host and port.
func (r *Registry) Push(ctx context.Context, gateway, job string, grouping map[string]string) error {
	if gateway == "" {
		return fmt.Errorf("metrics: no pushgateway address")
	}
	if job == "" {
		return fmt.Errorf("metrics: no job name")
	}
	ep, err := endpoint.Check("the Pushgateway address", gateway, false)
	if err != nil {
		return fmt.Errorf("metrics: %w", err)
	}
	endpoint.WarnPlaintext("the Pushgateway address", ep)
	u := strings.TrimRight(gateway, "/") + "/metrics/job/" + url.PathEscape(job)
	keys := make([]string, 0, len(grouping))
	for k := range grouping {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if !labelRE.MatchString(k) {
			return fmt.Errorf("metrics: invalid grouping label %q", k)
		}
		v := grouping[k]
		if v == "" || strings.ContainsAny(v, "/%") {
			// The gateway's escape hatch for values its path syntax cannot
			// carry: base64 (URL alphabet, padded), with "=" alone for empty.
			enc := base64.URLEncoding.EncodeToString([]byte(v))
			if v == "" {
				enc = "="
			}
			u += "/" + k + "@base64/" + enc
			continue
		}
		u += "/" + k + "/" + url.PathEscape(v)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, u, strings.NewReader(r.String()))
	if err != nil {
		return fmt.Errorf("metrics: push to %s: %w", ep.Origin, endpoint.WithoutURL(err))
	}
	req.Header.Set("Content-Type", ContentType)
	// Proxies as every Artio HTTPS client: HTTPS_PROXY/NO_PROXY honoured,
	// the host-local destinations always direct, a malformed variable
	// refused (internal/egress ProxyTransport, the estate's proxy rule).
	tr, err := egress.ProxyTransport()
	if err != nil {
		return fmt.Errorf("metrics: push to %s: %w", ep.Origin, err)
	}
	resp, err := (&http.Client{Transport: tr, CheckRedirect: endpoint.SameOrigin}).Do(req)
	if err != nil {
		return fmt.Errorf("metrics: push to %s: %w", ep.Origin, endpoint.WithoutURL(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("metrics: pushgateway returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

// WriteFile writes the registry in text format for the node exporter's
// textfile collector, atomically, so a scrape never sees half a file.
func (r *Registry) WriteFile(path string) error {
	tmp := path + ".tmp"
	// 0600: the only caller writes into artio-run's 0700 run directory, where no
	// other user could reach a wider mode anyway.
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) // #nosec G304 -- tmp is path+".tmp"; artio-run's publish passes <-state run dir>/metrics.prom, a directory it created itself
	if err != nil {
		return err
	}
	if _, err := r.WriteTo(f); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}
