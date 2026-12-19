# Spark 3.3.2 (CDP 7.1.9's) on Java 17, a Kerberos client of the test
# cluster. Apache's image runs Spark 3.3.2 on Java 11; the distribution is
# copied onto Java 17 unchanged. Built by ../run.sh.
ARG SPARK_IMAGE=apache/spark:v3.3.2
FROM ${SPARK_IMAGE} AS spark

FROM eclipse-temurin:17-jre-jammy
COPY --from=spark /opt/spark /opt/spark
ENV SPARK_HOME=/opt/spark PATH=/opt/spark/bin:$PATH
# Hadoop's Kerberos code reads the JDK's default realm through
# sun.security.krb5, which Java 17 closes unless opened.
ENV JDK_JAVA_OPTIONS="--add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-exports=java.security.jgss/sun.security.krb5=ALL-UNNAMED"
ENTRYPOINT ["sleep", "infinity"]
