"""Secrets from files by default, the environment only by opt-in.

The same rule as the Go commands (artio-secrets/secretenv): a secret NAME is
read from the owner-only file NAME_FILE names. The plain variable NAME is
refused, with an error naming NAME, NAME_FILE and the opt-in, unless
ARTIO_ALLOW_ENV_SECRETS=1 is set; opted in, each variable used is warned about
once. NAME and NAME_FILE both set is refused in either mode.
ARTIO_REQUIRE_SECRET_FILES is still accepted, is the default now, and wins
over the opt-in. A switch that is not a boolean is an error.

This server is started by uvicorn rather than by a command line of its own,
so the opt-in is the environment variable only.

What this cannot reach: a variable a library reads for itself.
"""
from __future__ import annotations

import contextlib
import logging
import os
import shutil
import stat
import sys
import tempfile
from typing import Iterator, Mapping

FILE_SUFFIX = "_FILE"
ALLOW_ENV_VAR = "ARTIO_ALLOW_ENV_SECRETS"
REQUIRE_FILES_VAR = "ARTIO_REQUIRE_SECRET_FILES"
MAX_FILE_BYTES = 64 << 10

_TRUE = {"1", "t", "true", "yes", "on"}
_FALSE = {"0", "f", "false", "no", "off"}

_log = logging.getLogger(__name__)
_warned: set[str] = set()


class SecretError(ValueError):
    """A secret that cannot be used as supplied. Never carries the value."""


class EnvRefused(SecretError):
    """A secret supplied as a plain environment variable without the opt-in."""


def _switch(env: Mapping[str, str], name: str) -> bool:
    raw = (env.get(name) or "").strip()
    if not raw:
        return False
    low = raw.lower()
    if low in _TRUE:
        return True
    if low in _FALSE:
        return False
    raise SecretError(f"{name}={raw!r} is not a boolean; use 1 or 0")


def strict(env: Mapping[str, str] | None = None) -> bool:
    """Whether the plain variable is refused: unless allowed, and always when
    files are required (the stricter of the two wins)."""
    env = os.environ if env is None else env
    allow = _switch(env, ALLOW_ENV_VAR)
    require = _switch(env, REQUIRE_FILES_VAR)
    return require or not allow


def refusal(name: str) -> EnvRefused:
    return EnvRefused(
        f"{name} is set in the environment, and secrets are read from files by default: "
        f"put the secret in a file owned by the service user (mode 0400) and set "
        f"{name}{FILE_SUFFIX} to its path, or opt in to environment secrets with "
        f"{ALLOW_ENV_VAR}=1")


def env_warning(name: str) -> str:
    return (f"{name} was read from the environment, where anything that can read this "
            f"process's environment can read it too; it was accepted only because "
            f"{ALLOW_ENV_VAR} is set; set {name}{FILE_SUFFIX} naming an owner-only file instead")


def read_file(path: str) -> str:
    """A secret file: regular, owner-only, bounded, trimmed."""
    try:
        st = os.stat(path)
    except OSError as exc:
        raise SecretError(f"{path}: {exc.strerror}") from None
    if not stat.S_ISREG(st.st_mode):
        raise SecretError(f"{path} is not a regular file")
    if sys.platform != "win32" and st.st_mode & 0o077:
        raise SecretError(
            f"{path} is mode {stat.S_IMODE(st.st_mode):04o}; make it 0400 or 0600 and owned "
            f"by the service user")
    if st.st_size > MAX_FILE_BYTES:
        raise SecretError(f"{path} is {st.st_size} bytes, more than a secret should be")
    with open(path, encoding="utf-8") as fh:
        return fh.read(MAX_FILE_BYTES + 1).strip()


def get(name: str, env: Mapping[str, str] | None = None) -> str | None:
    """The secret called name, or None when neither form is set."""
    env = os.environ if env is None else env
    path = (env.get(name + FILE_SUFFIX) or "").strip()
    value = env.get(name) or ""
    if path and value:
        raise SecretError(f"set either {name} or {name}{FILE_SUFFIX}, not both")
    if path:
        try:
            return read_file(path) or None
        except SecretError as exc:
            raise SecretError(f"{name}{FILE_SUFFIX}: {exc}") from None
    if value:
        if strict(env):
            raise refusal(name)
        if name not in _warned:
            _warned.add(name)
            _log.warning(env_warning(name))
        return value.strip() or None
    return None


def is_set(name: str, env: Mapping[str, str] | None = None) -> bool:
    """Whether either form is set, without reading it."""
    env = os.environ if env is None else env
    return bool(env.get(name) or (env.get(name + FILE_SUFFIX) or "").strip())


@contextlib.contextmanager
def child_env(secrets: Mapping[str, str],
              base: Mapping[str, str] | None = None) -> Iterator[dict[str, str]]:
    """A child process's environment with each secret handed over as a file.

    The Go commands this server runs read every secret NAME from the file
    NAME_FILE names and refuse the plain variable, so a value is written to a
    file only this user can read, in a directory only this user can enter,
    and the child is given NAME_FILE. Any NAME or NAME_FILE inherited from
    this process is dropped, so the child never sees both forms. The files
    are removed when the block ends, which is after the child has exited.
    """
    env = dict(os.environ if base is None else base)
    for name in secrets:
        env.pop(name, None)
        env.pop(name + FILE_SUFFIX, None)
    if not secrets:
        yield env
        return
    tmp = tempfile.mkdtemp(prefix="artio-api-secrets-")  # 0700
    try:
        for name, value in secrets.items():
            path = os.path.join(tmp, name.lower())
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(value)
            env[name + FILE_SUFFIX] = path
        yield env
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
