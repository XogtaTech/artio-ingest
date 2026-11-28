package catalog

import "testing"

// The facts here are shared because they were not, and drifted.
//
// The loader had a provider-to-type function; the ETL engine had a map of the
// same providers to the same types, whose comment said it spelled them that
// way because the loader did. The rule about Unity Catalog and name mappings
// was found once, against a live workspace, and written down twice in two
// repositories with two independently composed explanations.
//
// By the time this package was made they had already drifted in both
// directions — the engine's table carried hadoop and the loader's did not, the
// loader's carried sql and the engine's did not — and nothing compared them,
// so nothing said so.

func TestEveryProviderResolvesToAProtocol(t *testing.T) {
	for _, p := range Providers() {
		protocol, ok := Protocol(p)
		if !ok {
			t.Errorf("%s is listed as a provider and resolves to no protocol", p)
			continue
		}
		if protocol == "" {
			t.Errorf("%s resolves to an empty protocol", p)
		}
	}
}

// The REST family is the reason provider and protocol are different words.
// Polaris and Unity open exactly as rest; what may be asked of them differs,
// which is what Of answers, so the provider name has to survive the mapping.
func TestTheRestFamilySharesAProtocolAndNotACapability(t *testing.T) {
	for _, p := range []string{"rest", "polaris", "unity"} {
		if protocol, _ := Protocol(p); protocol != "rest" {
			t.Errorf("%s opens as %q, want rest", p, protocol)
		}
	}
	if !Of("polaris", MultipleSnapshotsPerCommit).Available {
		t.Error("polaris is restricted like unity; they share a protocol, not a restriction")
	}
	if Of("unity", MultipleSnapshotsPerCommit).Available {
		t.Error("unity is not restricted; the capability table has lost its one measured entry")
	}
}

// Case and whitespace are an operator's, not a fact about the catalog.
func TestAProviderIsRecognisedHoweverItIsSpelled(t *testing.T) {
	for _, spelling := range []string{"Unity", " unity ", "UNITY"} {
		if protocol, ok := Protocol(spelling); !ok || protocol != "rest" {
			t.Errorf("%q resolved to %q/%v", spelling, protocol, ok)
		}
		if Of(spelling, AcceptsNameMapping).Available {
			t.Errorf("%q was not recognised as unity by the capability table", spelling)
		}
	}
}

// An unknown provider is unknown, rather than quietly resolving to something.
// The engines each refuse what they do not offer; this refuses what it has
// never heard of, which is a different question and has to have a different
// answer.
func TestAnUnknownProviderResolvesToNothing(t *testing.T) {
	for _, p := range []string{"", "snowflake-native", "postgres", "dremio"} {
		if protocol, ok := Protocol(p); ok {
			t.Errorf("%q resolved to %q; nothing here knows it", p, protocol)
		}
	}
}
