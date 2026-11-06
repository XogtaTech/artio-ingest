package pipeline

import (
	"hash/maphash"
	"strings"
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
)

// KeyCollector is the first pass of a two-pass unload. It records the
// distinct values of the columns a vault mints for — a vault-token column's
// own values, an encrypt column's subjects — so they can be minted in large
// windows before the full unload runs.
//
// Minting inside the unload commits a few hundred keys at a time, each commit
// waiting on the vault's synchronous standby, and the decode stalls behind it.
// Minting the distinct set up front turns that into few, large transactions,
// and leaves the unload itself only resolving.
//
// It hands on each batch with the collected columns nulled. The output of a
// collecting run is thrown away, but a card number must not reach it even so:
// the values exist in the clear only in this process's memory, as they would
// in the tokenize stage.
type KeyCollector struct {
	names []string
	sets  map[string]*keySet
	alloc memory.Allocator
}

// NewKeyCollector collects the named columns. Matching is case-insensitive,
// as the contract's column matching is.
func NewKeyCollector(columns []string) *KeyCollector {
	k := &KeyCollector{sets: map[string]*keySet{}, alloc: memory.NewGoAllocator()}
	for _, c := range columns {
		u := strings.ToUpper(c)
		if _, dup := k.sets[u]; dup {
			continue
		}
		k.names = append(k.names, c)
		k.sets[u] = newKeySet()
	}
	return k
}

func (k *KeyCollector) Name() string { return "collect-keys" }

// Apply records the batch's values and returns it with those columns nulled.
func (k *KeyCollector) Apply(rec arrow.Record) (arrow.Record, error) {
	schema := rec.Schema()
	cols := make([]arrow.Array, rec.NumCols())
	for i := range cols {
		cols[i] = rec.Column(i)
	}
	changed := false
	for _, name := range k.names {
		values, err := columnAsStrings(rec, name)
		if err != nil {
			return nil, err
		}
		k.sets[strings.ToUpper(name)].add(values)
		for i, f := range schema.Fields() {
			if strings.EqualFold(f.Name, name) {
				cols[i] = array.MakeArrayOfNull(k.alloc, f.Type, int(rec.NumRows()))
				changed = true
			}
		}
	}
	if !changed {
		return rec, nil
	}
	return array.NewRecord(schema, cols, rec.NumRows()), nil
}

// Take returns the column's distinct non-empty values, in no order, and
// empties the collector's set for it.
//
// The set exists only to dedupe. Once its values are in a slice, keeping the
// map too would hold every key twice for the length of the mint, which at
// tens of millions of keys is gigabytes the vaults on the same machine need.
func (k *KeyCollector) Take(column string) []string {
	u := strings.ToUpper(column)
	s, ok := k.sets[u]
	if !ok {
		return nil
	}
	delete(k.sets, u)
	return s.values()
}

// keySet is a set sharded by hash, so the decode workers adding to it at once
// contend on a shard rather than on the whole set.
type keySet struct {
	seed   maphash.Seed
	shards [64]struct {
		mu sync.Mutex
		m  map[string]struct{}
	}
}

func newKeySet() *keySet {
	s := &keySet{seed: maphash.MakeSeed()}
	for i := range s.shards {
		s.shards[i].m = map[string]struct{}{}
	}
	return s
}

// add takes one lock per shard per batch rather than one per value.
func (s *keySet) add(values []string) {
	var byShard [64][]string
	for _, v := range values {
		if v == "" {
			continue
		}
		n := maphash.String(s.seed, v) % 64
		byShard[n] = append(byShard[n], v)
	}
	for n, vs := range byShard {
		if len(vs) == 0 {
			continue
		}
		sh := &s.shards[n]
		sh.mu.Lock()
		for _, v := range vs {
			if _, seen := sh.m[v]; !seen {
				// A copy: v may point into the batch's buffer, which is
				// released once the batch is written.
				sh.m[strings.Clone(v)] = struct{}{}
			}
		}
		sh.mu.Unlock()
	}
}

func (s *keySet) values() []string {
	n := 0
	for i := range s.shards {
		n += len(s.shards[i].m)
	}
	out := make([]string, 0, n)
	for i := range s.shards {
		for v := range s.shards[i].m {
			out = append(out, v)
		}
	}
	return out
}
