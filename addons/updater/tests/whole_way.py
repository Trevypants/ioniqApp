"""The finished program at the places it has in the car: started, asked, replaced by an installation, and started again.

Usage: whole_way.py <folder for cargo>        as root in a container: it writes to /rw_data and /run

The installers of a real zip need Hyundai's files. A short one stands in: it stops the add-on, replaces it, and ends
without a restart.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
TOOLS = Path("/rw_data/ioniqapp")
ADDON = TOOLS / "addons/updater"
UPDATES = TOOLS / "updates"
BRIDGE = Path("/rw_data/om/iap2/iap2_bridge.sh")
POPUPS = Path("/run/popups")
RUN = ["busybox", "sh", str(ADDON / "run.sh")]

PAYLOAD = """#!/bin/sh
echo "installing from $1"
/bin/sh /rw_data/ioniqapp/addons/updater/run.sh stop
# The program that started this one is gone now
sleep 1
cp -f "$1"/addon/* /rw_data/ioniqapp/addons/updater/
echo "ADDIO_VERSION=car-v2   # new" > /rw_data/om/iap2/iap2_bridge.sh
echo 1 > "$1/collect"
echo done
"""


def ask(path: str, method: str = "GET") -> dict:
    request = urllib.request.Request(f"http://127.0.0.1:8791{path}", method=method)
    with urllib.request.urlopen(request, timeout=20) as answer:
        return json.load(answer)


def wait_for(what: str, is_so) -> None:
    end = time.monotonic() + 60
    while time.monotonic() < end:
        try:
            if is_so():
                return
        except OSError:
            """It is not there yet."""
        time.sleep(0.1)
    sys.exit(f"FAIL: {what}")


def check(what: str, found: object, wanted: object) -> None:
    if found != wanted:
        sys.exit(f"FAIL: {what}: {found!r} and not {wanted!r}")


def openssl(*arguments: str, given: bytes = b"") -> bytes:
    return subprocess.run(["openssl", *arguments], input=given, stdout=subprocess.PIPE, check=True).stdout


def package(program: Path, version: str, folder: Path) -> None:
    subprocess.run([sys.executable, HERE.parent / "tools/package.py", "updater", program, version, folder], check=True)


def release(version: str, key: Path, program: Path, folder: Path) -> None:
    """A signed package, as the add-on keeps it after fetching."""
    package(program, version, Path("/run/new"))
    made = io.BytesIO()
    with zipfile.ZipFile(made, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("payload.sh", PAYLOAD)
        for file in Path("/run/new").iterdir():
            archive.write(file, f"addon/{file.name}")
    folder.mkdir(parents=True)
    (folder / "package.zip").write_bytes(made.getvalue())
    content = {
        "format": 1,
        "version": version,
        "zip": f"{version}-USB-Install.zip",
        "size": len(made.getvalue()),
        "sha256": hashlib.sha256(made.getvalue()).hexdigest(),
        "ioniq_tools": "v2",
        "addiocable": "car-v2",
        "notes": "Something new",
    }
    text = folder / "update.json"
    text.write_text(json.dumps(content))
    openssl("pkeyutl", "-sign", "-rawin", "-inkey", str(key), "-in", str(text), "-out", str(folder / "update.json.sig"))


def main(cargo: str) -> None:
    key = Path("/run/test.key")
    openssl("genpkey", "-algorithm", "ed25519", "-out", str(key))
    public = openssl("pkey", "-in", str(key), "-pubout", "-outform", "DER")[-32:].hex()
    environment = os.environ | {"UPDATER_TEST_KEY": public, "CARGO_TARGET_DIR": cargo}
    subprocess.run(["cargo", "build", "--locked"], cwd=HERE, env=environment, check=True)
    program = Path(cargo) / "debug/updater"

    for folder in (TOOLS / "bin", BRIDGE.parent):
        folder.mkdir(parents=True)
    (TOOLS / "bin/version.txt").write_text("v2\n")
    (TOOLS / "bin/ioniq-popup.sh").write_text(f'echo "$2" >> {POPUPS}\n')
    BRIDGE.write_text("ADDIO_VERSION=car-v1   # old\n")
    # The car's own message bus says that it is switched on. The result waits for that: a message needs the same bus
    Path("/tmp/session_appmgr.env").write_text("DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus\n")
    bus = Path("/usr/bin/dbus-send")
    bus.write_text("#!/bin/sh\necho 'method return'\necho '   int32 1'\n")
    bus.chmod(0o755)
    package(program, "aio-v1.2.0", ADDON)
    release("aio-v1.3.0", key, program, UPDATES / "ready")

    subprocess.run([*RUN, "start"], check=True)
    wait_for("the page has an answer", lambda: ask("/state"))
    state = ask("/state")
    check("version", state["version"], "1.2.0")
    check("what is ready", state["ready"], {"version": "1.3.0", "notes": "Something new", "tried": False})

    # This car does not say yet when it is parked
    check("installing", ask("/install", "POST")["doing"], "idle")
    check("nothing was unpacked", (UPDATES / "work").exists(), False)

    # What a tap does in a parked car
    with zipfile.ZipFile(UPDATES / "ready/package.zip") as archive:
        archive.extractall(UPDATES / "work")
    subprocess.run([*RUN, "stop"], check=True)
    (UPDATES / "state.json").write_text(json.dumps({"auto": True, "wanted": "aio-v1.3.0"}))
    shutil.copy(program, "/run/updater-install")
    subprocess.run([*RUN, "start"], check=True)
    first = Path("/run/updater.pid").read_text()
    installer = subprocess.Popen(["/run/updater-install", "install", str(UPDATES / "work")])

    # The installer waits for the restart, which does not come here. The car would be off by then
    log = Path("/run/updater-install.log")
    wait_for("the installer ended", lambda: log.read_text().endswith("done\n"))
    check("the log", log.read_text(), f"installing from {UPDATES}/work\ndone\n")
    installer.terminate()
    installer.wait()
    subprocess.run([*RUN, "start"], check=True)
    wait_for("the new version tells it", lambda: ask("/state")["note"] == "Version 1.3.0 is installed.")
    state = ask("/state")
    check("version", state["version"], "1.3.0")
    check("nothing else is ready", state["ready"], None)
    check("another program runs", Path("/run/updater.pid").read_text() != first, True)
    check("the message", POPUPS.read_text(), "Version 1.3.0 is installed.\n")
    check("the package stays as a way back", (UPDATES / "current/package.zip").exists(), True)
    check("the work is cleared", (UPDATES / "work").exists(), False)

    subprocess.run([*RUN, "stop"], check=True)
    print("PASS: the whole way")


if __name__ == "__main__":
    main(sys.argv[1])
