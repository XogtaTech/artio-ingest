// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package provider

import (
	"fmt"
	"path"
	"strings"
	"time"
)

// Selects reports whether a transfer with these options carries the file at
// rel, its slash-separated path under the source directory. The native
// backend and the manifest's checksums both ask it, so a manifest lists the
// files that were sent and no others. The rclone and azcopy flags mean the
// same. Patterns match the file's name; an exclude wins over an include; the
// time bounds are inclusive.
func (o *CopyOptions) Selects(rel string, modified time.Time) bool {
	if o == nil {
		return true
	}
	if !o.Recursive && strings.Contains(rel, "/") {
		return false
	}
	name := path.Base(rel)
	if matchAny(o.ExcludePattern, name) {
		return false
	}
	if o.IncludePattern != "" && !matchAny(o.IncludePattern, name) {
		return false
	}
	// Both were parsed when the configuration was validated.
	if after, err := ParseTime(o.IncludeAfter); err == nil && modified.Before(after) {
		return false
	}
	if before, err := ParseTime(o.IncludeBefore); err == nil && modified.After(before) {
		return false
	}
	return true
}

// Patterns splits a semicolon-separated glob list.
func Patterns(list string) []string {
	var out []string
	for _, p := range strings.Split(list, ";") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func matchAny(list, name string) bool {
	for _, p := range Patterns(list) {
		if ok, _ := path.Match(p, name); ok {
			return true
		}
	}
	return false
}

// ParseTime reads --include-after and --include-before: ISO 8601, in this
// host's zone when the value names none.
func ParseTime(s string) (time.Time, error) {
	for _, layout := range []string{time.RFC3339, "2006-01-02T15:04:05", "2006-01-02"} {
		if t, err := time.ParseInLocation(layout, s, time.Local); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("%q is not an ISO 8601 date or time", s)
}
