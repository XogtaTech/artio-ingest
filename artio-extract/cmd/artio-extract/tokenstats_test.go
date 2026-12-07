package main

import (
	"reflect"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-tokstage"
)

// Every count the stage keeps has to reach the manifest.
//
// Twice a counter has been added to the stage and to the manifest and not to
// the line between them. That is not an error at run time — it is a manifest
// reporting zero for work that happened, and for encrypt the number it reports
// is the one an erasure claim rests on.
//
// Reflection rather than a list, so a counter added later is covered without
// anyone remembering to add it here.
func TestEveryStageCounterReachesTheManifest(t *testing.T) {
	var st tokstage.Stats
	v := reflect.ValueOf(&st).Elem()
	typ := v.Type()

	// Give every numeric counter a distinct value, so a mapping that copies
	// the wrong field is caught as well as one that copies nothing.
	seed := int64(101)
	counters := map[string]int64{}
	for i := 0; i < typ.NumField(); i++ {
		f := typ.Field(i)
		if f.Type.Kind() != reflect.Int64 {
			continue
		}
		v.Field(i).SetInt(seed)
		counters[f.Name] = seed
		seed += 7
	}
	if len(counters) == 0 {
		t.Fatal("no int64 counters found on tokstage.Stats — has it changed shape?")
	}

	// The vault only reports mint/lookup counts when it actually answered, so
	// the flag has to be set for those counters to be in play at all.
	if f := v.FieldByName("VaultReported"); f.IsValid() && f.Kind() == reflect.Bool {
		f.SetBool(true)
	}

	got := tokenStats("test", st)
	out := reflect.ValueOf(got).Elem()
	outTyp := out.Type()

	// Collect the values the manifest ended up holding.
	landed := map[int64]string{}
	for i := 0; i < outTyp.NumField(); i++ {
		f, fv := outTyp.Field(i), out.Field(i)
		switch {
		case f.Type.Kind() == reflect.Int64:
			landed[fv.Int()] = f.Name
		case f.Type.Kind() == reflect.Ptr && f.Type.Elem().Kind() == reflect.Int64:
			if !fv.IsNil() {
				landed[fv.Elem().Int()] = f.Name
			}
		}
	}

	for name, want := range counters {
		if _, ok := landed[want]; !ok {
			t.Errorf("tokstage.Stats.%s = %d never reaches the manifest; "+
				"a run would report zero for it", name, want)
		}
	}
}

// The mode string names every mode present, because it is the one line an
// assessor reads.
func TestModeStringNamesEveryModePresent(t *testing.T) {
	st := tokstage.Stats{
		FPEColumns:          []string{"a"},
		VaultColumns:        []string{"b"},
		EncryptColumns:      []string{"c"},
		PseudonymizeColumns: []string{"d"},
		MaskColumns:         []string{"e"},
	}
	got := tokenStats("fpe+vault-token+encrypt+pseudonymize+mask", st)
	for _, want := range []string{"fpe", "vault-token", "encrypt", "pseudonymize", "mask"} {
		if !strings.Contains(got.Mode, want) {
			t.Errorf("mode %q omits %q", got.Mode, want)
		}
	}
	if len(got.EncryptColumns) != 1 {
		t.Errorf("encrypt columns lost: %v", got.EncryptColumns)
	}
}
