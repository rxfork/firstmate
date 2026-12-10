// Only the main Firstmate conversation rolls over; workers keep their sessions.
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { primaryOwnsContext, primarySessionContext } from "./fm-primary-read-repetition.ts";

const root = resolve(fileURLToPath(new URL("../..", import.meta.url)));
const command = "fm-context-rollover";
const receipt = "fm_stow_reset_safe";

export function registerRollover(pi: ExtensionAPI, primary: (ctx: ExtensionContext) => boolean,
  owns: (ctx: ExtensionContext) => boolean): void {
  let stowing = false;
  let certified = false;
  let overflow = false;
  let warned = false;
  let replacement: { session: string; leaf: string } | undefined;

  pi.on("session_before_compact", (event, ctx) => {
    if (!primary(ctx) || event.reason === "manual") return;
    if (event.reason === "overflow" && !overflow) {
      overflow = true;
      ctx.ui.notify("Firstmate ran out of context. Automatic compaction was blocked and the transcript was kept.", "warning");
    }
    return { cancel: true };
  });

  // Safe-to-reset is an explicit stow outcome, not a phrase scraped from chat.
  pi.registerTool({
    name: receipt,
    label: "Stow reset safety",
    description: "During automatic Firstmate stow only, certify the stow skill's completed reset-safe outcome. Never call for a partial pass or unresolved exception.",
    parameters: Type.Object({ resetSafe: Type.Literal(true) }),
    async execute(_id, params, _signal, _update, ctx) {
      certified = stowing && !overflow && owns(ctx) && params.resetSafe === true;
      return {
        content: [{ type: "text", text: certified ? "Recorded. Give the full stow completion receipt now." : "No reset authorized." }],
        details: { certified },
      };
    },
  });

  pi.on("message_start", (event, ctx) => {
    if (!primary(ctx)) return;
    if (certified && (event.message.role === "user" || event.message.role === "custom")) {
      // Finish the new work, then stow it before requesting another reset.
      certified = false;
      stowing = false;
      replacement = undefined;
      warned = false;
    }
  });

  pi.registerCommand(command, {
    description: "Open the replacement session after a successful automatic stow",
    async handler(_args, ctx) {
      const expected = replacement;
      replacement = undefined;
      if (!expected || !certified || overflow || !owns(ctx) || !ctx.isIdle() || ctx.hasPendingMessages() ||
          expected.session !== ctx.sessionManager.getSessionId() || expected.leaf !== ctx.sessionManager.getLeafId()) return;
      const result = await ctx.newSession({ parentSession: ctx.sessionManager.getSessionFile() });
      if (result.cancelled) ctx.ui.notify("Stow finished, but Pi did not open a new session. The original session is intact.", "warning");
    },
  });

  function startStow(ctx: ExtensionContext): void {
    if (!owns(ctx) || overflow || stowing) return;
    const tokens = ctx.getContextUsage()?.tokens;
    const window = ctx.model?.contextWindow;
    if (tokens == null || !Number.isFinite(tokens) || !window || tokens / window < 0.60) return;
    stowing = true;
    ctx.ui.notify("Firstmate reached 60% context. Running stow before opening a new session.", "info");
    pi.sendMessage({
      customType: "fm-context-stow",
      content: `Automatic /stow for the main Firstmate session. Read and follow ${join(root, ".agents/skills/stow/SKILL.md")} in full. Do not take on unrelated work or invoke /new. Only if the complete skill pass meets all of its reset-safe conditions, call ${receipt} with resetSafe=true as your last tool, then give the full stow completion receipt. If any condition is unresolved, do not call the tool; report what is outstanding and leave the session open.`,
      display: false,
    }, { triggerTurn: true });
  }

  // A supervision run can keep calling tools without ever settling.
  pi.on("turn_end", (event, ctx) => {
    if (event.message.role === "assistant" && event.message.stopReason !== "error" &&
        event.message.stopReason !== "aborted") startStow(ctx);
  });

  pi.on("agent_settled", (event, ctx) => {
    if (!owns(ctx) || overflow || event.aborted || ctx.hasPendingMessages()) return;
    if (stowing) {
      const tail = ctx.sessionManager.getLeafEntry();
      if (certified && tail?.type === "message" && tail.message.role === "assistant" &&
          tail.message.stopReason === "stop" && tail.message.content.some((item) => item.type === "text" && item.text.trim())) {
        replacement = { session: ctx.sessionManager.getSessionId(), leaf: tail.id };
        void pi.sendUserMessage(`/${command}`, { expandPromptTemplates: true });
      } else if (!warned) {
        warned = true;
        ctx.ui.notify("Stow has not confirmed a safe reset. Firstmate is keeping this session open.", "warning");
      }
      return;
    }

    startStow(ctx);
  });
}

export default function (pi: ExtensionAPI): void {
  const env = process.env;
  const home = env.FM_HOME || env.FM_ROOT_OVERRIDE || root;
  if (process.platform !== "linux" || env.FM_TASK_ID || env.FM_TASK_INBOX || env.FM_SUPERVISION_ACTOR ||
      existsSync(join(home, ".fm-secondmate-home"))) return;

  // The vessel launcher passes --session-dir for the primary. The inherited
  // PI_CODING_AGENT_SESSION_DIR is the shared default, not the primary path.
  let vesselSessionDir: string | undefined;
  if (resolve(home) !== root) {
    const anchor = env.FM_ANCHOR;
    const name = env.FM_VESSEL || "flagship";
    if (!anchor || !isAbsolute(anchor) || !/^[a-z0-9][a-z0-9_-]{0,63}$/.test(name) ||
        resolve(home) !== resolve(anchor, ".firstmate", name)) return;
    vesselSessionDir = join(home, "pi/primary");
  }
  const options = {
    root, home, state: env.FM_STATE_OVERRIDE || join(home, "state"), vesselSessionDir,
    agentDir: env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent"),
    pid: process.pid, env,
  };
  registerRollover(pi, (ctx) => primarySessionContext(ctx, options), (ctx) => primaryOwnsContext(ctx, options));
}
