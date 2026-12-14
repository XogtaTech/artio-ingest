# Who may change what

Two roles, because the deployment this is written for has two kinds of person.

An **administrator** installs the API and UI, points them at a directory, and
decides which databases, catalogs and git remote the tool may reach. Everybody
else authenticates against the same directory and **authors pipelines** against
what the administrator set up.

The split is not read against write — an author writes a great deal. It is
settings against everything else, and the reason is that a change to settings
changes where every future pipeline's data comes from and goes to.

## What each role may do

| | Administrator | Author |
|---|---|---|
| Add or remove a **connection** (source database) | ✓ | |
| Add or remove a **catalog** (destination) | ✓ | |
| Set or clear the **git remote** pipelines are committed to | ✓ | |
| List connections and catalogs, browse their tables | ✓ | ✓ |
| Discover, classify, draft, map, check data quality | ✓ | ✓ |
| **Publish** a pipeline — commit it to the configured remote | ✓ | ✓ |

Reading the settings is an author's right because a pipeline is built by
choosing a connection and a catalog, and nobody can choose from a list they
cannot see. What the API returns is names and shapes; the credentials behind
them are references resolved at run time and are never values this API hands
back.

Publishing is an author's job. Choosing *which* remote a publish commits to is
a setting; committing to it is the work.

## Configuring it

    ARTIO_AUTH=basic|oidc            authorization applies in both
    ARTIO_ADMIN_GROUP=...            the group whose members are administrators

`ARTIO_ADMIN_GROUP` is required. **With it unset, nobody is an administrator
and every settings route refuses**, naming the variable in the response. The
other reading — no admin group means no restriction — would mean a deployment
that authenticates every user still lets each of them repoint the source
database, which is the thing the split exists to prevent. The strict reading
costs one line of configuration; the lax one costs an incident.

### LDAP

    ARTIO_AUTH=basic
    ARTIO_LDAP_URL=ldaps://dc.corp.example
    ARTIO_LDAP_BIND_DN_TEMPLATE=CN={username},OU=Staff,DC=corp,DC=example
    ARTIO_ADMIN_GROUP=CN=artio-admins,OU=Groups,DC=corp,DC=example

Group membership is read from `memberOf` on the user's **own** entry, over the
connection they just authenticated on. There is no service account and no
search-then-bind, which is a deliberate continuation of how the bind already
worked: this tool does not want to hold a standing directory credential. A
user reading their own group membership is using access they already have.

The consequence is that the directory has to expose `memberOf` to the user.
Active Directory does. OpenLDAP does only with the `memberof` overlay enabled.
A directory that returns nothing — no overlay, or an ACL that hides it — means
that user is not an administrator, which is the safe direction: an unreadable
directory costs somebody the settings pages rather than granting them.

DNs are compared with case folded and spacing around the commas normalised,
because the same DN is written both ways by different tools. Nothing else is
normalised — no escaping, no attribute reordering — because a check that
accepted a nearly-matching DN would be worse than one that makes you paste the
exact string.

### OIDC

    ARTIO_AUTH=oidc
    ARTIO_OIDC_ISSUER=https://keycloak.example/realms/artio
    ARTIO_OIDC_CLIENT_ID=...
    ARTIO_OIDC_CLIENT_SECRET_FILE=/etc/artio/oidc-client-secret   # owner-only
    ARTIO_OIDC_REDIRECT_URI=https://artio.corp.example/v1/auth/callback
    ARTIO_OIDC_GROUPS_CLAIM=groups            # default
    ARTIO_OIDC_SCOPE="openid profile email"   # default
    ARTIO_ADMIN_GROUP=artio-admins

Groups come from a claim in the token. Most providers do not send one unless
asked: Keycloak needs a `groups` client scope, Entra ID emits them only when
the app registration is configured to. `ARTIO_OIDC_SCOPE` exists because a
provider that does not recognise a scope may reject the whole request, so the
scope string is yours to set rather than something guessed at.

The claim may be a list, or a string separated by spaces or commas; all three
are read. Anything else yields no groups, which costs the admin role and
nothing else.

## How the role travels

It is decided at sign-in and carried in the session cookie, which is signed
and so cannot be edited by its holder. The alternative — asking the directory
on every request — would put an LDAP round trip in front of every call and
would demote every administrator during a directory outage.

The cost is that changing `ARTIO_ADMIN_GROUP`, or changing who is in it, takes
effect when the person next signs in. Sessions last twelve hours, so that is
the bound. Removing someone's directory access still locks them out
immediately; it is only the role that lags.

Sessions issued by a build before roles existed are rejected and the holder
signs in again. They are not read as non-admin sessions, because they cannot
be told apart from admin ones by inspection: the role is a leading `0` or `1`
and directory usernames are commonly employee numbers, so the old cookie for
`1234567` is byte-for-byte a new cookie for an administrator called `234567`.
The new format is signed under a different salt, so old ones fail
verification rather than being guessed at.

## Where it is enforced

In one place, on every authenticated path into the application — a live
session and a fresh Basic bind both arrive at the same check. Routes are
classified by template and method in `artio_ingest_api/auth.py`, exhaustively, and a
route in neither table requires an administrator.

That default is the point. The failure it guards against is somebody adding an
endpoint and not thinking about roles, and the two possible defaults fail in
opposite directions: an unclassified route anyone may call is a settings hole
nobody notices; an unclassified route only an administrator may call is a
button that does not work. The second is a bug report, the first is an
incident.

`tests/test_authorization.py` asserts the tables cover exactly what the
application registers, so the default should never fire in a healthy tree —
and separately exercises the default itself against an invented route, because
a default nothing reaches is a default nothing tests.

## Provenance: who vetted, and who published

Every contract carries a `provenance` block, set by the server from the
authenticated session and ignored if a client sends one:

    provenance:
      accepted_by: alice@corp.example      # vetted the classification
      accepted_at: 2026-09-09T21:14:02+00:00
      accepted_via: basic                  # how that identity was established
      committed_by: bob@corp.example       # put this version in the repository
      committed_at: 2026-09-09T21:31:55+00:00
      committed_via: oidc

`accepted_by` already existed and carried a real claim — §4.3's position is
that *a person* declared these columns, and "a classifier output nobody vetted
is not a declaration". It was a free-text field on the request body, so the
claim rested on whatever string the client sent. It is now taken from the
session, and it is not an input field at all: a value the caller can write is
a value an account-sharer writes with a colleague's name.

It moves only when the accepted set of tokenization columns **changes**.
Somebody fixing a description did not vet the classification, and stamping
every save would make the last person to touch anything the recorded
reviewer — a worse lie than the free-text field was.

`*_via` records how the identity was established (`*_auth` on the draft; the
contract spells it `via` because the secrets scanner reads any field with an
`auth` segment as a credential), and is the field to look at
first. Under `ARTIO_AUTH=none` there is no directory and the local account is
all there is, so it reads `local`: that is a convention, not evidence, and the
block says so rather than dressing a workstation up as an authenticated
deployment.

**Why this is not redundant with git.** Publishes reach the repository under
one installation-wide token (`token_env`, a single variable), and the commit
body sets only a message, content and branch — no author. So every contract
commit is attributed to the same identity and git's own authorship says
nothing about who did the work. These fields do.

That makes them useful for something git cannot answer: two names that never
vary together, an `accepted_via: local` on a deployment that is meant to be
behind a directory, or one identity accepting classifications at a rate no
person works at, are the shape of a shared credential. The platform records
the facts; reading them for that pattern is a reporting job, not a control.

## The UI

`GET /v1/auth/me` answers:

    {"user": "alice", "admin": true, "auth_mode": "basic",
     "admin_group_configured": true}

The UI uses it to avoid offering settings a person cannot save. That is a
courtesy and not a control: every route it describes is enforced by the server
regardless of what any client believes, and a client that ignored the answer
would get the same 403s. A UI that hid the buttons without the server refusing
the calls would be decoration.

## An author is not a low-privilege user

The role names invite the opposite reading, so this is worth saying plainly to
anybody assessing the platform.

The split above stops an author changing connections, catalogs and the git
remote. It does not, and cannot, stop an author reading data. A pipeline is
arbitrary SQL against a connection an administrator configured, and the result
goes to a catalog an administrator configured. So anybody who can author a
pipeline can read everything the configured DSN can read, and write it
somewhere they can see.

"Administrator" and "author" therefore mean *who may change how this
installation is wired*, not *who may see the data*. Both roles see the data.

The compensating controls are the deployment's, not the platform's:

- Give each connection a **read-only database role scoped to the tables that
  pipeline needs**. This is the one that matters; everything else is
  secondary to it.
- **Restrict who may author at all.** Authoring is a privileged capability in
  the same sense that a BI tool's SQL editor is.
- **Read the audit trail.** Every mutation is recorded with the operator, and
  every contract carries the provenance block above.

## Guessing a password

Every Basic request performs a real LDAP bind, so without a brake the API is a
route for spraying passwords at your directory — and, for an attacker who does
not care about getting in, a route for tripping the directory's own lockout
policy against every named user. That second one is a denial of service
against the company rather than against this API, and it is the reason
failures are counted per **username** as well as per source address: an
ingress rate limiter cannot keep that counter, because an ingress does not
know which account was tried.

Five failures are free — fat fingers are not an attack. After that each
further failure doubles a delay applied *before* the bind, capped at eight
seconds, and a correct password clears the count. Failures are forgotten after
five minutes.

The cap is deliberate. Unbounded backoff, or a lockout, would hand over
voluntarily the denial of service the attacker was trying to trick the
directory into performing. A delay costs a guesser their throughput and costs
somebody who mistyped about a second.

This is in-process and per-replica, which is the honest limit: it slows a
spray against one instance rather than coordinating across a fleet. Put a rate
limiter at the ingress as well if you have one — the two counters cover
different halves.

## Sessions, and ending them

`POST /v1/auth/logout` clears the caller's session cookie.

To end **every** session at once — which is what an incident needs — rotate
`ARTIO_SESSION_KEY` (the file `ARTIO_SESSION_KEY_FILE` names) and restart. Every existing cookie then fails its
signature, because the key is what signs them. This is deliberately an
operational act rather than an endpoint: it signs out every person using the
installation, and that is not a button anybody should have.

It matters because the administrator flag is decided at sign-in and cached in
the cookie. Removing somebody from the admin group takes effect when they next
sign in, or immediately if you rotate the key. Sessions last twelve hours, so
that is the outer bound either way.

## Single-user local mode

`ARTIO_AUTH=none` serves loopback only (see the security assessment), and the
one person at that keyboard is treated as the administrator. There is no
directory to ask and nobody to be separated from. Roles divide a shared
deployment; this is the un-shared one, and requiring an admin group here would
lock a local user out of their own installation.
