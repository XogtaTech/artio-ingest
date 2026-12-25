#!/bin/sh
# The gate of a standby: it reaches its primary only when that has all it has. With a real
# systemd and real clusters: an older image, both hosts booting, the unit killed, another
# password or certificate, promote and back, and an estate that is upgraded.
#
#   release/estate/test/standby-gate-test.sh
#
# Needs Docker. It works in the box of pair-states-test.sh.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SYSTEMD=yes BOX=standby-gate-box.sh sh "$HERE/pair-states-test.sh"
