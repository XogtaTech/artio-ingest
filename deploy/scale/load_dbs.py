"""Populate the relational sources: postgres, mysql, mariadb, sqlite."""

from __future__ import annotations

import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import emr_schema as S
import make_sources as M

TARGETS = {
    "postgres": "postgresql://artio:artio@localhost:55540/artio",
    "mysql":    "mysql://root:artio@localhost:55541/emr",
    "mariadb":  "mysql://root:artio@localhost:55542/emr",
}


def main():
    for engine, dsn in TARGETS.items():
        prefix = S.PREFIX[engine]
        kind = "postgres" if engine == "postgres" else "mysql"
        try:
            M.load_via_dsn(dsn, prefix, kind)
            print(f"  {engine:<9} {len(S.TABLES)} tables loaded as {prefix}_*")
        except Exception as exc:  # noqa: BLE001 - one engine failing must not stop the rest
            print(f"  {engine:<9} FAILED: {type(exc).__name__}: {exc}")

    path = M.DATA / "sqlite"
    path.mkdir(parents=True, exist_ok=True)
    db = path / "emr.db"
    try:
        M.load_sqlite(db, S.PREFIX["sqlite"])
        print(f"  sqlite    {len(S.TABLES)} tables loaded into {db}")
    except Exception as exc:  # noqa: BLE001
        print(f"  sqlite    FAILED: {type(exc).__name__}: {exc}")


if __name__ == "__main__":
    main()
