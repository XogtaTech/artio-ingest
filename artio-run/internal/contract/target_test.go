package contract

import "testing"

// A column alias renames the column in the destination. The rules that matter
// are the ones that are silent at author time and destructive at run time.

func TestTargetNameDefaultsToSourceName(t *testing.T) {
	// Every contract written before `target` existed means exactly this.
	f := Field{Name: "customer_id", Type: "string"}
	if got := f.TargetName(); got != "customer_id" {
		t.Fatalf("TargetName() = %q, want the source name", got)
	}
}

func TestTargetNameUsesTheAlias(t *testing.T) {
	f := Field{Name: "CUST-ID", Type: "string", Target: "customer_id"}
	if got := f.TargetName(); got != "customer_id" {
		t.Fatalf("TargetName() = %q, want the alias", got)
	}
}

func TestAliasIsNotPartOfTheFingerprint(t *testing.T) {
	// The fingerprint answers "did the SOURCE schema change". What we choose to
	// call a column downstream is not a fact about the source, so adding an
	// alias to a live pipeline must not be reported as drift on the next run.
	plain := &Contract{Schema: Schema{Fields: []Field{
		{Name: "a", Type: "string", Nullable: true},
		{Name: "b", Type: "int32", Nullable: false},
	}}}
	aliased := &Contract{Schema: Schema{Fields: []Field{
		{Name: "a", Type: "string", Nullable: true, Target: "alpha"},
		{Name: "b", Type: "int32", Nullable: false, Target: "bravo"},
	}}}
	if plain.Fingerprint() != aliased.Fingerprint() {
		t.Fatalf("aliasing changed the fingerprint:\n plain   %s\n aliased %s",
			plain.Fingerprint(), aliased.Fingerprint())
	}
}

func TestTwoColumnsCannotTargetTheSameName(t *testing.T) {
	// Silent at author time; at run time it drops or corrupts a column
	// depending on which write path gets there first.
	c := &Contract{Schema: Schema{Fields: []Field{
		{Name: "first_name", Target: "name"},
		{Name: "last_name", Target: "name"},
	}}}
	err := c.validateTargetNames()
	if err == nil {
		t.Fatal("two columns targeting one destination column was accepted")
	}
	if !contains(err.Error(), "both target column") {
		t.Fatalf("error does not explain the collision: %v", err)
	}
}

func TestAliasCollidingWithAnUnaliasedColumnIsCaught(t *testing.T) {
	// The subtler half: the collision is between an alias and a name nobody
	// touched, so neither line looks wrong on its own.
	c := &Contract{Schema: Schema{Fields: []Field{
		{Name: "customer_id"},
		{Name: "legacy_id", Target: "customer_id"},
	}}}
	if err := c.validateTargetNames(); err == nil {
		t.Fatal("alias colliding with an existing source name was accepted")
	}
}

func TestCollisionIsCaughtCaseInsensitively(t *testing.T) {
	// Destinations differ on whether they fold case; the contract should not
	// depend on which one happens to be wired.
	c := &Contract{Schema: Schema{Fields: []Field{
		{Name: "a", Target: "Customer_ID"},
		{Name: "b", Target: "customer_id"},
	}}}
	if err := c.validateTargetNames(); err == nil {
		t.Fatal("case-differing collision was accepted")
	}
}

func TestAliasMustBeAPlainIdentifier(t *testing.T) {
	// Narrower than Iceberg allows on purpose: these survive the write and then
	// need quoting in every engine that reads the table afterwards.
	for _, bad := range []string{"customer id", "customer-id", "1st_name", "cust.id", ""} {
		if bad == "" {
			continue // empty means "no alias", tested above
		}
		c := &Contract{Schema: Schema{Fields: []Field{{Name: "x", Target: bad}}}}
		if err := c.validateTargetNames(); err == nil {
			t.Errorf("target %q was accepted", bad)
		}
	}
}

func TestOrdinaryAliasesPass(t *testing.T) {
	c := &Contract{Schema: Schema{Fields: []Field{
		{Name: "CUST-ID", Target: "customer_id"},
		{Name: "CUST-NM", Target: "customer_name"},
		{Name: "untouched"},
	}}}
	if err := c.validateTargetNames(); err != nil {
		t.Fatalf("ordinary aliases rejected: %v", err)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
