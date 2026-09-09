# What the qualification exercise has found

Six so far, all from the first step — installing into a machine that had never
had the project on it. That is the step's value: on a development machine every
one of these is invisible, because the thing that is missing is already there.

Numbered by when they were found, not by severity.

## 1. There was no installation procedure

`README.md` had a "Build order (dev machine)" section: six `cd && go build`
lines with the sibling layout assumed. That is a development instruction, and
following it on a bare machine does not produce an installation.

**Closed.** `docs/install.sh` is the procedure and `docs/INSTALL.md` explains
it. The script is what `qualification/Dockerfile` runs, so the document cannot
drift from what works.

## 2. No binary could report its version

`snook-run -version` answered `unknown command "-version"`. An installed binary
that cannot say which build it is cannot be checked against a release note, and
a partial upgrade cannot be told from a complete one.

**Closed.** All four answer `-version` with the version and revision.

## 3. Every chain-of-custody record said `tool_version: "dev"`

The field existed, the `-ldflags` hook existed, and nothing set it. Every
manifest this platform had ever written recorded its producer as `dev`.

For a platform whose central claim is chain of custody this is the more serious
of the two version findings. A record that names the tool but not the build
answers the easy half of the question; the half that matters is usually "does
this run predate the fix", and `dev` cannot answer it.

**Closed.** `docs/install.sh` stamps the version at the point a build becomes
an installation, and it reaches the manifest — verified by extracting a file
with a stamped build and reading the field back.

## 4. The install needed an undocumented fourth repository

The clean build failed on `mainframego`, which nothing mentioned. `keyring` and
`snooketl` were known; the fourth was not.

**Closed.** The list is in `docs/INSTALL.md` with the command that derives it
from the `replace` directives, so the next one added is findable rather than
discovered by a failed build.

## 5. `snook-etl` had no version flag either

Same as finding 2, in the other module. Found because the container ran all
four binaries rather than the three that had just been fixed.

**Closed.**

## 6. The `sql` catalog provider is advertised and cannot be used

`-catalog-provider` offers `rest | polaris | unity | glue | biglake | sql |
hive`. The `sql` provider is registered and reachable, and its properties are
`sql.driver` and `sql.dialect` rather than anything the flag help mentions —
but no SQL driver is linked into `snook-load`, so every attempt ends at:

    sql: unknown driver "sqlite" (forgotten import?)

There is no combination of flags that makes it work. It is offered to an
operator who will find that out at the point they try to use it.

**Open.** Two honest resolutions: link a driver and support it, or take it out
of the help text. Advertising a provider that cannot be constructed is the one
option that should not survive.

This one also cost the exercise something. A filesystem-backed catalog would
have let steps 2 and 3 run without the object-storage rig; instead they need it.
