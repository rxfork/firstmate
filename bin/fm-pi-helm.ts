// Loaded only by canonical Pi workers in anchored vessels. A request is addressed
// to one process AND session; a stale request cannot shut down its successor.
import { existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ExtensionAPI } from '@earendil-works/pi-coding-agent';

export default function helm(pi: ExtensionAPI) {
  const dir = process.env.FM_HELM_DIRECTORY;
  const token = process.env.FM_HELM_TOKEN;
  if (!dir || !token) return;
  let timer: ReturnType<typeof setInterval> | undefined;
  pi.on('session_start', (_event, ctx) => {
    const session = ctx.sessionManager.getSessionFile();
    if (!session) return;
    const role = process.env.FM_HELM_ROLE;
    const tmp = join(dir, `owner.${token}.tmp`);
    writeFileSync(tmp, JSON.stringify({token, session, role}), { mode: 0o600 });
    renameSync(tmp, join(dir, 'owner'));
    const request = join(dir, 'release');
    timer = setInterval(() => {
      if (existsSync(request) && readFileSync(request, 'utf8') === token && ctx.isIdle()) {
        clearInterval(timer);
        ctx.shutdown();
      }
    }, 200);
    timer.unref();
    if (role === 'helm' && ctx.hasUI) {
      ctx.ui.notify(
        'Helm active - you control this worker.\n' +
        'Messages above are conversation history, not a new response.\n' +
        'Type an instruction to continue.\n' +
        'Before exiting, use /yield to return control to Firstmate.',
        'info',
      );
    }
  });
  pi.on('session_shutdown', () => clearInterval(timer));
  if (process.env.FM_HELM_ROLE === 'helm') {
    const stayOnWorker = () => ({ cancel: true });
    pi.on('session_before_switch', stayOnWorker);
    pi.on('session_before_fork', stayOnWorker);
    pi.registerCommand('yield', {
      description: 'Finish this Helm session and return the worker to Firstmate',
      handler: async (_args, ctx) => {
        await ctx.waitForIdle();
        writeFileSync(join(dir, 'yield'), token, { mode: 0o600 });
        ctx.shutdown();
      },
    });
  }
}
