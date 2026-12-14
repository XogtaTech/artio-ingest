// Package secrets resolves a credential reference to a value.
//
// A contract never holds a credential; it holds a reference, and the
// reference names where the credential lives:
//
//	env:PATIENT_DSN                      the file PATIENT_DSN_FILE names (or, opted in, the variable)
//	file:/run/secrets/patient-dsn        a file, trimmed
//	vault:secret/data/claims/db#dsn      HashiCorp Vault KV v2, one key of the secret
//	awssm:prod/claims/db#dsn             AWS Secrets Manager, one key of a JSON secret
//	azkv:claims-kv/claims-db-dsn         Azure Key Vault, a secret by name
//
// The env and file forms are what the contracts always carried. The three
// backends are what a production estate actually keeps credentials in, and
// a reference to them is what lets a contract be committed, reviewed and
// promoted between environments without ever containing a password.
//
// # Rotation
//
// Every backend that versions its secrets hands back the previous version
// alongside the current one. A credential that was rotated a minute ago is
// still valid for whatever grace the backend or the database allows, and a
// process holding the old value should get a chance to fetch the new one
// rather than fail — and a process that fetched the new one before the
// database learned it should be able to fall back. Use handles both: it
// tries the current value, then the previous, then refreshes and tries
// again, and only then gives up. Values are cached for a bounded time so a
// long-running process picks up a rotation without restarting.
//
// # No dependencies
//
// Each backend is a handful of HTTP calls, written against net/http rather
// than an SDK, for the same reason artio-obs is: the process that holds a
// database password has a supply chain worth keeping small. AWS requests
// are signed with SigV4 in this package; Azure and Vault tokens come from
// the platform's own token endpoints.
package secrets

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// Secret is a resolved reference.
type Secret struct {
	// Value is the current credential.
	Value string
	// Version identifies the current value in the backend, when it has
	// versions. Empty for env and file.
	Version string
	// Previous is the value before the last rotation, when the backend
	// still holds it. Empty when there is none.
	Previous string
	// PreviousVersion identifies Previous.
	PreviousVersion string
	// Ref is the reference that produced this.
	Ref string

	fetched time.Time
}

// Ref is a parsed reference.
type Ref struct {
	// Scheme is env, file, vault, awssm or azkv.
	Scheme string
	// Path is what follows the scheme, up to the fragment.
	Path string
	// Key is the fragment after #, naming one field of a structured secret.
	Key string
	// Raw is the reference as written.
	Raw string
}

// Schemes lists what a reference may start with.
var Schemes = []string{"env", "file", "vault", "awssm", "azkv"}

// ErrUnknownScheme is returned for a reference with a scheme not in Schemes.
var ErrUnknownScheme = errors.New("secrets: unknown reference scheme")

// ErrNotConfigured is returned when a reference names a backend the
// process has no configuration for.
var ErrNotConfigured = errors.New("secrets: backend not configured")

// ErrNotFound is returned when the backend has no such secret.
var ErrNotFound = errors.New("secrets: not found")

// ErrRejected is what a caller of Use returns from its function to say the
// credential was refused — a failed login, a 401 — so the resolver knows to
// try the previous version and then a fresh read.
var ErrRejected = errors.New("secrets: credential rejected")

// IsRef reports whether s looks like a reference rather than a value.
func IsRef(s string) bool {
	_, err := Parse(s)
	return err == nil
}

// Parse splits a reference.
func Parse(raw string) (Ref, error) {
	raw = strings.TrimSpace(raw)
	scheme, rest, ok := strings.Cut(raw, ":")
	if !ok || scheme == "" {
		return Ref{}, fmt.Errorf("%w: %q has no scheme", ErrUnknownScheme, raw)
	}
	known := false
	for _, s := range Schemes {
		if s == scheme {
			known = true
		}
	}
	if !known {
		return Ref{}, fmt.Errorf("%w: %q (want one of %s)", ErrUnknownScheme, scheme, strings.Join(Schemes, ", "))
	}
	r := Ref{Scheme: scheme, Raw: raw}
	r.Path, r.Key, _ = strings.Cut(rest, "#")
	if r.Path == "" {
		return Ref{}, fmt.Errorf("secrets: %q names nothing after %s:", raw, scheme)
	}
	if scheme == "vault" {
		if err := validVaultPath(r.Path); err != nil {
			return Ref{}, err
		}
	}
	return r, nil
}

// validVaultPath checks that a vault: reference names a secret and nothing
// else.
//
// The path is pasted into a Vault API URL — "/v1/" + dataPath(ref.Path) — and
// it comes from a contract, which is an ordinary file in an ordinary
// repository. The people who write contracts and the people who write Vault
// policy are not usually the same people, so the string is input. Unchecked,
// a ".." segment walked out of the KV mount into sys/ or auth/, and a "?"
// appended a query to a request that already builds its own.
//
// Checked here, in Parse, because Parse is the one gate every reference passes
// through: contract validation calls it before a run starts, so a bad path is
// a contract error at the point the contract is read rather than a strange
// Vault response an hour into a job.
//
// This does not decide *which* secret may be read — two well-formed paths are
// both accepted, and the token's Vault policy is what separates them. Nothing
// on this side of the wire can substitute for that. It keeps the request a KV
// read rather than a call to whatever else the Vault API offers.
func validVaultPath(path string) error {
	if strings.HasPrefix(path, "/") {
		return fmt.Errorf("secrets: vault path %q is absolute; it is relative to the "+
			"Vault API root", path)
	}
	if strings.Contains(path, "://") {
		return fmt.Errorf("secrets: vault path %q looks like a URL; it names a path "+
			"inside VAULT_ADDR, not a host of its own", path)
	}
	for _, r := range path {
		switch {
		case r < 0x20 || r == 0x7f:
			return fmt.Errorf("secrets: vault path %q contains a control character", path)
		case r == '?' || r == '#' || r == '\\':
			return fmt.Errorf("secrets: vault path %q contains %q, which would be read "+
				"as URL syntax rather than as part of the name", path, r)
		}
	}
	for _, seg := range strings.Split(strings.Trim(path, "/"), "/") {
		switch seg {
		case "":
			return fmt.Errorf("secrets: vault path %q has an empty segment", path)
		case ".", "..":
			return fmt.Errorf("secrets: vault path %q walks the path with %q; a secret "+
				"path names a secret and does not navigate", path, seg)
		}
	}

	return nil
}

// Backend resolves references of one scheme.
type Backend interface {
	Resolve(ctx context.Context, ref Ref) (Secret, error)
}

// Resolver dispatches references to backends and caches what they return.
type Resolver struct {
	backends map[string]Backend
	// TTL bounds how long a resolved value is reused before the backend is
	// asked again. Zero means DefaultTTL.
	TTL time.Duration

	mu    sync.Mutex
	cache map[string]Secret
}

// DefaultTTL is how long a value is cached unless the Resolver says
// otherwise. Five minutes: long enough that a run hammering one reference
// does not hammer the backend, short enough that a rotation is noticed
// inside the grace period any sane rotation policy allows.
const DefaultTTL = 5 * time.Minute

// New returns a resolver with the env and file backends and any others
// given. A nil backend for a scheme is ignored.
func New(backends map[string]Backend) *Resolver {
	r := &Resolver{backends: map[string]Backend{
		"env":  envBackend{},
		"file": fileBackend{},
	}, cache: map[string]Secret{}}
	for scheme, b := range backends {
		if b != nil {
			r.backends[scheme] = b
		}
	}
	return r
}

// Configured reports whether the resolver has a backend for scheme.
func (r *Resolver) Configured(scheme string) bool {
	_, ok := r.backends[scheme]
	return ok
}

// Resolve returns the secret a reference names, from cache when fresh.
func (r *Resolver) Resolve(ctx context.Context, raw string) (Secret, error) {
	ref, err := Parse(raw)
	if err != nil {
		return Secret{}, err
	}
	ttl := r.TTL
	if ttl <= 0 {
		ttl = DefaultTTL
	}
	r.mu.Lock()
	if s, ok := r.cache[ref.Raw]; ok && time.Since(s.fetched) < ttl {
		r.mu.Unlock()
		return s, nil
	}
	r.mu.Unlock()
	return r.fetch(ctx, ref)
}

// Refresh discards the cached value and reads the backend again.
func (r *Resolver) Refresh(ctx context.Context, raw string) (Secret, error) {
	ref, err := Parse(raw)
	if err != nil {
		return Secret{}, err
	}
	return r.fetch(ctx, ref)
}

func (r *Resolver) fetch(ctx context.Context, ref Ref) (Secret, error) {
	b, ok := r.backends[ref.Scheme]
	if !ok {
		return Secret{}, fmt.Errorf("%w: %s (reference %s)", ErrNotConfigured, ref.Scheme, ref.Raw)
	}
	s, err := b.Resolve(ctx, ref)
	if err != nil {
		return Secret{}, fmt.Errorf("ref %s: %w", ref.Raw, err)
	}
	s.Ref = ref.Raw
	s.fetched = time.Now()
	r.mu.Lock()
	r.cache[ref.Raw] = s
	r.mu.Unlock()
	return s, nil
}

// Use resolves a reference and calls fn with the value, retrying across a
// rotation.
//
// fn returns ErrRejected (wrapped or not) when the credential was refused.
// On rejection Use tries the previous version, then refreshes from the
// backend and tries the new current value, and returns the last rejection
// if all three fail. Any other error from fn is returned at once — a
// network failure or a bad query is not a rotation and retrying with an
// older password would only hide it.
func (r *Resolver) Use(ctx context.Context, raw string, fn func(value string) error) error {
	s, err := r.Resolve(ctx, raw)
	if err != nil {
		return err
	}
	err = fn(s.Value)
	if !errors.Is(err, ErrRejected) {
		return err
	}
	if s.Previous != "" && s.Previous != s.Value {
		if perr := fn(s.Previous); !errors.Is(perr, ErrRejected) {
			return perr
		}
	}
	fresh, ferr := r.Refresh(ctx, raw)
	if ferr != nil {
		return fmt.Errorf("%w; and refreshing it failed: %v", err, ferr)
	}
	if fresh.Value == s.Value {
		return err
	}
	return fn(fresh.Value)
}

// FromEnv builds a resolver with every backend the environment configures:
// Vault from VAULT_ADDR, AWS Secrets Manager from AWS_REGION (or
// AWS_DEFAULT_REGION), Azure Key Vault when any AZURE_* identity variable is
// set. A backend that is not configured is simply absent, and a reference
// to it fails with ErrNotConfigured naming what is missing.
func FromEnv() *Resolver {
	backends := map[string]Backend{}
	if os.Getenv("VAULT_ADDR") != "" {
		backends["vault"] = VaultFromEnv()
	}
	if os.Getenv("AWS_REGION") != "" || os.Getenv("AWS_DEFAULT_REGION") != "" {
		backends["awssm"] = AWSFromEnv()
	}
	if os.Getenv("AZURE_TENANT_ID") != "" || os.Getenv("AZURE_CLIENT_ID") != "" ||
		os.Getenv("IDENTITY_ENDPOINT") != "" || os.Getenv("AZURE_USE_MANAGED_IDENTITY") != "" {
		backends["azkv"] = AzureFromEnv()
	}
	return New(backends)
}

// ---------------------------------------------------------------- env, file

// envBackend resolves env:NAME. The name is a variable, but the value is read
// as every Artio secret is (package secretenv): from the file NAME_FILE names,
// and from NAME itself only when the operator has opted in with
// -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1. So a contract that says
// env:PATIENT_DSN keeps working unchanged when the deployment moves the DSN
// into a file and sets PATIENT_DSN_FILE. The previous value is NAME_PREVIOUS,
// read the same way.
type envBackend struct{}

func (envBackend) Resolve(_ context.Context, ref Ref) (Secret, error) {
	v, err := secretenv.Get(ref.Path)
	if err != nil {
		return Secret{}, err
	}
	if v == "" {
		return Secret{}, fmt.Errorf("%w: neither %s%s nor %s is set", ErrNotFound,
			ref.Path, secretenv.FileSuffix, ref.Path)
	}
	prev, err := secretenv.Get(ref.Path + "_PREVIOUS")
	if err != nil {
		return Secret{}, err
	}
	return Secret{Value: v, Previous: prev}, nil
}

type fileBackend struct{}

func (fileBackend) Resolve(_ context.Context, ref Ref) (Secret, error) {
	b, err := os.ReadFile(ref.Path)
	if err != nil {
		if os.IsNotExist(err) {
			return Secret{}, fmt.Errorf("%w: %s", ErrNotFound, ref.Path)
		}
		return Secret{}, err
	}
	s := Secret{Value: strings.TrimSpace(string(b))}
	if p, err := os.ReadFile(ref.Path + ".previous"); err == nil {
		s.Previous = strings.TrimSpace(string(p))
	}
	return s, nil
}

// pick returns one field of a structured secret. With no key, a secret
// holding exactly one field is that field; "value" is tried next, so the
// common single-value layout needs no fragment.
func pick(data map[string]any, key, ref string) (string, error) {
	if key == "" {
		if len(data) == 1 {
			for _, v := range data {
				return asString(v), nil
			}
		}
		if v, ok := data["value"]; ok {
			return asString(v), nil
		}
		keys := make([]string, 0, len(data))
		for k := range data {
			keys = append(keys, k)
		}
		return "", fmt.Errorf("secret %s has fields %v; name one with #key", ref, keys)
	}
	v, ok := data[key]
	if !ok {
		return "", fmt.Errorf("%w: secret %s has no field %q", ErrNotFound, ref, key)
	}
	return asString(v), nil
}

func asString(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case nil:
		return ""
	}
	return fmt.Sprint(v)
}
