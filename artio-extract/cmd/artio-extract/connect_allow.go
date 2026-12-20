package main

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"

	"github.com/xogtatech/artio-connect/process"
)

// The connector allow-list.
//
// An executable in the connectors directory is run with the source's
// credential on its standard input. artio-connect can require it to be
// signed by a trusted key (ARTIO_CONNECTORS_TRUSTED_KEYS) and, on Linux,
// sandboxes it (see README.md); without trusted keys, who can write a file
// there can still read every credential a connector is given.
//
// ARTIO_CONNECTORS_ALLOW narrows that too, independently of signatures. It names a file of lines in
// sha256sum's format,
//
//	<sha256 hex>  <absolute path of the executable in the connectors directory>
//
// (`sha256sum ~/.artio/connectors/artio-connector-*` writes one), with blank
// lines and lines starting with '#' ignored. When it is set, every connector
// candidate in the directory must be listed under its own path with the
// SHA-256 of its current contents, or no connector is loaded at all and
// every connect command fails naming the ones refused. The check runs before
// any candidate is executed, so an unlisted file is never run, not even to
// ask what it provides.
//
// What it does not do: it is a check at load. Someone who can write the
// directory can still race a file's replacement between the check and its
// execution (signatures, which are checked again before each run and, on
// Linux, run the very file that was checked, close that), so the directory
// must stay writable only by the account that runs the platform. The
// allow-list catches a binary dropped in or swapped while nobody was looking;
// it does not make an untrusted directory safe.
const connectorsAllowEnv = "ARTIO_CONNECTORS_ALLOW"

// connectorCandidate mirrors artio-connect's process.Load: the files it
// would run. A file Load would ignore (a README, a checksum file) is not
// checked, because it is never executed.
var connectorCandidate = regexp.MustCompile(`^` + regexp.QuoteMeta(process.ExecutablePrefix) + `[a-z0-9][a-z0-9_-]*$`)

// readAllowList parses an allow-list file into path -> sha256 (lowercase hex).
func readAllowList(file string) (map[string]string, error) {
	f, err := os.Open(file) // #nosec G304 G703 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, fmt.Errorf("%s: %w", connectorsAllowEnv, err)
	}
	defer f.Close()
	allowed := map[string]string{}
	sc := bufio.NewScanner(f)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		sum, path, ok := strings.Cut(line, " ")
		path = strings.TrimPrefix(strings.TrimSpace(path), "*") // sha256sum -b marks binary mode with '*'
		sum = strings.ToLower(sum)
		if !ok || path == "" {
			return nil, fmt.Errorf("%s: %s line %d: want \"<sha256>  <path>\"", connectorsAllowEnv, file, n)
		}
		if b, err := hex.DecodeString(sum); err != nil || len(b) != sha256.Size {
			return nil, fmt.Errorf("%s: %s line %d: %q is not a SHA-256 in hex", connectorsAllowEnv, file, n, sum)
		}
		if !filepath.IsAbs(path) {
			return nil, fmt.Errorf("%s: %s line %d: %q is not an absolute path", connectorsAllowEnv, file, n, path)
		}
		allowed[filepath.Clean(path)] = sum
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("%s: %s: %w", connectorsAllowEnv, file, err)
	}
	return allowed, nil
}

// checkConnectorAllowList refuses the connectors directory unless every
// candidate in it is listed, with a matching digest, in the allow-list file.
// A directory that does not exist holds nothing to check.
func checkConnectorAllowList(dir, allowFile string) error {
	allowed, err := readAllowList(allowFile)
	if err != nil {
		return err
	}
	abs, err := filepath.Abs(dir)
	if err != nil {
		return err
	}
	entries, err := os.ReadDir(abs)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("connectors directory: %w", err)
	}
	var refused []error
	for _, e := range entries {
		name := e.Name()
		if runtime.GOOS == "windows" {
			if !strings.HasSuffix(strings.ToLower(name), ".exe") {
				continue
			}
			name = name[:len(name)-len(".exe")]
		}
		if !connectorCandidate.MatchString(name) {
			continue
		}
		path := filepath.Join(abs, e.Name())
		want, listed := allowed[path]
		if !listed {
			refused = append(refused, fmt.Errorf("connector %s is not in the allow-list %s", path, allowFile))
			continue
		}
		got, err := fileSHA256(path)
		if err != nil {
			refused = append(refused, fmt.Errorf("connector %s: %w", path, err))
			continue
		}
		if got != want {
			refused = append(refused, fmt.Errorf("connector %s has SHA-256 %s; the allow-list %s expects %s",
				path, got, allowFile, want))
		}
	}
	if len(refused) > 0 {
		return fmt.Errorf("%s: refusing the connectors directory, nothing loaded: %w",
			connectorsAllowEnv, errors.Join(refused...))
	}
	return nil
}

// fileSHA256 hashes what running path would run: a symbolic link is followed.
func fileSHA256(path string) (string, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
