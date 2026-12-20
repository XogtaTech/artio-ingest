# The clean environment.
#
# A qualification exercise is worth what its environment is worth. Run on the
# machine the code was written on it proves that the code works where it was
# written, which nobody doubted; the interesting failures are the ones that
# come from a host that has never had this project on it — a missing toolchain,
# an assumed sibling directory, a binary someone had on their PATH for months.
#
# So this starts from a base image with nothing in it but a Go toolchain, takes
# the source at a stated revision, and follows the published installation
# procedure. Where that procedure turns out not to exist, or not to work, the
# exercise has found something, and docs/INSTALL.md is the answer rather than a
# step added quietly here.
FROM golang:1.26 AS build

# artio-ingest builds on its own: its modules require artio-keyring, gomainframe
# and each other by version. artio-etl is another repository the installer
# builds from beside it, so the build context is the directory holding both.
WORKDIR /src
COPY artio-ingest /src/artio-ingest
COPY artio-etl /src/artio-etl

# Follow docs/INSTALL.md. It is copied in and run rather than transcribed, so
# the image cannot drift from the document: if the document is wrong, this
# fails.
RUN sh /src/artio-ingest/docs/install.sh /opt/artio

FROM debian:bookworm-slim
# ca-certificates and curl follow the base image's Debian release; pinning
# their versions would only break the build when Debian ships the next one.
# hadolint ignore=DL3008
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/artio /opt/artio
ENV PATH="/opt/artio/bin:${PATH}"

# The installed set answers for itself. A container that starts and cannot say
# what it is is not a deployment, it is a hope.
RUN artio-run -version && artio-load -version && artio-extract -version

WORKDIR /work
# The Job that runs this sets runAsNonRoot, and the kubelet checks the image
# rather than taking the manifest's word for it — a container whose image runs
# as uid 0 is refused before it starts. So the two have to agree, and this is
# the half that was missing.
USER 65532:65532
# A run-to-completion job (qualification/k8s/job.yaml and the compose
# exercise), not a service: there is nothing to probe while it runs.
HEALTHCHECK NONE
