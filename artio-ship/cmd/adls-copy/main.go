// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Command adls-copy is the original Azure-only CLI, now superseded by artio-ship.
//
// This binary is kept for backward compatibility. All new development uses:
//
//	artio-ship --provider azure ...
package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	// SNOOK_* variables are still honoured; see the package.
	_ "github.com/xogtatech/artio-ingest/artio-legacyenv"
)

func main() {
	// Locate artio-ship in the same directory as this binary
	self, err := os.Executable()
	if err != nil {
		fmt.Fprintln(os.Stderr, "adls-copy: cannot locate executable:", err)
		os.Exit(1)
	}

	shipBin := filepath.Join(filepath.Dir(self), "artio-ship")
	if _, err := os.Stat(shipBin); err != nil {
		// Try PATH
		shipBin, err = exec.LookPath("artio-ship")
		if err != nil {
			fmt.Fprintln(os.Stderr,
				"adls-copy is superseded by artio-ship — install artio-ship and use:\n"+
					"  artio-ship --provider azure [flags]")
			os.Exit(1)
		}
	}

	// Translate old adls-copy flags to artio-ship equivalents
	args := translateArgs(os.Args[1:])
	args = append([]string{"--provider", "azure"}, args...)

	cmd := exec.Command(shipBin, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr

	if err := cmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			os.Exit(exitErr.ExitCode())
		}
		os.Exit(1)
	}
}

// translateArgs maps legacy adls-copy flags to artio-ship equivalents.
func translateArgs(args []string) []string {
	translated := make([]string, 0, len(args))
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "--storage-account" && i+1 < len(args):
			// --storage-account myaccount + --container mycontainer → --bucket myaccount/mycontainer
			// handled below when we see --container
			translated = append(translated, "__STORAGE_ACCOUNT__", args[i+1])
			i++
		case arg == "--container" && i+1 < len(args):
			// Replace __STORAGE_ACCOUNT__ placeholder
			account := ""
			for j, t := range translated {
				if t == "__STORAGE_ACCOUNT__" {
					account = translated[j+1]
					translated = append(translated[:j], translated[j+2:]...)
					break
				}
			}
			if account != "" {
				translated = append(translated, "--bucket", account+"/"+args[i+1])
			} else {
				translated = append(translated, "--bucket", "/"+args[i+1])
			}
			i++
		case strings.HasPrefix(arg, "--storage-account="):
			account := strings.TrimPrefix(arg, "--storage-account=")
			translated = append(translated, "__STORAGE_ACCOUNT__", account)
		case strings.HasPrefix(arg, "--container="):
			container := strings.TrimPrefix(arg, "--container=")
			account := ""
			for j, t := range translated {
				if t == "__STORAGE_ACCOUNT__" {
					account = translated[j+1]
					translated = append(translated[:j], translated[j+2:]...)
					break
				}
			}
			translated = append(translated, "--bucket", account+"/"+container)
		default:
			translated = append(translated, arg)
		}
	}
	// Remove any remaining placeholder
	result := make([]string, 0, len(translated))
	for i := 0; i < len(translated); i++ {
		if translated[i] == "__STORAGE_ACCOUNT__" {
			i++ // skip value too
			continue
		}
		result = append(result, translated[i])
	}
	return result
}
