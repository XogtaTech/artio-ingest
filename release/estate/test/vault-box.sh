#!/bin/sh
# The box that vault-data-test.sh and pair-states-test.sh work in: sourced by both.
set -u
export DEBIAN_FRONTEND=noninteractive HOME=/root PG_VERSION=17 PG_BASEBACKUP_TRIES=3 PG_KEEP_TRIES=10
E=/estate B=/usr/local/bin fails=0
# The Postgres that estates run, from the archive they install it from.
(apt-get update -q; apt-get install -yq --no-install-recommends curl ca-certificates gnupg postgresql-common
	curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /usr/share/keyrings/pgdg.gpg
	echo 'deb [signed-by=/usr/share/keyrings/pgdg.gpg] https://apt.postgresql.org/pub/repos/apt noble-pgdg main' >/etc/apt/sources.list.d/pgdg.list; apt-get update -q
	 sed -i 's/^#*create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf
	apt-get install -yq --no-install-recommends postgresql-$PG_VERSION openssl jq python3) >/tmp/apt.log 2>&1 || { tail -5 /tmp/apt.log; exit 1; }
useradd -r keyvault 2>/dev/null; mkdir -p /var/lib/keyring /etc/xogta/tls /etc/xogta/keyring /srv/pg /work /opt/xogta/release /opt/xogta/keyring/current/role
cp $E/lib.sh /opt/xogta/keyring/current/role/
(
	cd /etc/xogta/tls || exit
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ca -keyout ca.key -out ca.pem
	openssl req -newkey rsa:2048 -nodes -subj /CN=h -keyout host.key -out h.csr
	printf 'subjectAltName=IP:127.0.0.1,IP:127.0.0.2,IP:127.0.0.3,DNS:localhost\n' >x
	openssl x509 -req -in h.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile x -out host.crt
) 2>/dev/null
# Which of the two hosts this is, ssh says. Neither is 127.0.0.1, which to estate.sh
# means a pair that shares a host.
cat >/etc/xogta/estate.conf <<'X'
THIS_BIND_IP=${FAKE_HOST:-127.0.0.2}
KEYRING_STANDBY_IP=127.0.0.3
STANDBY_OF=keyring STANDBY_PRIMARY_IP=127.0.0.2 STANDBY_PG_PORT=5433
PG_VERSION=17
X
printf 'KEYRING_REPL_PASS=pw\nARTIO_KEYRING_API_TOKEN=t\n' >/etc/xogta/secrets.env
cat >/work/estate.inventory <<'X'
ESTATE_NAME=t
VERSION=1
ARCH=arm64
SSH_USER=root
TRANSPORT=vlan
PRIVATE_CIDR=127.0.0.0/24
HOSTS="
kr    keyring 127.0.0.2 127.0.0.2
kr-sb standby 127.0.0.3 127.0.0.3 STANDBY_OF=keyring STANDBY_PG_PORT=5433
"
X
cat >$B/ssh <<'X'
#!/bin/sh
for a in "$@"; do last=$a; case $a in root@*) h=${a#root@} ;; esac; done
[ "$h" != "$(cat /tmp/unreachable 2>/dev/null)" ] || exit 255
# /tmp/quiet, "<host> <what it is asked>": that host does not answer this once,
# or once for each such line.
if [ -e /tmp/quiet ]; then
	read -r qh qa </tmp/quiet
	case "$h $last" in "$qh "*"$qa"* ) sed -i 1d /tmp/quiet; [ -s /tmp/quiet ] || rm /tmp/quiet; cat >/dev/null; exit 255 ;; esac
fi
FAKE_HOST=$h PATH=${PATH#/operator:}; export FAKE_HOST PATH
# /tmp/at-up and /tmp/at-promote are run before a side is asked for that.
for at in up promote; do case "$last" in *"ACT=$at "* ) [ ! -e /tmp/at-$at ] || { mv /tmp/at-$at /tmp/at-now; sh /tmp/at-now >/tmp/at-now.said 2>&1; } ;; esac; done
# /tmp/cut: the two hosts answer the operator, and not each other.
[ ! -e /tmp/cut ] || last=$(printf '%s\n' "$last" | sed '/ACT=reach/s/PEER=[^ ]*/PEER=240.0.0.1/')
# On one of the two a login prints something before every answer, unless /tmp/no-greeting.
[ -e /tmp/no-greeting ] || case $h/$last in 127.0.0.3/*ANSWER=* ) echo "Welcome. 3 updates can be applied." ;; esac
case $last in *WANT=*) cat >/dev/null; echo ok; exit ;; esac # verify's look at the secrets, which both hosts share here
exec sh -c "$last"
X
printf '#!/bin/sh\necho 200\n' >$B/curl
# Where the box has a systemd, Postgres is its business, as on a host. The rest is stubs.
# /tmp/at-fence is run when the services are stopped, for what happens at that moment.
printf '#!/bin/sh\ncase "$*" in *postgresql@* | *standby-gate@* | daemon-reload ) [ ! -d /run/systemd/system ] || exec /usr/bin/systemctl "$@" ;; esac\ncase $1 in is-active ) exit 3 ;; stop ) [ ! -e /tmp/at-fence ] || { sh /tmp/at-fence; rm /tmp/at-fence; } ;; esac\nexit 0\n' >$B/systemctl
printf '#!/bin/sh\nexit 0\n' >$B/ssh-keyscan
printf '#!/bin/sh\necho "$*" >>/tmp/journal\n' >$B/logger; printf '#!/bin/sh\necho "$*" >>/tmp/timers\n' >$B/systemd-run
# Starting a cluster that is up is no error where systemd does it.
cat >$B/pg_ctlcluster <<'X'
#!/bin/sh
rc=0; /usr/bin/pg_ctlcluster "$@" || rc=$?
[ "$rc" != 2 ] || [ "$3" != start ] || rc=0
exit $rc
X
# With /tmp/no-psql, psql has no connection; with /tmp/no-waldump, pg_waldump ends early, and
# with /tmp/no-lsclusters there is no list. With /tmp/no-promote a promotion has no effect, and with
# /tmp/no-checkpoint one that was promoted makes none. /tmp/after-promote becomes /tmp/quiet then, and
# /tmp/at-checkpoint is run before it is asked for its checkpoint.
cat >$B/su <<'X'
#!/bin/sh
case "$*" in
*pg_promote* )
	[ ! -e /tmp/no-promote ] || { echo f; exit; }
	rc=0; /usr/bin/su "$@" || rc=$?; [ ! -e /tmp/after-promote ] || mv /tmp/after-promote /tmp/quiet; exit $rc ;;
*timeline_id*pg_walfile_name* ) [ ! -e /tmp/at-checkpoint ] || { mv /tmp/at-checkpoint /tmp/at-now; sh /tmp/at-now >/tmp/at-now.said 2>&1; } ;;
esac
[ ! -e /tmp/no-checkpoint ] || case "$*" in *timeline_id*pg_walfile_name* ) echo "1 2"; exit ;; *psql*CHECKPOINT* ) echo "ERROR:  checkpoint request failed" >&2; exit 1 ;; esac
case "$*" in *psql* ) [ ! -e /tmp/no-psql ] || { echo "FATAL:  sorry, too many clients already" >&2; exit 2; } ;; esac
exec /usr/bin/su "$@"
X
printf '#!/bin/sh\n[ ! -e /tmp/no-lsclusters ] || { echo "perl: cannot open shared object file" >&2; exit 127; }\nexec /usr/bin/pg_lsclusters "$@"\n' >$B/pg_lsclusters
W=/usr/lib/postgresql/$PG_VERSION/bin/pg_waldump
R=/usr/local/lib/pg_waldump; mkdir -p /usr/local/lib; [ -e $R ] || mv $W $R
printf '#!/bin/sh\n[ ! -e /tmp/no-waldump ] || { %s "$@" 2>/dev/null | head -n 1; echo "pg_waldump: error: could not read file: Input/output error" >&2; exit 1; }\nexec %s "$@"\n' $R $R >$W; chmod 755 $W
# The primary's role gives a standby ten minutes to attach; here, one that was refused.
. /test/cut.sh; CUT_NOTHING=/tmp/cut-nothing
part() { cut_out "$E/roles/$1/setup.sh" "$2" "$3" | sed -e '$d' -e 's/"$PG_PORT" 300/"$PG_PORT" 20/'; }
{
	echo 'set -eu; here=/estate; . /estate/lib.sh; . /etc/xogta/estate.conf; . /etc/xogta/secrets.env'
	echo 'TLS=/etc/xogta/tls PG_PORT=5432 PG_STANDBY_PORT=5433 PG_REPL_PASS=pw STATE=/var/lib/keyring ENVFILE=/etc/xogta/keyring.env KEYRING_POOL_MAX_CONNS=8'
	echo 'pg_numa_interleave() { :; }; . /test/pg-tune-stub.sh'
	grep '^vault_opening keyring' $E/roles/keyring/setup.sh
	part keyring '^ensure_user keyvault' '^# Before anything is touched'
	part keyring '^primary_at=' '^# 2. The env file'
	echo 'echo >"$ENVFILE"'
	grep '^vault_opens keyring' $E/roles/keyring/setup.sh
} >/tmp/keyring.sh
{
	echo 'set -eu; here=/estate; . /estate/lib.sh; . /etc/xogta/estate.conf; REPL_PASS=pw PRIMARY_PORT=5432 PORT=5433; pg_numa_interleave() { :; }; . /test/pg-tune-stub.sh'
	part standby '^step "base backup"' '^say "done: standby of'
} >/tmp/standby.sh
[ ! -s $CUT_NOTHING ] || { cat $CUT_NOTHING; exit 1; }
cat >/opt/xogta/release/install.sh <<'X'
echo "$2" >>/tmp/installed
sh "/tmp/$2.sh" || exit
[ "$2" != keyring ] || [ ! -e /tmp/after-install ] || mv /tmp/after-install /tmp/quiet
X
chmod +x $B/*
q() { su postgres -c "psql -p $1 -d keyring -qtAc \"$2\"" 2>/dev/null; }
rows() { q "$1" 'SELECT count(*) FROM subject' || true; }
# BWK_AWK=yes: the operator's side with the awk that macOS has. The hosts keep theirs.
if [ -n "${BWK_AWK:-}" ]; then apt-get install -yq --no-install-recommends original-awk >/dev/null 2>&1; mkdir -p /operator; ln -sf "$(command -v original-awk)" /operator/awk; /operator/awk 'BEGIN { exit 0 }' || exit 1; fi
estate() { : >/tmp/installed; (cd /work && VERIFY_WAIT=${VERIFY_WAIT:-0} PATH="${BWK_AWK:+/operator:}$PATH" sh $E/estate.sh "$@") >/tmp/out 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; tail -n 8 /tmp/out | sed 's/^/     /'; fails=$((fails + 1)); }
must() { "$@" || { bad "$*"; exit 1; }; }
drop() { for c in "$@"; do pg_ctlcluster $PG_VERSION "$c" stop -m immediate >/dev/null 2>&1; pg_dropcluster --stop $PG_VERSION "$c" 2>/dev/null; rm -rf /srv/pg/postgresql/*/"$c" /srv/pg/postgresql/*/"$c".stale-* /var/lib/postgresql/*/"$c".stale-* "/etc/postgresql/$PG_VERSION/$c"; done; }
# A pair with 100 rows, by the installer itself.
fresh() {
	drop keyring keyring_standby; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env
	mkdir -p /work/estate-state; must estate install
	q 5432 'CREATE TABLE subject (id int); INSERT INTO subject SELECT generate_series(1, 100); GRANT ALL ON subject TO keyvault_app'
}
# refused <what> <words> <command>...: with both databases as they were and nothing
# run on a host.
refused() {
	what=$1 words=$2 was="$(rows 5432)/$(rows 5433)"; shift 2
	if estate "$@"; then bad "$what: it went through, with rows $was before and $(rows 5432)/$(rows 5433) after"; return; fi
	[ "$(rows 5432)/$(rows 5433)" = "$was" ] || { bad "$what: rows were $was and are $(rows 5432)/$(rows 5433)"; return; }
	[ ! -s /tmp/installed ] || { bad "$what: roles were run: $(xargs </tmp/installed)"; return; }
	grep -q -- "$words" /tmp/out && ok "$what" || bad "$what: refused without saying '$words'"
}
again() { if estate install && [ "$(rows 5432)/$(rows 5433)" = "$1" ]; then ok "$2"; else bad "$2: rows $(rows 5432)/$(rows 5433)"; fi; }

