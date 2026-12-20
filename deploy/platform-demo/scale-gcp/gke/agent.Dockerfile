# The Artio Orchestra agent for GKE in the scale runs, with the platform installed the
# way a customer installs it: release/install.sh, fetched with curl from the
# private release bucket, with a token. No binary is copied in from this
# machine, so the image proves the published release, not a local build.
#
#   docker buildx build --platform linux/amd64 -f scale-gcp/gke/agent.Dockerfile \
#     --build-context artio-orchestra=<artio-orchestra repo> --build-context demo=<platform-demo dir> \
#     --build-arg RELEASE_URL=https://storage.googleapis.com/<bucket>/artio \
#     --build-arg ARTIO_VERSION=<version> --build-arg INSTALL_SHA256=<sha256 of install.sh> \
#     --secret id=artio_token,env=ARTIO_DOWNLOAD_TOKEN ...
#
# scale-gcp/gke/up.sh runs exactly that, with the sha256 of the install.sh it
# uploaded to the bucket.
#
# artio-orchestra and demo are BuildKit named contexts (--build-context), not
# earlier stages; hadolint cannot resolve them, hence the DL3022 ignores below.
FROM python:3.11-slim-bookworm
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 ARTIO_ORCHESTRA_REPOSITORY_ROOT=/app
WORKDIR /app
# curl and ca-certificates follow the base image's Debian release: bookworm's
# archive keeps only the current version of each package, so a pinned version
# stops building after its next security update.
# hadolint ignore=DL3008
RUN groupadd --gid 10001 artio-orchestra && useradd --uid 10001 --gid artio-orchestra --create-home artio-orchestra \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
# DL3022: artio-orchestra is a named build context, not a stage.
# hadolint ignore=DL3022
COPY --from=artio-orchestra --chown=artio-orchestra:artio-orchestra . /app
# Every package at the exact version in the checkout's constraints.txt.
RUN python -m pip install --no-cache-dir -c constraints.txt ".[kafka]" && mkdir -p /var/lib/artio-orchestra && chown artio-orchestra:artio-orchestra /var/lib/artio-orchestra

# The platform, from the release. The token is a build secret: it is in no
# layer and no build argument. install.sh is downloaded to a file and run only
# if its sha256 is INSTALL_SHA256 (release/estate/lib.sh's fetch_pinned); it
# then verifies the release archive against the release's SHA256SUMS.
ARG RELEASE_URL
ARG ARTIO_VERSION
ARG INSTALL_SHA256
RUN --mount=type=secret,id=artio_token \
    test -n "$INSTALL_SHA256" \
    && T=$(cat /run/secrets/artio_token) \
    && curl -fsSL --proto '=https' -H "Authorization: Bearer $T" -o /tmp/install.sh "$RELEASE_URL/install.sh" \
    && echo "$INSTALL_SHA256  /tmp/install.sh" | sha256sum -c - \
    && ARTIO_DOWNLOAD_TOKEN=$T sh /tmp/install.sh --base-url "$RELEASE_URL" --version "$ARTIO_VERSION" \
           --install-dir /opt/artio --bin-dir /usr/local/bin \
    && rm -f /tmp/install.sh \
    && artio-etl --version

# The pipelines for this run, the lake's catalog as the pod's identity sees
# it, and the runner every ETL dispatch executes. DL3022 on each: demo is a
# named build context, not a stage.
# hadolint ignore=DL3022
COPY --from=demo scale-gcp/etl/ /opt/platform-demo/etl/gke/
# hadolint ignore=DL3022
COPY --from=demo scale-gcp/gke/catalogs.gke.json /opt/platform-demo/etl/catalogs.gke.json
# hadolint ignore=DL3022
COPY --from=demo etl/connections.gke.json /opt/platform-demo/etl/connections.gke.json
# hadolint ignore=DL3022
COPY --from=demo artio-orchestra/run-job-eks.sh /opt/platform-demo/artio-orchestra/run-job-eks.sh
RUN chmod 0755 /opt/platform-demo/artio-orchestra/run-job-eks.sh
ENV ARTIO_BIN=/usr/local/bin PLATFORM_DEMO=/opt/platform-demo ARTIO_CLOUD=gke
USER 10001:10001
CMD ["python", "-m", "artio_orchestra_agent"]
# Kubernetes probes this agent through the artio-orchestra agent chart on GKE;
# a Docker HEALTHCHECK would not be consulted there.
HEALTHCHECK NONE
