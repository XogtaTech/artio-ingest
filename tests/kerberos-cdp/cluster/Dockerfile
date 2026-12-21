# The kerberised cluster at the Cloudera 7.3.1 SP3 floor: Hadoop's KDC, KMS
# and HA HDFS (SecureCdpCluster; Hadoop 3.1.4 by default, the floor's 3.1
# line, or HADOOP_VERSION) and Hive 3.1.3's metastore (KerberizedHms, on its
# own classpath, Hadoop 3.1.4 libraries), all on Java 17. Built by ../run.sh
# with tests/kerberos-cdp as the context.
# Maven fetches from Central inside this build. Central sometimes answers
# 429/5xx under CI load, so the resolver retries with back-off (codes 429,
# 502-504 count as "service unavailable", and it waits as Retry-After asks),
# the whole step is tried up to three times, and -q is gone so a real
# resolution error reaches the log. Maven reads MAVEN_ARGS; an ARG is in the
# environment of its stage's RUNs only. The local repository is the BuildKit
# cache "artio-m2", shared by both stages (named file locks keep them apart),
# so later builds do not fetch again; ci/m2-cache.sh carries it between CI
# runs, whose runners start with an empty builder (run.sh, CDP_M2_DIR).
FROM maven:3.9.9-eclipse-temurin-17 AS hms
WORKDIR /build
ARG MAVEN_ARGS="-Daether.connector.http.retryHandler.count=5 -Daether.connector.http.retryHandler.interval=10000 -Daether.connector.http.retryHandler.serviceUnavailable=429,502,503,504 -Daether.syncContext.named.factory=file-lock -Daether.syncContext.named.nameMapper=file-gav"
COPY hms/pom.xml ./pom.xml
RUN --mount=type=cache,id=artio-m2,target=/root/.m2/repository for i in 1 2 3; do mvn -B -ntp dependency:go-offline && exit 0; echo "maven attempt $i failed; retrying" >&2; sleep 20; done; exit 1
COPY hms/src ./src
RUN --mount=type=cache,id=artio-m2,target=/root/.m2/repository for i in 1 2 3; do mvn -B -ntp -DskipTests package dependency:copy-dependencies && exit 0; echo "maven attempt $i failed; retrying" >&2; sleep 20; done; exit 1

FROM maven:3.9.9-eclipse-temurin-17 AS cluster
ARG HADOOP_VERSION=3.1.4
WORKDIR /build
ARG MAVEN_ARGS="-Daether.connector.http.retryHandler.count=5 -Daether.connector.http.retryHandler.interval=10000 -Daether.connector.http.retryHandler.serviceUnavailable=429,502,503,504 -Daether.syncContext.named.factory=file-lock -Daether.syncContext.named.nameMapper=file-gav"
COPY cluster/pom.xml ./pom.xml
RUN --mount=type=cache,id=artio-m2,target=/root/.m2/repository for i in 1 2 3; do mvn -B -ntp -Dhadoop.version=${HADOOP_VERSION} dependency:go-offline && exit 0; echo "maven attempt $i failed; retrying" >&2; sleep 20; done; exit 1
COPY cluster/src ./src
RUN --mount=type=cache,id=artio-m2,target=/root/.m2/repository for i in 1 2 3; do mvn -B -ntp -Dhadoop.version=${HADOOP_VERSION} -DskipTests package dependency:copy-dependencies && exit 0; echo "maven attempt $i failed; retrying" >&2; sleep 20; done; exit 1

FROM eclipse-temurin:17-jre-jammy
# Test-only: ../run.sh builds and runs it in CI and it is never shipped
# (ci/no-test-jars.sh keeps its jars out of releases). run.sh waits for
# CLUSTER_READY in its log rather than a health check.
# checkov:skip=CKV_DOCKER_2: test-only cluster; run.sh waits for CLUSTER_READY in the log
# checkov:skip=CKV_DOCKER_3: test-only cluster, never shipped
COPY --from=cluster /build/target/classes /cluster/classes
COPY --from=cluster /build/target/dependency /cluster/lib
COPY --from=hms /build/target/classes /hms/classes
COPY --from=hms /build/target/dependency /hms/lib
ENV HMS_SERVER_CLASSPATH=/hms/classes:/hms/lib/*
# Hadoop 3.1 and Hive 3.1 reach into the JDK's internals; on Java 17 they
# need what Cloudera's Java 17 support adds to every daemon's JVM.
ENV JDK_JAVA_OPTIONS="--add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/java.lang.reflect=ALL-UNNAMED --add-opens=java.base/java.lang.invoke=ALL-UNNAMED --add-opens=java.base/java.io=ALL-UNNAMED --add-opens=java.base/java.net=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED --add-opens=java.base/java.util=ALL-UNNAMED --add-opens=java.base/java.util.concurrent=ALL-UNNAMED --add-opens=java.base/java.util.concurrent.atomic=ALL-UNNAMED --add-opens=java.base/java.util.regex=ALL-UNNAMED --add-opens=java.base/java.text=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/sun.nio.cs=ALL-UNNAMED --add-opens=java.base/sun.security.action=ALL-UNNAMED --add-opens=java.base/sun.util.calendar=ALL-UNNAMED --add-opens=java.base/jdk.internal.loader=ALL-UNNAMED --add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-exports=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-opens=java.sql/java.sql=ALL-UNNAMED"
# nosemgrep: dockerfile.security.missing-user-entrypoint.missing-user-entrypoint -- test-only cluster, never shipped
ENTRYPOINT ["java", "-cp", "/cluster/classes:/cluster/lib/*", "com.xogtatech.artio.kerberos.SecureCdpCluster", "/conf"]
