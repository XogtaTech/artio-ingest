package pipeline

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"

	"gocloud.dev/blob"
	_ "gocloud.dev/blob/azureblob"
	_ "gocloud.dev/blob/gcsblob"
	_ "gocloud.dev/blob/s3blob"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// NewSink resolves a destination prefix to somewhere shards can be written.
//
// A filesystem path and an object store are the same interface here, which is
// the point: the extract writes where the contract says the data lands, and
// there is no second copy. Before this, a remote prefix meant writing the whole
// dataset locally and having artio-load read it back — all of it, into memory —
// to write it again.
func NewSink(prefix, base string) (Sink, error) {
	if !remote(prefix) {
		dir := strings.TrimPrefix(prefix, "file://")
		// 0750: every shard in it is written 0600, so other users had nothing to
		// read; the directory need not show them the dataset's shard names either.
		if err := os.MkdirAll(dir, 0o750); err != nil {
			return nil, err
		}
		return &fileSink{dir: dir, base: base}, nil
	}
	return newBlobSink(prefix, base)
}

// SinkForOutput resolves an -out value to somewhere shards can be written and
// the base name they take.
//
// The value may be a local path or an object URL, and the caller does not have
// to care which: that is what removes the second write. A remote destination
// used to mean writing the whole dataset locally so artio-load could read it
// back and write it again.
func SinkForOutput(out string) (Sink, string, error) {
	if remote(out) {
		prefix, base, err := splitOutput(out)
		if err != nil {
			return nil, "", err
		}
		s, err := NewSink(prefix, base)
		return s, base, err
	}
	dir, base := filepath.Split(strings.TrimSuffix(out, ".parquet"))
	if dir == "" {
		dir = "."
	}
	s, err := NewSink(dir, base)
	return s, base, err
}

// splitOutput divides a remote -out URL into the prefix the shards go under
// and the base name they take.
//
// Parse rather than split on the last slash: the query string carries the
// store's configuration — endpoint, path-style addressing, region — and
// slicing the raw string puts all of it inside the object key. The resulting
// request then goes to the wrong host and returns a redirect naming an
// endpoint that was supplied all along.
func splitOutput(out string) (prefix, base string, err error) {
	u, err := url.Parse(out)
	if err != nil {
		return "", "", fmt.Errorf("output %q: %w", out, err)
	}
	p := strings.TrimSuffix(strings.Trim(u.Path, "/"), ".parquet")
	i := strings.LastIndex(p, "/")
	dir := ""
	base = p
	if i >= 0 {
		dir, base = p[:i], p[i+1:]
	}
	if base == "" {
		return "", "", fmt.Errorf("output %q names no file", out)
	}
	prefix = origin(u)
	if dir != "" {
		prefix += "/" + dir
	}
	if u.RawQuery != "" {
		prefix += "?" + u.RawQuery
	}
	return prefix, base, nil
}

func remote(prefix string) bool {
	if strings.HasPrefix(prefix, "file://") {
		return false
	}
	return strings.Contains(prefix, "://")
}

// origin is the URL up to its path: scheme and host, and the container in
// front of the host when the URL carries one. An abfss:// or wasbs:// URL
// names its container as userinfo (container@account.dfs.core.windows.net),
// and dropping it produces a location no reader can resolve.
func origin(u *url.URL) string {
	o := u.Scheme + "://"
	if u.User != nil {
		o += u.User.String() + "@"
	}
	return o + u.Host
}

// ── filesystem ────────────────────────────────────────────────────────

type fileSink struct {
	dir  string
	base string
}

func (f *fileSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName(f.base, n)
	p := filepath.Join(f.dir, name)
	w, err := createPrivate(p)
	if err != nil {
		return nil, "", err
	}
	return w, p, nil
}

// ── object store ──────────────────────────────────────────────────────

// blobSink streams each shard to the destination as it is written.
//
// The bytes go source → memory → cloud, once. Nothing lands on the source
// machine, which is worth more than the saved write: on a locked-down host the
// spare disk for a full copy of the table may simply not exist, and a
// protected column that never touches local storage cannot be recovered from
// it either.
type blobSink struct {
	bucket *blob.Bucket
	prefix string // key prefix inside the bucket
	origin string // scheme://[container@]host, for reporting the full URL back
	base   string
}

func newBlobSink(prefix, base string) (*blobSink, error) {
	u, err := url.Parse(prefix)
	if err != nil {
		return nil, fmt.Errorf("landed prefix %q: %w", prefix, err)
	}
	bucketURL, err := bucketURLFor(u)
	if err != nil {
		return nil, err
	}
	b, err := blob.OpenBucket(context.Background(), bucketURL)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", bucketURL, err)
	}
	return &blobSink{
		bucket: b, prefix: strings.Trim(u.Path, "/"),
		origin: origin(u), base: base,
	}, nil
}

// bucketURLFor is the URL gocloud opens for a destination. gocloud opens a
// bucket, not a path: the host is the bucket and whatever follows is a key
// prefix.
func bucketURLFor(u *url.URL) (string, error) {
	switch u.Scheme {
	case "abfss", "wasbs":
		return azureBucketURL(u)
	case "azblob":
		// The same credentials serve the driver's own scheme; the account
		// is whatever the URL or the environment already says.
		props, err := platformProps("ARTIO_ADLS_PROPS")
		if err != nil {
			return "", err
		}
		applyADLSProps(props, u.Query().Get("storage_account"))
	}
	bucketURL := u.Scheme + "://" + u.Host
	if q := u.RawQuery; q != "" {
		bucketURL += "?" + q
	} else if u.Scheme == "s3" {
		// The platform's own S3 properties — ARTIO_S3_PROPS, the same
		// endpoint, region and credentials the loader uses — rather than
		// the AWS SDK's environment alone, so a mirror on MinIO or any
		// S3-compatible store resolves without a region invented for it.
		props, err := platformProps("ARTIO_S3_PROPS")
		if err != nil {
			return "", err
		}
		bucketURL += s3QueryFromProps(props)
	}
	return bucketURL, nil
}

// platformProps reads ARTIO_S3_PROPS or ARTIO_ADLS_PROPS. Properties that
// carry a credential are read as every Artio secret is (secretenv): from
// NAME_FILE, and from the plain variable only under -allow-env-secrets or
// ARTIO_ALLOW_ENV_SECRETS=1. Properties with none (an endpoint, a region,
// path-style addressing) are configuration and are read as they are, the
// rule a DSN without a password follows elsewhere in the platform.
func platformProps(name string) (string, error) {
	if v := os.Getenv(name); v != "" && os.Getenv(name+secretenv.FileSuffix) == "" && !propsCarryCredential(v) {
		return v, nil
	}
	return secretenv.Get(name)
}

// propsCarryCredential reports whether a properties string names a
// credential: matched on the key, as artio-load's credentialKeyIn does.
func propsCarryCredential(raw string) bool {
	for k := range parseProps(raw) {
		k = strings.ToLower(k)
		for _, w := range []string{"secret", "session-token", "token", "password", "credential", ".key", "sas"} {
			if strings.Contains(k, w) {
				return true
			}
		}
	}
	return false
}

func (b *blobSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName(b.base, n)
	key := name
	if b.prefix != "" {
		key = path.Join(b.prefix, name)
	}
	w, err := b.bucket.NewWriter(context.Background(), key, nil)
	if err != nil {
		return nil, "", fmt.Errorf("create %s: %w", key, err)
	}
	return w, b.origin + "/" + key, nil
}

// shardName numbers the shards so they sort in written order and carry the run
// that produced them.
func shardName(base string, n int) string {
	if n == 0 {
		return base + ".parquet"
	}
	return fmt.Sprintf("%s-%05d.parquet", base, n)
}

// ── properties ────────────────────────────────────────────────────────

// parseProps reads ARTIO_S3_PROPS and ARTIO_ADLS_PROPS: a JSON object, or
// comma-separated k=v pairs. JSON first because a credential is not
// guaranteed to be comma-free, and splitting one on commas shreds it
// silently; the comma form stays because it is what most properties are
// written as. The same rule artio-load applies, so one Vault value serves
// both tools.
func parseProps(raw string) map[string]string {
	out := map[string]string{}
	add := func(k, v string) {
		if k = strings.TrimSpace(k); k != "" {
			out[k] = strings.TrimSpace(v)
		}
	}
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return out
	}
	if strings.HasPrefix(raw, "{") {
		var fromJSON map[string]string
		if err := json.Unmarshal([]byte(raw), &fromJSON); err == nil {
			for k, v := range fromJSON {
				add(k, v)
			}
			return out
		}
		// Malformed JSON is not a list of pairs either; the comma parser
		// finds nothing, which reports itself as a missing property.
	}
	for _, part := range strings.Split(raw, ",") {
		if k, v, ok := strings.Cut(part, "="); ok {
			add(k, v)
		}
	}
	return out
}

// s3QueryFromProps renders ARTIO_S3_PROPS (the iceberg-go property names)
// as the query gocloud's S3 opener reads, and puts the credentials where
// the AWS SDK looks for them if nothing is there already. Empty when there
// are no properties: the SDK's own environment then applies, which is
// right on a host with a role.
func s3QueryFromProps(props string) string {
	kv := parseProps(props)
	if len(kv) == 0 {
		return ""
	}
	q := url.Values{}
	region := kv["s3.region"]
	if region == "" {
		region = kv["client.region"]
	}
	if region == "" && kv["s3.endpoint"] != "" {
		region = "us-east-1" // an S3-compatible store does not care, and the SDK insists
	}
	if region != "" {
		q.Set("region", region)
	}
	if ep := kv["s3.endpoint"]; ep != "" {
		q.Set("endpoint", ep)
		if strings.HasPrefix(ep, "http://") {
			q.Set("disable_https", "true")
		}
	}
	if strings.EqualFold(kv["s3.path-style-access"], "true") {
		q.Set("use_path_style", "true")
	}
	if ak := kv["s3.access-key-id"]; ak != "" && os.Getenv("AWS_ACCESS_KEY_ID") == "" {
		os.Setenv("AWS_ACCESS_KEY_ID", ak)
		os.Setenv("AWS_SECRET_ACCESS_KEY", kv["s3.secret-access-key"])
		if tok := kv["s3.session-token"]; tok != "" {
			os.Setenv("AWS_SESSION_TOKEN", tok)
		}
	}
	if len(q) == 0 {
		return ""
	}
	return "?" + q.Encode()
}

// ── Azure ─────────────────────────────────────────────────────────────

// azureLocation is an abfss:// or wasbs:// URL taken apart:
// <scheme>://<container>@<account>.<domain>/<prefix>. The domain is the
// blob endpoint's, whichever endpoint the URL named: a hierarchical
// namespace account answers the Blob API at <account>.blob.core.windows.net,
// which is the API gocloud's driver speaks, and a location written with the
// dfs endpoint still resolves there.
type azureLocation struct {
	container string
	account   string
	host      string // as written: account.dfs.core.windows.net
	domain    string // for the driver: blob.core.windows.net; empty when the host is bare
	prefix    string
}

func parseAzureURL(u *url.URL) (azureLocation, error) {
	l := azureLocation{host: u.Hostname(), prefix: strings.Trim(u.Path, "/")}
	if u.User != nil {
		l.container = u.User.Username()
	}
	if l.container == "" {
		return l, fmt.Errorf("%s: no container; the form is %s://<container>@<account>.dfs.core.windows.net/<prefix>", u, u.Scheme)
	}
	l.account, l.domain, _ = strings.Cut(l.host, ".")
	if l.account == "" {
		return l, fmt.Errorf("%s: no storage account; the form is %s://<container>@<account>.dfs.core.windows.net/<prefix>", u, u.Scheme)
	}
	if rest, ok := strings.CutPrefix(l.domain, "dfs."); ok {
		l.domain = "blob." + rest
	}
	return l, nil
}

// azureBucketURL is the azblob:// URL gocloud opens for an abfss:// or
// wasbs:// destination: the container is the bucket, and the account and
// domain travel as the query parameters the driver accepts, so two sinks on
// different accounts in one process do not fight over an environment
// variable. The credentials are the one thing the driver takes only from
// the environment, and they are set once, from ARTIO_ADLS_PROPS.
func azureBucketURL(u *url.URL) (string, error) {
	l, err := parseAzureURL(u)
	if err != nil {
		return "", err
	}
	props, err := platformProps("ARTIO_ADLS_PROPS")
	if err != nil {
		return "", err
	}
	applyADLSProps(props, l.host)
	q := u.Query()
	if q.Get("storage_account") == "" {
		q.Set("storage_account", l.account)
	}
	if q.Get("domain") == "" && l.domain != "" {
		q.Set("domain", l.domain)
	}
	return "azblob://" + l.container + "?" + q.Encode(), nil
}

// adlsEnvFromProps maps ARTIO_ADLS_PROPS, in the iceberg-go names, onto the
// variables gocloud's Azure driver reads, for the account named by host
// (account.dfs.core.windows.net, or a bare account name). The driver takes
// the first of a shared key, a SAS token and a connection string, in that
// order, and otherwise the SDK's default credential: the AZURE_* service
// principal or a workload identity, which is what an absent ARTIO_ADLS_PROPS
// leaves in place.
//
//   - adls.auth.shared-key.account.name / .key
//   - adls.sas-token.<account>.dfs.core.windows.net, or a plain adls.sas-token
//   - adls.connection-string.<account>, or a plain adls.connection-string
//   - adls.client-id, the identity the default credential should take
func adlsEnvFromProps(kv map[string]string, host string) map[string]string {
	env := map[string]string{}
	if len(kv) == 0 {
		return env
	}
	account, _, _ := strings.Cut(host, ".")
	if name := kv["adls.auth.shared-key.account.name"]; name != "" && kv["adls.auth.shared-key.account.key"] != "" {
		env["AZURE_STORAGE_ACCOUNT"] = name
		env["AZURE_STORAGE_KEY"] = kv["adls.auth.shared-key.account.key"]
	}
	if sas := forAccount(kv, "adls.sas-token", host, account); sas != "" {
		env["AZURE_STORAGE_SAS_TOKEN"] = strings.TrimPrefix(sas, "?")
	}
	if cs := forAccount(kv, "adls.connection-string", host, account); cs != "" {
		env["AZURE_STORAGE_CONNECTION_STRING"] = cs
	}
	if id := kv["adls.client-id"]; id != "" {
		env["AZURE_CLIENT_ID"] = id
	}
	return env
}

// forAccount picks the value of a per-account property: keyed by the full
// host as iceberg-go keys SAS tokens, by the account alone as it keys
// connection strings, by either host's endpoint (dfs or blob), and last the
// bare key, which serves when there is only one account.
func forAccount(kv map[string]string, key, host, account string) string {
	if host != "" {
		if v := kv[key+"."+host]; v != "" {
			return v
		}
	}
	if account != "" {
		if v := kv[key+"."+account]; v != "" {
			return v
		}
		for k, v := range kv {
			if strings.HasPrefix(k, key+"."+account+".") && v != "" {
				return v
			}
		}
	}
	return kv[key]
}

var adlsOnce sync.Once

// applyADLSProps puts the credentials ARTIO_ADLS_PROPS names where the
// driver reads them, once per process and before the driver's own
// once-only read of the environment. What is already set in the
// environment stays: as for S3, a reference fills in, it does not override.
// The first destination opened chooses the account whose token or
// connection string applies; a process writing to several accounts under
// distinct SAS tokens needs a shared key or a service principal instead.
func applyADLSProps(props, host string) {
	adlsOnce.Do(func() {
		setUnset(adlsEnvFromProps(parseProps(props), host))
	})
}

// setUnset exports env where nothing is set. A shared key's name and key
// go together: the name the props carry belongs to the key the props
// carry, whatever AZURE_STORAGE_ACCOUNT the environment already names.
func setUnset(env map[string]string) {
	if key, ok := env["AZURE_STORAGE_KEY"]; ok {
		delete(env, "AZURE_STORAGE_KEY")
		name := env["AZURE_STORAGE_ACCOUNT"]
		delete(env, "AZURE_STORAGE_ACCOUNT")
		if os.Getenv("AZURE_STORAGE_KEY") == "" {
			os.Setenv("AZURE_STORAGE_ACCOUNT", name)
			os.Setenv("AZURE_STORAGE_KEY", key)
		}
	}
	if os.Getenv("AZURE_STORAGEBLOB_CONNECTIONSTRING") != "" {
		delete(env, "AZURE_STORAGE_CONNECTION_STRING")
	}
	for k, v := range env {
		if os.Getenv(k) == "" {
			os.Setenv(k, v)
		}
	}
}
