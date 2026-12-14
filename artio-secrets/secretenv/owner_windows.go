//go:build windows

package secretenv

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Windows has no mode bits: os.FileMode reports 0666 or 0444 whatever the
// file's access control list says. Owner-only is read from the ACL instead.
//
// The file is refused when its DACL is missing or empty-but-null (which grants
// everyone everything), when it holds an allow entry of a kind this check
// does not understand, or when an allow entry that applies to the file gives
// anyone outside these accounts read, write or permission-changing access:
//
//   - the file's owner, and OWNER RIGHTS;
//   - the account this process runs as (an elevated administrator's files are
//     owned by the Administrators group, not by the account);
//   - LocalSystem and the built-in Administrators group, which can read any
//     file on the machine whatever its ACL says, as root can on Unix.
//
// Deny entries only take access away, so they are not inspected.

// secretAccess is what another account must not have: read or write the
// contents, or rewrite the ACL or the owner to give itself either.
const secretAccess = windows.FILE_READ_DATA | windows.FILE_WRITE_DATA | windows.FILE_APPEND_DATA |
	windows.GENERIC_READ | windows.GENERIC_WRITE | windows.GENERIC_ALL |
	windows.WRITE_DAC | windows.WRITE_OWNER

func checkOwnerOnly(f *os.File, _ os.FileInfo, path string) error {
	sd, err := windows.GetSecurityInfo(windows.Handle(f.Fd()), windows.SE_FILE_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return fmt.Errorf("secretenv: reading the access control list of %s: %w", path, err)
	}
	owner, _, err := sd.Owner()
	if err != nil {
		return fmt.Errorf("secretenv: reading the owner of %s: %w", path, err)
	}
	dacl, _, err := sd.DACL()
	if errors.Is(err, windows.ERROR_OBJECT_NOT_FOUND) || (err == nil && dacl == nil) {
		return fmt.Errorf("%w: %s has no access control list, so every account can read it; %s",
			ErrPermissions, path, windowsFix(path))
	}
	if err != nil {
		return fmt.Errorf("secretenv: reading the access control list of %s: %w", path, err)
	}
	trusted, err := trustedSIDs(owner)
	if err != nil {
		return fmt.Errorf("secretenv: checking %s: %w", path, err)
	}
	var others []string
	for i := uint32(0); i < uint32(dacl.AceCount); i++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, i, &ace); err != nil {
			return fmt.Errorf("secretenv: reading the access control list of %s: %w", path, err)
		}
		if ace.Header.AceFlags&windows.INHERIT_ONLY_ACE != 0 {
			continue // applies to children, and a file has none
		}
		switch ace.Header.AceType {
		case windows.ACCESS_DENIED_ACE_TYPE:
			continue
		case windows.ACCESS_ALLOWED_ACE_TYPE:
		default:
			return fmt.Errorf("%w: %s has an access control entry of type %d, which this check does not "+
				"read; %s", ErrPermissions, path, ace.Header.AceType, windowsFix(path))
		}
		if ace.Mask&secretAccess == 0 {
			continue
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if isTrusted(sid, trusted) {
			continue
		}
		others = append(others, accountName(sid))
	}
	if len(others) > 0 {
		return fmt.Errorf("%w: %s can be read or written by %s; %s",
			ErrPermissions, path, strings.Join(others, ", "), windowsFix(path))
	}
	return nil
}

func trustedSIDs(owner *windows.SID) ([]*windows.SID, error) {
	sids := []*windows.SID{}
	if owner != nil {
		sids = append(sids, owner)
	}
	for _, k := range []windows.WELL_KNOWN_SID_TYPE{
		windows.WinLocalSystemSid, windows.WinBuiltinAdministratorsSid, windows.WinCreatorOwnerRightsSid,
	} {
		s, err := windows.CreateWellKnownSid(k)
		if err != nil {
			return nil, err
		}
		sids = append(sids, s)
	}
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return nil, err
	}
	return append(sids, user.User.Sid), nil
}

func isTrusted(sid *windows.SID, trusted []*windows.SID) bool {
	for _, t := range trusted {
		if sid.Equals(t) {
			return true
		}
	}
	return false
}

func accountName(sid *windows.SID) string {
	if account, domain, _, err := sid.LookupAccount(""); err == nil {
		if domain != "" {
			return domain + `\` + account
		}
		return account
	}
	return sid.String()
}

func windowsFix(path string) string {
	return fmt.Sprintf(`leave only the service account on it, for instance `+
		`icacls "%s" /inheritance:r /grant:r "%%USERNAME%%:R"`, path)
}
