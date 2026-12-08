"""Cooperative Pi writer transfer for local vessel workers (Linux flock)."""

import contextlib
import fcntl
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import time
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent


def directory(state, task, gen):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}", task) or not re.fullmatch(
        r"s[0-9]+\.[0-9]+\.[0-9]+", gen
    ):
        raise ValueError("invalid Helm worker identity")
    path = state / (task + ".task-tmp") / ("helm." + gen)
    if path.resolve() != path:
        raise ValueError(f"unsafe Helm directory: {path}")
    return path


def open_lock(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise ValueError(f"invalid lock: {path}")
    return os.fdopen(fd, "r+b")


def acquire(stream):
    fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)


def held(path):
    with open_lock(path) as stream:
        try:
            acquire(stream)
        except BlockingIOError:
            return True
        return False


def publish(path, value):
    tmp = path.with_name(f".{path.name}.{secrets.token_hex(8)}")
    tmp.write_text(value)
    tmp.replace(path)


def session_file(name, worktree):
    root = Path(os.environ["PI_CODING_AGENT_SESSION_DIR"]).resolve()
    path = Path(name)
    if (
        not path.is_absolute()
        or path != path.resolve()
        or not path.is_relative_to(root)
        or path.suffix != ".jsonl"
    ):
        raise ValueError(f"not an exact vessel worker session: {path}")
    with path.open() as stream:
        header = json.loads(stream.readline())
    if header.get("type") != "session" or Path(header["cwd"]).resolve() != worktree:
        raise ValueError("Pi session does not belong to this worker worktree")
    return str(path)


def writer_lock(d):
    # All incarnations contend for ONE kernel lock, including a delayed launch
    # from an interrupted transfer. Never unlink it while the task exists.
    return d.parent / "helm-writer.lock"


def request_exit(d, deadline=300):
    if not held(writer_lock(d)):
        return
    owner = json.loads((d / "owner").read_text())
    publish(d / "release", owner["token"])
    end = time.monotonic() + deadline
    while held(writer_lock(d)):
        if time.monotonic() >= end:
            raise ValueError(
                "Pi still owns the session; nothing was force-stopped. Retry helm when idle"
            )
        time.sleep(0.1)


def stop_helm(state, task, meta):
    if not meta.get("helm_gen"):
        return
    d = directory(state, task, meta["helm_gen"])
    if (d / "pending").is_file() and held(writer_lock(d)):
        request_exit(d, 30)


def writer(role, raw_dir, *argv):
    d = Path(raw_dir)
    # This descriptor belongs to Pi itself (not a controller PID). It survives
    # exec and releases on actual exit, including SIGKILL or terminal loss.
    lock = open_lock(writer_lock(d))
    acquire(lock)
    task = d.parent.name.removesuffix(".task-tmp")
    meta = (d.parent.parent / f"{task}.meta").read_text().splitlines()
    gen = d.name.removeprefix("helm.")
    if f"helm_gen={gen}" not in meta or f"spawn_gen={gen}" not in meta:
        raise ValueError(
            "obsolete worker generation; retry the handoff (see fm-anchor.sh --help)"
        )
    os.set_inheritable(lock.fileno(), True)
    token = secrets.token_hex(24)
    if role == "helm":
        session = session_file((d / "pending").read_text(), Path.cwd())
        # Canonical ship/scout launch only: the last positional is the brief.
        # Do not submit it again when the captain opens the conversation.
        argv = [*argv[:-1], "--session", session]
    elif role == "managed":
        if (d / "pending").exists():
            raise ValueError(
                "writer was transferred; retry the handoff (see fm-anchor.sh --help)"
            )
        if (d / "resume").exists():
            session = session_file((d / "resume").read_text(), Path.cwd())
            argv = [*argv[:-1], "--session", session, argv[-1]]
    else:
        raise ValueError("unknown writer role")
    argv = [argv[0], "-e", str(SCRIPTS / "fm-pi-helm.ts"), *argv[1:]]
    os.environ.update(FM_HELM_ROLE=role, FM_HELM_DIRECTORY=str(d), FM_HELM_TOKEN=token)
    os.execvp(argv[0], argv)


@contextlib.contextmanager
def transaction():
    from fm_vessel_recovery import Recovery

    anchor = Path(os.environ["FM_ANCHOR"])
    vessel = os.environ["FM_VESSEL"]
    path = anchor / ".firstmate" / (vessel + ".lock")
    with open_lock(path) as lock:
        acquire(lock)
        fd = lock.fileno()
        if not os.path.samestat(os.fstat(fd), path.lstat()):
            raise ValueError("anchor lock changed; retry helm")
        record = json.loads(
            subprocess.check_output(
                [
                    SCRIPTS / "fm-anchor.sh",
                    "check",
                    "--anchor",
                    anchor,
                    "--vessel",
                    vessel,
                ],
                env={**os.environ, "FM_VESSEL_RECOVERY_FD": str(fd)},
                pass_fds=(fd,),
            )
        )
        recovery = Recovery(anchor, record, fd)
        if recovery.receipt and (
            recovery.receipt["phase"] != "complete" or not recovery.receipt["shutdown"]
        ):
            raise ValueError("finish vessel allstop/aheadfull before taking the helm")
        yield recovery


def binding(recovery, task, gen):
    meta = recovery.metadata(task)
    if (
        gen != meta.get("helm_gen")
        or gen != meta.get("spawn_gen")
        or meta.get("harness") not in ("pi", "pi-signed")
    ):
        raise ValueError(
            "worker incarnation changed or is not Helm-capable; pick again"
        )
    identity = recovery.task_identity(task, meta)
    return directory(recovery.state, task, gen), Path(identity["worktree"])


def last_owner(d):
    if (d / "owner").exists():
        return json.loads((d / "owner").read_text())
    # A relaunch can publish the next generation then die before starting Pi.
    # Its inherited exact session is sufficient only if there is no live writer.
    if held(writer_lock(d)):
        raise ValueError("Pi is starting; retry helm after registration")
    return {"token": None, "role": None, "session": (d / "resume").read_text()}


def takeover(task, gen):
    if not sys.stdin.isatty():
        raise ValueError("helm needs a foreground terminal")
    with contextlib.ExitStack() as transfer:
        with transaction() as recovery:
            d, cwd = binding(recovery, task, gen)
            launcher = d / "local" / "launch.sh"
            if (
                not launcher.exists()
                and (d / "resume").is_file()
                and not held(writer_lock(d))
            ):
                # Spawn published its next generation but was interrupted before
                # staging the recipe. Rebuild through FM, not a stale shell script.
                restore(recovery, task)
                gen = recovery.metadata(task)["spawn_gen"]
                d, cwd = binding(recovery, task, gen)
                launcher = d / "local" / "launch.sh"
            if (
                launcher.resolve() != launcher
                or not launcher.is_file()
                or launcher.stat().st_mode & 0o077
            ):
                raise ValueError("missing private Helm launch recipe")
            gate = transfer.enter_context(open_lock(d / "send.lock"))
            acquire(gate)
            owner = last_owner(d)
            publish(d / "pending", session_file(owner["session"], cwd))
        # An active turn can take minutes to drain. Exclude steers for this
        # worker, not lifecycle operations on the rest of the vessel.
        request_exit(d)
        with transaction() as recovery:
            binding(recovery, task, gen)
            # Reread after shutdown: Pi may have switched sessions before exit.
            owner = last_owner(d)
            session = session_file(owner["session"], cwd)
            publish(d / "pending", session)
            proc = subprocess.Popen(["bash", launcher], cwd=cwd)
            end = time.monotonic() + 30
            while True:
                new = (
                    json.loads((d / "owner").read_text())
                    if (d / "owner").exists()
                    else owner
                )
                if (
                    new["role"] == "helm"
                    and new["token"] != owner["token"]
                    and new["session"] == session
                ):
                    break
                if proc.poll() is not None or time.monotonic() >= end:
                    raise ValueError(
                        "foreground Pi did not confirm the session; retry the handoff (see fm-anchor.sh --help)"
                    )
                time.sleep(0.05)
    status = proc.wait()
    if not (d / "yield").exists() or (d / "yield").read_text() != new["token"]:
        return status
    with transaction() as recovery:
        d, _ = binding(recovery, task, gen)
        if json.loads((d / "owner").read_text())["token"] != new["token"] or held(
            writer_lock(d)
        ):
            raise ValueError("session was taken elsewhere; not restarting the worker")
        restore(recovery, task)
    return 0


def restore(recovery, task):
    if recovery.agent_state(recovery.metadata(task)["window"]) == "alive":
        raise ValueError(
            "managed endpoint already has a live agent; refusing to replace it"
        )
    recovery.run(
        SCRIPTS / "fm-control.sh",
        task,
        "relaunch",
        "--note",
        "The captain yielded the helm. Continue from this Pi conversation and current worktree.",
    )
    meta = recovery.metadata(task)
    d, cwd = binding(recovery, task, meta["spawn_gen"])
    end = time.monotonic() + 30
    while True:
        if (d / "owner").is_file() and held(writer_lock(d)):
            owner = json.loads((d / "owner").read_text())
            if (
                owner["role"] == "managed"
                and session_file(owner["session"], cwd) == (d / "resume").read_text()
            ):
                return
        if time.monotonic() >= end:
            raise ValueError(
                "managed Pi did not acknowledge the returned session; retry the handoff (see fm-anchor.sh --help)"
            )
        time.sleep(0.1)


def reconcile(recovery):
    """An unclean foreground exit needs no operator-edited ownership record."""
    found = False
    for pending in recovery.state.glob("*.task-tmp/helm.*/pending"):
        task = pending.parent.parent.name.removesuffix(".task-tmp")
        if not (recovery.state / f"{task}.meta").is_file():
            continue
        try:
            gen = recovery.metadata(task).get("helm_gen")
            if not gen or pending.parent != directory(recovery.state, task, gen):
                continue
            found = True
            if held(pending.parent / "send.lock") or held(writer_lock(pending.parent)):
                continue
            if not recovery.crew_waiting(task):
                restore(recovery, task)
        except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
            message = f"Helm return not confirmed: {exc}; retry the handoff (see fm-anchor.sh --help)"
            print(f"{task}: {message}", file=sys.stderr)
            if recovery.receipt:
                recovery.notify_primary(task, message, uncertain=True)
    return found


def main(args):
    if args[0] == "writer":
        writer(*args[1:])
    elif args[0] == "take" and len(args) == 3:
        return takeover(*args[1:])
    elif args[0] == "guard" and len(args) == 4:
        d = directory(Path(args[1]).resolve(), args[2], args[3])
        if (d / "pending").is_file() and held(writer_lock(d)):
            raise ValueError(
                f"{args[2]} is at the helm; use /yield in the foreground session or retry the handoff"
            )
    elif args == ["list"]:
        state = Path(os.environ["FM_STATE_OVERRIDE"])
        for path in sorted(state.glob("*.meta")):
            meta = dict(
                row.split("=", 1) for row in path.read_text().splitlines() if "=" in row
            )
            gen = meta.get("helm_gen")
            if (
                gen
                and gen == meta.get("spawn_gen")
                and any(
                    (directory(state, path.stem, gen) / name).is_file()
                    for name in ("owner", "resume")
                )
            ):
                label = "  ".join(filter(None, (meta.get("branch"), meta.get("pr"))))
                print(f"{path.stem}\t{gen}\t{label}")
    else:
        raise ValueError("expected list or take TASK GENERATION")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BlockingIOError:
        sys.exit(
            "fm-anchor helm: another lifecycle operation holds the lock; retry the handoff (see fm-anchor.sh --help)"
        )
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(f"fm-anchor helm: {exc}")
