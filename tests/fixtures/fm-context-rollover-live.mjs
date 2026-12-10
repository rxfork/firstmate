// Real Pi session lifecycle with a synthetic provider; no credentials or fleet writes.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const source = fileURLToPath(new URL("../../.pi/extensions/", import.meta.url));
const lab = mkdtempSync(join(tmpdir(), "fm-context-rollover-"));
const pause = () => new Promise((done) => setTimeout(done, 35));
try {
  for (const mode of ["tool-loop", "safe", "interrupted", "blocked", "below", "worker", "secondmate", "threshold", "vessel", "vessel-shared-dir", "vessel-foreign-dir"]) {
    const repo = join(lab, mode, "repo");
    const anchor = join(lab, mode, "anchor");
    const vessel = mode.startsWith("vessel");
    const home = vessel ? join(anchor, ".firstmate/flagship") : repo;
    const rollsOver = ["tool-loop", "safe", "vessel", "interrupted"].includes(mode);
    const sessionDir = { vessel: "pi/primary", "vessel-foreign-dir": "state/branch-session" }[mode];
    const agent = join(lab, mode, "agent");
    const extensions = join(repo, ".pi/extensions");
    const trace = join(lab, mode, "trace");
    mkdirSync(join(extensions, "lib"), { recursive: true });
    mkdirSync(join(home, "state"), { recursive: true });
    mkdirSync(agent);
    if (mode === "secondmate") writeFileSync(join(repo, ".fm-secondmate-home"), "test\n");
    if (mode === "threshold") {
      writeFileSync(join(agent, "settings.json"), JSON.stringify({ compaction: { enabled: true, reserveTokens: 99999, keepRecentTokens: 0 } }));
    }
    for (const file of ["fm-primary-context-rollover.ts", "fm-primary-read-repetition.ts", "lib/fm-primary-read-repetition-policy.ts"]) {
      cpSync(join(source, file), join(extensions, file));
    }
    writeFileSync(join(repo, "probe.ts"), `
import { appendFileSync, writeFileSync } from "node:fs";
import { createFauxCore, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
import installRollover from "./.pi/extensions/fm-primary-context-rollover.ts";
export default function(pi) {
  const mode = process.env.PROBE_MODE;
  const rollsOver = ["tool-loop", "safe", "vessel", "interrupted"].includes(mode);
  const log = (s) => appendFileSync(process.env.PROBE_TRACE, s + "\\n");
  // Override only the measured ratio, so Pi still exercises its real settle,
  // tool, command, and session-switch lifecycle without a huge transcript.
  installRollover(new Proxy(pi, { get(target, key) {
    if (key !== "on") return Reflect.get(target, key);
    return (event, handler) => target.on(event, (record, ctx) => {
      const changed = Object.create(ctx);
      if (event === "agent_settled" || event === "turn_end") changed.getContextUsage = () => ({ tokens: ["below", "threshold"].includes(mode) ? 59999 : 60000 });
      const result = handler(record, changed);
      if (event === "session_before_compact") log(record.reason + ":" + String(result?.cancel === true));
      return result;
    });
  } }));
  const faux = createFauxCore({ api: "rollover-test-api", provider: "rollover-test",
    models: [{ id: "probe", name: "Synthetic rollover probe", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 100000, maxTokens: 128 }],
    tokenSize: { min: 1, max: 1 } });
  pi.registerTool({ name: "probe_tick", label: "Probe", description: "Synthetic tool loop", parameters: { type: "object", properties: {} },
    async execute() { return { content: [{ type: "text", text: "tick" }] }; } });
  faux.setResponses([mode === "tool-loop"
    ? fauxAssistantMessage([fauxToolCall("probe_tick", {})], { stopReason: "toolUse" })
    : fauxAssistantMessage([fauxText("Original request finished")]),
    ...(rollsOver ? [fauxAssistantMessage([fauxToolCall("fm_stow_reset_safe", { resetSafe: true })], { stopReason: "toolUse" })] : []),
    fauxAssistantMessage([fauxText(rollsOver ? "Stow finished and safe" : "Stow unresolved")]),
    ...(mode === "interrupted" ? [fauxAssistantMessage([fauxText("Worker update handled")]),
      fauxAssistantMessage([fauxToolCall("fm_stow_reset_safe", { resetSafe: true })], { stopReason: "toolUse" }),
      fauxAssistantMessage([fauxText("Updated stow finished and safe")])] : [])]);
  pi.on("message_end", (event) => {
    if (mode === "interrupted" && event.message.role === "assistant" &&
        event.message.content.some((part) => part.text === "Stow finished and safe")) {
      void pi.sendUserMessage("Worker status changed", { deliverAs: "followUp" });
    }
  });
  pi.on("message_start", ({ message }) => {
    if (mode === "interrupted" && message.customType === "fm-context-stow") log("stow");
  });
  let requests = 0, stowSeen = false;
  pi.on("message_start", ({ message }) => {
    if (message.customType === "fm-context-stow") {
      stowSeen = true;
      if (mode === "tool-loop") log("stow");
    }
  });
  pi.registerProvider("rollover-test", { baseUrl: "http://127.0.0.1/unused", apiKey: "synthetic",
    api: faux.api, models: faux.models, streamSimple: (...args) => {
      requests += 1;
      if (mode === "tool-loop" && requests === 2 && !stowSeen) log("missed-tool-boundary");
      log("request"); return faux.streamSimple(...args);
    } });
  pi.on("session_start", (event) => {
    const state = process.env.FM_HOME + "/state";
    writeFileSync(state + "/.lock", process.pid + "\\n");
    writeFileSync(state + "/.pi-turnend-extension-loaded", "sha256:synthetic\\n" + process.pid + "\\n");
    log(event.reason);
  });
}
`);
    const child = spawn(process.env.PROBE_PI || "pi", ["--mode", "rpc", "--offline", "--no-mcp", "--no-context-files", "--no-skills",
      "--no-prompt-templates", "--no-extensions", "-e", resolve(repo, "probe.ts"), "--model", "rollover-test/probe", "--thinking", "off",
      ...(sessionDir ? ["--session-dir", join(home, sessionDir)] : [])], {
      cwd: repo, stdio: ["pipe", "pipe", "pipe"],
      env: { PATH: process.env.PATH, HOME: repo, TERM: "dumb", PI_OFFLINE: "1", DISABLE_AUTOUPDATER: "1",
        PI_CODING_AGENT_DIR: agent, FM_HOME: home, PROBE_MODE: mode, PROBE_TRACE: trace,
        ...(mode === "worker" ? { FM_TASK_ID: "fixture" } : {}),
        ...(vessel ? { FM_ANCHOR: anchor, FM_VESSEL: "flagship", FM_STATE_OVERRIDE: join(home, "state"),
          PI_CODING_AGENT_SESSION_DIR: join(home, "pi/sessions") } : {}) },
    });
    const lines = createInterface({ input: child.stdout });
    const exited = once(child, "exit");
    let stderr = "", seq = 0;
    const events = [];
    lines.on("line", (line) => { try { events.push(JSON.parse(line)); } catch {} });
    child.stderr.on("data", (data) => { stderr += data; });
    const waitFor = async (find) => {
      for (let i = 0; i < 280; i++) { const result = find(); if (result) return result; await pause(); }
      throw new Error(`${mode} timed out: ${stderr}\n${JSON.stringify(events.slice(-12))}`);
    };
    const rpc = async (type, fields = {}) => {
      const id = String(++seq);
      child.stdin.write(JSON.stringify({ id, type, ...fields }) + "\n");
      const response = await waitFor(() => events.find((record) => record.type === "response" && record.id === id));
      assert.ok(response.success, JSON.stringify(response));
      return response.data;
    };
    const readTrace = () => readFileSync(trace, "utf8").trim().split("\n");
    try {
      const initial = await rpc("get_state");
      await rpc("prompt", { message: "Synthetic request" });
      if (rollsOver) {
        await waitFor(() => readTrace().includes("new") || readTrace().includes("missed-tool-boundary"));
        assert.ok(!readTrace().includes("missed-tool-boundary"), "60% rollover missed a continuing tool turn");
      }
      else await waitFor(() => events.some((event) => event.type === "agent_settled"));
      if (mode === "threshold") {
        await rpc("prompt", { message: "Request after Pi's native compaction threshold" });
        await waitFor(() => events.filter((event) => event.type === "agent_settled").length >= 2);
        assert.equal(readTrace().filter((entry) => entry === "request").length, 2);
        assert.ok(readTrace().includes("threshold:true"), JSON.stringify(readTrace()));
        assert.ok(!events.some((event) => event.type === "auto_compaction_end" && event.result));
      }
      const final = await rpc("get_state");
      if (mode !== "threshold") assert.deepEqual(readTrace(), {
        "tool-loop": ["startup", "request", "stow", "request", "request", "new"],
        safe: ["startup", "request", "request", "request", "new"],
        interrupted: ["startup", "request", "stow", "request", "request", "request", "stow", "request", "request", "new"],
        blocked: ["startup", "request", "request"],
        below: ["startup", "request"],
        worker: ["startup", "request"],
        secondmate: ["startup", "request"],
        vessel: ["startup", "request", "request", "request", "new"],
        "vessel-shared-dir": ["startup", "request"],
        "vessel-foreign-dir": ["startup", "request"],
      }[mode]);
      if (rollsOver) assert.notEqual(final.sessionId, initial.sessionId);
      else assert.equal(final.sessionId, initial.sessionId);
      console.log(`Pi RPC: ${mode} passed`);
    } finally {
      lines.close();
      child.kill();
      await exited;
    }
  }
} finally {
  rmSync(lab, { recursive: true, force: true });
}
