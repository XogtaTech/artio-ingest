#!/bin/sh
# Make this host the PCI vault.
#
# What ends up running, in the order they have to start:
#
#   vault      HashiCorp Vault, file storage, TLS, holding k_index and the DEK
#   hmacsvc    no listener at all — a unix socket, and k_index
#   vaultsvc   the DEK and the vault table; TLS, client certificates required
#   tokenize   the token assignment path; TLS, and a certificate of its own
#              to present to vaultsvc
#   gateway    the only door reachable from another host
#
# The test environment segments these with docker networks. There are no docker
# networks here, so the segmentation is: every service but the gateway binds
# loopback, the gateway binds the mesh, and the firewall drops the rest.
# hmacsvc has no TCP listener in any deployment — it is a unix socket, which is
# also why it cannot be moved off this host.
#
# Vault runs with file storage rather than the test environment's dev mode. Dev
# mode keeps its keys in memory, so a restart orphans every token and DEK the
# estate has issued.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090
. "$XOGTA_ESTATE_CONF"
THIS_BIND_IP=${THIS_BIND_IP:-${THIS_MESH_IP:-}}
: "${THIS_BIND_IP:?estate.conf must set THIS_BIND_IP}"
TRANSPORT=${TRANSPORT:-wireguard}
PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
: "${MESH_IF:=wg0}"
: "${MESH_PORT:=51820}"
: "${PG_VERSION:=17}"
: "${PARTITIONS:=64}"

TLS=/etc/xogta/tls
for f in ca.pem host.crt host.key; do
	[ -r "$TLS/$f" ] || fail "missing $TLS/$f (estate.sh issues it from the estate CA)"
done
[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (estate.sh writes it)"
# shellcheck disable=SC1091
. /etc/xogta/secrets.env
: "${CUSTODY_SOURCE_CREDENTIAL:?secrets.env must set CUSTODY_SOURCE_CREDENTIAL}"

GATEWAY_PORT=${GATEWAY_PORT:-8443}
TOKENIZE_PORT=${TOKENIZE_PORT:-8081}
VAULTSVC_PORT=${VAULTSVC_PORT:-8444}
VAULT_PORT=${VAULT_PORT:-8200}
PG_PORT=${CUSTODY_PG_PORT:-5432}
PG_STANDBY_PORT=${CUSTODY_PG_STANDBY_PORT:-5433}

CONF=/etc/xogta/custody
STATE=/var/lib/tokenization
RUN=/run/tokenization
BIN=$XOGTA_INSTALL_DIR/current/bin

tls_prepare

step "packages"
pkg_install ca-certificates curl openssl gnupg jq

step "network"
net_setup "$TRANSPORT"

step "host"
host_tune

step "storage"
storage_prepare "${PG_DATA_ROOT:-/srv/pg}"

step "users and directories"
ensure_user tok
# One account for the four services, sharing the socket directory. The
# implementation guide's separation is stronger than this — its services cannot
# read each other's memory or key material — and on a single host that
# separation is Vault's policy split below rather than the unix user. A
# deployment that wants both gives each service its own account and a group for
# the socket.
install -d -o tok -g tok -m 0750 "$STATE" "$STATE/shards" "$CONF"
install -d -o tok -g tok -m 0750 "$RUN"
printf 'd %s 0750 tok tok -\n' "$RUN" >/etc/tmpfiles.d/xogta-tokenization.conf
install -o tok -g tok -m 0640 "$TLS/host.key" "$CONF/tls.key"
install -o tok -g tok -m 0644 "$TLS/host.crt" "$CONF/tls.crt"
install -o tok -g tok -m 0644 "$TLS/ca.pem" "$CONF/ca.pem"

step "hashicorp vault"
if ! command -v vault >/dev/null 2>&1; then
	if [ ! -f /usr/share/keyrings/hashicorp.gpg ]; then
		curl -fsSL https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /usr/share/keyrings/hashicorp.gpg
		printf 'deb [signed-by=/usr/share/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com %s main\n' \
			"$OS_CODENAME" >/etc/apt/sources.list.d/hashicorp.list
		APT_UPDATED=
	fi
	pkg_install vault
fi
install -d -o vault -g vault -m 0750 /var/lib/vault /etc/vault.d
install -o vault -g vault -m 0640 "$TLS/host.key" /etc/vault.d/tls.key
install -o vault -g vault -m 0644 "$TLS/host.crt" /etc/vault.d/tls.crt
cat >/etc/vault.d/vault.hcl <<EOF
# Loopback only: nothing off this host talks to Vault, and the services that do
# are on this host by design — the key material must not cross a wire at all.
ui = false
disable_mlock = false
storage "file" { path = "/var/lib/vault" }
listener "tcp" {
  address       = "127.0.0.1:$VAULT_PORT"
  tls_cert_file = "/etc/vault.d/tls.crt"
  tls_key_file  = "/etc/vault.d/tls.key"
  tls_min_version = "tls12"
}
api_addr = "https://127.0.0.1:$VAULT_PORT"
EOF
chmod 0640 /etc/vault.d/vault.hcl
chown vault:vault /etc/vault.d/vault.hcl
systemctl enable --now vault >/dev/null 2>&1 || systemctl restart vault

export VAULT_ADDR="https://127.0.0.1:$VAULT_PORT" VAULT_CACERT="$TLS/ca.pem"
# vault status exits 0 when unsealed, 2 when sealed (every fresh or restarted
# vault) and 1 when it cannot be asked at all. Only 1 means "not up yet": the
# loop used to wait for 0, so it sat out its full minute on every sealed vault,
# and a vault that never started fell through to the "initialised but the
# unseal file is missing" branch below — a wrong diagnosis that pointed at a
# destructive recovery for a vault that had never been written to.
vault_up=no
for _ in $(seq 1 60); do
	rc=0; vault status >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 1 ] && { vault_up=yes; break; }
	sleep 1
done
if [ "$vault_up" != yes ]; then
	journalctl -u vault -n 20 --no-pager || true
	fail "HashiCorp Vault is not answering on 127.0.0.1:$VAULT_PORT (see its journal above)"
fi

# Initialise once. The unseal key and the root token are written next to the
# data, which a production deployment must not do — there they belong with the
# custodians, or auto-unseal takes the question away. Said plainly here because
# a test estate that hides this looks like a production one that has solved it.
if [ ! -r /etc/xogta/vault-init.env ]; then
	if vault status -format=json 2>/dev/null | jq -e '.initialized == false' >/dev/null; then
		out=$(vault operator init -key-shares=1 -key-threshold=1 -format=json)
		write_secret_env /etc/xogta/vault-init.env \
			"VAULT_UNSEAL_KEY=$(printf '%s' "$out" | jq -r '.unseal_keys_b64[0]')" \
			"VAULT_ROOT_TOKEN=$(printf '%s' "$out" | jq -r '.root_token')"
		say "vault initialised; unseal key and root token in /etc/xogta/vault-init.env"
	elif [ "${XOGTA_VAULT_RESET:-no}" = yes ]; then
		# The recovery from a half-finished install: Vault was initialised and
		# the file holding its unseal key was never written, so nothing can
		# open it again. Wiping is safe only because a vault nobody can unseal
		# holds nothing anybody can read — but it is opt-in, and it says what
		# it is doing, because the same command against a working vault would
		# destroy every token and DEK this estate has issued.
		warn "XOGTA_VAULT_RESET=yes: destroying the unopenable vault at /var/lib/vault and starting again"
		systemctl stop vault >/dev/null 2>&1 || true
		rm -rf /var/lib/vault/*
		systemctl start vault
		for _ in $(seq 1 60); do rc=0; vault status >/dev/null 2>&1 || rc=$?; [ "$rc" -ne 1 ] && break; sleep 1; done
		out=$(vault operator init -key-shares=1 -key-threshold=1 -format=json)
		write_secret_env /etc/xogta/vault-init.env \
			"VAULT_UNSEAL_KEY=$(printf '%s' "$out" | jq -r '.unseal_keys_b64[0]')" \
			"VAULT_ROOT_TOKEN=$(printf '%s' "$out" | jq -r '.root_token')"
		say "vault re-initialised"
	else
		fail "vault at /var/lib/vault is initialised but /etc/xogta/vault-init.env is missing, so nothing can unseal it.
  If this host has never held real keys — a failed install, which is the usual cause — recover with:
      XOGTA_VAULT_RESET=yes sh /opt/xogta/custody/current/role/setup.sh
  If it has, restore that file from wherever it was backed up; the data is unreadable without it."
	fi
fi
# shellcheck disable=SC1091
. /etc/xogta/vault-init.env
vault status -format=json | jq -e '.sealed == false' >/dev/null ||
	vault operator unseal "$VAULT_UNSEAL_KEY" >/dev/null
export VAULT_TOKEN="$VAULT_ROOT_TOKEN"

# Unsealing after a reboot, so the box comes back without a person.
install_unit xogta-vault-unseal.service <<EOF
[Unit]
Description=unseal HashiCorp Vault for the custody services
After=vault.service
Requires=vault.service
Before=xogta-tok-hmacsvc.service

[Service]
Type=oneshot
RemainAfterExit=true
EnvironmentFile=/etc/xogta/vault-init.env
Environment=VAULT_ADDR=https://127.0.0.1:$VAULT_PORT
Environment=VAULT_CACERT=$TLS/ca.pem
ExecStart=/bin/sh -c 'for i in \$(seq 1 60); do vault status >/dev/null 2>&1 && break; sleep 1; done; vault status -format=json | grep -q \\'"sealed": false\\' || vault operator unseal "\$VAULT_UNSEAL_KEY"'

[Install]
WantedBy=multi-user.target
EOF

step "key material and policies"
vault secrets list -format=json | jq -e '."secret/"' >/dev/null 2>&1 ||
	vault secrets enable -path=secret -version=2 kv >/dev/null
# Generated here, so a copy of this script is not a copy of the keys. One
# version of each: a KV version is a key generation, and k2 exists only after a
# rotation makes it.
vault kv get secret/tokenization/k_index >/dev/null 2>&1 ||
	vault kv put secret/tokenization/k_index key="$(rand_hex 32)" >/dev/null
vault kv get secret/tokenization/dek >/dev/null 2>&1 ||
	vault kv put secret/tokenization/dek key="$(rand_hex 32)" >/dev/null

# The capability split, as policy. This is the part the code cannot do for
# itself: the two services must be unable to hold each other's key, and here
# Vault refuses rather than a process declining to ask.
printf 'path "secret/data/tokenization/k_index" { capabilities = ["read"] }\npath "secret/metadata/tokenization/k_index" { capabilities = ["read"] }\n' |
	vault policy write tok-hmac - >/dev/null
printf 'path "secret/data/tokenization/dek" { capabilities = ["read"] }\npath "secret/metadata/tokenization/dek" { capabilities = ["read"] }\n' |
	vault policy write tok-vault - >/dev/null
# The rotation tool is the documented exception: recomputing needs both keys at
# once, and it is the only identity granted both.
printf 'path "secret/data/tokenization/*" { capabilities = ["read"] }\npath "secret/metadata/tokenization/*" { capabilities = ["read"] }\n' |
	vault policy write tok-rotate - >/dev/null

vault auth list -format=json | jq -e '."approle/"' >/dev/null 2>&1 ||
	vault auth enable approle >/dev/null
: >/etc/xogta/custody-approle.env
chmod 0600 /etc/xogta/custody-approle.env
for role in hmac vault rotate; do
	vault write "auth/approle/role/tok-$role" \
		token_policies="tok-$role" token_ttl=1h token_max_ttl=4h >/dev/null
	rid=$(vault read -field=role_id "auth/approle/role/tok-$role/role-id" | tr -d '\r')
	sid=$(vault write -f -field=secret_id "auth/approle/role/tok-$role/secret-id" | tr -d '\r')
	U=$(printf '%s' "$role" | tr '[:lower:]' '[:upper:]')
	printf '%s_RID=%s\n%s_SID=%s\n' "$U" "$rid" "$U" "$sid" >>/etc/xogta/custody-approle.env
done
# shellcheck disable=SC1091
. /etc/xogta/custody-approle.env
say "policies and AppRoles issued: one identity per service"

step "postgres $PG_VERSION"
pg_install
# The replication password is the operator's when a standby lives on another
# host, because both ends must agree and only estate.sh talks to both.
# Read first, always. The application password lives only in this file, and
# when the estate supplies the replication password the branch below used to
# skip the read entirely: PG_APP_PASS came back empty, a fresh one was
# generated, and the services were handed a password that the existing tok_app
# role did not have. Every re-install broke its own database login.
if [ -r /etc/xogta/custody-pg.env ]; then
	# shellcheck disable=SC1091
	. /etc/xogta/custody-pg.env
fi
if [ -n "${CUSTODY_REPL_PASS:-}" ]; then
	PG_REPL_PASS=$CUSTODY_REPL_PASS
	[ -r /etc/xogta/custody-pg.env ] || write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
elif [ -r /etc/xogta/custody-pg.env ]; then
	:
else
	PG_REPL_PASS=$(rand_hex 24)
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS" "PG_APP_PASS=$PG_APP_PASS"
fi
if [ -z "${PG_APP_PASS:-}" ]; then
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS" "PG_APP_PASS=$PG_APP_PASS"
fi
if [ -n "${CUSTODY_STANDBY_IP:-}" ]; then
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_create_primary custody "$PG_PORT" "$PG_REPL_PASS" "$CUSTODY_STANDBY_IP/32"
	pg_numa_interleave custody
	pg_move_datadir custody "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls custody
	pg_ctlcluster "$PG_VERSION" custody restart >/dev/null 2>&1 || true
	# The standby is installing at the same time. It needs this primary
	# listening with the estate's certificate and holding the replication
	# role, so synchronous replication is switched on only once it has
	# actually attached — before that it would block the primary.
	say "primary on $PG_PORT, waiting for the standby on $CUSTODY_STANDBY_IP to attach"
	pg_wait_attached "$PG_PORT" 300 ||
		fail "the standby at $CUSTODY_STANDBY_IP never attached; the tokenize service would refuse to assign"
	pg_enable_sync custody "$PG_PORT"
	pg_wait_sync "$PG_PORT" 120 ||
		fail "the standby at $CUSTODY_STANDBY_IP attached but did not become synchronous"
else
	pg_create_primary custody "$PG_PORT" "$PG_REPL_PASS"
	pg_numa_interleave custody
	pg_move_datadir custody "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls custody
	pg_ctlcluster "$PG_VERSION" custody restart >/dev/null 2>&1 || true
	pg_create_standby custody_standby "$PG_STANDBY_PORT" 127.0.0.1 "$PG_PORT" "$PG_REPL_PASS"
	pg_ctlcluster "$PG_VERSION" custody_standby restart >/dev/null 2>&1 || true
	pg_wait_attached "$PG_PORT" 120 || fail "the local standby never attached"
	pg_enable_sync custody "$PG_PORT"
	pg_wait_sync "$PG_PORT" || fail "the standby did not reach sync; the tokenize service would refuse to assign"
fi
pg_app_role "$PG_PORT" tokenization tok_app "$PG_APP_PASS"
# Each of vaultsvc and tokenize opens its own pool from this DSN. Unset, pgx
# takes max(4, NumCPU). The rule is keyring's (its README, "Sizing the
# connection pool"): the pool must exceed the concurrent callers. Artio Custody runs
# its replication gate before a batch writes anything, so it never holds one
# connection while waiting for another the way keyring did; but one batch
# commits per partition in parallel and can hold several connections at once,
# so the 2x is kept as margin: 6 sources x XOGTA_CUSTODY_CONC 16 x 2 = 192,
# plus headroom, 256 per service. Two services make 512 on this cluster,
# inside lib.sh's max_connections of 1000. On 25 Sep two pools of 600 against
# max_connections=1200 refused even the operator, so the sum is what to watch.
CUSTODY_POOL_MAX_CONNS=${CUSTODY_POOL_MAX_CONNS:-256}
DSN="postgres://tok_app:$PG_APP_PASS@localhost:$PG_PORT/tokenization?sslmode=verify-full&sslrootcert=$TLS/ca.pem&pool_max_conns=$CUSTODY_POOL_MAX_CONNS"
# vaultsvc spent two thirds of its CPU in the garbage collector during a mint
# with no GOGC set (25 Sep, "vaultsvc was spending two thirds of its CPU
# collecting garbage"): GOGC=800 gave +56% mint rate for 5.4x less CPU.
# tokenize gets the same; artio-keyringd gets it in roles/keyring.
XOGTA_GOGC=${XOGTA_GOGC:-800}

step "schema and shards"
# The schema is generated rather than shipped: the partition count is a
# deployment decision and the tables are written to match it.
# Only when the schema is absent. The generated SQL is plain CREATE TABLE, so
# applying it to a database that already has the tables stops the install with
# "relation \"pan_index\" already exists" — and everything after it, including
# the grants, never runs.
if su postgres -c "psql -p $PG_PORT -d tokenization -qtAc \"SELECT 1 FROM pg_tables WHERE schemaname='public' AND tablename='pan_index'\"" | grep -q 1; then
	say "schema already present; leaving it alone"
else
	"$BIN/tok-schemagen" -partitions "$PARTITIONS" |
		su postgres -c "psql -p $PG_PORT -d tokenization -q -v ON_ERROR_STOP=1" >/dev/null
fi
if [ ! -f "$STATE/shards/.initialised" ]; then
	"$BIN/tok-shardinit" -dir "$STATE/shards" -partitions "$PARTITIONS" >/dev/null
	touch "$STATE/shards/.initialised"
fi
chown -R tok:tok "$STATE/shards"
# After the tables exist, not before: pg_app_role runs while the database is
# empty, so it can only grant on the schema.
pg_grant_app "$PG_PORT" tokenization tok_app
say "schema for $PARTITIONS partitions, shard files laid out"

step "principals"
# Credentials are generated here and the one a source system uses comes from
# estate.sh, so the same string is installed on the source box and nowhere else.
GATEWAY_VAULT_CRED=${GATEWAY_VAULT_CRED:-$(rand_hex 16)}
# The tokenize service's credential is kept once issued: from its file, or
# from the environment file a host installed before the files existed.
if [ -z "${TOKENIZE_STORE_CRED:-}" ] && [ -s "$CONF/tokenize-vault-credential" ]; then
	TOKENIZE_STORE_CRED=$(cat "$CONF/tokenize-vault-credential")
fi
if [ -z "${TOKENIZE_STORE_CRED:-}" ] && [ -r /etc/xogta/custody-runtime.env ]; then
	TOKENIZE_STORE_CRED=$(sed -n "s/^VAULT_CREDENTIAL=//p" /etc/xogta/custody-runtime.env |
		tail -n 1 | sed -e "s/^'\\(.*\\)'\$/\\1/")
fi
TOKENIZE_STORE_CRED=${TOKENIZE_STORE_CRED:-$(rand_hex 16)}
cat >"$CONF/vault-principals.json" <<EOF
{
  "$TOKENIZE_STORE_CRED": {
    "Name": "tokenize-service",
    "Capabilities": ["vault:store"],
    "MaxRows": 1000000, "CDEAttested": true
  },
  "$GATEWAY_VAULT_CRED": {
    "Name": "gateway",
    "Capabilities": ["vault:fetch", "vault:attributes", "vault:attributes:bin"],
    "MaxRows": 1000, "CDEAttested": true
  }
}
EOF
cat >"$CONF/gw-principals.json" <<EOF
{
  "$CUSTODY_SOURCE_CREDENTIAL": {
    "name": "source-system", "capabilities": ["api:batch-tokenize", "api:tokenize", "api:lookup"],
    "max_rows": ${CUSTODY_SOURCE_MAX_ROWS:-1000000},
    "rate_per_second": ${CUSTODY_SOURCE_RATE:-2000000},
    "burst": ${CUSTODY_SOURCE_BURST:-4000000}
  }
}
EOF
cat >"$CONF/gw-upstream.json" <<EOF
{ "tokenize": "unused", "vault": "$GATEWAY_VAULT_CRED" }
EOF
write_secret_env /etc/xogta/custody-creds.env \
	"GATEWAY_VAULT_CRED=$GATEWAY_VAULT_CRED" "TOKENIZE_STORE_CRED=$TOKENIZE_STORE_CRED"
chown tok:tok "$CONF"/*.json
chmod 0600 "$CONF"/*.json

step "services"
# Every credential a service reads is a file of its own in $CONF, mode 0400 and
# owned by tok, and each service is started with -require-secret-files, so a
# credential in a variable or on its command line is refused rather than
# read: a variable can be read back from /proc/<pid>/environ, and a command
# line by anyone who can list processes. The runtime environment file names
# the DSN files and holds nothing secret. A host installed before this had
# the DSN, the secret_ids and the store credential in that file; rewriting it
# here drops them. Nothing is lost: the DSN is rebuilt from custody-pg.env,
# the secret_ids were issued afresh above, and the store credential was
# carried into its file in "principals".
custody_put() {
	(
		umask 077
		printf '%s\n' "$2" >"$CONF/.$1.new"
	)
	chown tok:tok "$CONF/.$1.new"
	chmod 0400 "$CONF/.$1.new"
	mv -f "$CONF/.$1.new" "$CONF/$1"
}
custody_put hmac-secret-id "$HMAC_SID"
custody_put vaultsvc-secret-id "$VAULT_SID"
custody_put tokenize-vault-credential "$TOKENIZE_STORE_CRED"
custody_put tokenize-dsn "$DSN"
custody_put vaultsvc-dsn "$DSN"
write_secret_env /etc/xogta/custody-runtime.env \
	"TOKENIZE_DSN_FILE=$CONF/tokenize-dsn" "VAULT_DSN_FILE=$CONF/vaultsvc-dsn" \
	"VAULT_ADDR=https://127.0.0.1:$VAULT_PORT" "VAULT_CACERT=$TLS/ca.pem" \
	"HMAC_RID=$HMAC_RID" "VAULT_RID=$VAULT_RID"

install_unit xogta-tok-hmacsvc.service <<EOF
[Unit]
Description=xogtatech custody HMAC service (k_index)
After=vault.service xogta-vault-unseal.service
Requires=xogta-vault-unseal.service

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
RuntimeDirectory=tokenization
RuntimeDirectoryMode=0750
ExecStart=$BIN/tok-hmacsvc -socket $RUN/hmac.sock \\
  -vault-addr \${VAULT_ADDR} -vault-ca-cert \${VAULT_CACERT} \\
  -vault-role-id \${HMAC_RID} -vault-secret-id-file $CONF/hmac-secret-id -require-secret-files
Restart=on-failure
RestartSec=5s
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_IPC_LOCK
LimitMEMLOCK=infinity
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$RUN
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

install_unit xogta-tok-vaultsvc.service <<EOF
[Unit]
Description=xogtatech custody vault service (DEK, sealed card numbers)
After=postgresql@$PG_VERSION-custody.service xogta-vault-unseal.service
Requires=xogta-vault-unseal.service

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
Environment=GOGC=$XOGTA_GOGC
ExecStart=$BIN/tok-vaultsvc -addr 127.0.0.1:$VAULTSVC_PORT -admin-addr $THIS_BIND_IP:9465 \\
  -principals $CONF/vault-principals.json \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -vault-addr \${VAULT_ADDR} -vault-ca-cert \${VAULT_CACERT} \\
  -vault-role-id \${VAULT_RID} -vault-secret-id-file $CONF/vaultsvc-secret-id -require-secret-files
Restart=on-failure
RestartSec=5s
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_IPC_LOCK
LimitMEMLOCK=infinity
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

install_unit xogta-tok-tokenize.service <<EOF
[Unit]
Description=xogtatech custody tokenize service
After=xogta-tok-vaultsvc.service xogta-tok-hmacsvc.service
Requires=xogta-tok-vaultsvc.service xogta-tok-hmacsvc.service

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
Environment=GOGC=$XOGTA_GOGC
ExecStart=$BIN/tok-tokenize -addr 127.0.0.1:$TOKENIZE_PORT -admin-addr $THIS_BIND_IP:9466 \\
  -hmac-socket $RUN/hmac.sock -shard-dir $STATE/shards -partitions $PARTITIONS \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -vault-endpoint https://127.0.0.1:$VAULTSVC_PORT \\
  -vault-ca $CONF/ca.pem -vault-client-cert $CONF/tls.crt -vault-client-key $CONF/tls.key \\
  -vault-credential-file $CONF/tokenize-vault-credential -require-secret-files
Restart=on-failure
RestartSec=5s
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE/shards $RUN
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

# The gateway takes no -require-secret-files: it has no such flag, and passing
# one would stop it at startup. It needs none, because it reads no credential
# from a variable or its command line at all: its principals and upstream
# credentials come only from the two files above, mode 0600 and owned by tok.
install_unit xogta-tok-gateway.service <<EOF
[Unit]
Description=xogtatech custody gateway (the only door off this host)
After=xogta-tok-tokenize.service
Requires=xogta-tok-tokenize.service

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
ExecStart=$BIN/tok-gateway -addr $THIS_BIND_IP:$GATEWAY_PORT -admin-addr $THIS_BIND_IP:9464 \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -principals $CONF/gw-principals.json -upstream-credentials $CONF/gw-upstream.json \\
  -tokenize-upstream https://127.0.0.1:$TOKENIZE_PORT \\
  -vault-upstream https://127.0.0.1:$VAULTSVC_PORT \\
  -upstream-ca $CONF/ca.pem -upstream-client-cert $CONF/tls.crt -upstream-client-key $CONF/tls.key
Restart=on-failure
RestartSec=5s
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
EOF

systemctl restart xogta-vault-unseal.service
for s in hmacsvc vaultsvc tokenize gateway; do
	systemctl restart "xogta-tok-$s.service"
	sleep 2
done

step "metrics"
metrics_node
metrics_postgres "postgresql://tok_app:$PG_APP_PASS@localhost:$PG_PORT/tokenization?sslmode=verify-full&sslrootcert=$TLS/ca.pem"

step "firewall"
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "ready"
for probe in 9464:gateway 9465:vaultsvc 9466:tokenize; do
	port=${probe%%:*} name=${probe#*:}
	wait_http "http://$THIS_BIND_IP:$port/ready" 60 ||
		{ journalctl -u "xogta-tok-$name.service" -n 20 --no-pager || true; fail "$name did not become ready"; }
	say "$name ready"
done
pg_prewarm_all "$PG_PORT" tokenization
say "done: custody. Gateway on https://$THIS_BIND_IP:$GATEWAY_PORT (client certificate required)"
