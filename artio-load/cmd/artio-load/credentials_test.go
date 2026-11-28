package main

import "testing"

// Credentials must not travel on a command line.
//
// Every user on the host can read the process table, the line reaches shell
// history, and process accounting keeps it after the run has finished. The
// `catalog` subcommand had always refused properties on the flag for exactly
// that reason and said so in a comment; the loading subcommands took them
// anyway, which made the rule advisory.
func TestCredentialsAreRefusedOnTheCommandLine(t *testing.T) {
	for _, props := range []string{
		"s3.secret-access-key=hunter2",
		"s3.access-key-id=AKIA00000000",
		"s3.session-token=abc",
		"s3.endpoint=http://minio:9000,s3.secret-access-key=hunter2",
		"gcs.private-key=-----BEGIN",
		"catalog.password=hunter2",
		"oauth2.token=xyz",
		"CLIENT.CREDENTIAL=abc",
	} {
		if got := credentialKeyIn(props); got == "" {
			t.Errorf("%q was accepted; it carries a credential", props)
		}
	}
}

// And the settings that are not secrets stay on the flag, because refusing
// those would push an operator to put the whole string in the environment —
// credentials included — to get an endpoint through.
func TestOrdinarySettingsAreStillAllowed(t *testing.T) {
	for _, props := range []string{
		"s3.endpoint=http://minio:9000",
		"s3.path-style-access=true",
		"s3.endpoint=http://minio:9000,s3.path-style-access=true",
		"warehouse=s3://bucket/prefix",
		"sql.driver=sqlite,sql.dialect=sqlite",
		"client.region=us-east-1",
		"",
	} {
		if got := credentialKeyIn(props); got != "" {
			t.Errorf("%q was refused for %q, which is a setting and not a secret", props, got)
		}
	}
}
