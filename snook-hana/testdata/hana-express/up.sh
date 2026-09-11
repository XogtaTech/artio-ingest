#!/bin/sh
# Start SAP HANA Express for the live connector tests.
#
#   ./up.sh
#
# amd64 only; on Apple Silicon this runs under emulation and is slow. See
# README.md in this directory.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
name=snook-hana-express

if [ "$(docker ps -aq -f name="^${name}$")" ]; then
	echo "$name exists already; ./down.sh first, or docker start $name"
	exit 1
fi

# The mount must be somewhere Docker Desktop shares. /tmp is not: a bind mount
# there silently becomes an empty directory inside the VM, and HANA then fails
# with a password file it cannot read rather than with a mount error.
mount="$HOME/.snook-hana-express"
mkdir -p "$mount"
cp "$here/password.json" "$mount/password.json"
chmod 600 "$mount/password.json"

# SAP's documented run command sets kernel.shmmax, shmall and shmmni. None of
# them is passed here, and that is deliberate rather than an omission:
#
#   shmmax, shmall  Docker Desktop's VM already reports 2^64-ish for both,
#                   which is far above SAP's minimum. Setting them to the
#                   documented numbers would lower them.
#   shmmni          this Docker refuses the value outright — "invalid
#                   argument" — and the VM's 4096 cannot be raised from here.
#                   HANA Express starts anyway at this size.
#
# Those numbers are minimums for a bare-metal SUSE host, not requirements of
# the container.
echo "starting $name (several minutes; considerably longer under emulation)"
docker run -d --name "$name" \
	--platform linux/amd64 \
	-p 39013:39013 -p 39017:39017 -p 39041-39045:39041-39045 \
	-p 1128-1129:1128-1129 -p 59013-59014:59013-59014 \
	-v "$mount:/hana/mounts" \
	--ulimit nofile=1048576:1048576 \
	--sysctl net.ipv4.ip_local_port_range='40000 60999' \
	saplabs/hanaexpress:latest \
	--passwords-url file:///hana/mounts/password.json \
	--agree-to-sap-license >/dev/null

echo "waiting for it to report ready (ctrl-c is safe; the container keeps going)"
i=0
while [ $i -lt 180 ]; do
	if docker logs "$name" 2>&1 | grep -q "Startup finished"; then
		echo
		echo "ready."
		echo
		echo "  export SNOOK_HANA_HOST=localhost:39041"
		echo "  export SNOOK_HANA_USER=SYSTEM"
		echo "  export SNOOK_HANA_PASSWORD=HXEHana1"
		echo "  export SNOOK_HANA_TLS=off"
		echo "  go test -run TestLive -v ./..."
		exit 0
	fi
	if [ -z "$(docker ps -q -f name="^${name}$")" ]; then
		echo
		echo "the container stopped. Its last words:"
		docker logs --tail 30 "$name" 2>&1 | sed 's/^/  /'
		exit 1
	fi
	printf '.'
	sleep 10
	i=$((i + 1))
done

echo
echo "still not ready after 30 minutes. docker logs $name"
exit 1
