// Package version is what a binary says it is.
//
// It exists because every chain-of-custody manifest this platform had ever
// written recorded `"tool_version": "dev"`. The field was there, the ldflags
// hook was there, and nothing set it — so a record could say which tool
// produced it and not which build, which is the half that matters when the
// question is whether a given run predates a fix.
//
// The value is stamped at link time by docs/install.sh. A binary built any
// other way says "dev", truthfully: an unstamped build really is a
// development build, and it is better for a manifest to say so than to
// guess at a number.
package version

import (
	"fmt"
	"runtime/debug"
)

// Version is set at link time:
//
//	-ldflags "-X github.com/xogtatech/artio-ingest/artio-obs/version.Version=v1.2.3"
var Version = "dev"

// Revision is the source revision, stamped the same way. Empty falls back to
// what the Go toolchain recorded in the binary, which is present for a build
// from a git checkout and absent for one from a tarball.
var Revision = ""

// String is what -version prints: enough for an operator to find the build.
func String(tool string) string {
	rev, dirty := Revision, ""
	if rev == "" {
		if info, ok := debug.ReadBuildInfo(); ok {
			for _, s := range info.Settings {
				switch s.Key {
				case "vcs.revision":
					rev = s.Value
				case "vcs.modified":
					if s.Value == "true" {
						dirty = " (modified)"
					}
				}
			}
		}
	}
	if len(rev) > 12 {
		rev = rev[:12]
	}
	if rev == "" {
		return fmt.Sprintf("%s %s", tool, Version)
	}

	return fmt.Sprintf("%s %s (%s)%s", tool, Version, rev, dirty)
}
