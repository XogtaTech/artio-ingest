// Package secretenv reads a secret named NAME from the file that NAME_FILE
// names, and refuses to read it from the environment variable NAME unless the
// operator has opted in.
//
// A file can be owned by the service user, mode 0400, and mounted from a
// secrets store: Docker and Kubernetes secrets and systemd's LoadCredential=
// all produce exactly that. An environment variable is readable by anything
// that can read the process environment (/proc/<pid>/environ for the same user
// or root, `docker inspect`, a crash reporter, a child process that inherits
// it) and it outlives the moment it was needed. So the file is the default and
// the variable is an opt-in:
//
//   - NAME_FILE set: the file is read in every mode. It must be a regular file
//     that group and other cannot read or write (on Windows: whose access
//     control list grants no other account read or write; see ReadFile).
//   - NAME set and NAME_FILE not: refused, with an error that names NAME, asks
//     for NAME_FILE and names the opt-in, unless -allow-env-secrets is given or
//     ARTIO_ALLOW_ENV_SECRETS=1 is in the environment. When opted in the value
//     is used, and a warning naming the variable (never the value) is written
//     once per variable.
//   - Both set: refused in every mode. The two disagreeing is a
//     misconfiguration, and picking one silently is how the wrong key gets used.
//
// -require-secret-files and ARTIO_REQUIRE_SECRET_FILES, which used to turn the
// refusal on, are still accepted and are now aliases of the default. When one
// of them is set together with the opt-in, the stricter wins and the variable
// is refused.
//
// The same switches and the same rule hold in Artio Keyring, Artio Custody,
// Artio Orchestra and Artio DR.
//
// What this cannot reach: a variable that a library or a child tool reads for
// itself. PGPASSWORD read by a Postgres driver, AWS_SECRET_ACCESS_KEY read by
// the AWS SDK inside the Iceberg client, the variables a JVM or a shell script
// reads: those never pass through here, and a deployment that sets them is
// trusting the environment whatever this package says.
package secretenv

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"sync"
)

// FileSuffix is appended to a variable's name to name the file that holds it.
const FileSuffix = "_FILE"

// MaxFileBytes bounds a secret file. A key, a token or a DSN is tens or
// hundreds of bytes; a file much larger than this is the wrong file.
const MaxFileBytes = 64 << 10

// The opt-in, and the old strict switch that is now the default.
const (
	AllowEnvFlag     = "allow-env-secrets"
	AllowEnvVar      = "ARTIO_ALLOW_ENV_SECRETS"
	RequireFilesFlag = "require-secret-files"
	RequireFilesVar  = "ARTIO_REQUIRE_SECRET_FILES"
)

// AllowEnvUsage and RequireFilesUsage are the flags' help text.
const (
	AllowEnvUsage = "accept a secret from its plain environment variable NAME, with a warning, " +
		"instead of requiring NAME_FILE (or " + AllowEnvVar + "=1); off by default"
	RequireFilesUsage = "secrets must come from NAME_FILE; this is the default, and the flag is " +
		"kept so existing deployments still start (wins over -" + AllowEnvFlag + ")"
)

// ErrBoth means a secret was given both as NAME and as NAME_FILE.
var ErrBoth = errors.New("secretenv: set either the variable or its _FILE form, not both")

// ErrPermissions means a secret file is readable or writable by group or other
// (on Windows, by an account its access control list should not name).
var ErrPermissions = errors.New("secretenv: secret file is accessible to group or other")

// ErrEnvRefused means a secret was supplied as a plain environment variable and
// the operator has not opted in to that.
var ErrEnvRefused = errors.New("secretenv: secrets are read from files by default")

// Env is where variables are read from. OS is the process environment; tests
// supply their own.
type Env interface {
	Lookup(name string) (string, bool)
}

type osEnv struct{}

func (osEnv) Lookup(name string) (string, bool) { return os.LookupEnv(name) }

// OS is the process environment.
var OS Env = osEnv{}

// MapEnv is an Env backed by a map, for tests and for callers that build an
// environment of their own.
type MapEnv map[string]string

// Lookup implements Env.
func (m MapEnv) Lookup(name string) (string, bool) { v, ok := m[name]; return v, ok }

// parseBool reads a switch: unset or empty is "not set"; 1, t, true, yes, on
// and 0, f, false, no, off are what they say; anything else is an error
// rather than a guess, because an operator who meant one thing should not
// find out from a breach that the process read the other.
func parseBool(env Env, name string) (value, set bool, err error) {
	v, ok := env.Lookup(name)
	v = strings.TrimSpace(v)
	if !ok || v == "" {
		return false, false, nil
	}
	switch strings.ToLower(v) {
	case "yes", "on":
		return true, true, nil
	case "no", "off":
		return false, true, nil
	}
	b, perr := strconv.ParseBool(v)
	if perr != nil {
		return false, false, fmt.Errorf("%s=%q is not a boolean; use 1 or 0", name, v)
	}
	return b, true, nil
}

// Strict resolves the mode from the two flags and the two variables: strict
// unless the environment form was allowed, and strict whenever files were
// required, so that of the two the stricter wins.
func Strict(env Env, allowFlag, requireFlag bool) (bool, error) {
	allow, _, err := parseBool(env, AllowEnvVar)
	if err != nil {
		return true, err
	}
	require, _, err := parseBool(env, RequireFilesVar)
	if err != nil {
		return true, err
	}
	if requireFlag || require {
		return true, nil
	}
	return !(allowFlag || allow), nil
}

// Source says where a secret came from.
type Source string

const (
	Unset Source = ""
	File  Source = "file"
	Var   Source = "env"
)

// Refusal is the error for a secret supplied as the variable name while the
// environment form is not allowed. It names the variable, the file form and
// the opt-in, and never the value.
func Refusal(name string) error {
	return fmt.Errorf("%w: %s is set in the environment; put the secret in a file owned by the "+
		"service user (mode 0400) and set %s%s to its path, or opt in to environment secrets "+
		"with -%s (or %s=1)", ErrEnvRefused, name, name, FileSuffix, AllowEnvFlag, AllowEnvVar)
}

// EnvWarning is the warning for a secret read from the variable name under
// the opt-in. It names the variable, never the value.
func EnvWarning(name string) string {
	return fmt.Sprintf("%s was read from the environment, where anything that can read this "+
		"process's environment can read it too; it was accepted only because -%s or %s is set; "+
		"set %s%s naming an owner-only file instead",
		name, AllowEnvFlag, AllowEnvVar, name, FileSuffix)
}

// Load returns the secret called name: the contents of the file named by
// name+FileSuffix, or the value of name when strict is false. Surrounding
// whitespace is trimmed. An unset secret returns nil, Unset and no error; the
// caller decides whether that is fatal.
func Load(env Env, name string, strict bool) ([]byte, Source, error) {
	path, fromFile := env.Lookup(name + FileSuffix)
	val, fromVar := env.Lookup(name)
	fromFile = fromFile && strings.TrimSpace(path) != ""
	fromVar = fromVar && val != ""
	switch {
	case fromFile && fromVar:
		return nil, Unset, fmt.Errorf("%w: %s and %s%s", ErrBoth, name, name, FileSuffix)
	case fromFile:
		b, err := ReadFile(strings.TrimSpace(path))
		if err != nil {
			return nil, Unset, fmt.Errorf("%s%s: %w", name, FileSuffix, err)
		}
		return b, File, nil
	case fromVar:
		if strict {
			return nil, Unset, Refusal(name)
		}
		return bytes.TrimSpace([]byte(val)), Var, nil
	}
	return nil, Unset, nil
}

// Warnings remembers which variables have been warned about, so each is
// warned about once per process however many times it is read.
type Warnings struct{ seen sync.Map }

// First reports whether name has not been seen before, and marks it seen.
func (w *Warnings) First(name string) bool {
	_, seen := w.seen.LoadOrStore(name, true)
	return !seen
}

// The process-wide mode, for code that reads a secret without a flag set of
// its own to consult: a library backend, a helper deep in a command.
var (
	modeMu   sync.Mutex
	modeSet  bool
	modeVal  bool
	modeErr  error
	warnings = &Warnings{}

	// WarnOut is where the opt-in warning goes. Standard error by default.
	WarnOut io.Writer = os.Stderr
)

// Configure sets the process-wide mode from the command's flags and the
// environment. A command calls it once, after parsing its flags. A process
// that never calls it gets the mode the environment alone gives, which is
// strict unless ARTIO_ALLOW_ENV_SECRETS is set.
func Configure(allowFlag, requireFlag bool) error {
	s, err := Strict(OS, allowFlag, requireFlag)
	modeMu.Lock()
	defer modeMu.Unlock()
	modeSet, modeVal, modeErr = true, s, err
	return err
}

// Mode returns the process-wide mode: whether the environment form is
// refused. Before Configure is called it is read from the environment each
// time, so nothing is fixed by an early read.
func Mode() (bool, error) {
	modeMu.Lock()
	defer modeMu.Unlock()
	if !modeSet {
		return Strict(OS, false, false)
	}
	return modeVal, modeErr
}

// AddFlags registers -allow-env-secrets and -require-secret-files on fs and
// returns the function that applies them, to be called after fs is parsed.
func AddFlags(fs *flag.FlagSet) func() error {
	allow := fs.Bool(AllowEnvFlag, false, AllowEnvUsage)
	require := fs.Bool(RequireFilesFlag, false, RequireFilesUsage)
	return func() error { return Configure(*allow, *require) }
}

// Get returns the secret called name from the process environment under the
// process-wide mode, as a string: "" when neither name nor name_FILE is set.
// A value read from the variable under the opt-in is warned about once.
func Get(name string) (string, error) {
	strict, err := Mode()
	if err != nil {
		return "", err
	}
	b, src, err := Load(OS, name, strict)
	if err != nil {
		return "", err
	}
	if src == Var && warnings.First(name) {
		fmt.Fprintf(WarnOut, "warning: %s\n", EnvWarning(name))
	}
	return string(b), nil
}

// Set reports whether a secret was supplied in either form, without reading it.
func Set(name string) bool {
	return os.Getenv(name) != "" || strings.TrimSpace(os.Getenv(name+FileSuffix)) != ""
}

// ReadFile reads a secret file, refusing one that is not a regular file or
// whose permissions let anyone but its owner read or write it. Symbolic links
// are followed, because that is how Kubernetes mounts a secret; the mode
// checked is the target's. On Unix that is the mode: nothing for group or
// other. On Windows, which has no mode bits, it is the file's access control
// list: no allow entry for an account other than the owner, the account
// running this process, LocalSystem or Administrators (owner_windows.go).
func ReadFile(path string) ([]byte, error) {
	f, err := os.Open(path) // #nosec G304 -- path is the value of the operator's <NAME>_FILE variable (Load); the file is refused below unless it is a regular file only its owner can read or write
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("secretenv: %s is not a regular file", path)
	}
	if err := checkOwnerOnly(f, fi, path); err != nil {
		return nil, err
	}
	if fi.Size() > MaxFileBytes {
		return nil, fmt.Errorf("secretenv: %s is %d bytes, more than a secret should be", path, fi.Size())
	}
	b, err := io.ReadAll(io.LimitReader(f, MaxFileBytes+1))
	if err != nil {
		return nil, err
	}
	if len(b) > MaxFileBytes {
		return nil, fmt.Errorf("secretenv: %s grew past %d bytes", path, MaxFileBytes)
	}
	return bytes.TrimSpace(b), nil
}
