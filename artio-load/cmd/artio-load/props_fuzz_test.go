package main

import "testing"

// FuzzParseProps feeds arbitrary strings into the -props parser. The value
// arrives from operators and CI, sometimes carrying JSON credentials with
// embedded commas and quotes — the exact material a naive splitter chokes on.
// Contract: return a usable map or nothing at all; never panic.
func FuzzParseProps(f *testing.F) {
	f.Add("")
	f.Add("a=b")
	f.Add(`{"gcs.jsonkey":"{\"type\":\"service_account\",\"private_key\":\"x,y\"}"}`)
	f.Add("=novalue,,trailing=")
	f.Add("key=" + string(make([]byte, 0)) + ",comma=inside")
	f.Add("sv=abc&sig=def")
	f.Fuzz(func(t *testing.T, raw string) {
		got := parseProps(raw)
		for k, v := range got {
			if k == "" {
				t.Fatalf("empty key in %q -> %v", raw, got)
			}
			_ = v
		}
	})
}
