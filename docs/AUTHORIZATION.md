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

    SNOOK_AUTH=basic|oidc            authorization applies in both
    SNOOK_ADMIN_GROUP=...            the group whose members are administrators

`SNOOK_ADMIN_GROUP` is required. **With it unset, nobody is an administrator
and every settings route refuses**, naming the variable in the response. The
other reading — no admin group means no restriction — would mean a deployment
that authenticates every user still lets each of them repoint the source
database, which is the thing the split exists to prevent. The strict reading
costs one line of configuration; the lax one costs an incident.

### LDAP

    SNOOK_AUTH=basic
    SNOOK_LDAP_URL=ldaps://dc.corp.example
    SNOOK_LDAP_BIND_DN_TEMPLATE=CN={username},OU=Staff,DC=corp,DC=example
    SNOOK_ADMIN_GROUP=CN=snook-admins,OU=Groups,DC=corp,DC=example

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

    SNOOK_AUTH=oidc
    SNOOK_OIDC_ISSUER=https://keycloak.example/realms/snook
    SNOOK_OIDC_CLIENT_ID=...
    SNOOK_OIDC_CLIENT_SECRET=...
    SNOOK_OIDC_REDIRECT_URI=https://snook.corp.example/v1/auth/callback
    SNOOK_OIDC_GROUPS_CLAIM=groups            # default
    SNOOK_OIDC_SCOPE="openid profile email"   # default
    SNOOK_ADMIN_GROUP=snook-admins

Groups come from a claim in the token. Most providers do not send one unless
asked: Keycloak needs a `groups` client scope, Entra ID emits them only when
the app registration is configured to. `SNOOK_OIDC_SCOPE` exists because a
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

The cost is that changing `SNOOK_ADMIN_GROUP`, or changing who is in it, takes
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
classified by template and method in `snook_api/auth.py`, exhaustively, and a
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

## The UI

`GET /v1/auth/me` answers:

    {"user": "alice", "admin": true, "auth_mode": "basic",
     "admin_group_configured": true}

The UI uses it to avoid offering settings a person cannot save. That is a
courtesy and not a control: every route it describes is enforced by the server
regardless of what any client believes, and a client that ignored the answer
would get the same 403s. A UI that hid the buttons without the server refusing
the calls would be decoration.

## Single-user local mode

`SNOOK_AUTH=none` serves loopback only (see the security assessment), and the
one person at that keyboard is treated as the administrator. There is no
directory to ask and nobody to be separated from. Roles divide a shared
deployment; this is the un-shared one, and requiring an admin group here would
lock a local user out of their own installation.
