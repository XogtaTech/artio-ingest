package unity

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

// A real Databricks workspace is not reachable from a test, so what is
// exercised here is everything up to the wire: request shape, path
// construction, escaping, auth, and how failures are reported. Those are the
// parts that fail silently or fail confusingly.

func testClient(t *testing.T, handler http.HandlerFunc) (*Client, func()) {
	t.Helper()
	server := httptest.NewServer(handler)
	c := NewClient(Config{Host: server.URL, Token: "tok"})
	// The constructor pins TLS for real hosts; the test server is plain http.
	c.http = server.Client()
	return c, server.Close
}

func TestSetTagPostsTheBareAssignment(t *testing.T) {
	// The API takes the EntityTagAssignment object directly, not wrapped in an
	// envelope — an easy thing to get wrong and a 400 that says little.
	var gotPath, gotAuth string
	var body assignment
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		gotPath, gotAuth = r.URL.Path, r.Header.Get("Authorization")
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.customers.card_number", ClassKey, "pci")
	if err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if gotPath != tagsPath {
		t.Errorf("path = %q, want %q", gotPath, tagsPath)
	}
	if gotAuth != "Bearer tok" {
		t.Errorf("auth = %q", gotAuth)
	}
	if body.EntityType != "columns" {
		t.Errorf("entity_type = %q, want columns", body.EntityType)
	}
	if body.EntityName != "main.raw.customers.card_number" {
		t.Errorf("entity_name = %q", body.EntityName)
	}
	if body.TagKey != ClassKey || body.TagValue != "pci" {
		t.Errorf("tag = %q/%q", body.TagKey, body.TagValue)
	}
}

func TestAnExistingTagIsUpdatedNotFailed(t *testing.T) {
	// Create and update are separate operations, so re-publishing an unchanged
	// classification would otherwise fail on every column that already has a
	// tag — which is every column, every run after the first.
	var methods []string
	var patchQuery string
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		methods = append(methods, r.Method)
		if r.Method == http.MethodPost {
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error_code":"ALREADY_EXISTS","message":"tag exists"}`))
			return
		}
		patchQuery = r.URL.RawQuery
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pii"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if len(methods) != 2 || methods[0] != http.MethodPost || methods[1] != http.MethodPatch {
		t.Fatalf("methods = %v, want POST then PATCH", methods)
	}
	if !strings.Contains(patchQuery, "update_mask=") {
		t.Errorf("PATCH is missing update_mask: %q", patchQuery)
	}
}

func TestTagKeyIsEscapedInThePath(t *testing.T) {
	// Governed tag keys are hierarchical and may contain a slash. Unescaped it
	// routes to no endpoint and 404s — a failure that looks like the API is
	// missing rather than like a client bug.
	var gotPath string
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.EscapedPath()
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	if err := c.DeleteTag(context.Background(), "main.raw.t.c", "Field/Shared Services"); err != nil {
		t.Fatalf("DeleteTag: %v", err)
	}
	if strings.Contains(gotPath, "Field/Shared") {
		t.Fatalf("tag key was not escaped: %s", gotPath)
	}
	if !strings.Contains(gotPath, url.PathEscape("Field/Shared Services")) {
		t.Fatalf("escaped key missing from path: %s", gotPath)
	}
}

func TestDeletingAMissingTagIsSuccess(t *testing.T) {
	// The desired state is "this tag is not here". Failing because it was
	// already absent would make every run after a declassification error.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"error_code":"NOT_FOUND","message":"no such tag"}`))
	})
	defer done()

	if err := c.DeleteTag(context.Background(), "main.raw.t.c", ClassKey); err != nil {
		t.Fatalf("a missing tag was reported as a failure: %v", err)
	}
}

func TestPermissionErrorCarriesTheReason(t *testing.T) {
	// The message people will actually see: APPLY TAG is a distinct privilege
	// and its absence is the most likely first failure.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error_code":"PERMISSION_DENIED","message":"requires APPLY TAG"}`))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
	if err == nil {
		t.Fatal("a 403 was treated as success")
	}
	if !strings.Contains(err.Error(), "PERMISSION_DENIED") || !strings.Contains(err.Error(), "APPLY TAG") {
		t.Fatalf("error loses the reason: %v", err)
	}
}

func TestTokenIsNeverInAnError(t *testing.T) {
	// Errors from here reach logs and run manifests.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte("boom"))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
	if err == nil {
		t.Fatal("expected an error")
	}
	if strings.Contains(err.Error(), "tok") {
		t.Fatalf("the token leaked into an error: %v", err)
	}
}

func TestSetColumnTagsCoversEveryKeyAndClearsDeclassified(t *testing.T) {
	var sets, deletes int
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodPost:
			sets++
		case http.MethodDelete:
			deletes++
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	n, err := c.SetColumnTags(context.Background(), "main.raw.customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token", Contract: "c"}},
		[]string{"last_name"})
	if err != nil {
		t.Fatalf("SetColumnTags: %v", err)
	}
	if n != 1 {
		t.Errorf("tagged %d columns, want 1", n)
	}
	if sets != len(TagKeys()) {
		t.Errorf("set %d tags, want %d", sets, len(TagKeys()))
	}
	if deletes != len(TagKeys()) {
		t.Errorf("cleared %d tags, want %d", deletes, len(TagKeys()))
	}
}

func TestTaggingStopsAtTheFirstFailure(t *testing.T) {
	// Continuing past an auth or privilege failure just produces the same
	// error N more times and buries the first one, which is the one that says
	// what to fix.
	var calls int
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error_code":"PERMISSION_DENIED","message":"no"}`))
	})
	defer done()

	_, err := c.SetColumnTags(context.Background(), "main.raw.t", []Column{
		{Name: "a", Class: "pii", Mode: "fpe"},
		{Name: "b", Class: "pii", Mode: "fpe"},
	}, nil)
	if err == nil {
		t.Fatal("expected a failure")
	}
	if calls != 1 {
		t.Fatalf("made %d calls after a permission failure, want 1", calls)
	}
}

func TestConfigFromEnvAbsentIsNotAnError(t *testing.T) {
	t.Setenv("SNOOK_UNITY_HOST", "")
	t.Setenv("SNOOK_UNITY_TOKEN", "")
	_, configured, err := ConfigFromEnv()
	if err != nil || configured {
		t.Fatalf("absent config: configured=%v err=%v", configured, err)
	}
}

func TestPartialConfigIsAnError(t *testing.T) {
	// Always a mistake: somebody meant to turn this on.
	t.Setenv("SNOOK_UNITY_HOST", "https://w.cloud.databricks.com")
	t.Setenv("SNOOK_UNITY_TOKEN", "")
	_, _, err := ConfigFromEnv()
	if err == nil {
		t.Fatal("partial configuration was accepted")
	}
	if !strings.Contains(err.Error(), "SNOOK_UNITY_TOKEN") {
		t.Fatalf("error does not name what is missing: %v", err)
	}
}

func TestPlaintextHostIsRefused(t *testing.T) {
	t.Setenv("SNOOK_UNITY_HOST", "http://w.cloud.databricks.com")
	t.Setenv("SNOOK_UNITY_TOKEN", "tok")
	if _, _, err := ConfigFromEnv(); err == nil {
		t.Fatal("a plaintext host was accepted")
	}
}

func TestHostWithApiSuffixIsRefused(t *testing.T) {
	// The docs are explicit that the configured host excludes /api, and the
	// resulting 404 would otherwise look like the endpoint does not exist.
	t.Setenv("SNOOK_UNITY_HOST", "https://w.cloud.databricks.com/api")
	t.Setenv("SNOOK_UNITY_TOKEN", "tok")
	if _, _, err := ConfigFromEnv(); err == nil {
		t.Fatal("a host with an /api suffix was accepted")
	}
}
