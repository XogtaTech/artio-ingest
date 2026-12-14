//go:build !windows

package secretenv

import (
	"fmt"
	"os"
)

// checkOwnerOnly refuses a secret file whose mode lets group or other read,
// write or execute it.
func checkOwnerOnly(_ *os.File, fi os.FileInfo, path string) error {
	if perm := fi.Mode().Perm(); perm&0o077 != 0 {
		return fmt.Errorf("%w: %s is mode %04o; make it 0400 or 0600 and owned by "+
			"the service user (Kubernetes: defaultMode 0400; Docker Compose secrets: "+
			"mode 0400; systemd LoadCredential= already does this)", ErrPermissions, path, perm)
	}
	return nil
}
