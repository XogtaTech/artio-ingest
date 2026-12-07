// scan-secrets reports credentials written into contract files.
//
//	scan-secrets [-ext yaml,yml,json] path...
//
// Exit 1 when anything is found, so a CI step fails the push. The report
// never repeats a value it found.
package main

import (
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-secrets/scan"

	// SNOOK_* variables are still honoured; see the package.
	_ "github.com/xogtatech/artio-ingest/artio-legacyenv"
)

func main() {
	ext := flag.String("ext", strings.Join(scan.Extensions, ","), "file extensions to scan in directories")
	quiet := flag.Bool("q", false, "print nothing when clean")
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "usage: scan-secrets [-ext yaml,yml,json] [-q] path...\n\n"+
			"Finds credentials written into contracts: literal values in credential fields,\n"+
			"passwords in connection URLs, and provider token formats. A line may be exempted\n"+
			"with a comment containing %q.\n", scan.Allow)
	}
	flag.Parse()
	if flag.NArg() == 0 {
		flag.Usage()
		os.Exit(2)
	}
	var exts []string
	for _, e := range strings.Split(*ext, ",") {
		if e = strings.TrimSpace(e); e != "" {
			if !strings.HasPrefix(e, ".") {
				e = "." + e
			}
			exts = append(exts, e)
		}
	}
	findings, err := scan.Paths(flag.Args(), exts)
	if err != nil {
		fmt.Fprintln(os.Stderr, "scan-secrets:", err)
		os.Exit(2)
	}
	for _, f := range findings {
		fmt.Println(f)
	}
	if len(findings) > 0 {
		fmt.Fprintf(os.Stderr, "scan-secrets: %d credential(s) found; a contract holds references, never values\n", len(findings))
		os.Exit(1)
	}
	if !*quiet {
		fmt.Println("scan-secrets: clean")
	}
}
