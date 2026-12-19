# The kerberised cluster at Cloudera CDP 7.1.9's floor: Hadoop 3.1.4's KDC,
# KMS and HA HDFS (SecureCdpCluster) and Hive 3.1.3's metastore
# (KerberizedHms, on its own classpath), all on Java 17. Built by ../run.sh
# with tests/kerberos-cdp as the context.
FROM maven:3.9.9-eclipse-temurin-17 AS hms
WORKDIR /build
COPY hms/pom.xml ./pom.xml
RUN mvn -B -ntp -q dependency:go-offline
COPY hms/src ./src
RUN mvn -B -ntp -q -DskipTests package dependency:copy-dependencies

FROM maven:3.9.9-eclipse-temurin-17 AS cluster
WORKDIR /build
COPY cluster/pom.xml ./pom.xml
RUN mvn -B -ntp -q dependency:go-offline
COPY cluster/src ./src
RUN mvn -B -ntp -q -DskipTests package dependency:copy-dependencies

FROM eclipse-temurin:17-jre-jammy
COPY --from=cluster /build/target/classes /cluster/classes
COPY --from=cluster /build/target/dependency /cluster/lib
COPY --from=hms /build/target/classes /hms/classes
COPY --from=hms /build/target/dependency /hms/lib
ENV HMS_SERVER_CLASSPATH=/hms/classes:/hms/lib/*
# Hadoop 3.1 and Hive 3.1 reach into the JDK's internals; on Java 17 they
# need what Cloudera's Java 17 support adds to every daemon's JVM.
ENV JDK_JAVA_OPTIONS="--add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/java.lang.reflect=ALL-UNNAMED --add-opens=java.base/java.lang.invoke=ALL-UNNAMED --add-opens=java.base/java.io=ALL-UNNAMED --add-opens=java.base/java.net=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED --add-opens=java.base/java.util=ALL-UNNAMED --add-opens=java.base/java.util.concurrent=ALL-UNNAMED --add-opens=java.base/java.util.concurrent.atomic=ALL-UNNAMED --add-opens=java.base/java.util.regex=ALL-UNNAMED --add-opens=java.base/java.text=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/sun.nio.cs=ALL-UNNAMED --add-opens=java.base/sun.security.action=ALL-UNNAMED --add-opens=java.base/sun.util.calendar=ALL-UNNAMED --add-opens=java.base/jdk.internal.loader=ALL-UNNAMED --add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-exports=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-opens=java.sql/java.sql=ALL-UNNAMED"
ENTRYPOINT ["java", "-cp", "/cluster/classes:/cluster/lib/*", "com.xogtatech.artio.kerberos.SecureCdpCluster", "/conf"]
