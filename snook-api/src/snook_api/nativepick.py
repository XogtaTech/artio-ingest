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

import shutil
import subprocess
import sys

# Long enough to find a folder, short enough that a mistake is not a hang.
TIMEOUT_SECONDS = 180


class PickerUnavailable(Exception):
    """No native chooser on this platform, or not permitted here."""


class PickerCancelled(Exception):
    """The person closed the dialog. Not an error; nothing should be written."""


def choose_folder(prompt: str = "Choose a folder for the contract") -> str:
    """Open the OS folder chooser and return the chosen path."""
    if sys.platform == "darwin":
        # System Events owns the dialog so it comes to the front rather than
        # opening behind the browser, which reads as the button doing nothing.
        script = (
            f'tell application "System Events" to POSIX path of '
            f'(choose folder with prompt "{prompt}")'
        )
        return _run(["osascript", "-e", script])

    if sys.platform.startswith("linux"):
        if shutil.which("zenity"):
            return _run(["zenity", "--file-selection", "--directory",
                         f"--title={prompt}"])
        if shutil.which("kdialog"):
            return _run(["kdialog", "--getexistingdirectory", "."])
        raise PickerUnavailable(
            "no native folder chooser found (install zenity or kdialog)")

    if sys.platform == "win32":
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms;"
            "$d = New-Object System.Windows.Forms.FolderBrowserDialog;"
            f"$d.Description = '{prompt}';"
            "if ($d.ShowDialog() -eq 'OK') {{ $d.SelectedPath }} else {{ exit 1 }}"
        )
        return _run(["powershell", "-NoProfile", "-Command", ps])

    raise PickerUnavailable(f"no native folder chooser for {sys.platform}")


def _run(argv: list[str]) -> str:
    try:
        proc = subprocess.run(argv, capture_output=True, text=True,
                              timeout=TIMEOUT_SECONDS)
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
