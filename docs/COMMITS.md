# Commit messages, trailers and tags

Descriptive, not aspirational. This is what the estate's 908 commits already
do; it is written down because five repositories are about to be public and an
outside contributor cannot infer a convention by reading a diff.

## The subject line

**Say what changed and why it matters, in one line, as prose.**

    Quickstart: no bind mounts, because the first version failed on a real machine
    Slow down a password guesser, and stop the lockout attack an ingress cannot see
    Delete shadcn.css — and with it the bug that killed success and warning
    Record who vetted a classification, instead of asking them to type it

The recurring shape is **a claim and its consequence**, joined by a comma or an
em-dash. That is not a stylistic tic; it is what makes a `git log --oneline`
readable a year later. "Fix border colour" tells you nothing you could not get
from the diff. "shadcn's variable names, this product's colours" tells you a
decision was made and roughly what it was.

Sentence case. No trailing full stop. Present tense reading as a description of
the change, not an instruction to the reader.

**Length: aim for 72 characters, and go over when the alternative is vaguer.**
The estate's actual distribution is 179 subjects at 50 or under, 463 between 51
and 72, and 266 over 72. The 50-character rule that tooling advertises is not
what this project does and pretending otherwise would make the doc a lie. Past
about 80 the subject starts getting truncated in narrow terminals and GitHub's
list view, so that is the real ceiling.

### Prefixes

Optional, and used by about one commit in six. Two schemes are in the history;
only one of them survives a repository becoming standalone.

**Use** a kind: `ci:`, `docs:`, `deps:`, `security:`, `toolchain:`. These mean
the same thing in any repository.

**Avoid** a component name — `targets:`, `sources:`, `icebergrepl:`, `avrow:`,
`master:`. They read as meaningful inside a monorepo and as noise once the
module is its own repository, which is exactly the direction `snook-connect`
and `snook-decode` are going.

No prefix at all is the majority and is fine. A subject that needs a prefix to
be comprehensible usually needs rewriting instead.

## The body

**79% of commits here have one. Write one unless the subject is genuinely the
whole story.**

The body answers *why*, because the diff already answers *what*. Specifically,
the things a reader cannot reconstruct:

- **What was wrong before, concretely.** Not "fixed a bug" but the mechanism:
  "a custom property whose value references itself is a cycle, invalid at
  computed-value time, and the property is left with no value at all".
- **What you rejected and why.** The alternative that looks obvious to the next
  reader is the one worth naming, or they will try it.
- **What is still broken.** A commit that fixes three of four findings should
  say which one it did not, and why. Discovering that from a later gate failure
  is worse for everyone.
- **How you know it works.** Which gate, which test, what you broke on purpose
  to check the test noticed.

Wrap at 72. Blank line between subject and body.

## Trailers

    Co-Authored-By: Name <email>

for anyone — or anything — that materially wrote part of the change.

**No `Signed-off-by:` unless the person named typed it themselves.** A DCO
sign-off is a personal legal attestation that the signer had the right to
contribute the work. Nobody may add one on somebody else's behalf, including a
maintainer tidying a branch and including an assistant preparing a commit. If
sign-off is wanted on a commit that lacks it, the person signing runs:

    git commit --amend -s

**Where DCO applies.** `mainframego/CONTRIBUTING.md` requires it on
contributions and instructs maintainers not to merge without it; the other open
repositories say the same. That policy is about work arriving from outside.
Apache-2.0 §5 already places inbound contributions under the outbound licence
by default, so DCO here is extra rigour rather than the thing that makes the
licensing work — worth keeping, and worth not faking.

## Identity

Commits in the open repositories are authored as

    Xogta Technologies Limited <dev@xogtatech.com>

set per repository with `git config user.email`, not globally, so work in
other checkouts is unaffected. The reason is narrow and practical: an author
field is metadata nobody looks at until the repository is public and somebody
greps it, and a personal address published in a commit cannot be withdrawn
afterwards. `ci/oss-release-gate.sh` checks the configured identity and the
most recent commit for exactly this.

`mainframego` carries eight commits from before this — v0.1.0 through v1.0.3,
already published — under a personal address. They stay. Correcting them means
force-pushing over commits the Go module proxy has recorded and other people
may have fetched, which trades a small disclosure for a broken published
history.

## Tags

Releases are **signed annotated tags**, per `mainframego/RELEASE.md`, which is
the procedure to generalise from:

    git tag -s v1.0.4 -m "gomainframe v1.0.4"
    git push origin v1.0.4

The message is the module name and the version. Nothing else: the tag is a
pointer, and the reasons belong in the commits it points at and in CHANGELOG.md.

Before tagging anything in the open tier:

1. `ci/check.sh` passes, including the fuzz targets at their documented
   durations — 60s each for gomainframe's four.
2. `ci/oss-release-gate.sh` passes for that repository. A published module with
   a `replace` directive cannot be built by anyone who runs `go get`.
3. `CHANGELOG.md` names the version and what changed in it.
4. For a BUSL repository, `ci/stamp-change-date.sh` has been run and the new
   Change Date is *in the commit the tag points at*. A Change Date that arrives
   in a later commit is not the date that version was published under.
5. After pushing, confirm the proxy agrees:
   `go list -m github.com/xogtatech/<module>@<version>`.

**Versions are permanent.** The Go module proxy caches a tag forever and the
checksum database records it; a tag cannot be meaningfully retracted, only
superseded. Treat pushing one as a publication, not as a step in a build.
