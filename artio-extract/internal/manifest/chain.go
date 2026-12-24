package manifest

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
)

// Chain statuses. artio-run states one on every extract it runs; a manifest
// with none was linked by hand (-prev-manifest) or not at all.
const (
	// ChainFirst: artio-run found no earlier run in its state directory.
	ChainFirst = "first"
	// ChainLinked: prev_manifest_sha256 is the previous run's manifest.
	ChainLinked = "linked"
	// ChainBreak: there was an earlier run and it could not be linked to;
	// break_reason says why.
	ChainBreak = "break"
)

// Link is what a manifest says about the one before it.
type Link struct {
	Status             string
	Reason             string
	PrevRun            string
	PrevManifestSHA256 string
	ExpectedPrevSHA256 string
	FoundPrevSHA256    string
}

// selfKey is how the self hash appears in a manifest as Finalize indents it.
var selfKey = []byte(`"self_sha256": "`)

// SelfHash recomputes a manifest's own hash from its bytes: the document as
// written, with the self hash emptied, which is what Finalize hashed.
//
// From the bytes, not from a parse and a re-marshal. A round trip through
// this version's struct drops a field it does not know, so one added to a
// manifest went unnoticed, and it adds a field an older version did not
// write, so an untouched older manifest was reported as edited.
func SelfHash(raw []byte) (claimed, recomputed string, err error) {
	doc := bytes.TrimSuffix(raw, []byte("\n"))
	at := bytes.LastIndex(doc, selfKey)
	if at < 0 {
		return "", "", errors.New("the manifest records no self_sha256")
	}
	start := at + len(selfKey)
	n := bytes.IndexByte(doc[start:], '"')
	if n <= 0 {
		return "", "", errors.New("the manifest records no self_sha256")
	}
	h := sha256.New()
	h.Write(doc[:start])
	h.Write(doc[start+n:])
	return string(doc[start : start+n]), "sha256:" + hex.EncodeToString(h.Sum(nil)), nil
}

// BytesSHA256 is the digest a later manifest records for this one.
func BytesSHA256(raw []byte) string {
	sum := sha256.Sum256(raw)
	return "sha256:" + hex.EncodeToString(sum[:])
}
