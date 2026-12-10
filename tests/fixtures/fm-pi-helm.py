"""Drive the public vessel lifecycle with real Pi, no credentials or model calls."""

import fcntl
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

root = Path(sys.argv[1]).resolve()
scripts = Path(__file__).resolve().parents[2] / "bin"
anchor = root / "a"
anchor.mkdir()
home = root / "home"
home.mkdir()
bin_dir = root / "bin"
bin_dir.mkdir()
real_pi = shutil.which("pi")
env = {
    "HOME": str(home),
    "PATH": f"{bin_dir}:{Path(shutil.which('treehouse')).parent}:/usr/bin:/bin",
    "SHELL": "/bin/bash",
    "TERM": "xterm-256color",
    "PI_OFFLINE": "1",
    "PI_SKIP_VERSION_CHECK": "1",
    "PI_CODING_AGENT_DIR": str(home / "agent"),
    "FM_SPAWN_NO_GUARD": "1",
}
# Pi lazily persists a new conversation after model output. Seed history before
# the first launch so this test needs neither a provider nor a simulated Pi.
shim = bin_dir / "pi"
shim.write_text(f"""#!/usr/bin/env python3
import json, os, sys, uuid
from pathlib import Path
a = sys.argv[1:]
if os.getenv('FM_HELM_ROLE') == 'managed' and '--session' not in a:
    session = Path(os.environ['PI_CODING_AGENT_SESSION_DIR']) / 'fixture.jsonl'
    session.parent.mkdir(parents=True, exist_ok=True)
    with session.open('x') as f:
        for row in [dict(type='session', version=3, id=str(uuid.uuid4()), cwd=os.getcwd()), dict(type='custom', id='abcd1234', parentId=None, customType='fixture', data='keep me')]:
            print(json.dumps(dict(row, timestamp='2026-01-01T00:00:00Z')), file=f)
    a = ['--session', str(session), *a]
os.execv({real_pi!r}, [{real_pi!r}, *a])
""")
shim.chmod(0o700)
cli = str(scripts / "fm-anchor.sh")
target = ["--anchor", str(anchor)]


def call(*args, ok=True):
    p = subprocess.run(
        args, env=env, capture_output=True, text=True, timeout=140, check=False
    )
    if ok and p.returncode:
        raise AssertionError(f"{args}: {p.stderr} {p.stdout}")
    return p


def vessel(action, *args, ok=True):
    return call(cli, action, *target, *args, ok=ok)


options = json.loads(vessel("init", "--agent", "pi").stdout)["options"]
state = Path(options["FM_STATE_OVERRIDE"])
task = "helm-test"
project = Path(options["FM_PROJECTS_OVERRIDE"]) / "toy"
project.mkdir()
call("git", "-C", str(project), "init", "-qb", "main")
call(
    "git",
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "-C",
    str(project),
    "commit",
    "-qm",
    "initial",
    "--allow-empty",
)
brief = Path(options["FM_DATA_OVERRIDE"]) / task / "brief.md"
brief.parent.mkdir()
brief.write_text(
    "# Task\n## Captain's intent\nExercise Helm.\n\n## Firstmate spec\nTest.\n"
)
(Path(options["FM_CONFIG_OVERRIDE"]) / "backlog-backend").write_text("manual\n")
(state / ".last-watcher-beat").touch()
term = ["tmux", "-S", str(root / "term.sock")]
socket = Path(options["TMUX_TMPDIR"]) / f"tmux-{os.getuid()}" / "default"


def cap():
    meta = dict(
        line.split("=", 1)
        for line in (state / f"{task}.meta").read_text().splitlines()
        if "=" in line
    )
    return state / f"{task}.task-tmp" / ("helm." + meta["helm_gen"])


def owner():
    return json.loads((cap() / "owner").read_text())


def until(predicate, seconds=45):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            if predicate():
                return
        except FileNotFoundError:
            pass
        time.sleep(0.1)
    raise AssertionError(
        "timed out: "
        + call(*term, "capture-pane", "-p", "-t", "client", ok=False).stdout
    )


def take():
    rows = vessel("helm", "list").stdout.splitlines()
    assert len(rows) == 1 and rows[0].split("\t")[0] == task, rows
    old = owner()["token"]
    cmd = shlex.join([cli, "helm", *target, "take", task, rows[0].split("\t")[1]])
    call(*term, "new-window", "-d", "-n", "client", cmd)
    until(lambda: owner()["role"] == "helm" and owner()["token"] != old)
    assert owner()["session"] == session
    until(
        lambda: "Helm active" in call(
            *term, "capture-pane", "-p", "-t", "client"
        ).stdout
    )
    screen = call(*term, "capture-pane", "-p", "-t", "client").stdout
    assert "conversation history" in screen, screen
    assert "Before exiting, use /yield to return control to Firstmate." in screen, screen


def send_yield():
    call(*term, "send-keys", "-t", "client", "-l", "/yield")
    time.sleep(0.4)
    call(*term, "send-keys", "-t", "client", "Enter")
    until(
        lambda: (
            "client"
            not in call(
                *term, "list-windows", "-F", "#{window_name}"
            ).stdout.splitlines()
        ),
        140,
    )


try:
    call(*term, "-f", "/dev/null", "new-session", "-d", "-n", "keep")
    vessel(
        "run",
        "--",
        str(scripts / "fm-spawn.sh"),
        task,
        str(project),
        "--mode",
        "local-only",
        "--yolo",
        "off",
        "--harness",
        "pi",
    )
    until(lambda: owner()["role"] == "managed")
    session = owner()["session"]
    take()
    vessel("aheadfull")
    assert owner()["role"] == "helm"
    send = [str(scripts / "fm-send.sh"), task, "check steering"]
    assert vessel("run", "--", *send, ok=False).returncode != 0
    call(*term, "rename-window", "-t", "client", "old-client")
    take()  # Cooperatively move even a live foreground owner.
    call(*term, "kill-window", "-t", "client")
    take()  # No yield, no operator-edited lock or state.
    # Interrupt only the return transaction after Pi accepts /yield.
    time.sleep(0.5)
    with (anchor / ".firstmate/flagship.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        send_yield()
    assert (cap() / "yield").read_text() == owner()["token"]
    take()
    time.sleep(0.5)
    send_yield()
    until(lambda: owner()["role"] == "managed")
    assert owner()["session"] == session
    vessel("run", "--", *send)
    take()
    vessel("allstop")
    vessel("aheadfull")
    until(lambda: owner()["role"] == "managed")
    assert owner()["session"] == session and "keep me" in Path(session).read_text()
    vessel("run", "--", *send)
finally:
    call(*term, "kill-server", ok=False)
    call("tmux", "-S", str(socket), "kill-server", ok=False)
