# The Raaga agent for the aws-eks environment: the agent image with snook-etl
# and the demo's pipelines inside, so an ETL dispatch runs here as it runs on
# the laptop — the same binary, the same definitions, the same inherited
# business day — reaching the lake by the pod's role.
#
#   cd ../../../.. && docker build -f snook/deploy/platform-demo/cloud/aws/agent.Dockerfile -t raaga-agent-snook:demo .
# Both bases come from a registry, because a cross-platform builder cannot
# see this machine's local images: raaga-agent:base and snook-etl:demo as
# deploy.sh pushes them.
ARG BASE=raaga-agent:demo
ARG ETL=snook-etl:local
FROM ${ETL} AS etl
FROM ${BASE}
USER root
COPY --from=etl /snook-etl /opt/snook/bin/snook-etl
COPY snook/deploy/platform-demo/etl /opt/platform-demo/etl
COPY snook/deploy/platform-demo/raaga/run-job-eks.sh /opt/platform-demo/raaga/run-job-eks.sh
RUN chmod +x /opt/platform-demo/raaga/run-job-eks.sh /opt/snook/bin/snook-etl && mkdir -p /opt/platform-demo/evidence /tmp/etl-warehouse && chmod -R a+rwX /opt/platform-demo/evidence /tmp/etl-warehouse
# Which cloud the image serves: the runner takes the pipelines and the
# catalogs file of that cloud (run-job-eks.sh). eks by default; gke for the
# image cloud/gcp/deploy.sh pushes.
ARG CLOUD=eks
ENV SNOOK_BIN=/opt/snook/bin PLATFORM_DEMO=/opt/platform-demo SNOOK_CLOUD=${CLOUD}
USER 1000
