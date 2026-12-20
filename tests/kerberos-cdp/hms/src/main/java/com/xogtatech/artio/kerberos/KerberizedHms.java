// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package com.xogtatech.artio.kerberos;

import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.concurrent.CountDownLatch;

import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.hive.metastore.HiveMetaStore;
import org.apache.hadoop.hive.metastore.conf.MetastoreConf;
import org.apache.hadoop.hive.metastore.security.HadoopThriftAuthBridge;
import org.apache.hadoop.hive.metastore.txn.TxnDbUtil;
import org.apache.hadoop.security.UserGroupInformation;

/**
 * Hive 3.1.3's standalone metastore in secure mode: SASL with the keytab and
 * principal given, at the protection core-site.xml's hadoop.rpc.protection
 * names, its warehouse on the kerberised HDFS. Its configuration
 * (metastore-site.xml, core-site.xml, hdfs-site.xml) is the first entry on
 * its classpath; SecureCdpCluster writes it and forks this.
 */
public final class KerberizedHms {
    private KerberizedHms() {
    }

    public static void main(String[] args) throws Exception {
        String principal = args[0];
        String keytab = args[1];
        int port = Integer.parseInt(args[2]);

        Configuration conf = MetastoreConf.newMetastoreConf();
        // The lock tables an Iceberg commit takes its lock in. A schema the
        // metastore creates for itself has its object tables only.
        TxnDbUtil.prepDb(conf);

        UserGroupInformation.setConfiguration(conf);
        UserGroupInformation.loginUserFromKeytab(principal, keytab);

        Thread server = new Thread(() -> {
            try {
                HiveMetaStore.startMetaStore(port, HadoopThriftAuthBridge.getBridge(), conf);
            } catch (Throwable t) {
                System.err.println("HMS: the metastore crashed");
                t.printStackTrace();
                Runtime.getRuntime().halt(1);
            }
        }, "metastore-server");
        server.setDaemon(true);
        server.start();

        long deadline = System.currentTimeMillis() + 180_000;
        while (true) {
            // nosemgrep: java.lang.security.audit.crypto.unencrypted-socket.unencrypted-socket -- test-only: local port probe in the Kerberos test harness
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("localhost", port), 500);
                break;
            } catch (Exception notYet) {
                if (System.currentTimeMillis() > deadline) {
                    System.err.println("HMS: nothing answered on port " + port);
                    System.exit(1);
                }
                Thread.sleep(250);
            }
        }
        System.out.println("HMS: Hive " + org.apache.hive.common.util.HiveVersionInfo.getVersion()
                + " metastore on Hadoop " + org.apache.hadoop.util.VersionInfo.getVersion()
                + ", Java " + System.getProperty("java.version") + ", SASL as " + principal
                + ", protection " + conf.get("hadoop.rpc.protection"));
        System.out.println("HMS_READY");
        System.out.flush();
        new CountDownLatch(1).await();
    }
}
