"""Artio Ingest API.

Before release this product was called Snook, and its variables were SNOOK_*.
They are still honoured: each SNOOK_X without an ARTIO_X beside it is copied
across when the package is first imported, before any module reads the
environment, with a one-line warning so the deployment gets updated.
"""

import os as _os
import sys as _sys

for _name, _value in list(_os.environ.items()):
    if _name.startswith("SNOOK_"):
        _new = "ARTIO_" + _name[len("SNOOK_"):]
        if _new not in _os.environ:
            _os.environ[_new] = _value
            print(
                f"warning: {_name} is deprecated and will be removed; set {_new} instead",
                file=_sys.stderr,
            )
