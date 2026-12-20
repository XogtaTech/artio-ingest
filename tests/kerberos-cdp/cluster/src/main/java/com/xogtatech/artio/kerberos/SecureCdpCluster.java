// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package com.xogtatech.artio.kerberos;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.EnumSet;
import java.util.List;
import java.util.Properties;
import java.util.concurrent.CountDownLatch;

import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.crypto.key.kms.KMSClientProvider;
import org.apache.hadoop.crypto.key.kms.server.KMSConfiguration;
import org.apache.hadoop.crypto.key.kms.server.MiniKMS;
import org.apache.hadoop.fs.FileEncryptionInfo;
import org.apache.hadoop.fs.FileSystem;
import org.apache.hadoop.fs.LocatedFileStatus;
import org.apache.hadoop.fs.Path;
import org.apache.hadoop.fs.RemoteIterator;
import org.apache.hadoop.fs.permission.FsPermission;
import org.apache.hadoop.hdfs.DFSTestUtil;
import org.apache.hadoop.hdfs.DistributedFileSystem;
import org.apache.hadoop.hdfs.HdfsConfiguration;
import org.apache.hadoop.hdfs.MiniDFSCluster;
import org.apache.hadoop.hdfs.MiniDFSNNTopology;
import org.apache.hadoop.hdfs.client.CreateEncryptionZoneFlag;
import org.apache.hadoop.hdfs.client.HdfsAdmin;
import org.apache.hadoop.http.HttpConfig;
import org.apache.hadoop.minikdc.MiniKdc;
import org.apache.hadoop.security.SecurityUtil;
import org.apache.hadoop.security.UserGroupInformation;
import org.apache.hadoop.security.ssl.KeyStoreTestUtil;
import org.apache.kerby.kerberos.kerb.crypto.EncryptionHandler;
import org.apache.kerby.kerberos.kerb.keytab.Keytab;
import org.apache.kerby.kerberos.kerb.keytab.KeytabEntry;
import org.apache.kerby.kerberos.kerb.type.KerberosTime;
import org.apache.kerby.kerberos.kerb.type.base.EncryptionKey;
import org.apache.kerby.kerberos.kerb.type.base.EncryptionType;
import org.apache.kerby.kerberos.kerb.type.base.PrincipalName;

/**
 * A kerberised cluster shaped like a Cloudera 7.3.1 one, for artio-ingest's and
 * artio-etl's Kerberos tests: a KDC, a KMS, an HDFS nameservice
 * ("nameservice1") of two NameNodes in HA with one DataNode, and a kerberised
 * Hive 3.1.3 metastore (forked, on its own classpath). RPC and data transfer
 * protection are ARTIO_QOP (default privacy), and the warehouse is an
 * encryption zone.
 *
 * It writes what a CDP administrator hands a client into the output
 * directory, then stays up until killed:
 *
 * <pre>
 *   hadoop/core-site.xml hdfs-site.xml hive-site.xml   the client configuration
 *   krb5.conf                                          the realm
 *   keytabs/artio.keytab                               the client's principal, artio@REALM
 *   keytabs/wrong.keytab                               artio@REALM under a key that is not its own
 *   keytabs/ghost.keytab                               ghost@REALM, a principal the KDC does not know
 *   keytabs/kafka.keytab                               kafka/localhost@REALM, for a broker
 *   realm                                              the realm's name
 * </pre>
 *
 * NameNode nn2 is made active and nn1 left standby, so a client that tries
 * the nameservice's NameNodes in order meets the standby first and must fail
 * over.
 *
 * {@code verify <conf-dir> <keytab> <principal> <dir> <key>}: checks every
 * file under a directory is encrypted under the named zone key and that its
 * raw bytes are not plaintext Parquet.
 */
public final class SecureCdpCluster {
    static final int NN1_PORT = 18020;
    static final int NN2_PORT = 18021;
    static final int HMS_PORT = 29083;
    static final String NAMESERVICE = "nameservice1";
    static final String ZONE_KEY = "landing-key";
    static final Path WAREHOUSE = new Path("/warehouse");

    private SecureCdpCluster() {
    }

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && args[0].equals("verify")) {
            System.exit(verify(new File(args[1]), args[2], args[3], new Path(args[4]), args[5]));
        }
        File out = new File(args.length > 0 ? args[0] : "/conf");
        File base = Files.createTempDirectory("artio-kerberos-cdp-").toFile();
        String qop = System.getenv().getOrDefault("ARTIO_QOP", "privacy");

        Properties kdcConf = MiniKdc.createConf();
        MiniKdc kdc = new MiniKdc(kdcConf, base);
        kdc.start();
        String realm = kdc.getRealm();

        File keytabs = new File(out, "keytabs");
        File hadoopConf = new File(out, "hadoop");
        keytabs.mkdirs();
        hadoopConf.mkdirs();
        File services = new File("/cluster/services.keytab");
        kdc.createPrincipal(services, "hdfs/localhost", "HTTP/localhost", "hive/localhost");
        kdc.createPrincipal(new File(keytabs, "kafka.keytab"), "kafka/localhost");
        File artio = new File(keytabs, "artio.keytab");
        kdc.createPrincipal(artio, "artio");
        writeWrongKeytab(artio, new File(keytabs, "wrong.keytab"));
        writeGhostKeytab(realm, new File(keytabs, "ghost.keytab"));
        Files.copy(kdc.getKrb5conf().toPath(), new File(out, "krb5.conf").toPath(), StandardCopyOption.REPLACE_EXISTING);
        Files.writeString(new File(out, "realm").toPath(), realm + "\n");
        System.out.println("KDC: realm " + realm + ", principals artio, kafka/localhost, hdfs/localhost, HTTP/localhost, hive/localhost");

        String hdfsPrincipal = "hdfs/localhost@" + realm;
        HdfsConfiguration conf = new HdfsConfiguration();
        SecurityUtil.setAuthenticationMethod(UserGroupInformation.AuthenticationMethod.KERBEROS, conf);
        UserGroupInformation.setConfiguration(conf);
        conf.set("dfs.namenode.kerberos.principal", hdfsPrincipal);
        conf.set("dfs.namenode.keytab.file", services.getAbsolutePath());
        conf.set("dfs.datanode.kerberos.principal", hdfsPrincipal);
        conf.set("dfs.datanode.keytab.file", services.getAbsolutePath());
        conf.set("dfs.web.authentication.kerberos.principal", "HTTP/localhost@" + realm);
        conf.setBoolean("dfs.block.access.token.enable", true);
        conf.set("hadoop.rpc.protection", qop);
        conf.set("dfs.data.transfer.protection", qop);
        conf.set("dfs.http.policy", HttpConfig.Policy.HTTPS_ONLY.name());
        conf.set("dfs.namenode.https-address", "localhost:0");
        conf.set("dfs.datanode.https.address", "localhost:0");
        conf.set("dfs.journalnode.https-address", "localhost:0");
        // The metastore acts on HDFS as its callers (Hive 3's doAs), as on a
        // Cloudera cluster, which grants the hive service the same.
        conf.set("hadoop.proxyuser.hive.hosts", "*");
        conf.set("hadoop.proxyuser.hive.groups", "*");
        conf.setInt("ipc.client.connect.max.retries.on.sasl", 10);
        String keystores = base.getAbsolutePath();
        String sslConfDir = KeyStoreTestUtil.getClasspathDir(SecureCdpCluster.class);
        KeyStoreTestUtil.setupSSLConfig(keystores, sslConfDir, conf, false);
        conf.set("dfs.client.https.keystore.resource", KeyStoreTestUtil.getClientSSLConfigFileName());
        conf.set("dfs.https.server.keystore.resource", KeyStoreTestUtil.getServerSSLConfigFileName());

        Configuration kmsConf = new Configuration(false);
        kmsConf.set(KMSConfiguration.KEY_PROVIDER_URI,
                "jceks://file@" + new Path(base.toString(), "kms.keystore").toUri());
        kmsConf.set("hadoop.kms.authentication.type", "kerberos");
        kmsConf.set("hadoop.kms.authentication.kerberos.keytab", services.getAbsolutePath());
        kmsConf.set("hadoop.kms.authentication.kerberos.principal", "HTTP/localhost");
        kmsConf.set("hadoop.kms.authentication.kerberos.name.rules", "DEFAULT");
        try (OutputStream w = new FileOutputStream(new File(base, "kms-site.xml"))) {
            kmsConf.writeXml(w);
        }
        MiniKMS kms = new MiniKMS.Builder().setKmsConfDir(base).build();
        kms.start();
        String keyProvider = KMSClientProvider.SCHEME_NAME + "://"
                + kms.getKMSUrl().toExternalForm().replace("://", "@");
        conf.set("hadoop.security.key.provider.path", keyProvider);
        conf.setBoolean("dfs.namenode.delegation.token.always-use-key", true);

        MiniDFSNNTopology topology = new MiniDFSNNTopology().addNameservice(
                new MiniDFSNNTopology.NSConf(NAMESERVICE)
                        .addNN(new MiniDFSNNTopology.NNConf("nn1").setIpcPort(NN1_PORT))
                        .addNN(new MiniDFSNNTopology.NNConf("nn2").setIpcPort(NN2_PORT)));
        MiniDFSCluster cluster = new MiniDFSCluster.Builder(conf)
                .nnTopology(topology).numDataNodes(1).build();
        cluster.waitActive();
        cluster.transitionToActive(1);
        System.out.println("HDFS: Hadoop " + org.apache.hadoop.util.VersionInfo.getVersion()
                + ", nameservice " + NAMESERVICE + " (nn1 localhost:" + NN1_PORT + " standby, nn2 localhost:"
                + NN2_PORT + " active), rpc and data transfer protection " + qop + ", Java "
                + System.getProperty("java.version"));

        // The client configuration a CDP gateway host carries.
        Configuration core = new Configuration(false);
        core.set("fs.defaultFS", "hdfs://" + NAMESERVICE);
        core.set("hadoop.security.authentication", "kerberos");
        core.set("hadoop.security.authorization", "true");
        core.set("hadoop.rpc.protection", qop);
        core.set("hadoop.security.key.provider.path", keyProvider);
        writeXml(core, new File(hadoopConf, "core-site.xml"));
        Configuration hdfsSite = new Configuration(false);
        hdfsSite.set("dfs.nameservices", NAMESERVICE);
        hdfsSite.set("dfs.ha.namenodes." + NAMESERVICE, "nn1,nn2");
        hdfsSite.set("dfs.namenode.rpc-address." + NAMESERVICE + ".nn1", "localhost:" + NN1_PORT);
        hdfsSite.set("dfs.namenode.rpc-address." + NAMESERVICE + ".nn2", "localhost:" + NN2_PORT);
        hdfsSite.set("dfs.client.failover.proxy.provider." + NAMESERVICE,
                "org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider");
        hdfsSite.set("dfs.namenode.kerberos.principal", "hdfs/_HOST@" + realm);
        hdfsSite.set("dfs.data.transfer.protection", qop);
        hdfsSite.set("dfs.block.access.token.enable", "true");
        writeXml(hdfsSite, new File(hadoopConf, "hdfs-site.xml"));
        Configuration hiveSite = new Configuration(false);
        hiveSite.set("hive.metastore.uris", "thrift://localhost:" + HMS_PORT);
        hiveSite.set("hive.metastore.sasl.enabled", "true");
        hiveSite.set("hive.metastore.kerberos.principal", "hive/_HOST@" + realm);
        hiveSite.set("hive.metastore.warehouse.dir", "hdfs://" + NAMESERVICE + WAREHOUSE);
        writeXml(hiveSite, new File(hadoopConf, "hive-site.xml"));

        Configuration client = new Configuration(conf);
        client.addResource(new Path(new File(hadoopConf, "core-site.xml").getAbsolutePath()));
        client.addResource(new Path(new File(hadoopConf, "hdfs-site.xml").getAbsolutePath()));
        try (DistributedFileSystem fs = (DistributedFileSystem) FileSystem.newInstance(
                URI.create("hdfs://" + NAMESERVICE), client)) {
            DFSTestUtil.createKey(ZONE_KEY, cluster, 1, client);
            fs.mkdirs(WAREHOUSE, new FsPermission((short) 0777));
            fs.setPermission(WAREHOUSE, new FsPermission((short) 0777));
            new HdfsAdmin(URI.create("hdfs://" + NAMESERVICE), client)
                    .createEncryptionZone(WAREHOUSE, ZONE_KEY, EnumSet.of(CreateEncryptionZoneFlag.NO_TRASH));
            System.out.println("KMS: " + kms.getKMSUrl() + ", " + WAREHOUSE + " is an encryption zone under " + ZONE_KEY);
        }

        Process hms = startMetastore(realm, services, hadoopConf, base, kdc.getKrb5conf());
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            hms.destroyForcibly();
            cluster.shutdown();
            kms.stop();
            kdc.stop();
        }));
        Files.writeString(new File(out, "READY").toPath(), "ready\n");
        System.out.println("CLUSTER_READY");
        System.out.flush();
        new CountDownLatch(1).await();
    }

    private static void writeXml(Configuration conf, File file) throws Exception {
        try (OutputStream w = new FileOutputStream(file)) {
            conf.writeXml(w);
        }
    }

    /** artio@REALM, under keys derived from a password that is not its own. */
    private static void writeWrongKeytab(File artio, File wrong) throws Exception {
        Keytab source = Keytab.loadKeytab(artio);
        Keytab out = new Keytab();
        for (PrincipalName principal : source.getPrincipals()) {
            List<KeytabEntry> entries = new ArrayList<>();
            for (KeytabEntry e : source.getKeytabEntries(principal)) {
                EncryptionKey key = EncryptionHandler.string2Key(principal.getName(), "not-artios-password",
                        e.getKey().getKeyType());
                entries.add(new KeytabEntry(principal, e.getTimestamp(), e.getKvno(), key));
            }
            out.addKeytabEntries(entries);
        }
        out.store(wrong);
    }

    /** A principal the KDC has never heard of. */
    private static void writeGhostKeytab(String realm, File ghost) throws Exception {
        PrincipalName principal = new PrincipalName("ghost@" + realm);
        Keytab out = new Keytab();
        List<KeytabEntry> entries = new ArrayList<>();
        for (EncryptionType type : new EncryptionType[] {EncryptionType.AES128_CTS_HMAC_SHA1_96}) {
            entries.add(new KeytabEntry(principal, KerberosTime.now(), 1,
                    EncryptionHandler.string2Key(principal.getName(), "ghost", type)));
        }
        out.addKeytabEntries(entries);
        out.store(ghost);
    }

    private static Process startMetastore(String realm, File services, File hadoopConf, File base, File krb5)
            throws Exception {
        // The metastore's own configuration: the cluster's client files and
        // its server settings, first on its classpath.
        File serverConf = new File("/cluster/hms-conf");
        serverConf.mkdirs();
        for (String f : new String[] {"core-site.xml", "hdfs-site.xml"}) {
            Files.copy(new File(hadoopConf, f).toPath(), new File(serverConf, f).toPath(),
                    StandardCopyOption.REPLACE_EXISTING);
        }
        Configuration ms = new Configuration(false);
        ms.set("metastore.thrift.uris", "thrift://localhost:" + HMS_PORT);
        ms.set("metastore.sasl.enabled", "true");
        ms.set("metastore.kerberos.principal", "hive/localhost@" + realm);
        ms.set("metastore.kerberos.keytab.file", services.getAbsolutePath());
        ms.set("metastore.warehouse.dir", "hdfs://" + NAMESERVICE + WAREHOUSE);
        ms.set("javax.jdo.option.ConnectionURL",
                "jdbc:derby:" + new File(base, "metastore_db").getAbsolutePath() + ";create=true");
        ms.set("datanucleus.schema.autoCreateAll", "true");
        ms.set("metastore.schema.verification", "false");
        ms.set("metastore.expression.proxy", "org.apache.hadoop.hive.metastore.DefaultPartitionExpressionProxy");
        ms.set("metastore.task.threads.always", "org.apache.hadoop.hive.metastore.events.EventCleanerTask");
        writeXml(ms, new File(serverConf, "metastore-site.xml"));

        String classpath = serverConf.getAbsolutePath() + File.pathSeparator + System.getenv("HMS_SERVER_CLASSPATH");
        Process server = new ProcessBuilder("java",
                "-Djava.security.krb5.conf=" + krb5.getAbsolutePath(),
                "-cp", classpath, "com.xogtatech.artio.kerberos.KerberizedHms",
                "hive/localhost@" + realm, services.getAbsolutePath(), String.valueOf(HMS_PORT))
                .redirectErrorStream(true)
                .start();
        CountDownLatch ready = new CountDownLatch(1);
        Thread pump = new Thread(() -> {
            try (BufferedReader r = new BufferedReader(new InputStreamReader(server.getInputStream(),
                    StandardCharsets.UTF_8))) {
                String line;
                while ((line = r.readLine()) != null) {
                    if (line.contains("HMS_READY") || line.startsWith("HMS:") || line.contains("Exception")
                            || line.contains("ERROR")) {
                        System.out.println("[hms] " + line);
                    }
                    if (line.contains("HMS_READY")) {
                        ready.countDown();
                    }
                }
            } catch (Exception ignored) {
                // The metastore exited; the wait below reports it.
            }
        }, "hms-output");
        pump.setDaemon(true);
        pump.start();
        long deadline = System.currentTimeMillis() + 240_000;
        while (ready.getCount() > 0) {
            if (!server.isAlive()) {
                throw new IllegalStateException("the metastore exited during startup");
            }
            if (System.currentTimeMillis() > deadline) {
                throw new IllegalStateException("the metastore did not start within 240s");
            }
            ready.await(250, java.util.concurrent.TimeUnit.MILLISECONDS);
        }

        return server;
    }

    /**
     * Every file under dir is in the encryption zone under key, and its raw
     * bytes (/.reserved/raw, which only the superuser reads) are not
     * plaintext: a Parquet file's raw bytes do not start with PAR1.
     */
    private static int verify(File confDir, String keytab, String principal, Path dir, String key) throws Exception {
        Configuration conf = new HdfsConfiguration();
        conf.addResource(new Path(new File(confDir, "core-site.xml").getAbsolutePath()));
        conf.addResource(new Path(new File(confDir, "hdfs-site.xml").getAbsolutePath()));
        UserGroupInformation.setConfiguration(conf);
        UserGroupInformation.loginUserFromKeytab(principal, keytab);
        int files = 0;
        int parquet = 0;
        try (DistributedFileSystem fs = (DistributedFileSystem) FileSystem.newInstance(
                URI.create("hdfs://" + NAMESERVICE), conf)) {
            RemoteIterator<LocatedFileStatus> it = fs.listFiles(dir, true);
            while (it.hasNext()) {
                LocatedFileStatus status = it.next();
                FileEncryptionInfo info = fs.getClient()
                        .getLocatedBlocks(status.getPath().toUri().getPath(), 0).getFileEncryptionInfo();
                if (info == null || !key.equals(info.getKeyName())) {
                    System.out.println("NOT_ENCRYPTED " + status.getPath());
                    return 1;
                }
                if (status.getLen() >= 4) {
                    byte[] head = new byte[4];
                    try (InputStream in = fs.open(new Path("/.reserved/raw" + status.getPath().toUri().getPath()))) {
                        in.read(head);
                    }
                    if (new String(head, StandardCharsets.ISO_8859_1).equals("PAR1")) {
                        System.out.println("PLAINTEXT " + status.getPath());
                        return 1;
                    }
                }
                files++;
                if (status.getPath().getName().endsWith(".parquet")) {
                    parquet++;
                }
            }
        }
        System.out.println("ENCRYPTION_ZONE: " + files + " files under " + dir + " (" + parquet
                + " Parquet) are encrypted under " + key + "; none is plaintext on disk");
        return files > 0 ? 0 : 1;
    }

    static void waitForPort(int port) throws Exception {
        long deadline = System.currentTimeMillis() + 120_000;
        while (System.currentTimeMillis() < deadline) {
            // nosemgrep: java.lang.security.audit.crypto.unencrypted-socket.unencrypted-socket -- test-only: local port probe in the Kerberos test harness
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("localhost", port), 500);
                return;
            } catch (Exception connectFailed) {
                Thread.sleep(250);
            }
        }
        throw new IllegalStateException("nothing answered on port " + port);
    }
}
