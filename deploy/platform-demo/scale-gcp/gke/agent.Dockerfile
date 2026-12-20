# The Artio Orchestra agent for GKE in the scale runs, with the platform installed the
# way a customer installs it: release/install.sh, fetched with curl from the
# private release bucket, with a token. No binary is copied in from this
# machine, so the image proves the published release, not a local build.
#
#   docker buildx build --platform linux/amd64 -f scale-gcp/gke/agent.Dockerfile \
#     --build-context artio-orchestra=<artio-orchestra repo> --build-context demo=<platform-demo dir> \
#     --build-arg RELEASE_URL=https://storage.googleapis.com/<bucket>/artio \
#     --build-arg ARTIO_VERSION=<version> --secret id=artio_token,env=ARTIO_DOWNLOAD_TOKEN ...
#
# scale-gcp/gke/up.sh runs exactly that.
FROM python:3.11-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 ARTIO_ORCHESTRA_REPOSITORY_ROOT=/app
WORKDIR /app
RUN groupadd --gid 10001 artio-orchestra && useradd --uid 10001 --gid artio-orchestra --create-home artio-orchestra \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=artio-orchestra --chown=artio-orchestra:artio-orchestra . /app
RUN python -m pip install --no-cache-dir ".[kafka]" && mkdir -p /var/lib/artio-orchestra && chown artio-orchestra:artio-orchestra /var/lib/artio-orchestra

# The platform, from the release. The token is a build secret: it is in no
# layer and no build argument.
ARG RELEASE_URL
ARG ARTIO_VERSION
RUN --mount=type=secret,id=artio_token \
    T=$(cat /run/secrets/artio_token) \
    && curl -fsSL -H "Authorization: Bearer $T" "$RELEASE_URL/install.sh" \
       | ARTIO_DOWNLOAD_TOKEN=$T sh -s -- --base-url "$RELEASE_URL" --version "$ARTIO_VERSION" \
           --install-dir /opt/artio --bin-dir /usr/local/bin \
    && artio-etl --version

# The pipelines for this run, the lake's catalog as the pod's identity sees
# it, and the runner every ETL dispatch executes.
COPY --from=demo scale-gcp/etl/ /opt/platform-demo/etl/gke/
COPY --from=demo scale-gcp/gke/catalogs.gke.json /opt/platform-demo/etl/catalogs.gke.json
COPY --from=demo etl/connections.gke.json /opt/platform-demo/etl/connections.gke.json
COPY --from=demo artio-orchestra/run-job-eks.sh /opt/platform-demo/artio-orchestra/run-job-eks.sh
RUN chmod 0755 /opt/platform-demo/artio-orchestra/run-job-eks.sh
ENV ARTIO_BIN=/usr/local/bin PLATFORM_DEMO=/opt/platform-demo ARTIO_CLOUD=gke
USER 10001:10001
CMD ["python", "-m", "artio_orchestra_agent"]
# Kubernetes probes this agent through the artio-orchestra agent chart on GKE;
# a Docker HEALTHCHECK would not be consulted there.
HEALTHCHECK NONE
