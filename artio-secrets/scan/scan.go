// Package scan finds credentials that have been written into a contract.
//
// A contract carries references, never values. This is the check that says
// so mechanically: it reads contract files — YAML and JSON — and reports a
// field that holds a literal where a reference belongs, a connection URL
// with a password in it, and the token formats the major providers issue.
// It runs in CI on every push and inside `artio-run validate`, so a secret
// pasted into a contract is refused before it is committed and again
// before it is run.
//
// It is deliberately narrow. A generic entropy scan flags every fingerprint
// and hash in a contract and teaches people to ignore it; this one flags
// the shapes that are credentials and nothing else.
package scan

import (
	"bufio"
	"bytes"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-secrets"
)

// Finding is one credential-shaped value.
type Finding struct {
	File string
	Line int
	// Rule names what matched: credential-field, url-userinfo, aws-access-key,
	// private-key, jwt, vault-token, github-token, azure-sas, slack-token.
	Rule string
	// Excerpt shows the field and the first characters of the value, never
	// the value itself: a scanner's report must not be a second copy of the
	// secret.
	Excerpt string
}

func (f Finding) String() string {
	return fmt.Sprintf("%s:%d: %s: %s", f.File, f.Line, f.Rule, f.Excerpt)
}

// Allow is the marker that exempts a line: a comment containing
// "secrets:allow", for the fixture that genuinely holds a fake value.
const Allow = "secrets:allow"

var (
	// A YAML `key: value` or JSON `"key": "value"` line. Whether the key
	// names a credential is decided by credentialKey, on whole segments, so
	// author_npi and tokenization do not count and password_hash does.
	fieldRE = regexp.MustCompile(`^\s*"?([A-Za-z][A-Za-z0-9_.-]*)"?\s*[:=]\s*(.+?)\s*,?\s*$`)
	// scheme://user:password@host
	userinfoRE = regexp.MustCompile(`[a-zA-Z][a-zA-Z0-9+.-]*://([^/\s:@"']+):([^@\s"']+)@`)
	// Provider token formats.
	tokenRules = []struct {
		rule string
		re   *regexp.Regexp
	}{
		{"aws-access-key", regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b`)},
		{"private-key", regexp.MustCompile(`-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----`)},
		{"jwt", regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`)},
		{"vault-token", regexp.MustCompile(`\bhv[sb]\.[A-Za-z0-9_-]{20,}`)},
		{"github-token", regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{30,}\b`)},
		{"azure-sas", regexp.MustCompile(`[?&]sig=[A-Za-z0-9%+/=]{20,}`)},
		{"slack-token", regexp.MustCompile(`\bxox[abpr]-[A-Za-z0-9-]{10,}`)},
		{"google-api-key", regexp.MustCompile(`\bAIza[0-9A-Za-z_-]{35}\b`)},
	}
	envNameRE     = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)
	placeholderRE = regexp.MustCompile(`^(?:\$\{[^}]*\}|\$[A-Z_][A-Z0-9_]*|<[^>]*>|CHANGEME[A-Za-z0-9_-]*|TODO.*|null|~|""|''|"?\{\{.*\}\}"?)$`)
)

// Bytes scans one document.
func Bytes(name string, data []byte) []Finding {
	var out []Finding
	sc := bufio.NewScanner(bytes.NewReader(data))
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	n := 0
	for sc.Scan() {
		n++
		line := sc.Text()
		if strings.Contains(line, Allow) {
			continue
		}
		body := stripComment(line)
		if m := fieldRE.FindStringSubmatch(body); m != nil && credentialKey(m[1]) {
			key, val := m[1], unquote(m[2])
			if f, ok := checkField(key, val); !ok {
				out = append(out, Finding{File: name, Line: n, Rule: "credential-field", Excerpt: key + ": " + f})
			}
		}
		if m := userinfoRE.FindStringSubmatch(body); m != nil && !placeholderRE.MatchString(m[2]) {
			out = append(out, Finding{File: name, Line: n, Rule: "url-userinfo", Excerpt: "://" + m[1] + ":" + peek(m[2]) + "@"})
		}
		for _, r := range tokenRules {
			if loc := r.re.FindStringIndex(body); loc != nil {
				out = append(out, Finding{File: name, Line: n, Rule: r.rule, Excerpt: peek(body[loc[0]:loc[1]])})
			}
		}
	}
	return out
}

// credentialKey reports whether a field name is one a credential is kept
// under. It looks at whole segments of the name — split on _, - and . —
// so "auth" matches auth, auth_ref and basic_auth, and does not match
// author or authority; "token" matches token and api_token and not
// tokenization or js-tokens.
func credentialKey(key string) bool {
	segs := strings.FieldsFunc(strings.ToLower(key), func(r rune) bool { return r == '_' || r == '-' || r == '.' })
	for i, s := range segs {
		switch s {
		case "password", "passwd", "pwd", "secret", "token", "credential", "credentials", "dsn", "auth", "apikey", "sas", "passphrase":
			return true
		case "key":
			if i > 0 {
				switch segs[i-1] {
				case "api", "access", "private", "secret", "signing", "encryption":
					return true
				}
			}
		}
	}
	return false
}

// checkField decides whether a credential-named field holds something it
// should not. It returns the redacted value and whether it is acceptable.
func checkField(key, val string) (string, bool) {
	lk := strings.ToLower(key)
	switch {
	case val == "":
		return "", true
	case placeholderRE.MatchString(val):
		return val, true
	case strings.HasSuffix(lk, "_ref") || strings.HasSuffix(lk, "ref"):
		// A reference field may hold a reference and nothing else.
		return peek(val), secrets.IsRef(val)
	case strings.HasSuffix(lk, "_env") || strings.HasSuffix(lk, "_var") || strings.HasSuffix(lk, "_file"):
		// The name of a variable or a file, not its contents.
		return peek(val), envNameRE.MatchString(val) || strings.HasPrefix(val, "/") || strings.HasPrefix(val, "~") || strings.HasPrefix(val, "./")
	case secrets.IsRef(val):
		return peek(val), true
	case strings.HasSuffix(lk, "_mode") || strings.HasSuffix(lk, "_type") || strings.HasSuffix(lk, "_method") ||
		strings.HasSuffix(lk, "_role") || strings.HasSuffix(lk, "_enabled") || strings.HasSuffix(lk, "_required") ||
		strings.HasSuffix(lk, "_columns") || strings.HasSuffix(lk, "_column") || lk == "auth" && isWord(val):
		// auth: mtls, credential_type: approle — a choice, not a credential.
		return peek(val), true
	case isBool(val) || isNumber(val):
		return val, true
	}
	return peek(val), false
}

func isWord(v string) bool {
	for _, c := range v {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '_' || c == '-') {
			return false
		}
	}
	return len(v) <= 24
}

func isBool(v string) bool {
	switch strings.ToLower(v) {
	case "true", "false", "yes", "no", "on", "off":
		return true
	}
	return false
}

func isNumber(v string) bool {
	if v == "" {
		return false
	}
	for _, c := range v {
		if !(c >= '0' && c <= '9' || c == '.' || c == '-') {
			return false
		}
	}
	return true
}

func stripComment(line string) string {
	// A # that is not inside quotes starts a YAML comment.
	inQ := byte(0)
	for i := 0; i < len(line); i++ {
		c := line[i]
		switch {
		case inQ != 0 && c == inQ:
			inQ = 0
		case inQ == 0 && (c == '"' || c == '\''):
			inQ = c
		case inQ == 0 && c == '#' && (i == 0 || line[i-1] == ' ' || line[i-1] == '\t'):
			return line[:i]
		}
	}
	return line
}

func unquote(v string) string {
	v = strings.TrimSpace(v)
	if len(v) >= 2 && (v[0] == '"' && v[len(v)-1] == '"' || v[0] == '\'' && v[len(v)-1] == '\'') {
		return v[1 : len(v)-1]
	}
	return v
}

// peek shows enough of a value to find it and not enough to use it.
func peek(v string) string {
	if len(v) <= 4 {
		return strings.Repeat("*", len(v))
	}
	return v[:3] + "…(" + fmt.Sprint(len(v)) + " chars)"
}

// Extensions are the file types scanned by default.
var Extensions = []string{".yaml", ".yml", ".json"}

// SkipDirs are never descended into.
var SkipDirs = map[string]bool{".git": true, "node_modules": true, ".venv": true, "venv": true, "vendor": true, "dist": true, "__pycache__": true, ".claude": true}

// Paths scans files and directories. Directories are walked for Extensions.
func Paths(paths []string, exts []string) ([]Finding, error) {
	if len(exts) == 0 {
		exts = Extensions
	}
	want := map[string]bool{}
	for _, e := range exts {
		want[strings.ToLower(e)] = true
	}
	var out []Finding
	seen := map[string]bool{}
	scanFile := func(p string) error {
		if seen[p] {
			return nil
		}
		seen[p] = true
		b, err := os.ReadFile(p) // #nosec G304 -- p is a path given on the scan-secrets command line or a file WalkDir found under one (SkipDirs pruned); read only, to report credential-shaped values
		if err != nil {
			return err
		}
		out = append(out, Bytes(p, b)...)
		return nil
	}
	for _, p := range paths {
		fi, err := os.Stat(p)
		if err != nil {
			return nil, err
		}
		if !fi.IsDir() {
			if err := scanFile(p); err != nil {
				return nil, err
			}
			continue
		}
		err = filepath.WalkDir(p, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if d.IsDir() {
				if path != p && SkipDirs[d.Name()] {
					return filepath.SkipDir
				}
				return nil
			}
			if want[strings.ToLower(filepath.Ext(path))] {
				return scanFile(path)
			}
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].File != out[j].File {
			return out[i].File < out[j].File
		}
		return out[i].Line < out[j].Line
	})
	return out, nil
}
