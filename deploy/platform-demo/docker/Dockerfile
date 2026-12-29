# syntax=docker/dockerfile:1.7
#
# The whole Artio platform demo in one image: the only thing a machine needs
# is Docker. Built from the root of the full-source download (or a clone with
# its submodules), where every part sits side by side:
#
#   docker build -f artio-ingest/deploy/platform-demo/docker/Dockerfile -t artio-demo .
#
# and run, as README.md beside this file says:
#
#   docker run --privileged --name artio-demo -v artio-demo-docker:/var/lib/docker \
#     -p 127.0.0.1:5173:5173 -p 127.0.0.1:5174:5174 -p 127.0.0.1:5175:5175 \
#     -p 127.0.0.1:3000:3000 -p 127.0.0.1:3001:3001 artio-demo [run-all options]
#
# The estate's services run in a Docker engine of the container's own
# (Docker-in-Docker, hence --privileged): every path the demo binds is the
# container's, and no port of the machine is used but the five consoles
# published above. Everything setup.sh would make on a tester's machine (the
# tools, the Python environments, the consoles' packages, the browsers, the
# classifier's model) is made here, once, when the image is built.
FROM ubuntu:24.04

ARG GO_VERSION=1.26.12
ARG NODE_MAJOR=22
ENV DEBIAN_FRONTEND=noninteractive \
    PATH=/usr/local/go/bin:/root/.artio/bin:$PATH \
    GOTOOLCHAIN=local \
    LANG=C.UTF-8

# The base: the shell tools the demo's scripts call, Python, a C toolchain (the
# Db2 build of artio-extract is cgo), and Docker Engine with its Compose plugin.
# A package index fetched while Ubuntu's mirror is syncing fails with "File
# has unexpected size ... Mirror sync in progress?"; it passes a minute later.
# So each index fetch is tried up to five times, 20 s apart, on top of apt's
# own per-file retries.
# The appliance follows Ubuntu noble and Docker's noble repository as they
# are on the day it is built; pinning each package would break the build at
# the next point release without making the demo any safer.
# hadolint ignore=DL3008
RUN set -e; \
    update() { n=1; until apt-get -o Acquire::Retries=3 update; do \
      [ $n -ge 5 ] && return 1; echo "apt-get update failed ($n of 5); again in 20 s"; n=$((n + 1)); sleep 20; done; }; \
    update && apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      ca-certificates curl gnupg git unzip xz-utils openssl tini procps iproute2 lsof \
      python3 python3-venv python3-pip build-essential iptables \
    && install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL --retry 5 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list \
    && update && apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin \
    && rm -rf /var/lib/apt/lists/*

# Go and Node.js from their publishers, checked against the published sums.
# pipefail, so a failed download of the sums fails the check, not just the
# last command in the pipe.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eu; arch=$(dpkg --print-architecture); \
    curl -fsSLO "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz"; \
    curl -fsSL "https://go.dev/dl/?mode=json&include=all" | python3 -c "import json,sys; f='go${GO_VERSION}.linux-${arch}.tar.gz'; print(next(x['sha256'] for r in json.load(sys.stdin) for x in r['files'] if x['filename']==f) + '  ' + f)" | sha256sum -c -; \
    tar -C /usr/local -xzf "go${GO_VERSION}.linux-${arch}.tar.gz"; rm "go${GO_VERSION}.linux-${arch}.tar.gz"; \
    case $arch in amd64) n=x64 ;; arm64) n=arm64 ;; esac; \
    f=$(curl -fsSL "https://nodejs.org/dist/latest-v${NODE_MAJOR}.x/SHASUMS256.txt" | awk -v n="linux-$n.tar.xz" '$2 ~ n"$" {print $2}'); \
    curl -fsSLO "https://nodejs.org/dist/latest-v${NODE_MAJOR}.x/$f"; \
    curl -fsSL "https://nodejs.org/dist/latest-v${NODE_MAJOR}.x/SHASUMS256.txt" | grep " $f\$" | sha256sum -c -; \
    tar -C /usr/local --strip-components=1 -xJf "$f"; rm "$f"

# The source, at the layout the demo expects.
COPY . /artio
WORKDIR /artio/artio-ingest/deploy/platform-demo

# Everything setup.sh makes, made once here. The browsers' system libraries
# are installed as root first, which is what a tester's machine may lack.
# The cd lasts for this one RUN; a WORKDIR would move setup.sh below as well.
# hadolint ignore=DL3003
RUN cd ../../artio-ingest-ui && npm ci --no-audit --no-fund --loglevel=error && npx playwright install-deps chromium \
    && rm -rf /root/.npm
# In the same layer as what made them, the build's leftovers go: Go's build and
# module caches (about 6 GB) and pip's and npm's downloads. Every tool and
# generator is built by then, so nothing at run time compiles, except the Db2
# build of artio-extract, which is the person's to ask for and fetches what it
# needs when they do.
RUN ARTIO_IMAGE_BUILD=1 ./setup.sh \
    && go clean -cache -modcache \
    && rm -rf /root/.npm /root/.cache/pip /root/.cache/go-build /usr/local/go
# Go itself goes too: only the Db2 build of artio-extract compiles at run time,
# and only for someone who asked for it; the entrypoint fetches Go then.
ENV ARTIO_SKIP_TOOLS=1 GO_VERSION=${GO_VERSION}

COPY artio-ingest/deploy/platform-demo/docker/entrypoint.sh /usr/local/bin/artio-demo
COPY artio-ingest/deploy/platform-demo/docker/launch.sh /usr/local/bin/artio-demo-launch
RUN chmod 0755 /usr/local/bin/artio-demo /usr/local/bin/artio-demo-launch

# The consoles listen on the container's interface; -p publishes them, on
# the host's loopback in the documented command.
ENV ARTIO_PUBLIC_BIND=0.0.0.0
EXPOSE 5173 5174 5175 3000 3001
VOLUME /var/lib/docker
# Healthy once the container's Docker engine answers: the estate the
# entrypoint brings up runs inside it, and nothing works without it.
HEALTHCHECK --interval=30s --timeout=10s --start-period=2m --retries=3 CMD ["docker", "info"]
# The appliance runs as root by design: it is Docker-in-Docker (run with
# --privileged, README.md) and its entrypoint starts dockerd.
# checkov:skip=CKV_DOCKER_3: Docker-in-Docker demo appliance; dockerd needs root
# nosemgrep: dockerfile.security.missing-user-entrypoint.missing-user-entrypoint -- Docker-in-Docker demo appliance; dockerd needs root
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/artio-demo"]
