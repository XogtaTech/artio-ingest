package runner

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// childSecrets are the variables through which artio-run hands its children
// a credential it resolved: the source DSN (artio-extract), the catalog
// properties (artio-load) and the transfer credential (artio-ship).
//
// None of them reaches a child as the variable itself. The children read
// every secret as artio-secrets' secretenv does — from the owner-only file
// NAME_FILE names, and from the plain variable only when the operator opted
// in — so a value handed over as NAME would be refused, and a value in a
// child's environment is readable from /proc/<pid>/environ, by a crash
// reporter, and by whatever that child starts in turn.
var childSecrets = map[string]bool{
	"PARQ_DSN":                true,
	"PARQ_DSN_PREVIOUS":       true,
	"PUSHPARQ_CATALOG_PROPS":  true,
	"CLOUDCOPY_AUTH":          true,
	"CLOUDCOPY_AUTH_PREVIOUS": true,
}

// secretFileEnv rewrites each NAME=value in env that names a child secret as
// NAME_FILE=path, with the value written to a file only this user can read,
// in a directory only this user can enter. Everything else passes through.
// The caller runs cleanup once the child has exited; it removes the files.
//
// The files live in the system temporary directory rather than the run
// directory, which can be shared storage and outlives the run.
func secretFileEnv(env []string) (out []string, cleanup func(), err error) {
	cleanup = func() {}
	var dir string
	for _, kv := range env {
		name, value, ok := strings.Cut(kv, "=")
		if !ok || !childSecrets[name] {
			out = append(out, kv)
			continue
		}
		if dir == "" {
			if dir, err = os.MkdirTemp("", "artio-run-secrets-"); err != nil {
				return nil, func() {}, fmt.Errorf("handing %s to the step: %w", name, err)
			}
			d := dir
			cleanup = func() { os.RemoveAll(d) }
			// MkdirTemp makes it 0700 on Unix already; said again so that a
			// umask or a platform default cannot widen it.
			if err := os.Chmod(dir, 0o700); err != nil { // #nosec G302 -- dir is the MkdirTemp directory that holds the step's secret files; Chmod re-asserts 0700 in case a platform default left it wider
				cleanup()
				return nil, func() {}, fmt.Errorf("handing %s to the step: %w", name, err)
			}
		}
		path := filepath.Join(dir, strings.ToLower(name))
		if err := writeOwnerOnly(path, value); err != nil {
			cleanup()
			return nil, func() {}, fmt.Errorf("handing %s to the step: %w", name, err)
		}
		out = append(out, name+"_FILE="+path)
	}
	return out, cleanup, nil
}

// writeOwnerOnly creates path, mode 0600, and writes value to it. O_EXCL: the
// directory is new and private, so a file already there is not ours.
func writeOwnerOnly(path, value string) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600) // #nosec G304 -- path is <MkdirTemp dir>/<lower-cased secret name>, built in stepEnv; O_EXCL with mode 0600, so it never opens an existing file
	if err != nil {
		return err
	}
	if _, err := f.WriteString(value); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// stepEnv is a child's environment: this process's, with the step's own
// variables added and its secrets handed over as files (secretFileEnv). A
// secret the step sets replaces any NAME or NAME_FILE inherited from this
// process, so that the child is never given both forms and refuses to start.
func stepEnv(base, extra []string) ([]string, func(), error) {
	converted, cleanup, err := secretFileEnv(extra)
	if err != nil {
		return nil, cleanup, err
	}
	set := map[string]bool{}
	for _, kv := range extra {
		if name, _, ok := strings.Cut(kv, "="); ok && childSecrets[name] {
			set[name] = true
			set[name+"_FILE"] = true
		}
	}
	env := make([]string, 0, len(base)+len(converted))
	for _, kv := range base {
		if name, _, _ := strings.Cut(kv, "="); set[name] {
			continue
		}
		env = append(env, kv)
	}
	return append(env, converted...), cleanup, nil
}
