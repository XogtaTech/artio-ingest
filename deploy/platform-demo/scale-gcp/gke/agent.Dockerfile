# The Raaga agent for GKE in the scale runs, with the platform installed the
# way a customer installs it: release/install.sh, fetched with curl from the
# private release bucket, with a token. No binary is copied in from this
# machine, so the image proves the published release, not a local build.
#
#   docker buildx build --platform linux/amd64 -f scale-gcp/gke/agent.Dockerfile \
#     --build-context raaga=<raaga repo> --build-context demo=<platform-demo dir> \
#     --build-arg RELEASE_URL=https://storage.googleapis.com/<bucket>/snook \
#     --build-arg SNOOK_VERSION=<version> --secret id=snook_token,env=SNOOK_DOWNLOAD_TOKEN ...
#
# scale-gcp/gke/up.sh runs exactly that.
FROM python:3.11-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 RAAGA_REPOSITORY_ROOT=/app
WORKDIR /app
RUN groupadd --gid 10001 raaga && useradd --uid 10001 --gid raaga --create-home raaga \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=raaga --chown=raaga:raaga . /app
RUN python -m pip install --no-cache-dir ".[kafka]" && mkdir -p /var/lib/raaga && chown raaga:raaga /var/lib/raaga

# The platform, from the release. The token is a build secret: it is in no
# layer and no build argument.
ARG RELEASE_URL
ARG SNOOK_VERSION
RUN --mount=type=secret,id=snook_token \
    T=$(cat /run/secrets/snook_token) \
    && curl -fsSL -H "Authorization: Bearer $T" "$RELEASE_URL/install.sh" \
       | SNOOK_DOWNLOAD_TOKEN=$T sh -s -- --base-url "$RELEASE_URL" --version "$SNOOK_VERSION" \
           --install-dir /opt/snook --bin-dir /usr/local/bin \
    && snook-etl --version

# The pipelines for this run, the lake's catalog as the pod's identity sees
# it, and the runner every ETL dispatch executes.
COPY --from=demo scale-gcp/etl/ /opt/platform-demo/etl/gke/
COPY --from=demo scale-gcp/gke/catalogs.gke.json /opt/platform-demo/etl/catalogs.gke.json
COPY --from=demo etl/connections.gke.json /opt/platform-demo/etl/connections.gke.json
COPY --from=demo raaga/run-job-eks.sh /opt/platform-demo/raaga/run-job-eks.sh
RUN chmod 0755 /opt/platform-demo/raaga/run-job-eks.sh
ENV SNOOK_BIN=/usr/local/bin PLATFORM_DEMO=/opt/platform-demo SNOOK_CLOUD=gke
USER 10001:10001
CMD ["python", "-m", "raaga_agent"]
