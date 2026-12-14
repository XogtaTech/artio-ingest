package main

import (
	"fmt"
	"os"
	"strings"
	"sync"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// The source credential. A database DSN for the sql path, whatever a
// connector takes for the connect path; either way it carries the password.
//
// It is read as every Artio secret is (secretenv): from the owner-only file
// PARQ_DSN_FILE names, and from the plain variable PARQ_DSN only under
// -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1, with a warning. artio-run
// and the authoring API hand it over as PARQ_DSN_FILE. PARQ_DSN_PREVIOUS, the
// version before the last rotation, follows the same rule.
const (
	DSNEnv         = "PARQ_DSN"
	DSNPreviousEnv = "PARQ_DSN_PREVIOUS"
)

// dsnReference is what -dsn means when it is not given and the credential is
// in PARQ_DSN or PARQ_DSN_FILE. It is also what the manifest records.
const dsnReference = "${" + DSNEnv + "}"

// defaultDSN fills in -dsn from PARQ_DSN or PARQ_DSN_FILE when it was not
// given, so a caller can leave the flag off rather than name the reference.
func defaultDSN(flagValue string) string {
	if flagValue == "" && secretenv.Set(DSNEnv) {
		return dsnReference
	}
	return flagValue
}

// resolveDSN turns the -dsn flag into the connection string.
//
// Every ${NAME} (or $NAME) in it is a secret reference and is read through
// secretenv: NAME_FILE, or NAME only when opted in. Before this, the flag was
// expanded with os.ExpandEnv, which read any variable as it stood, so the
// DSN that carries the database password was the one secret on the platform
// the strict rule did not reach.
//
// A password written into the flag itself is refused the same way: a command
// line is readable by every user on the host for as long as the process
// lives (ps, /proc/<pid>/cmdline), and reaches shell history. Opted in, it is
// accepted with a warning. A DSN without a password (a sqlite path, a
// Postgres DSN whose password is in a passfile=) is configuration, not a
// secret, and is taken as it is.
func resolveDSN(driver, flagValue string) (string, error) {
	if err := applySecretMode(); err != nil {
		return "", err
	}
	strict, err := secretenv.Mode()
	if err != nil {
		return "", err
	}
	if dsnCarriesLiteralPassword(driver, flagValue) {
		if strict {
			return "", fmt.Errorf("%w: -dsn carries a password, which every user on this host can "+
				"read from the process table; put the DSN in a file owned by the service user "+
				"(mode 0400), set %s_FILE to its path and leave -dsn off (or pass -dsn '%s'), or "+
				"opt in with -%s (or %s=1)", secretenv.ErrEnvRefused, DSNEnv, dsnReference,
				secretenv.AllowEnvFlag, secretenv.AllowEnvVar)
		}
		warnDSNOnce.Do(func() {
			fmt.Fprintf(secretenv.WarnOut, "warning: -dsn carries a password on the command line, where "+
				"anything that can list this host's processes can read it; it was accepted only because "+
				"-%s or %s is set; set %s_FILE naming an owner-only file instead\n",
				secretenv.AllowEnvFlag, secretenv.AllowEnvVar, DSNEnv)
		})
	}
	// The previous version is read now, so that a refusal or an unreadable
	// file is reported before a connection is opened rather than discovered
	// in the middle of a rotation.
	if _, err := secretenv.Get(DSNPreviousEnv); err != nil {
		return "", err
	}
	var firstErr error
	dsn := os.Expand(flagValue, func(name string) string {
		v, err := secretenv.Get(name)
		if err != nil && firstErr == nil {
			firstErr = err
		}
		return v
	})
	if firstErr != nil {
		return "", firstErr
	}
	return dsn, nil
}

var warnDSNOnce sync.Once

// dsnSentinel stands in for a ${NAME} reference while a DSN is examined for a
// literal password. Letters only, so that every DSN parser here keeps it as
// it is.
const dsnSentinel = "artioDSNReference"

// dsnCarriesLiteralPassword reports whether the -dsn flag, as typed, holds a
// password rather than a reference to one.
//
// The references are replaced by a sentinel and the result is masked the way
// the manifest masks it. Nothing masked: no password. Something masked: if
// putting the sentinel back where each mask stands rebuilds the string, every
// password in it was a reference; otherwise one was typed in. A DSN whose
// password cannot be located (sanitizeDSN's redaction) counts as carrying one.
func dsnCarriesLiteralPassword(driver, flagValue string) bool {
	probe := os.Expand(flagValue, func(string) string { return dsnSentinel })
	masked := sanitizeDSN(driver, probe)
	if masked == probe {
		return false
	}
	return strings.ReplaceAll(masked, "***", dsnSentinel) != probe
}

// dsnSecret returns PARQ_DSN as secretenv reads it: from PARQ_DSN_FILE, or the
// plain variable when opted in.
func dsnSecret() (string, error) {
	if err := applySecretMode(); err != nil {
		return "", err
	}
	return secretenv.Get(DSNEnv)
}
