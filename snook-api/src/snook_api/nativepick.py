"""The operating system's own folder chooser.

The browser cannot do this. showDirectoryPicker() hands back a directory
*handle* and deliberately withholds the path, and this platform needs the path:
the contract is written by the API, on this machine, to somewhere a person can
find it again and commit it.

What makes it possible is that the API is local. The authoring tool runs beside
the browser on the operator's own workstation, so the process that writes the
file is the process that can raise a window on the same desktop.

That premise is also the limit, and it is checked rather than assumed. Served
from anywhere but loopback this would open a dialog on a machine nobody is
sitting at, and the request would hang until the timeout. So it refuses, and
the in-app browser remains the way through.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import threading
import uuid

# Long enough to find a folder, short enough that a mistake is not a hang.
TIMEOUT_SECONDS = 180


class PickerUnavailable(Exception):
    """No native chooser on this platform, or not permitted here."""


class PickerCancelled(Exception):
    """The person closed the dialog. Not an error; nothing should be written."""


# The prompt reaches an AppleScript source line and a PowerShell one. Both are
# languages, not argument lists: a quote in the prompt closes the string and
# what follows is code. The endpoint is loopback-only, which is not a defence
# — a page open in the operator's browser can post to loopback, and the reward
# would be arbitrary script on the machine they are sitting at.
#
# So the prompt is never interpolated. AppleScript takes it as an escaped
# literal; PowerShell reads it out of the environment, where it is data.
_PROMPT_MAX = 200


def _clean_prompt(prompt: str) -> str:
    """A prompt is one short line of text shown to a person."""
    text = "".join(c for c in str(prompt) if c.isprintable())
    return text[:_PROMPT_MAX] or "Choose"


def _applescript_literal(prompt: str) -> str:
    """The prompt as an AppleScript string literal, quotes and all."""
    text = _clean_prompt(prompt).replace("\\", "\\\\").replace('"', '\\"')
    return f'"{text}"'


def choose_folder(prompt: str = "Choose a folder for the contract") -> str:
    """Open the OS folder chooser and return the chosen path."""
    if sys.platform == "darwin":
        # Finder owns the dialog, and is activated first.
        #
        # This is the part that has to be right. A dialog raised by a server
        # process has no window and no focus, so it opens *behind* the browser
        # and the button reads as doing nothing at all — which is exactly how
        # this was first reported. Measured against the frontmost application:
        # System Events leaves Safari in front, so does activating it, and so
        # does "tell me to activate". Finder comes forward, and the dialog
        # comes with it.
        #
        # The cost is that the desktop switches to Finder for the duration.
        # A visible dialog somewhere unexpected beats an invisible one.
        return _run([
            "osascript",
            "-e", 'tell application "Finder" to activate',
            "-e", f'tell application "Finder" to POSIX path of '
                  f'(choose folder with prompt {_applescript_literal(prompt)})',
        ])

    if sys.platform.startswith("linux"):
        if shutil.which("zenity"):
            return _run(["zenity", "--file-selection", "--directory",
                         f"--title={_clean_prompt(prompt)}"])
        if shutil.which("kdialog"):
            return _run(["kdialog", "--getexistingdirectory", "."])
        raise PickerUnavailable(
            "no native folder chooser found (install zenity or kdialog)")

    if sys.platform == "win32":
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms;"
            "$d = New-Object System.Windows.Forms.FolderBrowserDialog;"
            "$d.Description = $env:SNOOK_PICK_PROMPT;"
            "if ($d.ShowDialog() -eq 'OK') {{ $d.SelectedPath }} else {{ exit 1 }}"
        )
        return _run(["powershell", "-NoProfile", "-Command", ps],
                    env={"SNOOK_PICK_PROMPT": _clean_prompt(prompt)})

    raise PickerUnavailable(f"no native folder chooser for {sys.platform}")


def choose_file(prompt: str = "Choose a file") -> str:
    """Open the OS file chooser and return the chosen path.

    Same hosting as choose_folder and for the same reason: raised by a server
    process, a dialog opens behind the browser unless Finder brings it forward.
    """
    if sys.platform == "darwin":
        return _run([
            "osascript",
            "-e", 'tell application "Finder" to activate',
            "-e", f'tell application "Finder" to POSIX path of '
                  f'(choose file with prompt {_applescript_literal(prompt)})',
        ])

    if sys.platform.startswith("linux"):
        if shutil.which("zenity"):
            return _run(["zenity", "--file-selection", f"--title={_clean_prompt(prompt)}"])
        if shutil.which("kdialog"):
            return _run(["kdialog", "--getopenfilename", "."])
        raise PickerUnavailable(
            "no native file chooser found (install zenity or kdialog)")

    if sys.platform == "win32":
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms;"
            "$d = New-Object System.Windows.Forms.OpenFileDialog;"
            "$d.Title = $env:SNOOK_PICK_PROMPT;"
            "if ($d.ShowDialog() -eq 'OK') {{ $d.FileName }} else {{ exit 1 }}"
        )
        return _run(["powershell", "-NoProfile", "-Command", ps],
                    env={"SNOOK_PICK_PROMPT": _clean_prompt(prompt)})

    raise PickerUnavailable(f"no native file chooser for {sys.platform}")


def _run(argv: list[str], env: dict | None = None) -> str:
    try:
        proc = subprocess.run(argv, capture_output=True, text=True,
                              timeout=TIMEOUT_SECONDS,
                              env={**os.environ, **env} if env else None)
    except FileNotFoundError as exc:
        raise PickerUnavailable(str(exc)) from exc
    except subprocess.TimeoutExpired as exc:
        raise PickerUnavailable(
            "the folder chooser was not answered") from exc

    if proc.returncode != 0:
        # Every one of these signals cancellation the same way: a non-zero exit
        # with nothing on stdout. A real failure has something to say on stderr.
        detail = (proc.stderr or "").strip()
        if not detail or "cancel" in detail.lower():
            raise PickerCancelled()
        raise PickerUnavailable(detail[:200])

    path = (proc.stdout or "").strip()
    if not path:
        raise PickerCancelled()
    # macOS returns a trailing slash; every consumer here wants it without.
    return path.rstrip("/") or "/"


# ── asking without holding the line ──────────────────────────────────────
#
# The dialog waits for a person, and an HTTP request must not. Holding the
# response open until a folder was chosen looked fine locally and failed in
# use: the browser gave up long before the person had decided, the UI took
# that for "no chooser here" and showed its fallback while the real dialog was
# still on screen, and the folder eventually chosen arrived to a client that
# had stopped listening. Nothing was written and two pickers were open at once.
#
# So the dialog runs on its own and the answer is collected afterwards.

_PICKS: dict[str, dict] = {}
_LOCK = threading.Lock()


def start_choose(kind: str = "folder", prompt: str | None = None) -> str:
    """Open a chooser and return a ticket to collect the answer with."""
    if kind not in ("folder", "file"):
        raise PickerUnavailable(f"no chooser for {kind!r}")
    if prompt is None:
        prompt = ("Choose a folder for the contract" if kind == "folder"
                  else "Choose the file to read")
    pick = choose_folder if kind == "folder" else choose_file
    ticket = uuid.uuid4().hex

    def work() -> None:
        try:
            outcome = {"status": "done", "path": pick(prompt)}
        except PickerCancelled:
            outcome = {"status": "cancelled"}
        except PickerUnavailable as exc:
            outcome = {"status": "unavailable", "detail": str(exc)}
        except Exception as exc:  # noqa: BLE001 - a stuck ticket is worse
            outcome = {"status": "unavailable", "detail": str(exc)}
        with _LOCK:
            _PICKS[ticket] = outcome

    with _LOCK:
        _PICKS[ticket] = {"status": "pending"}
    threading.Thread(target=work, daemon=True).start()
    return ticket


def poll_choose_folder(ticket: str) -> dict | None:
    """What happened, or None for a ticket nobody issued.

    A finished answer is handed over once and forgotten, so a reload cannot
    re-apply a choice somebody made a minute ago.
    """
    with _LOCK:
        outcome = _PICKS.get(ticket)
        if outcome is None:
            return None
        if outcome["status"] != "pending":
            del _PICKS[ticket]
        return outcome
