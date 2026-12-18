# The Artio Orchestra agent for the aws-eks environment: the agent image with artio-etl
# and the demo's pipelines inside, so an ETL dispatch runs here as it runs on
# the laptop — the same binary, the same definitions, the same inherited
# business day — reaching the lake by the pod's role.
#
#   cd ../../../.. && docker build -f artio-ingest/deploy/platform-demo/cloud/aws/agent.Dockerfile -t artio-orchestra-agent-artio:demo .
# Both bases come from a registry, because a cross-platform builder cannot
# see this machine's local images: artio-orchestra-agent:base and artio-etl:demo as
# deploy.sh pushes them.
ARG BASE=artio-orchestra-agent:demo
ARG ETL=artio-etl:local
FROM ${ETL} AS etl
FROM ${BASE}
USER root
COPY --from=etl /artio-etl /opt/artio/bin/artio-etl
COPY artio-ingest/deploy/platform-demo/etl /opt/platform-demo/etl
COPY artio-ingest/deploy/platform-demo/artio-orchestra/run-job-eks.sh /opt/platform-demo/artio-orchestra/run-job-eks.sh
COPY artio-ingest/deploy/platform-demo/cloud/aws/agent-entrypoint.sh /opt/platform-demo/agent-entrypoint.sh
RUN chmod +x /opt/platform-demo/artio-orchestra/run-job-eks.sh /opt/platform-demo/agent-entrypoint.sh /opt/artio/bin/artio-etl && mkdir -p /opt/platform-demo/evidence /tmp/etl-warehouse && chmod -R a+rwX /opt/platform-demo/evidence /tmp/etl-warehouse
# Which cloud the image serves: the runner takes the pipelines and the
# catalogs file of that cloud (run-job-eks.sh). eks by default; gke for the
# image cloud/gcp/deploy.sh pushes.
ARG CLOUD=eks
ENV ARTIO_BIN=/opt/artio/bin PLATFORM_DEMO=/opt/platform-demo ARTIO_CLOUD=${CLOUD}
USER 1000
# The bus's CA from the environment to the file the DSN names, then the
# agent (agent-entrypoint.sh). The chart passes the command as args.
ENTRYPOINT ["/opt/platform-demo/agent-entrypoint.sh"]
CMD ["python", "-m", "artio_orchestra_agent"]
