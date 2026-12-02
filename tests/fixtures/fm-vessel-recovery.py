"""tmux and lifecycle tool seam for portable vessel transaction fault injection."""

import json
import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

mode, *args = sys.argv[1:]
world = Path(os.environ["FM_TEST_RECOVERY_WORLD"])
state = Path(os.environ["FM_STATE_OVERRIDE"])
file = world / "tmux.json"
server = json.loads(file.read_text())
sock = Path(os.environ["TMUX_TMPDIR"]) / f"tmux-{os.getuid()}" / "default"


def bind():
    with socket.socket(socket.AF_UNIX) as stream:
        try:
            stream.bind(str(sock))
        except OSError as error:
            sys.exit(f"error creating {sock} ({error.strerror})")


def save():
    file.write_text(json.dumps(server))


if mode == "tmux":
    command = args[2]
    panes = server["panes"]
    stale = world / "stale-socket"
    if stale.exists():
        if command not in ("display-message", "new-session"):
            sys.exit(f"unexpected {command} for a stale socket")
        if command == "display-message":
            sys.exit(f"no server running on {sock}")
        sock.unlink()
        stale.unlink()
    if command == "display-message":
        print(server["pid"])
    elif command == "list-panes":
        if args[-1].startswith("#{pid}"):
            for pane in panes.values():
                print(f"{server['pid']}\t{pane['pid']}\tbash")
        else:
            for name, pane in panes.items():
                print(
                    f"{name}\t@{pane['index']}\t%{pane['index']}\t{pane['pid']}\t{pane['cwd']}"
                )
    elif command == "kill-server":
        if (world / "fail-server-stop").exists():
            sys.exit("fixture refused server stop")
        sock.unlink()
        os.kill(server["pid"], signal.SIGTERM)
        server["panes"] = {}
        save()
    elif command == "list-sessions":
        print("\n".join(server["sessions"]))
    elif command == "new-session":
        session = args[args.index("-s") + 1]
        if not sock.exists():
            bind()
            server.update(pid=server["replacement_pid"], token=args[-1], sessions=[])
        if session in server["sessions"]:
            sys.exit("duplicate session")
        server["sessions"].append(session)
        save()
    elif command == "new-window":
        session = args[args.index("-t") + 1].removeprefix("=").removesuffix(":")
        name = f"{session}:" + args[args.index("-n") + 1]
        if session not in server["sessions"] or name in panes:
            sys.exit("missing session or duplicate endpoint")
        panes[name] = {
            "index": max((pane["index"] for pane in panes.values()), default=0) + 1,
            "pid": server["pane_pid"],
            "cwd": args[args.index("-c") + 1],
            "state": "dead",
            "token": args[args.index("@fm-vessel-resume") + 1],
        }
        save()
        if (world / "fail-window").exists():
            (world / "fail-window").unlink()
            print(
                "fixture lost window publication acknowledgement",
                file=sys.stderr,
                flush=True,
            )
            os.kill(os.getppid(), signal.SIGKILL)
            sys.exit(1)
    elif command == "show-options":
        if "-t" not in args:
            print(server.get("token", ""))
        else:
            index = int(args[args.index("-t") + 1][1:])
            print(next(x for x in panes.values() if x["index"] == index)["token"])
    else:
        sys.exit(f"unexpected tmux command: {args}")
elif mode == "crew":
    print(
        "state: paused · source: status"
        if (world / f"{args[0]}-paused").exists()
        else (
            "state: parked · source: run-step"
            if (args[0] == "parked" and not (world / "parked-wait-cleared").exists())
            or (world / f"{args[0]}-now-waiting").exists()
            else "state: working · source: pane"
        )
    )
elif mode == "watch":
    pass
elif mode == "agent":
    print(server["panes"][args[0]]["state"])
elif mode == "daemon":
    health = world / "validation-running"
    if args == ["daemon", "status"]:
        print("daemon running" if health.exists() else "daemon not running")
    elif args == ["daemon", "stop"]:
        if (world / "active-pipeline-record").exists():
            sys.exit(
                "refusing daemon stop because 1 active pipeline runs are in progress"
            )
        health.unlink(missing_ok=True)
    elif args == ["daemon", "start"]:
        health.touch()
        with (world / "starts").open("a") as stream:
            stream.write("validation\n")
    else:
        sys.exit(f"unexpected daemon command: {args}")
elif mode == "control":
    task, verb, *_ = args
    meta = state / f"{task}.meta"
    endpoint = next(
        line.removeprefix("window=")
        for line in meta.read_text().splitlines()
        if line.startswith("window=")
    )
    pane = server["panes"].get(endpoint)
    if pane is None:
        terminal = dict(
            line.split("=", 1) for line in meta.read_text().splitlines()
        ).get("tmux_worker_terminal")
        if (
            verb != "exit"
            or not terminal
            or subprocess.call(
                [
                    sys.executable,
                    str(world / "core/bin/fm-tmux-worker.py"),
                    "gone",
                    terminal,
                ]
            )
        ):
            sys.exit("missing endpoint without proven terminal absence")
        print(f"endpoint-gone {task} harness=pi")
        sys.exit(0)
    if verb == "exit":
        if (world / "refuse-stop").exists() and task == "dirty":
            sys.exit("fixture refused to stop")
        pane["state"] = "dead"
        save()
        print(f"stopped {task} harness=pi")
    elif verb == "relaunch":
        tx = os.environ["FM_VESSEL_RELAUNCH_TX"]
        assert (
            f"control_relaunch_tx={tx}" not in meta.read_text().splitlines()
        ), "reusing a published transaction would credit the old launch"
        if (world / f"{task}-backlog-done").exists():
            sys.exit(
                f"error: this home's backlog item {task} is not dispatchable in state done no no"
            )
        if (world / "ambiguous-before-publication").exists():
            (world / "ambiguous-before-publication").unlink()
            pane["state"] = "ambiguous"
            save()
            sys.exit("fixture interrupted before publishing the replacement")
        with (world / "launches").open("a") as stream:
            stream.write(task + "\n")
        if (world / "block-launch").exists():
            (world / "blocked").touch()
            for _ in range(200):
                if not (world / "block-launch").exists():
                    break
                time.sleep(0.05)
            else:
                sys.exit("fixture timed out waiting to publish")
        assert pane["state"] == "dead", "relaunch would duplicate a live worker"
        generation = f"test-gen-{len((world / 'launches').read_text().splitlines())}"
        updated = {
            "control_relaunch_tx": tx,
            "busy_gen": generation,
            "spawn_gen": generation,
        }
        kept = [
            line
            for line in meta.read_text().splitlines()
            if line.partition("=")[0] not in updated
        ]
        meta.write_text(
            "\n".join(kept + [f"{k}={v}" for k, v in updated.items()]) + "\n"
        )
        (state / f"{task}.busy-gen").write_text(f"{generation}\n")
        (state / f"{task}.busy-state").write_text(
            f"v1 gen={generation} seq=1 state=busy source=pi-ext event=agent-start ts=1\n"
        )
        pane["state"] = "alive"
        if (world / "session-end-only").exists():
            (state / f"{task}.busy-state").write_text(
                f"v1 gen={generation} seq=1 state=idle source=pi-ext event=session-end ts=1\n"
            )
            pane["state"] = "dead"
        save()
        if (world / "fail-launch").exists():
            (world / "fail-launch").unlink()
            print(
                "fixture interrupted after publishing the replacement",
                file=sys.stderr,
                flush=True,
            )
            os.kill(os.getppid(), signal.SIGKILL)
            sys.exit(1)
    else:
        sys.exit(f"unexpected lifecycle verb: {verb}")
