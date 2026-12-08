"""Host-local allstop receipts and tmux endpoint recovery for anchored vessels."""

import contextlib
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

from fm_raise_anchor import process_info, tmux_server_absent, vessel_environment

SCRIPTS = Path(__file__).resolve().parent
NOTE = (
    "The vessel was fully stopped or its shutdown was interrupted. Continue the original "
    "task from this existing worktree and its durable status and inbox. Review dirty files, "
    "branch and PR state before acting. Preserve existing validation ownership and pending "
    "decisions; do not re-run validation or merge based on this recovery."
)


def plain_reason(stderr):
    """One readable sentence from a failed lifecycle command's error output."""
    errors = [
        line[len("error: ") :].strip()
        for line in (stderr or "").splitlines()
        if line.startswith("error: ")
    ]
    if not errors:
        return "the restart failed with no error message"
    first = errors[0]
    if "not dispatchable in state done" in first:
        return "its backlog item is already done"
    if "not dispatchable in state" in first:
        return "its backlog item is on hold or blocked"
    if "has no backlog item" in first:
        return "it has no backlog item"
    return first.split(";")[0]


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def identity(pid):
    try:
        p = process_info(pid)
    except (FileNotFoundError, ProcessLookupError):
        return None
    return None if p["state"] in ("Z", "X") else [p["pid"], p["start"]]


class Recovery:
    def __init__(self, anchor, record, lock_fd, arrival=False):
        self.options = record["options"]
        self.env = vessel_environment(anchor, record)
        self.env["FM_VESSEL_RECOVERY_FD"] = str(lock_fd)
        self.lock_fd = lock_fd
        self.state = Path(self.options["FM_STATE_OVERRIDE"])
        self.path = self.state / ".vessel-recovery.json"
        self.socket = (
            Path(self.options["TMUX_TMPDIR"]) / f"tmux-{os.getuid()}" / "default"
        )
        self.boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        self.owner = [record["vessel_id"], record["harbor"], digest(self.options)]
        self.receipt = None
        if self.path.is_symlink() or self.path.exists():
            st = self.path.lstat()
            if (
                not stat.S_ISREG(st.st_mode)
                or st.st_uid != os.getuid()
                or st.st_mode & 0o077
            ):
                raise ValueError(f"{self.path}: receipt must be a private regular file")
            try:
                envelope = json.loads(self.path.read_text())
                body = envelope["body"]
                if envelope["sha256"] != digest(body) or body["version"] != 1:
                    raise ValueError("invalid version or checksum")
            except (ValueError, KeyError, TypeError) as exc:
                raise ValueError(
                    f"{self.path}: corrupt allstop receipt: {exc}"
                ) from exc
            transferred = (
                arrival
                and record.get("handoff_id")
                and body.get("handoff_id") == record["handoff_id"]
                and body["owner"]
                == [self.owner[0], record["last_known_harbor"], self.owner[2]]
            )
            if arrival and not transferred and body["phase"] == "complete":
                self.path.unlink()
                return
            if not transferred and (
                body["owner"] != self.owner or body["socket"] != str(self.socket)
            ):
                raise ValueError(
                    f"{self.path}: allstop receipt belongs to a different vessel, harbor or socket"
                )
            self.receipt = body
            if transferred:
                self.adopt_arrival()
            elif arrival and body.get("handoff_id") != record.get("handoff_id"):
                raise ValueError("recovery receipt belongs to another handoff")

    def save(self):
        self.write_state(
            self.path,
            json.dumps({"body": self.receipt, "sha256": digest(self.receipt)}),
        )

    def write_state(self, path, value):
        fd, name = tempfile.mkstemp(prefix=f"{path.name}.", dir=self.state)
        try:
            with os.fdopen(fd, "w") as stream:
                stream.write(value)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(name, path)
            directory = os.open(self.state, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            Path(name).unlink(missing_ok=True)

    def run(self, *args, check=True, quiet=False):
        return subprocess.run(
            args,
            env=self.env,
            pass_fds=(
                (self.lock_fd,)
                if Path(args[0]).name in ("fm-control.sh", "fm-teardown.sh")
                else ()
            ),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if quiet else None,
            text=True,
            check=check,
        )

    def tmux(self, *args, stderr=None):
        # Do not pass the coordination lock into the server's environment.
        return subprocess.check_output(
            ["tmux", "-S", str(self.socket), *args],
            env={**self.env, "FM_VESSEL_RECOVERY_FD": ""},
            text=True,
            stderr=stderr,
        ).strip()

    def prepare_socket_directory(self):
        # tmux -S does not create its socket's parent, and sailing omits the socket tree.
        socket_dir = self.socket.parent
        for directory in (socket_dir.parent, socket_dir):
            try:
                directory.mkdir(mode=0o700)
            except FileExistsError:
                pass
            info = directory.lstat()
            if (
                not stat.S_ISDIR(info.st_mode)
                or info.st_uid != os.getuid()
                or info.st_mode & 0o022
            ):
                raise ValueError(f"unsafe tmux socket directory: {directory}")

    def server(self):
        try:
            before = self.socket.lstat()
        except FileNotFoundError:
            return None
        if not stat.S_ISSOCK(before.st_mode) or before.st_uid != os.getuid():
            raise ValueError(f"not an owned tmux socket: {self.socket}")
        try:
            pid = self.tmux("display-message", "-p", "#{pid}", stderr=subprocess.PIPE)
            proc = identity(int(pid))
            after = self.socket.lstat()
        except subprocess.CalledProcessError as exc:
            # Socket absence alone is not proof that workers stopped.
            if tmux_server_absent(exc.returncode, exc.stderr, self.socket):
                return None
            sys.stderr.write(exc.stderr)
            raise ValueError(f"tmux socket unavailable: {self.socket}") from exc
        except (OSError, ValueError) as exc:
            raise ValueError(f"tmux socket unavailable: {self.socket}") from exc
        if not proc or (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino):
            raise ValueError(f"tmux server changed during inspection: {self.socket}")
        return [self.boot, proc, after.st_dev, after.st_ino]

    def panes(self, server):
        if server is None:
            return {}
        rows = self.tmux(
            "list-panes",
            "-a",
            "-F",
            "#{session_name}:#{window_name}\t#{window_id}\t#{pane_id}\t#{pane_pid}\t#{pane_current_path}",
        )
        result = {}
        for row in rows.splitlines():
            endpoint, window, pane, pid, cwd = row.split("\t", 4)
            result.setdefault(endpoint, []).append(
                [window, pane, identity(int(pid)), cwd]
            )
        if self.server() != server:
            raise ValueError("tmux server changed during window inventory")
        return result

    def metadata(self, task):
        path = self.state / f"{task}.meta"
        if (
            not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", task)
            or path.is_symlink()
            or not path.is_file()
        ):
            raise ValueError(f"invalid vessel task record: {path}")
        meta = {}
        for line in path.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep:
                if key in meta:
                    raise ValueError(f"{task}: duplicate task field {key}")
                meta[key] = value
        return meta

    def task_identity(self, task, meta):
        worktree = Path(meta.get("worktree", ""))
        project = Path(meta.get("project", ""))
        brief = Path(self.options["FM_DATA_OVERRIDE"]) / task / "brief.md"
        if (
            meta.get("backend", "tmux") != "tmux"
            or meta.get("endpoint_task_id", task) != task
            or meta.get("remote_host")
            or meta.get("home")
        ):
            raise ValueError(f"{task}: task record is not a local vessel worker")
        if meta.get("kind", "ship") not in ("ship", "scout"):
            raise ValueError(
                f"{task}: allstop recovery does not own this task kind ({meta['kind']})"
            )
        if (
            not worktree.is_absolute()
            or not worktree.is_dir()
            or not worktree.resolve().is_relative_to(
                Path(self.options["TREEHOUSE_ROOT"])
            )
        ):
            raise ValueError(
                f"{task}: isolated vessel worktree is missing or outside this vessel: {worktree}"
            )
        if not project.is_dir() or not project.resolve().is_relative_to(
            Path(self.options["FM_PROJECTS_OVERRIDE"])
        ):
            raise ValueError(f"{task}: project is not owned by this vessel: {project}")
        if not brief.is_file() or not brief.resolve().is_relative_to(
            Path(self.options["FM_DATA_OVERRIDE"])
        ):
            raise ValueError(f"{task}: missing vessel instructions at {brief}")
        endpoint = meta.get("window", "")
        if not re.fullmatch(r"[A-Za-z0-9_.-]+:fm-" + re.escape(task), endpoint):
            raise ValueError(f"{task}: invalid vessel endpoint {endpoint!r}")
        st = worktree.stat()
        return {
            "endpoint": endpoint,
            "worktree": str(worktree.resolve()),
            "directory": [st.st_dev, st.st_ino],
            "harness": meta.get("harness"),
            "project": str(project.resolve()),
            "brief": str(brief),
            "kind": meta.get("kind", "ship"),
            "branch": meta.get("branch"),
            "mode": meta.get("mode"),
        }

    def crew_waiting(self, task):
        if (self.state / f"{task}.backlog-close").is_file():
            return True
        verdict = self.run(SCRIPTS / "fm-crew-state.sh", task).stdout
        return verdict.startswith(
            (
                "state: done ·",
                "state: parked ·",
                "state: paused · source: review-park",
                "state: working · source: run-step",
            )
        )

    def daemon_running(self):
        if not shutil.which("no-mistakes"):
            return False
        result = self.run("no-mistakes", "daemon", "status")
        status = result.stdout.lower()
        if "not running" in status or "stopped" in status:
            return False
        if "running" in status:
            return True
        raise ValueError("cannot verify the vessel's no-mistakes daemon status")

    def adopt_arrival(self):
        receipt = self.receipt
        tasks = receipt["tasks"]
        if (
            receipt["phase"] != "stopping"
            or not receipt["shutdown"]
            or self.server() is not None
            or set(tasks) != {path.stem for path in self.state.glob("*.meta")}
        ):
            raise ValueError("arrival does not have a verified worker shutdown")
        for task, entry in tasks.items():
            meta = self.metadata(task)
            current = self.task_identity(task, meta)
            # Rsync changes the worktree inode, not the rest of its task identity.
            if (
                entry["outcome"] not in ("stopped", "parked")
                or entry["generation"] != meta.get("spawn_gen")
                or {**current, "directory": entry["identity"]["directory"]}
                != entry["identity"]
            ):
                raise ValueError(f"{task}: arrival does not match the stopped worker")
            entry["identity"] = current
        receipt.update(owner=self.owner, socket=str(self.socket), server=None)
        self.save()

    def after_reboot(self):
        marker = self.state / ".vessel-boot"
        if marker.is_symlink():
            raise ValueError(f"invalid vessel boot marker: {marker}")
        if marker.exists():
            if not marker.is_file():
                raise ValueError(f"invalid vessel boot marker: {marker}")
            previous = marker.read_text().strip()
            if not re.fullmatch(
                r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", previous
            ):
                raise ValueError(f"invalid vessel boot marker: {marker}")
            return previous != self.boot and self.server() is None
        if not any(self.state.glob("*.meta")) or self.server() is not None:
            return False
        # Older launches did not write a marker. Use their recorded kernel identities.
        receipt = self.receipt or {}
        server = receipt.get("replacement_server") or receipt.get("server")
        if server and server[0] != self.boot:
            return True
        return any(
            (terminal := self.worker_terminal(self.metadata(path.stem)))
            and terminal[1] != self.boot
            for path in self.state.glob("*.meta")
        )

    def mark_boot(self):
        path = self.state / ".vessel-boot"
        if not path.exists() or path.read_text().strip() != self.boot:
            self.write_state(path, self.boot + "\n")

    @staticmethod
    def worker_terminal(meta):
        terminal = meta.get("tmux_worker_terminal")
        if terminal:
            match = re.fullmatch(
                r"([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}):[0-9]+:[1-9][0-9]*(?::[0-9]+)?",
                terminal,
            )
            if not match:
                raise ValueError("invalid recorded worker terminal")
            return match
        return None

    def begin_stop(self, *, allow_cold=False):
        previous = self.receipt
        server = self.server()
        cold = allow_cold and server is None
        if cold and previous:
            for old in (previous["server"], previous.get("replacement_server")):
                if old and old[0] == self.boot and identity(old[1][0]) == old[1]:
                    raise ValueError(
                        f"original tmux server unavailable but still running: {self.socket}"
                    )
        stopping = previous is not None and previous["phase"] == "stopping"
        if stopping:
            self.check_tasks()
            if not cold or previous["server"] is None or previous["shutdown"]:
                return
        resuming = previous is not None and previous["phase"] == "resuming"
        replacement = False
        if resuming and not cold:
            server, replacement = self.recovery_server()
        panes = self.panes(server)
        paths = sorted(self.state.glob("*.meta"))
        if resuming and {path.stem for path in paths} != previous["tasks"].keys():
            raise ValueError("task records changed during interrupted resume")
        tasks = {}
        for path in paths:
            task = path.stem
            meta = self.metadata(task)
            prior = previous["tasks"].get(task) if previous else None
            if resuming or stopping:
                published = self.check_task(task, prior, meta)
                task_identity = prior["identity"]
            else:
                published = False
                task_identity = self.task_identity(task, meta)
            endpoint = task_identity["endpoint"]
            workers = panes.get(endpoint, [])
            if not workers:
                if (
                    prior
                    and prior["identity"] == task_identity
                    and prior["generation"] == meta.get("spawn_gen")
                    and (
                        prior["outcome"] == "parked"
                        or (
                            (resuming or stopping)
                            and prior["outcome"] == "stopped"
                            and not published
                        )
                    )
                ):
                    tasks[task] = prior.copy()
                    tasks[task].pop("retry_tx", None)
                    tasks[task].pop("deferred", None)
                    continue
                if (
                    not cold
                    and self.worker_terminal(meta)
                    and not self.terminal_gone(meta)
                ):
                    raise ValueError(
                        f"{task}: original endpoint {endpoint} not found on {self.socket}; no verified stop receipt. Reconnect its original server and retry allstop; do not recreate a lookalike window"
                    )
            elif resuming:
                self.check_recovery_pane(task, prior, workers, replacement)
            elif (
                len(workers) != 1
                or not workers[0][2]
                or not Path(workers[0][3])
                .resolve()
                .is_relative_to(Path(task_identity["worktree"]))
            ):
                raise ValueError(
                    f"{task}: endpoint {endpoint} is ambiguous or is not in its recorded worktree"
                )
            tasks[task] = {
                "identity": task_identity,
                "pane": workers[0][:3] if workers else None,
                "generation": meta.get("spawn_gen"),
                "terminal": meta.get("tmux_worker_terminal"),
                "validation_wait": bool(
                    (stopping and prior["validation_wait"]) or self.crew_waiting(task)
                ),
                "outcome": "pending",
            }
        self.receipt = {
            "version": 1,
            "owner": self.owner,
            "socket": str(self.socket),
            "server": server,
            "tasks": tasks,
            "phase": "stopping",
            "shutdown": False,
            "cold_stop": cold,
            "token": uuid.uuid4().hex,
            "restart_validation": self.daemon_running()
            or bool(
                (resuming or stopping or cold)
                and previous
                and previous["restart_validation"]
            ),
        }
        self.save()

    def check_original_server(self, server):
        old = self.receipt["server"]
        if server == old:
            return
        if server is not None:
            raise ValueError(
                f"tmux socket path reused by a different server: {self.socket}"
            )
        if old and (
            not self.receipt["shutdown"]
            or (old[0] == self.boot and identity(old[1][0]) == old[1])
        ):
            raise ValueError(
                f"original tmux server unavailable without verified shutdown: {self.socket}"
            )

    def recovery_server(self):
        server = self.server()
        replacement = server is not None and server != self.receipt["server"]
        if replacement and (
            self.receipt["phase"] not in ("resuming", "complete")
            or self.tmux("show-options", "-gqv", "@fm-vessel-resume")
            != self.receipt["token"]
        ):
            raise ValueError(
                f"tmux socket path reused by a different server: {self.socket}"
            )
        if server is None:
            old = self.receipt.get("replacement_server")
            if old and old[0] == self.boot and identity(old[1][0]) == old[1]:
                raise ValueError(
                    f"recovery tmux server is unreachable but still running: {self.socket}"
                )
        self.check_original_server(None if replacement else server)
        return server, replacement

    def check_recovery_pane(self, task, entry, current, replacement):
        if len(current) == 1 and current[0][2]:
            owned = (not replacement and current[0][:3] == entry["pane"]) or (
                self.tmux(
                    "show-options", "-wqv", "-t", current[0][0], "@fm-vessel-resume"
                )
                == self.receipt["token"]
            )
            if owned and Path(current[0][3]).resolve().is_relative_to(
                entry["identity"]["worktree"]
            ):
                return
        raise ValueError(
            f"{task}: endpoint {entry['identity']['endpoint']} is not the checkpointed or recovery-owned pane in its recorded worktree"
        )

    def terminal_gone(self, meta):
        terminal = self.worker_terminal(meta)
        return (
            bool(terminal)
            and self.run(
                sys.executable,
                SCRIPTS / "fm-tmux-worker.py",
                "gone",
                terminal[0],
                check=False,
                quiet=True,
            ).returncode
            == 0
        )

    def stop_workers(self, errors=None):
        server = self.server()
        self.check_original_server(server)
        panes = self.panes(server)
        failures = []
        for task, entry in self.receipt["tasks"].items():
            try:
                self.stop_worker(task, entry, panes)
            except (ValueError, OSError, subprocess.CalledProcessError) as error:
                failures.append(str(error))
        if errors is not None:
            errors.extend(failures)
        elif failures:
            raise ValueError("; ".join(failures))
        return server is not None

    def stop_worker(self, task, entry, panes):
        if entry["outcome"] != "pending":
            return
        meta = self.metadata(task)
        self.check_task(task, entry, meta)
        if meta.get("helm_gen"):
            from fm_helm import stop_helm

            stop_helm(self.state, task, meta)
        if entry["pane"] is None:
            terminal = self.worker_terminal(meta)
            if (
                terminal
                and terminal[1] == self.boot
                and self.run(
                    sys.executable,
                    SCRIPTS / "fm-tmux-worker.py",
                    "gone",
                    terminal[0],
                    check=False,
                ).returncode
            ):
                raise ValueError(
                    f"{task}: cannot verify the recorded worker terminal is gone"
                )
            # No pane to stop. Only finish_stop can credit the vessel-wide stop.
            return
        current = panes.get(entry["identity"]["endpoint"], [])
        if not current and not self.worker_terminal(meta):
            # As with cold legacy shutdown, only the vessel-wide stop may credit this absence.
            entry["pane"] = None
            self.save()
            return
        if current and (len(current) != 1 or current[0][:3] != entry["pane"]):
            raise ValueError(
                f"{task}: original pane is unavailable or changed before its stop could be verified"
            )
        result = self.run(SCRIPTS / "fm-control.sh", task, "exit", check=False)
        if result.returncode or not result.stdout.startswith(
            (
                f"stopped {task} ",
                f"already-stopped {task} ",
                f"endpoint-gone {task} ",
            )
        ):
            raise ValueError(f"{task}: fm-control exit did not verify a stopped worker")
        entry["outcome"] = "parked" if entry["validation_wait"] else "stopped"
        self.save()

    def before_server_stop(self):
        server = self.server()
        self.check_original_server(server)
        if server is None:
            return False
        self.receipt["shutdown"] = True
        self.save()
        return True

    def finish_stop(self):
        if self.server() is not None:
            raise ValueError(
                f"tmux server is still running after shutdown: {self.socket}"
            )
        self.check_tasks()
        for entry in self.receipt["tasks"].values():
            if entry["outcome"] == "pending":
                if entry["pane"] is not None:
                    raise ValueError("original pane was not stopped")
                entry["outcome"] = "parked" if entry["validation_wait"] else "stopped"
        self.receipt["shutdown"] = True
        self.receipt.pop("cold_stop", None)
        self.save()

    def check_tasks(self):
        tasks = self.receipt["tasks"]
        if tasks.keys() != {path.stem for path in self.state.glob("*.meta")}:
            raise ValueError("task records changed since allstop")
        for task, entry in tasks.items():
            self.check_task(task, entry, self.metadata(task))

    def check_task(self, task, entry, meta):
        if self.task_identity(task, meta) != entry["identity"]:
            raise ValueError(
                f"{task}: task identity or isolated directory changed since allstop"
            )
        published = meta.get("control_relaunch_tx") == self.relaunch_tx(entry)
        if meta.get("spawn_gen") != entry["generation"] and not published:
            raise ValueError(f"{task}: unexpected worker generation since allstop")
        return published

    def worker_stopped(self, task):
        """Generation-bound stop evidence, shared by normal control and vessel recovery.

        This proves only the old worker stopped; callers must still inspect the
        current endpoint and must never override a live or unreadable endpoint.
        """
        receipt = self.receipt
        entry = receipt and receipt["tasks"].get(task)
        if (
            not entry
            or not receipt["shutdown"]
            or receipt.get("cold_stop")
            or entry["outcome"] not in ("stopped", "parked")
        ):
            return False
        meta = self.metadata(task)
        return (
            not self.check_task(task, entry, meta)
            and meta.get("spawn_gen") == entry["generation"]
            and (
                "terminal" not in entry
                or meta.get("tmux_worker_terminal") == entry["terminal"]
            )
        )

    def relaunch_tx(self, entry):
        return entry.get("retry_tx", self.receipt["token"])

    def agent_state(self, endpoint):
        return self.run(
            "bash",
            "-c",
            'set -eu; . "$1/fm-backend.sh"; fm_backend_agent_state tmux "$2"',
            "bash",
            SCRIPTS,
            endpoint,
        ).stdout.strip()

    def turn_acknowledged(self, task, meta):
        if not meta.get("busy_gen"):
            return False
        return (
            self.run(
                "bash",
                "-c",
                """set -eu
. "$1/fm-busy-lib.sh"
fm_busy_turn_started "$2" "$3" "$4" "$5" && exit 0
# Compatibility for an already-running generation created before the durable marker.
[ "$(fm_busy_current_gen "$2" "$3")" = "$5" ]
read -r state source _ _ <<< "$(fm_busy_record_read "$2" "$3")"
[ "$state" = busy ]
case "$source" in ''|fm-*) exit 1 ;; esac
fm_busy_source_trusted "$4" "$source"
""",
                "bash",
                SCRIPTS,
                self.state,
                task,
                meta["harness"],
                meta["busy_gen"],
                check=False,
            ).returncode
            == 0
        )

    def resume(self):
        if not self.receipt:
            legacy = next(iter(sorted(self.state.glob("*.meta"))), None)
            if legacy:
                raise ValueError(
                    f"{legacy.stem}: no allstop receipt; run allstop first to reconcile the vessel's workers"
                )
            return
        completed = self.receipt["phase"] == "complete"
        retry_tasks = {
            task
            for task, entry in self.receipt["tasks"].items()
            if entry.get("attention")
        }
        if completed and not retry_tasks:
            self.report_deferred()
            return
        if self.receipt.get("cold_stop"):
            raise ValueError(
                "vessel shutdown is incomplete; retry allstop before aheadfull"
            )
        server, replacement = self.recovery_server()
        if server is None:
            self.prepare_socket_directory()
        if not completed:
            self.check_tasks()
        if not completed:
            self.receipt["phase"] = "resuming"
        if replacement:
            self.receipt["replacement_server"] = server
        self.save()
        if self.receipt["restart_validation"] and not self.daemon_running():
            self.run("no-mistakes", "daemon", "start")
            deadline = time.monotonic() + 15
            while not self.daemon_running():
                if time.monotonic() >= deadline:
                    raise ValueError("vessel validation daemon did not become healthy")
                time.sleep(0.25)
        for task, entry in self.receipt["tasks"].items():
            if completed and task not in retry_tasks:
                continue
            try:
                self.resume_task(task, entry)
                entry.pop("attention", None)
                self.save()
            except (ValueError, OSError, subprocess.CalledProcessError) as error:
                # Task-local uncertainty must not strand unrelated work or its supervisor.
                entry.update(attention=True, reason=str(error))
                self.save()
        self.receipt["phase"] = "complete"
        self.save()
        self.report_deferred()

    def resume_task(self, task, entry):
        if entry.get("deferred"):
            return
        meta = self.metadata(task)
        published = self.check_task(task, entry, meta)
        if entry["validation_wait"]:
            # A pause declaration is not a durable owner, and a completed wait may clear.
            if self.crew_waiting(task):
                return
            entry.update(validation_wait=False, outcome="stopped")
            self.save()
        server, replacement = self.recovery_server()
        panes = self.panes(server)
        token = self.receipt["token"]
        endpoint = entry["identity"]["endpoint"]
        current = panes.get(endpoint, [])
        meta = self.metadata(task)
        published = self.check_task(task, entry, meta)
        if not current:
            if (published or entry["outcome"] == "pending") and self.terminal_gone(
                meta
            ):
                entry.update(
                    generation=meta.get("spawn_gen"),
                    terminal=meta.get("tmux_worker_terminal"),
                    outcome="stopped",
                    retry_tx=uuid.uuid4().hex,
                )
                published = False
                self.save()
            if entry["outcome"] != "stopped" or published:
                raise ValueError(
                    f"{task}: missing endpoint {endpoint} without a verified stop for this launch"
                )
            session, window = endpoint.split(":", 1)
            if server is None:
                self.prepare_socket_directory()
                self.tmux(
                    "new-session",
                    "-d",
                    "-s",
                    session,
                    "-c",
                    self.options["FM_HOME"],
                    ";",
                    "set-option",
                    "-g",
                    "@fm-vessel-resume",
                    token,
                )
                server = self.server()
                if (
                    server is None
                    or self.tmux("show-options", "-gqv", "@fm-vessel-resume") != token
                ):
                    raise ValueError(
                        "could not verify the newly created recovery tmux server"
                    )
                replacement = True
                self.receipt["replacement_server"] = server
                self.save()
            elif (
                session
                not in self.tmux("list-sessions", "-F", "#{session_name}").splitlines()
            ):
                self.tmux(
                    "new-session",
                    "-d",
                    "-s",
                    session,
                    "-c",
                    self.options["FM_HOME"],
                )
            target = f"={session}:={window}"
            self.tmux(
                "new-window",
                "-d",
                "-t",
                f"={session}:",
                "-n",
                window,
                "-c",
                entry["identity"]["worktree"],
                ";",
                "set-option",
                "-w",
                "-t",
                target,
                "@fm-vessel-resume",
                token,
                ";",
                "set-option",
                "-w",
                "-t",
                target,
                "automatic-rename",
                "off",
            )
            current = self.panes(server).get(endpoint, [])
            if len(current) == 1:
                entry["pane"] = current[0][:3]
                self.save()
        self.check_recovery_pane(task, entry, current, replacement)
        state = self.agent_state(endpoint)
        if state == "alive" and published:
            self.wait_for_turn(task, self.relaunch_tx(entry))
            return
        if state == "alive" and entry["outcome"] == "pending":
            print(f"{task}: left the original live worker intact", file=sys.stderr)
            return
        if state != "dead":
            raise ValueError(
                f"{task}: endpoint {endpoint} reads {state}; refusing to repeat an uncertain launch or stop"
            )
        if (published or "retry_tx" in entry) and self.crew_waiting(task):
            entry.update(
                generation=meta.get("spawn_gen"),
                terminal=meta.get("tmux_worker_terminal"),
                validation_wait=True,
                outcome="parked",
                retry_tx=uuid.uuid4().hex,
            )
            self.save()
            print(
                f"{task}: left stopped because work is complete or waiting",
                file=sys.stderr,
            )
            return
        if not self.receipt["shutdown"]:
            raise ValueError(
                f"{task}: vessel shutdown is incomplete; finish allstop before replacing stopped workers"
            )
        if published:
            # Keep the pane's ownership token, but never credit the previous launch as this retry.
            entry.update(
                generation=meta.get("spawn_gen"),
                terminal=meta.get("tmux_worker_terminal"),
                outcome="stopped",
                retry_tx=uuid.uuid4().hex,
            )
            self.save()
        tx = self.relaunch_tx(entry)
        self.env["FM_VESSEL_RELAUNCH_TX"] = tx
        print(f"{task}: restarting its worker...", file=sys.stderr)
        result = self.relaunch(task)
        if result.returncode:
            self.check_recovery_pane(
                task, entry, self.panes(server).get(endpoint, []), replacement
            )
            if (
                self.check_task(task, entry, self.metadata(task))
                or self.agent_state(endpoint) != "dead"
            ):
                sys.stderr.write(result.stderr or "")
                raise ValueError(
                    f"{task}: relaunch did not complete; retry aheadfull to reconcile the original endpoint and transaction"
                )
            self.defer_relaunch(task, entry, plain_reason(result.stderr))
            return
        self.wait_for_turn(task, tx)

    def relaunch(self, task):
        return self.run(
            SCRIPTS / "fm-control.sh",
            task,
            "relaunch",
            "--note",
            NOTE,
            check=False,
            quiet=True,
        )

    def deferred_current(self, task, entry):
        """A completed receipt never grants authority over a reused task ID."""
        try:
            meta = self.metadata(task)
            same = (
                self.task_identity(task, meta) == entry["identity"]
                and meta.get("spawn_gen") == entry["generation"]
                and meta.get("control_relaunch_tx") != self.relaunch_tx(entry)
                and (
                    "terminal" not in entry
                    or meta.get("tmux_worker_terminal") == entry["terminal"]
                )
            )
        except (ValueError, OSError):
            same = False
        if not same:
            entry.pop("deferred", None)
            self.save()
        return same

    def stopped_workers(self):
        stopped = []
        for task, entry in self.receipt["tasks"].items():
            if not entry.get("deferred") or not self.deferred_current(task, entry):
                continue
            try:
                server, replacement = self.recovery_server()
                current = self.panes(server).get(entry["identity"]["endpoint"], [])
                if current:
                    self.check_recovery_pane(task, entry, current, replacement)
                    if self.agent_state(entry["identity"]["endpoint"]) != "dead":
                        raise ValueError("the deferred endpoint is not proven stopped")
                if not self.worker_stopped(task):
                    raise ValueError(
                        "the deferred worker has no matching stop evidence"
                    )
            except (ValueError, subprocess.CalledProcessError, OSError) as error:
                entry.update(attention=True, reason=str(error))
                entry.pop("deferred", None)
                self.save()
                self.notify_primary(task, str(error), uncertain=True)
                continue
            stopped.append(task)
        return stopped

    def retry_deferred(self, task, entry):
        if not self.deferred_current(task, entry):
            return False
        entry.pop("deferred", None)
        entry["retry_tx"] = uuid.uuid4().hex
        # A per-task retry must not revive the completed fleet snapshot after a crash.
        entry["attention"] = True
        self.save()
        try:
            self.resume_task(task, entry)
            entry.pop("attention", None)
        except (ValueError, OSError, subprocess.CalledProcessError) as error:
            entry.update(attention=True, reason=str(error))
            self.notify_primary(task, str(error), uncertain=True)
        self.receipt["phase"] = "complete"
        self.save()
        return not (entry.get("deferred") or entry.get("attention"))

    def report_deferred(self):
        """Settle every worker recovery could not restart: ask the captain what to
        do with each one, or, with no terminal to ask on, say plainly what
        happens next and hand it to the primary."""
        for task, entry in self.receipt["tasks"].items():
            if not entry.get("attention"):
                continue
            if not (self.state / f"{task}.meta").exists():
                entry.pop("attention", None)
                self.save()
                continue
            reason = entry["reason"]
            print(
                f"{task}: recovery needs reconciliation ({reason}); no duplicate was launched.",
                file=sys.stderr,
            )
            self.notify_primary(task, reason, uncertain=True)
        stopped = self.stopped_workers()
        if not stopped:
            return
        with contextlib.ExitStack() as stack:
            try:
                tty = stack.enter_context(open("/dev/tty", "r+"))
            except OSError:
                tty = None
            self.settle_stopped(stopped, tty)

    def settle_stopped(self, stopped, tty):
        print(
            f"\n{len(stopped)} worker(s) could not be restarted. Their work is saved.",
            file=sys.stderr,
        )
        for task in stopped:
            entry = self.receipt["tasks"][task]
            reason = entry.get("reason") or "the restart failed"
            print(f"\n  {task}: {reason}", file=sys.stderr)
            print(f"  work saved in: {entry['identity']['worktree']}", file=sys.stderr)
            while tty:
                tty.write(
                    "  [r] try restarting it again\n"
                    "  [d] discard it (stop tracking the task, delete its worktree)\n"
                    "  [l] leave it stopped (firstmate will handle it, and you'll be asked again next launch)\n"
                    "  choice [r/d/l]: "
                )
                tty.flush()
                choice = tty.readline().strip().lower()
                if choice in ("", "l"):
                    print(
                        "  left stopped; firstmate has been told and you'll be asked again next launch.",
                        file=sys.stderr,
                    )
                    break
                if choice in ("r", "d") and not self.deferred_current(task, entry):
                    print(
                        f"  {task}: its identity changed; the old recovery request was retired.",
                        file=sys.stderr,
                    )
                    break
                if choice == "r":
                    if self.retry_deferred(task, entry):
                        print(f"  {task}: restarted.", file=sys.stderr)
                        break
                    print(
                        f"  {task}: still needs recovery: {entry.get('reason', 'identity changed')}",
                        file=sys.stderr,
                    )
                    if entry.get("attention") or not entry.get("deferred"):
                        break
                    continue
                if choice == "d":
                    if task not in self.stopped_workers():
                        print(
                            f"  {task}: no longer proven stopped; nothing was discarded.",
                            file=sys.stderr,
                        )
                        break
                    result = self.run(
                        SCRIPTS / "fm-teardown.sh",
                        task,
                        "--force",
                        check=False,
                        quiet=True,
                    )
                    if result.returncode == 0:
                        print(f"  {task}: discarded and cleaned up.", file=sys.stderr)
                        entry.pop("deferred", None)
                        self.save()
                        break
                    print(
                        f"  {task}: cleanup failed: {plain_reason(result.stderr)}",
                        file=sys.stderr,
                    )
                    continue
            else:
                print(
                    "  left stopped; firstmate has been told and you'll be asked again next launch.",
                    file=sys.stderr,
                )
            if entry.get("deferred"):
                self.notify_primary(task, entry.get("reason", reason))

    def notify_primary(self, task, reason, *, uncertain=False):
        message = (
            f"{task} could not be restarted after the vessel stop ({reason}); its work is saved. "
            f"Restart it (bin/fm-control.sh {task} relaunch) or, if the captain agrees, discard it."
        )
        if uncertain:
            message = (
                f"{task} recovery needs reconciliation ({reason}); its work is saved. "
                "Inspect its current worker and validation ownership through the normal recovery "
                "workflow. Do not infer it stopped or dispatch a duplicate. Other work may continue."
            )
        result = self.run(
            "bash",
            "-c",
            """set -eu
. "$1/fm-wake-lib.sh"
fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 2
trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
fm_wake_queued_carries_locked check "$2" "$3" || fm_wake_append_locked check "$2" "$3"
""",
            "bash",
            SCRIPTS,
            f"vessel-relaunch:{self.receipt['token']}:{task}",
            f"check: vessel recovery: {message}",
            check=False,
            quiet=True,
        )
        if result.returncode:
            print(
                f"{task}: could not queue recovery notice: {result.stderr}",
                file=sys.stderr,
            )

    def defer_relaunch(self, task, entry, reason):
        print(f"{task}: could not restart ({reason})", file=sys.stderr)
        entry.update(outcome="stopped", deferred=True, reason=reason)
        self.save()

    def wait_for_turn(self, task, tx):
        entry = self.receipt["tasks"][task]
        if entry.get("acknowledged_tx") == tx:
            return
        meta = self.metadata(task)
        sources = self.run(
            "bash",
            "-c",
            '. "$1/fm-busy-lib.sh"; fm_busy_sources_for_harness "$2"',
            "bash",
            SCRIPTS,
            meta["harness"],
        ).stdout.strip()
        if not sources:
            if (
                meta.get("control_relaunch_tx") != tx
                or self.agent_state(entry["identity"]["endpoint"]) != "alive"
            ):
                raise ValueError(f"{task}: replacement process was not confirmed")
            entry.update(acknowledged_tx=tx, acknowledgement="process")
            self.save()
            print(
                f"{task}: worker relaunched; this runtime does not expose native turn acknowledgement",
                file=sys.stderr,
            )
            return
        deadline = time.monotonic() + 30
        while True:
            meta = self.metadata(task)
            if meta.get("control_relaunch_tx") == tx and self.turn_acknowledged(
                task, meta
            ):
                entry.update(acknowledged_tx=tx, acknowledgement="native-turn")
                self.save()
                print(
                    f"{task}: worker began processing its recovered instructions",
                    file=sys.stderr,
                )
                return
            if (
                self.agent_state(entry["identity"]["endpoint"]) != "alive"
                or time.monotonic() >= deadline
            ):
                raise ValueError(
                    f"{task}: replacement was published but no native turn was confirmed; inspect the existing worker, do not dispatch a duplicate"
                )
            time.sleep(0.25)
