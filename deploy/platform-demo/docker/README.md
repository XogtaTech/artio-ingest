# The platform demo in one container

Everything the demo needs is in one image: the Artio tools, Artio Orchestra,
the authoring and ETL consoles, the source databases and the lake, started
by one command.

## The one command

On a Mac, on Linux and in a WSL 2 terminal:

    curl -fsSL https://downloads.xogtatech.com/demo.sh | sh

On Windows, in PowerShell:

    irm https://downloads.xogtatech.com/demo.ps1 | iex

It looks at what the demo needs first: something that runs containers, with enough
memory and disk. Docker's free engine, Podman, Rancher Desktop, Colima and Docker Desktop
will do. What is missing it installs or starts once you have said yes, and never Docker
Desktop, whose licence larger companies pay for; your system asks for an administrator's
password itself where that takes one. On a Mac it needs neither an administrator nor Homebrew:
the demo gets a small Linux machine of its own, in one folder (`~/.artio-demo`). Then it looks for ports that something else
uses, takes free ones instead, and starts the quickest run. `| sh -s -- stop` ends it, and
`| sh -s -- remove` takes away all of it; in PowerShell set `$env:ARTIO_DEMO='stop'` or
`'remove'` first. The two scripts are `demo.sh` and `demo.ps1` in
[xogtatech/artio](https://github.com/xogtatech/artio); read them before you run them, if you like.

The same with Docker alone, when it is there:

    docker run --rm --privileged -v /var/run/docker.sock:/var/run/docker.sock ghcr.io/xogtatech/artio-demo

This hands the start program (`launch.sh`) the machine's Docker, with which it starts the
demo in a container beside it. Below is that container by itself, for
whoever wants to give every setting. Docker is:

- **Mac**: Docker Desktop, or Colima (`colima start --cpu 4 --memory 12 --disk 120`).
- **Windows**: Docker Desktop with the WSL 2 engine, or Docker Engine inside
  WSL 2.
- **Linux**: Docker Engine.

Give Docker at least 12 GB of memory, and disk for the images the demo's own
engine pulls inside the container: about 8.5 GB for the quickest run below,
about 37 GB with every source on an x86-64 machine, and room for the data on
top. It runs at most about 8 GB of them at once.

## Run it

    docker run --privileged --name artio-demo -v artio-demo-docker:/var/lib/docker \
      -p 127.0.0.1:5173:5173 -p 127.0.0.1:5174:5174 -p 127.0.0.1:5175:5175 \
      -p 127.0.0.1:3000:3000 -p 127.0.0.1:3001:3001 \
      ghcr.io/xogtatech/artio-demo

The image is `ghcr.io/xogtatech/artio-demo`, for x86-64 and Arm (Apple
silicon) alike, about 1.6 GB to download. `latest` is the current release,
`<version>` a given one, and `edge` follows `main`. Every one of them was
built and then ran the demo below, in CI, before it was published.

(On Windows, in PowerShell, put the same command on one line.) Options after
the image name choose what runs ([Choices](#choices)); add
`--accept-db2-licence` to include Db2, which accepts IBM's licence for its
driver.

It then runs the whole demo with no questions: two business days of the
retail bank, the EHR and bank sets onboarded through the authoring console
from every source kind this machine can run, Artio DR, and the evidence. It
prints a summary of every step and where the consoles are, and leaves the
estate up until the container is stopped:

| Console | Address |
|---|---|
| Authoring (Artio Ingest) | http://localhost:5173 |
| Artio Orchestra | http://localhost:5174 |
| ETL editor | http://localhost:5175 |
| Grafana | http://localhost:3000 |
| Lineage (Marquez) | http://localhost:3001 |

In the Orchestra console enter `retail-banking` under Project and press Apply:
that is where the demo's jobs and runs are.

At its end the demo prints one customer and one card payment as the bank has
them and as they are in the lake, and what is left of the customer's name once
their key has been destroyed.

`docker stop artio-demo` brings the estate down. To run it again:
`docker rm -f artio-demo`, then the same `docker run`; the volume keeps the
images the demo pulled, so a second run skips those downloads. To remove
everything, also `docker volume rm artio-demo-docker` and `docker rmi
ghcr.io/xogtatech/artio-demo`.

## Choices

Every choice is an option after the image name, made before it starts; the
run asks nothing after that:

- `--accept-db2-licence`: build artio-extract with IBM's Db2 driver, which
  means accepting IBM's licence for it. Without it, the Db2 source kind is
  left out, and the summary says so.
- `--sources KINDS`: the databases the EHR and bank sets are onboarded
  from, comma-separated, out of `sqlite postgres mysql mariadb oracle
  sqlserver db2 sybase hana mongodb`; `all` (the default) or `none`. Each
  database's image is pulled only if it is chosen, so leaving the large ones
  out is the biggest saving on a first run: Sybase ASE is about 9 GB, SAP
  HANA 6.5, Db2 5.5, SQL Server 2, MongoDB 1.3, MySQL 1.1, MariaDB 0.5. The
  retail bank's own day (its core database, Postgres, Kafka, the mainframe
  feed) always runs. Its core database is Oracle when `oracle` is chosen
  (as with `all`) and Postgres otherwise, so a list without `oracle` never
  downloads Oracle.
- `--sets SETS`: which onboarding sets run on those databases: `ehr`,
  `bank` (the default is both) or `none`. The bank set is the quicker.
- `--customers N` (100000), `--days N` (2).

The quickest run, every part still shown (about 15 minutes from an empty
Docker cache, on x86-64 and on Arm alike):

    docker run ... ghcr.io/xogtatech/artio-demo --sources postgres --sets bank --days 1 --customers 10000

A choice that cannot be honoured is refused before anything starts: an
unknown database, `db2` without `--accept-db2-licence`, `hana` on Apple
silicon.

SAP HANA express runs only on an x86-64 machine; on Apple silicon it is left
out the same way. Db2 and Sybase ASE are published for x86-64 only as well, but
run under emulation: Docker Desktop has it, and with Colima it has to be set up
once (`docker run --privileged --rm tonistiigi/binfmt --install amd64`). Without
it they are left out, and the demo says so. Everything else, the quickest run
with all of it, needs no emulation.

## Ports

Only the five consoles are published, on the machine's loopback. If one of
those ports is taken, publish it on another and tell the demo the number,
the same number on both sides (the consoles link to each other by it):

    -e ARTIO_INGEST_UI_PORT=15173 -p 127.0.0.1:15173:15173

The other names are `ARTIO_ORCHESTRA_UI_PORT`, `ARTIO_ETL_UI_PORT`,
`ARTIO_GRAFANA_PORT` and `ARTIO_MARQUEZ_WEB_PORT`. Every other service listens
inside the container only, so nothing else on the machine can collide with it.

## Why --privileged

The demo starts and stops its databases as it goes (it fits a 14 GB estate
into 8 GB by running only what each phase needs), and it does that with a
Docker engine of its own inside the container. Running an engine inside a
container needs `--privileged`. Nothing it starts is published beyond the
five ports above.

`--privileged` is there only to orchestrate Docker in Docker. Artio itself
needs none of it: its images run as non-root users with no added privileges.
Run the demo with Colima or any other Docker engine through `run-all.sh`
([../README.md](../README.md)), or Artio on Kubernetes or your own cluster,
and no container is privileged.

This image is built for the demo's synthetic data on a machine you can
dispose of afterwards, with no real cloud credentials on it. A pilot runs
Artio's own images instead — each component in its own non-root container,
with its own manifests and least-privilege credentials.

## Build it

To build the image yourself instead, from the root of the full-source
download, or a clone with its submodules:

    docker build -f artio-ingest/deploy/platform-demo/docker/Dockerfile -t artio-demo .
