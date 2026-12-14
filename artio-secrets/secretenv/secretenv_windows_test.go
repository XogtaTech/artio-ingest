//go:build windows

package secretenv

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

// icacls changes a file's ACL the way an operator would.
func icacls(t *testing.T, args ...string) {
	t.Helper()
	out, err := exec.Command("icacls", args...).CombinedOutput()
	if err != nil {
		t.Fatalf("icacls %v: %v\n%s", args, err, out)
	}
}

// A file in the user's own temporary directory inherits an ACL that names
// only the user, SYSTEM and Administrators: owner-only.
func TestOwnerOnlyACLAccepted(t *testing.T) {
	p := secretFile(t, "s3cret\n", 0o600)
	b, src, err := Load(MapEnv{"K_FILE": p}, "K", true)
	if err != nil || string(b) != "s3cret" || src != File {
		t.Fatalf("Load = %q, %s, %v", b, src, err)
	}
}

// Read access for another account is refused, and the error names it.
func TestSharedACLRefused(t *testing.T) {
	for _, c := range []struct{ sid, name string }{
		{"*S-1-1-0", "Everyone"},
		{"*S-1-5-32-545", "Users"},
		{"*S-1-5-11", "Authenticated Users"},
	} {
		t.Run(c.name, func(t *testing.T) {
			p := secretFile(t, "a", 0o600)
			icacls(t, p, "/grant", c.sid+":R")
			_, _, err := Load(MapEnv{"K_FILE": p}, "K", true)
			if !errors.Is(err, ErrPermissions) {
				t.Fatalf("err = %v, want ErrPermissions", err)
			}
			if !strings.Contains(err.Error(), c.name) || !strings.Contains(err.Error(), "icacls") {
				t.Errorf("the refusal should name %s and say how to fix it: %v", c.name, err)
			}
		})
	}
}

// The fix the refusal suggests is accepted.
func TestSuggestedFixAccepted(t *testing.T) {
	p := secretFile(t, "a", 0o600)
	icacls(t, p, "/grant", "*S-1-1-0:R")
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		t.Fatal(err)
	}
	icacls(t, p, "/inheritance:r", "/grant:r", "*"+user.User.Sid.String()+":R")
	icacls(t, p, "/remove:g", "*S-1-1-0")
	if _, _, err := Load(MapEnv{"K_FILE": p}, "K", true); err != nil {
		t.Fatalf("after the suggested icacls: %v", err)
	}
	// Leave it removable for t.TempDir's cleanup.
	icacls(t, p, "/grant", "*"+user.User.Sid.String()+":F")
	_ = os.Remove(p)
}
