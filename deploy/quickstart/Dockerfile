# One image with the whole authoring experience in it.
#
# The reason this exists: evaluating the platform meant a Go toolchain, a
# Python environment, Node, four sibling repositories checked out under one
# parent, and a MISSING_SIBLING error if any of that was wrong. That is a fair
# description of how the estate is developed and a poor one of how it should
# be tried. Somebody deciding whether this is worth an afternoon should spend
# a command, not an afternoon.
#
# It is not the production deployment. Production is the Helm chart and the
# separate images, because a control plane and an ingestion worker want
# different lifecycles and different blast radii. This is one process so that
# one command is enough.

# ── the binaries ─────────────────────────────────────────────────────────────
# Built by the published installation procedure rather than a transcription of
# it, for the same reason qualification/Dockerfile does: a document that is run
# cannot drift from the thing it documents.
FROM golang:1.26 AS binaries
WORKDIR /src
COPY artio-ingest /src/artio-ingest
COPY artio-etl /src/artio-etl
RUN sh /src/artio-ingest/docs/install.sh /opt/artio

# ── the authoring UI ─────────────────────────────────────────────────────────
FROM node:22-slim AS ui
WORKDIR /ui
COPY artio-ingest/artio-ingest-ui/package.json artio-ingest/artio-ingest-ui/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY artio-ingest/artio-ingest-ui .
RUN npm run build

# ── the image that runs ──────────────────────────────────────────────────────
FROM python:3.12-slim
# ca-certificates follows the base image's Debian release; pinning its version
# would only break the build when Debian ships the next one.
# hadolint ignore=DL3008
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY --from=binaries /opt/artio /opt/artio
ENV PATH="/opt/artio/bin:${PATH}"

# The licence and notices the binaries above require to travel with them, laid
# out as the release archives lay them out: this repository's at the top (the
# Go dependencies' licence and NOTICE texts are THIRD_PARTY_LICENSES.txt), and
# artio-etl's, which is another repository's work, under notices/.
COPY artio-ingest/LICENSE artio-ingest/THIRD_PARTY_NOTICES.md artio-ingest/THIRD_PARTY_LICENSES.txt /opt/artio/
COPY artio-ingest/artio-decode/LICENSE artio-ingest/artio-decode/NOTICE artio-ingest/artio-decode/THIRD_PARTY_NOTICES.md /opt/artio/notices/artio-ingest/artio-decode/
COPY artio-etl/LICENSE artio-etl/NOTICE artio-etl/THIRD_PARTY_NOTICES.md /opt/artio/notices/artio-etl/

WORKDIR /app
COPY artio-ingest/artio-ingest-api/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY artio-ingest/artio-ingest-api/src /app/src
COPY --from=ui /ui/dist /app/ui

# The installed set answers for itself before anything else starts. A container
# that cannot say what it is is not a deployment, it is a hope.
RUN artio-run -version && artio-load -version && artio-extract -version

# Non-root, matching every other image in the estate. /state is a volume the
# compose file supplies; nothing is written inside the image.
RUN useradd --uid 65532 --create-home artio \
    && mkdir -p /state /pipelines && chown -R 65532:65532 /state /pipelines /app
USER 65532:65532

ENV PYTHONPATH=/app/src \
    ARTIO_STATE_DIR=/state \
    ARTIO_UI_DIST=/app/ui \
    ARTIO_BROWSE_ROOTS=/pipelines \
    ARTIO_AUTH=none \
    ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK=true

# ARTIO_AUTH=none serves loopback only, and this container is reached from the
# host across a bridge — so the quickstart declares what it is: an
# unauthenticated evaluation environment. The variable is the one a real
# deployment must not set, and naming it here is deliberate. Anything beyond
# a laptop sets ARTIO_AUTH=basic or oidc; see docs/AUTHORIZATION.md.
EXPOSE 8081
# /v1/live answers once the API is serving (obs.install in artio-ingest-api).
HEALTHCHECK --interval=10s --timeout=3s --start-period=30s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8081/v1/live', timeout=2)"]
CMD ["python", "-m", "uvicorn", "artio_ingest_api.app:app", "--host", "0.0.0.0", "--port", "8081"]
