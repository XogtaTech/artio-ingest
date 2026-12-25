#!/bin/sh
# estate-state/<host>/vault-operator.env can be all that opens a Vault, or a backup of one. A
# new Vault's never takes its place: the one before stays beside it.
#
#   release/estate/test/operator-file-test.sh
#
# Needs sh. ssh is a stand-in.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
sed '/^case ${1:-} in$/,$d' "$HERE/../estate.sh" >"$T/estate-part.sh"
mkdir -p "$T/bin" "$T/state/cu"; K="$T/state/cu/vault-operator.env"; fails=0
# The host has the handoff in $T/handoff.
cat >"$T/bin/ssh" <<X
#!/bin/sh
for a in "\$@"; do last=\$a; done
case \$last in "test -s"* ) [ -s "$T/handoff" ] ;; "cat "* ) cat "$T/handoff" ;; "rm -f"* ) rm -f "$T/handoff" ;; esac
X
chmod +x "$T/bin/ssh"
made() { printf "VAULT_UNSEAL_KEY='%s'\nVAULT_INSTALLER_ROLE_ID='%s'\nVAULT_INSTALLER_SECRET_ID='%s'\n" "$1" "$2" "$2"; }
collect() { PATH="$T/bin:$PATH" STATE="$T/state" sh -c '. "$1"; STATE=$2; SSH_USER=root; public=host; collect_vault_handoff cu host' sh "$T/estate-part.sh" "$T/state" >"$T/out" 2>&1; }
older() { find "$T/state/cu" -name 'vault-operator.env.*'; }
ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; sed 's/^/     /' "$T/out"; ls "$T/state/cu"; fails=$((fails + 1)); }
made one a >"$T/handoff"; collect && grep -q "KEY='one'" "$K" && [ -z "$(older)" ] && ok "the first Vault's" || bad "the first"
echo "NOTE='mine'" >>"$K"; made one b >"$T/handoff"; collect && grep -q "SECRET_ID='b'" "$K" && grep -q "NOTE='mine'" "$K" && [ -z "$(older)" ] && ok "another credential of the same Vault takes the place of the old one" || bad "another credential"
cp "$K" "$T/was"; made two c >"$T/handoff"
if collect && grep -q "KEY='two'" "$K" && ! grep -q "NOTE\|'b'" "$K" && [ "$(older | wc -l)" -eq 1 ] && cmp -s "$T/was" "$(older)" && grep -q "another Vault than the one before. What opens that one is in $(older)" "$T/out"; then
	ok "another Vault's: the one before stays whole beside it, and it says where"; else bad "another Vault's"; fi
[ ! -e "$T/handoff" ] && ok "  and the host's copy is gone" || bad "the handoff stays"
sleep 1; made three d >"$T/handoff"; collect && [ "$(older | wc -l)" -eq 2 ] && ok "  so does the next one" || bad "a third Vault"
[ "$fails" = 0 ] || exit 1
