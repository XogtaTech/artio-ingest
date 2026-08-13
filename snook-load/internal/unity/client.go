package unity

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// Talking to Unity Catalog.
//
// Column tags go through the Entity Tag Assignments API, which needs no SQL
// warehouse — the alternative, ALTER TABLE ... SET TAGS through the Statement
// Execution API, would require one to be configured and running before a
// classification could be published.
//
// Credentials come from the environment, never argv. The run manifest records
// every argument verbatim, so a token on the command line would be written into
// the audit trail this platform exists to produce.

const (
	tagsPath = "/api/2.1/unity-catalog/entity-tag-assignments"

	// entityType for a column. Plural and lowercase, as the API defines it.
	entityTypeColumn = "columns"

	requestTimeout = 30 * time.Second
)

// Config is what this client needs to reach a workspace.
type Config struct {
	// Host is the workspace URL with no /api suffix.
	Host  string
	Token string
}

// ConfigFromEnv reads the workspace configuration.
//
// Absent configuration is not an error: most deployments do not use Unity's
// governance features, and the caller treats "not configured" as "skip the
// native tags and say so". Partial configuration IS an error, because it is
// always a mistake — somebody meant to turn this on.
func ConfigFromEnv() (Config, bool, error) {
	cfg := Config{
		Host:  strings.TrimRight(strings.TrimSpace(os.Getenv("SNOOK_UNITY_HOST")), "/"),
		Token: strings.TrimSpace(os.Getenv("SNOOK_UNITY_TOKEN")),
	}
	if cfg.Host == "" && cfg.Token == "" {
		return Config{}, false, nil
	}
	var missing []string
	if cfg.Host == "" {
		missing = append(missing, "SNOOK_UNITY_HOST")
	}
	if cfg.Token == "" {
		missing = append(missing, "SNOOK_UNITY_TOKEN")
	}
	if len(missing) > 0 {
		return Config{}, false, fmt.Errorf(
			"Unity tagging is partly configured; missing %s", strings.Join(missing, ", "))
	}
	if !strings.HasPrefix(cfg.Host, "https://") {
		// The token is a bearer credential. Plaintext would hand it to
		// anything on the path.
		return Config{}, false, fmt.Errorf("SNOOK_UNITY_HOST must be https, got %q", cfg.Host)
	}
	if strings.HasSuffix(cfg.Host, "/api") {
		return Config{}, false, fmt.Errorf(
			"SNOOK_UNITY_HOST must be the workspace URL without the /api suffix, got %q", cfg.Host)
	}
	return cfg, true, nil
}

// Client assigns tags to Unity entities.
type Client struct {
	cfg  Config
	http *http.Client
}

func NewClient(cfg Config) *Client {
	return &Client{
		cfg: cfg,
		http: &http.Client{
			Timeout: requestTimeout,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
			},
		},
	}
}

// assignment is the API's EntityTagAssignment. Sent as the bare object, not
// wrapped in an envelope.
type assignment struct {
	EntityType string `json:"entity_type"`
	EntityName string `json:"entity_name"`
	TagKey     string `json:"tag_key"`
	TagValue   string `json:"tag_value,omitempty"`
}

// SetTag assigns one tag to one column, creating or updating it.
//
// The API separates create from update, so an existing tag makes the create
// conflict. Rather than reading first — which costs a round trip on every tag
// and still races — the conflict is treated as the signal to update.
func (c *Client) SetTag(ctx context.Context, entityName, key, value string) error {
	body := assignment{
		EntityType: entityTypeColumn,
		EntityName: entityName,
		TagKey:     key,
		TagValue:   value,
	}
	status, payload, err := c.do(ctx, http.MethodPost, tagsPath, body)
	if err != nil {
		return err
	}
	switch {
	case status >= 200 && status < 300:
		return nil
	case status == http.StatusConflict:
		return c.updateTag(ctx, entityName, key, value)
	default:
		return apiError(status, payload)
	}
}

func (c *Client) updateTag(ctx context.Context, entityName, key, value string) error {
	// The tag key travels in the path here and may contain characters that
	// need escaping; governed tag keys are hierarchical and can contain a
	// slash, which unescaped routes to no endpoint and 404s.
	path := fmt.Sprintf("%s/%s/%s/tags/%s",
		tagsPath, entityTypeColumn, entityName, url.PathEscape(key))
	path += "?update_mask=tag_value"

	body := assignment{
		EntityType: entityTypeColumn,
		EntityName: entityName,
		TagKey:     key,
		TagValue:   value,
	}
	status, payload, err := c.do(ctx, http.MethodPatch, path, body)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 {
		return apiError(status, payload)
	}
	return nil
}

// DeleteTag removes one tag from one column.
//
// A missing tag is success: the desired state is "this tag is not here", and
// failing because it was already absent would make every run after a
// declassification report an error.
func (c *Client) DeleteTag(ctx context.Context, entityName, key string) error {
	path := fmt.Sprintf("%s/%s/%s/tags/%s",
		tagsPath, entityTypeColumn, entityName, url.PathEscape(key))
	status, payload, err := c.do(ctx, http.MethodDelete, path, nil)
	if err != nil {
		return err
	}
	if status == http.StatusNotFound || (status >= 200 && status < 300) {
		return nil
	}
	return apiError(status, payload)
}

func apiError(status int, payload []byte) error {
	var parsed struct {
		ErrorCode string `json:"error_code"`
		Message   string `json:"message"`
	}
	if json.Unmarshal(payload, &parsed) == nil && parsed.Message != "" {
		if parsed.ErrorCode != "" {
			return fmt.Errorf("unity %d %s: %s", status, parsed.ErrorCode, parsed.Message)
		}
		return fmt.Errorf("unity %d: %s", status, parsed.Message)
	}
	return fmt.Errorf("unity %d: %s", status, truncate(strings.TrimSpace(string(payload)), 300))
}

func (c *Client) do(ctx context.Context, method, path string, body any) (int, []byte, error) {
	var reader io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		reader = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.cfg.Host+path, reader)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.cfg.Token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	res, err := c.http.Do(req)
	if err != nil {
		// The URL can carry the host but never the token, which is a header.
		return 0, nil, fmt.Errorf("unity request: %w", err)
	}
	defer res.Body.Close()

	payload, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil {
		return res.StatusCode, nil, fmt.Errorf("read unity response: %w", err)
	}
	return res.StatusCode, payload, nil
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// SetColumnTags tags every classified column and clears the declassified ones.
//
// One call per tag per column: the API assigns a single tag at a time, and
// Unity's SQL form is likewise one statement per column. The first failure
// stops the rest — a half-tagged table is bad, but continuing past an auth or
// privilege failure just produces the same error N more times and buries the
// first one, which is the one that says what to fix.
func (c *Client) SetColumnTags(ctx context.Context, table string, cols []Column, declassified []string) (int, error) {
	tagged := 0
	for _, col := range cols {
		entity, err := EntityName(table, col.Name)
		if err != nil {
			return tagged, err
		}
		tags, err := col.Tags()
		if err != nil {
			return tagged, fmt.Errorf("column %s: %w", col.Name, err)
		}
		for _, key := range TagKeys() {
			value, present := tags[key]
			if !present {
				continue
			}
			if err := c.SetTag(ctx, entity, key, value); err != nil {
				return tagged, fmt.Errorf("tag %s on %s: %w", key, entity, err)
			}
		}
		tagged++
	}

	for _, name := range declassified {
		entity, err := EntityName(table, name)
		if err != nil {
			return tagged, err
		}
		for _, key := range TagKeys() {
			if err := c.DeleteTag(ctx, entity, key); err != nil {
				return tagged, fmt.Errorf("clear %s on %s: %w", key, entity, err)
			}
		}
	}
	return tagged, nil
}
