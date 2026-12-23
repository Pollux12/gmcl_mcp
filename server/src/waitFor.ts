// waitFor.ts — gmod_wait_for: block until a game condition holds or a timeout.
//
// Polling lives here in the server, not in the game: each poll is an ordinary
// IPC request, so a wait survives map loads (the client Lua state is recreated
// and requests fail for a while) — failed polls are recorded and retried.

import { GmodIpc, Envelope } from "./ipc.js";

export interface WaitArgs {
  lua?: string;
  console?: string;
  hook?: string;
  luaError?: boolean;
  inGame?: boolean;
  /** Internal: the realm to be ready in. */
  ready?: "menu" | "client" | "any";
  /** Internal: with `ready`, a new console line that means it will never happen. */
  failOn?: RegExp;
  timeoutMs?: number;
  pollMs?: number;
}

export interface WaitResult {
  matched: boolean;
  condition: string;
  elapsedMs: number;
  polls: number;
  timedOut?: boolean;
  detail?: unknown;
  lastError?: string;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// One poll's outcome: matched (with detail), not yet, or a transient error.
type Poll = { done: true; detail: unknown } | { done: false; error?: string; final?: boolean };

// A condition: an optional setup (baseline) and a poll step.
interface Condition {
  name: string;
  setup?: () => Promise<void>;
  poll: () => Promise<Poll>;
}

export function validateWaitArgs(a: WaitArgs): string | null {
  const given = [a.lua, a.console, a.hook, a.luaError || undefined, a.inGame || undefined].filter(
    (v) => v !== undefined && v !== ""
  );
  if (given.length !== 1) return "give exactly one condition: lua, console, hook, luaError or inGame";
  if (a.console !== undefined) {
    try { new RegExp(a.console, "i"); } catch (e: any) { return `invalid console regex: ${e?.message ?? e}`; }
  }
  return null;
}

export async function waitFor(ipc: GmodIpc, a: WaitArgs): Promise<WaitResult> {
  const timeoutMs = Math.min(Math.max(a.timeoutMs ?? 10000, 0), 300000);
  const pollMs = Math.min(Math.max(a.pollMs ?? 100, 20), 5000);
  const start = Date.now();
  const deadline = start + timeoutMs;
  const remaining = () => Math.max(1, deadline - Date.now());

  // Per-request timeout: short, so a stalled main thread (map load) doesn't
  // swallow the whole budget in one request.
  const req = (method: string, params: Record<string, unknown> = {}): Promise<Envelope> =>
    ipc.request(method, params, Math.min(3000, remaining()));

  // Unwraps an envelope whose Lua result may itself carry an `error`.
  const unwrap = (env: Envelope): { result?: any; error?: string } => {
    if (!env.ok) return { error: env.error ?? "request failed" };
    const r = env.result ?? {};
    return r.error && Object.keys(r).length === 1 ? { error: String(r.error) } : { result: r };
  };

  const cond = buildCondition(a, req, unwrap);

  let polls = 0;
  let lastError: string | undefined;
  let setupDone = !cond.setup;

  for (;;) {
    try {
      if (!setupDone) { await cond.setup!(); setupDone = true; }
      polls++;
      const p = await cond.poll();
      if (p.done) {
        return { matched: true, condition: cond.name, elapsedMs: Date.now() - start, polls, detail: p.detail };
      }
      if (p.error) lastError = p.error;
      if (p.final) return { matched: false, condition: cond.name, elapsedMs: Date.now() - start, polls, lastError };
    } catch (e: any) {
      const msg = String(e?.message ?? e);
      // A request cut short by the wait's own deadline isn't a real failure;
      // keep the previous, meaningful lastError instead.
      const deadlineCut = /timed out/.test(msg) && deadline - Date.now() <= 10;
      if (!deadlineCut) lastError = msg;
    }
    // Stop rather than start a poll with almost no budget (one is served per
    // rendered frame, so tiny budgets just time out).
    if (deadline - Date.now() < 50) {
      return { matched: false, timedOut: true, condition: cond.name, elapsedMs: Date.now() - start, polls, lastError };
    }
    await sleep(Math.min(pollMs, Math.max(0, remaining() - 50)));
  }
}

// Finds console lines printed after setup() that match.
function consoleWatch(re: RegExp, req: (method: string, params?: Record<string, unknown>) => Promise<Envelope>) {
  let since = 0;
  const read = async (params: Record<string, unknown>) => {
    const env = await req("console_log", params);
    if (!env.ok) throw new Error(env.error ?? "console_log failed");
    return env.result as { lines: { id: number; severity: number; text: string }[]; nextId: number };
  };
  return {
    setup: async () => {
      since = (await read({ lines: 1 })).nextId - 1;
    },
    next: async () => {
      const { lines } = await read({ sinceId: since, lines: 4000 });
      since = lines.at(-1)?.id ?? since;
      return lines.find((l) => re.test(l.text));
    },
  };
}

function buildCondition(
  a: WaitArgs,
  req: (method: string, params?: Record<string, unknown>) => Promise<Envelope>,
  unwrap: (env: Envelope) => { result?: any; error?: string }
): Condition {
  if (a.lua !== undefined) {
    return {
      name: `lua: ${a.lua}`,
      poll: async () => {
        const { result, error } = unwrap(await req("eval_condition", { expr: a.lua }));
        if (error) return { done: false, error };
        if (result.truthy) return { done: true, detail: { value: result.value } };
        return { done: false, error: result.error };
      },
    };
  }

  if (a.console !== undefined) {
    const watch = consoleWatch(new RegExp(a.console, "i"), req);
    return {
      name: `console: /${a.console}/i`,
      setup: watch.setup,
      poll: async () => {
        const line = await watch.next();
        return line ? { done: true, detail: { line } } : { done: false };
      },
    };
  }

  if (a.hook !== undefined) {
    let epoch: string | undefined;
    let since = 0;
    return {
      name: `hook: ${a.hook}`,
      // The first events call registers the watch and returns the baseline seq.
      setup: async () => {
        const { result, error } = unwrap(await req("events", { hook: a.hook }));
        if (error) throw new Error(error);
        epoch = result.epoch;
        since = result.seq ?? 0;
      },
      poll: async () => {
        const { result, error } = unwrap(await req("events", { hook: a.hook, since, epoch }));
        if (error) return { done: false, error };
        if (result.epoch !== epoch) {
          // New Lua state (map load): the watch was just re-registered there and
          // seqs restarted, so count everything from its start.
          epoch = result.epoch;
          since = 0;
          return { done: false };
        }
        const evs: any[] = result.events ?? [];
        if (evs.length > 0) return { done: true, detail: { event: evs[0], more: evs.length - 1 } };
        since = result.seq ?? since;
        return { done: false };
      },
    };
  }

  if (a.luaError) {
    let epoch: string | undefined;
    let since = 0;
    return {
      name: "luaError",
      setup: async () => {
        const { result, error } = unwrap(await req("lua_errors", { limit: 1 }));
        if (error) throw new Error(error);
        epoch = result.epoch;
        since = result.nextSeq ?? 0;
      },
      poll: async () => {
        const { result, error } = unwrap(await req("lua_errors", { since, epoch, limit: 5 }));
        if (error) return { done: false, error };
        if (result.epoch !== epoch) { epoch = result.epoch; since = 0; }
        const errs: any[] = result.errors ?? [];
        if (errs.length > 0) return { done: true, detail: { errors: errs, epoch: result.epoch } };
        since = result.nextSeq ?? since;
        return { done: false };
      },
    };
  }

  const wanted = a.ready ?? "client";
  const failure = a.failOn && consoleWatch(a.failOn, req);
  return {
    name: a.inGame ? "inGame" : `ready: ${wanted}`,
    setup: failure?.setup,
    poll: async () => {
      const failed = await failure?.next();
      if (failed) return { done: false, error: failed.text, final: true };
      const { result, error } = unwrap(await req("ready"));
      if (error) return { done: false, error };
      if (wanted !== "any" && result.realm !== wanted) return { done: false, error: `the game is in the ${result.realm} realm` };
      if (!result.ready) return { done: false, error: "still loading" };
      return { done: true, detail: result.realm === "menu" ? { at: "main menu" } : { map: result.map, player: result.player } };
    },
  };
}
