#!/bin/sh
# A power cut leaves a vault host with whole files. A certificate that had been copied
# and not synced came back empty, and the vault stayed down.
#
# 1. put_file syncs a file before it takes the old one's place, and the directory after.
# 2. Nothing else in lib.sh, the vaults' roles or what promote runs writes a file that
#    a host needs: a line that does is a failure, unless it is in the list below.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$HERE/cut.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir "$T/bin"
printf '#!/bin/sh\necho "sync $*" >>"%s/log"\n' "$T" >"$T/bin/sync"
printf '#!/bin/sh\necho "mv" >>"%s/log"; exec /bin/mv -f "$2" "$3"\n' "$T" >"$T/bin/mv"
chmod +x "$T/bin/sync" "$T/bin/mv"
(PATH=$T/bin:$PATH; . "$HERE/../lib.sh"; echo old >"$T/f"; echo new | put_file "$T/f" 0600)
want="sync $T/.f.X mv sync $T"
[ "$(sed 's#/.f.[A-Za-z0-9]*$#/.f.X#' "$T/log" | paste -sd' ' -)" = "$want" ] && [ "$(cat "$T/f")" = new ] && ok "put_file: the file, the rename, the directory" || bad "put_file: $(paste -sd' ' "$T/log")"
(PATH=$T/bin:$PATH; . "$HERE/../lib.sh"; half() { echo half; return 1; }; put_output "$T/f" 0600 "" half) >/dev/null 2>&1 && bad "a command that fails is taken" || { [ "$(cat "$T/f")" = new ] && ok "put_output: what a failing command prints does not take the file's place" || bad "half a file took its place"; }
if command -v stat >/dev/null && stat -c %a "$T/f" >/dev/null 2>&1; then
	(PATH=$T/bin:$PATH; . "$HERE/../lib.sh"; chown() { :; }; echo more | add_to_file "$T/f")
	[ "$(paste -sd' ' "$T/f")/$(stat -c %a "$T/f")" = "new more/600" ] && ok "add_to_file keeps what was there, and its mode" || bad "add_to_file"
	ln -s "$T/f" "$T/link"; echo mine >"$T/g"
	(PATH=$T/bin:$PATH; . "$HERE/../lib.sh"; chown() { :; }; copy_file "$T/g" "$T/link" 0600 "$(stat -c %U:%G "$T/g")")
	[ ! -L "$T/link" ] && [ "$(cat "$T/link")" = mine ] && ! grep -q mine "$T/f" && ok "copy_file writes to no file that a link names" || bad "copy_file followed a link"
fi

# A vault opens after one sync of the whole host, which no package step stands in for: on a
# host that has all packages already, nothing else flushes what the install wrote.
: >"$T/log"; mkdir -p "$T/etc"; : >"$T/etc/opening-keyring"
sed "s#/etc/xogta#$T/etc#g" "$HERE/../lib.sh" >"$T/lib.sh"
printf '#!/bin/sh\necho "sync $* $([ -e "%s/etc/opening-keyring" ] && echo marked)" >>"%s/log"\n' "$T" "$T" >"$T/bin/sync"
(PATH=$T/bin:$PATH; . "$T/lib.sh"; pkg_install() { echo package >>"$T/log"; }; vault_opens keyring) >/dev/null
[ "$(paste -sd, "$T/log")" = "sync  marked,sync $T/etc " ] && [ ! -e "$T/etc/opening-keyring" ] && ok "vault_opens: the whole host is synced, then the mark goes, and no package is involved" || bad "vault_opens did: $(paste -sd, "$T/log")"
for r in keyring:xogta-artio-keyringd custody:xogta-tok-; do
	# But the hmacsvc that the k_index is proved with: it is asked by the install alone. And a tokenize that systemd is starting just then: of a vault in use.
	n=$(sed 's/^[[:space:]]*#.*//' "$HERE/../roles/${r%%:*}/setup.sh" | grep -v 'restart xogta-tok-prove[.]service\|is-active xogta-tok-tokenize[.]service.*!= activating []] ||' | awk -v unit="${r#*:}" '
		/^vault_opens / { opened = NR; next }
		!opened && /systemctl (re)?start/ && index($0, unit) { print "starts before it: " $0 }
		opened && /pkg_install|metrics_|fw_apply|pg_move_datadir|pg_create|keyring_put|custody_put|install_unit|unit_new|units_in|put_file "?\/etc\/(postgresql|systemd)/ { print "after it: " $0 }
		END { if (!opened) print "never opens" }')
	[ -z "$n" ] && ok "${r%%:*}: nothing starts before the sync, and nothing the vault needs is written after it" || bad "${r%%:*}: $n"
done

# What is written in some other way, and why that is no harm.
cat >"$T/allowed" <<'X'
lib.sh: /etc/docker/daemon.json
lib.sh: >"$conf.strip"
lib.sh: /etc/apt/sources.list.d/
lib.sh: >"$passfile"
lib.sh: >"$lk_pass"
lib.sh: >"$lk_pass.err"
lib.sh: /tmp/basebackup.err
lib.sh: >"$sw_dir/err"
lib.sh: /etc/prometheus/prometheus.yml
lib.sh: /usr/local/bin/prom
lib.sh: /etc/grafana/
lib.sh: ln -sfn "$new" "$old"
lib.sh: ln -sfn "$place" "$data"
lib.sh: "/etc/systemd/system/$ui_u.new"
lib.sh: "$XOGTA_INSTALL_DIR/current.new"
lib.sh: ln -s "$ws_f" "$ws_dir/
lib.sh: >"$as_tmp"
lib.sh: >"$(gate_file "$1").new"
lib.sh: mv -f "$(gate_file "$1").new"
lib.sh: cp -a "$old" "$new.moving"
lib.sh: mv -T "$new.moving" "$new"
lib.sh: mv -T "$old" "$old.moved"
lib.sh: mv -T "$clone" "$place"
lib.sh: mv -T "$place" "$place.stale-
lib.sh: mv -T "$sa_data" "$sa_data.stale-
lib.sh: mv -T "$1" "$rc_to"
lib.sh: "$1/$FORK_KEPT/
lib.sh: >>"$ta_all"
lib.sh: mv "$new" "$stale"
lib.sh: mv -fT "$po_new" "$po_to"
lib.sh: "$@" >"$po_new"
lib.sh: /sys/kernel/mm/transparent_hugepage/
lib.sh: sort { $a <=> $b } keys
lib.sh: >"$_ks_dir/$_ks_i"
custody: /etc/apt/sources.list.d/hashicorp.list
custody: estate-state/<host>/vault-operator.env
keyring-kms: mv -f "$KMS_STATE" "$KMS_STATE.undone"
custody-kms: mv -f "$KMS_STATE" "$KMS_STATE.undone"
custody-kms: >"$DSN"
custody-kms: >"$READER"
custody: >"$OPEN_HCL"
custody: >"$OPENED"
custody: >"$prove_log" 2>&1
custody: -exec mv -t "$aside"
lib.sh: /etc/grafana/grafana.ini
lib.sh: 10-xogta-quiet.conf
lib.sh: /security.toml
lib.sh: cat >"$2" <<EOF
lib.sh: $KDS/
lib.sh: >"${KDA:-$KDS}/
lib.sh: mv "$KD/login.new.pub"
lib.sh: "$kd_out/
lib.sh: as_owner_of "$po_dir" sh -c
lib.sh: >"$pi_log" 2>&1
lib.sh: >"$cs_err" 2>&1
lib.sh: >"$ts_log" 2>&1
custody: >"$st_sql"
lib.sh: >"$aj_f"
keyring: >"$index_log" 2>&1
lib.sh: cp "$f" "$f.new"
lib.sh: cp "$1" "$ko_d/copy"
lib.sh: mv -fT "$ko_d/copy" "$1"
lib.sh: cp -a --parents "$@" "$to"
lib.sh: >"$sw_err" 2>&1
X
# A daemon's own setting that is made again, a package list, a password file that lives
# for one command, a kernel switch, a word in a message, a scrape configuration on the control host, the object store's settings on the target, and directories that are
# moved whole, and synced before they get their name or, for wrapped keys and a KMS
# identity, before they are what the vault uses. What a run of the keyring's day writes is its own, and
# begins anew the next day; its result is synced before it gets its name.
scan() { # scan <name> <file>; /run is memory
	sed -e 's/^[[:space:]]*#.*//' "$2" | grep -nE '(^|[^0-9&>])>>? *"?(\$|/)|(^|[;&|[:space:]])(cp|mv|tee|ln) |install -[om]|sed -i' |
		grep -vE '> *"?/(dev/null|run/)|install -d' | while IFS= read -r l; do
		known=no
		while IFS= read -r a; do
			[ "${a%%: *}" = "$1" ] || continue
			case $l in *"${a#*: }"* ) known=yes ;; esac
		done <"$T/allowed"
		[ "$known" = yes ] || echo "$1:$l"
	done
}
cut_out "$HERE/../estate.sh" "^PROMOTE_SCRIPT='" "^'" >"$T/promote"
found=$(scan lib.sh "$HERE/../lib.sh"; for r in keyring custody standby; do scan "$r" "$HERE/../roles/$r/setup.sh"; done; for r in keyring custody; do scan "$r-kms" "$HERE/../roles/$r/key-custody.sh"; done; scan promote "$T/promote")
[ -z "$found" ] && ok "no other line writes a file on a vault's hosts" || { bad "written in another way than with put_file:"; echo "$found"; }
[ "$fails" = 0 ]
