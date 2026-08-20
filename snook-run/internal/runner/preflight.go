package runner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"github.com/XogtaTech/snook-run/internal/contract"
)

// preflightDestination asks the catalog whether the table this run commits to
// exists, before the extract writes anything.
//
// It exists because of a run that took 196 seconds and wrote 24GB of Parquet
// across 183 shards, and then failed with:
//
//	load table raw.card_txn: NoSuchTableException: Table does not exist
//
// The same question, asked of the same catalog through the same binary, is
// answered in 69 milliseconds. Nothing about the extract could have changed the
// answer: whether the destination exists is knowable before a byte is read, and
// discovering it afterwards costs the whole run.
//
// It is a refusal rather than a warning because there is nothing useful to do
// with the extract's output once the answer is no — the files are staged
// against a table that will not accept them.
//
// Deliberately not a schema check. Whether the columns match is snook-load's
// business and it has the manifest to compare against; asking here would be a
// second implementation of a comparison that already exists, and a second
// chance for the two to disagree.
func preflightDestination(c *contract.Contract, opts Options) error {
	// Only a catalog table can be missing. A files destination is a prefix, and
	// a prefix that does not exist is created by writing to it.
	if c.Destination.Table == "" || c.Destination.Catalog.URI == "" {
		return nil
	}
	// The contract already says the table may be created, so its absence is
	// not a problem and asking gains nothing.
	if c.Destination.CreateIfAbsent {
		return nil
	}

	props, err := contract.ResolveRef(c.Destination.Catalog.PropsRef)
	if err != nil && c.Destination.Catalog.PropsRef != "" {
		return err
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	cmd := exec.CommandContext(ctx, bin(opts, "snook-load"), "catalog",
		"-catalog-provider", c.Destination.Catalog.Provider,
		"-catalog-uri", c.Destination.Catalog.URI,
		"-table", c.Destination.Table)
	if props != "" {
		cmd.Env = append(cmd.Environ(), "PUSHPARQ_CATALOG_PROPS="+props)
	}
	out, err := cmd.Output()
	if err != nil {
		// Exit 2 is snook-load saying it did not understand the request, which
		// is what an older binary without the catalog verb does. Not being able
		// to ask is not the same as being told no, and failing every run
		// against a version skew would be worse than the gap this closes.
		var ee *exec.ExitError
		if errors.As(err, &ee) && ee.ExitCode() == 2 {
			return nil
		}
		// A catalog that cannot be reached is the other precondition worth
		// knowing before the extract runs, and for the same reason.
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
	if err := json.Unmarshal(out, &got); err != nil {
		// An answer we cannot read is not an answer we should act on, and it is
		// not worth failing a run over either.
		return nil
	}
	if !got.Exists {
		return fmt.Errorf(
			"destination table %s does not exist and destination.create_if_absent "+
				"is not set: add it to the contract, or create the table first. "+
				"Checked before the extract so this costs a second rather than "+
				"the whole run", c.Destination.Table)
	}
	return nil
}

// exitStderr returns what a failed command wrote to stderr, when there is any.
func exitStderr(err error) []byte {
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.Stderr
	}
	return nil
}
