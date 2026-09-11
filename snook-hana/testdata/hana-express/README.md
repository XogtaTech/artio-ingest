# Testing against a real SAP HANA

`go test ./...` proves contract conformance against a scripted
`database/sql` driver. It cannot prove that HANA behaves as the stub does —
the wire protocol, the DSN as go-hdb parses it, and HANA's own type names all
sit past where a stub can reach. This directory starts a real one.

## What you need

SAP HANA Express Edition, free for up to 32 GB of data, on Docker. It is
**amd64 only**: SAP publishes no arm64 image and does not support HANA on ARM.
On Apple Silicon it runs under emulation, slowly, and is not something SAP will
help with. Treat a green run here as evidence and a red one as inconclusive
until it has been repeated on amd64.

Needs roughly 8 GB of memory given to Docker and 10 GB of disk.

## Start it

```sh
./up.sh
```

Then, once it reports ready — which takes several minutes the first time, and
considerably longer under emulation:

```sh
export SNOOK_HANA_HOST=localhost:39041
export SNOOK_HANA_USER=SYSTEM
export SNOOK_HANA_PASSWORD=HXEHana1
export SNOOK_HANA_TLS=off
go test -run TestLive -v ./...
```

`./down.sh` removes the container and its volume.

## Why the password is in a file

HANA Express takes its master password from a JSON file mounted into the
container, not from an environment variable, which is the one thing about this
setup that is better than the alternative: an environment variable is visible
in `docker inspect` and in the process table for the life of the container.

The password below is the SAP documentation's own example and this instance
holds nothing. Do not reuse it anywhere that matters.
