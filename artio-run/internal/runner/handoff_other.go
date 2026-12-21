//go:build !unix && !windows

package runner

import "os"

// newHandoff: this platform cannot hand an open file to a child.
func newHandoff(*os.File) (*handoff, error) { return nil, nil }
