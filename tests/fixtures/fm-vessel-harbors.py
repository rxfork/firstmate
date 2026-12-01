#!/usr/bin/env python3
"""Serial SSH/rsync fixtures: each simulated harbor sees the same anchor path.

Only fixture directories are exchanged; SSH executes the real peer command and
rsync copies real files. No production hostname or filesystem test hooks.
"""

import json
import os
import shlex
import signal
import subprocess
import sys
from pathlib import Path

world = Path(os.environ["FM_FIXTURE_WORLD"])
anchor = world / "anchor with spaces"
operation, *args = sys.argv[1:]
if operation == "uname":
    if args == ["-n"]:
        names = world / "hostnames.json"
        host = os.environ["FM_FIXTURE_HARBOR"]
        print(json.loads(names.read_text()).get(host, host) if names.exists() else host)
    else:
        subprocess.run(["/usr/bin/uname", *args], check=True)
elif operation == "ssh":
    host, command = args[args.index("--") + 1 :]
    peer_operation, vessel_name = shlex.split(command)[-2:]
    with (world / "calls").open("a") as log:
        log.write(host + "\n")
    host = "desktop" if host == "work" else host
    if (world / (host + ".no-inbound")).exists():
        sys.exit(255)
    with (world / "ssh-operations").open("a") as log:
        log.write(
            json.dumps(
                {
                    "from": os.environ["FM_FIXTURE_HARBOR"],
                    "to": host,
                    "operation": peer_operation,
                }
            )
            + "\n"
        )
    slot = world / "hosts" / host / "anchor"
    if not slot.is_dir():
        sys.exit(255)
    if (
        peer_operation in ("commit", "receive", "activate", "cancel")
        and (world / (host + ".fail-" + peer_operation)).exists()
    ):
        sys.exit(255)
    if (world / (host + ".change-source")).exists() and peer_operation == "prepare":
        path = slot / ".firstmate" / (vessel_name + ".json")
        record = json.loads(path.read_text())
        record["known_harbors"].append("unseen")
        path.write_text(json.dumps(record))
    current = world / "hosts" / os.environ["FM_FIXTURE_HARBOR"] / "anchor"
    anchor.rename(current)
    slot.rename(anchor)
    home = world / "hosts" / host / "home"
    try:
        result = subprocess.run(
            ["bash", "-c", command],
            check=False,
            env={
                **os.environ,
                "FM_FIXTURE_HARBOR": host,
                "HOME": str(home),
                "XDG_DATA_HOME": str(home / ".local/share"),
            },
        )
    finally:
        anchor.rename(slot)
        current.rename(anchor)
    if (
        peer_operation in ("commit", "receive", "activate", "cancel")
        and (world / (host + ".fail-" + peer_operation + "-after")).exists()
    ):
        sys.exit(255)
    sys.exit(result.returncode)
elif operation in ("control", "watch", "daemon", "tmux"):
    with (world / "stop-calls").open("a") as log:
        log.write(
            json.dumps(
                {
                    "operation": operation,
                    "args": args,
                    "home": os.environ.get("FM_HOME"),
                }
            )
            + "\n"
        )
    if operation == "control":
        assert args == ["fixture-worker", "exit"]
        os.kill(int((world / "worker.pid").read_text()), signal.SIGTERM)
        print("stopped fixture-worker fixture")
    elif operation == "tmux":
        assert args[0] == "-S" and args[1].startswith(
            str(Path(os.environ["FM_HOME"]) / "tmux")
        )
        if args[2] == "display-message":
            print((world / "tmux.pid").read_text().strip())
        elif args[2] == "list-panes" and "#{window_id}" in args[-1]:
            pid = (world / "worker.pid").read_text().strip()
            cwd = Path(os.environ["TREEHOUSE_ROOT"]) / "fixture-worker"
            print(f"firstmate:fm-fixture-worker\t@1\t%1\t{pid}\t{cwd}")
        elif args[2] == "list-panes":
            print(
                (world / "tmux.pid").read_text().strip()
                + "\t"
                + (world / "worker.pid").read_text().strip()
                + "\tbash"
            )
        elif args[2] == "kill-server":
            os.kill(int((world / "tmux.pid").read_text()), signal.SIGTERM)
            Path(args[1]).unlink()
        else:
            raise AssertionError("unexpected tmux stop operation")
    elif operation == "daemon":
        assert (
            len(args) == 2
            and args[0] == "daemon"
            and args[1] in ("start", "stop", "status")
        )
        running = Path(os.environ["NM_HOME"]) / "fixture-daemon-running"
        if args[1] == "status":
            print("daemon running" if running.exists() else "daemon not running")
        elif args[1] == "start":
            running.touch()
        else:
            running.unlink(missing_ok=True)
    else:
        assert args == ["--stop"]
elif operation == "rsync":
    with (world / "copies").open("a") as log:
        log.write(json.dumps({"source": args[-2], "destination": args[-1]}) + "\n")
    if (world / "fail-copy").exists():
        sys.exit(23)
    index = -2 if args[-1].startswith("/") else -1
    host, remote = args[index].split(":", 1)
    host = "desktop" if host == "work" else host
    relative = Path(remote).relative_to(anchor)
    args[index] = str(world / "hosts" / host / "anchor" / relative) + "/"
    result = subprocess.run([os.environ["FM_REAL_RSYNC"], *args], check=False)
    if result.returncode == 0 and (world / "interrupt-copy").exists():
        os.kill(os.getppid(), signal.SIGINT)
        sys.exit(130)
    sys.exit(result.returncode)
else:
    raise SystemExit("unknown fixture operation")
