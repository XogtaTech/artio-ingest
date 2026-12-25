#!/bin/sh
# Load the rules that let only root and the store itself reach the store's own
# ports (/etc/xogta/store.nft). The unit of the store runs it before the store
# starts, and its health check every minute: whoever flushes the host's
# firewall, or only a chain of this table, takes the rules away. They are
# loaded every time, not looked for by name.
#
# If they had gone while the store ran, the ports were open to this host's
# users for a while. What somebody put into the store then works until an
# install looks through it again, as after an upgrade (store-close.sh). That is
# logged, and `estate.sh status` says it.
set -u
rules=${STORE_NFT:-/etc/xogta/store.nft} mark=${STORE_CLOSED:-/etc/xogta/object-store.closed}
log=${STORE_LOG:-/var/log/xogta/object-store.log} run=${STORE_RUN:-/run/xogta}
rules_now() { nft list table inet artio_store 2>/dev/null; }

before=$(rules_now)
nft -f "$rules" && after=$(rules_now) && [ -n "$after" ] || { echo "could not load $rules; the object store must not run without it" >&2; exit 1; }
# /run is empty after the host restarts, and then the store has not run yet. And
# one that is not closed is looked through by the next install anyway.
if [ -e "$run/store-fence" ] && [ "$before" != "$after" ] && [ -e "$mark" ]; then
	at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	rm -f "$mark"; printf '%s\n' "$at" >"${mark%.closed}.opened"
	mkdir -p "$(dirname "$log")"
	echo "$at the firewall rules of the object store had gone or were changed; loaded again. Its ports were open to the users of this host until now, and what was put into it works until the next install. Install the target NOW: that looks through the store" | tee -a "$log" >&2
fi
mkdir -p "$run" && : >"$run/store-fence"
