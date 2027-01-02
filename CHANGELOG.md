# Changelog

## Unreleased

- The qualification exercise covers Artio ETL (`qualification/transform.sh`, steps 15 to 17): a database and the lake joined with wrong rows set aside, runs that fail or are killed, and a history over three
  days, each answer compared with one worked out without Artio. It needs the artio-etl release after v1.7.6; what it found there is in `qualification/FINDINGS.md`, 19 and 20.

## v1.13.1 — 2027-01-02

Delivered files are counted before they are loaded, and the search for contracts keeps to its directories. New are artio-run v1.9.1, artio-load v1.6.5 and artio-extract v1.9.1;
every other module is as in v1.13.0. It is made with artio-orchestra v1.8.1, artio-keyring v1.9.1, artio-custody v1.7.3 and artio-etl v1.7.6.

### Before you upgrade
1. **Upgrade artio-run and artio-load together:** artio-run passes artio-load a flag (`-verify-rows`) that an earlier one refuses. They come together in the archive and in the estate.
2. **Does a contract with `ingest-only` or `transfer-ingest` have `row_count_min` or `row_count_delta_pct_max`, or does its sender write a control file with a record count?** These
   are checked from now on, so a delivery that passed can be refused. That is what the rule was written for.

### Fixed: the row count of delivered files was not checked
- In the flows with no extract step, `ingest-only` and `transfer-ingest`, the rules `row_count_min` and `row_count_delta_pct_max` were accepted in a
  contract and never evaluated, and a control file's record count was not compared either. A file with no rows passed a contract that asks for ten, and `run.json` named no check.
- artio-run now judges the count that the manifest beside the files states, before a transfer or a load starts, and artio-load counts the rows in the files themselves:
  if they are not as many as the manifest states, it refuses the batch before its commit (`ROW_COUNT_MISMATCH`), with or without a rule.
- `run.json` has the verdicts, and the count as `input_rows`. The next run is compared with it. The first run after this upgrade has nothing to compare with and says so (`not_applicable`, `no_recorded_count`).
- artio-load evaluates the column rules for a Delta table too, in a build with Delta support. It took them and did not evaluate them.

### Security
- artio-ingest-api: the search for contracts (`GET /v1/contracts/discover`) keeps to the browse roots (`ARTIO_BROWSE_ROOTS`), as every other request that names a path does. It took
  any directory, and followed links out of a root; what it returned was the path, name, flow, source kind, table and column count of contract files. A directory outside is refused with 400.
  The search is bounded in directories, files and file size. The listing no longer describes a contract that a link outside the roots leads to, and neither a landing pattern's
  match nor an archive outside them is sampled.

### Changed
- artio-ingest-api reads a CSV sample line by line instead of loading the whole file.
- The qualification exercise covers both vaults (`qualification/vaults.sh`, steps 10 to 14): cards and people loaded and read back, a vault stopped before and killed in the middle of a load, both vaults
  lost and restored from a backup, a person erased, and every key changed with a restore after it.
- The demo's AWS script installs with artio-orchestra v1.8.1 again: its values named two settings that the chart no longer has, and its notification address was plain http, which Orchestra refuses. It keeps its rendered values in a private directory. CI renders the charts with all the demo's values.

### Fixed: the Kubernetes example could not read its password file
- `qualification/k8s/job.yaml`, which `qualification/REQUIREMENTS.md` gives as the shape to copy, mounted the source's DSN as a file of root's and runs as another user. **If you copied it,**
  take the init container `own-credentials` and the two volumes from it. Setting an `fsGroup` instead does not help: it makes the file readable for a group, and artio-run refuses that.

## v1.13.0 — 2026-12-28

No run writes over an earlier run's file any more, a run says from its start whether it may have loaded rows, and an upgrade of the estate starts a vault's PostgreSQL
again only when it has to. The estate installer needs artio-keyring v1.8.1 or later and artio-custody v1.7.2; this release is made with artio-keyring v1.9.0, artio-custody
v1.7.2 and artio-orchestra v1.8.0. New are artio-run v1.9.0, artio-extract v1.9.0 and artio-load v1.6.4. As before: artio-decode v1.3.4, artio-ship v1.6.1, artio-secrets v1.6.0,
artio-tokstage v1.4.0, artio-dq v1.1.3, artio-obs v1.3.1, artio-catalog v1.1.1 and the iceberg-go fork v0.8.0-artio.3.

### Before you upgrade
1. **Did v1.6.0 or an earlier release load any of your tables, by `extract-transfer-ingest` or `transfer-ingest`?** Then upgrade before the next run of such a contract, and look at the table: a later run can have
   replaced rows of an earlier one. How to tell, and what to do, is under "Fixed: a run could write over an earlier run's file".
2. **Does anything of yours read the landed files, a mirror or a transfer's destination by file name?** The names have the contract and the run in them now. Same place, "What changes for whoever reads the files themselves".
3. **Upgrade artio-run, artio-extract and artio-load together.** They come together in the archive and in the estate; with `go install`, take the three versions above.
4. **A job whose script loads rows by its own means and then calls `artio-run`** can be repeated by Orchestra after a refusal now. Look at its settings first: "Changed" has which.
5. **Where a job watches a directory for files, move those that have been loaded out of it.** artio-orchestra v1.8.0 remembers which file a run was released for, and cannot know it of
   files that are there when it first looks. Its CHANGELOG has what a job does that finds such files.
6. **Have each vault's pair in order** (`estate.sh verify`), **and pause the jobs** (`estate.sh pause`, again until none runs). Then as before: `init`, `push`, `install`, `verify`, `resume`.
7. **From a release before v1.12.0,** read its list below as well.

While the two hosts of the keyring have different releases, the keyring's day gives no evidence that erased keys are gone, and `verify` warns of it. The next day with one release on both gives it.

### Security
- Estate installer: the password of a vault's replication, and the pieces of its log that two hosts compare, are kept in memory while they are needed and are removed when the
  install ends, also when it is interrupted. They were in `/tmp` before, for postgres and root alone, and an interrupted install left them there. The next install of
  the standby's host removes what is still there. The primary's host can have such files too, after a `rejoin` that was interrupted there, and an install does not remove them while it is the primary. When no
  `estate.sh` command is at work, look there for `/tmp/tmp.*` that belong to `postgres`, and delete what is no script's of your own.

### Changed: a run says from its start whether rows may be at a destination
- artio-run writes `run-state.json` before anything that can refuse the run. A run that is refused before it begins, for a business date
  that is none, an egress policy, a proxy or a vault's refusal for example, left no such file, and Orchestra had to take it for one that may have loaded rows:
  it was not repeated, and waited for a person. It says `not_committed` now.
- Just before the first loader starts the file changes to `incomplete`, synced to the disk. A run that cannot write that starts none.
  A run that is killed in its extract or its transfer is `not_committed`, as one that fails there: files may lie at the landed prefix that no table names.
- **A contract with a mirror that no entry of `catalogs_also` reads:** its run is `incomplete` from the start of the extract, also when a step before the load fails. It said
  `not_committed`. Readers of such a mirror see its files, so the run waits for a person; `files_may_lie_in` names the mirror.
- A reverse run keeps the file too: `committed`, `not_committed`, or `incomplete` from the first file it writes at the destination. An unfinished sealed file that cannot be removed is named.
- A run that fails while it delivers a batch that an earlier run left owed is `incomplete`. It said `not_committed`, though a destination had been asked. Orchestra
  does not repeat such a run by itself; the next run of the job offers the batch again, as before.
- **A job whose script loads rows by its own means and then calls `artio-run`** can be repeated after a refusal now, if its `recovery_policy.restart` is on or its schedule has a `RERUN` action.
  Turn that off, or make two jobs of it. docs/ESTATE.md, "A job that ends without evidence".
- `artio-run status` counts a refused run as well, as it has a run directory now.

### Fixed: a run could write over an earlier run's file at the destination
Three cases lost rows. What a run extracts is now named for the contract and the run, in every flow and every mirror; a parallel extract's files carry
the name too; and the files of a `transfer-ingest` go into a directory for each run. Two runs were tried side by side on a local lake and on S3, with a run that was killed and
one whose commit was refused between them: `tests/no-overwrite/run.sh`.

- **A table that v1.6.0 or an earlier release loaded** with `extract-transfer-ingest` or `transfer-ingest`. Those releases committed the transferred file itself, which had the same name
  in every run, so the next transfer replaced it, and the rows with it. Since v1.7.0 the loader commits a copy of its own, but the transfer still replaces the last file that the old release named. **Do not run
  such a contract with any release before this one.** This release leaves that file alone.
  With `direct-ingest` to object storage and `extract.parallel`, v1.6.0 put `part-00000.parquet` and so on into one place too, and a run replaced the part of an earlier one when its size was another. That ended with v1.7.0.
  - *Is a table concerned?* `SELECT file_path, record_count, file_size_in_bytes FROM <table>.files` in Spark (`"<table>$files"` in Trino). It is when a file lies at the landed prefix under
    `extract.parquet`, `extract-NNNNN.parquet`, `part-NNNNN.parquet`, or the plain name of a file that a sender delivers again and again.
  - *Were its rows replaced?* Yes, if the object there has another size than `file_size_in_bytes`, or its own footer another row count than `record_count`. If both agree, compare
    its SHA-256 with the one in the `extract.manifest.json` of the run that loaded it, under `<state>/<contract>/runs/`.
  - *A table that was compacted or rewritten since* names those files no longer, and has whatever they held by then. Compare the row count in each run's `extract.manifest.json` with the rows that the
    table has for that run or that day.
  - Rows that were replaced have to be loaded again from the source.
- **A mirror that no entry of `catalogs_also` reads,** with `extract.parallel`, or with `extract-transfer-ingest`: each run replaced the files of the run before, so the mirror held the last run alone.
  Tables were not concerned. The files are named for their run now; what is there from before stays.
- **A Delta table loaded with `extract-transfer-ingest` or `transfer-ingest`:** it kept the last run's rows alone. Delta is off unless `-allow-delta` is given and the loader was built for it.
- `extract-transfer-ingest` with `extract.parallel` works. It ended after the extract with `extract manifest missing`, and committed nothing.

**What changes for whoever reads the files themselves:** the names `extract.parquet` and `part-NNNNN.parquet` are gone from run directories, mirrors and the transfer's destination, and `transfer-ingest` puts its files
one directory deeper. `artio-extract sql -parallel` names its files `<name of -out>-part-NNNNN.parquet`. Empty an `-out` directory that you use again
first: the parts from before have other names, and stay. `validate` and `scaffold` refuse a contract's name of more than 150 bytes, which hardly fits into a file's name
with what follows it; `run`, `evidence retry` and `archive` still take a contract that has one.

- A `landed_prefix` or mirror on object storage with settings in a query (`s3://lake/landed?region=...`) never loaded: the file was pushed under one name, and the table was given another, so the commit failed. The query is left out of both now;
  the loader has its settings from the catalog's `props_ref`. A blank in the prefix stays a blank.

### Fixed
- A run that ends in a fault of the program itself reports `FAILED` in its events, and a reverse run in its `run.json`. Both said that it had succeeded.
- Two runs of a contract that start at the same instant have a run directory each.
- Estate installer: when the network between a vault's two hosts goes away during an install, the standby's part no longer waits for as long as TCP does. Each look at the primary's
  log ends after about a minute, also at the gate of a standby, and the install gives up after about a quarter of an hour. On virtual machines it ended by itself after 15 and a half
  minutes, left nothing at work, and the same install went through once the network was back. Custody serves nothing in that time if its database had to be started again just before.
- Estate installer: a second install on a host waits up to five minutes for one that is still at work there, as after Ctrl-C, and then stops and names it. Two could run
  beside each other before.
- Estate installer: custody pauses for less time in an upgrade. An install that sets nothing new for a vault's PostgreSQL no longer starts it again, on either host; custody's
  tokenize service ended with it before. With a setting or a line of `pg_hba.conf` that PostgreSQL refuses, the install stops and names it, and the vault goes on. Where it has to be started again, tokenize starts as soon as the standby is in sync, and not only at systemd's next try after five seconds.
- Estate installer: the first install of Orchestra on a small or slow host waits for the account that Kubernetes makes for its namespace.
- Estate installer: an Agent from before artio-orchestra v1.7.0 that is starting, and is not seen to run yet, is no longer taken for one without a job. When it cannot start at
  all, the install stops and gives the command that lets it go on.
- Estate installer: the same release installed again on a source host puts right a tool whose mode or owner was changed.
- Estate installer: the word that an upgrade says of an early Agent without a job no longer reads as if you had not paused.
- Estate installer: there is a place on both hosts of the keyring, `/var/lib/artio-keyring-notes`, where its daemon notes an index file that the vault does not know of yet. The
  clean-up of the keyring's day reads it, from artio-keyring v1.9.0 on. docs/ESTATE.md, "The keyring's day", also says how long a run of that release can wait.
- Estate installer: a standby that is replaced and does not stop is ended at once before its directory is set aside. Before, it could run on there and confirm commits, until the new
  copy took its place. A damaged database on the standby's host that is a primary is no longer replaced by an install: `verify` says what to do.
- An archive is not made when a program in it was built with the tag `leaveout`, by which the keyring's tests leave a check out.
- `release/package.sh`: a version that is given for artio-etl has to be the one of the tag that its checkout is at.

### Known
- Custody serves nothing while its standby is away, once its tokenize service or its PostgreSQL was started again in that time: tokenize does not start without a standby in sync. The keyring goes on serving, and takes nobody new.
- A host that was lost and comes back starts its old database as a primary. Let nobody ask it for a reveal, and run `estate.sh rejoin <vault>` soon. A reveal that
  is charged there keeps `rejoin` from taking the host back, and the grant's ceiling counts on both by itself.
- Estate installer: after an install of the standby's host at the hour of the keyring's day, a second install can be refused for up to two hours, as "the clean-up and
  the dump, is at work" there, though the primary's run is over. `estate.sh keyring-dumps run` ends that. docs/ESTATE.md, "The keyring's day".
- Estate installer: just after a `rejoin` at the hour of the keyring's day, `verify` can fail with "is a primary, and no standby is connected to it", though the pair is in
  order. `estate.sh keyring-dumps run` clears it; by itself it can take two and a half hours.

## v1.12.0 — 2026-12-28

The estate installer has the keyring's day, and needs artio-keyring v1.8.1, artio-custody v1.7.2 and artio-orchestra v1.7.1. No Go module changed: artio-decode v1.3.4, artio-extract v1.8.5,
artio-load v1.6.3, artio-run v1.8.4, artio-ship v1.6.1, artio-secrets v1.6.0, artio-tokstage v1.4.0, artio-dq v1.1.3, artio-obs v1.3.1,
artio-catalog v1.1.1 and the iceberg-go fork v0.8.0-artio.3.

### Before you upgrade
1. **Have each vault's pair in order:** `estate.sh verify`. Where it does not pass, do first what it says.
2. **Let no long read of your own be at work on a vault's database,** such as a `pg_dump`. artio-keyring v1.8.1 has new tables, and the install waits a minute
   and a half for whoever holds the old ones. Then it stops, the vault goes on as it was, and you run the same install again.
3. **Give the keyring's Postgres to the keyring alone.** Another database on it keeps erasures waiting, and the run names it. Whatever was
   made in the keyring's own database with the vault's login, or by anybody in the vault's schema, a view for a report for example, stops the install before the
   tables are changed. It prints what that is and how to take it out. The vault goes on meanwhile. A view of another login's, in a schema of its own, does not stop it.
4. **With a vault's keys in a KMS, on an estate of 1.0.0.104 or earlier, or of 1.0.0.105 with a Google credential file for a workload identity federation:** an install compares where the vault logs in with your `estate-kms` directory, and stops before it changes anything when the
   two differ. It names the command that puts it right, `estate.sh key-custody <vault> identity <KMS>`. With a second KMS that is not retired, it says which
   login to give first.
5. **With a vault's keys in a KMS, change no keys and no KMS with `key-custody` until this release is installed,** except for what point 4 names. Run
   `estate.sh key-custody <vault> check` for each such vault first: it opens every key, and keeps a copy of the key set in `estate-state`. Keep that copy until the
   vault has started again on this release and `check` is clean. Why is under "Security".
6. **Nothing starts by itself.** The keyring's day is off until the inventory names a certificate and one or two targets. Choose first who holds the private key
   for the dumps: somebody else than whoever keeps the KEKs. Each target needs room for 31 dumps. While a vault's standby is away there is no new dump, and `verify` says so. docs/ESTATE.md, "The keyring's day".
7. **Encrypt the disks of the vaults' hosts and of the targets.** The clean-up overwrites files. It does not reach what an SSD keeps aside.
8. **Pause the jobs of the Agents' hosts, and let those that run end:** `estate.sh pause`, again until none runs. An Agent from before artio-orchestra v1.7.0 that has a job at
   work when Orchestra's host is upgraded does not report it any more, and runs it a second time from its start: a load that appends has its rows twice then. The install asks every
   Agent's host first, and stops with the job's name when one is at work. It cannot see a job that a schedule starts after that; the pause prevents that one.
9. **Look at your own jobs in Orchestra.** From v1.7.0 on a run of a governed job that may have loaded rows is not repeated by itself: it waits for a person. Say of a job
   that can be repeated `"repeatable": true` in its `artio_orchestra_governance`; `estate.sh job` keeps that. Configure an alert channel, so that somebody hears of it.
10. **Where a job watches a directory for files without a control file, move the files that have been loaded out of it.** An Agent that starts does not know which
   of them were run for before, and runs the job again. Where it waits for control files, look for ones named `.used` whose data was not loaded: before
   v1.7.1 one run could take several. More on 9 and 10 is in artio-orchestra's CHANGELOG, v1.7.0 and v1.7.1.

The upgrade itself is as before: `pause`, `init`, `push`, `install`, `verify`, `resume` (docs/ESTATE.md, "Upgrading one"). It builds the keyring's index file
anew, which takes a while in a large vault.

### Added
- Estate installer: **the keyring's day.** Once a night, when the inventory names a certificate and one or two
  targets (`KEYRING_DUMPS_FOR`, `KEYRING_DUMPS_FINGERPRINT`, `KEYRING_DUMPS_TO`): what erased keys leave in Postgres's own files
  and log is overwritten on both hosts; the database is dumped, encrypted before it touches a disk, and sent to
  each target, which keeps the newest 30; for each erasure the day is written down on which no dump had that
  person's key any more. A target deletes only when a new dump has arrived whole, and the login of the vault's
  hosts can neither read a dump back nor delete one. It has an id on its disk, so that a disk that is not mounted
  or was replaced does not count as one with no dumps. `estate.sh keyring-dumps` is for the target, the operator and
  whoever can open the dumps, and `verify` says how the last day went. docs/ESTATE.md, "The keyring's day". It needs
  artio-keyring v1.8.1. A primary whose standby is not connected does none of it, as the vault can be on the other host by then.
- `estate.sh discard-copies keyring --lost-server <name>` and `--before-restore`: what only a person can tell the clean-up.
- Estate installer: `key-custody <vault> tidy` tries again to remove the key sets that earlier changes left on a vault's host, and says why one stays;
  `--kms-lost=<set>` passes on that the KMS of one is lost for good. `verify`, `status` and each install name such a set.
- Estate installer: `promote <vault> --with-rows-missing=<cluster>` goes on with a database that lacks rows it had, once a person has decided for it. What is
  missing is written to `fence-audit.log`. `verify` prints the command where it applies.

### Changed
- Estate installer: an Orchestra Agent that is replaced, stopped or started again lets the job that runs end first, for ten minutes at most, also in a container that
  outlived its client. The job keeps the tools and the credentials that it began with; its container has them at `/opt/xogta/source/current` alone,
  so a job of your own that names a directory below `/opt/xogta/source/versions` has to name that. It needs artio-orchestra v1.7.0 or later. An Agent from before is replaced only while no job of its host runs. An install says for which job it waits.
- Estate installer: an install that includes Orchestra's host asks every Agent's host first, and once more just before Orchestra's. While an Agent from before artio-orchestra
  v1.7.0 has a job at work, or when a host does not answer, it stops and names it: such an Agent would run that job a second time from its start once Orchestra's host is upgraded.
- Estate installer: `key-custody keyring forget`, and `verify` afterwards, say that an old copy of the KEKs still opens
  the vault's dumps, those made later too, until the KEKs are rotated: a move into a KMS wraps the same ones.
- Estate installer: an install does not begin while the keyring's day is at work on either host, and waits for its dump before it changes the vault's tables.
- Estate installer: the standby's slot keeps the log from the moment it is made. The standby's archive has
  `artio-keyringd`, for the clean-up alone.
- Estate installer: when a vault's primary is lost, `promote --old-primary-is-down` reads the end of the standby's log and not all of
  it since the last checkpoint, when each piece is there and the end proves that nothing is missing. After the promotion it makes a
  checkpoint before it restarts anything, and stops when it cannot. If that server restarts meanwhile, nothing is promoted by what was read
  before, and a database that lacks rows after it is not used. The other side is taken for the vault then only when its log shows that it
  has them, and `verify` prints how to save what is left. docs/ESTATE.md, "Failing a vault over".
- Estate installer: `verify` and `status` read the end of a vault's log on both sides, and say so. `verify --whole-log` reads all of it since the last checkpoint.
- Estate installer: the gate of a standby writes to its journal when it begins to look at the primary, when it compares the two logs, and how many bytes it
  fetched for that. `journalctl -u 'xogta-standby-gate@*'` then shows what a standby waited for.

### Security
- **This release brings artio-keyring v1.8.1 and artio-custody v1.7.2.** For a vault whose keys are in a KMS they cure a fault by which a key set that was damaged on
  the disk could go live, and the last good one be deleted after it. Nobody can use it from outside. A vault with its keys in files is not affected. Their CHANGELOGs have more.
- Estate installer: when the keyring's metrics do not answer, no KEK is made and no hex file is destroyed. They say whether rows need a KEK that the vault
  lacks, and an answer that did not come was taken for "none". v1.11.0 to v1.11.4 have this.
- Estate installer: where an older primary stands beside a standby that has its address and has more, the printed steps begin with a command that cuts the
  standby off. It is so for a healthy standby, for a paused one and for one with a recovery target. Without a gate an older primary writes over the log of the standby within 15 seconds, and the rows that only the standby has can be lost
  while a person follows the steps. That can be an erasure too.
- Estate installer: Google's credential file for a workload identity federation, which names the file with the token, belongs to root now. The vault's account
  could change it before, and so say which file root reads. A service account's file, which holds its key, stays the vault's.
  docs/ESTATE.md, "Files that a service's account cannot change".
- Estate installer: the installer compares the copy that it installs. Before, a process that works as the vault's account could change where the vault logs in to
  its KMS between the comparison and the copy, and nothing looked at it again. `key-custody`'s copy for the operator and `backup-keys` are of the files that
  were looked at.
- Estate installer: `key-custody forget` with nothing left to destroy says so, and writes no line that keys were destroyed. The operator's log could say that of
  a run that destroyed nothing.
- Estate installer: a key set, a hex KEK or a key in custody's Vault is deleted only when it is shown that the set in use opens and has the same key, and not by
  its name. What came after the comparison stays, and is named.
- Estate installer: during an install custody's login no longer gets back the right to write which vault this is, and that a key is retired. A login with the
  rights of `postgres` that a killed `key-custody` command left is taken away by the next install.
- Estate installer: a copy of a vault's keys that its host sends to the operator is taken when it has files with plain names below `etc/xogta`, and nothing else.

### Fixed
- Estate installer: a primary that runs is asked for its timeline, and one that is stopped is read as PostgreSQL would start it. Before, files of
  a later timeline, which a power cut in the middle of a promotion can leave, could make a healthy pair look like one to decide about.
- Estate installer: `verify` no longer takes what a host prints at a login for the release of a role there.
- Estate installer: `key-custody request` for a third KMS says how to retire the one before (`request-retire`, `retire`), and asks before anything is lent.
- Estate installer: the gate of a standby takes the primary's timeline only as a number, as the install does.
- Estate installer, from a Mac: an install of a vault with its keys in a KMS no longer prints "Directory loop detected". The copies were
  compared correctly before too.
- Estate installer: orchestra's install stops when the cluster does not say how often the Master's containers restarted.
- Estate installer and docs/ESTATE.md: each command that runs as `postgres` names the database it goes to.
- Estate installer: `key-custody <vault> identity` sets the rights in a key set of an earlier release before the vault's program is asked, as artio-keyring v1.8.0
  lets root work in no other. An install that stops at a login to another KMS asks for that command.
- Estate installer: an upgrade of custody whose database is on the other host since a failover stops before it changes anything when that database lacks tables
  that the new services need, and says to bring it back first. Before, the services did not start afterwards.
- Estate installer: what an install adds to custody's database waits five seconds at a time for whoever holds a table, so that no reveal waits long behind it.
- Estate installer: `rejoin` takes a host back on which Postgres analyzed a table by itself after the failover. Statistics are no rows of the vault.
- Estate installer: `restore` sets a key set aside that is on the new host already, and does not remove it.

### Known
- A host that was lost and comes back starts its old database as a primary. Let nobody ask it for a reveal, and run `estate.sh rejoin <vault>` soon. A reveal that
  is charged there keeps `rejoin` from taking the host back, and the grant's ceiling counts on both by itself.
- Estate installer: after an install of the standby's host at the hour of the keyring's day, a second install can be refused for up to two hours, as "the clean-up and
  the dump, is at work" there, though the primary's run is over. `estate.sh keyring-dumps run` ends that. docs/ESTATE.md, "The keyring's day".
- Estate installer: just after a `rejoin` at the hour of the keyring's day, `verify` can fail with "is a primary, and no standby is connected to it", though the pair is in
  order: the host that came back had begun its run before it was made the standby. `estate.sh keyring-dumps run` clears it. By itself
  it can take two and a half hours, as the run that is begun again there waits for one on the other host.
- Estate installer: when the network between a vault's two hosts goes away during an install, the standby's part can wait on for a long time, and the install does not end. The keyring
  goes on serving meanwhile, and takes nobody new. Custody can stand still until the network is back, for lookups and reveals too: the install starts its database again early on, and its
  tokenize service does not start without a standby in sync (corrected on 28 December 2026). Press Ctrl-C, bring the network back, wait three minutes, in which what the first install left at work on the standby's host ends,
  and run the same install again; it goes through then. The first one can leave a file with the password of the database's replication in `/tmp` on the standby's host, and a directory with
  a piece of the database's log, which can have what was erased since. Only postgres and root can read them. Once the second install is through, `verify`
  passes and no other `estate.sh` command is at work, delete what `find /tmp -maxdepth 1 -name 'tmp.*' -user postgres` lists there, as root and with `rm -r`, as one is a directory, but
  for what a script of your own made as postgres.
- Estate installer: a first install of Orchestra on a new host that is small or slow can end with `serviceaccount "default" not found` and "the cluster did not take the
  pod": the installer's trial pod came before Kubernetes had made that account. Nothing is lost; run the same install again. 1.0.0.105 has it too.

## v1.11.4 — 2026-12-27

### Fixed
- Estate installer: of a vault that takes rows while its standby comes back, `install`, `verify`, `promote` and `rejoin` could say that the
  standby has rows that the primary lacks, as after an older image, and to stop the vault's services. The two are asked in the right order now each
  time, the standby first, and once more before that is said of two that both run.

## v1.11.3 — 2026-12-27

### Fixed
- Estate installer: an install over an estate with a gate changes the gate first, on each host that it comes to, and then
  begins with the rest. Before, the gate of the release that was there could still open for the standby when the install restarted its
  Postgres or its primary. A connection that is up goes on meanwhile.

## v1.11.2 — 2026-12-26

### Security
- Estate installer: a value with characters for a shell in it is no longer put into the command that runs on a host. The
  name of a directory next to a database was, and the system user `postgres` can choose one. The id
  of the vault goes into a copy of its keys only when it is one.
- Estate installer: the vaults' directories that their services only read belong to root now, `/etc/xogta/keyring`,
  `/etc/xogta/custody` and `/etc/vault.d`, and where a service writes, the installer works as that service's account. An
  upgrade takes them over while the services run, and stops at anything there that Artio did not make, with its name.
  Of a DSN the installer takes only what it wrote itself, one line of it. docs/ESTATE.md, "Files that a service's account cannot change".
- Estate installer: what a service, a database, Vault or another host answers is taken in its own form, a number, an id, a name or
  a position, before it goes into a command, a unit or a file. `harvest` reads Postgres's settings and logs as `postgres`, and
  unpacks plain files and directories only. From an Agent's host its public key is taken, and nothing beside it.

### Fixed
- Estate installer: `verify` warns when so many people came since the keyring's index file was built that its next start needs half
  of the host's memory or more, and says whether an install that builds the file again helps or the host needs more memory. docs/ESTATE.md, "Verifying an installation".
- Estate installer: an install waits for the vault's standby to be in sync before each step whose program asks for it once and
  ends. The two hosts are installed at once, and the standby's connection is cut for some seconds then: an upgrade from
  1.0.0.103 could end at the proof of k_index with custody down. After two minutes it says which standby is not in
  sync and where to look. It names `K_INDEX_VERSION` only when the key was compared and is another one.
- Estate installer: at its end an install asks whether each vault's standby is in sync, for up to two minutes, and says when not.
- Estate installer: `verify` asks again for up to a minute before it calls a standby missing, or a database that does not answer,
  and says so. It names the vault hosts whose own package upgrades can restart Postgres. docs/ESTATE.md, "When a host
  upgrades its packages".
- Estate installer: `verify` no longer says that a standby does not follow its primary, with the advice to rebuild it, because one
  question to it failed. It asks again for some seconds, gives the reason when it cannot be asked, and says so when the
  two sides differ.
- Estate installer: a question that failed is no longer taken for an answer where a pipe stood behind it. Orchestra's install could
  make a new password for a database that had one, when the cluster did not answer for a moment, and the Master could not log
  in any more. Now it stops, and an install cures a host with that damage. Custody's could go on without the ids that its services log in with,
  and without the list of root tokens that an install which was killed had left.
- Estate installer: custody's first upgrade from a release before v1.11.0 proves its k_index before the new services are put
  in, while the old ones serve. A power cut in between left custody without cards until the install was run again.
- Estate installer: a role of yours that read custody's tables by a right from another role of yours keeps that right,
  as the install says.
- Estate installer: `verify` sends one look-up through custody's services, which each being ready does not show, and
  says which release each host has.
- Estate installer: a view in the place of one of the keyring's tables ends the install with its name, and no longer with
  "SQLSTATE 42809".
- Estate installer: a host with all packages installed needs no package mirror.
- docs/ESTATE.md: the restore looks at the two hosts before a backup is copied there.
- Estate installer: orchestra's install looks whether the cluster can have its image before it touches the Master that runs. When it
  cannot, it names `/opt/xogta/images`; when the pod that looks for it does not start, it says what that waits for.

## v1.11.1 — 2026-12-26

### Security
- Estate installer: **a stolen login of a vault's database could become the superuser of its
  Postgres.** That login could put code of its own where the installer, or docs/ESTATE.md, then
  worked as the superuser: another `pg_prewarm` for the warm-up at the end of each install, a view
  in the place of a table that is counted, a trigger on custody's tables, a check in the dump that
  a restore loads. Every release up to v1.11.0 has this. Upgrade each vault, and take the new
  commands of docs/ESTATE.md for backups and restores.
  - The vaults' tables are read and written by the vault's own login: by the installer, by
    `promote`, `verify` and `harvest`, by the commands of the guide, and by the ones that
    `promote` prints. It logs in over the socket, by a rule at the top of `pg_hba.conf` that lets
    in the system account `postgres` and no other.
  - What the superuser still does in a vault's database is about roles, rights and the catalogs,
    and takes no name from anywhere but Postgres's own catalog.
  - Custody's database belongs to `postgres`. Its login keeps SELECT, INSERT, UPDATE and DELETE,
    and can make nothing there, nothing temporary either. An upgrade changes that too; no table
    is rewritten. Each install sets the rights there: what the login gave to others goes, and a
    role that you made keeps the right to read.
  - If custody's database has a trigger, or something that belongs to no superuser, an install
    stops before it changes anything, with the old release running, and prints what to remove.
    `key-custody` looks as well, before it takes the login that may alter tables. Custody's own
    tables that belong to its login, as after a rotation on 1.0.0.103, are taken over with
    their rows.
  - Both vaults: an install stops when a login of the vault is a superuser already, or has
    another right that Artio never gave it, and says to take the host for lost. docs/ESTATE.md
    says what to do then, and how to give a login a new password.
  - When the password that is kept on the vault's host is not the one the login has, as after a
    restore from an older copy, an install gives the login a new one and not the old one back.
    Whoever is in with the old one is put out then.
    `verify` says when the two differ.
  - Settings that the login made for its database or for itself are taken away. With one of
    them it could keep an install from connecting.
  - The keyring's dump is restored by the owner of the database.

### Fixed
- Estate installer: an install of the keyring or custody that ended early, for whatever reason, left
  the new release's programs behind `/opt/xogta/<vault>/current`. The units of 1.0.0.103 and before
  start what is there, so after a restart they ran new programs on a database that was not
  upgraded, and the vault stayed down. The link now changes once the role has written its units.
  A host that was left like that is put right by the next install. The units of a vault are put
  in their place together, so a power cut does not leave custody's services of two releases,
  which do not understand each other.
- Estate installer: `verify` said that all was well while a vault's service did not run or was not
  ready. It now asks each of them, and fails with the name of the service and the last line of
  its journal.
- Estate installer: an install that began while Ubuntu updated itself, as in the first minutes after
  a boot, could end with "a package that was being installed could not be finished". It waits
  up to ten minutes for the lock, and says for whom.
- Estate installer: `verify` said "THE PREVIOUS KMS DOES NOT OPEN THE KEYS" when that KMS opened
  them and only its CA certificate was about to end.
- Estate installer: `verify` warns when the disk of a vault's database is 90% full, and fails when
  there is no room left to write.

### Documentation
- docs/ESTATE.md: what a stolen login of a vault's database can do; backups from before a move into
  a KMS; the files of a backup on a wrong host; a restore of custody that was cut late; the
  authorization for the restricted KEK; damaged keys left after a rotation; the ssh key of a
  replaced host.

## v1.11.0 — 2026-12-25

### Fixed
- **Estate installer: an install could format a disk that was in use.** On a host whose data
  directory was not mounted, it took every NVMe device on which `lsblk` showed no file system
  for a spare one, and formatted it by force. A disk with raw data looks like that, with or
  without partitions: a database's own devices, an encrypted volume with its header
  elsewhere, a former member of an array. So does every disk of the machine from inside a
  privileged container. An install now formats only disks that the inventory names for that
  host (`DISKS=/dev/disk/by-id/...`), and refuses one with anything on it. Hosts that have
  their disk already are not asked. **If you install 1.0.0.103 or earlier**, see "Disks" in
  docs/ESTATE.md for what to do first.
- Estate installer: **a vault host that was brought back from an older image cost the newer rows
  on its standby.** The standby connected to it within seconds, and that primary wrote over
  the log those rows needed. A standby now looks before every connection whether the
  primary has all that it has, and stays away if not. **Until each standby has this, which
  the next `install` brings: stop the standby before a vault host that comes back from an
  image boots, or take that host off the network.** In either case do not start the vault's
  services on it. `verify` names a standby without this.
- Estate installer: `install`, `up` and an upgrade could replace a vault's database.
  After a failover the standby's host was cloned again, which took the promoted
  primary out of service. On a vault host replaced by an empty one the standby was
  cloned from the new and empty database, and the install reported success.
  - `install`, `promote`, `rejoin` and `verify` now read from both sides' files, up or
    down, whose vault it is, and no longer from notes of an earlier run. No side with a
    row that the other lacks is given up: the command says what each side has, and
    changes nothing. A command that was cut short is finished by `rejoin`, or by
    itself.
  - After a power failure, `rejoin` on a returned vault host could stop the promoted
    primary and leave both down. It makes the returned one the standby.
  - A vault host brought back from an older image is recognised. If its standby has
    everything, `promote` makes that one the primary. If both took rows, a person
    decides, and is told what each has. **Stop its standby before it boots, or take it
    off the network, and do not start the vault's services on it**: while they run on the
    older database, a person erased since the image can be read again. `verify` and
    `promote` say so first, with the command that stops them.
  - `promote` and `rejoin` stop nothing while the two hosts do not reach each other on the
    estate's network, and `verify` names that network.
  - A question that a host did not answer, or a command that failed, is no answer: nothing
    is decided by it.
  - `promote` shows that the other side can take over before it stops anything, asks the
    old primary again once it is stopped, and puts it back if the promotion fails, unless
    the standby has rows that it lacks.
  - **An `install` keeps a standby that follows.** It was copied again each time, and the
    vault did not mint meanwhile.
  - **Fail a vault back before you upgrade.** What an earlier release replaced is still on
    its host, in a directory ending in `.stale-<time>`.
- Estate installer: **an erasure did not reach the data directories that `promote`,
  `rejoin` and `install` set aside**, beside the keys that open them. One goes now as soon
  as it is shown to hold nothing the vault lacks. The others, and those of earlier
  releases, are listed by `verify` and `status`; `estate.sh discard-copies` removes them.
- Estate installer: a power cut during a first install, **or in the first minutes after it
  had reported success**, could leave a vault that takes people or cards with files that
  were never on the disk, its keys among them. **On 1.0.0.103 and earlier, run `sync` on
  every vault host after a first install and copy the keys away before the first real
  person or card.** Everything is written out once
  before the vault opens, and an install that was cut goes on from any point. A package
  that was being installed is finished first. No Postgres here starts on the
  distribution's own certificate, which such a cut could leave empty for good.
- Estate installer: after a power cut while PostgreSQL's packages were being installed, a
  vault's database could not be made any more, or ran without any setting of ours, its address
  and TLS among them, and nobody said so. The settings no longer depend on the file that such a
  cut leaves empty. `install`, `promote` and `rejoin` ask Postgres whether they are in force
  after each start, and `verify` says when they are not.
- Estate installer: `verify` and `status` say when the operator's machine has no unseal key
  or installer credential of custody's Vault. An install that was cut could leave them with
  nobody while the vault looked well.
- **Estate installer, security: the vaults' databases wrote parameters into their logs.** With
  a statement that took over five seconds went the identifiers of its people and their wrapped
  keys, or sealed card numbers; an error could name a row, and an install could leave a database
  password. Now only the statement and its time are written. **An upgrade does not delete the old
  files**: `verify` names them, and "Logs of the databases" in docs/ESTATE.md says how to find
  and delete them, the copies that `harvest` and `watch` took among them.
- Estate installer: an install made new keys beside rows that only the lost ones open:
  the KEKs, or `k_index` and the DEK when HashiCorp Vault was empty or
  `XOGTA_VAULT_RESET=yes` was given. It asks the database first, and makes none when
  there are rows or it cannot be asked.
- Estate installer: an install or an upgrade wrote `-kek-version 1` into the keyring's unit,
  also after its KEK was rotated. With the previous KEK still there the keyring did not start.
  With that one retired it was never ready, opened nobody it had, and still wrapped new
  people, under a number that is another key's. The install keeps what the unit says,
  and stops when the vault has keys of a later number. The same install in the middle of a
  rotation of custody's DEK left every existing card unopened. **If you rotated a key on
  1.0.0.103 or earlier**, see "A vault whose keys were rotated on 1.0.0.103" in docs/ESTATE.md.
- Estate installer: an install on a new custody host replaced `vault-operator.env` with the new
  Vault's, and with it possibly the only unseal key of a backup. The one before stays beside it.
  After `/var/lib/vault` is put back from a backup, the install renews the unseal key that the
  host keeps, once the operator's has opened that Vault.
- Estate installer: a vault host cut between its first card or person and its services could
  only be sent from `install` to `promote` or `rejoin` and back. It goes through now.
- Estate installer: custody's units name the versions of `k_index` and the DEK that are in
  use. Without them, a restart of the host during a rotation gave known cards a second
  token, and cards under an older DEK did not open.
- Estate installer: an install took the setting away that makes a vault's commits wait for
  the standby, and a commit that waited at that moment reported success. It stays.
- Estate installer: two programs it sets up called their makers, as they do by
  default, and no longer do.
  - SeaweedFS, on the target: a minute after each start and once a day, when it
    holds 10 GiB or more, it posts its version, the system, how much it holds in
    how many volumes, how many of its parts run and an id of the cluster.
  - Grafana, on the orchestra host: a usage report once a day, update checks
    every ten minutes, and six plugins it downloads by itself on its first start.
    Those on an installed host stay until you remove them
    (`/var/lib/grafana/plugins`).
- **Estate installer, security: any host of an estate, and any user of the
  target, could read, change and delete everything in the target's object store
  without a credential**, past S3 and its TLS, through SeaweedFS's filer, master
  and volume ports, and make an S3 administrator there. Hosts outside the estate
  could not reach these ports.
  - They now listen on the target's loopback, where only root and the store's
    own user reach them. S3's gRPC port asks for a certificate that only the
    store holds. The S3 credentials reach the landing bucket and no other.
  - An `install` of the target sets aside every identity, policy and bucket
    setting that the installer did not write, names them, has the store ignore
    public ACLs, and gives it a new signing key, before S3 answers again. If the
    store does not answer completely that nothing else is left, it stays stopped,
    after a restart of the host too.
  - The rules that keep others out are loaded again every minute. If they had
    gone, `estate.sh status` says so: install the target at once, which looks again.
  - `estate.sh renew-store-credentials` makes new S3 credentials.
  - docs/ESTATE.md, "The object store, and who reaches it", says what the owner
    of an estate that ran with these ports open should do, and how to close them
    today.
- Estate installer: after a full disk on the orchestra host, an `install` failed
  for good. k3s ends its pods, starts others when there is room again, and keeps
  the old ones listed; the installer waited for those too. It clears them, and
  `estate.sh status` counts them instead of calling each one not healthy.
- Estate installer: a `push` to a host with a full disk could leave the setting
  that keeps a vault's standby after a restart empty. The old file now stays.
- Estate installer: the metrics exporters (ports 9100 and 9187) listened on
  every interface of a host and not on the estate address they were given. The
  host's firewall kept others out. An `install` moves them; nothing else
  restarts for it.
- Estate installer: **after a restart, a vault's host could come up without its
  standby, and the vault then did not mint until somebody restarted its
  Postgres.** Postgres can start before the WireGuard tunnel or the VLAN
  interface is up; it then listened on 127.0.0.1 alone, for good. Every service
  may now listen on the estate address before the interface has it. `push` puts
  this on a host that is already installed, without restarting anything. On
  1.0.0.103 and earlier, see docs/ESTATE.md, "After a host restarts".
- Estate installer: a power cut soon after an install, a `promote` or a `rejoin` could
  leave a vault host with empty files, and Postgres did not start with an empty
  certificate. Every file such a host needs is now on the disk before the next step,
  the KEKs, `k_index` and the DEK before anything is wrapped under them. A copy of the
  certificate that is empty or damaged is put right by `install`, `promote` and `rejoin`.
- Estate installer: a custody install that was cut before its end could leave the unseal
  key and the installer's credential with nobody, and could not be run again. No key is
  made and no card taken now before the operator has both on disk, and `install` goes on
  from wherever it was cut.
- Estate installer: the keyring's service no longer goes down with the Postgres on its
  own host, which after a failover is not its database.
- Estate installer: a step that waits says what for. `verify` names `rejoin` for a
  standby that does not start.
- `estate.sh status` and `verify` name a primary that has no synchronous standby
  or does not listen on the estate address, and `verify` fails.
- Estate installer: `estate.sh job` on a job already registered put back the
  defaults of everything it does not set, among them the `recovery_policy` an
  operator had given it in Orchestra, its time limit, and whether it was
  enabled. It keeps them, as it keeps the schedule.
- Estate installer: `ARTIO_ORCHESTRA_IMAGE_TAG`, another tag for the Orchestra
  Master and Agent images, had no effect at the top of the inventory, only
  after a host's private address. It now reaches every host with the
  `orchestra` or `agent` role, and `docs/ESTATE.md` describes it.

### Added
- Estate installer: a vault can keep its keys in a KMS: HashiCorp Vault Transit or Ranger
  KMS, and AWS KMS, Google Cloud KMS and Azure Key Vault, which are tested against simulated
  servers and not yet against the real services. `estate.sh key-custody keyring|custody`
  moves an installed vault into one, checks the keys on the primary and the standby, and
  destroys the old copies. It then moves a vault from one KMS to another with the signature
  of the approver of the one it leaves, keeps that one as the way back until it is given up,
  and makes, seals again under and removes keys (docs/ESTATE.md, "Keys in a KMS"). The default
  is unchanged. Needs the artio-keyring and artio-custody releases with key sets.
- `xogta-approver-<version>-<os>-<arch>.tar.gz`: what an approver signs with, for macOS and
  Linux.
- Estate installer: `ALERT_CHANNELS_FILE` in the inventory names a file of
  alert channels (webhook, Slack, PagerDuty, email) for Orchestra, and
  `ALERT_CA_FILE` the CA of receivers that no public one signs. Both go to the
  orchestra host alone. Until now every install set up two placeholder channels,
  `estate` and `sla`, that looked configured and delivered nothing; they are
  gone. `estate.sh verify` fails when a job names a channel that does not exist
  or is one of those.
- `estate.sh pause` and `resume` turn off the jobs of the estate's Agents for an
  upgrade, and turn the same ones on again.

- `estate.sh backup-keys keyring --for <certificate> --fingerprint <SHA-256>` makes a copy of
  the keyring's keys, encrypted on its host for whoever keeps it. They open it offline with
  `--verify`, which shows them a word that is only in the copy, and `--opened` takes it.
  `verify` warns until a copy with every key of the vault has been opened. `--restore`, on
  the keyring's host, puts a copy back where every key was lost. Until now the two KEKs were on one host and no command copied them.

### Changed
- Estate installer: `promote` and `rejoin` no longer restart the two services
  that hold a key, `artio-keyringd` and custody's `vaultsvc`. They are frozen while
  the database changes hands and then follow it, so a failover needs neither a KMS
  nor custody's Vault to be up. A vault installed by an earlier release is stopped
  and started as before.
- Estate installer: a vault service that cannot get its key is started again for
  as long as it takes; systemd no longer gives up on it.
- Estate installer: `promote` writes down which side it is making the primary and
  finishes that when run again. It no longer reads an unfinished failover out of the
  DSN files; a pair that disagrees with them is refused until `--to` says which side.
- Custody's services may only read the two tables that say which vault the database is
  and what `k_index` it was indexed with.
- Custody's services cannot say that a version of a key was retired. That takes a login that
  exists in the database only while `estate.sh key-custody custody remove` or `rotate` runs.

- Estate installer: `estate.sh restore` gives a lost and replaced vault host back what
  it had, and `install` then puts it on the promoted database. `estate-state` keeps
  what that takes: a copy for each vault, never of a key in the clear, that is never
  replaced by one of another vault, with the older ones beside it.
- Estate installer: `install` and `up` work on a vault that failed over. The database
  stays where the failover put it.

### Documentation
- `docs/ESTATE.md` says how to restore both vaults from a backup alone, step by step, each
  with a mark that keeps it from being run twice or before its turn. The keyring's backup is a
  `pg_dump` made after the day's erasures: a copy of its files keeps the keys of people erased before it.
- `docs/ESTATE.md` says how to upgrade an estate, and to pause scheduled jobs
  while it is done.
- `docs/ESTATE.md` says how a job that leaves no evidence ends since Orchestra
  v1.6.7. It still said that such a run stays `RUNNING` and has to be cancelled.

## v1.10.7 — 2026-12-24

Five modules change and are released with it: `artio-extract/v1.8.5`,
`artio-ship/v1.6.1`, `artio-run/v1.8.4`, `artio-load/v1.6.3` and
`artio-decode/v1.3.4`. Two artio-extract entries below say when to extract a
table again.

### Changed
- Estate installer: in an estate with an Agent, the Orchestra Master's API
  answers only the orchestra host, because it now decides what other hosts run.
  Without one it answers the mesh, as before.

### Fixed
- **artio-extract: a parallel read split on a column that is not numeric (a
  time, a text key) and has repeated values lost rows and read others
  twice**, with the total still right: 12,734 of 200,000 in the case that
  found it. Such a column is read in one part now, with a warning. Extract
  again any table read with `-parallel` (`extract.parallel`) and such a
  `partition_column`: the manifest's part queries say `LIMIT`/`OFFSET` or
  `FETCH NEXT`.
- artio-extract: an incremental window over a MySQL or MariaDB `TIMESTAMP`
  could skip rows written in the hour the session's zone repeats in autumn.
  A window no longer ends in that hour.
- artio-extract: Db2 and Sybase times no longer pass through the extracting
  host's zone. They landed with the host's offset, and on a day its clocks
  change they were wrong: Sybase's by an hour from the change on, which
  could also skip rows of an incremental window, Db2's in the hour that does
  not exist. On a host not in UTC the text changes (`...Z`) and the date and
  time in it do not.
- **artio-extract: `-driver odbc` landed wrong values.** The library it used
  rounded DECIMAL and NUMERIC (`123456789012345678.91` landed as
  `1.2345678901234568e+17`, with nothing said), moved a time that falls in
  the hour the extracting host's clocks skip, and gave no column types, so
  every column landed as text under an empty type. artio-extract reads ODBC
  results itself now. Extract again any table read this way that has values
  of more than 15 digits, and regenerate the schema of a contract written
  from an ODBC extract (`artio-run scaffold -from-manifest`).
- artio-extract: an ODBC or Db2 connection string's password with a space in
  it, or in braces with a semicolon, was masked only in part in the
  manifest.
- **artio-ship: `--dry-run` was not one.** It uploaded a manifest that said
  `SUCCESS`, the signal a downstream job starts on, and with
  `--delete-on-success` deleted a source it had not sent. It now writes a
  local `DRY_RUN` manifest and stops.
- **artio-ship: `--delete-on-success` deleted files it had not sent**: those
  a pattern had excluded, or that arrived during the transfer. It deletes
  what it sent, and keeps and names a file that changed after its checksum
  was taken.
- artio-ship: the rclone backend, the default for S3 and GCS, could not
  transfer: it was not told to use the credentials it was handed, and the
  `aws` and `gcs` remotes named a configuration that does not exist. A GCS
  service account's key is no longer left in a temporary file.
- artio-ship: with rclone, `--include-after` and `--include-before` were the
  wrong way round, an include won over an exclude, `--recursive=false` was
  ignored, the manifest object carried no `manifest_sha256`, a private CA or
  a proxy was not passed on, and a failure did not say why.
- artio-ship: the manifest listed files a pattern had excluded. It lists
  what was sent.
- artio-ship: a malformed pattern or time filter is refused at start-up.
- artio-ship: the `native` backend ignored `--overwrite` and sent every file.
  It honours it now, as rclone does, so by default it skips an object that is
  not older than the file. A credential that may only write still delivers:
  every file is sent, with a warning. `--overwrite true` sends everything,
  with rclone too. `prompt`, which only azcopy can do, and values the flag does
  not have are refused at start-up: rclone took them all for `true`.
- artio-ship: a refusal that will not change (HTTP 401, 403, 404, 405, 501) is
  not retried. A wrong credential took six attempts and five minutes to fail.
- artio-ship: `--delete-on-success` deleted a file that was skipped because
  something was already at the destination, whatever that was. It reads the
  object back first and keeps the file unless the two are the same. Where
  azcopy skipped any file, which it does not name, nothing is deleted.
- artio-run: `-catalogs-file` after the contract path was ignored by `run`,
  which read the default catalogs file instead. `status` and `scaffold`
  dropped every flag after a stray argument. Flags work in any position now.
- artio-extract, artio-load, artio-decode, artio-ship: an argument that is not
  a flag is refused by name. Go's flag package stops there, so
  `-create-if-absent false` turned the flag on and dropped the rest of the
  line. A flag that is on or off takes `=false`.
- Estate installer: upgrading a host that runs Artio Orchestra could report
  "the master pods are not Ready" after a good upgrade, because the wait
  failed when an old pod went away. It asks again until its time is up, and no
  one ask takes longer than 30 seconds: one could wait ten minutes for a pod
  that was gone.
- Estate installer: installing a target again warned that it could not create
  its bucket, because the bucket was there. A target that really has none now
  fails its install; it used to report ready.

### Added
- Estate installer: role `agent`, for a source host. The estate's one Orchestra
  Master then runs jobs on as many machines as have it. The Agent reaches the
  Master's bus over TLS with the host's estate certificate and a database role
  that sees its own host's work only, and signs each run's evidence with a key
  made on that host. `estate.sh job` registers a contract as a job, `api` calls
  the Master, and `signed-bundle` exports a run's evidence to be verified
  offline. A contract with an `extract.watermark_column` is registered as an
  incremental load. See "Running jobs from Orchestra" in `docs/ESTATE.md`.
- `tests/ship-s3`: artio-ship's `native` and `rclone` backends against a live
  S3 server over TLS, in CI. It found the artio-ship faults above.
- artio-ship's manifest says of each file whether it was `sent` or `skipped`,
  and whether a skipped one was read back (`verified`).
- `artio-extract sql -driver odbc` is tested end to end with unixODBC and
  psqlodbc against Postgres, in CI. MySQL's repeated hour is too.

### Docs
- The scope and design papers that code has overtaken (tokenising in the
  extract, the artio-run design, packaging, positioning and two checklists)
  are in `docs/history/`, each saying what has been built since.
- `docs/LICENSING.md` describes the licences as they are: every part of the
  platform is public, and the BUSL parts are free in production below 50
  employees and US$50 million. It still said unlimited production use, and
  that Custody, Keyring and Orchestra were unpublished.
- artio-load's `sql` catalog is recorded as run live, with what that run
  covered (`docs/measurements/2026-12-24-sql-catalog/`).
- README no longer lists commands that were designed and not built: each is
  dropped, or on its module's roadmap.

### Removed
- `ci/oss-release-gate.sh` and `ci/stamp-change-date.sh`: nothing ran them,
  and they checked a licensing split and a fixed Change Date that are gone.

## v1.10.6 — 2026-12-24

artio-extract changes and is released as `artio-extract/v1.8.4`. The other
modules are as at v1.10.5: artio-run `v1.8.3`, artio-load `v1.6.2`,
artio-decode `v1.3.3`, artio-ship `v1.6.0`, artio-secrets `v1.6.0`,
artio-tokstage `v1.4.0`, artio-dq `v1.1.3`, artio-obs `v1.3.1`, artio-catalog
`v1.1.1` and `third_party/iceberg-go/v0.8.0-artio.3`.

The estate installer's fixes come from installing it on eight hosts over three
machines joined by WireGuard, one of them behind NAT: loads from two machines
at once, both vaults failed over to another machine and back, an erasure, and
a standby lost. The release channel builds with Artio Keyring v1.6.6.

### Fixed
- **artio-extract: an incremental extract could skip rows, silently.** It
  happened when the watermark column holds instants (Postgres `timestamptz`,
  Oracle `TIMESTAMP WITH TIME ZONE`, SQL Server `datetimeoffset`) and the
  window's bound was sent without its UTC offset. The database read it in its
  own session's zone: on a host east of that zone, or in SQL Server for values
  stored with a positive offset, the bound was hours in the future, and a row
  that arrived before it was never extracted. West of it, rows were extracted
  late but not lost. With the host, the database and the values all in UTC the
  bound was right, and so were `timestamp`, `datetime` and text columns.
  Bounds now name their offset, and the watermark is recorded in UTC
  (`...+00:00`).
  **Upgrading** is safe from any earlier watermark: the next window opens at
  the earlier of the two readings, so nothing is skipped or read twice. It
  recovers rows skipped since the last run, not before it: where the
  description above fits a table you load incrementally, compare its row count
  with the source and re-extract if they differ.
- artio-extract: Postgres `timestamptz` lands in UTC (`...Z`) from any host.
  It was rendered in the extracting host's zone, so the same row differed
  between hosts. On a host that is not in UTC the text changes with this
  release, and the instant does not; reload a table that uses such a column as
  a key.
- Estate installer: with `TRANSPORT=wireguard`, the default, no vault, standby
  or target host installed. The step that writes the tunnel's key left the
  installer's umask at 077, so what the role made afterwards was root-only:
  apt could not read the PostgreSQL signing key, and the object store could
  not open its data directory. The umask no longer outlives the key file, and
  installing over a host an earlier installer left that way repairs it. An
  estate on `TRANSPORT=vlan` was not affected.
- Estate installer: a host added to an estate running over WireGuard could
  not reach it. The other hosts wrote the new peer to their configuration and
  left the running tunnel as it was. Installing them again now applies it,
  without dropping the sessions there are.
- Estate installer: a vault whose two machines have different core counts could
  not get its standby back after `estate.sh promote`. `max_worker_processes`
  followed the host's cores, and PostgreSQL refuses a standby whose value is
  below its primary's. It is 256 on every host now (`PG_MAX_WORKER_PROCESSES`).
- Estate installer: a failover that stopped part-way, because the rebuild
  failed or the network went, could not be finished: `promote` and `rejoin`
  both refused and the vault stayed stopped. Interrupted a step later, running
  `promote` again failed back to the half-built side. `promote` run again now
  finishes the failover first. To recover a vault stopped by the item above,
  `push` this release, run `install.sh --role <role> ... --skip-setup` on both
  its hosts, then `estate.sh promote` again.
- Estate installer: a service an earlier install left crash-looping is started
  by the next one, instead of being refused by its start limit.
- Estate installer: the keyring host has `/etc/xogta/keyring-operator.env`,
  which gives `artio-keyring` the vault's address, CA and certificate. The CLI
  could not reach an installed vault before (Artio Keyring v1.6.6), and
  docs/ESTATE.md now says how to turn erasure on and run one.
- Estate installer: the source and target roles install python3 and `time`,
  which their job scripts use. On a minimal image every job stopped with 127.

## v1.10.5 — 2026-12-23

Each run's extract manifest is linked to the run's before it. The chain was
documented and artio-extract could write and check a link, but artio-run
never asked for one, so orchestrated runs left manifests with no link.
artio-extract, artio-load and artio-run change and are released together:
`artio-extract/v1.8.3`, `artio-load/v1.6.2` and `artio-run/v1.8.3`. **Install
all three together.** The other modules are as at v1.10.4: artio-decode
`v1.3.3`, artio-ship `v1.6.0`, artio-secrets `v1.6.0`, artio-tokstage
`v1.4.0`, artio-dq `v1.1.3`, artio-obs `v1.3.1`, artio-catalog `v1.1.1` and
`third_party/iceberg-go/v0.8.0-artio.3`.

### Fixed
- artio-run: every extract is given the previous successful run's manifest
  (`-prev-manifest`), found through the checkpoint the state directory already
  keeps, after checking that manifest against its own hash and the digest its
  `run.json` recorded. A run that first replayed an owed batch links to that
  batch's manifest. The manifest's `chain` and `run.json`'s say `first`,
  `linked` or `break` with a reason; an earlier manifest that is missing or
  altered is a recorded break, logged and in the metrics
  (`artio_run_last_chain_state`), never a first run. The first run after an
  upgrade links to the last run's manifest. See *The manifest chain* in
  artio-run/README.md, which also says where the chain does not reach.
- artio-run: a previous manifest that was altered is no longer used to decide
  where an incremental read starts (the run is refused) or as the baseline of
  `row_count_delta_pct_max` (`baseline_damaged`, by the rule's `on_fail`).
- artio-run: two runs of one contract that finish at the same moment no longer
  report a committed run's checkpoint as pending (exit 3) because the other
  published `latest` between its write and its read back.
- artio-load: `-run-chain`, which artio-run passes, leaves the previous run's
  manifest out of the batch key. That key names a window, and with the link in
  it a window extracted again after another run would have loaded twice. Keys
  are the ones earlier versions committed. An artio-load without the flag
  refuses artio-run's command, before committing anything.
- artio-extract: a previous manifest is read when the extract starts, not when
  it ends, so one that is missing costs nothing.
- artio-extract `verify`: the self hash is computed over the manifest's bytes.
  It was computed over a re-encoding, which missed a field added to a manifest
  and reported untouched manifests from older versions as edited.

### Added
- artio-extract `verify -chain <state>/<contract>`, or `-chain <oldest> <next>
  ...`: checks every manifest of a sequence and every link between them.
- `tests/manifest-chain/run.sh`, run by `ci/check.sh`: the three tools over
  SQLite and local Iceberg catalogs: consecutive runs, a retry after a failed
  catalog, a repeated window, business dates out of order, two runs at once,
  an altered and a missing manifest and an empty state directory, with the
  tables' row counts checked throughout.
- The platform demo's key management (`keys/keys.sh`) links a second
  identifier to the customer it erases, reads values written before and after
  the link by either name, and checks that the erasure covers both.

### Changed
- The platform demo's and the scale test's forwarder to Artio Custody's batch
  door presents a client certificate, which Custody v1.6.5 requires. An
  environment made by an older Custody has none and is used as before.
- The release channel builds with Artio Keyring v1.6.5.

## v1.10.4 — 2026-12-23

Every evidence event artio-run writes carries an operation type inside Artio
Orchestra's `OperationType` enum, so a multi-catalog run's signed governance
bundle imports. artio-run is released as `artio-run/v1.8.2`; it is the only
module that changed. The other modules are as at v1.10.3: artio-extract
`v1.8.2`, artio-decode `v1.3.3`, artio-load `v1.6.1`, artio-ship `v1.6.0`,
artio-secrets `v1.6.0`, artio-tokstage `v1.4.0`, artio-dq `v1.1.3`,
artio-obs `v1.3.1`, artio-catalog `v1.1.1` and
`third_party/iceberg-go/v0.8.0-artio.3`.

### Fixed
- artio-run: evidence events for `catalogs_also` steps carried operation
  types outside Artio Orchestra's `OperationType` enum, so the signed
  governance bundle for a multi-catalog run was quarantined. The operation
  type was the step name uppercased, which gave `INGEST:<NAME>` for each
  further catalog and `REPLAY:DESTINATION` / `REPLAY:<NAME>` when an
  unfinished batch was re-offered; Orchestra's importer builds every event
  with `OperationType(...)`, rejects the bundle on the first value outside
  the enum and dead-letters the outcome. Every step artio-run records is now
  mapped explicitly (`governance.OperationForStep`): `extract` -> `EXTRACT`,
  `transfer` -> `TRANSFER`, `ingest`, `ingest:<name>`, `replay:destination`
  and `replay:<name>` -> `INGEST`. Which catalog a step served stays in its
  `event_id` (`<run>:ingest:<name>`), its manifest artifact id and, on
  failure, its `error_category`; those steps' `component_name` is now
  `artio-load`, the tool that ran them, instead of `artio-run`.
- artio-run: the whole-run events on the `-events-out` stream carried
  operation type `RUN`, also outside the enum. Orchestra does not read that
  stream, but it uses the same `EvidenceEvent` shape on purpose, so the run
  events now carry `INGEST` and stay identified by `event_id`
  `<run>:run:<status>` and `component_name` `artio-run`.
- A contract test reads the `OperationType` enum from a vendored copy of
  Orchestra's `schemas/governance/evidence_event.avsc` and holds every
  operation type artio-run emits to it, including a `catalogs_also` run end
  to end (bundles and live stream, through a failed mirror and its replay).

## v1.10.3 — 2026-12-22

The command-line tools' channel (downloads.xogtatech.com/artio): every
default target, AIX included, builds with readable build information, each
tool reports its own repository's release, and the installer checks each
tool against the version its archive records. Release tooling and CI only;
no Go module changed, so every module is as at v1.10.2: artio-extract
`v1.8.2`, artio-decode `v1.3.3`, artio-run `v1.8.1`, artio-load `v1.6.1`,
artio-ship `v1.6.0`, artio-secrets `v1.6.0`, artio-tokstage `v1.4.0`,
artio-dq `v1.1.3`, artio-obs `v1.3.1`, artio-catalog `v1.1.1` and
`third_party/iceberg-go/v0.8.0-artio.3`.

### Fixed
- `release/package.sh` stopped at its last default target, aix/ppc64, and
  published nothing: the build linked AIX with `-s`, which on XCOFF removes
  the symbol table Go finds a binary's build information through, so
  `release/buildinfo.sh` (which refuses a binary `go version -m` cannot read)
  failed on `artio-decode`. AIX is linked with `-w` alone, which gives the
  same size (45,720,778 bytes for artio-decode with `-w` and with `-s -w`);
  every other target keeps `-s -w`, and buildinfo.sh stays strict.
- Every tool in a channel archive was stamped with `ARTIO_VERSION`, so
  artio-etl reported artio-ingest's release instead of its own. Each tool
  now carries its own repository's release: `XOGTA_COMPONENT_VERSIONS`
  (the list `release/estate/package-estate.sh` takes) when it names the
  repository, else `ARTIO_VERSION` for artio-ingest's tools and the release
  tag a sibling's checkout is at (`v1.7.4` -> `1.7.4`); a sibling at no
  release tag is refused (`UNTAGGED_SIBLING`) unless `ARTIO_ALLOW_DIRTY=yes`.
  Each archive lists every tool and its version in `TOOL_VERSIONS`, covered
  by the archive's `SHA256SUMS`.
- `release/install.sh` required every tool to report the requested version,
  which a correct archive with artio-etl at its own release fails. It checks
  each tool against the version `TOOL_VERSIONS` records for it and refuses a
  tool that reports anything else, a tool the list leaves out or names
  twice, a listed tool the archive lacks and a malformed line, before the
  live installation is touched. An archive without `TOOL_VERSIONS` (1.4.0)
  still needs every tool to report the archive's version.

### Added
- CI job `release channel` (inside `ci-required`):
  `release/test/package-test.sh` runs `release/package.sh` for every default
  target with artio-etl, artio-keyring and gomainframe at release tags,
  checks that `go version -m` reads every binary, that each tool carries its
  own repository's version and is listed with it in `TOOL_VERSIONS`, and
  installs this host's archive from the channel directory;
  `release/test/install-versions-test.sh` checks the installer's version
  rules against stub tools. On v1.10.2 the first fails at aix/ppc64's
  build information and the second refuses the correct mixed archive.

## v1.10.2 — 2026-12-22

Fixes from iteration 18. artio-extract is released as `artio-extract/v1.8.2`
(mainframeconv v1.5.1, artio-connect v1.6.2); it is the only module whose
go.mod changed. The other modules are as at v1.10.1: artio-decode `v1.3.3`,
artio-run `v1.8.1`, artio-load `v1.6.1`, artio-ship `v1.6.0`, artio-secrets
`v1.6.0`, artio-tokstage `v1.4.0`, artio-dq `v1.1.3`, artio-obs `v1.3.1`,
artio-catalog `v1.1.1` and `third_party/iceberg-go/v0.8.0-artio.3`. Every
go.mod in the repository now requires each XogtaTech module at one version,
the newest released tag: mainframeconv v1.5.1, gomainframe v1.5.0,
avroguard v0.2.1, `github.com/xogtatech/avro/v2` v2.32.0, artio-connect
v1.6.2, thriftsasl v1.1.0.

### Fixed
- artio-extract required mainframeconv v1.5.0 while artio-decode required
  v1.5.1 (iteration 18 low "extract mainframeconv pin lag"). It now
  requires v1.5.1, so both decode with the same release;
  `THIRD_PARTY_NOTICES.md` names v1.5.1.
- artio-extract requires artio-connect v1.6.2 (was v1.6.1): a negative
  `process.Options.MaxScriptBytes` is refused with
  `process.ErrNegativeLimit` instead of silently meaning the 16 MiB default
  (iteration 18 low "negative MaxScriptBytes defaults"). artio-extract
  sets no value, so it runs with the default as before.
- `artio-extract connect -help` called contract v2 EXPERIMENTAL; it has
  been stable since v1.8.0 (artio-connect's `connectv2`, under its semantic
  versioning). The flag's help and the code comments in artio-extract and
  artio-run (`contract.go`) now say so.
- Nothing caught two modules requiring different versions of the same
  XogtaTech module. `ci/one-version.sh` reads every go.mod in the
  repository (commands, libraries, `deploy/`, `third_party/`), direct and
  `// indirect` requirements, and fails naming each version and its
  requirers when a `github.com/xogtatech/...` module appears at more than
  one; its `--self-test` proves it refuses a split. It runs in
  `ci/check.sh` and in its own CI job inside `ci-required`. On v1.10.1 it
  fails: `mainframeconv v1.5.0 artio-extract/go.mod`,
  `v1.5.1 artio-decode/go.mod`.

## v1.10.1 — 2026-12-22

Fixes from iteration 17 and pentest round 4. artio-extract is released as
`artio-extract/v1.8.1` (artio-connect v1.6.1; the avro fork by its own module
path) and artio-decode as `artio-decode/v1.3.3` (mainframeconv v1.5.1); both
now install with `go install …@version`. The other modules are as at
v1.10.0: artio-run `v1.8.1`, artio-load `v1.6.1`, artio-ship `v1.6.0`,
artio-secrets `v1.6.0`, artio-tokstage `v1.4.0`, artio-dq `v1.1.3`,
artio-obs `v1.3.1`, artio-catalog `v1.1.1` and
`third_party/iceberg-go/v0.8.0-artio.3`. No in-house module requires a
pseudo-version.

### Changed
- artio-extract requires artio-connect v1.6.1 (was v1.6.0). It logs one
  strict-degraded `WARNING:` per process, naming only the rights the
  kernel's Landlock ABI leaves unenforced or to seccomp (iteration 17), caps
  a script connector's sealed copy (`process.Options.MaxScriptBytes`, 16 MiB
  by default), and its CI runs an adversarial connector under every sandbox
  level (pentest round 4, surface C). The manifest's `source.sandbox` still
  records the level (`mode`) and the rest of artio-connect's report, as the
  end-to-end test checks.

### Fixed
- artio-extract and artio-decode install with `go install …@version`
  (iteration 17 low "avro replace blocks `go install @version`"); they were
  checkout-only. Neither go.mod has a `replace`: artio-extract requires
  `github.com/xogtatech/avro/v2` v2.32.0, the XogtaTech hamba/avro fork with
  the GO-2026-5046/5047/5048 fixes under its own module path, and avroguard
  v0.2.1; artio-decode requires mainframeconv v1.5.1. The README's install
  block names `artio-extract/v1.8.1` and `artio-decode/v1.3.3`.
- `kube_secret` (`release/estate/lib.sh`) broke when `TMPDIR` held a space:
  the `--from-file` paths were word-split (iteration 17). Each path is now
  one argument, and the directory is made in `$TMPDIR` explicitly.
- `kube_secret` left its directory of secret values behind when it failed
  part way through, or was killed (iteration 17). It now runs in a subshell
  with its own traps: the directory goes on every way out, a refused key, a
  failed write, kubectl failing, HUP, INT or TERM. A failure returns
  non-zero instead of exiting the caller's shell, which still stops a caller
  under `set -e`.
- `dockerconfigjson` accepted control characters (iteration 17). A
  registry, username or password with one (newline, tab, escape, DEL...) is
  now refused with an error naming which of the three it is, never the
  value. The orchestra role builds the config in an assignment first, so a
  refusal stops the role rather than writing an empty pull secret.
- Stale version mentions (iteration 17): `release/etc/artio-production.env`
  said strict refuses older kernels "from artio-connect v1.5.1"; it now
  states the behaviour of the pinned release. `artio-extract/README.md`
  names v1.6.1 as the pinned connect, `docs/COMPATIBILITY.md` gomainframe
  v1.5.0 (the pin, was v1.3.0), and the env file, extract README and
  `docs/ESTATE.md` describe the single strict-degraded warning.
- Tests, in `release/estate/test/secrets-off-argv-test.sh` (CI): a `TMPDIR`
  with spaces; a refused key part way through, kubectl failing, and a TERM
  to the process group mid-loop each leave no secret directory; a control
  character in each dockerconfigjson field is refused, named and not shown.
  Each fails on v1.10.0.

## v1.10.0 — 2026-12-22

artio-extract changed: it is released as `artio-extract/v1.8.0`, on
artio-connect v1.6.0, and its manifest records the connector's sandbox. The
other modules are as at v1.9.1: artio-run `v1.8.1`, artio-load `v1.6.1`,
artio-decode `v1.3.2`, artio-ship `v1.6.0`, artio-secrets `v1.6.0`,
artio-tokstage `v1.4.0`, artio-dq `v1.1.3`, artio-obs `v1.3.1`,
artio-catalog `v1.1.1` and `third_party/iceberg-go/v0.8.0-artio.3`. No
in-house module requires a pseudo-version. The estate fixes below come from
the SP1 re-rehearsal.

### Added
- artio-extract records the sandbox an installed connector ran in, as
  `source.sandbox` in the manifest beside the transport fields. These are
  artio-connect v1.6.0's `process.SandboxReport` fields, as decided when the
  executable was loaded: `mode` (`on`, `strict`, `strict-degraded` or `off`),
  `os`, the kernel's `landlock_abi`, `seccomp`, `not_enforced` (each
  restriction the kernel did not enforce, with what it leaves open),
  `substituted` (each Landlock right seccomp stood in for) and the logged
  `note`. A compiled-in connector runs inside artio-extract and records
  none. Tests cover three things. The report is copied field for field,
  key for key with artio-connect's JSON. An installed connector's run
  records it end to end. A compiled-in read records none.

### Changed
- artio-extract requires artio-connect v1.6.0 (was v1.5.0). Under
  `ARTIO_CONNECTORS_SANDBOX=strict`, a kernel below Landlock ABI 6
  (Linux 6.12) is now refused. On such a host the operator chooses
  `strict-degraded` explicitly, and it is never a default. It applies what
  the kernel has, lets seccomp stand in where it can, and logs and records
  what is not enforced. `release/etc/artio-production.env` still sets
  `strict`. It now says strict needs Linux 6.12 and carries
  `ARTIO_CONNECTORS_SANDBOX=strict-degraded` as a commented example, with
  the distributions that need it per artio-connect's table: Ubuntu 22.04,
  Ubuntu 24.04 before the 24.04.3 HWE kernel, Debian 12, and RHEL 9.6+ with
  a backport below ABI 6. RHEL 8 and RHEL 9.0 to 9.5 have no Landlock, so
  only `on` runs a connector there. artio-extract's README and
  `docs/ESTATE.md` say the same. A test checks that the shipped file keeps
  `strict` and offers `strict-degraded` only as a comment.

### Docs
- `etc/artio-production.env` and `artio-extract/README.md` state the strict
  sandbox's kernel requirement: Linux 6.12 or later (Landlock ABI 6) with
  seccomp. From artio-connect v1.5.1, strict refuses an older kernel and
  names each missing right. Before 7.1, strict takes away Unix sockets with
  seccomp. They also name what each older kernel leaves open outside strict.

### Fixed
- `rehearse-lxd.sh reboot` comes back on a target host. It asked every unit
  `systemctl is-enabled` accepts, static ones included, and
  `xogta-seaweedfs-health.service` is a static Type=oneshot its timer runs
  every minute, `inactive` between runs, so the reboot waited on it for
  3 minutes and failed. Readiness is now `units_ready` in `lib.sh`: only
  units enabled by name are asked (a timer's oneshot is not; the timer is),
  and an enabled oneshot without `RemainAfterExit` is ready when it ran this
  boot with `Result=success`. A failed unit, a stopped timer and a unit not
  yet started still hold the reboot. v1.9.2's Orchestra readiness (pods and
  the https Master API) and its condition check for `xogta-thp` are kept.
  `release/estate/test/units-ready-test.sh`, run in CI, holds `units_ready`
  to each case against a stubbed `systemctl`.

### Security
- No Secret value reaches a command line, where every user on the host can
  read it (`ps`, `/proc/<pid>/cmdline`). The estate orchestra role created its
  Secrets with `kubectl create secret --from-literal` (the control plane's
  database password and DSNs) and `--docker-password` (the ghcr.io token); it
  now uses `kube_secret` (`lib.sh`), which writes each value with the shell's
  own `printf` to a 0600 file in a 0700 directory that kubectl reads with
  `--from-file`, sends the manifest to `kubectl apply` on stdin and removes
  the files. The image pull secret is built as a `kubernetes.io/dockerconfigjson`
  Secret the same way. The platform demo's cloud scripts
  (`cloud/aws/deploy.sh`, `cloud/aws/bus-agent-secrets.sh`,
  `cloud/azure/deploy.sh`, `scale-gcp/gke/up.sh`) send their Secrets to
  `kubectl apply` on stdin (`put_secret`), as `cloud/artio/daemon.sh` already
  did.
- The estate reveal's clear output is the owner's alone: `reveal.sh` runs
  under `umask 077`, so its work directory, the pipeline files and the
  engine's Parquet output and result are 0700 and 0600, and the output
  directory is set to 0700 even where it already existed.
- `release/estate/test/secrets-off-argv-test.sh`, run in CI, runs
  `kube_secret` and each `put_secret` against a stub that records kubectl's
  arguments (no secret value among them, each value arriving whole), fails
  any shell script in the repository that creates a Secret with
  `--from-literal` or `--docker-password`, and checks the reveal's modes.

## v1.9.2 — 2026-12-22

The estate installer, from the SP1 re-rehearsal. No Go module changed, so no
module is tagged; the modules are as at v1.9.1.

### Fixed
- Estate custody role: the gateway's vaultsvc principal holds
  `vault:reveal-state`. Custody v1.6 keeps a reveal grant's counters in
  vaultsvc's database and the gateway charges them there; without the
  capability every reveal was refused 503 `state` (vaultsvc logged
  `forbidden: gateway lacks vault:reveal-state`). The principals file is
  written by `custody_vault_principals` (lib.sh), and
  `release/estate/test/custody-principals-test.sh`, run in CI, holds both
  principals' capabilities to what they need.
- Estate reveal reads a bounded sample: `reveal.sh` (and with it
  `estate.sh reveal` and the `rehearse-lxd.sh smoke` reveal) reads the
  table's first `REVEAL_ROWS` rows, default 1,000, as the pipeline block's
  `limit`. A clear reveal stays small and bulk leaves sealed: each vault
  reveals at most a grant's `bulk_above` values in the clear per window
  (10,000 per 24 h by default) and refuses the rest `bulk`, so the smoke
  run's whole table (400,000 cards in 1M rows) was refused. `REVEAL_ROWS`
  must be a positive whole number. CI's estate reveal pipeline check now
  also fails a pipeline whose read is not bounded under the default
  `bulk_above`, and checks `REVEAL_ROWS` is applied and validated.
- `rehearse-lxd.sh reboot` waits for an orchestra host to be back: every
  control-plane pod Ready and the Master API answering 200 on https
  `/health/ready` (verified against the estate CA), as `estate.sh status`
  reports. It had reported "every service back after 0s" while
  `xogta-orchestra-api-tls` was not yet running and the API answered nothing
  for another ~70 s: a unit not yet started after the boot reports
  `ConditionResult=no` and was skipped as if its condition had failed. Only
  a unit whose condition was actually checked is skipped now.
  `rehearse-lxd.sh` is linted by CI's estate shellcheck too.

## v1.9.1 — 2026-12-22

Modules released with it: `artio-run/v1.8.1`, `artio-extract/v1.7.1` and
`artio-load/v1.6.1`, each re-pinned to `artio-obs/v1.3.1`, which was tagged
ahead of it. The rest are as at v1.9.0: artio-decode `v1.3.2`,
artio-ship `v1.6.0`, artio-secrets `v1.6.0`, artio-tokstage `v1.4.0`,
artio-dq `v1.1.3`, artio-catalog `v1.1.1` and
`third_party/iceberg-go/v0.8.0-artio.3`. No module requires a
pseudo-version. The blogstack cryptobench (not shipped) is re-pinned from
artio-keyring client v1.5.0 to v1.6.0.

### Security
- A customer telemetry endpoint is named in an error or log line by its
  origin only, `scheme://host[:port]` — never its user info, path or query,
  any of which can carry a credential (a per-tenant path, an `api_key`
  parameter). artio-run's lineage error (`EmitError`) printed the
  OpenLineage collector URL whole, and with it the `*url.Error` that
  `http.Client` wraps around a transport failure, which repeats the request
  URL; it now prints `governance.Origin` of the URL and the failure without
  the URL (an address that does not parse is not echoed at all). artio-run's
  "pushing run metrics" warning logged the Pushgateway address whole; it now
  logs the origin. artio-obs' Pushgateway push and OTLP export already named
  the origin but passed the client's `*url.Error` through, which repeated
  the path (including the job and grouping labels) and the query; both now
  drop it (`endpoint.WithoutURL`). artio-ship's webhook already did.
  Tests: a collector, gateway and OTLP endpoint with user info, a path and
  an `api_key`/`token` query, unreachable and answering 500, give errors
  that name the origin and none of the rest; they fail on v1.9.0. With
  artio-run on artio-obs v1.3.1, the "pushing run metrics" warning's error
  attribute no longer carries the gateway's path or query either (a test
  pushes to an unreachable gateway; it fails on artio-obs v1.3.0).
- ci.yml's comment no longer calls `ci-required` the one check branch
  protection requires: protection requires it and the six security-scan
  checks.
- Estate: the Artio Orchestra Master API is served on the mesh over https
  only. The chart's Service stays ClusterIP (the plain-http NodePort on
  30080 is gone, and an earlier install's is turned back), and
  `xogta-orchestra-api-tls` (stunnel) answers on port 30443 with the host's
  estate certificate; the role's readiness check and `estate.sh status`
  verify it against the estate CA.
- Estate source hosts run every job under `etc/artio-production.env`: the
  source archive ships it (package-estate.sh did not) and `role/run.sh` loads
  it after `source.env`, so connectors load only signed, under the strict
  sandbox. The role creates the connectors and trusted-keys directories,
  owned by root.

### Fixed
- The platform demo's Artio Orchestra Agent starts again. Since Artio
  Orchestra v1.6.0 the Agent verifies every Orchestra-signed token against
  the issuer's public keys and refuses to start with
  `ARTIO_ORCHESTRA_IDENTITY_ISSUER_URL` set but no
  `ARTIO_ORCHESTRA_IDENTITY_ISSUER_PUBLIC_KEYS_FILE`; the demo set only the
  URL, so the Agent exited at startup and day 1 waited for it until the
  run's timeout. `artio-orchestra/up.sh` now gives Master and Agent the
  public-key bundle it already writes (`issuer-public.pem`), and stops at
  once, with the end of the Agent's log, if the Agent exits at startup.
- Estate reveal (`roles/target/reveal.sh`) delivers the clear values to a
  `file` connection on an absolute local directory
  (`<work>/reveal/<label>/out/out.parquet`) instead of a landed table under
  `--warehouse`, which artio-etl v1.7.0 refuses (`EGRESS_REFUSED`: a landed
  table is not on premises). CI now runs the estate's reveal pipeline, every
  mode, through `artio-etl validate` at the pinned release (v1.7.0), so a
  pipeline that engine refuses fails CI; the v1.9.0 pipeline fails it.
- Estate orchestra role: the notification channels are https placeholders
  (Orchestra v1.6 refuses plain http, and master-control crash-looped while
  the role said ready), and "ready" now means every pod of each release
  Ready (`kubectl wait`), no container restarting for a minute, and the API
  answering over https. `estate.sh status` lists the orchestra host's pods
  with readiness and restarts and marks an unhealthy one.

## v1.9.0 — 2026-12-22

Modules released with it: `artio-run/v1.8.0`, `artio-extract/v1.7.0`,
`artio-load/v1.6.0`, `artio-ship/v1.6.0`, `artio-decode/v1.3.2`, and the
libraries tagged ahead of it so that every command links them:
`artio-secrets/v1.6.0`, `artio-tokstage/v1.4.0`, `artio-dq/v1.1.3`,
`artio-obs/v1.3.0` and `third_party/iceberg-go/v0.8.0-artio.3`.
artio-catalog (`v1.1.1`) is as at v1.8.0. No module requires a
pseudo-version.

### Security
- artio-load hands its proxy rule to the iceberg-go fork's REST catalog:
  right after `ProxyStartup`, `rest.SetProxy(unity.ProxyFunc())`, so the
  catalog's own transports (the catalog's and the OAuth token endpoint's)
  keep loopback, link-local and metadata addresses and the in-cluster
  Kubernetes API direct and use the rule's `NO_PROXY`, instead of
  `http.ProxyFromEnvironment`. Tests: after startup a REST catalog at
  `kubernetes.default.svc` is not sent to the proxy and one at an ordinary
  host is (a CONNECT recorder; the test fails if `SetProxy` is not called),
  and a malformed variable stops startup.
- The iceberg-go fork's REST catalog no longer lets the server's
  `/v1/config` defaults or overrides move `oauth2-server-uri` (or
  `rest.authorization-url`) or `uri` to another scheme or host, or set
  `rest.tls.skip-verify` true (ARTIO-PATCHES.md, 6). An override pointing
  the token endpoint at another host received the client's credential at
  the next token request; a skip-verify override turned off certificate
  verification the operator never asked to turn off. Each is now refused
  when the catalog is opened, naming the key; whether the certificate is
  verified is the operator's setting alone. artio-load picks it up with the
  same re-pin as `rest.SetProxy`.
- artio-dq: `matches_pattern` on the backtracking (lookaround) path sets a
  1 s match timeout. A pattern such as `^(a+)+(?=b)$` takes exponential time
  (3.24 s at 24 characters, doubling per character) and used to hang the run;
  now the first match that runs out of time fails the rule (`warn` with
  `on_fail: warn`), naming the timeout and the value's shape, and the rest of
  the column is not offered another timeout. A timeout no longer counts as an
  ordinary mismatch.
- artio-load (Unity): `ARTIO_UNITY_HOST` is validated exactly, not by prefix.
  It must be the workspace's https origin — no user info (which can hide the
  real host), path, query or fragment, no port other than 443 unless
  `ARTIO_UNITY_ALLOW_PORT=1`, and not a loopback, link-local or cloud-metadata
  address or a number a resolver may read as one. The value is normalised to
  `https://host[:port]`. (The redirect half — no cross-host or downgraded
  redirect replaying the client secret — was fixed earlier; it now also has a
  test for a same-host plaintext or other-port redirect.)
- The own-link endpoint rule (`CheckArtioEndpoint` in artio-run,
  artio-secrets, artio-ship, artio-extract and artio-tokstage, and
  artio-ingest-api's `endpoints.py`) refuses user info, a query or fragment,
  link-local and cloud-metadata hosts (169.254.0.0/16, fe80::/10,
  IPv4-mapped forms, fd00:ec2::254, fd00:ec2::23, metadata.google.internal)
  and numeric host spellings (2852039166, 0xa9fea9fe), where it accepted
  them. Every Go copy is identical, with the same strict test, and the copies
  test now covers the test file as well.
- Proxies: an always-direct destination written in a form the URL parser
  does not read as an address was proxied. `2852039166`, `0xa9fea9fe`,
  `0251.0376.0251.0376` and `169.254.43518` (inet_aton's forms of
  169.254.169.254) and `64:ff9b::a9fe:a9fe` (its NAT64 form) are an address
  to a resolver that reads the host as inet_aton does, so a metadata or
  loopback request in those forms could hand its token to the proxy. Every
  copy of the rule (the Go `proxy.go` in each module, artio-obs's egress,
  artio-ingest-api's `egressproxy.py`) now reads a host of one to four
  numeric parts as inet_aton does and an address in `64:ff9b::/96` as the
  IPv4 address it embeds, for always-direct only (docs/PROXY.md).
  `docs/proxy-conformance.json` has 24 new cases (non-canonical
  169.254.169.254, 127.0.0.1, fd00:ec2::254 and fd00:ec2::23, and forms that
  are names), which every implementation in the estate passes.
- artio-run egress (pentest 2026-12-21, B-01): a local path was local by its
  spelling (`contract.LocalPath`, and the reverse `file` connection default),
  so a lake path or a reverse delivery base that was, or was a symlink to,
  a mount of a network or FUSE filesystem (NFS, SMB/CIFS, 9p, an S3 FUSE
  mount) received classified or revealed values in the clear with no
  `permitted` stated. The path (or its nearest existing parent) is now
  inspected with `fstatfs`; only filesystems known to be local disks count
  (Linux, macOS and Windows lists in `artio-run/README.md`), and anything else is
  `protected`, naming the filesystem, in `validate` and `run`. artio-etl
  checks the directory each delivered file is written in again, by its open
  descriptor, up to the rename.
- artio-run sealed export (E-7): `sealed_export.path` was joined to the base
  lexically, so a directory on it that was a symbolic link took the sealed
  file outside the base. Each directory is now opened beneath the base
  without following links (`os.Root`); a link on the path is refused before
  the vault is asked, and the file is staged and linked to its final name in
  the directory as opened.
- The iceberg-go fork's REST catalog takes its proxy function from
  `rest.SetProxy` (ARTIO-PATCHES.md, 5) instead of a hard-coded
  `http.ProxyFromEnvironment`, which proxied loopback, link-local and
  metadata addresses and the Kubernetes API unless `NO_PROXY` named them.
  artio-load picks it up once the fork is tagged `v0.8.0-artio.3` and
  artio-load sets it from its proxy rule at startup.

- One proxy rule, as test vectors: `docs/PROXY.md` is the rule and
  `docs/proxy-conformance.json` its vectors, which every implementation in
  the estate loads in its tests (here: the Go `proxy.go` in every module
  that carries it, now including artio-obs, and artio-ingest-api's
  `egressproxy.py`; other repositories diff-check their copy of the file
  against this one). The copies had drifted; each is fixed to the vectors:
  - a `NO_PROXY` entry `IP:port` now exempts that port only (the port was
    dropped, so the exemption silently covered every port of the address);
  - `fd00:ec2::23`, `kubernetes.default.svc.*`, IPv4-mapped loopback and
    link-local addresses and zoned `fe80::` addresses are always direct;
  - a malformed `NO_PROXY` entry (a URL, a path, a bad or empty port, a
    CIDR with a port, a misplaced wildcard, `a..b`, a partial address such
    as `10.0.0`) is refused at startup naming the variable and the entry's
    position, where most were accepted and matched nothing or something
    unintended;
  - an upper-case and a lower-case spelling of one variable set to
    different values is refused instead of one silently winning;
  - a name entry no longer matches an IP-literal destination;
  - a proxy URL without a port is recorded and used with the scheme's
    default port written.
- artio-obs reaches the OTLP endpoint and the Pushgateway through its own
  copy of the proxy rule (`internal/egress`) rather than the pinned
  artio-secrets', so the rule it applies is the one in this tree.
- Telemetry and webhook clients follow a stated boundary rule. An OTLP
  collector, a Pushgateway, an OpenLineage collector and an artio-ship
  webhook receiver are the customer's systems (artio-etl ADR 0004): plain
  `http` to them is allowed, warned once naming the origin (never the
  path), and recorded; it is not refused. Artio's own rules are enforced:
  the address must be `http`/`https` with a host, user info in it is
  refused, and a redirect is followed only to the same scheme, host and
  port, so no header or body is replayed to another host.
  - artio-obs (`trace.FromEnv`, `OTLP.Export`, `metrics.Push`): the
    endpoint is checked as above; OTLP headers that carry a credential are
    sent over `http` only to a loopback address, otherwise tracing is off
    and the error says to use https. Before, any scheme was accepted, a
    credential header went over plain http to any host, and a 307/308 to
    another host replayed the export with its headers.
  - artio-run: `-openlineage-url` and `-metrics-push` are checked before
    the run creates state (a malformed one refuses the run); lineage now
    goes through the proxy rule (`ProxyTransport`, which Go's default
    client lacked: no always-direct hosts, no malformed-variable refusal)
    with same-origin redirects; `run.json` records `telemetry`, one
    `{kind, origin, transport}` per OpenLineage collector, Pushgateway and
    OTLP collector (`tls` or `plaintext`). A lineage URL of 4 to 14
    characters no longer panics on the `/api/v1/lineage` suffix check.
  - artio-ship: `--webhook-url` is checked at validation; the webhook goes
    through the proxy rule with same-origin redirects, its errors name the
    origin and never the path (often the token), a non-2xx answer is
    reported instead of ignored, and the manifest records `webhook`
    (`{origin, transport}` or `null`).
  - artio-load: the Databricks Unity client follows a redirect only to the
    workspace's own scheme, host and port. Before, a 307/308 from the token
    endpoint to another host replayed the service principal's
    `client_secret` in the body.
- artio-run writes `REDACTED` for the value of every URI query option whose
  name says it is a secret (`password`, `secret`, `token`, such as MongoDB's
  `tlsCertificateKeyFilePassword`) in a connector's `-options` when it
  records the step's argv in run.json. The step itself gets the options
  unchanged; the MongoDB connector warns that the URI carries a secret.
- Correction to v1.8.0's "Every HTTPS client honours `HTTPS_PROXY`/
  `NO_PROXY`, through one rule": at v1.8.0 the OpenLineage and artio-ship
  webhook clients used Go's default client. With the above, the clients
  that follow the rule (`proxy.go`) are: the Vault, AWS Secrets Manager and
  Azure Key Vault clients (artio-secrets, artio-ship), the reveal client
  (artio-run), the tokenize client (artio-extract, artio-tokstage), the
  Unity client (artio-load), the OTLP exporter, Pushgateway push and
  `trace.Transport` (artio-obs), the OpenLineage client (artio-run), the
  artio-ship webhook, and artio-ingest-api's clients (`egressproxy.py`).
  Object-store SDKs and copy tools (artio-ship's backends), the Iceberg
  REST catalog client (artio-load, iceberg-go) and database drivers use
  their own proxy handling.
- artio-obs and artio-tokstage are libraries the commands pin by tag: the
  commands pick up these artio-obs and tokclient changes when the next
  release tags them and repins (artio-run, artio-extract, artio-load).

### Changed
- Every command at its libraries' releases: artio-run, artio-extract,
  artio-load and artio-ship require artio-secrets v1.6.0; artio-run,
  artio-extract and artio-load artio-obs v1.3.0; artio-extract and
  artio-load artio-dq v1.1.3; artio-extract artio-tokstage v1.4.0,
  artio-keyring `client/v1.6.0`, avroguard v0.2.0, gomainframe v1.5.0 and
  mainframeconv v1.5.0; artio-load the iceberg-go fork v0.8.0-artio.3 and
  thriftsasl v1.1.0. The platform demo installs artio-connector-mongodb
  v0.6.0 as its out-of-process MongoDB connector (was v0.5.0).
  `THIRD_PARTY_LICENSES.txt` regenerated.
- artio-decode installs from the release's checkout, as artio-extract does
  (README, docs/INSTALL.md): its `replace` selects the hamba/avro fork.
- docs/PROXY.md states two rules every JVM component follows: an explicit
  `-Dhttps.proxyHost` or `-Dhttp.proxyHost` wins over the variables, with a
  warning for each `-D` value that disagrees and the always-direct
  destinations still direct (artio-dr, Orchestra's runners and artio-etl's
  reveal jar); and the known limit of a JVM handed the rule as
  `http.nonProxyHosts`, which cannot name inet_aton's hex and octal
  spellings (the JDK refuses them as addresses unless
  `jdk.net.allowAmbiguousIPAddressLiterals=true`) or two IPv6 spellings of
  the metadata addresses: the eight vectors it proxies are listed.
- artio-obs requires artio-secrets v1.6.0. artio-decode requires
  gomainframe v1.5.0 and mainframeconv v1.5.0, and, because mainframeconv
  now reads Avro through avroguard, carries the hamba/avro `replace` that
  artio-extract has (GO-2026-5046/5047/5048): it installs from the tag's
  checkout too. The iceberg-go fork requires thriftsasl v1.1.0.
### Fixed
- tokclient no longer turns every 400 from the vault's batch door into
  "vault-token is for card numbers": it reports the server's reason (the
  `error` field or the text, at most 200 characters, with any word that
  could be a value or a credential replaced by `<redacted>`), and gives the
  card-number guidance only when that reason says a PAN was malformed. The
  SP1 demo's 400 was "Client sent an HTTP request to an HTTPS server", and
  the old message sent the debugging toward the data.
- The platform demo reaches Artio Custody's batch door again. Since Artio
  Custody v1.5.0 every link in its test environment is https, the batch
  door (tok-tokenize :8081) included, and the demo's forwarder still relayed
  plain http to it: tok-tokenize answered "Client sent an HTTP request to an
  HTTPS server" (400), the estate stopped at "custody-batch-door not ready"
  (day 1's estate-phase-3, the keys step), and every card-number column
  failed to tokenize. The forwarder (`deploy/platform-demo/estate.sh`, and
  `deploy/scale/ci/run.sh` alike) now makes that link over TLS, verifying
  tok-tokenize's certificate and name against the test environment's CA,
  and serves the door on 127.0.0.1 only, under the
  `ARTIO_ALLOW_LOOPBACK_HTTP=1` the demo already sets. A forwarder made by
  an older estate is made again. The check for a restarted Custody Vault
  asks its in-container dev listener (127.0.0.1:8210), as the test
  environment's own scripts do.
- The platform demo's KEK rotation runs again. Its stand-in approval record
  carried a `_note` key, and artio-keyring v1.5.x reads an authorization
  strictly: `the authorization is not a rotation authorization: json:
  unknown field "_note"`. The rotation was refused, the keys step went on to
  retire KEK v1 regardless, and the keyring restarted with v2 alone could
  not open the keys still wrapped under v1 (`keyring not ready`). The record
  now carries only the authorization's own fields (its file name still says
  it is the demo's stand-in), and a refused rotation stops the step before
  anything is retired.
- The README and docs/INSTALL.md no longer say artio-extract installs with
  `go install <path>@<version>`: artio-extract v1.6.0's `go.mod` has a
  `replace` (the XogtaTech hamba/avro fork, which keeps upstream's module
  path), and Go refuses such a module by path. It is installed from the
  tag's checkout, as the README now shows; the other commands install by
  path as before.

## v1.8.0 — 2026-12-21

Modules released with it: `artio-run/v1.7.0`, `artio-extract/v1.6.0`,
`artio-load/v1.5.0`, `artio-ship/v1.5.0`, `artio-decode/v1.3.1`, and the
libraries tagged ahead of it so that every command links them:
`artio-secrets/v1.5.0`, `artio-tokstage/v1.3.0`, `artio-dq/v1.1.2` and
`artio-obs/v1.2.2`. artio-catalog (`v1.1.1`) and the iceberg-go fork
(`third_party/iceberg-go/v0.8.0-artio.2`) are as at v1.7.2. Before the
library tags, a command built from main linked artio-secrets v1.3.0 and
missed the https, redirect, endpoint and proxy rules below. Built against
artio-connect v1.5.0, artio-hana v0.3.0, gomainframe v1.4.1, mainframeconv
v1.4.0, avroguard v0.1.1, thriftsasl v1.0.2 and artio-keyring
`client/v1.5.0`; the out-of-process MongoDB connector is
artio-connector-mongodb v0.5.0. Released in the SP1 wave with Artio
Custody v1.5.1, Artio Keyring v1.5.1, Artio DR v1.5.1 and Artio Orchestra
v1.5.0.

### Security
- artio-ingest-api's HTTP clients follow the same proxy rule as the Go
  commands (`egressproxy.py`): the vault and Orchestra calls, the git
  provider, the Iceberg REST catalog and the OIDC provider (whose httpx
  client now uses a transport that decides per request) honour
  `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY`; loopback, link-local and cloud
  metadata and the in-cluster Kubernetes API are always direct (urllib and
  httpx proxied them unless `NO_PROXY` named them); a malformed variable,
  or an `https://` or `socks5://` proxy, which Python's clients would
  reach in clear, stops the API at startup naming the variable and not its
  value; a proxy in use is warned once with credentials redacted, and
  `/v1/health` reports it as `proxy`. Tests run a vault call through a
  CONNECT proxy with TLS verified against the destination, refuse a
  certificate for another name inside the tunnel, and check the OIDC
  transport, `NO_PROXY`, the always-direct hosts and the startup refusal.
- artio-obs's exporters (the Pushgateway push, the OTLP exporter and
  `trace.Transport` over a nil base) use artio-secrets' `ProxyTransport`
  in place of Go's defaults, which proxied link-local and metadata
  addresses and the Kubernetes API and accepted a malformed variable. A
  malformed variable fails the push, leaves tracing off with the error
  (`trace.FromEnv`), or fails the wrapped request; it is never ignored.
- Every HTTPS client honours `HTTPS_PROXY`/`NO_PROXY`, through one rule
  (`proxy.go`, kept identical in artio-secrets, artio-ship, artio-run,
  artio-extract, artio-tokstage and artio-load, with a test that the copies
  match). The Vault clients in artio-secrets and artio-ship and the
  Databricks Unity client in artio-load built a transport with no proxy and
  always connected directly; the other clients honoured the variables with
  no exemptions. Now https goes through a CONNECT tunnel with TLS verified
  against the destination, never the proxy; loopback, link-local and cloud
  metadata (169.254.0.0/16, fe80::/10, `metadata.google.internal`,
  `fd00:ec2::254`) and the in-cluster Kubernetes API are always direct, so
  an Azure managed-identity token request never reaches a proxy; a
  malformed proxy variable is refused before any connection, naming the
  variable and not echoing its value; and a proxy in use is announced once
  per process on stderr with its credentials redacted. The redacted proxy
  (or `null`) is recorded as `proxy` in run.json (forward and reverse), the
  extract manifest, the artio-ship manifest and the ingest manifest. Tests
  run a Vault read, an artio-ship AppRole login and a Unity tag call through
  a CONNECT proxy, refuse a certificate for another name inside the tunnel,
  and check `NO_PROXY`, the always-direct hosts, malformed values, redaction
  and the recorded field.
- Links to Artio's own services follow a redirect only to the same scheme,
  host and port (`SameOrigin` in `endpoint.go`, replacing `NoDowngrade`, in
  artio-secrets, artio-ship, artio-run, artio-extract and the new copy in
  artio-tokstage). The old policy stopped only https-to-http, so an https
  Vault answering 307/308 with another https host had Go replay
  `X-Vault-Token` and the request body (an AppRole `secret_id`) there. A
  redirect to another host or port is now refused, naming both ends. The
  AWS Secrets Manager and Azure Key Vault clients in artio-secrets, which
  had Go's default policy, use the same one. Point `VAULT_ADDR` at the
  address that serves requests (a load balancer or the active node), not at
  a standby that redirects.
- The https rule is enforced where each client is built, not only by the
  programs that build it: `tokclient.New` (artio-tokstage) refuses a vault
  endpoint that is plain http to a remote host, or to loopback without
  `ARTIO_ALLOW_LOOPBACK_HTTP=1`; artio-secrets' `AWS.Endpoint`,
  `Azure.AuthorityHost` and `Azure.VaultEndpoint` are held to the rule
  before any credential is used; a `secrets.Vault` built directly refuses
  `VAULT_SKIP_VERIFY=true` as `VaultFromEnv` does, and artio-ship's Vault
  client refuses it instead of ignoring it.
- Egress: a UNC path (`\\server\share`, `//server/share`,
  `\\?\UNC\server\share`, or any path that starts with two separators) is
  never a local directory, on any OS. On Windows a reverse `file` connection
  whose base was a UNC share took the local-directory default and was
  `permitted` clear values; forward, `LocalPath` treated such a path (and
  `file://host/...`) as local everywhere. Both are now `protected` unless
  the connections or catalogs entry, the contract or the run says otherwise.
- Every binary archive ships `etc/artio-production.env`
  (`release/etc/artio-production.env`): the production environment, with
  `ARTIO_CONNECTORS_TRUSTED_KEYS` set (installed connectors must be signed)
  and `ARTIO_CONNECTORS_SANDBOX=strict`. A test loads the shipped file and
  checks that artio-connect reads it as signatures required and the strict
  sandbox, and that an unsigned connector is refused without being run.
  Defaults are unchanged; production loads this file.
- artio-run (reverse): the artio-etl a reverse run invokes is given the
  run's egress (`ARTIO_EGRESS` set to the effective `-egress`), since
  artio-etl now applies the same egress rule itself. A `-egress` that
  differs from an inherited `$ARTIO_EGRESS` can no longer make the engine
  answer differently from artio-run's own check. The egress rule's case list
  is shared with artio-etl (`artio-run/internal/reverse/testdata/egress-conformance.json`,
  a copy of artio-etl's `testdata/egress/conformance.json`) and both repos run it.

- The connections file (`ARTIO_CONNECTIONS_FILE`) and the catalogs file
  (`ARTIO_CATALOGS_FILE`) are read strictly by artio-run and
  artio-ingest-api: a key the schema does not have is refused before
  anything runs, with the entry and the key named. A misspelled `egress`
  used to be dropped, leaving the destination at its default, and a
  misspelled kafka `tls` was dropped toward plaintext with a warning. A
  kafka, file or sftp connection takes only its documented properties;
  `egress` is `protected` or `permitted`, a catalog's `access` is `read` or
  `readwrite`. The schema is in `docs/CONFIG-FILES.md`, and as data in
  `docs/config-keys.json`, which artio-etl reads the same files against. The
  Ingest API no longer treats a catalogs file it cannot read as an
  environment with no catalogs: it answers with the error.
- A catalog's `rest.tls.skip-verify` is `true` or `false`; any other value is
  refused by artio-run, artio-ingest-api and artio-load, where the REST
  client used to read it as false. `true` is the catalog owner's choice and
  is still honoured, but said: artio-run warns at validate and at run and
  records the catalog in `run.json` (`catalog_tls`), and artio-load warns
  and records `"catalog_tls": "skip-verify"` in its ingest manifest. In a
  catalogs file it is given in `properties`, not `propertiesRef`.
- Links to Artio's own services are https only, certificate and host name
  verified: `VAULT_ADDR` (artio-secrets, artio-ingest-api), artio-ship's
  `-vault-addr`, Custody and Keyring (`ARTIO_VAULT_URI`, `ARTIO_KEYRING_URI`)
  in artio-extract, artio-run's reveal client and the Ingest API's readiness
  check, and `ARTIO_ORCHESTRA_URL` in the Ingest API. Plain http to a remote
  host used to be accepted silently by artio-extract, artio-secrets,
  artio-ship and the Ingest API, and by artio-run under
  `ARTIO_REVEAL_ALLOW_PLAINTEXT`. It is now refused at startup. Plain http
  to a loopback address (127.0.0.0/8, ::1, localhost) is allowed only with
  `ARTIO_ALLOW_LOOPBACK_HTTP=1`, for development on one host, and is warned
  on stderr each time. `ARTIO_REVEAL_ALLOW_PLAINTEXT` is gone, and so is
  artio-ship's default Vault address of `http://127.0.0.1:8200`: the address
  comes from `-vault-addr` or `VAULT_ADDR`. A redirect never takes a Vault,
  Custody or Keyring request from https to http, and the Ingest API's calls
  to Orchestra no longer follow redirects. The platform demo, the scale run
  and `deploy/vault` set `ARTIO_ALLOW_LOOPBACK_HTTP=1`.
- artio-run hands a control file's data file to artio-extract open. Once
  the file is checked and its identity pinned, artio-run opens it again,
  confirms it is the same file, and passes that open file to the extract: an
  inherited descriptor on Unix, an inherited handle on Windows, named by the
  new `-data-fd` flag of `artio-extract unload` and `files`. Every read of
  the data file in the extract (the framing check, the hash, the decoders)
  goes to that file, never to the path. Before, the extract opened the path
  between artio-run's two pin checks, so a file swapped in during the extract
  and swapped back before the second check was read and went unnoticed. The
  checks before and after the step remain; the one after still catches a
  change made to the pinned file itself.
- artio-run: a control file's `data_file` is judged on the file it resolves to,
  not only on its name. A symlink planted in the landing directory that
  points outside the feed is refused; one to a file inside the feed is
  followed, and the run reads the resolved path. The check opens the file
  once (without following a link in its last element on Unix) and verifies
  the opened file: on Linux and Windows its real location, from the open
  handle, must be within the feed too, which on Windows covers junctions and
  other reparse points `filepath.EvalSymlinks` leaves in place. The file's
  identity is pinned: the size and digest reconciliation opens it only if it
  is still the same file, and it is checked again before and after
  artio-extract reads it, so a file swapped in after the check fails the run.

- The GKE scale-run agent image (`deploy/platform-demo/scale-gcp/gke/agent.Dockerfile`)
  no longer pipes `install.sh` into `sh`: it downloads it to a file and runs it
  only when its sha256 matches `INSTALL_SHA256`, which `up.sh` computes from
  the copy it uploaded to the release bucket. Its shell runs under
  `pipefail`, and the Orchestra checkout installs with `-c constraints.txt`,
  so every Python package is at its pinned version.
- artio-extract moves to `github.com/xogtatech/avro/v2` v2.31.0-artio.2. The fork's own
  manifest now requires klauspost/compress 1.20.2 and golang.org/x/mod 0.40.0
  (this module already resolved a fixed compress), and its date and
  time-millis encoders refuse values outside int32 instead of wrapping. The
  fork's zstd encoder is not reached from here; govulncheck is clean.

- Estate installer (`release/estate/install.sh`): `XOGTA_DOWNLOAD_TOKEN` was
  word-split onto curl's command line, so curl got an Authorization header
  with no token plus a stray URL made of the token, which it could try to
  resolve and fetch as a host, leaking the token to DNS or the network. The
  token is now sent as one whole `Authorization: Bearer` header on curl's
  stdin, never on its command line. `release/estate/test/pinned-downloads-test.sh`
  checks it.
- artio-extract kafka: TLS to a broker always verifies the certificate chain
  and the broker's hostname. `ssl.endpoint.identification.algorithm` set
  empty used to turn the hostname check off (the chain was still verified);
  it is now refused, with what to do instead: put the name or IP address the
  brokers are reached at in their certificates' subjectAltName, or set the
  new `artio.ssl.server.name` to the name the certificates carry, which is
  verified in place of the dialled host.
- The Vault clients (artio-secrets, artio-ship, artio-ingest-api) always
  verify the Vault's certificate and name. `VAULT_SKIP_VERIFY=true` is
  refused with an error naming `VAULT_CACERT` instead of turning
  verification off; artio-ship's `--vault-skip-verify` is removed and
  `--vault-cacert` (default `$VAULT_CACERT`) added, so a Vault with a private
  CA is verified against it.
- artio-extract decodes Avro with `github.com/xogtatech/avro/v2`
  v2.31.0-artio.1, a XogtaTech fork of `github.com/hamba/avro/v2` v2.31.0 with
  backported fixes for GO-2026-5046 (CPU exhaustion), GO-2026-5047 (integer
  overflow) and GO-2026-5048 (unbounded map allocation), selected by a
  `replace` in `artio-extract/go.mod`. Upstream hamba is archived with no
  fixed release. govulncheck no longer reports the three. avroguard still
  checks every block first. The fork is dropped when hamba publishes a fixed
  release.
- CI's govulncheck steps (every Go module, and the generators in
  `scale.yml`) fail on any reachable vulnerability; they no longer only warn
  about one without a fixed release. SECURITY.md and the feed reader's
  comment describe the fork instead of "no fix".
- artio-tokstage FPE: an input or tweak longer than 2^32-1, which the
  32-bit length fields of SP 800-38G's P block (and the tweak's length
  prefixes) cannot carry, is refused rather than wrapped.
- gosec reports no high- or medium-severity finding in any module. The
  false positives are suppressed one by one with `#nosec <rule> -- <reason>`.
- The Kerberos test cluster (`tests/kerberos-cdp`, never released) carries
  its passengers at patched releases: Jetty 9.4.58, Kerby 2.1.2, ZooKeeper
  3.8.8 (client only), Avro 1.11.4, commons-compress 1.26.1,
  commons-configuration2 2.15.1 (with commons-io 2.22.0, commons-lang3 3.20.0
  and commons-text 1.15.0, which it needs), commons-beanutils 1.11.0,
  commons-net 3.9.0, jettison 1.5.4, woodstox 5.4.0, nimbus-jose-jwt 9.37.4,
  json-smart 2.5.2, gson 2.9.0, okio 1.17.6, snappy-java 1.1.10.12 and JUnit
  4.13.2. log4j 1.2.17 is replaced by reload4j 1.2.27, and the unused Netty 3
  is dropped. What remains is the floor under test (Hadoop 3.1.4,
  protobuf-java 2.5.0, libthrift 0.9.3, Jackson 1, commons-lang 2.6) or has
  no published fix (Jetty 9.4, Derby 10.14); `.trivyignore.yaml` and
  `tests/kerberos-cdp/{cluster,hms}/osv-scanner.toml` accept those, each
  scoped to the fixture's POMs with its reason.
- gitleaks: the reviewed false positives and test vectors are allowed in
  `.gitleaks.toml` by exact file and pattern, in place of line-number
  fingerprints in `.gitleaksignore`, which stopped matching when a file grew.

### Changed
- Connector contract v2 is stable: artio-extract requires artio-connect
  v1.5.0, under whose `STABILITY.md` `connectv2` and process protocol 2 now
  fall, and artio-hana v0.3.0; the `connect` log line and artio-run's
  watermark message no longer call it experimental. The platform demo
  installs artio-connector-mongodb v0.5.0 as its out-of-process MongoDB
  connector (was v0.1.0).
- Dependencies at their newest releases: gomainframe v1.4.1 and
  mainframeconv v1.4.0 (artio-decode, artio-extract), avroguard v0.1.1 and
  artio-keyring `client/v1.5.0` (artio-extract), thriftsasl v1.0.2
  (artio-load). `THIRD_PARTY_LICENSES.txt` regenerated.
- CI: the Kerberos cluster image build (`tests/kerberos-cdp`) keeps Maven's
  local repository between runs. Its Dockerfile mounts it as the BuildKit
  cache `artio-m2`; `run.sh` with `CDP_M2_DIR=<dir>` loads that directory
  into the cache before the build and saves it back after
  (`ci/m2-cache.sh`), and the `kerberos-cdp` job keeps the directory with
  actions/cache, per Hadoop version and keyed on the POMs. A hosted runner
  starts with an empty builder, so the cache mount alone fetched everything
  from Maven Central on every run.
- artio-run's `run-state.json` names the Artio Orchestra dispatch attempt
  that started the run: `correlation_id`, `attempt_id` and
  `schedule_instance_id`, copied from the execution context
  (`-artio-orchestra-context`). Orchestra matches the file to its attempt by
  `correlation_id` and `attempt_id`. A standalone run records none of them.

- artio-extract (SQL): TINYINT and the unsigned integer types are written
  as integers, not strings. TINYINT is INT32 annotated INT(8) (Iceberg
  `int`); UNSIGNED TINYINT, SMALLINT and MEDIUMINT are INT32; UNSIGNED INT is
  INT64 (`long`); UNSIGNED BIGINT is DECIMAL(20,0). Hive, Impala and Iceberg
  have no unsigned types, so an unsigned type takes the next signed width
  that holds all its values. SQL Server's
  and Sybase ASE's TINYINT, which are 0..255, are written as INT32. Every
  value is range-checked against its declared type, as SMALLINT and INTEGER
  already were: a negative value in an unsigned column, or one past its
  maximum, is refused, naming the column. A contract over such a column has
  a new fingerprint. The CDP compatibility job reads the new types back
  through Spark, Hive and Impala 4.4/4.5, and Impala's own Parquet reader
  reads INT(8) as TINYINT and DECIMAL(20,0). artio-load takes a TINYINT
  column as an upsert key.
- artio-run: a run reports its data, checkpoint and evidence separately, in
  `<run dir>/run-state.json` (and as sealed, in `run.json` under `delivery`),
  with `rows_must_not_be_resent` and operator guidance. A run whose rows
  committed and whose checkpoint, evidence or archive did not exits **3**,
  not 1, with a message saying not to resend the rows and what to run
  instead. Metrics are published from the persisted record after it is
  written: `artio_run_last_data_committed`, `artio_run_last_stage_state`, and
  `artio_run_last_succeeded` (now 1 only when nothing is left to do). The
  evidence bundle carries `delivery` and `dq` (additive within schema 1.1.0).
- artio-run: `row_count_delta_pct_max` distinguishes `pass`, `fail`, `warn`,
  `not_applicable` (a verified first run) and `indeterminate` (a damaged or
  unreadable prior manifest, a missing checkpoint beside successful runs, or
  a zero prior count), with a `reason`. An indeterminate result follows the
  rule's `on_fail`; under `fail` it stops the run. It was recorded as `pass`.
- artio-ingest UI: the onboarding run column shows when a run's rows are
  committed (do not resend) though Orchestra marks it failed, and every DQ
  verdict other than a pass, with its reason.
- artio-extract requires artio-connect v1.3.0 (was v1.2.0), the Connect
  release the platform ships.

### Added
- The extract manifest records the read's transport: `source.transport`
  (`tls-verified`, `tls-unverified`, `plaintext`, a weaker TLS variant, or
  `unreported`), `source.transport_settings` (the connector settings that
  chose it, e.g. `options.tls_skip_verify`) and `source.transport_note`,
  as the connector reports it on its contract v2 plan (artio-connect
  v1.5.0). A v1 read, and a connector that reports none, record
  `unreported`, never a verified transport. The `connect -contract=v2` log
  line ends with `transport=`. Tests: the compiled-in HANA connector with
  `tls_skip_verify` true (`tls-unverified`, the setting named) and unset or
  false (`tls-verified`); the released MongoDB connector program read out
  of process over protocol 2, end to end, both ways; v1 and non-reporting
  v2 reads as `unreported`. artio-extract's tests no longer read the
  connectors installed in the home directory of whoever runs them.

- artio-extract `connect` records the read's consistency in the manifest:
  `source.consistency` is `snapshot` (with `source.snapshot`, the snapshot's
  ID: one point-in-time view across every split) or `best_effort`. The
  `-consistency snapshot` setting requires a snapshot; a connector that does
  not declare snapshot reads, or a contract v1 read, is refused before
  anything is read. For this, artio-extract requires artio-connect v1.4.0,
  which adds read consistency to contract v2 and runs exactly the verified
  bytes of a signed connector.
- Release archives (`release/package.sh`, `release/estate/package-estate.sh`)
  carry `BUILDINFO.txt`, the resolved module inventory of every binary
  (`go version -m`, via `release/buildinfo.sh`), and their own `SHA256SUMS`
  over `bin/*` and it. Each inventory is also published beside its archive
  and listed in the version's `SHA256SUMS`. Which Connect version is inside
  the shipped extractor is read from the binary, not inferred from a tag.
- `artio-run evidence retry <run-dir|run-id> -contract <contract.yaml>`
  writes a run's evidence bundle again from its own record, moving no data,
  and brings `run-state.json` and the run's metrics up to date.

### Fixed

- artio-run: a control file's `data_file` must sit beside the control file,
  or match the contract's source path or pattern; reverse runs refuse a
  `-business-date` that is not `YYYY-MM-DD`; feed archive directories are
  created 0750, the landing ledger directory 0700, and
  `ready-for-delivery.json` 0600.
- artio-extract creates local output directories 0750, and `resync` rewrites
  manifests 0600. artio-obs `metrics.WriteFile` writes 0600.
- artio-ingest-api: the draft mapping view opens only http(s) catalog URIs,
  and percent-encodes the namespace and table.
- Platform demo: `run-job.sh etl` passes each argument once and whole (it
  passed them twice); `vault/put.sh` keeps secret values whole and sends
  them on stdin; `gen-txn` refuses `-cards` or `-customers` below 1.

- artio-extract (SQL): an integer value outside its column's declared
  width is refused, naming the column, instead of wrapped. A SMALLINT or
  INTEGER column was read through int16/int32 conversions, so a source that
  holds a value its type does not allow (SQLite stores any integer whatever
  the declared type) wrote a different number: SMALLINT 70000 became 4464,
  INTEGER 3000000000 became -1294967296. Parquet types still follow the
  declared type (SMALLINT is INT32 annotated INT(16)), as CDP readers need.
- artio-run: a checkpoint that exists and cannot be used no longer starts an
  unbounded read. Only a verified first run reads from the beginning; an
  unreadable or damaged `latest`, one naming a run whose manifest has gone,
  or a missing `latest` beside successful runs stops the run with the cause.
  `latest` is published atomically and read back (a symlink, or a regular
  file written by rename where symlinks are unavailable); a failure is
  recorded as data committed / checkpoint pending instead of being ignored,
  and the next run records it before reading, continuing from the committed
  batch.

### Security

- Estate installer: the `orchestra` role no longer pipes helm's install
  script from its `main` branch, or k3s's from get.k3s.io, into a root shell.
  It installs helm v3.22.2 from the release tarball and k3s v1.37.3+k3s1 from
  the release binary plus the install script at that tag, each checked
  against a sha256 committed in the role. Prometheus's upstream fallback and
  the `target` role's SeaweedFS (4.57, which was whatever GitHub called
  latest) are pinned and checked the same way. `HELM_URL`, `K3S_BINARY_URL`,
  `K3S_INSTALL_SCRIPT_URL`, `PROMETHEUS_VERSION` and `SEAWEEDFS_VERSION`
  name another release and require its `*_SHA256`; `estate.sh` passes them to
  the host. `release/estate/test/pinned-downloads-test.sh` (run in CI) proves
  no role pipes a download into a shell and that a checksum mismatch is
  refused. See docs/ESTATE.md, "Upstream software the roles install".
- Demo and qualification manifests: the cloud demo's Postgres buses, Polaris
  and its database, and the DR replicator run as non-root with a read-only
  root filesystem, no capabilities, no privilege escalation, the runtime
  seccomp profile, resource limits, and images pinned by digest; Postgres
  reads its password from a mounted file rather than the environment, and no
  pod that does not call the Kubernetes API mounts a service-account token.
  Images: the quickstart API and its source database have health checks, the
  source database runs as `postgres`, and the demo appliance reports healthy
  once its Docker engine answers. What a scanner still reports is suppressed
  where it is, with the reason.

## v1.7.2 — 2026-12-20

Modules released with it: `artio-run/v1.6.2`. Every other module is as at
v1.7.1.

### Changed

- artio-run reverse: a Kafka delivery records its transport. `run.json`
  carries `destination.transport` (`tls`, `plaintext`, or `unknown` when
  `tls` is given by reference), `destination.carries_revealed` and
  `destination.transport_note`; `validate` and `run` warn when revealed
  columns, or a SASL PLAIN password, would travel unencrypted. Artio
  enforces within its own boundary and leaves a broker's transport to its
  owner, making the choice visible rather than forbidden. The `tls` setting
  is read exactly as artio-etl reads it: absent is false; `true`, `false`,
  `1`, `0` in any case; anything else, an empty value or one with spaces
  around it included, is refused before any vault is asked, and so is a
  `tls_ca` without `tls` true.

### Fixed

- Db2 builds (`ARTIO_WITH_DB2=1`): IBM's CLI driver is fetched from IBM's
  own `ibmdb/db2drivers` repository at a pinned commit (v12.1.4), as
  public.dhe.ibm.com now refuses scripted downloads (403), and every
  download is checked against its sha256 and refused on a mismatch. Applies
  to `release/estate/package-estate.sh`, the source role's db2 host and the
  demo's `setup.sh`. `DB2_CLIDRIVER_URL` still names another archive, with
  its `DB2_CLIDRIVER_SHA256`; the licence gating is unchanged.
- artio-ingest-api: registrations of one pipeline by several API workers
  take turns. Staging, the change in Orchestra, `CURRENT` and the removal of
  old revisions run under one exclusive lock per pipeline
  (`<pipelines>/locks/<name>.lock`), so one registration can no longer
  remove a revision another is about to activate, or write a stale
  `CURRENT` after a newer change. After the change the job is read back:
  `CURRENT` names the revision Orchestra holds, and nothing is removed
  unless that is the one just registered.
- Cloud demo (AWS): `bus-renew.sh` writes nothing unless every Secret read
  succeeded. A refused, timed-out or failed read used to look like an empty
  Secret, which `bus-cert.sh` took for a first installation and answered
  with a new CA. Only an explicit NotFound of all three Secrets is a first
  installation now; any other failed read stops before a write or restart.
  Writes carry the `resourceVersion` read, so concurrent renewals conflict
  instead of overwriting each other. Tested against a stubbed kubectl in CI.

### Security

- tests/kerberos-cdp: the test cluster's carried-along libraries are at
  patched releases (Jackson 2.18.13, Log4j 2.25.6, Guava 33.8.0-jre, Derby
  10.14.2.0, commons-lang3 3.18.0, httpclient 4.5.13, bcprov-jdk18on 1.87).
  What defines the Cloudera 7.3.1 SP3 floor under test stays: Hadoop 3.1.4,
  Hive 3.1.3, libthrift 0.9.3, protobuf-java 2.5.0, Jackson 1 and
  commons-lang 2.6. `ci/no-test-jars.sh` refuses any release archive that
  carries the test cluster's libraries; both packagers run it, and CI runs
  its self-test.

## v1.7.1 — 2026-12-19

Modules released with it: `artio-run/v1.6.1`. Every other module is as at
v1.7.0.

### Fixed

- artio-run: a reverse run's `run.json` joins every refused vault request to
  the vaults' audit, not only the first, when several batches are refused at
  once.
- CI: the CDP and Kafka test scripts no longer fail on SIGPIPE under
  `pipefail` (`head -1` and `grep -q` replaced by readers that consume their
  input).

## v1.7.0 — 2026-12-19

Modules released with it: `artio-decode/v1.3.0`, `artio-extract/v1.5.0`,
`artio-load/v1.4.0`, `artio-run/v1.6.0`, `artio-secrets/v1.4.0`,
`artio-ship/v1.4.0` and the iceberg-go fork
`third_party/iceberg-go/v0.8.0-artio.2`. Every other module is as at v1.6.0.
artio-extract and artio-decode require mainframeconv v1.3.0, and artio-load
the fork at `v0.8.0-artio.2`, in place of pseudo-versions. Reverse pipelines
and reveal need Artio Custody v1.4.0, Artio Keyring v1.4.0 and Artio
Orchestra v1.4.0.

### Added

- Reverse pipelines (ADR 0004, section 7). A contract with `kind: reverse`
  reads a lake table, reveals the columns it names under a vault grant and
  delivers clear values on premises: a database table, a CSV, fixed-width or
  Parquet file (local or SFTP), or a Kafka topic. artio-etl's delivery
  targets do the reading and writing; artio-run decides whether the run may
  happen at all, then drives it.
  - Egress in reverse: clear values go only to a destination the
    environment's connections entry states is on premises (`"egress":
    "permitted"`), or to a local directory. A contract can only tighten
    this. A cloud destination is refused at `validate`, naming each clear
    column.
  - Grants before data: `validate` and `run` ask each column's vault
    (`POST /v1/reveal/check` on Custody's gateway and on Keyring) whether a
    grant covers the run's workload identity, purpose, column and class.
    A refusal, a missing token or an unreachable vault stops the run before
    a run directory exists.
  - Card numbers in bulk: above Custody's per-run threshold (`bulk_above`,
    10,000) the per-batch reveal is refused. `sealed_export` delivers the
    card numbers through Custody's sealed export instead: HPKE to the
    recipient's key, with two approvers on the grant above 10,000 rows. The
    data file keeps the token.
  - Fail closed: the delivery is staged and committed (one transaction, a
    renamed staging file, or one Kafka transaction). The sealed file is
    committed only after the delivery has committed, and removed if the run
    fails.
  - `run.json` (`kind: reverse`) records the identity's claims, the purpose,
    each column's grant, the egress decision, counts, and every vault
    request id and engine run id, which join the run to the vaults'
    `reveal` audit lines. It never records a value or the token.
  - Platform demo: estate phase 6 (Custody, Keyring and a settlement
    Postgres), reverse contracts in `reverse/`, the vaults' grants in
    `reverse/grants.json`, and Artio Orchestra minting a workload token per
    run for jobs whose identity is a vault profile.
- The installed estate reads protected data back (ADR 0004). `estate.sh init`
  issues a workload identity issuer key and one grant per vault for
  `REVEAL_PRINCIPAL`; the custody and keyring roles load the reveal policy,
  the issuer's public keys and a shared audience; with Orchestra in the
  estate the signing key goes to its host alone and Orchestra's issuer signs
  each run's token. `estate.sh reveal <host> <table> <label> [both|card|
  subject|none]` runs artio-etl over a protected Iceberg table on a target or
  source host, samples the vaults' CPU, and matches the run's counts to the
  vaults' reveal audit lines; `estate.sh reveal-upstream` tunes the gateway's
  fetch. The gateway, vaultsvc and artio-keyringd log without journald's rate
  limit, which would drop audit lines under a bulk reveal. `rehearse-lxd.sh
  smoke` ends with a reveal. docs/ESTATE.md, "Reading data back: reveal".
- `docs/measurements/2026-12-19-reveal`: detokenize and decrypt at 1M and 10M
  rows on the rehearsal estate, with the no-reveal control, the client and
  gateway sweeps, vault CPU and latency, and the audit reconciled per run.
- ADR 0004, the reverse path. It decides how protected data is read back in
  the clear across the platform. Re-identification is a grant held by the
  vault, naming a principal, a purpose, columns and classes, ceilings per
  request and per window, and an expiry, with two approvers for bulk.
  Engines prove a workload identity (an RS256 token from Artio Orchestra's
  issuer or the platform's) and never hold a vault credential or a key.
  Every reveal is audited at the vault without values. The ADR also covers:
  - which protections reverse: `vault-token` and `encrypt` do; `fpe` will,
    through Custody; `pseudonymize` and `mask` never do;
  - the artio-etl, Spark SQL and warehouse surfaces;
  - batching and fail-closed behaviour;
  - the designs for reverse pipelines with egress in reverse, and for the
    scale measurement.

### Cloudera Base on premises 7.3.1 SP3 is the on-premises floor

- The floor is Cloudera Base on premises 7.3.1 SP3 (7.3.1.500 or later),
  tested up to 7.3.5.0. CDP 7.1.9 and 7.3.1 before SP3 are not supported
  (Impala 4.0, Spark 3.4 or older); the path is an upgrade to 7.3.1 SP3.
  README "Supported platforms" has the component table and the known limits.
- `tests/cdp-compat` proves it in CI against the Apache releases of the same
  versions: artio-extract and artio-load write through a Hive Metastore, then
  Spark 3.5.4 with Iceberg 1.5.2, Hive 3.1.3 with Iceberg 1.5.2's handler and
  Impala 4.4.1 read the tables back value by value; Hive's own Parquet reader
  and Impala read the landed files. A second cell runs 7.3.5's Spark 3.5.8
  with Iceberg 1.10.1 and Impala 4.5.0. The commits also go through
  Cloudera's Hive 3.1.3000 metastore build.
- artio-load stamps the table's Iceberg field ids into every file it
  registers, for every catalog, not only Unity. The Iceberg spec expects data
  files to carry them; the name mapping is the fallback for files written
  before the table. Without them Impala 4.5 (Cloudera Base 7.3.5) took the
  extract's files for migrated ones and refused a partitioned table ("Migrated
  file ... has unexpected schema or partitioning"); the 7.3.5 cell now reads
  every table. The stamp streams alongside the push and changes nothing else:
  the same row groups, codec, footer version and key-value metadata. A file
  the extract wrote straight into the table's location, or mirrored there,
  gets a stamped copy beside it instead of being referenced as it is.
- The writers keep their modern defaults: artio-extract lands Snappy on
  arrow-go's defaults (format 2.6 footer, v1 pages), and tables artio-load
  creates take iceberg-go's (zstd, v2 pages). The footer 1.0 / v1 page /
  Snappy settings briefly made for Impala 4.0 and Hive on Apache Hadoop 3.1
  are gone; Impala 4.4 and Hive 3.1.3 through Iceberg 1.5.2 read these files.
  artio-extract and artio-decode require mainframeconv at 82225ab, whose
  writer is back on arrow-go's defaults too.
- artio-load accepts the location a Hive Metastore hands back for a database
  on the default filesystem, `file:/warehouse/db.db` or `hdfs:/warehouse/...`.
  `-object-prefix @table` refused it as "neither a URI nor an absolute path".
- artio-load reads and writes `hdfs://` warehouses: the fork's HDFS FileIO is
  now linked, so a Hive Metastore on HDFS is usable as a destination.
- A copybook group is written as one column per leaf, named by its path,
  through mainframeconv's new `flatten_groups` (artio-extract and
  artio-decode require mainframeconv at its main-branch pseudo-version). For
  example, `05 CUST-ADDR. 10 CITY` becomes `cust_addr_city`, not a
  `cust_addr` struct. A group that OCCURS stays one list column. The
  manifest lists exactly the columns the file holds. Before, the file nested
  the group while the manifest listed its leaves flat, so artio-load refused
  every such load with "input columns not on table". Flat columns suit CDP:
  - Impala leaves struct columns out of `SELECT *` by default.
  - Ranger masking and row-filter policies apply to top-level columns.
  - Tokenization, DQ rules, upsert keys, partition columns, `-rename` and
    `-drop` all name a top-level column.
  
  Layout fingerprints change for copybooks with groups. `tests/cdp-compat`
  loads a copybook with nested groups, and Spark, Hive 3.1.3 and Impala read
  it back.
- `artio-extract kafka` reaches a secured cluster. `-kafka-properties` (or
  `ARTIO_KAFKA_PROPERTIES_FILE`) names a Java `client.properties`:
  `security.protocol` PLAINTEXT, SSL, SASL_PLAINTEXT or SASL_SSL;
  `sasl.mechanism` PLAIN, SCRAM-SHA-256 or SCRAM-SHA-512 with
  `sasl.jaas.config`; PEM trust and key stores. GSSAPI, JKS and PKCS12 are
  refused by name. `tests/kafka-cdp` runs the broker tests and an extract
  against Kafka 3.4.1 on ZooKeeper 3.8.1 over PLAINTEXT, SSL and SASL_SSL
  SCRAM-SHA-512, and a wrong password is refused.

### Kerberos on a Cloudera cluster

- artio-load reaches a kerberised Hive Metastore and HDFS. A catalog takes
  the client configuration directory of a CDP gateway host and a keytab:
  `hadoop.conf-dir` (`core-site.xml`, `hdfs-site.xml`, `hive-site.xml`),
  `kerberos.principal`, `kerberos.keytab` and `kerberos.krb5-conf`, in
  `-catalog-props` or a catalogs-file entry (artio-run passes them through).
  The login is pure Go, from the keytab. README "Supported platforms",
  *Kerberos*, lists what is read and what is refused by name.
  - The metastore is reached over Kerberos SASL (`xogtatech/thriftsasl`) at
    the protection `hadoop.rpc.protection` allows, up to `privacy`;
    `hive.metastore.uris` may list several metastores, tried in order.
  - HDFS is reached with Kerberos at `privacy` RPC and data transfer
    protection, through an HA nameservice (`hdfs://nameservice1/...` reaches
    whichever NameNode is active), and writes into transparent encryption
    zones, the data keys decrypted by the KMS over SPNEGO. The fork's HDFS
    FileIO now uses artio-dr's HDFS client (`artio-dr/third_party/hdfs`,
    colinmarc/hdfs v2.12.0 with the Kerberos layer and sealed wrap-token
    patches) in place of colinmarc/hdfs v2.4.0.
  - A login the KDC refuses says why (`KERBEROS_LOGIN:`): a keytab whose key
    is not the principal's, a principal the KDC does not know, a keytab that
    holds no key for the principal (named before the KDC is asked).
- `artio-extract kafka` speaks SASL GSSAPI: `sasl.mechanism=GSSAPI`,
  `sasl.kerberos.service.name` and a `Krb5LoginModule` keytab entry in
  `sasl.jaas.config`, as a CDP Kafka client's `client.properties` has them.
  `useTicketCache=true` and other login modules are refused by name.
- Fixed: a copy-on-write upsert into a table on HDFS crashed reading the file
  it rewrites. The Parquet reader reads columns concurrently, and the HDFS
  client's `ReadAt` is not safe for concurrent use; the FileIO serialises
  each file's reads.
- `tests/kerberos-cdp`, run in CI: a KDC, a KMS and HDFS from Hadoop 3.1.4
  (the floor's 3.1 line) and, in a second job, 3.4.2 (Cloudera 7.3.5's line),
  two NameNodes in HA with the standby listed first and `/warehouse` an
  encryption zone, and Hive 3.1.3's metastore, all on Java 17 at `privacy`,
  with Kafka 3.4.1 on a SASL_SSL GSSAPI listener, after artio-dr's secure
  fixture. artio-load commits `tests/cdp-compat/write.sh`'s tables through
  it, every file is checked to be encrypted on disk, Spark 3.5.4 with
  Iceberg 1.5.2 (keytab login, Java 17) answers `tests/cdp-compat/read.sql`
  with `expected.tsv`, `artio-extract kafka` reads a topic over GSSAPI, and
  a wrong keytab and an unknown principal are refused by artio-load and
  artio-extract. artio-etl's CI runs the same script, with its own read and
  write step, from a pinned commit of this repository.

### Fixed

- artio-load no longer loads one batch's file in place of another's. It used
  to treat an object at the destination with the same name and size as the
  file it was about to push, and skip the push. When the size differed, it
  replaced the object, even though an earlier snapshot still referenced it.
  Two batches whose files shared a name, such as `extract.parquet` from two
  runs, therefore lost data:
  - a snapshot reload of a day kept the first load's rows and exited 0;
  - an append referenced or overwrote the first batch's file.
  
  An object at the name is now reused only when its SHA-256 matches the
  input manifest's digest for the file. That covers a mirror written in the
  same pass, or a retried push. Otherwise the file lands beside it as
  `<stem>-<digest>.parquet`, and the commit, the DQ check and the ingest
  manifest all name where it went. `TestBatchesWithTheSameFileNameBothLand`
  reproduces both cases, and `tests/cdp-compat` loads two batches named
  `cust.parquet`.

### Removed: compatibility with earlier Artio releases

Artio has no installed base to carry forward, so code that existed only for
earlier Artio releases is gone:

- `artio-legacyenv`, which copied pre-rename `SNOOK_*` variables to
  `ARTIO_*`, and its import in every command; the ingest API's copy of the
  same.
- artio-load's `-catalog-type` alias for `-catalog-provider`, and artio-run's
  `destination.catalog.type` alias for `provider` (a contract with `type:` is
  now refused as an unknown field).
- artio-run's flow aliases `direct` and `ingest`.
- artio-ship's `adls-copy` wrapper; the systemd unit runs `artio-ship`.
- The ingest API's reuse of the two-directory revision layout
  (`contracts/<name>/<rev>` beside a separate context directory), the flat
  `<name>.yaml` and `context-<name>.json` copies only pre-revision jobs read,
  and its refusal path for an Orchestra without `/registration`.
- The AWS cloud demo's bus migration from the previous deploy's layout
  (shared-login DSN scrub, registry delete, table owner changes, the old
  non-TLS DSN secret) and its CA rotation from a discarded key.
- The estate installer's upgrade-in-place steps for pre-0.1.5 files and the
  `raaga` role alias.
- `deploy/migrations/`, the one-off migrations of the old authoring store.

### Platform releases

- `release/estate/package-estate.sh` takes `XOGTA_COMPONENT_VERSIONS`
  (`artio-ingest=1.6.0.1.0.0.0-1 artio-keyring=...`): each binary is stamped
  with its own repository's full version in the platform drop, and the
  orchestra role's image tag and master chart `appVersion` are artio-orchestra's.
  `XOGTA_VERSION` is then the platform (`1.0.0.0-1`). Without it, every binary
  is stamped `XOGTA_VERSION` as before.
- A sibling checked out as a submodule (its `.git` a file) now has its
  revision stamped too.

## v1.6.0 — 2026-12-19

Modules released with it: `artio-run/v1.5.0`. Every other module is as at
v1.5.3. Pipeline registration needs Artio Orchestra v1.3.0 or later.

### Estate installer: a verified fence before promotion

- `estate.sh promote` promotes a standby only after it has verified, on the
  old primary's host, that the vault's services are inactive, no postgres
  process remains in the cluster's data directory and nothing answers on
  its port. If any check fails, nothing is promoted and the services are
  restarted on the old primary.
- An unreachable old primary is refused. `--old-primary-is-down=powered-off`
  or `=isolated` is the operator's statement that it is fenced; it is
  recorded in `estate-state/fence-audit.log` before anything changes, and
  refused if the old primary answers.
- `estate.sh rejoin <vault>` rebuilds a returning old primary as the
  synchronous standby of the current one.

### artio-run: egress is resolved per destination

- A catalogs-file entry's `"egress"` now covers that catalog's own storage
  and nothing else. Before, an on-site lake's `"egress": "permitted"` (as in
  the platform demo's `catalogs/local.json`) also admitted clear classified
  columns to a cloud mirror or a further catalog committed beside it with no
  policy of its own. Each destination (the primary catalog and its landed
  prefix, each also-catalog and its mirror, any other mirror, a landed
  prefix an environment moved, the transfer bucket) is now resolved on its
  own, and the run is held to the strictest: a cloud destination with
  nothing stated is `protected`, so such a run is refused before the source
  is opened. The contract's `destination.egress` and the run's `-egress` /
  `ARTIO_EGRESS` stay whole-run statements, and `protected` stated anywhere
  still wins. A run whose every destination is local is unchanged.
- `run.json` records `egress.destinations`: each destination, its location,
  its policy and who stated it, so a run-wide `permitted` shows what it
  covered. `artio-run validate` lists them when there is more than one.

### artio-ingest-api: registering a pipeline with Artio Orchestra

- **Needs an Artio Orchestra with `PUT /jobs/{job_id}/registration`** (v1.3.0
  or later). The Onboard schema page now writes a pipeline's job and its
  schedule in that one request, each at the version read, and Orchestra
  applies both or neither, so a refused schedule can no longer leave the old
  schedule dispatching the new job. An older Orchestra is refused with a
  message saying to upgrade it; there is no fallback to the two-request path.
- Each request carries a registration id. When its response is lost, the
  pair is read back: the id there means it was applied and the revision is
  made current; another means it was not; no answer is reported as unknown,
  with nothing removed or made current.
- A revision is one directory, `contracts/<name>/<rev>/`, holding the
  contract and its run context, published with one rename after both files
  are synced. An existing revision is reused only after checking it holds the
  same pair; any other storage error stops registration before Orchestra is
  asked to run anything. Revisions published by earlier releases (contract
  and context in two directories) are still reused.
- Revision retention: a refused or uncertain registration never removes a
  revision. After Orchestra accepts a new one, older revisions are removed
  only when Orchestra reports no dispatch of the job still without an outcome
  and the revision the job ran just before had been current for 15 minutes;
  that revision and the new one are always kept. Otherwise a later
  registration removes them.

### Platform demo: the cloud bus's roles and certificate renewal

- The EKS bus (`deploy/platform-demo/cloud/aws`) no longer hands out its
  bootstrap login. The master connects as `artio_orchestra_master`, which
  owns the database; every agent, in EKS, on this machine
  (`artio-orchestra/up-cloud.sh`) and in other clouds
  (`bus-agent-secrets.sh`), as `artio_orchestra_agent`, which can claim
  work, keep its journal and report outcomes and nothing else (no DDL, no
  role changes, no master table). `pg_hba.conf` refuses the bootstrap login
  over the network. Needs Artio Orchestra v1.3.0, which creates the
  agents' journal as the master and ships `deploy/postgres/bus-agent-grants.sql`.
- The bus's certificate is renewed before it expires (`bus-renew.sh`, which
  `deploy.sh` runs and cron can): reissued from the same CA within 30 days
  of expiry, so clients' bundles keep verifying, and the CA rotates with an
  overlap in which both CAs are in the bundle. A re-run changes nothing
  that does not need it.
- The master's DSN goes to the Secret its chart reads
  (`artio-orchestra-master-postgres`).

### third_party/iceberg-go: golang.org/x dependencies

- The fork's go.mod moves `golang.org/x/net` v0.62.0 -> v0.64.0
  (CVE-2026-97044, CVE-2026-97047) and `golang.org/x/crypto` v0.58.0 ->
  v0.60.0 (GO-2026-5932), with `x/sys` v0.50.0, `x/text` v0.44.0 and
  `x/term` v0.48.0 following. artio-load, the only consumer, already
  selected these versions (x/net v0.64.0, x/crypto v0.60.0), so no shipped
  binary changes; the fork's own manifest now matches. No upstream rebase.

## v1.5.3 — 2026-12-19

Every module is as at v1.5.1; this release is the installed estate
(`release/estate`).

### Estate installer: a Db2 source

- A source host can be `SOURCE_KIND=db2`. The source role runs IBM Db2
  Community Edition as `xogta-db2.service`, installs IBM's Db2 driver,
  seeds the bench table and confirms the extractor connects before it
  reports done. A db2 source needs `DB2_LICENSE=accept` in the inventory;
  `estate.sh` checks this before it pushes anything. `DB2_IMAGE_TAR` and
  `DB2_CLIDRIVER_TGZ` install a box without reaching IBM.
- `ARTIO_WITH_DB2=1 sh release/estate/package-estate.sh` adds
  `artio-extract-db2` to the source archive (linux/amd64). IBM's driver is
  not redistributed.
- The 11-box inventory runs src4 as Db2, and src4 still runs EBCDIC jobs
  with `XOGTA_RUN_KIND=ebcdic`. See "Db2 on a source host" in
  `docs/ESTATE.md`.
- The target role's SeaweedFS download resumes across retries.

## v1.5.2 — 2026-12-19

Every module is as at v1.5.1; this release is the installed estate
(`release/estate`).

### Estate installer

- `estate.sh promote custody|keyring` fails a vault over to its standby:
  it fences the old primary, promotes the standby, rebuilds the old primary
  as its synchronous standby, repoints the vault services and waits for them
  to report ready. Running it again fails back. `estate.sh replication
  <vault>` shows the current primary's replication state. Drilled with the
  primary killed mid-run: promoted in under 20 seconds, and the re-run
  completed against the new primary. See "Failing a vault over" in
  `docs/ESTATE.md`.
- The target role writes catalog settings artio-load reads, and
  `roles/target/load.sh` commits a job's Parquet to Iceberg and checks the
  table's row count against the job's manifest.
- `rehearse-lxd.sh smoke` runs every source in the inventory, whatever its
  kind, and commits each one to Iceberg.

## v1.5.1 — 2026-12-19

Modules released with it: `artio-run/v1.4.1` and `artio-extract/v1.4.2`.
Every other module is as at v1.5.0.

### artio-run: a destination's egress policy

- Every destination is held to an egress policy, `protected` or `permitted`.
  Under `protected`, each column the contract classifies as PII, PHI or PCI
  must leave protected (`vault-token`, `fpe`, `pseudonymize`, `mask`, or
  `encrypt` with `on_unavailable: fail`); a run that would write one in the
  clear is refused before the source is opened, naming the column, its class
  and the policy, never a value. `protected` is the default for any lake
  that is not a local path; a local lake is `permitted`. The policy can be
  set in the contract (`destination.egress`), the catalogs file
  (`"egress"`) or the run (`-egress`, `ARTIO_EGRESS`), and `protected`
  anywhere wins. `run.json` records the policy and where it came from.
- A run context can pin the runner's digest (`runner_digest`); artio-run
  checks its own executable against it and stops before moving data on a
  mismatch. It prints its run id when a run starts, so a scheduler's record
  of the run can be matched to its evidence.

### artio-extract

- go-jose 4.1.9.

### Authoring API: registering a pipeline with Artio Orchestra

- A changed schedule is updated in place with a version check; a refused
  change leaves the previous schedule running, and nothing is deleted.
- Each registration stages its contract and run context as one revision,
  and the job moves to it only after Orchestra accepts the job and its
  schedule; a refused registration leaves the job on the previous revision.
- The run context records the runner's own version and digest and a
  definition version per revision; registration stops if `artio-run` is
  not installed.
- A run's row count is the one its own run recorded; a run with no
  evidence yet shows none.

### Platform demo

- Cross-cloud bus: private by default; a public bus takes named source
  ranges only; the bus Postgres accepts TLS only, and the master and every
  agent verify its certificate (`verify-full`).
- `vault/env.sh` is a function (`artio_vault_env cloud/<x>`) that behaves the
  same in every shell, loads keys without `eval`, and on a failed fetch
  clears that profile and stops the caller.
- `ehr.py` records the `artio-run` that will run each contract, and stops if
  it is not installed.
- `customer_id` and `CITY` are not classified, so the cloud demo runs under
  the `protected` policy.
- Dependencies: klauspost/compress 1.20.5, x/net 0.65.0, x/crypto 0.62.0,
  and vite 6.4.6 in the authoring UI.

## v1.5.0 — 2026-12-16

Modules released with it: `artio-run/v1.4.0` and `artio-extract/v1.4.1`.
Every other module is as at v1.4.0.

### artio-run: Kafka brokers by reference

- A Kafka source can name its brokers by reference, `brokers_ref:` (`env:`,
  `file:`, `vault:`, `awssm:` or `azkv:`), where the address differs from
  machine to machine. `brokers:` and `brokers_ref:` are exclusive; a contract
  with neither, or both, is refused.

### artio-extract: Db2 on some AMD processors

- A Linux artio-extract built with `db2sql` sets `ICC_TRNG=TRNG_ALT` when the
  environment does not, which makes IBM's driver less likely to spin while it
  seeds its crypto library on some AMD processors. `docs/native-drivers.md`
  has the measurements and the fuller fix, `AUTHENTICATION=SERVER`.

### Platform demo

- `run-all.sh` runs the whole demo from nothing, unattended, every choice an
  option: `--sources` (the databases onboarded; each image is downloaded only
  if chosen), `--sets` (`ehr`, `bank`), `--days`, `--customers`,
  `--accept-db2-licence`, `--with-hadoop-dr`. The quickest run,
  `--sources postgres --sets bank --days 1 --customers 10000`, took about 14
  minutes on a Mac from an empty Docker cache.
- Key management between business days (`keys/keys.sh`, run by `run-all.sh`
  after day 1): Artio Custody's card-number key rotated online and the old
  one retired; one customer erased under GDPR Article 17 by crypto-shredding
  in Artio Keyring, with an attestation in `evidence/keyring/erasure/`, and
  removed from the core system; Artio Keyring's KEK rotated on an approval
  record and the old one retired. Day 2 runs on the new keys. `setup.sh`
  builds the `artio-keyring` operator CLI.
- The bank's customer profile lives in Postgres when Oracle is not among the
  chosen databases, so such a run never downloads Oracle.
- `docker/`: the demo in one container, `docker run` with nothing on the
  machine but Docker; run on a Mac, on Linux and on Windows (WSL 2).
- `setup.sh` chooses every host port first, moves one already in use (on
  Windows, one a Windows program holds) and records the choice in
  `.state/ports.env` for every later step.
- Fixed: `estate.sh` took a port published by one of the demo's own running
  containers for another program's when the service's first container was
  not running (Artio Keyring is three), and refused to start it.
- Fixed: a database's readiness was checked over its local socket, which
  the official Postgres image's start-up server also answers; the first
  query could then find no server. The check is now over TCP.
- The demo runs on Arm as well as x86-64 (Apple silicon, Arm Linux, and in
  the `docker/` image for both). Marquez publishes x86-64 images only; the
  image checks at start that the host can run them and, if not, prints the
  one-line fix (`tonistiigi/binfmt --install amd64`) instead of waiting.
  Each Marquez wait is bounded and names the container when it stops.
- The `docker/` image's build retries the package index and downloads, so a
  distribution mirror part-way through a sync no longer fails it.

## v1.4.0 — 2026-12-14

Modules released with it: `artio-extract/v1.4.0`, `artio-load/v1.3.0`,
`artio-run/v1.3.0`, `artio-ship/v1.3.0`, `artio-decode/v1.2.1`,
`artio-secrets/v1.3.0` and `artio-obs/v1.2.0`. artio-catalog, artio-dq,
artio-legacyenv and artio-tokstage are as at v1.2.0. Upgrade artio-run,
artio-extract and artio-load together (see the first section).

### Fix: owner-only secret files on Windows (artio-secrets v1.3.0)

- On Windows a `NAME_FILE` was checked with the Unix permission bits, which
  Windows does not keep, so every file passed whoever could read it. It is
  now checked by its ACL: the file is refused when anyone other than its
  owner, the account the service runs as, SYSTEM or Administrators is
  granted read, write or permission-changing access, or when it has no ACL
  at all.
- artio-extract, artio-load, artio-run and artio-ship require
  artio-secrets v1.3.0.

### Fix: SAP HANA LOB columns under Go 1.27 (artio-hana v0.2.1)

- artio-extract built with Go 1.27 read every SAP HANA BLOB, CLOB, NCLOB and
  TEXT value as empty, with no error. It now requires artio-hana v0.2.1,
  which uses the bytes `database/sql` hands over. A build with Go 1.26 was
  not affected.

### Breaking: the source DSN and the catalog properties are secret files too

v1.2.0 made every Artio secret come from the owner-only file `NAME_FILE`
names, with the plain variable `NAME` refused unless the operator opts in. The
values artio-run hands its own children were left out, and so were the same
variables when a child is run directly; the source DSN, which carries the
database password and is the credential handed to connectors, was the
largest of them. They follow the rule now.

- **artio-extract** (`sql`, `connect`): `PARQ_DSN` and `PARQ_DSN_PREVIOUS`
  are read from `PARQ_DSN_FILE` and `PARQ_DSN_PREVIOUS_FILE`. A plain
  `PARQ_DSN` is refused with an error naming `PARQ_DSN_FILE`, unless
  `-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1` is given; opted in, it
  is warned about once. Every other `${NAME}` in `-dsn` is read the same way
  (it was `os.ExpandEnv`). `-dsn` may be left off when `PARQ_DSN_FILE` is
  set. A password typed into `-dsn` (`postgres://u:pw@...`, `password=pw`) is
  refused too, because a command line is readable by every user on the host;
  a DSN without one (a SQLite path, a Postgres DSN using `passfile=`) is
  unaffected.
- **artio-load**: `PUSHPARQ_CATALOG_PROPS` that carries a credential is read
  from `PUSHPARQ_CATALOG_PROPS_FILE`, and refused in the plain variable
  without the opt-in. Credential-free properties (`s3.endpoint`,
  `s3.path-style-access`) may stay in the variable. `artio-load watermark`
  now reads the variable at all; before, it ignored what artio-run passed.
- **artio-run** hands `PARQ_DSN`, `PARQ_DSN_PREVIOUS`,
  `PUSHPARQ_CATALOG_PROPS` and `CLOUDCOPY_AUTH` to its children as `NAME_FILE`:
  a 0600 file in a 0700 directory under the system temporary directory,
  removed when the step exits. **Upgrade artio-run, artio-extract and
  artio-load together**: an older artio-extract does not read
  `PARQ_DSN_FILE`, and an older artio-load does not read
  `PUSHPARQ_CATALOG_PROPS_FILE`.
- **Authoring API**: hands artio-extract its DSN and artio-load its catalog
  properties the same way. A publishing remote's `token_env` is read through
  the same rule (`GITHUB_TOKEN_FILE`, or `GITHUB_TOKEN` with
  `ARTIO_ALLOW_ENV_SECRETS=1`); `token_file` and `token_ref` are unchanged.
- Migrating a direct invocation: write the DSN to a file the service user
  owns (`umask 077; printf '%s\n' "$DSN" > /run/secrets/src-dsn`), set
  `PARQ_DSN_FILE=/run/secrets/src-dsn` and drop `-dsn` (or keep
  `-dsn '${PARQ_DSN}'`). The one-line opt-out is still
  `ARTIO_ALLOW_ENV_SECRETS=1`.

### Breaking: artio-extract `files` needs `-table` when the dataset scopes the tokens

- Without `-table`, `files` named the dataset after `-data` as typed, and the
  dataset is part of the FF1 tweak (`fpe`) and of the derived MAC key
  (`pseudonymize`) at the default `column` scope and at `dataset` scope. The
  same key and file gave different tokens for `./a.csv`, `a.csv`,
  `/abs/a.csv` or `C:\x\a.csv`, so joins across runs, directories and
  machines failed. `encrypt` columns were affected the same way in what Artio
  Keyring records: each spelling was a different dataset for erasure.
- `files` now exits 2 when `-tokenize` has such a column and `-table` is not
  given, naming the columns. No default is derived from the path: none would
  keep every earlier spelling's tokens, and a base-name default would change
  some silently while a dated file name would change them daily.
- **Migration**: artio-run always passes `-table <contract name>` and is not
  affected. A direct invocation adds `-table <dataset name>`. To keep
  producing the tokens an earlier run made, pass `-table` with `-data`
  exactly as that run spelled it (`-table ./a.csv` for `-data ./a.csv`).
  Those tokens are reproduced exactly; tokens made with `-table` are
  unchanged.
- Mask, `vault-token` and `tweak_scope: shared` columns do not use the
  dataset and do not need `-table`. `unload` and `premint` have no default
  (an unnamed dataset at `column` scope is already refused), `sql` defaults
  to `-from-table` and `kafka` to `-topic`: names, not paths. `connect`
  defaults to `kind:location`, a table name for the HANA connector compiled
  into this build; an installed connector whose location is
  a path should be given `-table`, as artio-run does.
- A golden test pins the tokens for a fixed key, file and `-table`.

### Fix: artio-ship uses the contract's transfer credential

- A contract's `transfer.auth_ref` reached artio-ship only when it was a
  `vault:` reference to a whole secret (passed as `--vault-secret-path`).
  Every other reference (`env:`, `file:`, `awssm:`, `azkv:`,
  `vault:...#key`) was resolved by artio-run and set as `CLOUDCOPY_AUTH`,
  which artio-ship never read: the step failed asking for
  `--vault-secret-path`, and the credential was dropped. artio-ship now reads
  it, through the strict-secrets rule (`CLOUDCOPY_AUTH_FILE`; a plain
  `CLOUDCOPY_AUTH` is refused without `--allow-env-secrets` or
  `ARTIO_ALLOW_ENV_SECRETS=1`), as the provider's credential set: a JSON object
  with the Vault secret's field names, or for azure a bare SAS token. The auth
  method, region and s3compat endpoint may come from the set; flags win.
- artio-run checks that shape at preflight, before the extract, and refuses
  a reference that resolves to anything else, without repeating the value.
- artio-ship's native backend put the `_manifests/` trigger beside the data
  under `--dest-path`, while the log said `<bucket>/_manifests/`; it now
  uploads it to `_manifests/` at the root of the bucket or container, as the
  rclone and azcopy backends do. A downstream watcher on the documented
  location never saw a native-backend trigger before.
- `--endpoint` now takes precedence over the endpoint in the credentials for
  s3compat, as documented; before, the backends used only the secret's
  `s3_endpoint`.
- **Upgrade artio-run and artio-ship together** for a non-vault `auth_ref`.

### Breaking: OTLP exporter headers that carry a credential are secret files (artio-obs v1.2.0)

- artio-obs's trace exporter reads `OTEL_EXPORTER_OTLP_HEADERS` itself.
  The v1.2.0 notes said a library read it, which was wrong, and the variable
  can carry `Authorization=Bearer ...` or a vendor API key. It now follows the
  strict-secrets rule. A variable whose headers carry a credential is read
  from `OTEL_EXPORTER_OTLP_HEADERS_FILE`, and from the plain variable only
  with `-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1`, with a warning.
  A header carries a credential when its name contains `auth`, `key`,
  `token`, `secret`, `password`, `passwd`, `credential`, `cookie`, `session`,
  `signature` or `dsn`, or is `x-honeycomb-team`, or when its value starts
  with `Bearer ` or `Basic `. Credential-free headers (`x-scope-orgid`) stay
  plain. This is the rule artio-load applies to `PUSHPARQ_CATALOG_PROPS`.
- Refused, tracing is off and no header is sent. artio-run and services
  built on `obs.Runtime` log "tracing is off" with the refusal.
  artio-extract, which ignored every tracing setup error, now prints it too.
- `OTEL_EXPORTER_OTLP_TRACES_HEADERS` is read under the same rule and wins
  per header, as the OpenTelemetry specification says. Header values are
  percent-decoded (`Authorization=Bearer%20...`), as the specification's
  form has them; before, they were sent still encoded.
- `OTEL_EXPORTER_OTLP_METRICS_HEADERS` and `_LOGS_HEADERS` are not read by
  anything here. artio-obs has no OTLP metrics or logs exporter, and no
  command links an OpenTelemetry OTLP exporter.
- artio-obs now requires artio-secrets v1.2.0, which every command already
  requires. The commands pick this up when they are re-pinned to
  `artio-obs/v1.2.0`. Services in other repositories built on artio-obs get it
  when they move to that version.

### Fix: artio-decode `-emit json` honours the framing options

- `-emit json` dropped every framing `-O` option: `is_rdw_big_endian`,
  `is_bdw_big_endian`, `rdw_adjustment`, `bdw_adjustment`,
  `is_rdw_part_of_record_length`, `record_start_offset`,
  `record_end_offset`, `minimum_record_length`, `maximum_record_length`,
  `ignore_spanned_flag`, `file_start_offset`, `file_end_offset`, and also
  `copybook_format` and `record_name`. A file that converted to Parquet
  failed as JSON (`reader: short RDW record`), or decoded its header bytes
  as data. All of them now reach the decoder, as they do on the Parquet
  path.
- `-limit` now reads through the streaming decoder and stops at the last
  record it needs. Its own RDW walker assumed big-endian descriptors with no
  adjustment, so the same files failed there too.

## v1.3.0

Only artio-extract changed (`artio-extract/v1.3.0`); every other module is
as at v1.2.0.

### Upgrade notes

- **Installed connectors run sandboxed on Linux, and can be required to be
  signed.** artio-extract now uses artio-connect v1.2.0's connector trust.
  With `ARTIO_CONNECTORS_TRUSTED_KEYS` set, an unsigned or altered connector
  is refused before it runs; unset, signatures are not checked, with a
  warning unless `ARTIO_CONNECTORS_ALLOW` pins digests. On Linux, a
  connector that reads files outside its own directory (a TLS CA file its
  options name, say) now needs `ARTIO_CONNECTORS_SANDBOX_READ`, or
  `ARTIO_CONNECTORS_SANDBOX=off`.
  `ARTIO_CONNECTORS_ALLOW` is unchanged. See "Connectors and what they are
  trusted with" in `artio-extract/README.md`.

## v1.2.0

### Upgrade notes

- **Breaking: secrets are read from files by default.** A secret `NAME` is
  read from the owner-only file (mode 0400 or 0600) that `NAME_FILE` names. A
  secret supplied as the plain environment variable `NAME` is now refused at
  startup, with an error that names `NAME`, asks for `NAME_FILE` and names the
  opt-in. **One-line opt-out:** run with `-allow-env-secrets`, or set
  `ARTIO_ALLOW_ENV_SECRETS=1`. Opted in, each variable used is warned about
  once.
  - Covered: a contract's or catalogs file's `env:NAME` references (artio-run,
    artio-etl through artio-secrets, the authoring API), the Vault, AWS
    Secrets Manager and Azure Key Vault backends' own secrets
    (`VAULT_TOKEN`, `VAULT_SECRET_ID`, `AWS_SECRET_ACCESS_KEY`,
    `AWS_SESSION_TOKEN`, `AZURE_CLIENT_SECRET`), artio-extract's
    `ARTIO_FPE_KEY`, `ARTIO_KEYRING_AUTH`, `ARTIO_VAULT_AUTH` and credential-
    bearing `ARTIO_S3_PROPS` / `ARTIO_ADLS_PROPS`, artio-load's
    `ARTIO_UNITY_TOKEN` and `ARTIO_UNITY_CLIENT_SECRET`, artio-ship's
    `--bypass-vault` credentials, and the authoring API's `ARTIO_SESSION_KEY`,
    `ARTIO_OIDC_CLIENT_SECRET` and a connection's `dsn_env`.
  - `NAME` and `NAME_FILE` both set is refused in every mode.
  - `-require-secret-files` and `ARTIO_REQUIRE_SECRET_FILES` are accepted and
    are the default now; given together with the opt-in, they win.
    `ARTIO_ALLOW_ENV_SECRETS` with a value that is not a boolean is an error.
  - The authoring API runs under uvicorn and takes the opt-in only as
    `ARTIO_ALLOW_ENV_SECRETS=1`.
  - Not covered, and cannot be: a variable a library or child tool reads for
    itself (`PGPASSWORD`, the AWS and Azure SDKs' own variables). Listed here
    until now was `OTEL_EXPORTER_OTLP_HEADERS`, which is wrong: artio-obs's
    own exporter reads it, no library does, and it is covered from artio-obs
    v1.2.0 (see Unreleased). Also not covered: the values artio-run hands its own
    children (`PARQ_DSN`, `CLOUDCOPY_AUTH`, `PUSHPARQ_CATALOG_PROPS`), which
    it resolved under this rule first (covered since; see Unreleased).
- The platform demo writes its secrets to `.state/secrets/` and hands them
  over as `NAME_FILE` (`deploy/platform-demo/secret-files.sh`). It needs the
  matching releases of Artio Keyring, Artio Custody, Artio Orchestra, Artio
  DR and artio-etl, which read secrets the same way.

### Added

- artio-extract `connect -contract=v2` (`source.contract: v2` in a contract):
  **experimental** host for artio-connect's connector contract v2. A
  connector with a v2 side is read through `connectv2`; any other through v1.
  Values are turned back into their v1 text forms and landed in plan order,
  so the stages see the rows v1 gives them (byte-identical Parquet against v1
  for the reference connector, in process and over process protocol 2, with
  protection applied). `-drop` becomes the projection, the watermark bound a
  filter, splits are read ahead up to `-transform-workers` at once, and
  `-watermark-column` / `-since-*` give incremental reads. Resume tokens are
  not used. artio-run passes `-contract v2` and, under v2 only, allows
  `extract.watermark_column` on a connector source. The default stays v1.
- Nightly scale test at CI size (`deploy/scale/ci/`, `nightly.yml`;
  `scale.yml` by hand at a larger size): an EBCDIC unload and a Postgres
  extraction tokenized through Artio Custody and Artio Keyring at their
  release tags, landed in an Iceberg lake, read back and gated against every
  PAN in the feed and a baseline taken near the slow end of four CI runs.
- Classifier (authoring API): a column-name dictionary (tokenised and
  squashed names, common abbreviations, health special-category fields), free
  text decided by length, and birth dates kept only under a birth-like name.
  Held-out recall 65.2% -> 78.3%, precision 68.2% -> 83.3%
  (`deploy/scale/artifacts/CLASSIFIER-RECALL-2026-12.md`, with the held-out
  sets and the offline scorer).

### Fixed

- artio-extract `sql -parallel` with an object-store `-out` (`s3://...`)
  created a local directory named `s3:`, reported the URI as delivered and
  wrote nothing to the store. It now exits 2 and says what to do instead; the
  estate's Postgres source job drops `-parallel` for object-store
  destinations.
- Estate installer (`release/estate`, `docs/ESTATE.md`):
  - `estate.sh install` exited 0 when a role failed; it now fails naming the
    host and role. `status` lists failed and inactive units.
  - A host whose private address changed kept its old certificate; the
    certificate is reissued when its extensions change.
  - `harvest` ran every file in `/usr/local/bin` with `-version`, and
    `k3s-uninstall.sh` removed the control plane; only ELF binaries are run.
  - The standby's replication password was visible in the process list; it
    goes through a passfile. The firewall no longer flushes the tables k3s
    keeps (it owns only `table inet xogta`), and on an orchestra host it
    accepts the pod network.
  - Custody role: a vault that never started is no longer mistaken for one
    that lost its key (which pointed at a destructive reset).
  - Orchestra role: installs the artio-orchestra v1.1 charts the way that
    repository's smoke test does (recorded image tag, vendored Airflow
    dependency, anonymous pulls of the public images, the Secrets the charts
    need, a wait for a Ready node).
  - Source role: secrets in owner-only files under
    `/etc/xogta/source-secrets`, with `source.env` naming them; an existing
    FF1 key is moved, never regenerated.
  - Backups take the keyring secrets directory, not `keyring.env`.
  - `rehearse-lxd.sh`: one box first (`REHEARSE_BOXES`), cgroup v2, memlock
    for artio-keyringd and Vault, and a run beside Docker (egress through a
    proxy on the bridge, macvlan for the private network).

### Changed

- artio-extract requires artio-connect v1.1.1 (fixes `ToV1` handing out
  buffered rows after cancellation) and artio-hana v0.2.0.
- Module tags v1.2.0: artio-secrets and artio-tokstage (libraries), and
  artio-run, artio-extract, artio-load, artio-ship and artio-decode
  (commands; artio-decode is unchanged since v1.1.1 and tagged so every
  command installs at `@v1.2.0`). The commands require artio-secrets v1.2.0
  and artio-extract artio-tokstage v1.2.0. artio-catalog, artio-dq,
  artio-legacyenv and artio-obs are unchanged and stay at v1.1.1; the
  iceberg-go fork stays at `third_party/iceberg-go/v0.8.0-artio.1`.
