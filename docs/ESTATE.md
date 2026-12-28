# Installing the estate across machines

Everything else in this repository installs a toolchain. This installs the
services that toolchain talks to, on the machines they belong on, with one
command per host.

    curl -fsSL https://downloads.xogtatech.com/estate/install.sh | sudo sh -s -- --role keyring

Seven roles, as many hosts as the estate has:

| role | what runs there | reachable from |
|---|---|---|
| `keyring` | artio-keyringd and its Postgres primary | the source systems |
| `custody` | gateway, tokenize, vaultsvc, hmacsvc, HashiCorp Vault, its Postgres primary | the source systems, through the gateway only |
| `standby` | one vault's synchronous Postgres standby, and nothing else | its primary |
| `source` | the Artio Ingest tools; no listener at all — may appear many times (six in `estate.inventory.11box`) | nothing |
| `orchestra` | k3s, the Artio Orchestra master chart, Prometheus and Grafana — usually rides on a standby host (`standby,orchestra`) | an operator |
| `target` | SeaweedFS (S3), an Iceberg catalog and the loader | the source systems |
| `agent` | an Artio Orchestra Agent, on a source host (`source,agent`): Orchestra then runs that host's jobs | nothing |

A source host declares `SOURCE_KIND=ebcdic`, `postgres`, `kafka` or `db2`,
and the role installs the upstream to match: the generator, a Postgres source
database, a single-node broker, or an IBM Db2 database. The contract, the five
protections and both vaults are the same whichever it reads — which is the
point of running all four against one estate.

`standby` and `source` may appear more than once — one standby per vault, and
as many source systems as there are machines to spare. Several sources at once
is worth measuring: a vault that is fast for one caller and slow for five is a
vault nobody has measured. The 11-box estate
(`release/estate/estate.inventory.11box`) runs `source` six times — three
`ebcdic`, one `db2` that runs EBCDIC jobs as well, one `postgres`, one
`kafka` — beside custody, keyring, their two standbys and a target. `keyring`, `custody`, `target` and `orchestra` are found by
role and may each appear once; `estate.sh` refuses an inventory that repeats
one, or repeats a host name or private address.

`orchestra` rides on a standby, as `standby,orchestra` on keyring's standby host: WAL
replay is single-threaded and leaves the cores idle, and the control plane
needs about one of them. It gets its own host only when there is a spare.

Six sources are also what the connection pools are sized for. artio-keyringd's
pool must exceed the number of concurrent callers — sources ×
`XOGTA_KEYRING_CONC`, 6 × 16 = 96 — so the keyring role installs
`pool_max_conns=256` (`KEYRING_POOL_MAX_CONNS`), custody's vaultsvc and
tokenize get 256 each (`CUSTODY_POOL_MAX_CONNS`), and every cluster gets
`max_connections=1000` so a standby is never configured below its primary.

`release/estate/package-estate.sh` builds the archives, `release/estate/estate.sh`
brings up a whole estate from one machine, and `release/estate/install.sh` is
what a single host runs.

## The shape of it

    source ──────── mutual TLS ────────▶ custody gateway ──┬─▶ tokenize ──▶ hmacsvc (unix socket)
       │                                                   └─▶ vaultsvc ──▶ Vault
       └─────────── mutual TLS ────────▶ artio-keyringd

    every hop above is TLS, verified against one estate CA
    each vault streams to a synchronous standby, over TLS, on its own host
    nothing listens on a public interface

**hmacsvc cannot be moved.** It has no TCP listener in any deployment — it is a
unix socket by design, so it lives wherever tokenize lives. That is why custody
is one host rather than four.

**Each vault needs a synchronous standby**, on its own host or beside its
primary. Both vaults refuse to mint without one: a key or a token that would
not survive a failover protects data that would. Give a vault a `standby` host
in the inventory and the pair splits across two machines, which is what a
failover plan actually looks like — and it puts the network into the wait that
every Artio Custody commit already pays, because Artio Custody waits for the standby to
*replay* each commit rather than merely receive it.

## Transport: a VLAN or a tunnel

`TRANSPORT=vlan` uses the provider's private network; `TRANSPORT=wireguard`
builds a tunnel for hosts that share nothing but the public internet. **The
choice does not change what is encrypted.** Every hop is TLS, verified against
the estate CA, in both cases — including Postgres replication. What the tunnel
adds is a second layer, and what it costs is CPU in the middle of the numbers
being measured, which is why a 10 Gbit private network is better left alone.

Until recently artio-keyringd, vaultsvc and tokenizesvc had no TLS at all: they
served plain HTTP and were kept honest by docker network membership, which
works exactly as long as the whole estate is one machine. They now have TLS
listeners and verify their callers' certificates. Either transport then adds:

- a service binds its private address, or loopback, and never a public one;
- `nftables` drops everything that is not from the private network, except ssh
  and (under wireguard) the tunnel port;
- the gateway is the only service any other host talks to, and it demands a
  client certificate.

## Certificates

One CA per estate, issued by `estate.sh init` on the operator's machine and
never on a host. A host that issues its own certificate proves nothing to the
others; a CA that lives off the estate is what makes "this is the source
system" a statement the vaults can check.

Each host gets one certificate with `serverAuth` and `clientAuth`, valid for a
year, naming its private address and `<name>.<estate>`. It serves with it and
presents it when calling. Postgres uses the same pair, including for
replication, so the hop from a vault to its database is encrypted and verified
like every other.

There is no option anywhere to skip verification. An `https` endpoint with no
CA configured is refused at startup, naming the setting, rather than falling
back to the system roots and failing later with a message about certificates.

## Bringing one up

On the machine with the SSH keys:

    cd artio-ingest
    XOGTA_VERSION=0.1.0 sh release/estate/package-estate.sh ./dist-estate

    cat > estate.inventory <<'EOF'
    ESTATE_NAME=lab
    VERSION=0.1.0
    SSH_USER=root
    TRANSPORT=vlan
    PRIVATE_CIDR=10.0.0.0/24
    HOSTS="
    kr      keyring  203.0.113.11  10.0.0.11
    kr-sb   standby  203.0.113.12  10.0.0.12  STANDBY_OF=keyring
    cu      custody  203.0.113.13  10.0.0.13
    cu-sb   standby  203.0.113.14  10.0.0.14  STANDBY_OF=custody
    ra      orchestra          203.0.113.15  10.0.0.15
    src1    source   203.0.113.16  10.0.0.16  SOURCE_KIND=ebcdic
    src2    source   203.0.113.17  10.0.0.17  SOURCE_KIND=postgres
    src3    source   203.0.113.18  10.0.0.18  SOURCE_KIND=kafka
    "
    EOF

    sh release/estate/estate.sh up

`up` is `init`, `push`, `install`, `status`. It issues the CA, a certificate
per host and (under wireguard) the mesh keys; copies each host its own archive
and configuration; installs the vaults and their standbys together — a primary
waits for its standby to attach, and the standby waits for its primary to
listen — then the control plane, then the source systems, which check both
vaults before they call themselves done.

`./estate-state` holds the CA key, every host key, every mesh key and the
shared credentials — the keyring API token, the gateway credential and both
replication passwords — and, per custody host, `<host>/vault-operator.env`
(below). It is the most sensitive directory on the operator's machine.

## Upgrading one

Change `VERSION` in the inventory, then:

    sh estate.sh pause      # where Orchestra runs the loads; again, until none is running
    sh estate.sh init && sh estate.sh push && sh estate.sh install
    sh estate.sh status
    sh estate.sh verify
    sh estate.sh resume

`install` and `up` ask both hosts of each vault what they hold before they touch any.
A vault that failed over is installed as it is, with its database where the failover
put it (a pair that shares one host has to be failed back first). They refuse when a
host does not answer, when the pair is not in order (`rejoin` first), and on a vault host that holds
nothing while its standby, or `estate-state`, has a vault: see "Losing a vault host".
An install keeps a standby that follows, and copies one again that does not.

`install` upgrades the Master before the Agents, which Orchestra needs; keep
that order if you go host by host with `ONLY`. It restarts the vaults, the
object store, the Master and each Agent in turn, and a load that is under way
when a vault, the store or the Master restarts can fail, which is what the pause is for. A vault's PostgreSQL is started again only when it has to be, as for a new setting.
When the network between a vault's two hosts goes away in the middle of an install, that ends by itself after about a quarter of an hour; run it again when the network is back. The
keyring goes on serving meanwhile and takes nobody new. Custody does the same, unless its PostgreSQL was started again just before: then it serves nothing until the standby is back.

`pause` turns off, in Orchestra, every job of the Agents' hosts that is on, and
writes down which on the orchestra host; `resume` turns those same jobs on
again. Schedules are not touched, a job that was off stays off, and a host that
is down does not matter to either. While a job is off, "run it now" is refused.
A time that passes is not made up, unless the job's `misfire_policy` says so. A
job registered in between is on; run `pause` again to include it.

## Which host holds which credential

Each host gets a `secrets.env` (`/etc/xogta/secrets.env`, 0600 root) holding
only what its roles' setup reads; `estate.sh init` writes one per host into
`estate-state/<host>/secrets.env` and `push` replaces the host's file with it.

| role | names in its `secrets.env` |
|---|---|
| keyring | `ARTIO_KEYRING_API_TOKEN`, `KEYRING_REPL_PASS` |
| custody | `CUSTODY_SOURCE_CREDENTIAL`, `CUSTODY_REPL_PASS` |
| standby | the replication password of the vault in its `STANDBY_OF`, and no other |
| source | `ARTIO_KEYRING_API_TOKEN`, `CUSTODY_SOURCE_CREDENTIAL`; `S3_ACCESS_KEY`, `S3_SECRET_KEY` when the estate has a target |
| target | `S3_ACCESS_KEY`, `S3_SECRET_KEY` |
| orchestra | `GHCR_USERNAME`, `GHCR_TOKEN`, when the inventory gives them; every Agent's `ORCHESTRA_AGENT_PASS_<HOST>`. The alert channels, which can hold a credential, are a file of their own there ("Alerts", below) |
| agent | its own `ORCHESTRA_AGENT_PASS_<HOST>` |

One more key is not in `secrets.env`: the workload identity issuer's signing
key ("Reading data back", below). It goes to the orchestra host alone, in
`/etc/xogta/reveal/issuer.key`, and `verify` fails any other host that holds
one. The vault hosts get the issuer's public keys and their reveal policy.

A host with several roles gets the union. `sh estate.sh verify` (run by `up`
and by the rehearsal) checks every host: its `secrets.env` names exactly its
roles' set, nothing under `/etc/xogta` holds a Vault token, the unseal key, the
installer's credential or the custody service credentials, and only a custody host with
`VAULT_UNSEAL=local` keeps an unseal credential. It prints names, never values.

## Vault on the custody host

The custody role initialises Vault with one key share. The **root token** is
used once — to mount the KV engine and AppRole, and to issue the installer a
scoped AppRole (`xogta-installer`: create, never read or replace, the keys
under `secret/tokenization/`; read their metadata; write the `tok-*` policies
and roles; issue their secret_ids) — and is then revoked, and checked revoked.
Every later install logs in with that AppRole and revokes its token when it
ends.

The **unseal key** and the **installer's secret_id** are handed to the
operator: the role writes them to `/run/xogta/vault-handoff.env` (memory),
and `estate.sh install` moves them to `estate-state/<host>/vault-operator.env`
(0600) and deletes them from the host. No key is made in a new Vault, and no
card taken, before it has: an install that is cut before that begins again by itself.
Move a copy of that file to your secure
store: it is the only way to unseal the vault if the host loses its own copy,
and `estate.sh` needs it for every later custody install, which gets it over
ssh's stdin into `/run/xogta/vault-operator.env` for the length of the
install only. Nothing under `/etc/xogta` holds either.

An install of v1.10.7 or earlier that was cut before its end could leave Vault in use and
`vault-operator.env` nowhere. Run `install` again. With `VAULT_UNSEAL=local` the host has
the unseal key, and the install makes the operator another credential with it. Without the
key, nobody can open that Vault once it is sealed: while the custody services still run,
their cards can be read through them and nowhere else, so do not restart the host.

What happens after a restart is `VAULT_UNSEAL` in the inventory:

- `local` (the default): the custody host also keeps the unseal key, encrypted
  with `systemd-creds` to the host's credential key (and its TPM, when it has
  one) in `/etc/xogta/vault-unseal.cred`, and `xogta-vault-unseal.service`
  unseals at boot. The estate comes back from a power cut with nobody
  involved, which is what a rehearsal or a leased benchmark session needs. A
  copy of the file without the host's key opens nothing; root on the running
  host can still decrypt it. Where `systemd-creds` cannot encrypt, the key is
  a plain 0400 file, `/etc/xogta/vault-unseal.key`, and the install and
  `verify` say so.
- `manual`: no key on the host. After a restart Vault is sealed and
  `xogta-vault-unseal.service` waits, and with it every custody service. Run
  `sh estate.sh unseal`: it sends the key from `vault-operator.env` over ssh's
  stdin to Vault's unseal endpoint, so it touches neither the disk nor a
  command line, and the services start. This is the choice for anything
  holding real card numbers: a stolen or imaged host cannot open its vault.

Changing it is an inventory edit, `estate.sh init`, `push`, and
`ONLY=<custody host> estate.sh install`. `sh rehearse-lxd.sh reboot cu`
restarts the custody container and proves the choice: back by itself with
`local`, waiting until `estate.sh unseal` with `manual`. `reboot` on any host
waits for every enabled `xogta-*` unit to be active (a unit not yet started
after the boot counts as not back) and, on an orchestra host, for what
`estate.sh status` checks there: every control-plane pod Ready and the Master
API answering 200 on https `/health/ready`, verified against the estate CA.

### What a stolen login of a vault's database can do

`keyvault_app` and `tok_app` are what the keyring and custody log in to their databases with. The passwords
are in files on the vaults' hosts. Somebody who has one can still read and change every row that the service
can, and see what else is asked of that Postgres. The wrapped keys and the sealed cards do not open without
the keys, which are not there. The keyring's login also owns its tables, so it can drop them and switch off what
keeps an erased person erased. What it can no longer do is become the superuser: that one runs nothing in a
vault's database that the login could have put there. The tables are read and written by the login itself, and custody's
login makes nothing in its database and owns nothing of it.

Do the same when you look into a vault yourself. A plain `psql -d keyring` of the superuser would run what a thief left
there. On the vault's host as root, or on its standby's:

<!-- steps: look-inside -->

    su postgres -c "psql -X -p 5432 -U keyvault_app -d keyring"
    su postgres -c "psql -X -p 5432 -U tok_app -d tokenization"

An install puts a rule at the top of `pg_hba.conf` for that. It lets the system account `postgres` in, over the
socket, and no other: not one of a service.

**An install stops when custody's database has a trigger, or something that does not belong to a superuser.**
Artio puts neither there. It stops before it changes anything, the release that was there runs on, after a restart too,
and it prints what it found with the statement that removes it. Never add `CASCADE`: that can take the cards along. A line that
begins with `--` is about a table with rows, which is for you to decide. Extensions, and what a superuser of yours
made, are left alone. So are Artio's own tables when they belong to the login, as a rotation on an earlier release could
leave them: the install gives them back to `postgres`. If you made what it names, make it again as a superuser, or in another database. If
nobody knows it, take the login for stolen, and give the vault a new password.

Artio knows its tables by their names. The next index of a rotation has to be called `pan_index_v` with a number, as
`tok-schemagen -suffix _v2` names it.

**Each install sets the rights in custody's database again**, to what Artio's logins need. A role that you made there keeps the
right to read where it has it, and nothing more; the install names it. Nobody but the owner can make temporary tables there.

**A new password for a login.** The vault's database has to be on its own host, and not failed over. This takes the old one
away where the installer keeps it, and an install without it makes another:

<!-- steps: new-password -->

    ssh -n root@$KR 'rm -f /etc/xogta/keyring-db.env'
    ssh -n root@$CU 'sed -i "/^PG_APP_PASS=/d" /etc/xogta/custody-pg.env'

Then `sh estate.sh install`. **The vault is down from the change of the password until its services restart, near the end of
that install.** Do it when nobody needs it: stop the loads first (`sh estate.sh pause`).

An older copy of the vault's files, or custody's backup, has the old password. It does not come back with them:
when what is kept on the host is not what the login has in the database, an install takes neither and makes a new one.
`verify` says when the two differ. **But a database that is restored from a base backup, as custody's is, has its old password
too**: give it a new one as above, before you open that vault.

### Files that a service's account cannot change

What the vaults' services only read belongs to root: `/etc/xogta/keyring`, `/etc/xogta/custody` and `/etc/vault.d`. Each
service reads there through its group, and cannot make, exchange or rename anything. Two kinds of files in it are the
service's own, `0400`, as its program takes no secret that others can read: the KEKs, tokens and DSNs, and what logs in to a KMS.
It can change the text of these, and root takes only from a DSN what the installer writes there.
Where a service writes, as in `/var/lib/keyring`, and in all that is Postgres's, the installer works as that service.

**An upgrade takes these directories over while the services run.** What it finds there and Artio did not put there ends it, with
the name and where it leads: a link, a file with a second name, or one of another account. Nothing of that is used, and what
runs there goes on.

    /etc/xogta/keyring has things in it that Artio did not put there: ...

Look where each leads, remove it, and install again. If nobody here made it, somebody works as that service's account:
take the host for lost, and [replace it](#losing-a-vault-host). If a backup that you put back by hand has the numbers of
another host's accounts, give the files to the service first (`chown -R keyvault:keyvault /etc/xogta/keyring`, or
`chown -R tok:tok /etc/xogta/custody`).

**With the keys in a KMS** it also compares where the vault logs in, and by which CA, with the directory of your KMSs (`estate-kms`,
which `push` brings the digests of). Google's credential file is one of these when it is for a workload identity federation: it holds no key,
and names the file with the token. A service account's file holds its key, and is a login. When that is not the same it stops before it changes anything, and names the file. Give
the login once more, and install again:

    sh estate.sh key-custody keyring identity <KMS>

While a second KMS is not retired the file can be of either; the message shows the path, and one below `previous` is the second one's. When both are
not the same, begin with the second one's, then give the one's in use, and the second one's again. The command says so, and refuses another order.

**A DSN that is not as Artio wrote it** is named by `estate.sh verify`, and an install stops at it, as it says where the vault's
database is. `estate.sh rejoin keyring`, or `custody`, writes it anew.

### When a login has become more than that

An install, and `key-custody` for custody, stop when `keyvault_app`, `tok_app`, `tok_keys` or `replicator` is a superuser, may make
roles or databases, or is a member of a role that Artio did not put it in. On releases up to v1.11.0 a stolen login could
get there. A superuser runs programs on that host as the account `postgres`, and can change what Postgres says about itself. So
taking the right away again mends nothing, and that an install finds nothing proves nothing about a superuser who
covered his tracks.

**Take that host for lost, and the host of its standby, which has the same database.** Do not repair them:

1. Take both off the network. Keep their disks for whoever investigates.
2. Restore the vault on new hosts ("Restoring it on new hosts", below) from a backup that is older than the theft.
3. Custody's old password comes back with its backup, in the database as well: give it a new one, as above, before you open the vault again.
4. The KEKs, and what opens custody's Vault, are in files that the account `postgres` cannot read. Whether somebody got further on
   that host, its database cannot tell. If you cannot rule it out, rotate those keys too.

The install names any other superuser as well, and goes on. Yours can stay. If nobody made it, the same holds.

## What each host generates for itself

**On 1.0.0.103 and earlier**, an install could report success with the vault's keys not yet on
the disk. A power cut in the first minutes after it could leave the key files empty, and what
was taken in meanwhile unreadable. After a first install with such a release, before the
first real person or card: run `sync` on every vault host, check that the key files below are
not empty, and copy the keys away. Do not cut the power in the first minutes. From 1.0.0.104
on the install does the first by itself before a vault opens.

Some secrets must not come from the operator's machine, and these do not:

| secret | where it is made | what happens if it is lost |
|---|---|---|
| the two KEKs | the keyring host, once | every wrapped key in that database is scrap |
| `k_index` and the DEK | the custody host's Vault, once | every token and sealed PAN is unreadable |
| Vault's unseal key | the custody host, handed to the operator (above) | the vault cannot be unsealed |
| Postgres replication and application passwords | each vault host | recoverable; reinstall regenerates them |
| the FF1 key | the source host, once (`/etc/xogta/source-secrets/fpe-key`, 0400) | FPE columns cannot be reproduced |

An install makes a key only for a vault that never had one. It asks the database, and
makes none when it holds rows, when a wrapped key is on the host, or when the database
cannot be asked, and says what to restore. `XOGTA_VAULT_RESET=yes` is refused beside
cards for the same reason.

### What opens a vault, and what to keep

A vault is its database and what opens it. Keep both, and not in one place.

| | Keys in files, the default | Keys in a KMS |
|---|---|---|
| keyring | `/etc/xogta/keyring/`: the KEKs, in the clear, and the number after `-kek-version` in `xogta-artio-keyringd` | the key set: `/etc/xogta/keyring/kms/` **and** `/etc/xogta/keyring-kms.env` |
| custody | `/var/lib/vault`, and `estate-state/<custody host>/vault-operator.env` with its unseal key | the key set: `/etc/xogta/custody/kms/` **and** `/etc/xogta/custody-kms.env` |
| to reach the database again | `/etc/xogta/keyring-db.env` and `keyring-pg.env`; `/etc/xogta/custody-pg.env` | the same |
| elsewhere | | the KMS and its keys, and `KMS_DIR`, which is not to be kept with the copy |

`estate.sh` keeps a copy of all of this but the keys in the clear and what logs in to a KMS, in
`estate-state/<vault host>/copy-<vault>/`. It takes one after every install and `check`, and
after every command that changes a key set. So with keys in a KMS a backup of `estate-state` and one of `KMS_DIR` have what a lost vault
host needs, and with keys in files the first two cells are yours to back up, the way
an HSM partition would be.
A copy that differs from the last is kept beside it, by the time it was replaced, and
a copy is never replaced by one of another vault.

`vault-operator.env` belongs to one `/var/lib/vault`. An install that makes a new Vault puts its own
there and keeps the one before beside it, with the time in its name: keep it as long as you keep a
backup of that Vault.

**The keys alone are no backup.** Without the vault's database nobody's key and no card is there,
and without these files the database opens nothing. How to take both, and how to bring a vault back
from them when both databases are gone, is in "Backups, and a vault restored from a backup alone", below.

An install makes a key only for a vault without rows. When there are rows and the key
is missing, or the database cannot be asked, it makes none and says what to restore.
`XOGTA_VAULT_RESET=yes` is refused beside cards for the same reason. A KEK file that is
there and empty is what a power cut left on a host installed by v1.10.7 or earlier: the
install names it, and says how to put a copy back or to begin with an empty vault.

`install` ends by saying which keys are on one host alone. Take the copy as soon as it does.
For the keyring one command makes it, as follows. For custody it is by hand.

### A copy of the keyring's keys

Decide who keeps it: somebody other than the person who runs the estate, on a machine that is
not part of it, or in a safe. They make a key pair for this and send you the certificate alone:

    openssl req -x509 -newkey rsa:3072 -days 3650 -subj "/CN=keyring key copies" \
      -addext keyUsage=critical,keyEncipherment -keyout holder.key -out holder.pem

Then, on the operator's machine:

    sh estate.sh backup-keys keyring --for holder.pem --fingerprint <SHA-256>

The fingerprint is what the holder reads to you, by telephone or in person and not over the way
the file came. On their machine: `openssl x509 -noout -fingerprint -sha256 -in holder.pem`. Whoever
swaps the file on its way would otherwise get a copy that they can open.

The keyring's host packs the files and encrypts them for that certificate. The operator's machine gets the
encrypted file only, in `estate-state/<host>/keys-keyring-<time>.cms`. **What is in it is worth
as much as the vault:** the KEKs, and also the keyring's API token, the capability that erasures
need if there is one, and the password of the vault's database. Where the installed release can, the
host first checks that these keys open the vault's rows, and makes no copy if they do not.

**A copy that nobody has opened is no copy to count on.** Send the file and `estate.sh` to the
holder, who runs this on their own machine. It needs no network, writes nothing and shows no key:

    sh estate.sh backup-keys --verify keys-keyring-<time>.cms --key holder.key

It needs OpenSSL 3 or later and python3. The `openssl` that comes with macOS cannot open such
a file: name another with `OPENSSL=/opt/homebrew/bin/openssl`. It shows a word that is only inside the
copy. **The holder writes it down and keeps it with the key**: putting the copy back needs it. When the holder has read it to you:

    sh estate.sh backup-keys keyring --opened <word>

It says at the same time whether the vault still uses these keys. Until then, and again when the vault
has a new KEK, `verify` warns and does not fail; it names a copy that has no key in use any more.
Each copy, and that it was opened, is written to `estate-state/fence-audit.log`. Make a new one after
each change of a KEK.

If the keys are lost, and only then: bring the vault's database up, take the copy, the private key and
`estate.sh` to the keyring's host for as long as it takes, and run as root:

    sh estate.sh backup-keys --restore keys-keyring-<time>.cms --key holder.key --word <word>

Anybody who has the holder's certificate can make a file that opens with that key. The word shows that
it is the one which this estate made. If it is lost, give the digest of that file instead, the first
word of its line in `estate-state/<host>/keys-keyring.copies`.

It opens the copy in memory and puts nothing in place unless all of it is right: only the files that
a copy has, for the vault that this database is of, with keys that open its rows where the installed
release can check that. Where any KEK or a key set is there it refuses, as a copy could take
the place of a key that nothing else has. If it is cut short, run it again: it goes on. On a host that
has lost the vault's database settings too, it names the address in the copy, and takes it only when
you give it back with `--database`. Other files that are there stay. It says what to run
next, and which `-kek-version` the keyring's unit has to name.

With the KEKs in a KMS there is nothing to copy with this: the host has them only as that KMS
wrapped them, and the command says so. **A copy made before the move opens the vault without the KMS**,
until a KEK is added. Once the files on the host are destroyed (`forget`), have the copy destroyed too;
`verify` names the ones made on this machine. While keys are being moved or restored, or when it
cannot be told where they are, no copy is made, and the command says why.

## Backups, and a vault restored from a backup alone

For the case that both hosts of a vault are gone, or both databases. While a standby still
has the database, use that one: this way loses everything since the last backup.

If only the vault's own host is lost, see "Losing a vault host": `restore` is for that, also with the keys in
a KMS. Not tried yet: this way for a vault whose KEK or `k_index` was rotated, and for one with its keys in a KMS. The lines
are meant to be run as they stand; only the values in the first block of each part
are yours. "You see" is what must be there before you go on.

### What to back up

| | What | Without it |
|---|---|---|
| keyring | the database `keyring` | every person's key |
| | `/etc/xogta/keyring/`: the KEKs, prior ones too | the same: no key in the database opens |
| | `/etc/xogta/keyring.env` | the names of prior KEKs |
| custody | the database `tokenization` | every card |
| | `/var/lib/vault`: k_index and the DEK, every version | the same: no card opens |
| | `estate-state/<custody host>/vault-operator.env`: the unseal key | `/var/lib/vault` does not open |
| | `/etc/xogta/custody/`, `/etc/xogta/custody-pg.env` | the passwords that the database was made with |
| both | `estate-state` and the inventory: the CA, the hosts' names and credentials, the reveal grants | every other host has to be set up again |

**The unseal key and `/var/lib/vault` are two halves.** One without the other opens nothing.
`vault-unseal.cred` on the host is not a copy of the unseal key: it opens on that host only.

**Databases first, then the keys.** A key made after its copy was taken would open rows that
your copy of the keys knows nothing of. The other way round is harmless.

**When:** once after the first install, before the first real person or card. Then **once a day, after
the day's erasures**. After every install as well, because it renews credentials that belong together, and
after every new key, but **never between the start and the end of a rotation**. Whoever and whatever
was taken in after the last backup is lost with the vault, and what was written under their keys and
tokens can never be read again.

**Keep the newest 30, and delete the older ones.** A backup of the keyring's database still has the key
of everybody who was erased after it was taken, so an erasure is complete only when the last such backup
is gone:

| | |
|---|---|
| day 1 | the key is destroyed in the vault. That day's backup is without it; the 29 older ones still have it |
| each day after | one of those is deleted |
| day 30 | none is left, and the erasure is complete |

- Keep more than 30, or miss a day, and the last day moves with it.
- The keyring's backup is a dump, which has the rows as they are now and nothing else. **A base backup,
  an image of a host's disk and the database's own files and log can still hold the wrapped key of
  somebody erased**, also after a `VACUUM`. So the same limit holds for them, and for directories that were
  set aside (`discard-copies`, below): keep none longer than 30 days. All of it is useless once the
  operational KEK has been rotated and the old one destroyed everywhere.
- After a restore within that time, the erasures since the backup are done again before anything else
  reaches the vault (step 6).

**The keyring's can be taken for you,** encrypted, every night, and only the newest 30 kept: "The keyring's
day", below. It is off until you name who can open them and where they go. **Without it, and for custody, you run
this and you delete:** put both into your own scheduler, and check that both happen.

**With the keys in a KMS:** a backup from before the move, and any old copy of the hex files, opens the vault
without that KMS. It opens later backups of the database too, until the KEKs have been rotated: the move
wraps the same KEKs.

**Where:** in two places, encrypted, and not where the data is that the keys open. The limit of 30 is for
each of them.

### The keyring's day

Once a day, at 02:30 UTC unless you say otherwise, the hosts of the keyring do three things:

| | |
|---|---|
| clean | what an erased key left in Postgres's own files and log is overwritten, on both hosts, and searched for again |
| dump | the database is dumped, encrypted for a certificate before any of it touches a disk, and sent to one or two targets. Each keeps the newest 30 |
| dates | once no target keeps a dump from before an erasure, that day is written down for it |

One that fails does not stop the others. **A run without a good end is begun again,** within half an hour or some minutes after the host has booted: when the
power cut it, when a step of it failed, and when it was the other host's before a failover. That is done three times, and on the same day only, by UTC. A
target that has the day's dump takes no second one. After a
failover the other host does it, without anybody.

**Who opens them.** Somebody makes a key pair as for the copy of the KEKs (above), and reads you the
certificate's fingerprint. **It must be somebody else than whoever keeps the KEKs.** A dump has every person's key,
wrapped, and the KEKs open them: whoever has both private keys can open everybody's data alone, that of
people erased in the last 30 days too. The installer can only warn when both are the same certificate.

**Where they go.** One or two hosts of yours that are no hosts of a vault; take two. Each needs `sshd`, an account of its own
for this and room for 31 dumps. On such a host, as root:

    useradd -m dumps && install -d -o dumps -m 0700 /srv/keyring-dumps

On the operator's machine, print its program and put it there as `/usr/local/lib/keyring-dumps.sh`:

    sh estate.sh keyring-dumps target >keyring-dumps.sh

Then once, on the target, with the disk mounted that the dumps are to be on:

    su dumps -s /bin/sh -c 'sh /usr/local/lib/keyring-dumps.sh /srv/keyring-dumps setup'

That gives the directory an id. Without it the target refuses, so a disk that is not mounted one day does not count as one that
keeps nothing. The id fits this one directory: in a copy made by `cp`, `rsync` or `tar` it does not, and the target refuses as well.

**To move a target to a new disk:** mount it, copy the dumps there, and run `setup` there again. It is a new target then.  The old
disk still has its dumps, so no date is written down until you have deleted them and said so (`keyring-dumps gone`, below). Two
targets from one image get an id each, by `setup` on each. **A copy of a whole disk, block by block,** a snapshot or clone by ZFS, btrfs or LVM, or a copy of a virtual machine, has the same id and it
fits: `setup` refuses there until you have removed the file `id`. While both answer, no date is written down. A copy that nobody asks is one that nobody but you knows of.

In the inventory, with the target's own `/etc/ssh/ssh_host_ed25519_key.pub`, which you read there and not over the network:

    KEYRING_DUMPS_FOR=dumps-holder.pem
    KEYRING_DUMPS_FINGERPRINT="<SHA-256, as its holder reads it to you>"
    KEYRING_DUMPS_TO="
    dumps@backup-1.example ssh-ed25519 AAAA...
    dumps@backup-2.example ssh-ed25519 AAAA...
    "
    KEYRING_DAY=02:30

`KEYRING_DAY` is in UTC, and after your last job of the day. Then `init`, `push` and `install`, and print the logins of both hosts for each target's
`/home/dumps/.ssh/authorized_keys`:

    sh estate.sh keyring-dumps logins /srv/keyring-dumps

Today's run, now, and then what is kept and how the last day went:

    sh estate.sh keyring-dumps run
    sh estate.sh keyring-dumps

**What a login can do there** is run that program: list what is kept, and bring a dump. It cannot read one back, nor delete.
The target takes one dump a day and counts them itself, by its own clock, and it deletes the oldest only when a new one has
arrived whole. So a day without a dump, a full disk or a clock that jumps takes no good dump away. Whoever steals
the login can bring one false dump a day, and after 30 days the good ones are gone. Each of ours is signed by the vault's hosts,
and `verify` fails on the first day on which the newest is not. Then delete the false one at the target, and renew the login:
remove `/etc/xogta/keyring-day/login` on both hosts and install.

**The dates are the database's own,** by the clock of the primary's host. Who was erased while that clock was ahead gets the date
only once that day has come; the run says so, and nobody else waits for it.

**A primary whose standby is not connected does nothing:** no clean-up, no dump, no date, and `verify` says so. A host that was lost starts its old
database as the primary that it was, and what a run wrote there would keep `rejoin` from taking it back. So while the standby is away there is
no new dump. None is missing: without a standby the vault takes nobody new and erases nobody, so all that can lack in the newest one is
what came between it and the moment when the standby went. The day is begun again within half an hour after the standby is
back, if that is on the same day by UTC. After `promote --old-primary-is-down` the new primary makes its dumps alone, until it has a standby.

**An install does not begin while the day is at work** on one of the vault's hosts, and says so; run it again when the day has ended. When a dump
or a clean-up begins later, on whichever host, the install waits for it before it changes the vault's tables, two hours at most. A target
may take hours for a dump. For an install that cannot wait, as with a security update, stop the day on that host:
`systemctl stop xogta-keyring-day`. It is begun again within half an hour, and waits for the install then. An install does not wait
for a `pg_dump` that somebody else runs: then it can stop with the keyring's message that the tables are held. The vault goes on as it
was, and the same install goes through after that dump.

Who waits for whom, and for how long at most:

| waits | for | at most, and then |
|---|---|---|
| an install, at its start | the day on either host | not at all: it says so and changes nothing |
| an install, before it changes the tables | the dump, and the primary's part of the clean-up, on whichever host | 2 hours; it stops, and is run again |
| the same, at the change itself | whoever holds a table: somebody else's `pg_dump` too | 1½ minutes; it stops, and is run again. After an answer of the standby's part of the clean-up it tries three times |
| the same | a clean-up that began just before it | until that has ended |
| the day | an install, or a `key-custody` command, on its own host | 2 hours; no dump that day, and `verify` fails |
| the primary's part of the clean-up | the standby's part to be there; and a transaction from before it | 5 minutes, and 10; it says what is left, and the dump is made |
| the same | rows that others are changing just then, on both hosts, and the standby to have replayed its log | 30 minutes each; it says what is left, and the dump is made |
| the standby's part of the clean-up | the day on the primary's host | 2 hours; it ends |
| the dump | the standby, to have its number; and a target | 1 minute, and 4 hours. It holds nothing in the database while it is sent |

**While the two hosts have different releases of the keyring,** as when they are upgraded one after the other, the clean-up gives no evidence, and `verify` shows that
as a warning. Nothing is lost by it: the next day with one release on both gives it for all who were erased meanwhile.

**`/var/lib/artio-keyring-notes`** is on both hosts. The keyring's daemon notes there that it uses an index file that the vault does not know of yet, as it cannot tell
the vault while no standby is in sync. The clean-up gives no evidence before that is settled. Remove nothing there by hand unless the keyring's message says so.
**Before you go back to a release with keyring v1.8.1 or earlier,** whose clean-up reads no notes and could say that a key is gone which is still in such an index file, do this
on each of the two hosts. See that `ls /var/lib/artio-keyring-notes/daemon` shows nothing. A note that is there goes by itself while the standby is in sync and the keyring runs; if one
stays, `verify` and the clean-up's message say what to do. Then `rm -f /var/lib/artio-keyring-notes/clean/sign`, so that no daemon relies on notes that nobody reads,
and install the earlier release.

**An install at the hour of the day, and then a second one:** the day of the standby's host waits for the first install, and the primary's can be over by then. The
clean-up there then waits for another run, for two hours at most, and an install in that time is refused with "the clean-up and the dump, is at work on" that host.
Nothing is wrong, and the day's dump is there. `sh estate.sh keyring-dumps run` ends the wait: it begins a run, which makes no second dump that day.
Run the install again when it has ended.

**A `verify` that fails just after a `rejoin`** can say of the host that came back "is a primary, and no standby is connected to it. The vault can be on the other host by now",
though the pair is in order. That host had begun its run of the day when it was still by itself, and ended it when it was the standby already. Nothing is wrong:
the line goes when today's run has ended again there. `sh estate.sh keyring-dumps run` does that. By itself the run is begun again within half an hour, on the same
day by UTC, and can then wait two hours for one on the other host; `verify` says the same until then.
If it says so again after `keyring-dumps run` has ended, the pair is not in order: do what `verify` prints for it.

**Never drop the replication slot `standby1`.** It is the estate's own, for the vault's standby. When the day runs while `rejoin` copies a host, the clean-up takes
the slot for one that no standby uses, and `verify` can say "a replication slot belongs to no standby that is at work ...: standby1" until the next run.
Once `rejoin` has ended, `sh estate.sh keyring-dumps run` clears that. A slot with another name is not the estate's: find out whose it is.

After a failover the vault's host has the standby. When both days begin during an install there, that waits for the clean-up on the other host,
which waits five minutes for the part of the vault's host, and goes on without it.

**A day without a dump,** as when the vault's hosts stay off until midnight, moves the dates, as the older ones stay longer. `verify` says how old the newest and the
oldest are. **No date is written down while there may be dumps where nobody answers:** a target that is away, a disk that is not mounted or was
replaced, a target that you took out of the inventory. The run names it, with its id. When you have deleted all dumps
there, say so, and the dates go on:

    sh estate.sh keyring-dumps gone <id> [--by <your name>]

Who said it and when is kept in the vault, and the answer to an erasure names it when a date relies on it. **The vault itself
knows its targets,** so a failover loses none: an id is in its database, on the standby too, before the first dump goes there.

**After a restore no date is written down for up to 30 dumps.** The dumps from between the restored one and the restore are not
of the vault as it is now: they can have the key of somebody who was erased again since. The run names them, and they go by
themselves when 30 newer ones have come. A failover that lost the last seconds can do the same for one dump.

**And the run asks you once.** A database from before does not know a target that came later. The run asks whether there is a dump at any
other place, and says what the vault knew last and what each target that it knows shows now. When there is one, put that target
into the inventory or delete its dumps. When there is none:

    sh estate.sh keyring-dumps gone unknown [--by <your name>]

**When the vault came back from an image of its hosts,** or its database was set back in place, it looks to itself as if nothing had
been. So say it, before the next night:

    sh estate.sh keyring-dumps restored [--by <your name>]

Then the run asks the same. It also asks by itself when it sees a dump that is newer than the database, but only a target that it still
asks can show one. If one host of the two came back and the other did not, that is not a restore: `rejoin` copies it anew.

**A dump that nobody has opened is none to count on.** Now and then copy one from a target, and see that it is ours:

    sh estate.sh keyring-dumps check <directory of the dump>

(On Debian and Ubuntu that needs the package `perl`.)

Give it to whoever has the private key, with `estate.sh`. It opens it, writes nothing, and shows a word that is only inside:

    sh estate.sh keyring-dumps open <directory of the dump> --key holder.key

When they have read it to you: `sh estate.sh keyring-dumps opened <word>`. After 90 days without, `verify` warns.
**For a restore** they add `--to <new directory>`, which then has `keyring.dump` and `keyring.counts` as step 2 below takes them.
That dump is not encrypted any more: destroy it when it is loaded.

**A vault whose keys were moved into a KMS.** The move wraps the same KEKs, and `forget` destroys their files on the
host. An old copy of the KEKs, from `backup-keys` or an older backup, still opens every dump, those of today
too. That ends 30 dumps after the last row under these KEKs is gone: add new ones in the KMS
(`key-custody keyring add`), move everybody to them (`artio-keyring rotate`), and have the copies destroyed.

**The clean-up asks every database server that ever had the vault.** One that was copied anew is forgotten when its old directory
is deleted, which `rejoin` and `discard-copies` do. Of a host that is lost for good nobody but you can say so. Until then no erasure
is said to be gone, and the message has the server's name:

    sh estate.sh discard-copies keyring --lost-server <name>

Images of the hosts' disks, and logs that you ship elsewhere, are not looked at by any of this.

### Taking it

On the operator's machine, in the directory with `estate-state`. `*_DB` is the host on which the
primary database runs now: the standby's after a failover. Nothing stops for it.

<!-- steps: backup-where -->

    KR=203.0.113.11 KR_DB=$KR
    CU=203.0.113.13 CU_DB=$CU
    B=backup-$(date -u +%Y%m%dT%H%M%SZ)

<!-- steps: backup -->

    umask 077; mkdir "$B"
    echo "select 'people under KEK ' || dek_version, count(*) from subject where dek_ct is not null group by 1
      union all select 'erased', count(*) from subject where shredded_at is not null
      union all select 'retained copies under KEK ' || dek_version, count(*) from retained_copy group by 1 order by 1;" >"$B/keyring.sql"
    { printf '%s\n' '\set ON_ERROR_STOP on
      begin isolation level repeatable read read only;
      select pg_export_snapshot() as snap \gset
      \setenv SNAP :snap
      \o | cat >&2'
      cat "$B/keyring.sql"
      printf '%s\n' '\o
      \! pg_dump -Fc -p 5432 -U keyvault_app $(pg_dump --help | grep -o -m 1 -e --no-statistics) --exclude-table-data=erased_note --snapshot="$SNAP" keyring
      \if :SHELL_ERROR
      select 1/0;
      \endif'; } >"$B/keyring-dump.sql"
    echo "select 'cards under DEK ' || dek_version, count(*) from vault group by 1
      union all select 'index entries', count(*) from pan_index order by 1" >"$B/custody.sql"
    ssh root@$CU_DB 'cd /tmp; runuser -u postgres -- psql -X -At -p 5432 -U tok_app -d tokenization' <"$B/custody.sql" >"$B/custody.counts"
    ssh root@$KR_DB 'cd /tmp; runuser -u postgres -- psql -X -qAt -p 5432 -U keyvault_app -d keyring' <"$B/keyring-dump.sql" >"$B/keyring.dump" 2>"$B/keyring.said" &&
      grep -E '^(erased|(people|retained copies) under KEK [0-9]*)[|][0-9]+$' "$B/keyring.said" >"$B/keyring.counts" && rm "$B/keyring.said" && echo ok 1 || cat "$B/keyring.said"
    ssh -n root@$CU_DB 'cd /tmp; runuser -u postgres -- pg_basebackup -D - -Ft -X fetch -c fast -p 5432' >"$B/custody-base.tar" && echo ok 2
    ssh -n root@$KR 'tar -C / -cf - etc/xogta/keyring etc/xogta/keyring.env' >"$B/keyring-keys.tar" && echo ok 3
    ssh -n root@$CU 'cd /; sum() { find var/lib/vault -type f -exec sha256sum {} + | sort | sha256sum; }
      a=$(sum); tar -cf - var/lib/vault etc/xogta/custody etc/xogta/custody-pg.env; [ "$a" = "$(sum)" ]' >"$B/custody-keys.tar" && echo ok 4
    cp -Rp estate-state estate.inventory "$B/" && echo ok 5
    (cd "$B" && find . -type f ! -name SHA256SUMS -exec shasum -a 256 {} + >SHA256SUMS && shasum -a 256 -c SHA256SUMS >/dev/null) && echo ok 6
    cat "$B/keyring.counts" "$B/custody.counts"

You see `ok 1` to `ok 6` and the counts. If one is missing, run that line again; `ok 4` fails when
Vault wrote something while it was copied. A backup without all six is none.

The keyring is dumped as it was at one moment, with the counts of that moment, and nobody waits for it.
`ok 2` can fail on a busy vault with "requested WAL segment ... has already been removed": take it in a quieter
hour.

**A backup that was never restored is a hope.** Go through the next part on two spare hosts that
do not reach the estate, before the first real person or card and after every change of release.

### Restoring it on new hosts

New hosts, with nothing on them, for the vaults **and their standbys** (a primary waits for its standby), at the **private** addresses that the old ones had. The public ones
may differ. If an old host is still alive, switch it off first: two vaults of one name must never
run beside each other.

**Work in a new directory, never in the one with your only `estate-state`.** The first install below
makes a new and empty vault, and puts that vault's unseal key into
`estate-state/<custody host>/vault-operator.env`. This release keeps the one before beside it, with
the time in its name. Earlier ones wrote over it without a word: the end of the old unseal key, and of
every card.

#### 1. The software, with an empty vault

<!-- steps: restore-where -->

    B=$PWD/backup-20261225T140000Z
    KR=203.0.113.21 KR_SB=203.0.113.22 CU=203.0.113.23 CU_SB=203.0.113.24
    CU_NAME=cu
    HOSTS="kr krsb cu cusb"

`HOSTS` are the vault hosts and their standbys, and `CU_NAME` is custody's, by their names in the inventory.
These go with it as they are:

<!-- steps: restore-functions -->

    values() { echo "with B=$B KR=$KR KR_SB=$KR_SB CU=$CU CU_SB=$CU_SB CU_NAME=$CU_NAME HOSTS=$HOSTS"; }
    given() {
      for v in "$B" "$KR" "$KR_SB" "$CU" "$CU_SB" "$CU_NAME" "$HOSTS"; do
        [ -n "$v" ] || { echo "STOP: a value of the first block is empty: $(values). Set them all"; return 1; }
      done
    }
    when() { sed -n "s/^$1 done //p" .restoring | tail -n 1; }
    may() {
      [ -s .restoring ] || { echo "STOP: this is not the directory of a restore. Go into the one that step 1 made"; return 1; }
      given || return 1
      [ "$(sed -n 2p .restoring)" = "$(values)" ] || { echo "STOP: this restore was begun $(sed -n 2p .restoring). You are $(values)"; return 1; }
      [ -z "$(when "$1")" ] || { echo "STOP: $1 is done already, since $(when "$1"). Go on with what comes after it"; return 1; }
      for s in new pause empty unseal-key keyring custody unseal standby install check erase clean; do
        [ "$s" != "$1" ] || return 0
        [ -n "$(when "$s")" ] || { echo "STOP: $s comes before $1, and is not done"; return 1; }
      done
      echo "STOP: there is no step $1"; return 1
    }
    did() {
      [ -s .restoring ] || { echo "STOP: this is not the directory of a restore. Go into the one that step 1 made"; return 1; }
      echo "$1 done $(date -u +%Y-%m-%dT%H:%M:%SZ)" >>.restoring; echo "done: $1"
    }

The new directory has a file, `.restoring`, which says of which backup it is, for which hosts, and what is done.
**Each block below looks there first.** It says `STOP` and does nothing in another directory, with another backup or other
hosts, before its turn, or a second time, and `done:` when it went through. One that fails can be run again. In a new
shell go into that directory and run the two blocks above again, with the full path of the backup in `B`.

<!-- steps: restore-software -->

    if ! given; then :
    elif [ -s .restoring ]; then echo "STOP: this is the directory of a restore already, $(head -n 1 .restoring). The last that is done: $(tail -n 1 .restoring)"
    elif [ -e restore ]; then echo "STOP: a restore was begun here, $(head -n 1 restore/.restoring 2>/dev/null). The last that is done: $(tail -n 1 restore/.restoring 2>/dev/null). Go into the directory restore and go on after that, or move it aside and begin again"
    else
      umask 077; (cd "$B" && shasum -a 256 -c SHA256SUMS >/dev/null) && echo "backup is whole" &&
        mkdir restore && cp -p estate.sh lib.sh restore/ && cd restore &&
        { echo "begun $(date -u +%Y-%m-%dT%H:%M:%SZ), of $B"; values; } >.restoring &&
        cp -Rp "$B/estate-state" "$B/estate.inventory" . &&
        find estate-state -mindepth 2 -maxdepth 2 -name 'copy-*' | while read -r c; do mv "$c" "${c%/*}/old-${c##*/}"; done &&
        did new && echo "you are in $PWD"
    fi

You see `backup is whole`, `done: new` and the new directory. Else stop: nothing was changed where you were.

In this `estate.inventory` put the new public addresses of these hosts. The others may stay as they are. Keep `VERSION`, the names, the private
addresses and `PARTITIONS` as they were. `estate-state` keeps a copy of what each vault host had,
`copy-keyring` and `copy-custody`, and an install refuses a new vault beside the one of another. So the old
ones got another name above, and those of the empty vault get one in step 4.

**No load may reach the vaults from here until step 6 is done.** Stop Orchestra's loads:

<!-- steps: restore-pause -->

    may pause && sh estate.sh pause

Again, until it says that none is running, and then: `did pause`. If the orchestra host is lost too, it starts
none, and you say `did pause` at once. Stop your own programs that call the keyring
(port 18091 of its host) or the token gateway as well. Then:

<!-- steps: restore-empty -->

    may empty && sh estate.sh init && ONLY="$HOSTS" sh estate.sh push && ONLY="$HOSTS" sh estate.sh install && did empty

You see `every role installed`. If not, run the last line again until you do. **This is not your vault yet:**
it is empty and has keys of its own.

Only now, and never while that install is unfinished, put the old unseal key back:

<!-- steps: restore-unseal-key -->

    may unseal-key && cp -p "$B/estate-state/$CU_NAME/vault-operator.env" "estate-state/$CU_NAME/vault-operator.env" && did unseal-key

#### 2. The keyring's database and keys

Each of the next two steps looks at its host first, and copies nothing to one that has another vault. If you stop after that, for
whatever reason, the files stay in `/root` there. They hold keys in the clear, so take them away:

<!-- steps: restore-wrong-host -->

    ssh -n root@$KR 'cd /root; for f in keyring.dump keyring-keys.tar; do [ ! -e $f ] || shred -u $f; done'
    ssh -n root@$CU 'cd /root; for f in custody-base.tar custody-keys.tar; do [ ! -e $f ] || shred -u $f; done'

<!-- steps: restore-keyring -->

    look_keyring() {
      # 0 when there is none, or it is closed: this step was cut
      n=$(ssh -n root@$KR 'cd /tmp; runuser -u postgres -- psql -XAt -p 5432 -d postgres -c "select count(*) from pg_database where datname = \$\$keyring\$\$ and datallowconn"' 2>/dev/null) || n=unknown
      [ "$n" != 1 ] || n=$(ssh -n root@$KR 'cd /tmp; runuser -u postgres -- psql -XAt -p 5432 -U keyvault_app -d keyring -c "select count(*) from subject"' 2>/dev/null) || n=unknown
      [ "$n" != unknown ] || { echo "STOP: the keyring on $KR does not say whether it is empty. Nothing was copied there. See that its database runs, and look at KR in the first block"; return 1; }
      [ "$n" = 0 ] || ssh root@$KR 'cd /tmp; runuser -u postgres -- psql -XAt -p 5432 -U keyvault_app -d keyring' <"$B/keyring.sql" 2>/dev/null | cmp -s - "$B/keyring.counts" ||
        { echo "STOP: the keyring on $KR has $n people, and is neither the empty vault of step 1 nor this backup. Nothing was copied there. Look at KR in the first block"; return 1; }
    }
    may keyring && look_keyring && scp "$B/keyring.dump" "$B/keyring-keys.tar" "$B/keyring.sql" "$B/keyring.counts" root@$KR:/root/ &&
    ssh -n root@$KR 'set -e
      stop() { echo "STOP: $1"; exit 1; }
      p() { (cd /tmp; PGOPTIONS="-c synchronous_commit=local -c search_path=pg_catalog" runuser -u postgres -- "$@"); }
      there() { [ "$(p psql -XAt -p 5432 -d postgres -c "select count(*) from pg_database where datname = \$\$$1\$\$")" = 1 ]; }
      own() { (cd /tmp; runuser -u postgres -- psql -XAt -p 5432 -U keyvault_app -d "$@"); }
      triggers() { own $1 -c "select concat_ws(chr(32), tgrelid::regclass, tgname, tgenabled) from pg_trigger where not tgisinternal order by 1"; }
      if there keyring; then
        p psql -Xq -v ON_ERROR_STOP=1 -p 5432 -d postgres -c "alter database keyring allow_connections true"
        n=$(own keyring -c "select count(*) from subject") || n=unknown
        if [ "$n" != 0 ]; then
          own keyring </root/keyring.sql 2>/dev/null | cmp -s - /root/keyring.counts ||
            stop "keyring here is not the empty vault of step 1 (rows: $n). Nothing was changed"
          echo "the backup is loaded already"; exit 0
        fi
        systemctl stop xogta-artio-keyringd
        p psql -Xq -v ON_ERROR_STOP=1 -p 5432 -d postgres -c "drop database if exists keyring_restored" -c "create database keyring_restored owner keyvault_app template template0"
        for e in pg_prewarm pg_stat_statements; do
          p pg_restore -l </root/keyring.dump | grep -q "EXTENSION - $e" || continue
          p psql -Xq -v ON_ERROR_STOP=1 -p 5432 -d keyring_restored -c "create extension $e schema public"
        done
        p pg_restore -p 5432 -U keyvault_app --no-owner --no-comments --exit-on-error --single-transaction -d keyring_restored </root/keyring.dump
        own keyring_restored </root/keyring.sql | cmp - /root/keyring.counts || stop "what was loaded is not what was dumped. The vault here is still the empty one"
        [ -n "$(triggers keyring)" ] && [ "$(triggers keyring)" = "$(triggers keyring_restored)" ] || stop "the triggers that guard erasures are not those of this release. The vault here is still the empty one"
        tar -C / -xpf /root/keyring-keys.tar --exclude=etc/xogta/keyring/dsn etc/xogta/keyring etc/xogta/keyring.env
        sh /opt/xogta/keyring/current/role/key-custody.sh rights; rm -f /var/lib/keyring/resolve.idx; sync
        p psql -Xq -v ON_ERROR_STOP=1 -p 5432 -d postgres -c "alter database keyring allow_connections false" -c "select pg_terminate_backend(pid, 5000) from pg_stat_activity where datname = \$\$keyring\$\$" -c "alter database keyring rename to keyring_empty_$(date -u +%Y%m%d%H%M%S%N)"
      fi
      there keyring || p psql -Xq -v ON_ERROR_STOP=1 -p 5432 -d postgres -c "alter database keyring_restored rename to keyring"
      cat /root/keyring.counts' && did keyring

You see the counts of the backup, and `done: keyring`. The dump is loaded into a database of another name, all of it
or nothing, by the vault's own login: what is in a dump can be a function that runs, and not only rows. Only when its counts are those of the backup and its triggers those of this release does it
become `keyring`. Until then the vault is the empty one, and its service is stopped. The standby follows by itself.

If the highest number after "people under KEK" is not 1, the KEK was rotated, and the unit of the new
vault does not know that. Put the number in before you go on, here for 2:

    ssh -n root@$KR "sed -i 's/-kek-version 1 /-kek-version 2 /' /etc/systemd/system/xogta-artio-keyringd.service; systemctl daemon-reload"

#### 3. Custody's database, and its Vault

<!-- steps: restore-custody -->

    look_custody() {
      n=$(ssh -n root@$CU 'cd /tmp; runuser -u postgres -- psql -XAt -p 5432 -U tok_app -d tokenization -c "select count(*) from vault"' 2>/dev/null) || n=unknown
      aside=$(ssh -n root@$CU '[ ! -e /srv/pg/postgresql/17/custody.empty ] || echo yes')
      [ "$n/$aside" != 0/ ] || return 0
      if [ -n "$aside" ]; then echo "STOP: this step was cut on $CU before: the empty vault is set aside there. Run the block restore-custody-again below, and then this one again"
      elif [ "$n" = unknown ]; then echo "STOP: custody on $CU does not say whether it is empty. Nothing was copied there. See that it runs, and look at CU in the first block"
      else echo "STOP: custody on $CU has $n cards, and is not the empty vault of step 1. Nothing was copied there. Look at CU in the first block"; fi
      return 1
    }
    may custody && look_custody && scp "$B/custody-base.tar" "$B/custody-keys.tar" "$B/custody.sql" root@$CU:/root/ &&
    ssh -n root@$CU 'set -e
      n=$(cd /tmp; runuser -u postgres -- psql -X -At -p 5432 -U tok_app -d tokenization -c "select count(*) from vault") || n=unknown
      [ "$n" = 0 ] && [ ! -e /srv/pg/postgresql/17/custody.empty ] || { echo "STOP: custody here is not the empty vault of step 1 (rows: $n), or it was set aside before. Nothing was changed"; exit 1; }
      systemctl stop xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc xogta-tok-hmacsvc vault postgresql@17-custody
      cd /srv/pg/postgresql/17; mv custody custody.empty
      install -d -o postgres -g postgres -m 0700 custody
      tar -C custody -xf /root/custody-base.tar; chown -R postgres:postgres custody
      mv /var/lib/vault /var/lib/vault.empty; mv /etc/xogta/custody /etc/xogta/custody.empty
      mv /etc/xogta/vault-unseal.cred /etc/xogta/vault-unseal.cred.empty
      tar -C / -xpf /root/custody-keys.tar; chown -R vault:vault /var/lib/vault
      sh /opt/xogta/custody/current/role/key-custody.sh rights
      sed -i "s#@[^/@]*/#@localhost:5432/#" /etc/xogta/custody/vaultsvc-dsn /etc/xogta/custody/tokenize-dsn
      systemctl start postgresql@17-custody vault; sleep 5; pg_lsclusters
      cd /tmp; runuser -u postgres -- psql -X -At -p 5432 -U tok_app -d tokenization </root/custody.sql
      VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/etc/xogta/tls/ca.pem vault status | grep -E "Initialized|Sealed" || true' &&
    cat "$B/custody.counts" && did custody

<!-- steps: restore-unseal -->

    may unseal && sh estate.sh unseal && did unseal

If it says `STOP`, that host has another vault, or this block was cut short before. Which of the two is in the message. After a
cut, however late, this puts the empty vault back. What the cut run left stays beside it as `.cut-<time>`:

<!-- steps: restore-custody-again -->

    ssh -n root@$CU 'set -e
      [ -e /srv/pg/postgresql/17/custody.empty ] || { echo "STOP: nothing was set aside here"; exit 1; }
      systemctl stop xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc xogta-tok-hmacsvc vault postgresql@17-custody
      cut=cut-$(date -u +%Y%m%dT%H%M%SZ)
      for d in /srv/pg/postgresql/17/custody /var/lib/vault /etc/xogta/custody /etc/xogta/vault-unseal.cred; do
        [ -e "$d.empty" ] || continue
        [ ! -e "$d" ] || mv "$d" "$d.$cut"
        mv "$d.empty" "$d"
      done
      systemctl start postgresql@17-custody; sleep 5; pg_lsclusters'

You see the counts twice, the first may be higher by what was taken in during the backup, `Initialized true`, `Sealed true`, and then `unsealed`. **`Sealed true` before the
last line and `unsealed` after it is the proof that the unseal key and `/var/lib/vault` belong
together.** If it stays sealed, one of the two is of another vault: stop, nothing is lost.

If `k_index` was rotated, put its number into `-key-version` of `xogta-tok-hmacsvc` on this host the same
way: with the wrong one, known cards get a second token. The versions of the DEK need nothing, the
next step names every one that the restored Vault has.

#### 4. The install again, over the restored vault

Custody's standby is a copy of the empty vault, and an install does not replace a database that is
another one than its primary's. It is set aside first, and only if it is a copy of the empty vault of step 1:

<!-- steps: restore-standbys -->

    aside() {
      ssh -n root@$1 "/usr/lib/postgresql/17/bin/pg_controldata /srv/pg/postgresql/17/$3.empty" | sed -n "s/^Database system identifier: *//p" >"$3.empty.id"
      ssh -n root@$2 "empty='$(cat "$3.empty.id")' c=$3_standby;"' set -e
        stop() { echo "STOP: $c on this host $1. It was left as it is"; exit 1; }
        d=$(readlink -f /var/lib/postgresql/17/$c)
        if [ -d "$d" ]; then
          id=$(/usr/lib/postgresql/17/bin/pg_controldata "$d" | sed -n "s/^Database system identifier: *//p")
          [ -n "$empty" ] && [ "$id" = "$empty" ] || stop "is no copy of the empty vault"
          port=$(pg_lsclusters -h | awk -v c=$c "\$2 == c { print \$3 }")
          is=$(cd /tmp; runuser -u postgres -- psql -At -p "$port" -d postgres -c "select pg_is_in_recovery()") || is=unknown
          [ "$is" = t ] || stop "is not a running standby (in recovery: $is)"
          [ ! -e "$d.empty" ] || stop "has $d.empty beside it already"
          pg_ctlcluster 17 $c stop
          mv "$d" "$d.empty"
        fi
        [ -d "$d.empty" ] || stop "has no data directory"
        pg_dropcluster 17 $c
        echo "set aside: $c"; pg_lsclusters'
    }
    may standby && aside "$CU" "$CU_SB" custody && did standby

You see `set aside`, and it is not in the list. After `STOP` do not go on: a name in the
first block of step 1 is wrong, or the vault failed over since. Then:

<!-- steps: restore-install -->

    may install && {
    if [ -s custody.empty.id ]; then
      find estate-state -mindepth 2 -maxdepth 2 -name 'copy-*' | while read -r c; do mv "$c" "${c%/*}/empty-${c##*/}"; done
      rm custody.empty.id
    fi
    ONLY="$HOSTS" sh estate.sh install && did install
    cmp "$B/estate-state/$CU_NAME/vault-operator.env" "estate-state/$CU_NAME/vault-operator.env" && echo "the old unseal key is kept"
    ssh -n root@$KR 'curl -s -o /dev/null -w "keyring ready: %{http_code}\n" http://$(. /etc/xogta/estate.conf; echo $THIS_BIND_IP):18091/ready
      cd /tmp; runuser -u postgres -- psql -d postgres -Atc "select application_name, sync_state from pg_stat_replication"'
    ssh -n root@$CU 'curl -s -o /dev/null -w "custody ready: %{http_code}\n" http://$(. /etc/xogta/estate.conf; echo $THIS_BIND_IP):9464/ready
      cd /tmp; runuser -u postgres -- psql -d postgres -Atc "select application_name, sync_state from pg_stat_replication"
      systemctl restart vault; sleep 3; systemctl restart xogta-vault-unseal
      VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/etc/xogta/tls/ca.pem vault status | grep Sealed'; }

It gives custody a new standby, keeps the keys that are there, and seals the old unseal key to
the new host. You see `every role installed`, `the old unseal key is kept`, both `ready: 200`, a standby
that is `sync` for each, and `Sealed false` after Vault was restarted: the host comes back by itself.

#### 5. Does every row open?

The counts say that the rows are there, not that the keys open them. "Ready" does not say it either.
One key opens all rows of its version, so **a row of each version of each key** has to open. Which
versions there are is in the counts.

- **The keyring.** `artio-keyring rotation` names a version for which there are rows and no key. It
  compares numbers and opens nothing. So read a value of a person that you know, from your data, for
  each KEK version; and `artio-keyring investigate` one retained copy, which has a KEK of its own.
- **Custody.** Look up a card that you know: the token must be the old one. That proves k_index. Then have
  a token of each DEK version revealed. That proves the DEK.
- **Prepare that beforehand.** Keep a test person with one value and its ciphertext, one with a retention class,
  and a test card with its token, and make new ones after every rotation.

<!-- steps: restore-check -->

    may check && ssh -n root@$KR 'set -a; . /etc/xogta/keyring-operator.env; set +a; /opt/xogta/keyring/current/bin/artio-keyring rotation'

This release has no command that opens every row. For the rehearsal we used a test program with the
product's own code, and every row opened. When you have seen that they open: `did check`.

#### 6. Erase again what was erased since the backup

**A restore brings back everybody who was erased after the backup**, with a key that works. Do this before
anything else reaches the vault. Every erasure left an evidence file, `erase-<person>-<time>.json`, where
`-evidence-dir` said; that directory is not on this host any more, so keep it with the backup. For
each one later than the backup, with the reason and the day it was requested:

<!-- steps: restore-erase -->

    may erase && ssh -n root@$KR 'set -a; . /etc/xogta/keyring-operator.env; set +a
      /opt/xogta/keyring/current/bin/artio-keyring erase -subject holder:42 -reason DSR-1042 -requested 2026-12-01 -evidence-dir /root/erasures'

When all of them are done, or there is none: `did erase`.

Links, holds and early purges since then are gone too, and have to be made again. The same holds for whatever was
loaded since: load it again, from the source.

#### 7. Open it, and clean up

Install the other hosts (`sh estate.sh push && sh estate.sh install`), let the loads start again
(`sh estate.sh resume`) and start your own programs. Then this directory is the estate's; put the old
one away. The files in `/root` hold keys in the clear:

<!-- steps: restore-clean -->

    may clean && ssh -n root@$KR 'shred -u /root/keyring.dump /root/keyring-keys.tar; cd /tmp
        for d in $(runuser -u postgres -- psql -XAt -p 5432 -d postgres -c "select datname from pg_database" | grep "^keyring_empty_[0-9]*$"); do runuser -u postgres -- dropdb -p 5432 $d; done' &&
      ssh -n root@$CU 'shred -u /root/custody-base.tar /root/custody-keys.tar' && did clean && mv .restoring restored

`custody.empty`, `/var/lib/vault.empty` and the like, on the standbys too, are of the
empty vault of step 1. What ends in `.cut-<time>` is of a step that was cut short, and holds keys.
They can go once step 5 is done. Take a new backup.

The dump brings the names of the database servers that it was taken on. The keyring's day looks each night for
what erased keys left on every server that it knows, and those are no more. When the old hosts' disks are destroyed,
and not before, say so. It writes down who said it:

<!-- steps: restore-old-servers -->

    sh estate.sh discard-copies keyring --before-restore

### Logs of the databases

Both vaults' databases, and their standbys, write a statement that takes longer than five seconds into their log.
Until 1.0.0.104 with its parameters: for a batch of the keyring the identifiers of its people and their wrapped keys,
for custody the sealed card numbers. From this release on only the statement and its time are there, and of an
error not the row it was about. An install of an earlier release could leave a database password there too, in a
statement that was slow or failed.

**An upgrade does not delete the old files.** On every vault host and standby host, as root:

    grep -alsE "DETAIL:  .*(arameters: .1 = |Failing row contains|Key [(])|ROLE .*PASSWORD .[0-9a-f]{8}" /srv/pg/postgresql/*/*/log/* /var/lib/postgresql/*/*/log/*

Each file that this names has such lines; `verify` names them too. Look at what you need of them, and delete them with
`shred -u <file>`, the one of today after midnight. The directories that end in `.stale-<time>` or `.empty` have a log of
their own. `estate.sh harvest` and `watch` of earlier releases copied
these files to the operator's machine, into `pglogs` of each host's results: delete them there too. This one leaves such
lines out, and says how many.

There is one file a day, and nothing removes them. Keep none longer than 30 days, like the backups: custody's base
backup and an image of the disk have them inside.

### What not to do

- Do not install on an empty custody host with your only copy of `estate-state` (step 1).
- **Do not take `every role installed` or `ready` for a restored vault.** An empty vault says the same.
- **Do not set `XOGTA_VAULT_RESET=yes`** when Vault is sealed. It begins with an empty one.
- Do not let a load reach the vault before step 6 is done (`sh estate.sh pause`, step 1). New people and cards would be taken into an empty
  vault, or erased ones used again.
- Do not restore over a database that still runs, nor one vault's keys beside another's rows.
- Do not mix two backups. Keys that are newer than the database are fine; older ones may not be.
- Do not restore in the middle of a rotation without both keys: name both versions in the units first.
- Do not throw the old hosts' disks away before step 5.

## Disks

**An install formats no disk that you did not name for that host.** Data goes to `/srv/pg` on a
vault or a standby, `/srv/xogta` on a source system and `/srv/target` on the target. If
something is mounted there, it is used as it is, and that is all there is to do. Otherwise
it stays on the disk that directory is on, usually the boot disk, and the install says how
much room is there: a 228 GiB extract on a 500 GB boot disk fails hours into a run.

To have an install make the file system, name the disk on that host's line in the inventory,
by its lasting name:

    src1  source  203.0.113.15  10.0.0.15  DISKS=/dev/disk/by-id/nvme-A,/dev/disk/by-id/nvme-B

then `init`, `push` and `install`. An install without `DISKS` lists the disks that look empty,
by these names. That one looks empty does not mean that nobody needs it: a raw database
device or an encrypted volume can have neither a partition nor a signature. A vault or a
standby takes one disk. A source system and the target take several, striped without
redundancy, because what they hold can be made again.

A disk that you name is still refused, with what was found, when it is or carries the boot
disk, has a partition, a mount, swap or any known signature, belongs to an array, a volume or a
multipath device, cannot be read, or has data where it is looked for: in the first and last
16 MiB, in 64 KiB at every GiB, and in 64 KiB at 4,096 places evenly over the disk. All are
looked at before the first is formatted. **This is a sample.** A few small pieces of data
between those places are not found, and whether the disk is free is for you to know. To use
one that had data, wipe it yourself. Nothing is formatted over files that are in the
directory already, nor from inside a container.

A disk belongs to one host alone. `estate.sh` refuses the same name on two hosts, and `install`
asks each host for the WWN or the serial number of its disks and refuses one that two of them
see. A shared disk that has neither is not recognised.

Once a disk is in use it is in `/etc/fstab`, and no later install looks for one. If it is
missing after a restart, the install stops: it takes no other in its place, and does not
begin again on the boot disk.

**On 1.0.0.103 and earlier**, an install formatted every NVMe device on which `lsblk` showed no
file system. That includes a disk with raw data, with or without partitions, such as a
database's own devices or an encrypted volume with its header elsewhere. Before you install
one of those releases on a host that has such a disk, mount something at that host's
directory, and it looks for none. Without a disk of its own, mount the directory on itself:

<!-- steps: before-1.0.0.103 -->

    mkdir -p /srv/pg /srv/xogta /srv/target
    for d in /srv/pg /srv/xogta /srv/target; do mount --bind $d $d; done

Do it again after a restart, before the next install of such a release.

## NUMA and DDR4

Two sockets of DDR4 is two NUMA nodes, and three defaults are wrong for that:

- **Transparent huge pages off.** Postgres asks for explicit huge pages above
  32 GB of buffers; THP on top of that stalls under a write-heavy load while
  the kernel defragments.
- **Postgres started under `numactl --interleave=all`.** A 64 GB buffer pool
  allocated on one node means every backend on the other socket reads across
  the interconnect. Interleaving makes every backend equally far from memory,
  which is the best answer short of pinning backends to nodes.
- **`vm.zone_reclaim_mode=0` and `vm.swappiness=1`.** A machine with 256 GB
  should never swap a vault's buffers, and local reclaim on a NUMA box evicts
  cache rather than using the other socket's free memory.

The source role also records `XOGTA_DECODE_WORKERS` as the count of *physical*
cores rather than threads. The decode touches every byte once, so it is
bandwidth-bound: the second thread of a core mostly waits for memory the first
thread is already waiting for.

## Why the Postgres settings are what they are

The installer does not use the distribution's defaults, because on this
workload they cost about 4× throughput. Measured on 2026-09-21, minting into a
vault holding 12–17M rows:

| standby | mints/second | trend |
|---|---|---|
| 1 GB buffers, default background writer | 16,200 | falling |
| 4 GB buffers, tuned writer and read-ahead | 58,000–69,000 | flat over 3M |

Artio Custody commits with `synchronous_commit=remote_apply`, so every commit waits
for the standby to *replay* it, and replay is single-threaded. With too little
memory the replay reads a page from disk and evicts a dirty one for nearly
every record — about a million of each per million mints — and the whole estate
waits behind it. The settings in `release/estate/lib.sh` give each cluster a
quarter of the host's RAM — a third when it is the only cluster on that host,
which is what a `standby` host is — raise `bgwriter_lru_maxpages` from 100 to
1000, drop `bgwriter_delay` to 10 ms, and deepen replay read-ahead
(`maintenance_io_concurrency` 128, `wal_decode_buffer_size` 16 MB). Above
32 GB of shared buffers they also request huge pages, because 4 KiB pages at
that size cost gigabytes of page tables.

Checkpoints are timer-driven: `max_wal_size` 64 GB, `checkpoint_timeout`
30 min, `wal_compression` on. With 1 GB, custody forced a checkpoint about
every 20 seconds and, with `full_page_writes`, wrote ~100 GB of WAL for a
2.9 GB database; at 64 GB it wrote 6.2 GB per 10M mints and premint doubled
(2026-09-25). The cost is crash recovery that may replay up to 64 GB of WAL.
The Go services on the mint path (artio-keyringd, vaultsvc, tokenize) run with
`GOGC=800` (`XOGTA_GOGC`): vaultsvc at the default spent two thirds of its CPU
in the collector.

The installer also pre-loads each vault's tables and indexes into memory when
it finishes (`pg_prewarm`, heaps first so indexes survive), because a cold
vault reads every random page from disk.

**Give the vault hosts real memory.** These are the numbers that decide the
run: 64 GB per vault host is comfortable for tens of millions of keys, 16 GB is
not.

## Metrics and logs

Every service already exposed Prometheus metrics; nothing collected them. Now
the admin listeners bind the private address, every host runs a node exporter,
every database host a Postgres exporter, and the control host runs Prometheus
and Grafana. The scrape configuration is generated from the inventory by
`estate.sh init`, so a host that moves cannot leave a stale target behind.

Because a leased box is returned with everything on it, `estate.sh harvest`
copies home, incrementally and repeatably:

- the journal since the last harvest, by cursor, so nothing is copied twice or
  missed in between;
- the Postgres logs, settings, table sizes and `pg_stat_statements`;
- the configuration as installed, with **every secret's value replaced** — the
  shape survives, the credentials stay on the host that made them;
- what the runs wrote: manifests, stage timings, resource usage, summaries;
- the machine's own facts: CPU, memory, NUMA, disks, firewall, packages,
  versions;
- and from the control host, a Prometheus snapshot of the series themselves.

`estate.sh watch` runs that on a loop. Harvesting only at the end is a plan
that fails the first time a box dies at hour seven. The journal is configured
persistent and unthrottled for the same reason: a rate-limited log is a
question nobody can answer afterwards.

`RUNBOOK.md` is the session itself — one agent per box, ten hours, the phases
in order, and what each agent records.

## Upstream software the roles install

The roles run as root, so nothing they install from upstream is fetched from a
moving target or piped into a shell. Each download is a pinned release,
checked against a sha256 written in the role (`fetch_pinned` in `lib.sh`), and
the install stops when the checksum differs:

| What | Role | Pinned | Another release |
|---|---|---|---|
| k3s binary | `orchestra` | v1.37.3+k3s1 | `K3S_BINARY_URL` with `K3S_BINARY_SHA256` |
| k3s install script (writes the unit; installs the binary already in place) | `orchestra` | the script at that tag | `K3S_INSTALL_SCRIPT_URL` with `K3S_INSTALL_SCRIPT_SHA256` |
| helm | `orchestra` | v3.22.2 | `HELM_URL` with `HELM_SHA256` |
| Prometheus, when the distribution has no package | `orchestra` | 2.53.2 | `PROMETHEUS_VERSION` with `PROMETHEUS_SHA256` |
| SeaweedFS | `target` | 4.57 | `SEAWEEDFS_VERSION` with `SEAWEEDFS_SHA256` |
| IBM's Db2 CLI driver | `source` (db2) | v12.1.4 | `DB2_CLIDRIVER_URL` with `DB2_CLIDRIVER_SHA256` (below) |

A URL or version without its sha256 is refused. Like Kafka's settings, these
go at the top of the inventory or after one host's private address, and
`estate.sh` writes them into that host's `estate.conf`. The checksums are
those each project publishes for the file (helm's `.sha256sum`, k3s's
`sha256sum-<arch>.txt`, Prometheus's `sha256sums.txt`); bumping a version means
changing its checksums with it. `release/estate/test/pinned-downloads-test.sh`
checks that no role pipes a download into a shell and that `fetch_pinned`
refuses a mismatch; with `--online` it also fetches every pinned file and
compares it with the committed sha256.

What these programs send home by themselves is off: SeaweedFS's cluster
statistics, and Grafana's usage reports, update checks and plugin downloads.
Updates come with a release of this installer or your distribution's.

## Kafka on a source host

A source host with `SOURCE_KIND=kafka` runs a broker from Apache's tarball
(Kafka 4.3.2 by default; `KAFKA_VERSION` changes it). Apache's mirrors carry
only current releases: a release that has dropped off them, as the 3.x line
did in December 2026, is only on archive.apache.org, which throttles to tens
of KB/s, most of an hour for the tarball. A current release comes from dlcdn
in seconds (the 135 MB 4.3.2 tarball took about 5 s through the mirror
chooser, measured December 2026). The role takes it from the first of these
that has it:

1. `KAFKA_TGZ`: a tarball already on the host. Nothing is downloaded.
2. A tarball in the source archive (`BUNDLE_KAFKA=1 sh
   release/estate/package-estate.sh` puts it there with its `.sha512`), or in
   `/opt/xogta/release`.
3. `APACHE_MIRROR`: your own or the nearest Apache mirror (Artifactory, Nexus,
   a university mirror), laid out as Apache's dist, so
   `$APACHE_MIRROR/kafka/<version>/<tarball>`.
4. Apache's mirror chooser (`closer.lua?action=download`). It only picks a
   nearby mirror for current releases; for an older one (3.9.1, say) it sends
   you to the archive.
5. dlcdn.apache.org, then downloads.apache.org (current releases only).
6. archive.apache.org, last, retried and resumed until it finishes.

Each download connects within 20 seconds, resumes where an earlier try
stopped, and moves on from a source slower than 100 KB/s for a minute (the
archive excepted). Whatever the source, the tarball must match Apache's
published SHA-512 or the install stops: the digest comes from a `.sha512`
beside the tarball, from `KAFKA_SHA512`, or from downloads.apache.org or
archive.apache.org. An air-gapped host therefore needs the `.sha512` next to
its `KAFKA_TGZ` (or `KAFKA_SHA512` set); a bundled tarball carries it.

`APACHE_MIRROR`, `KAFKA_TGZ`, `KAFKA_VERSION` and `KAFKA_SHA512` go at the top
of the inventory (estate.sh writes them into each source host's
`estate.conf`), or after one host's private address to set them for that host
alone. `estate.inventory.11box` shows the first two.

The broker is a single KRaft node, broker and controller both, and needs
Java 17 or later (the role installs it). A fresh install formats its storage
as a dynamic quorum (`controller.quorum.bootstrap.servers`, `kafka-storage
format --standalone`), the 4.x way. A host that already runs another release
(3.9.1, from an estate before 0.1.5) is upgraded in place: the role replaces
`/opt/kafka`, keeps the log directory and its static
`controller.quorum.voters`, which 4.x still reads, so topics survive. Its
metadata stays at the old `metadata.version` until you finalise it with
`/opt/kafka/bin/kafka-features.sh --bootstrap-server <broker> upgrade
--release-version 4.3`; nothing in the estate needs the newer level.

The extractor's client (segmentio/kafka-go) is tested against 4.1, 4.3 and
4.4 brokers in CI (the `kafka-broker` job), because Kafka 4.0 removed the
oldest protocol versions (KIP-896) and a client that still sends one fails
only on the wire.

## Db2 on a source host

A source host with `SOURCE_KIND=db2` runs IBM Db2 Community Edition and the
extract reads it through IBM's CLI driver. Both are IBM's, under IBM's
licence, so the inventory accepts it in so many words, `DB2_LICENSE=accept`
at the top (or on the host's own line); `estate.sh` refuses a db2 source
without it before anything is pushed.

The extractor reaches Db2 through cgo, so the release carries a second build
of it, `artio-extract-db2` (`-tags db2sql`), made when the release is:

    ARTIO_WITH_DB2=1 XOGTA_VERSION=0.1.15 sh release/estate/package-estate.sh ./dist-estate

It is linux/amd64 only and is linked against IBM's driver, whose
`linuxx64_odbc_cli.tar.gz` comes from `ARTIO_DB2_CLIDRIVER_TGZ` or
`~/.artio/db2/` (fetched once if absent from IBM's `ibmdb/db2drivers`
repository at a pinned commit, v12.1.4, and checked against its sha256;
`DB2_CLIDRIVER_URL` with `DB2_CLIDRIVER_SHA256` names another). On a Linux amd64 machine
with a C compiler it builds natively; anywhere else, a Mac included, it builds
in a `linux/amd64` Go container, so Docker must be running. The driver is not
put in the archive; the host installs its own, below. A db2 host refuses a
release built without `ARTIO_WITH_DB2=1`, and says which flag it needs.

On the host the role:

1. installs Docker (`docker.io`) if the host has none, kept out of the firewall
   (`iptables` off, no bridge), and passes a proxy in the install's
   environment on to the daemon;
2. runs `icr.io/db2_community/db2:12.1.6.0` (`DB2_IMAGE`) as
   `xogta-db2.service`, with host networking on port 50000 and its data in
   `/srv/xogta/db2`, so a restarted container finds its instance and
   database. A host with no route to icr.io loads the image from
   `DB2_IMAGE_TAR`, a `docker save` of it. The pull is about 1.6 GB, and the
   first boot creates the instance and the `CARDS` database in a few minutes;
   the role waits for the database to answer;
3. installs IBM's CLI driver in `/opt/xogta/db2/clidriver`, where
   `artio-extract-db2` looks for it, from `DB2_CLIDRIVER_TGZ` (a copy on the
   host), `/opt/xogta/release/linuxx64_odbc_cli.tar.gz`, or IBM's download
   from its `ibmdb/db2drivers` repository at a pinned commit (v12.1.4),
   resumed across tries and refused unless its sha256 matches
   (`DB2_CLIDRIVER_URL` with `DB2_CLIDRIVER_SHA256` names another);
4. writes the DSN, password included, to
   `/etc/xogta/source-secrets/source-dsn` (0400), which the job hands the
   extract as `PARQ_DSN_FILE`, and connects with the extract itself
   (`-list-tables`) before it calls the install done. The DSN says
   `AUTHENTICATION=SERVER`, which on this loopback connection avoids the
   driver's crypto start-up that spins on some AMD processors
   ([native-drivers.md](native-drivers.md)).

`run.sh seed` writes a delimited file of the same rows the other sources
hold and `LOAD`s it into the table `CARDS` (minimally logged and
`NONRECOVERABLE`, so a 100M-row seed does not fill the transaction log). Its
columns are quoted lower case, so the extract's columns, the contract and the
Iceberg table are the same as for every other source. `run.sh job` reads it
with `artio-extract-db2 sql -driver db2 -from-table cards`.

Every source archive carries the EBCDIC generator, so a db2 host is an EBCDIC
source too: `XOGTA_RUN_KIND=ebcdic sh run.sh seed|premint|job ...` runs the
file source there without reinstalling. That is how `estate.inventory.11box`
uses src4.

`DB2_LICENSE`, `DB2_IMAGE`, `DB2_IMAGE_TAR`, `DB2_CLIDRIVER_TGZ`,
`DB2_CLIDRIVER_URL` and `DB2_CLIDRIVER_SHA256` go at the top of the inventory, or after one host's private
address, as Kafka's do.

## Rehearsing in containers

`release/estate/rehearse-lxd.sh` runs the same scripts against LXD containers
on one Linux machine. Run it from a directory holding the scripts and the
release as `dist-estate/` (or point `ESTATE_DIST` at it):

    REHEARSE_BOXES="one:keyring,custody,target,source:CUSTODY_PG_PORT=5442,CUSTODY_PG_STANDBY_PORT=5443" \
      sh rehearse-lxd.sh up && sh rehearse-lxd.sh install    # one box first
    sh rehearse-lxd.sh down
    sh rehearse-lxd.sh up && sh rehearse-lxd.sh install      # then the eight
    sh rehearse-lxd.sh smoke 100000                         # every source, into Iceberg, a sample read back
    sh rehearse-lxd.sh purge                                 # containers, network, profile, proxy

`REHEARSE_BOXES` replaces the eight-box set (`name:roles:extras`, extras
comma-separated). The profile raises the containers' memlock limit, which
artio-keyringd and Vault need. On a machine that also runs Docker, Docker's
`FORWARD` policy drops the bridge's traffic to the internet; the rehearsal
detects that and points the containers at `rehearse-proxy.py`, a forward proxy
on the bridge address that needs no root. `purge` stops it.

## The object store, and who reaches it

On the target's estate address S3 answers, on port 9000, with TLS and the
estate's credentials; they read and write the landing bucket and nothing else.
Its metrics, on 9327, answer the orchestra host. SeaweedFS's own parts (master,
volume server, filer) ask nobody who he is, so they are on the target's loopback,
and there only root and the store's own user reach them: the store's unit loads
that firewall rule before it starts, and does not start without it. It is loaded
again every minute. If something had taken it away while the store ran (`nft
flush ruleset`, say), `estate.sh status` says so and when. Install the target
at once then: what somebody put into the store in that minute works until an
install has looked through it, as below. S3's gRPC
port, 19000, cannot be kept on loopback and answers only a certificate that the
store itself holds.

**On 1.0.0.103 and earlier** those parts were open to every host of the estate and
to every user of the target. Whoever used them could read, change and delete what
is in the store without a credential, and make an S3 administrator who outlives
the upgrade. Hosts outside the estate could not reach them.

To upgrade, pause the loads and run, with this release:

    sh estate.sh init && ONLY=<target host> sh estate.sh push
    ONLY=<target host> sh estate.sh install

Before S3 answers again, the install empties the store's own settings (`/etc` in
its filer), whatever is in them: identities, policies, groups, roles, mounts. Only
the key that encrypts objects at rest, `/etc/s3/sse_kek`, stays, if there is one.
Neither the installer nor its SeaweedFS makes one, so the install says when it kept
one: if nobody of yours put it there, somebody else knows the key.
Policies, lifecycles, ownership controls and CORS rules on buckets go too, every
bucket is set to ignore public ACLs, on itself and on its objects, and the store
gets a new signing key. What the installer did not write is kept, printed by name
and logged in `/var/log/xogta/object-store.log` on the target. Then the store has to
answer that nothing else is left. If it does not, the install fails and the store
stays stopped, after a restart of the host too, until an install goes through.
S3 is away for one to two minutes, once. What is stored stays.

If something was set aside that you put there, put it back as root on the target,
under the path the log gives:

    printf 'fs.mv /set-aside-<time>/iam/identities/<name>.json /etc/iam/identities/<name>.json\n' |
      weed shell -master 127.0.0.1:9333

A bucket's policy is a file under `/srv/target/conf/set-aside/<time>`, for the S3
API. Later installs leave what is there alone.

**If your estate ran with these ports open,** treat what is in the store as
possibly read and possibly changed: load again what you can, from the sources.
If something was set aside that nobody can explain, somebody had access. Either
way renew the S3 credentials, which every source host uses. It is a step of its
own, because a source that misses it is refused until it has had its install:

    sh estate.sh pause
    sh estate.sh renew-store-credentials     # prints the next line, with your hosts
    ONLY="<target> <sources>" sh estate.sh push && ONLY="<target> <sources>" sh estate.sh install
    sh estate.sh resume

Until then a presigned URL that somebody made with the old credentials keeps
working, up to the time it was made for. Neither the upgrade nor the new signing
key ends it; new credentials do.

**Today, without an upgrade,** on the target as root, close the ports:

    cat >>/etc/nftables.conf <<'EOF'
    table inet artio_store {
      chain estate {
        type filter hook input priority -10;
        iif != lo tcp dport { 8080, 8181, 8888, 9101, 9333, 18080, 18888, 19000, 19333 } drop
      }
      chain local {
        type filter hook output priority 0;
        oif lo tcp dport { 8080, 8181, 8888, 9101, 9333, 18080, 18888, 19000, 19333 } meta skuid != { root, seaweed } reject
      }
    }
    EOF
    nft -f /etc/nftables.conf

Nothing restarts, and loads go on. Then look for what is not the installer's:

    a=$(sed -n 's/^THIS_BIND_IP=//p' /etc/xogta/estate.conf)
    printf 'fs.tree /etc\n' | weed shell -master "$a:9333"
    printf 'fs.meta.cat /buckets/landing\n' | weed shell -master "$a:9333" | grep s3-bucket

The first should show `iam` with `sts_signing_key` in it and nothing else; the
second nothing at all. The upgrade takes away whatever else there is.

## After a host restarts

Everything the installer sets up comes back by itself, in whatever order the
network does: a service may listen on the estate address before the tunnel or
the VLAN interface has it. Ask when the host is up:

    sh estate.sh verify

It fails, and says why, when a vault's primary has no synchronous standby or does
not listen on the estate address.

**On 1.0.0.103 and earlier** a vault's Postgres that starts before its tunnel
listens on 127.0.0.1 only and never tries again. No standby can attach, so the
vault does not mint. On the host with the primary, look for the estate address:

    ss -ltn | grep 5432

If only `127.0.0.1:5432` is there, restart that vault's cluster:

    systemctl restart postgresql@17-keyring     # on the keyring host
    systemctl restart postgresql@17-custody     # on the custody host

After a failover the primary is on the standby host, as
`postgresql@17-keyring_standby` or `postgresql@17-custody_standby`. To make it
last, run this release's `estate.sh init` and `push`. They restart nothing.

## When a host upgrades its packages

Ubuntu and Debian can install package upgrades by themselves (`apt-daily-upgrade.timer`, `unattended-upgrades`), and restart
Postgres for it, whenever that is: seconds after an install of the estate too, as they wait until that one is done with the
packages. The keyring then takes nobody new for some seconds, and custody serves nothing for some seconds, lookups and reveals neither. `estate.sh install` and `verify` say on which vault hosts that is so,
and `verify` asks again for up to a minute before it calls a standby missing. Artio does not change it.

Set the hour yourself, and another one for each of the two hosts of a vault, so that they are never upgraded at the same
time. On each, `systemctl edit apt-daily-upgrade.timer`, with an hour of its own:

    [Timer]
    OnCalendar=
    OnCalendar=*-*-* 03:10
    RandomizedDelaySec=0

## After a full disk

Make room, and most of it comes back by itself. On the orchestra host k3s ends
its pods while the disk is full, and starts them again some minutes after there
is room; until then jobs are not started and the Master's API does not answer.
Then ask:

    sh estate.sh status
    sh estate.sh verify

`status` may count pods that k3s ended; the next `install` of that host clears
them. A `push` or `install` that was under way is run again, from the start.
Before you restart a custody host, see that its Vault has written its key ring
again. It does so every ten minutes, keeps the last whole file when it cannot,
and says `failed to persist keyring` in its journal:

    journalctl -u vault --since "1 hour ago" | grep -i keyring
    stat -c %y /var/lib/vault/core/_keyring     # after the disk had room again

## Failing a vault over

A vault's database is a pair: a primary, and a standby that confirms every new person or
card. When the primary is lost, one command moves the vault onto its standby:

    sh estate.sh promote custody      # or keyring
    sh estate.sh replication custody  # pg_stat_replication on the primary

It shows that the standby can take over, stops the vault's services and the old primary,
asks that one again whether it has anything more, promotes the standby, makes the old
primary its synchronous standby, points the services at the new primary, and waits for them
to be ready. If the promotion fails, the old primary and the services run again. The vault takes
nobody new until the new standby is synchronous. The same command fails back.

The two services that hold a key, `artio-keyringd` and custody's `vaultsvc`, are held and not
stopped: frozen, so nothing writes while the database changes hands. They then read their DSN
file again and go on with the keys they opened at start. A failover asks nothing for a key, so it
works while the KMS that keeps them, or custody's own Vault, is down. One that is still starting
has no key yet; it is stopped, and started on the new primary. A vault installed by v1.10.7 or
earlier cannot follow its database: there every service is stopped and started, until an install
of this release.

**`verify` says whose vault it is, and what to run.** `install`, `promote`, `rejoin` and
`verify` read it from both sides' files, up or down, and from no note of an earlier run. So
one that was cut short needs nothing special:

    sh estate.sh rejoin custody

puts a pair in order whatever broke it: it starts what is stopped, copies a standby again
that does not follow, finishes a promote, and makes a primary that came back after its
standby was promoted a standby. What each command does in every state is in
`release/estate/test/pair-states.txt`, which is also what the test runs.

**No row is given up by itself.** If each side has commits that the other lacks, or that
cannot be told, every command stops before it changes anything and says what each has: how
many commits, from when to when, how many rows in which table. You decide which is the
vault's, and set the other's directory aside as the message says. The last of its lines, `pg_dropcluster`, then says
"corrupted cluster: data directory does not exist". That is harmless: the line before has just moved that directory away.
Both sides can have commits of their own when the primary's host loses power in the middle of a load: it can have commits that it never
sent. Nobody was told that those were done, unless the synchronous setting had been taken away or
that host came back from an older image.

**Fencing fails closed.** After stopping the services and the old primary, `promote` checks
that the services are inactive and the cluster is down: no live postmaster, no postgres
process left in its data directory, nothing answering on its port. Nothing is promoted
until that check passes.

**An unreachable old primary is refused.** A host that does not answer SSH may still be
accepting writes, and promoting beside it would leave two primaries. `promote` changes
nothing, and says of when the standby's last row is. Fence the host by other means — power
it off, or cut it from the network — and then state which:

    sh estate.sh promote custody --old-primary-is-down=powered-off   # or =isolated

The statement, the time and the operator's user name are appended to
`estate-state/fence-audit.log` before anything changes. The vault then has no standby and
takes nobody new until the host is back and `rejoin` has run. **Do not restart custody's services or their host in that time:** its tokenize service does not start without a
standby in sync, and custody then serves nothing, lookups and reveals neither, until there is one. The services and custody's
HashiCorp Vault live on the vault host, so while that one is down the vault does not
answer at all ("Losing a vault host", below).

The standby is cut off from that primary first, also if this then ends in a refusal: `rejoin` connects
them again. Of its log only the end is read, when each piece of it is there and the end shows that nothing is
missing; the rest is in its database. So it takes no longer after a big load than on a quiet day. **If that server
restarts before the promotion is through, nothing is promoted by what was read before:** run it again, and all of
its log is read. A database that then lacks rows is not used, and `verify` says so. Bring the lost host up: `rejoin` makes the
database again from it, when it is shown to have all that the other had. One that came back from an older image is not,
and a person decides, as above. If the host is lost for good, save what the database still has, with the
command that `verify` prints. Then restore your backup, or go on with that database as it is, without the rows it lacks:

    sh estate.sh promote keyring --with-rows-missing=keyring_standby

With the other host still down it takes `--old-primary-is-down=` as well. It is written to `fence-audit.log`.
When a run of it is cut, run the same command again.
**Rows that are missing can be erasures.** Make those again that came after that database's last row, which `verify` names.
**They can be people with their keys too.** Such a person gets a new key with the next value of theirs, and what was encrypted under
the old one stays unreadable. So keep the lost host's disk: if it can be read again, so can they.

The new primary writes all of its rows to its disk before it serves. **If it cannot, `promote` stops and says not to restart that
database.** Do not: it could come up without some of its rows, and it is the only copy. Free its disk, run
`CHECKPOINT` in it as the message says, and then `estate.sh verify`.

**`--to=<cluster>`** says which side becomes the primary when nothing else does: two
standbys, or two primaries that both have everything. It is refused for a side that lacks something.

### Copies that are left

Where a side is copied again, its old data directory is set aside as
`<cluster>.stale-<time>`; budget the disk for both. It can hold the wrapped key of a person
erased since, beside the KEKs that open it, or a card under a DEK given up since. So it is
removed as soon as the vault has shown that it works and the copy that it holds nothing the
vault lacks: it was shut down cleanly, its log is the vault's, and it committed nothing after
that. If any of that cannot be shown it stays, and `verify` and `status` list it. **An erasure
is not complete while such a copy exists.** A host that did not say what it has is named too.

**When `discard-copies` says of one that it has, or may have, rows that the vault lacks, keep it** until somebody has looked at them: it can be
the only place where they are.

    sh estate.sh discard-copies keyring                    # those that hold nothing
    sh estate.sh discard-copies keyring <directory>        # this one, whatever it holds

After an ordinary promote, `rejoin` or install there is none. After a crash there usually
is one, as its log does not end cleanly. Releases before 1.0.0.104 never removed any:
they are listed too, and go only with this command. Each removal is written to `fence-audit.log`
first. Deleting a file does not prove that an SSD has erased its blocks; an encrypted disk whose
key is destroyed does.

### A vault host brought back from an older image

Its database has less than its standby, and it may take rows of its own at once. **Stop the
vault's services on it as soon as it is up**, as root; they start with the host:

    systemctl stop xogta-artio-keyringd                                             # keyring
    systemctl stop xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc          # custody

**While they run on the older database, whoever was erased since the image was made can be read
again**: it still has their key, and nothing on that host knows of the erasure. The same holds
for a database, a backup or a disk image that is put back in any other way.

The standby does not connect to it: before every connection a unit on the standby's host,
`xogta-standby-gate@<cluster>`, asks the primary for its position and for the end of the log
that both have, and lets the standby in only when that primary has all that it has. So its log
stays whole. Whether it is whole, `verify` reads from the standby's own last checkpoint on, up to where it
stands, and looks for its last commit there. A standby that is stopped cannot be asked for that
commit: it is judged by its log alone. Run `verify`, and what it prints. `promote` starts what you stopped, with the
services on the database that has everything:

- The host has committed nothing since: `promote` makes the standby the primary, and the
  older one a copy of it.
- It has commits of its own: a person decides, as above. That is usual when the host has
  been up for a minute, as Postgres's own maintenance commits too; the message says when none of them
  wrote a row of the vault.

An estate gets the gate with its next `install`, and `verify` names a standby without one.
**Until each standby has it, stop the standby before the host boots.** On the standby's host, as
root:

    systemctl stop postgresql@17-keyring_standby       # custody: postgresql@17-custody_standby

If you cannot, take the host off the estate's network, but not off the one you reach it by. Stop
the services there, as above, and its Postgres, and only then give the network back: `promote`
needs it to copy the database, and changes nothing while the two hosts do not reach each other.

    pg_ctlcluster --skip-systemctl-redirect 17 keyring stop -m immediate            # or custody

Without either, the older primary writes over the standby's log within half a minute. `verify`
then says "URGENT": the standby still answers with all its rows, and only as long as it runs.
Do not stop or restart it, nor its host. The message has the commands to stop the vault's
services and to save its rows to a file. Do that first, and ask for help before anything else.

The gate is closed after a boot, and whenever the primary cannot be asked. A connection that is up
is left alone. `verify` names what keeps it closed: the primary does not answer, is behind, has another
history, or refuses the password or the certificate. It opens by itself once that is put right,
and `rejoin` gives the standby the password there is now. The password itself lies in `/run`
for the moment in which Postgres connects, for the postgres user alone.

An install over a failed-over estate leaves the database where it is. The
promoted cluster stays the primary, and is never dropped for a base backup.

### Losing a vault host

The database went on at the standby. The host needs its keys, and the word where
that database is; a plain install would make a new and empty vault and clone the
standby from it. So `install` refuses on a vault host that holds nothing while its
standby has a database, promoted or not, or while `estate-state` has a copy of its
vault. Until the host is back, leave the standby host as it is.

A replaced host has a new ssh host key, so `push` stops with "Host key verification failed". Take the old key away with
`ssh-keygen -R <address>`, and compare the new one with what the host itself shows, at its console, before you accept it.

    sh estate.sh promote keyring --old-primary-is-down=powered-off
    # a new host, at the old one's address
    ONLY=kr sh estate.sh push
    sh estate.sh restore keyring        # from estate-state/kr/copy-keyring
    ONLY=kr sh estate.sh install        # on the promoted database, as its standby
    sh estate.sh promote keyring        # when convenient, back to this host

The same with `custody` and its host. `restore` refuses a host that has a vault
already, and one whose standby was not promoted. With keys in files it says which
to put back from your own backup before the install: the KEKs into
`/etc/xogta/keyring/`, with `KEK_VERSION=<number>` on that host's line in the inventory (1 if the KEK was
never rotated), or custody's `/var/lib/vault`. Custody's shard files are not
restored; the tokenize service reads the index again from the database at its first
start.

An install by v1.10.7 or earlier did replace such a database. What it replaced is still
on that host, beside the new one, as
`/srv/pg/postgresql/<version>/<vault>_standby.stale-<time>`. `discard-copies` says what it
may hold. Do not name it for removal before you know that you need nothing of it.

### Rotating the keyring's KEK on an estate

A rotation gives the KEK a new number, and `-kek-version` in `xogta-artio-keyringd` names it. Change
it with `systemctl edit --full xogta-artio-keyringd` at the step of the rotation that says so. An
install keeps what the unit says. Releases before 1.0.0.104 wrote 1 there: see "A vault whose keys
were rotated on 1.0.0.103", below. For a host that lost its
unit and not its KEK, give the number as `KEK_VERSION=<number>` on that host's line in the inventory.

The **restricted** KEK, which the copies retained past an erasure are under, rotates by itself, with `-kind restricted`
and an authorization of its own. In that one, `"Vault"` is `"/restricted"`.

A wrapped key that is damaged is left behind by `rotate`: nothing opens it any more. From then on the vault has rows
under a KEK that it cannot check, and `key-custody` and `backup-keys` refuse. Their advice, "start it again when the database is less
busy", does not help there: they go through once those people are erased.

### A vault whose keys were rotated on 1.0.0.103

An `install` by 1.0.0.103 or earlier writes the number of the first key again. Upgrade such a vault to
this release before anything else is installed on it. **See first which case it is.** On the
keyring's host, as root, in one shell:

<!-- steps: rotated-on-103 -->

    grep -o -- '-kek-version [0-9]*' /etc/systemd/system/xogta-artio-keyringd.service
    keyring_sql() { d=$(sed -nE '1{$s#^postgres(ql)?://keyvault_app:([A-Za-z0-9_.~-]+)@([A-Za-z0-9][A-Za-z0-9.-]*):([0-9]+)/keyring([?].*)?$#\2 \3 \4#p;}' /etc/xogta/keyring/dsn)
      [ -n "$d" ] || { echo "the DSN is not as Artio wrote it: estate.sh rejoin keyring" >&2; return 1; }; at=${d#* }
      PGPASSWORD=${d%% *} PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem psql -X -h "${at% *}" -p "${at#* }" -U keyvault_app -d keyring "$@"; }
    keyring_sql -c 'SELECT dek_version, count(*) FROM subject WHERE dek_ct IS NOT NULL GROUP BY 1 ORDER BY 1'
    ls /etc/xogta/keyring

**A. The unit names the highest number in that list.** Nothing is wrong, whether `kek-prior` is there
or not. An install of 1.0.0.103 stops with "two KEKs claim version 1" and changes nothing. This
release goes through and keeps the number.

**B. The unit names 1 and the list goes up to 2.** An install wrote that. The keyring runs and is never
ready, people from before the install cannot be read, and people taken in since are recorded
under 1 and sealed with KEK 2. Nobody is lost. This release stops and changes nothing. With
KEK 2 in `/etc/xogta/keyring/kek`, as root on that host:

1. The right number, and KEK 2 also as the one of number 1:

        U=/etc/systemd/system/xogta-artio-keyringd.service; K=/etc/xogta/keyring
        sed -i 's/-kek-version 1 /-kek-version 2 /' $U; systemctl daemon-reload
        printf '1:%s\n' "$(cat $K/kek)" | install -o keyvault -g keyvault -m 0400 /dev/stdin $K/kek-prior
        printf "ARTIO_KEYRING_KEK_PRIOR_FILE='%s'\n" $K/kek-prior >>/etc/xogta/keyring.env
        systemctl restart xogta-artio-keyringd

   Must be seen: somebody from before the install opens, and somebody taken in since.
2. Everybody under number 2, with an approved rotation as for any other:

        set -a; . /etc/xogta/keyring-operator.env; set +a
        artio-keyring rotate -from 1 -authorization approved.json

   Must be seen: the list from above has 2 alone, and `/ready` answers 200.
3. **Do not leave `kek-prior` like that**: number 1 is KEK 2 only for this repair.

        mv $K/kek-prior /root/; sed -i '/^ARTIO_KEYRING_KEK_PRIOR_FILE=/d' /etc/xogta/keyring.env
        systemctl restart xogta-artio-keyringd

   Must be seen: both of step 1 still open. Then remove `/root/kek-prior`.
4. **Copies under a retention class.** `rotate` does not move them, and number 1 of the restricted KEK
   means two keys by now: the original one, for copies from before the rotation, and KEK 2 for those
   made since the install. In the database, with the time at which that install wrote the unit:

<!-- steps: rotated-on-103-copies -->

        keyring_sql <<'SQL'
        UPDATE retained_copy SET dek_version = 2 WHERE dek_version = 1 AND created_at >= '<time of that install>';
        SQL

   and the ORIGINAL restricted KEK, from your backup, as the one of number 1. Put it on the host as a
   file, `/root/kek-restricted.original`, and not on a command line, which others can read:

        printf '1:%s\n' "$(cat /root/kek-restricted.original)" | install -o keyvault -g keyvault -m 0400 /dev/stdin $K/kek-restricted-prior; rm /root/kek-restricted.original
        printf "ARTIO_KEYRING_KEK_RESTRICTED_PRIOR_FILE='%s'\n" $K/kek-restricted-prior >>/etc/xogta/keyring.env
        systemctl restart xogta-artio-keyringd

   The time is a poor witness: a copy that was made again for somebody keeps the time of the first.
   **So the proof is that each copy opens**; open every one. If the original restricted KEK was
   destroyed, the copies from before the rotation are lost, and were before the install. Loading
   somebody again makes a new copy and starts its retention time again: that is no repair.

Then install this release.

**C. Custody, with more than one version of the DEK in its Vault.** An install of 1.0.0.103 names none
in the unit of `xogta-tok-vaultsvc`. The service then loads the newest alone: everything says ready,
new cards are taken, and no card from before opens. Nothing is lost. An install of this release names
every version there is. To put it right before that, with your versions in place of 1 and 2:

    sed -i 's/ -require-secret-files$/ -require-secret-files -dek-versions 1,2/' /etc/systemd/system/xogta-tok-vaultsvc.service
    systemctl daemon-reload; systemctl restart xogta-tok-vaultsvc

Must be seen: a card from before the install opens.

### Rotating custody's keys on an estate

The steps are in artio-custody's README, "Rotation". On an estate, three things come with them:

- **The units name the versions in use**, from the first install on: `-key-version` of
  `xogta-tok-hmacsvc`, `-dek-versions` of `xogta-tok-vaultsvc` when there is more than one. Change them at
  the step that says so, with `systemctl edit --full <unit>`, and restart that service. An
  install keeps what they say. `-key-version` stays at the old version until `rotate swap`,
  and is the new one after it.
- **Run `sync` on the custody host after a new `k_index` or DEK is written to Vault**, and
  before anything is built or sealed under it. Vault's file storage does not sync what it
  writes, and a power cut could take a key that cards already need.
- **The DEK cannot be rotated on an estate that keeps its keys in HashiCorp Vault.** That takes a
  second version of the DEK in Vault. The installer's login there may make a key where there is
  none and never a second version, so that nothing it does can replace one, and the root token
  is revoked. An install that finds more than one version, made another way, names all of them,
  and the cards under each open.
- An install that finds several versions of `k_index` and no `-key-version` in the unit takes
  the one hmacsvc has logged at each start. If it logged two, the install stops:
  give the right one as `K_INDEX_VERSION=<number>` on that host's line in the inventory.

## Keys in a KMS

By default the keyring's KEKs are hex files on its host, and custody's `k_index` and DEK
are secrets in the HashiCorp Vault on its own. Either vault can keep its keys in a KMS
instead, and later move from that KMS to another with the approval of whoever answers for
the one it leaves. What that protects, and what it does not, is in artio-keyring's
[ADR 0003](https://github.com/xogtatech/artio-keyring/blob/main/docs/adr/0003-keks-are-wrapped-by-a-kms.md)
and [ADR 0004](https://github.com/xogtatech/artio-keyring/blob/main/docs/adr/0004-a-vault-moves-between-kmss-with-approval.md),
and in artio-custody's
[ADR 0001](https://github.com/xogtatech/artio-custody/blob/main/docs/adr/0001-keys-wrapped-by-a-kms.md).

| `KMS=` | |
|---|---|
| `vault-transit` | HashiCorp Vault Transit |
| `ranger-kms` | Ranger KMS |
| `aws-kms`, `gcp-kms`, `azure-keyvault` | AWS KMS, Google Cloud KMS, Azure Key Vault and Managed HSM. Tested against simulated servers and not yet against the real services |

The vault host then has a **key set**: its keys as ciphertext, which one KMS opens, and
the vault's login to that KMS. After a move from one KMS to another it has two, of the KMS in
use and of the previous one, with the same keys. An estate is installed on files and
then moved, one vault at a time, whether it is new or holds data. No row and no token
changes. `install` never moves a vault.

### What a KMS needs

**In the KMS**, make four keys for the vaults and one for the approver, and these logins. No
login gets more than its line.

| Login | May | Who has it |
|---|---|---|
| `keyring` | open with both keyring keys | the keyring host |
| `custody-hmac` | open with the index key | the custody host |
| `custody-vault` | open with the DEK's key | the custody host |
| `custodian` | wrap with all four | you, in `KMS_DIR`. It is lent to a vault host's memory for one command |
| the approver's | wrap and open with the approver's key | the approver alone, on a machine of their own |

A secret id must not be single-use: a service logs in at every start. In Ranger KMS, to
open is `Decrypt EEK`, and to wrap takes `Generate EEK` **and** `Decrypt EEK`, because
generating returns only the encrypted key. So there the custodian can open what they wrap
as well; in Vault Transit they cannot.

**On the machine you run `estate.sh` from**, `KMS_DIR` (`./estate-kms` unless the inventory
says another) has a directory for each KMS, under a name you give it:

    estate-kms/vault-a/kms.conf           which KMS it is, and its keys
    estate-kms/vault-a/approver.pub       from its approver, below
    estate-kms/vault-a/keyring/           a login: kms.env and the files it names
    estate-kms/vault-a/custody-hmac/
    estate-kms/vault-a/custody-vault/
    estate-kms/vault-a/custodian/

    # kms.conf
    KMS=vault-transit
    KEY_OPERATIONAL=transit/keyring-operational
    KEY_RESTRICTED=transit/keyring-restricted
    KEY_K_INDEX=transit/custody-index
    KEY_DEK=transit/custody-dek

    # keyring/kms.env; @file is a file beside it
    VAULT_ADDR=https://vault.bank.example:8200
    VAULT_CACERT=@ca.pem
    VAULT_ROLE_ID=6f2c...
    VAULT_SECRET_ID_FILE=@secret-id

`release/estate/kms-examples/` has a `kms.conf` and a `kms.env` for each KMS above. The
variables of the clouds are in artio-keyring's
[cloud-kms.md](https://github.com/xogtatech/artio-keyring/blob/main/docs/cloud-kms.md).

**Keep `KMS_DIR` and `estate-state` apart, in different backups too.** `estate-state` has a
copy of each key set, and `KMS_DIR` the logins that open it: together they open the keys.
To bring a lost vault host back you need both.

**The approver** has `tok-keys`, from `xogta-approver-<version>-<os>-<arch>.tar.gz` of the
release, on their own machine, for macOS or Linux. It makes the key they sign with, which
their KMS keeps, and prints what goes into `approver.pub`:

<!-- steps: approver-new -->

    tok-keys set approver-new -kms vault-transit -kms-key transit/approver \
      -identity ./login -approver-key ./approver.key >approver.pub

It also prints a fingerprint. Read it to each other by telephone: it is what the vault
trusts from then on. One approver for each KMS signs for both vaults, each move by itself.

On Linux the program locks its memory, so that the key reaches no swap, and stops with
"refusing to hold key material: ... mlockall" when the limit for that is low, as it is for an
ordinary user. This raises it for the shell it is typed in, and needs `sudo` once:

    sudo prlimit --memlock=unlimited --pid $$

### From files into a KMS

Install this release first. Then, for each vault:

<!-- steps: move -->

    sh estate.sh key-custody keyring move vault-a
    sh estate.sh key-custody keyring check
    sh estate.sh key-custody keyring forget
    sh estate.sh key-custody custody move vault-a
    sh estate.sh key-custody custody check
    sh estate.sh key-custody custody forget

- `move` wraps the keys on the vault host, opens every one again with the vault's own login,
  compares it with the one it came from, and only then restarts the vault on them. So a KMS
  that refuses the vault costs no outage. A vault that does not come up goes back to its
  files, and says so. A move that did not finish leaves nothing and is run again as it is.
  A version of custody's keys that is soft-deleted in its Vault is still a key: `move`
  stops until you undelete or destroy it.
- `check` is clean when both services have opened stored rows with every key they hold rows
  for, every key opens now, and the standby has the same vault id and the same rows. Until
  it is, keep the files.
- **`forget` does not make old copies of the KEKs harmless.** The KMS wrapped the same KEKs. Whoever has a copy from before opens
  the vault's rows and every dump of them, until the KEKs are rotated and 30 more dumps have come ("The keyring's day").
- `forget` destroys the hex files, or every version of both keys in custody's Vault, where
  their empty entries stay. One that was cut short is run again as it is. A clean `check` is not enough for it: at that moment the vault host opens every key
  and compares it with the one it is about to destroy. One that is missing, extra or different
  stops it, and so does a card under a DEK that is not among them, which takes reading
  every row: minutes on a large vault. And so does a copy in `estate-state` that is not of
  the same key set. It cannot reach backups, snapshots and images of the host: those still
  hold the keys. Destroy them, or rotate. No approver is ever asked for a copy like that,
  so a second KMS is refused until `forget` has run.
- **A vault that lacks a KEK its rows need** can be moved, with a loud warning. `forget` is
  refused: if that KEK is found, in a safe or an old backup, it can be added to the hex files as
  a prior one, and not to a key set. `check` and `verify` fail on it, on hex files as well, and
  name the kind, the version and how many rows. It is what is left when both old KEKs were
  destroyed after a rotation, as earlier releases said "can be retired" without looking at the
  copies retained past an erasure. Do not purge those copies to get past it.
- `back`, before `forget`, returns to the files.

Then say in the inventory where the vaults are meant to be, `KMS=vault-a`. It moves nothing:
`status` tells you when a vault is somewhere else.

**Do not install an earlier release over a vault whose keys are in a KMS.** It knows nothing of
key sets. After `forget`, 1.0.0.103's install makes no key: the keyring's stops, with the vault
running on, and custody's leaves custody down, without a wrong token. Install this release
again and the vault comes back. Its `promote` and `rejoin` stop and start the services where
this release's hold them, so they need the KMS. And with `XOGTA_VAULT_RESET=yes` it deletes custody's
Vault without looking at the database: never set that on a vault that holds cards.

A vault's units name the directory of the version they were installed with,
`/opt/xogta/<vault>/versions/<version>`, and no longer `current`. So to go back to another
release, install it; changing the link `current` moves no service. For the keyring look at its notes first ("The keyring's day").

### From one KMS to another

The new KMS needs what is above, and an approver of its own. The approver of the KMS **in
use** has to agree. First the request; `estate.sh` says where it put it:

<!-- steps: request -->

    sh estate.sh key-custody keyring request vault-b
    sh estate.sh key-custody custody request vault-b

Bring both to the approver. On their machine they read what they sign, answer yes, and
give you what it prints. It says which vault, from where, to where, and who approves there:

<!-- steps: approve-switch -->

    tok-keys set approve -kms vault-transit -kms-key transit/approver \
      -identity ./login -approver-key ./approver.key \
      -request request-keyring-switch >approval-keyring
    tok-keys set approve -kms vault-transit -kms-key transit/approver \
      -identity ./login -approver-key ./approver.key \
      -request request-custody-switch >approval-custody

An approval is good for a day, for that vault with the keys it has, and for one move:

<!-- steps: switch -->

    sh estate.sh key-custody keyring switch vault-b approval-keyring
    sh estate.sh key-custody keyring check
    sh estate.sh key-custody custody switch vault-b approval-custody
    sh estate.sh key-custody custody check

`switch` restarts the vault, once every key has been opened through the new KMS and
compared. It refuses while the vault's database pair is not in order. A vault that does not
come up goes back to the KMS it was on.

**How long new people or cards wait** is the time that the restart takes, and nothing else: the
keys are wrapped and opened through the new KMS before it, while the vault serves. The restart
opens the keys again, so a slow KMS makes it longer, and so does a large vault, which reads its
index: on a vault of many millions of rows, measure it on a copy first, and `forget` and
`reseal` too, which read every row. `move`, `switch` and `back` say before they begin how long
the last restart took on that host. A caller that is refused meanwhile tries again. If the vault has to go back, that is a
second restart, after a wait for the first.

The vault now has both key sets. **Keep the previous KMS running and the vault's logins to
it valid** until you are sure of the new one: it is the way back, and without it no key can be
rotated. `verify` opens the keys through both and warns loudly when the previous one does
not. When you no longer need it, its approver, the one who signed the move, gives it up:

<!-- steps: request-retire -->

    sh estate.sh key-custody keyring request-retire
    sh estate.sh key-custody custody request-retire

<!-- steps: approve-retire -->

    tok-keys set approve -kms vault-transit -kms-key transit/approver \
      -identity ./login -approver-key ./approver.key \
      -request request-keyring-retire >approval-keyring
    tok-keys set approve -kms vault-transit -kms-key transit/approver \
      -identity ./login -approver-key ./approver.key \
      -request request-custody-retire >approval-custody

<!-- steps: retire -->

    sh estate.sh key-custody keyring retire approval-keyring
    sh estate.sh key-custody custody retire approval-custody

Then revoke the vault's logins there. A key set of before the move still opens through that
KMS, in every backup, for as long as its keys exist.

### The KMS is down, lost, or held to ransom

Nothing that runs is affected, `promote` and `rejoin` included: a running vault has its keys
in memory. A vault host that restarts then waits, and comes up by itself when the KMS is
back. **So do not restart a vault host, nor its services, while the KMS does not answer.**

If the KMS will not come back, or you no longer trust it, and the previous one is still
there, go back. It asks nothing of the KMS it leaves, and nobody's approval:

<!-- steps: ransomware -->

    sh estate.sh key-custody keyring back
    sh estate.sh key-custody keyring check
    sh estate.sh key-custody custody back
    sh estate.sh key-custody custody check

If somebody else could use the KMS that you left, and may have had a key set as well, from a
vault host, a backup or `estate-state`, they could open the keys. Rotate them then (below).

Without a previous KMS the way back is the KMS's own backup. **When its keys are lost for good,
so is the vault.** Protect them from deletion, and back the KMS up as you would the vault.

### A vault host lost, with its keys in a KMS

"Losing a vault host", above, with `KMS_DIR` at hand. `restore` puts the copy and the logins
on the new host, opens every key there, and changes nothing when one does not open:

<!-- steps: lost-host -->

    sh estate.sh promote keyring --old-primary-is-down=powered-off
    ONLY=kr sh estate.sh push
    sh estate.sh restore keyring
    ONLY=kr sh estate.sh install
    sh estate.sh promote keyring

When the KMS in use is gone as well, the previous one opens the same keys. The vault then
comes back on that one:

<!-- steps: lost-host-previous -->

    sh estate.sh promote custody --old-primary-is-down=powered-off
    ONLY=cu sh estate.sh push
    sh estate.sh restore custody --through=previous
    ONLY=cu sh estate.sh install
    sh estate.sh promote custody

### Logins, rotation, and what is watched

    sh estate.sh key-custody keyring identity vault-a    # renewed logins, from KMS_DIR
    sh estate.sh key-custody keyring add operational     # a new KEK, for new people
    sh estate.sh key-custody keyring add restricted      # and for the copies kept past an erasure
    sh estate.sh key-custody custody add dek             # a new DEK, for new cards
    sh estate.sh key-custody custody reseal              # the cards there are, under it as well
    sh estate.sh key-custody custody remove dek.1        # one that no card needs any more
    sh estate.sh key-custody keyring rewrap              # after the KMS's own key was rotated

- `identity` takes a login once it opens every key, for the KMS in use or the previous one.
  The vault uses it at its next start, so leave the old one valid until then.
- `add` makes a key in both key sets, takes the copy, and only then restarts the vault, so no row
  is ever under a key that is in one place. While a previous KMS that is not retired does not
  answer, it refuses and says so. For `k_index` go on with the steps in artio-custody's
  README, "Rotation": `estate.sh key-custody custody rotate <phase> <flags>` runs each phase
  with the key set.
- The rows there are move with artio-keyring's own `rotate -kind operational|restricted`, each
  with its own approval. It says what is still under the other one: keep that KEK until nothing is.
- `remove` asks the database, and refuses while a row needs the key. A backup or an older copy
  can still need it.
- Only `remove` and `rotate` can mark a version of custody's keys as retired in its database. They
  use a login that exists there while they run. For that the database has to be on the custody
  host: run `promote` first after a failover.

**A change leaves the key set from before it** on the vault's host until the one in use is shown to open and to have the same keys. Then it goes, and
with it the login to its KMS. When that KMS does not answer, or a key differs, the earlier set stays, and `verify`, `status` and each install say so, with its
directory and its KMS. Nothing has to be done at once: the vault does not use it.

    sh estate.sh key-custody keyring tidy                                        # try again, and see why
    sh estate.sh key-custody keyring tidy --kms-lost=set-0123456789abcdef        # its KMS is lost for good, by your word

The second is for a KMS that will never answer again. It takes the one set that you name, never the one in use, and writes your name into the log.

One command of a vault runs at a time, whoever starts it. An install does not begin while one is
at work, nor does one while an install works on that vault's host; do not start one during the
rest of an install either. A connection
that breaks does not end the command on the vault host: `estate.sh` then says that it is not
known how it ended, and the next command is refused, with who holds the vault and since when.
When it has ended, `estate.sh key-custody <vault> clear` takes away what it left. It refuses
while one is running. Then look at `status`, and run `check`, which takes a copy.

If a command hangs for good, end it on the vault's host as root, and then `clear`:

    pgrep -af key-custody.sh                             # what it is, and since when: ps -p <pid> -o lstart
    pkill -f '/keyring/current/role/key-custody.sh'      # or /custody/
    grep -ls KEY_CUSTODY_LOCK= /proc/[0-9]*/environ      # what it started and is still there: kill <pid>

Each of them can be cut: the vault is on the key set it had or on the new one, `status` says
which, and a `forget` that was cut is run again.

Every command that changes something writes a line before it and one of how it ended into
`estate-state/fence-audit.log`: the vault, the KMSs and the approver. When one fails, the host is
asked which KMS the vault is on, as a check at the end can fail after the move is done. The approver's KMS
has the signing in its own log.

`status` says which KMS each vault is on and which was the previous one, when each last
opened the keys, and when the CA it is verified with ends. It asks no KMS. `verify` does, and
fails when the one in use does not open the keys, when the file that puts a vault on its key
set is gone, and when a command that was cut short left a login on the host. It goes to the KMSs at most once an hour,
however often you run it, so it neither locks a login out nor fills the KMS's log; `check`
asks now.

## Reading data back: reveal

The extract protects on the way in; a job that needs clear values back (a
chargeback reconciliation, a regulator's extract) asks the vaults that
protected them. The design is
[ADR 0004, "the reverse path"](adr/0004-the-reverse-path.md): the job presents
a short-lived workload identity token, names a purpose, a column and a class,
and each vault answers only what a grant in its reveal policy allows. Custody's
gateway detokenises card numbers (`POST /v1/reveal/detokenize`), Keyring opens
values sealed under a subject's key (`POST /v1/reveal/decrypt`), and each writes
one `"msg":"reveal"` audit line per request, allowed or refused, without values.

**What `init` sets up** (in `estate-state/reveal/`):

| | |
|---|---|
| `issuer.key` | the workload identity issuer's RSA signing key. With Orchestra in the estate it is pushed to the orchestra host only, where it becomes the Secret `artio-orchestra-identity-issuer` in Orchestra's namespace, and each run's token is signed by Orchestra's issuer (`artio_orchestra_identity.oidc_issuer`, from the master image) in a short-lived pod that mounts it: the key never leaves the cluster. Without Orchestra, `estate.sh` signs the token itself. |
| `jwks.json` | the issuer's public key, which both vaults trust |
| `policy-custody.json`, `policy-keyring.json` | one grant each, for `REVEAL_PRINCIPAL` (default `estate/reveal`): purposes `REVEAL_PURPOSES` (default `reconciliation`), every column of class `pci` (Custody, CDE-attested) or `pii` (Keyring), `REVEAL_MAX_ROWS` values per 24 h, `REVEAL_MAX_PER_REQUEST` (65,536) in one request, `REVEAL_RATE` values a second, expiring `REVEAL_DAYS` (14) after `init`, approved by the two names in `REVEAL_APPROVERS`. An estate with grants of its own sets `REVEAL_POLICY_CUSTODY=<file>` and `REVEAL_POLICY_KEYRING=<file>` in the inventory, naming `jwks.json` as their issuer's `jwks_file`. |

Both vaults take the audience `REVEAL_AUDIENCE` (default `artio-reveal`): a run
presents one token to both, and Orchestra's issuer signs one audience per
token. The custody role adds `-reveal-policy` and `-reveal-audience` to the
gateway, and `-reveal-upstream-batch` and `-reveal-upstream-concurrency` from
`/etc/xogta/custody-reveal.env` (`REVEAL_UPSTREAM_BATCH`, default 4,096, an
engine's whole request in one fetch, and `REVEAL_UPSTREAM_CONCURRENCY`, default
4); vaultsvc allows the gateway fetches of up to `REVEAL_FETCH_MAX` (default
4,096) tokens, and keeps the reveal grant counters the gateway charges
(`vault:reveal-state`: the gateway holds no database). The keyring role adds
`-reveal-policy` and `-reveal-audience` to artio-keyringd. The gateway,
vaultsvc and artio-keyringd run with `LogRateLimitIntervalSec=0`: their audit
lines are a record, and journald's default limit (10,000 lines in 30 seconds a
service) would drop some under a bulk reveal. `REVEAL=off` in the inventory
leaves the reveal routes off everywhere.

**Running a reveal job.** From the operator's machine:

    sh estate.sh reveal tgt bench.smoke_src1 recon-1 both

reads a bounded sample of the Iceberg table `bench.smoke_src1` (what the smoke
run committed for `src1`) on `tgt` with artio-etl's Go engine and the `reveal` column property
(artio-etl `docs/REVEAL.md`): `card_number` detokenised by Custody, `txt_01`
opened by Keyring under its holder's key. The last word is `card` or `subject`
for one vault alone, or `none` for the control: the same read and the same
Parquet write with nothing revealed. The job runs on a target host against its
catalog, or on a source host against a copy of it taken at the start.

The sample is the table's first `REVEAL_ROWS` rows (default 1,000; the
pipeline block's `limit`). A clear reveal stays small and bulk leaves sealed:
each vault reveals at most a grant's `bulk_above` values in the clear per
window, across runs (default 10,000 per 24 h), and refuses the rest `bulk`, so
a whole bench table (a 1M-row smoke run holds 400,000 cards) read back in the
clear is refused by design. 1,000 leaves room for several reveals in one
window. An estate whose own grants raise `bulk_above` can raise `REVEAL_ROWS`
with it. The job:

1. has the issuer sign a token for `REVEAL_PRINCIPAL` (Orchestra's issuer in a
   pod of its own, or this machine) and puts it in the host's `/run/xogta/reveal/token`,
   renewed every `REVEAL_TOKEN_REFRESH` seconds (1,200) for a long run;
2. samples, every second, the CPU of the gateway, vaultsvc, artio-keyringd and
   Postgres on the vault hosts;
3. runs `role/reveal.sh` on the host: artio-etl with `ARTIO_VAULT_URI`,
   `ARTIO_KEYRING_URI`, the token file and the host's estate certificate for
   mutual TLS. `ARTIO_REVEAL_BATCH` and `ARTIO_REVEAL_CONCURRENCY` pass through.
   The clear values are delivered as one Parquet file,
   `$XOGTA_WORK_DIR/reveal/<label>/out/out.parquet`, through a `file`
   connection whose base is that absolute directory on the host (artio-etl
   `docs/DELIVER.md`): artio-etl permits clear values only to a destination on
   premises, which a directory on the run host is and a landed table under
   `--warehouse` is not. The file is counted and removed
   (`REVEAL_KEEP_OUTPUT=yes` keeps it). CI runs the same pipeline, for every
   mode, through `artio-etl validate` at the pinned release
   (`release/estate/test/reveal-validate-test.sh`), which also holds the read
   to a `limit` under the default `bulk_above`;
4. copies the vaults' reveal lines for the run home and matches them to the
   engine's own counts: requests to allowed lines, values sent to the lines'
   `requested` and `returned`, and every row read revealed.

Everything lands in `estate-results/reveal/<label>/` (the run, the audit lines,
the CPU samples, `summary.json`), and one line per run is appended to
`estate-results/reveal/summary.tsv`: rows/s, values/s, the engine's CPU, the
vault processes' average/peak cores, p50/p99 request latency at each vault (the
audit lines' `duration`), and whether the audit reconciled.

    sh estate.sh reveal-upstream 1000 8

changes how the gateway resolves one reveal request through vaultsvc (tokens
per fetch, fetches at once) and restarts it, raising the gateway's ceiling at
vaultsvc when the batch exceeds it. `rehearse-lxd.sh smoke` ends with a sample reveal
of the first source's table on the target.

## Erasing a person

An erasure covers the running pair. Copies made before it, such as backups, disk images and
the data directories that a failover can leave, are covered only when they are gone:
`estate.sh verify` lists those on the vault's hosts ("Copies that are left", above). **If a vault
host, a backup or a disk image from before an erasure is put back, the person can be read again
while the vault's services run on it.** Stop them on that host first, then run `verify` ("A vault
host brought back from an older image", above).

Erasure, identity links, key rotation and investigations need a capability
beside the API token, so that a source host, which holds the token, cannot
destroy a key. The installer does not make one: whoever answers for erasures
does, once, on the keyring host, and installs the role again:

    openssl rand -hex 32 | install -o keyvault -g keyvault -m 0400 /dev/stdin /etc/xogta/keyring/restricted-capability

    ONLY=<keyring host> sh estate.sh install     # on the operator's machine

Then, as root on the keyring host:

    set -a; . /etc/xogta/keyring-operator.env; set +a
    artio-keyring status -subject holder:42
    artio-keyring erase  -subject holder:42 -reason DSR-1042 -requested 2026-12-01 \
      -evidence-dir /root/erasures

`keyring-operator.env` names the vault, the estate CA, this host's certificate
and the credential files (0600 root, no secret in it). An erasure covers every
identifier linked to the person, and is refused, with nothing destroyed, while
the vault has no synchronous standby. A later load that still carries an
erased person is refused too: remove them from the source first.

## Running jobs from Orchestra

Give a source host the `agent` role as well, and the estate's Orchestra runs
that host's jobs: one Master, and an Agent on every machine that has work.

    src1    source,agent    203.0.113.16  10.0.0.16  SOURCE_KIND=ebcdic
    src2    source,agent    203.0.113.17  10.0.0.17  SOURCE_KIND=postgres

`up` installs it. To add Agents to an estate that is running, run `init`,
`push`, and `ONLY="<orchestra host> <source hosts>" sh estate.sh install`. The
vaults are not touched.

A job is an artio-run contract on the host that has the data:

    sh estate.sh job src1 cards.yaml                  # register it
    sh estate.sh job src1 cards.yaml "0 6 * * 1-5"    # and give it a time, UTC
    sh estate.sh api POST /projects/src1/jobs/cards/runs    # run it now
    sh estate.sh api GET  /projects/src1/runs

`job` puts the contract in the host's `/etc/xogta/contracts`, where only root
can change it, has artio-run validate it there, and registers it with the table
it writes, as a dataset you own until its entry in Orchestra says otherwise.
Run it again after an edit: the command, the environment and the table follow the
contract, and the rest of the job is kept as it is in Orchestra: its schedule,
`recovery_policy`, time limit and resources, and whether it is enabled. `api`
calls any route of the Master's API ([operator
quickstart](https://github.com/XogtaTech/artio-orchestra/blob/main/docs/operator-quickstart.md)).

**An incremental load** is a contract that names an `extract.watermark_column`.
Its job runs `artio-run run -incremental`: the first run reads the whole table,
and each later one what is past the last run's watermark. `job` says so when it
registers one. A contract without it reads everything every time, which suits
`load.mode: snapshot`.

**What a contract finds on the host.** The endpoints and credential files of
`source.env`, under the same paths. A database source's DSN is
`dsn_ref: file:/etc/xogta/source-secrets/source-dsn`. With a target in the
estate, `catalog: estate` (`/etc/xogta/contracts/catalogs.json`, which is
yours to edit) commits to Iceberg tables in the estate's object store through
a catalog kept on the source host itself. It is not the target's catalog, which
is a file on the target; name a catalog of your own there to share tables
between hosts.

**Each host is a project** in Orchestra, an environment and an Agent, all under
the host's name. A job on one host can wait for one on another: in its
schedule, a dependency that names the other host's project,

    {"condition": "SUCCESS", "job_id": "cards", "cross_project": true, "project_id": "src1"}

### How the Agent runs

`xogta-orchestra-agent` runs the published Agent image under Docker, on the
host's network, read-only, with no capabilities and as a user of its own
(`artio-agent`). The image holds Python and no shell. artio-run and the tools
it calls are static binaries, so the container mounts the source role's own
and runs those. A job sees what the container does:

| Path | |
|---|---|
| `/opt/xogta/source/current` | the tools of the release that was in use when the Agent started, read-only |
| the work area (`/srv/xogta`) | read-only, but for `results/orchestra`: run state, evidence and one log per run |
| `/etc/xogta/contracts` | read-only |
| `/etc/xogta/source-secrets`, `/etc/xogta/tls` | copies made for the Agent's user |

A command that needs a shell or a dynamically linked library cannot run there;
that includes `run.sh` and `artio-extract-db2`. An Agent runs one job at a time.
A host with no route to `ghcr.io` loads the image from
`/opt/xogta/images/*.tar`.

**An Agent that is stopped lets its job end.** From Orchestra v1.7.0 on it takes no new one then, waits ten minutes at most for the one that runs, and reports
it; what runs longer is ended. A run that may have loaded rows then waits for a person, unless its job is declared repeatable. So an install, `systemctl stop xogta-orchestra-agent` and a restart of the host can take
eleven minutes, and an install says for which job it waits. After `estate.sh pause` there is none. The job keeps the tools and the credentials that it began with, to its end.

**With an Agent before v1.7.0, run `estate.sh pause` before you upgrade, again until no job runs.** When Orchestra's host is upgraded, or such an Agent is stopped, while a job is at work,
the job goes on to its end, and nobody hears of it: it is run a second time from its start. A load that appends then has its rows twice. So an install that includes Orchestra's
host asks every Agent's host first, and once more just before Orchestra's: with a job at work, or a host that does not answer, it stops and says so. A job that begins in the
minutes after that is not seen. That is what the pause is for.

The archives name the image tag they were built with, for the Master and the
Agents alike. `ARTIO_ORCHESTRA_IMAGE_TAG=<tag>` names another. At the top of the
inventory it goes to every host with the `orchestra` or `agent` role; after one
host's private address, to that host alone, where it wins over the top. Run
`init`, `push` and `install` again after setting or removing it. `helm list`
goes on showing the version of the chart, not of the image.

### Between the Agent and the Master

An Agent makes one connection, to the Master's bus: a PostgreSQL inside the
cluster, which `xogta-orchestra-bus-tls` (stunnel) answers for on the mesh at
port 30432 (`ARTIO_ORCHESTRA_BUS_TLS_PORT`), with the orchestra host's estate
certificate. Three things are checked:

- **the Master**, by the Agent, against the estate CA and its mesh address;
- **the host**, by stunnel: only the certificates of the hosts with the `agent`
  role are let in;
- **the role**: each Agent logs in as its own, with a password of its own. It
  can read its own project's messages, claim its own work, and publish outcomes
  and heartbeats. It cannot publish work, read another host's jobs, change a
  message, or create anything (`roles/orchestra/agent-role.sql`).

**The Master's API decides what the source hosts run**, so once the estate has
an Agent the API stops answering the mesh: only the orchestra host's own
certificate is let in. `estate.sh api` calls it from there, over your ssh key.
For the console, forward the Service's port and open `http://localhost:8080`:

    ssh -L "8080:$(ssh root@<orchestra host> k3s kubectl -n artio-orchestra get svc artio-orchestra-master-api -o jsonpath='{.spec.clusterIP}'):8080" root@<orchestra host>

Taking `agent` off a host in the inventory and installing the orchestra host
again ends its access: its certificate is refused and its role cannot log in.
Its container is the host's; stop it there with
`systemctl disable --now xogta-orchestra-agent`.

### Alerts

A job alerts the channels that its `recovery_policy` or an action names; a job
with a deadline (`must_complete_by`) alerts the channel `sla`. Name the channels
in a file, in Orchestra's own format, that only you can read:

    # alert-channels.json, mode 0600
    {
      "ops":   "https://alerts.example.com/hooks/artio",
      "sla":   {"type": "slack", "url": "https://hooks.slack.com/services/..."},
      "pager": {"type": "pagerduty", "url": "https://events.pagerduty.com/v2/enqueue",
                "routing_key": "...", "severity": "error"}
    }

and that file at the top of the inventory:

    ALERT_CHANNELS_FILE=./alert-channels.json
    ALERT_CA_FILE=./alerts-ca.pem      # only for a receiver no public CA signs

Then run `init`, `push` and `install`. Every address is https and verified; a
webhook receives the alert as JSON. The file goes to the orchestra host alone, and
only its path is in the inventory. It is pushed each time, so it is the list: a
channel you take out of it is gone, and without the setting there are none.
A receiver with a private CA needs a certificate that names its issuer's key
(`authorityKeyIdentifier`), which Orchestra's Python insists on.

To have a job retried once and both failures reported to `ops`, set its
`recovery_policy` in Orchestra:

    {"restart": true, "escalation_channels": ["ops"]}

`verify` fails when a job names a channel that is not in the file. An alert to
such a channel is not lost: it stays `PENDING` in Orchestra
(`api GET /projects/src1/notifications`), and is delivered once the channel
exists.

### When a host is unreachable

A job for a host that is down or cut off waits on the bus and runs when the
host is back; other hosts' jobs go on. The Master marks an Agent stale when it
has not heard from it for 90 seconds:

    sh estate.sh api GET /projects/src1/child-airflows/health

A governed job that was running when its host was lost, as each of `estate.sh job` is, is not started again by itself: it may have loaded
rows. Its run stays open while the host is away, as only the Agent there can tell. Once the host is back the run
ends as failed, with an alert, and waits for a person, who looks in the destination first. A `snapshot` load
replaces its own partition, so running it twice is safe: say so in the job, with `"repeatable": true` in its
`artio_orchestra_governance`, and it is run again. An Agent before v1.7.0 runs every such job again.

**A job that ends without evidence is not a success, and is not left open.**
artio-run writes a bundle for a run that failed as well as for one that
finished. One that was killed, or that never began because its contract was
changed by hand and no longer loads, leaves none. Such a run ends by what the
Agent can tell:

| The job | The run | Retried |
|---|---|---|
| exited 0, or its `run-state.json` says the data committed | `COMMITTED_PENDING` | never |
| failed or was killed, and its `run-state.json` says `not_committed`; or the Agent could not start it | `FAILED` | once, if the job's `recovery_policy.restart` is on |
| its `run-state.json` says `incomplete`, as after a kill or a time-out during the load; or it left none to read, as when its contract does not load or an argument is wrong | `FAILED`, with `rows_must_not_be_resent` | never: it may have committed |

**A script that loads rows by its own means and then calls `artio-run`.** Orchestra reads
`artio-run`'s record alone. When `artio-run` is refused or fails before its load, the whole job counts as
"committed nothing", and the retry loads the script's own rows a second time. Leave
the job's retry off: `recovery_policy.restart` (it is off unless you set it), and no `RERUN` action on its schedule. Leaving `repeatable` out is not
enough, as it only decides about runs that may have committed; do not set it either. Or make two jobs of
it, the second to wait for the first.

The next run of the job is not held up. `run_state.evidence_error` on the run
says what was wrong, and the job's log is in `results/orchestra/logs` on the
host. After the last row, look in the destination before you run the job again.
Evidence the Master refuses ends a run in the same way: a success becomes
`COMMITTED_PENDING` with its evidence `REJECTED`. Orchestra's
[governance handoff](https://github.com/XogtaTech/artio-orchestra/blob/main/docs/governance-handoff.md#evidence-that-is-missing-or-refused)
says how to deliver the evidence later, or to replay it once the cause is fixed.

### Evidence, checked away from the estate

A run of a job hands Orchestra an evidence bundle, which the Agent signs; the
few that end without one are above.
Each host makes its own Ed25519 key on its first install. The private half
stays there, readable by root alone; the Agent is given it once, at start,
through a pipe, so there is no file for a job to read it from. `install` collects the
public halves over ssh into `estate-state/<host>/agent.pub.pem` and gives them
to the Master, which refuses a bundle that does not verify.

To hand one run to somebody else:

    sh estate.sh signed-bundle src1 <run id> >run.signed-bundle.json

They check it with no estate, no network and the host's public key, which must
reach them by a route other than the file:

    artio-orchestra signed-bundle verify run.signed-bundle.json --public-key agent.pub.pem

## Verifying an installation

**The keyring's memory.** At its start the keyring takes everybody's wrapped key into memory: 100 bytes for each person that is in its index file,
and 640 for each that came after the file was built. Only an install builds it. With 8 GB, some 7 to 8 million new people since the last install can
keep the vault from starting. `verify` warns when they would need half of the host's memory. Then run `estate.sh install` in a quiet
hour: it builds the file, before it starts the service again. Do the same after a large load.

**Each build leaves the blocks of the old file on the disk,** until something else is written there. The file has everybody's wrapped key, also of
a person who is erased later. Such a key opens only together with the KEK, and on a running host only root gets at these blocks. The next release of the
keyring overwrites the old file. Until then count these blocks among the places where an erased person's wrapped key can still be, as an
image of the host's disk is.

**A vault's log.** To say that a vault's standby can take over, `verify` and `status` look that each piece of the log since
the last checkpoint is there, read the end of it on both sides, and say that it was the end. When a piece is missing, or the end does not prove it, all of it is read.
A restart after a crash needs all of the log. A piece that is damaged inside shows only when it is read, which takes as long as the log is.
Do it from time to time while both hosts are up, as `rejoin` can then still make the standby again:

    sh estate.sh verify --whole-log

`estate.sh verify` asks each vault's services whether they are ready. Through custody's it sends one look-up of a number for
tests (4000000000000002) as well, as the first caller that may look up, `source-system` in the installer's own list. It writes no
card, and leaves one line in the gateway's audit, `api request` by that caller.

`estate.sh status` reports each host's mesh handshakes, its `xogta-*` units and
its Postgres clusters. For a vault's database it says which side it is, whether its
standby is attached and synchronous, and whether it listens on the estate
address. On the orchestra host it also lists every pod in
Orchestra's namespace with its readiness and restarts, marks one that is not
Ready or is waiting (`CrashLoopBackOff`) as `NOT HEALTHY`, and says whether the
Master API answers `/health/ready` over https, verified against the estate CA.
On the source host, the installer already checked that it can reach both
vaults over TLS with its own certificate, and said so.

**The orchestra role's "ready" is the pods'.** After each chart it waits for
every pod of the release to be Ready (`kubectl wait --for=condition=Ready`),
then for a minute in which no container restarts, then for the API over https;
any of these failing fails the role with the pods listed. The Master API is
served on the mesh only over https: the chart's Service stays ClusterIP, and
`xogta-orchestra-api-tls` (stunnel) answers on
`https://<orchestra mesh address>:30443` (`ARTIO_ORCHESTRA_API_TLS_PORT`) with
the host's estate certificate, so a client verifies it with
`--cacert /etc/xogta/tls/ca.pem` like any vault link.

**The source role runs under the production environment.** The source archive
ships `etc/artio-production.env` (`release/etc/artio-production.env`, the file
every binary archive carries) and `role/run.sh` loads it for every job, after
`source.env`: connectors only from `ARTIO_CONNECTORS_DIR`
(`/opt/artio/connectors`), each signed by a key in
`ARTIO_CONNECTORS_TRUSTED_KEYS` (`/etc/artio/connector-keys`), under the strict
sandbox. The role creates both directories, owned by root; the estate installs
no connector, so an operator who adds one puts the executable, its `.sig` and
the signer's public key there. A connect command with no trusted key fails,
naming why; the built-in readers (`unload`, `sql`, `kafka`) load no connector.

The strict sandbox needs Linux 6.12 or later (Landlock ABI 6): Debian 13, or
Ubuntu 24.04 on the 24.04.3 HWE kernel or later. On an older kernel strict
refuses every connector. Ubuntu 22.04, Ubuntu 24.04 on an older kernel and
Debian 12 hosts that run a connector must set
`ARTIO_CONNECTORS_SANDBOX=strict-degraded` explicitly. Do that in the source
host's `etc/artio-production.env`, which carries it as a commented example;
it is never the default. The first connector load then logs one `WARNING:`
naming the kernel's Landlock ABI and only the rights it leaves unenforced or
to seccomp, and each run's manifest records it under `source.sandbox`. RHEL hosts are outside this installer, but
the same choice applies to them. RHEL 10 runs strict, and RHEL 9.6 or later
needs strict-degraded when its Landlock backport is below ABI 6. RHEL 8 and
RHEL 9.0 to 9.5 have no Landlock, so both strict and strict-degraded refuse
there and only `on` runs a connector. artio-connect's README has the table
per distribution.

To check a refusal rather than an acceptance — the more useful direction — call
a vault with a certificate the estate CA did not sign:

    curl --cacert /etc/xogta/tls/ca.pem --cert rogue.crt --key rogue.key \
      https://10.77.0.10:18090/v1/encrypt

The vault logs `TLS handshake error ... failed to verify certificate` and the
client gets no answer. A vault that accepts that call is not configured the way
this document describes.

## What is not here yet

- **Nothing is signed.** `SHA256SUMS` vouches for the archives; nothing vouches
  for `SHA256SUMS` (`release/README.md` names minisign and cosign as the fix).
- **Certificates are not renewed.** They last a year and are reissued by
  deleting `estate-state/<role>/host.crt` and running `init` and `push` again.
- **Debian and Ubuntu only.** Other distributions are refused by name rather
  than half-installed.
- **One estate per operator directory.** `estate-state` is the estate; two of
  them need two directories.
- **A standby is not promoted automatically.** An operator decides, then runs
  `estate.sh promote` (see "Failing a vault over").
