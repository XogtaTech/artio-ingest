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
COPY snook /src/snook
COPY keyring /src/keyring
COPY snooketl /src/snooketl
COPY mainframego /src/mainframego
RUN sh /src/snook/docs/install.sh /opt/snook

# ── the authoring UI ─────────────────────────────────────────────────────────
FROM node:22-slim AS ui
WORKDIR /ui
COPY snook/snook-ui/package.json snook/snook-ui/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY snook/snook-ui .
RUN npm run build

# ── the image that runs ──────────────────────────────────────────────────────
FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY --from=binaries /opt/snook /opt/snook
ENV PATH="/opt/snook/bin:${PATH}"

WORKDIR /app
COPY snook/snook-api/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt uvicorn
COPY snook/snook-api/src /app/src
COPY --from=ui /ui/dist /app/ui

# The installed set answers for itself before anything else starts. A container
# that cannot say what it is is not a deployment, it is a hope.
RUN snook-run -version && snook-load -version && snook-extract -version

# Non-root, matching every other image in the estate. /state is a volume the
# compose file supplies; nothing is written inside the image.
RUN useradd --uid 65532 --create-home snook \
    && mkdir -p /state /pipelines && chown -R 65532:65532 /state /pipelines /app
USER 65532:65532

ENV PYTHONPATH=/app/src \
    SNOOK_STATE_DIR=/state \
    SNOOK_UI_DIST=/app/ui \
    SNOOK_BROWSE_ROOTS=/pipelines \
    SNOOK_AUTH=none \
    SNOOK_ACCEPT_UNAUTHENTICATED_NETWORK=true

# SNOOK_AUTH=none serves loopback only, and this container is reached from the
# host across a bridge — so the quickstart declares what it is: an
# unauthenticated evaluation environment. The variable is the one a real
# deployment must not set, and naming it here is deliberate. Anything beyond
# a laptop sets SNOOK_AUTH=basic or oidc; see docs/AUTHORIZATION.md.
EXPOSE 8081
CMD ["python", "-m", "uvicorn", "snook_api.app:app", "--host", "0.0.0.0", "--port", "8081"]
