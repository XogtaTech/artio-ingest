# Artio Orchestra on EKS — the values to replace in artio-orchestra/deploy/overlays/eks

| Token | Value |
|---|---|
| `REPLACE_ECR_MASTER_IMAGE`, `REPLACE_ECR_AGENT_IMAGE` | the Artio Orchestra images pushed to ECR |
| `REPLACE_MASTER_IRSA_ROLE_ARN`, `REPLACE_AGENT_IRSA_ROLE_ARN`, `REPLACE_RUNTIME_IRSA_ROLE_ARN` | the three roles; the runtime role is the one the artio-etl pods run as |
| `REPLACE_RDS_CONNECTION_SECRET` | Secrets Manager name of the RDS SQLAlchemy URL, `?sslmode=require` |
| `REPLACE_KAFKA_SECRET` | the bus, if Kafka; or the Postgres bus on the same RDS |
| target environment reference | `aws-eks` — what `artio-orchestra/register.py` gives the four ETL jobs |

The artio-etl runtime pod: image `artio-etl:demo` from ECR, command
`run --file /work/etl/<pipeline>.pipeline.json --connections-file /work/etl/connections.json --catalogs-file /work/etl/catalogs.json --param business_date=$ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE`, with `/work/etl` from the repository Artio Orchestra pulls, and the catalogs file naming the Glue catalog with its properties by reference.
