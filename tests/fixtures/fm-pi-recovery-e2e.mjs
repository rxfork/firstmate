// Real Pi replacement and provider input; only external services use fixtures.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const rpcMode = process.argv.includes("--rpc");
const lab = mkdtempSync(join(tmpdir(), "fm-pi-recovery-"));
const project = join(lab, "source");
const home = join(lab, "current-home");
const state = join(home, "state");
const sessions = join(lab, "sessions");
const fakebin = join(lab, "bin");
const socket = `fm-pi-recovery-${process.pid}`;
const pi = process.env.PROBE_PI ?? "pi";
const tmux = process.env.PROBE_TMUX;
const fakePr = "https://github.com/example/widget/pull/21";
const trace = join(lab, "trace.jsonl");
const env = { PATH: `${fakebin}:${process.env.PATH}`, HOME: lab, TERM: "xterm-256color", PI_OFFLINE: "1",
  PI_CODING_AGENT_DIR: join(lab, "agent"), FM_HOME: home, FM_ROOT_OVERRIDE: project,
  PROBE_TRACE: trace, PROBE_TMUX: tmux, PROBE_SOCKET: socket, FM_SESSION_START_TIMEOUT: "40",
  PROBE_LINKED_ROOT: join(lab, "linked-worktree"),
  GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" };
const shQuote = (s) => "'" + s.replaceAll("'", "'\\''") + "'";
const run = (cmd, args, extra = {}) => execFileSync(cmd, args, { encoding: "utf8", env, cwd: project, timeout: 40_000, ...extra }).trim();
const mux = (...args) => run(tmux, ["-L", socket, "-f", "/dev/null", ...args]);
const fm = (name, ...args) => run(join(project, "bin", `fm-${name}.sh`), args);
const write = (path, bytes, mode) => {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, bytes, { mode });
};
const script = (path, body) => write(path, "#!/usr/bin/env bash\n" + body, 0o755);
const log = () => existsSync(trace) ? readFileSync(trace, "utf8").trim().split("\n").filter(Boolean).map(JSON.parse) : [];
const pause = () => new Promise((done) => setTimeout(done, 40));
let processHost, exited, stderr = "", seq = 0;
const responses = [];
const waitFor = async (check, description) => {
  for (let i = 0; i < 750; i++) {
    const value = check();
    if (value) return value;
    if (processHost?.exitCode !== null && processHost?.exitCode !== undefined) break;
    await pause();
  }
  throw new Error(`${description}\n${stderr}${rpcMode ? "" : mux("capture-pane", "-p", "-t", "primary:main", "-S", "-60")}`);
};
const rpc = async (type, fields = {}) => {
  const id = String(++seq);
  processHost.stdin.write(JSON.stringify({ id, type, ...fields }) + "\n");
  const reply = await waitFor(() => responses.find((x) => x.id === id), type);
  assert.ok(reply.success, JSON.stringify(reply));
  return reply.data;
};
const send = async (text) => {
  if (rpcMode) return rpc("prompt", { message: text });
  mux("send-keys", "-t", "primary:main", "-l", text);
  mux("send-keys", "-t", "primary:main", "Enter");
};
const currentSession = () => log().filter((x) => x.kind === "session").at(-1)?.id;
const calls = (id) => log().filter((x) => x.kind === "provider" && x.id === id);
const settled = (id) => log().some((x) => x.kind === "settled" && x.id === id);
const replace = async (watcherFirst = false) => {
  const old = currentSession();
  if (watcherFirst) write(join(state, "watcher-first"), "");
  if (rpcMode) await rpc("new_session");
  else await send("/new");
  return waitFor(() => currentSession() !== old && currentSession(), "native replacement did not activate");
};

try {
  mkdirSync(project);
  run("git", ["init", "-q", "-b", "main"]);
  write(join(project, "AGENTS.md"), "# Isolated native recovery test\n");
  run("git", ["add", "AGENTS.md"]);
  run("git", ["-c", "user.name=Firstmate tests", "-c", "user.email=tests@example.invalid", "commit", "-qm", "fixture"]);
  cpSync(join(root, "bin"), join(project, "bin"), { recursive: true });
  cpSync(join(root, ".pi", "extensions"), join(project, ".pi", "extensions"), { recursive: true });
  for (const dir of [state, join(home, "data"), join(home, "config"), sessions]) mkdirSync(dir, { recursive: true });
  write(join(home, "config", "backlog-backend"), "manual\n");
  write(join(home, "data", "backlog.md"), "## In flight\n\n## Queued\n\n## Done\n");
  const preferences = (rule) => write(join(home, "data", "captain.md"), `${rule}\nUse the current home’s work-list rules.\n`);
  preferences("RULE_INITIAL");
  script(join(project, "bin/fm-turnend-guard.sh"), "exit 0\n"); // Watcher lifecycle is independently exercised by the existing live suite.
  const wrapper = join(project, "bin/fm-sessionstart-run.sh");
  renameSync(wrapper, wrapper.replace(/\.sh$/, ".real.sh"));
  script(wrapper, `
if [ "$2" = new ] && [ -f "$FM_HOME/state/inject-startup-failure" ]; then exit 1; fi
if [ "$2" = new ] && [ -f "$FM_HOME/state/inject-stale-failure" ]; then
  printf 'RULE_OLD_STALE\\nPI_RECOVERY_PREFERENCES old-token\\nPI_SESSION_RECOVERY old-token complete\\n'
  exit 0
fi
exec "\${0%.sh}.real.sh" "$@"
`);
  script(join(fakebin, "no-mistakes"), `
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) || exit 0
case "$branch:$*" in
  keyed:axi) printf 'count: 1 of 1 total\\nruns[1]{id,branch,status,head,pr}:\\n  run-keyed,keyed,running,%s,\\n' "$(git rev-parse HEAD)";;
  green:axi) printf 'count: 1 of 1 total\\nruns[1]{id,branch,status,head,pr}:\\n  run-green,green,completed,%s,${fakePr}\\n' "$(git rev-parse HEAD)";;
  keyed:'axi status'*) printf 'run:\\n  id: run-keyed\\n  branch: keyed\\n  status: running\\n  head: %s\\n  pr: ""\\n' "$(git rev-parse HEAD)";;
  green:'axi status'*) printf 'run:\\n  id: run-green\\n  branch: green\\n  status: completed\\n  outcome: checks-passed\\n  head: %s\\n  pr: ${fakePr}\\n' "$(git rev-parse HEAD)";;
esac
`);
  script(join(fakebin, "tmux"), rpcMode ? `
case "$1:$*" in
  list-windows:*primary*) printf '%s\\n' fm-active fm-idle fm-keyed fm-green fm-external ;;
  display-message:*pane_current_command*) printf 'pi\\n' ;;
  capture-pane:*) printf 'quiet pane\\n' ;;
  *) exit 1 ;;
esac
` : 'exec "$PROBE_TMUX" -L "$PROBE_SOCKET" "$@"\n');
  write(join(project, "probe.ts"), `
import { appendFileSync, existsSync } from "node:fs";
import { createFauxCore, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
const trace = process.env.PROBE_TRACE;
const state = process.env.FM_HOME + "/state";
const log = (row) => appendFileSync(trace, JSON.stringify(row) + "\\n");
export default function(pi) {
  let id = "";
  const fake = createFauxCore({ api: "recovery-test", provider: "recovery-test", models: [{
    id: "probe", name: "Recovery probe", reasoning: false, input: ["text"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 100000, maxTokens: 512,
  }], tokenSize: { min: 1, max: 1 } });
  pi.registerProvider("recovery-test", { baseUrl: "http://127.0.0.1/unused", apiKey: "fixture", api: fake.api, models: fake.models,
    streamSimple(model, context, opts) {
      const messages = context.messages.map((m) => typeof m.content === "string" ? m.content :
        m.content?.filter((p) => p.type === "text").map((p) => p.text).join("\\n") ?? "");
      const all = messages.join("\\n");
      log({ kind: "provider", id, all });
      const ack = all.match(/WAKE_ACK_REQUIRED: after handling completes run (bin\\/fm-wake-drain.sh --ack-through [1-9][0-9]* --recovery-generation [A-Za-z0-9._-]+)/)?.[1];
      const presentOnly = all.includes("PRESENT_WAKE_WITHOUT_ACK") && !all.includes("WAKE_ACK_REQUIRED:");
      const command = !context.messages.some((m) => m.role === "toolResult") && (
        presentOnly ? "bin/fm-wake-drain.sh" :
        all.includes("Run \\x60bin/fm-session-start.sh\\x60 now, exactly once") ? "bin/fm-session-start.sh" : ack);
      fake.setResponses([command ? fauxAssistantMessage([fauxToolCall("bash", {command}, {id:"recovery-tool"})], { stopReason: "toolUse" }) :
        fauxAssistantMessage([fauxText("RECOVERY_PROBE_SETTLED")])]);
      return fake.streamSimple(model, context, opts);
    },
  });
  pi.on("session_start", (event, ctx) => {
    id = ctx.sessionManager.getSessionId();
    if (existsSync(state + "/linked-scope")) process.env.FM_ROOT_OVERRIDE = process.env.PROBE_LINKED_ROOT;
    log({ kind: "session", id, reason: event.reason, pid: process.pid });
    if (event.reason === "new" && existsSync(state + "/watcher-first")) {
      // Same Pi follow-up delivery path as the watcher owner, without a polling race.
      setTimeout(() => void pi.sendUserMessage("FIRST_WATCHER_NOTIFICATION", { deliverAs: "followUp" }), 80);
    }
  });
  pi.on("context", (event) => {
    if (existsSync(state + "/inject-delivery-failure")) {
      return { messages: event.messages.filter((m) => m.customType !== "firstmate-sessionstart-nudge") };
    }
  });
  pi.on("agent_settled", () => log({ kind: "settled", id }));
}
`);
  const args = ["--approve", "--offline", "--no-mcp", "--no-context-files", "--no-skills", "--no-extensions",
    "--session-dir", sessions, "-e", "probe.ts", "-e", ".pi/extensions/fm-primary-turnend-guard.ts",
    "--model", "recovery-test/probe", "--thinking", "off", "--tools", "bash"];
  if (rpcMode) {
    processHost = spawn(pi, ["--mode", "rpc", ...args], { cwd: project, env });
    exited = once(processHost, "exit");
    processHost.stderr.on("data", (chunk) => { stderr += chunk; });
    createInterface({ input: processHost.stdout }).on("line", (line) => {
      try { const x = JSON.parse(line); if (x.type === "response") responses.push(x); } catch {}
    });
  } else {
    assert.ok(tmux?.startsWith("/"), "launch this fixture through fm-pi-primary-live-e2e.test.sh");
    mux("new-session", "-d", "-x", "180", "-y", "50", "-s", "primary", "-n", "main", [pi, ...args].map(shQuote).join(" "));
  }
  const cold = await waitFor(currentSession, "Pi did not start");
  await send("INITIAL_CHAT");
  await waitFor(() => settled(cold), "initial chat did not settle");
  assert.ok(readFileSync(join(state, ".session-start-complete"), "utf8").trim(), "real startup did not own the home");
  preferences("RULE_COMPLETE");
  const complete = await replace();
  await send("COMPLETE_REPLACEMENT_CHAT");
  await waitFor(() => settled(complete), "complete replacement did not settle");
  assert.equal(calls(complete)[0].all.split("RULE_COMPLETE").length, 2);
  assert.match(calls(complete)[0].all, /PI_SESSION_RECOVERY [0-9a-f-]+ complete/);
  assert.doesNotMatch(calls(complete)[0].all, /RECOVERY COVERAGE INCOMPLETE/);

  for (const id of ["active", "idle", "keyed", "green", "external", "missing"]) {
    const worktree = join(home, "projects", id);
    mkdirSync(worktree, { recursive: true });
    if (["keyed", "green"].includes(id)) {
      run("git", ["init", "-q", "-b", id, worktree]);
      run("git", ["-C", worktree, "-c", "user.name=Fixture", "-c", "user.email=tests@example.invalid", "commit", "-qm", "head", "--allow-empty"]);
    }
    write(join(state, `${id}.meta`), `window=primary:fm-${id}\nproject=widget\nworktree=${worktree}\nkind=ship\nharness=pi\nspawn_gen=stable-${id}\n`);
    if (!rpcMode && id !== "missing") {
      const workerArgs = ["--approve", "--offline", "--no-mcp", "--no-extensions", "--no-session",
        "-e", join(project, "probe.ts"), "--model", "recovery-test/probe"];
      mux("new-window", "-d", "-t", "primary:", "-n", `fm-${id}`, "-c", worktree,
        ["env", `PROBE_TRACE=${join(worktree, "pi.jsonl")}`, pi, ...workerArgs].map(shQuote).join(" "));
      await waitFor(() => existsSync(join(worktree, "pi.jsonl")), `worker ${id} did not start`);
    }
    fm("busy-event", "arm", state, id, "--state", id === "active" ? "busy" : "idle", "--source", "pi-ext", "--event", "fixture");
  }
  write(join(lab, "other-home/state/foreign.meta"), "window=primary-other:fm-foreign\nkind=ship\n");
  if (!rpcMode) {
    mux("new-session", "-d", "-s", "primary-other", "-n", "fm-foreign", "sleep 300");
    mux("new-window", "-d", "-t", "primary-other:", "-n", "fm-missing", "sleep 300");
  }
  write(join(home, "green-head"), run("git", ["-C", join(home, "projects", "green"), "rev-parse", "HEAD"]));
  write(join(state, "keyed.status"), "needs-decision [key=publication]: Choose a publication order\nworking: Separate validation\n");
  write(join(state, "external.status"), "paused: Waiting for a draft\n");
  write(join(state, "idle.status"), "working: old progress, not a running operation\n");
  write(join(home, "data", "backlog.md"), `## In flight\n${["active", "idle", "keyed", "green", "external", "missing"].map((id) =>
    `- [ ] ${id} - ${id === "green" ? "CLI result" : id} (kind: ship)`).join("\n")}\n\n## Queued\n\n## Done\n`);
  const workerIdentities = () => {
    if (rpcMode) return readdirSync(state).filter((name) => name.endsWith(".busy-gen")).sort().map((name) => readFileSync(join(state, name), "utf8"));
    const panes = mux("list-panes", "-s", "-t", "primary", "-F", "#{window_name}:#{pane_pid}").split("\n").sort();
    return [...panes, ...["active", "idle", "keyed", "green", "external"].map((worker) => {
      const events = readFileSync(join(home, "projects", worker, "pi.jsonl"), "utf8").trim().split("\n").map(JSON.parse);
      const pid = events.findLast((x) => x.kind === "session").pid;
      process.kill(pid, 0);
      return `${worker}:${pid}`;
    })];
  };
  const identities = workerIdentities();
  const projection = () => { const { generated, ...report } = JSON.parse(fm("bearings-snapshot", "--json")); return report; };
  const before = projection();
  assert.ok(before.ready_outcomes.some((row) => row.url === fakePr));
  run("bash", ["-c", '. "$1"; fm_wake_append check test-recovery RECOVERY_WAKE', "_", join(project, "bin/fm-wake-lib.sh")]);
  await send("PRESENT_WAKE_WITHOUT_ACK");
  const preNew = await waitFor(() => log().find((x) => x.kind === "provider" && x.id === complete && x.all.includes("RECOVERY_WAKE")),
    "old conversation did not present the durable wake");
  await waitFor(() => log().filter((x) => x.kind === "settled" && x.id === complete).length === 2, "old presentation did not settle");
  assert.match(readFileSync(join(state, ".wake-queue"), "utf8"), /RECOVERY_WAKE/);
  const ackCommand = /--ack-through [1-9][0-9]* --recovery-generation [A-Za-z0-9._-]+/;
  const originalAck = preNew.all.match(ackCommand)?.[0];
  assert.ok(originalAck, "old presentation had no generation-bound acknowledgement");
  preferences("RULE_WATCHER_FIRST");
  const watcher = await replace(true);
  const first = await waitFor(() => calls(watcher)[0], "watcher-first provider never received a request");
  assert.match(first.all, /FIRST_WATCHER_NOTIFICATION/);
  assert.equal(first.all.split("RULE_WATCHER_FIRST").length, 2);
  assert.ok(!first.all.includes("RULE_INITIAL") && !first.all.includes("fm-foreign"));
  assert.ok(first.all.includes(`SESSION START (CONTEXT RE-EMIT) - ${home}`));
  assert.match(first.all, /RECOVERY_WAKE/);
  assert.equal(first.all.match(ackCommand)?.[0], originalAck, "replacement changed the unacknowledged wake's recovery episode");
  const recovered = Object.fromEntries(first.all.split("\n").filter((line) => line.startsWith('{"id":')).map((line) => {
    const row = JSON.parse(line); return [row.id, row];
  }));
  assert.deepEqual(Object.fromEntries(Object.entries(recovered).map(([id, row]) => [id, row.activity])),
    { active:"active", external:"waiting", green:"ready", idle:"waiting", keyed:"active", missing:"unknown" });
  assert.equal(recovered.keyed.decisions[0].key, "publication");
  assert.equal(recovered.green.ready.url, fakePr);
  await waitFor(() => settled(watcher), "watcher-first handling did not settle");
  assert.equal(readFileSync(join(state, ".wake-queue"), "utf8"), "", "wake was not acknowledged");
  assert.equal(calls(watcher).length, 2, "wake needed more than one acknowledgement turn");
  rmSync(join(state, "watcher-first"));
  assert.deepEqual(workerIdentities(), identities, "replacement restarted a worker");
  assert.deepEqual(projection(), before, "identical durable inputs changed the report across replacement");

  preferences("RULE_CHAT_FIRST");
  const chat = await replace();
  await send("FIRST_CAPTAIN_CHAT");
  await waitFor(() => settled(chat), "chat-first did not settle");
  assert.match(calls(chat)[0].all, /FIRST_CAPTAIN_CHAT/);
  assert.equal(calls(chat)[0].all.split("RULE_CHAT_FIRST").length, 2);
  assert.doesNotMatch(calls(chat)[0].all, /RULE_WATCHER_FIRST|RECOVERY_WAKE/);
  for (const failure of ["startup", "delivery", "stale"]) {
    preferences(`RULE_${failure.toUpperCase()}_FAILURE`);
    const injection = join(state, `inject-${failure}-failure`);
    write(injection, "");
    const id = await replace();
    await send(`TEST_${failure}`);
    await waitFor(() => settled(id), `${failure} injection did not settle`);
    const input = calls(id)[0].all;
    assert.equal(input.split(`RULE_${failure.toUpperCase()}_FAILURE`).length, 2);
    assert.match(input, /RECOVERY COVERAGE INCOMPLETE/);
    assert.doesNotMatch(input, /RULE_OLD_STALE/);
    if (failure !== "delivery") {
      assert.match(calls(id)[1].all, /SESSION START - .*current-home/, "the existing manual path did not run");
    } else {
      assert.match(input, /missing from provider context/);
    }
    rmSync(injection);
  }
  run("git", ["worktree", "add", "-qd", env.PROBE_LINKED_ROOT, "HEAD"]);
  write(join(state, "linked-scope"), "");
  const standDown = await replace();
  await send("NON_PRIMARY_CONTROL");
  await waitFor(() => settled(standDown), "non-primary negative control did not settle");
  assert.doesNotMatch(calls(standDown)[0].all, /RULE_|RECOVERY COVERAGE|fm-session-start.sh/);
  console.log(`Pi ${rpcMode ? "RPC" : "native tmux /new"}: startup, first provider input, reconciliation, acknowledgement, and snapshot projection passed`);
} finally {
  if (processHost) {
    processHost.stdin.end();
    await exited;
  } else {
    try { mux("kill-server"); } catch {}
  }
  rmSync(lab, { recursive: true, force: true });
}
