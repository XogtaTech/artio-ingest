// artio-extract verify: re-checks a manifest's claims — output file digests
// (single file or every part), the manifest's own self hash, and the chain
// link to a previous manifest, or with -chain every link of a sequence
// (verify_chain.go). Chain-of-custody is only as good as the ability to audit
// it; this is the audit.
package main

import (
	"flag"
	"fmt"
	"os"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

func runVerify(args []string) int {
	fs := flag.NewFlagSet("verify", flag.ExitOnError)
	mpath := fs.String("manifest", "", "manifest to verify")
	prev := fs.String("prev-manifest", "", "expected previous manifest (verifies the chain link)")
	chain := fs.Bool("chain", false,
		"verify a sequence end to end: the argument is artio-run's state directory for one\n"+
			"contract (<state>/<contract>), or manifests, oldest first. Checks the manifests\n"+
			"and their links, not the data files")
	// The one command here with arguments of its own, and its flags may come
	// after them.
	var paths []string
	for {
		if err := fs.Parse(args); err != nil {
			return 2
		}
		if fs.NArg() == 0 {
			break
		}
		paths, args = append(paths, fs.Arg(0)), fs.Args()[1:]
	}
	if !*chain && len(paths) > 0 {
		fmt.Fprintf(os.Stderr, "verify: unexpected argument %q (name a manifest with -manifest, or a sequence with -chain)\n", paths[0])
		return 2
	}
	if *chain {
		if *mpath != "" || *prev != "" || len(paths) == 0 {
			fmt.Fprintln(os.Stderr, "verify -chain takes a contract's state directory or manifests, oldest first, and no other flag")
			return 2
		}
		return runVerifyChain(paths)
	}
	if *mpath == "" {
		fmt.Fprintln(os.Stderr, "verify requires -manifest")
		return 2
	}

	m, err := manifest.Load(*mpath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "load: %v\n", err)
		return 1
	}
	failures := 0
	check := func(name string, ok bool, detail string) {
		if ok {
			fmt.Printf("  ok    %s\n", name)
		} else {
			fmt.Printf("  FAIL  %s: %s\n", name, detail)
			failures++
		}
	}

	// 1. Self hash, over the document's own bytes (manifest.SelfHash).
	raw, err := os.ReadFile(*mpath) // #nosec G304 -- the -manifest flag, already read by manifest.Load above; read-only, to hash
	if err != nil {
		fmt.Fprintf(os.Stderr, "load: %v\n", err)
		return 1
	}
	if claimed, self, err := manifest.SelfHash(raw); err != nil {
		check("manifest self hash", false, err.Error())
	} else {
		check("manifest self hash", self == claimed,
			fmt.Sprintf("recomputed %s != recorded %s (manifest edited)", self, claimed))
	}

	// 2. Output digests.
	if len(m.Output.Parts) > 0 {
		for _, p := range m.Output.Parts {
			d, size, err := manifest.FileSHA256(p.Path)
			switch {
			case err != nil:
				check("part "+p.Path, false, err.Error())
			case d != p.SHA256:
				check("part "+p.Path, false, "content digest mismatch")
			case size != p.Bytes:
				check("part "+p.Path, false, fmt.Sprintf("size %d != recorded %d", size, p.Bytes))
			default:
				check("part "+p.Path, true, "")
			}
		}
		check("combined parts digest", manifest.CombinedDigest(m.Output.Parts) == m.Output.SHA256, "set digest mismatch")
	} else if m.Output.Path != "" {
		d, size, err := manifest.FileSHA256(m.Output.Path)
		switch {
		case err != nil:
			check("output "+m.Output.Path, false, err.Error())
		case d != m.Output.SHA256:
			check("output "+m.Output.Path, false, "content digest mismatch")
		case size != m.Output.Bytes:
			check("output "+m.Output.Path, false, fmt.Sprintf("size %d != recorded %d", size, m.Output.Bytes))
		default:
			check("output "+m.Output.Path, true, "")
		}
	}

	// 3. Chain link.
	if *prev != "" {
		if m.Chain.PrevManifestSHA256 == "" {
			detail := "manifest records no previous manifest"
			if m.Chain.Status != "" {
				detail += " (chain status " + statusText(m) + ")"
			}
			check("chain link", false, detail)
		} else {
			d, _, err := manifest.FileSHA256(*prev)
			if err != nil {
				check("chain link", false, err.Error())
			} else {
				check("chain link", d == m.Chain.PrevManifestSHA256,
					"previous manifest digest does not match the recorded link")
			}
		}
	}

	if m.Chain.Status == manifest.ChainBreak {
		fmt.Printf("  note  this manifest records a chain %s\n", statusText(m))
	}

	if failures > 0 {
		fmt.Printf("verify: %d FAILURE(S)\n", failures)
		return 1
	}
	fmt.Println("verify: all checks passed")
	return 0
}
