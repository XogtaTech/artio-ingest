package runner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// preflightDestination refuses before the extract runs if the destination table
// is missing or the catalog is unreachable. Not a schema check — that is
// artio-load's job. See docs/design-decisions.md.
func preflightDestination(c *contract.Contract, opts Options) error {
	// A files destination is a prefix; writing to it creates it.
	if c.Destination.Table == "" || c.Destination.Catalog.URI == "" {
		return nil
	}
	if c.Destination.CreateIfAbsent {
		return nil
	}

	props, err := contract.CatalogProps(context.Background(), c.Destination.Catalog)
	if err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- artio-load under -bin-dir or on PATH (bin); the fixed catalog subcommand with -flag value pairs from the contract's destination, no shell
	cmd := exec.CommandContext(ctx, bin(opts, "artio-load"), "catalog", // #nosec G204 -- artio-load under -bin-dir or on PATH (bin); fixed catalog subcommand, each contract value passed as its flag's value (Go flag package), no shell
		"-catalog-provider", c.Destination.Catalog.Provider,
		"-catalog-uri", c.Destination.Catalog.URI,
		"-table", c.Destination.Table)
	if props != "" {
		env, cleanup, err := stepEnv(cmd.Environ(), []string{"PUSHPARQ_CATALOG_PROPS=" + props})
		if err != nil {
			return err
		}
		defer cleanup()
		cmd.Env = env
	}
	out, err := cmd.Output()
	if err != nil {
		// Exit 2: artio-load predates the catalog verb. Not being able to ask
		// is not being told no.
		var ee *exec.ExitError
		if errors.As(err, &ee) && ee.ExitCode() == 2 {
			return nil
		}
		detail := strings.TrimSpace(string(exitStderr(err)))
		if detail == "" {
			detail = err.Error()
		}
		return fmt.Errorf(
			"destination catalog %s is not answering, so this run would extract "+
				"into a table it cannot reach: %s",
			c.Destination.Catalog.URI, detail)
	}

	var got struct {
		Table  string `json:"table"`
		Exists bool   `json:"exists"`
	}
	// An answer we cannot read is not one to act on, nor to fail a run over.
	if err := json.Unmarshal(out, &got); err != nil {
		return nil
	}
	if !got.Exists {
		return fmt.Errorf(
			"destination table %s does not exist and destination.create_if_absent "+
				"is not set: add it to the contract, or create the table first",
			c.Destination.Table)
	}
	return nil
}

// exitStderr returns a failed command's stderr, if any.
func exitStderr(err error) []byte {
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.Stderr
	}
	return nil
}
