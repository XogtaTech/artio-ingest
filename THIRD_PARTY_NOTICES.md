# Third-party notices

## gomainframe

This platform uses `github.com/XogtaTech/gomainframe` v0.1.1, a pure-Go
mainframe decoding module distributed under the Apache License 2.0.

Copyright 2026 XogtaTech

This product includes software developed at XogtaTech. gomainframe is an
independent, clean-room Go implementation written from the COBOL and EBCDIC
specifications. No third-party source code is used or copied by gomainframe.

The gomainframe source, license, and notice are published at:
https://github.com/XogtaTech/gomainframe

The Apache License 2.0 text is also present in `artio-decode/LICENSE`, because the
artio-decode module and gomainframe are both distributed under that license.

## delta-go

`artio-load` uses `github.com/rivian/delta-go` at immutable revision
`v0.0.0-20250505155909-2bc9f0a2fdda` for append-only Delta transaction-log
commits. delta-go is distributed under the Apache License 2.0.

Source and license: https://github.com/rivian/delta-go
## iceberg-go (forked)

`artio-load`, and artio-etl, use a modified copy of Apache Iceberg Go
(`github.com/apache/iceberg-go`) v0.7.0, kept in `third_party/iceberg-go` and
published as the module
`github.com/xogtatech/artio-ingest/third_party/iceberg-go`. Apache Iceberg Go
is distributed under the Apache License 2.0; its `LICENSE` and `NOTICE` are
kept unchanged in that directory. The modifications (one upstream fix
cherry-picked, a switch for Unity Catalog's name-mapping restriction, an HDFS
FileIO, and an accessor for a REST catalog's endpoint list) and the reason
for each are listed in `third_party/iceberg-go/PATCHES.md`.

Source and license: https://github.com/apache/iceberg-go

The HDFS FileIO in that copy uses `github.com/colinmarc/hdfs/v2` v2.4.0,
unmodified, distributed under the MIT License.
