#!/bin/sh
# pg_tune for the test boxes: of what it sets, only that the log is kept (2 GB in an estate).
pg_tune() { mkdir -p "/etc/postgresql/$PG_VERSION/$1/conf.d"; echo 'wal_keep_size = 64MB' >"/etc/postgresql/$PG_VERSION/$1/conf.d/05-test.conf"; chmod -R a+rX "/etc/postgresql/$PG_VERSION/$1/conf.d"; }
