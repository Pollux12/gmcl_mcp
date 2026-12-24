#!/usr/bin/env node
// index.ts — gmod-mcp MCP server entry point: the tools and how results are shown.
//
// In-game tools (mouse, keyboard, player, screenshot, panels) and Lua scripts are all
// "runs" in the injected agent (core/lua/bootstrap.lua): started here, then polled.

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

import { assertAllowedCommand, attach, close, game, launch, status } from "./game.js";
import { waitFor, validateWaitArgs } from "./waitFor.js";

type Content = { content: any[]; isError?: boolean };

const server = new McpServer({ name: "gmod-mcp", version: "0.2.0" });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function text(value: unknown): { type: "text"; text: string } {
  return { type: "text", text: typeof value === "string" ? value : JSON.stringify(value) };
}

function tool(name: string, description: string, inputSchema: z.ZodRawShape, run: (args: any) => Promise<Content | object>) {
  server.registerTool(name, { description, inputSchema }, async (args: any) => {
    try {
      const result = await run(args);
      return "content" in result ? (result as Content) : { content: [text(result)] };
    } catch (e: any) {
      return { content: [text(`Error: ${e?.message ?? e}`)], isError: true };
    }
  });
}

async function request(method: string, params: Record<string, unknown> = {}): Promise<any> {
  const envelope = await game().ipc.request(method, params);
  if (!envelope.ok) throw new Error(envelope.error ?? "unknown error");
  return envelope.result ?? {};
}

function describeMark(m: any): string {
  if (m.kind === "panel") {
    return `[${m.mark}] ${m.class}${m.name ? ` name=${m.name}` : ""}${m.text ? ` "${m.text}"` : ""} [${m.x},${m.y} ${m.w}x${m.h}]`;
  }
  return `[${m.mark}] entity #${m.id} ${m.class}${m.name ? ` "${m.name}"` : ""} ${m.model} dist=${m.dist}`;
}

function imageContent(image: any): any[] {
  const mimeType = image.format === "png" ? "image/png" : "image/jpeg";
  const label = `${image.panel ? `${image.panel}, ` : ""}${image.width}x${image.height}`;
  const marks = image.marks ? `\n${image.marks.map(describeMark).join("\n") || "nothing to mark"}` : "";
  return [{ type: "image", data: image.base64, mimeType }, text(label + marks)];
}

/** Starts a tool call or script in the game and waits for it to finish. */
async function run(what: { tool: string; args: unknown } | { code: string }, timeoutMs = 15000): Promise<Content> {
  const { run } = await request("start", { ...what, timeoutMs });
  const deadline = Date.now() + timeoutMs + 5000;
  let result: any;
  do {
    if (Date.now() > deadline) throw new Error("the game stopped responding while this was running");
    await sleep(30);
    result = await request("poll", { run });
  } while (!result.finished);

  const { output, error, errors, images = [] } = result;
  const returns = Array.isArray(result.returns) ? result.returns : [];
  const summary: Record<string, unknown> = {};
  if (output) summary.output = output;
  if (returns.length > 0) summary.returns = "tool" in what ? returns[0] : returns;
  if (errors?.length > 0) summary.luaErrors = errors;
  if (error) summary.error = error;

  const content = images.flatMap(imageContent);
  if (Object.keys(summary).length > 0) content.push(text("tool" in what && Object.keys(summary).join() === "returns" ? summary.returns : summary));
  if (content.length === 0) content.push(text("done"));
  return { content, isError: Boolean(error) };
}

// ---------------------------------------------------------------------------
// Shared argument shapes
// ---------------------------------------------------------------------------
const panelTarget = {
  panel: z.string().optional().describe('Panel by text, name or class (exact matches win), or "@focus" for the focused one'),
  mark: z.number().optional().describe("Panel number from the last screenshot taken with marks"),
};
const pointTarget = {
  ...panelTarget,
  x: z.number().optional().describe("Screen position, instead of a panel"),
  y: z.number().optional(),
};

// ---------------------------------------------------------------------------
// Game
// ---------------------------------------------------------------------------
tool(
  "gmod_launch",
  "Start Garry's Mod for testing and connect to it, or connect to a game that is already open (attach). It runs hidden and muted at 1920x1080, without touching the user's screen, mouse or settings; pass visible when the user wants to watch. Returns once the map (or main menu) is ready. Refuses if any game is open. Close it with gmod_close when done.",
  {
    map: z.string().optional().describe("Map to load on a local listen server, e.g. gm_construct"),
    connect: z.string().optional().describe("Local dedicated server to join instead: the IP and port it prints as \"Network: IP\" when starting. 127.0.0.1 may not reach it"),
    workshop: z.boolean().optional().describe("Load the user's workshop addons. Can take minutes"),
    visible: z.boolean().optional().describe("Show the game in a window on the user's screen, with sound, so they can watch, or play once they click into it. Only when they ask"),
    allowMultiple: z.boolean().optional().describe("Launch even though a game is open. Check gmod_status first: if it is the user's own game, only with their permission"),
    attach: z.number().optional().describe("Process ID of an open game to connect to instead of launching. Only when the user asks"),
  },
  ({ attach: pid, ...options }) => (pid ? attach(pid) : launch(options))
);

tool("gmod_close", "Close the game you launched. Its settings are not saved.", {}, close);

tool(
  "gmod_status",
  "List open Garry's Mod games: process ID, whether an agent or the user opened it, and which one you are connected to.",
  {},
  status
);

// ---------------------------------------------------------------------------
// Code
// ---------------------------------------------------------------------------
tool(
  "gmod_lua_run",
  `Run a Lua script in the client realm. Prefer one script over a chain of calls: it can wait for things and use the other tools, and returns printed output, return values, screenshots and any new client Lua errors.
Added globals:
  wait(seconds), wait(fn, timeoutSeconds) - pause, or poll fn each frame until truthy and return its value
  mouse{}, keyboard{}, player{}, screenshot{}, panels{} - the gmod_ tools of the same name, same arguments; panel may also be a panel object
  state{} - table of the player, weapon, aim target and nearby entities
Example: keyboard{key="F4"} wait(function() return IsValid(MyMenu) end) mouse{panel=MyMenu.Buy, click=true} wait(0.5) screenshot{} return MyMenu.Total
A failed step stops the script and reports the line. Held input is released when it ends. A map change ends it.`,
  {
    code: z.string().describe("Lua source"),
    timeoutMs: z.number().max(120000).optional().describe("Default 15000"),
  },
  ({ code, timeoutMs }) => run({ code }, timeoutMs)
);

tool(
  "gmod_wait_for",
  "Wait until one condition holds. Unlike wait() in a script, this survives map changes and reconnects. A timeout returns matched:false.",
  {
    inGame: z.boolean().optional().describe("A map is loaded, the player has joined and loading hitches are over"),
    lua: z.string().optional().describe("Lua expression that returns something truthy"),
    console: z.string().optional().describe("Case-insensitive regex matching a new console line"),
    hook: z.string().optional().describe("Client hook that fires, e.g. OnPlayerChat; returns its arguments"),
    luaError: z.boolean().optional().describe("A new client Lua error"),
    timeoutMs: z.number().optional().describe("Default 10000, max 300000"),
  },
  async (args) => {
    const problem = validateWaitArgs(args);
    if (problem) throw new Error(problem);
    return waitFor(game().ipc, args);
  }
);

tool(
  "gmod_console",
  "Run a console command, read the console, or both. With a command, returns what was printed after it. Covers map, connect, cvars, binds and server-side lua_run on a listen server. Contains client and listen server output, including errors from both.",
  {
    command: z.string().optional().describe("Console line to run, e.g. 'map gm_flatgrass'"),
    filter: z.string().optional().describe("Only lines containing this"),
    minSeverity: z.enum(["warning", "error"]).optional().describe("error includes Lua errors"),
    sinceId: z.number().optional().describe("Only lines after this ID (nextId from an earlier call)"),
    limit: z.number().optional().describe("Most recent lines to return (default 50)"),
  },
  async ({ command, filter, minSeverity, sinceId, limit }) => {
    const latest = async () => (await request("console_log", { lines: 1 })).nextId as number;
    let since = sinceId ?? 0;
    if (command) {
      assertAllowedCommand(command);
      since = (await latest()) - 1;
      await request("console_command", { command });
      // Return once output has been quiet for a moment.
      let seen = since + 1;
      for (let quiet = 0, waited = 0; quiet < 3 && waited < 20; waited++) {
        await sleep(100);
        const now = await latest();
        quiet = now === seen ? quiet + 1 : 0;
        seen = now;
      }
    }
    const { lines, nextId } = await request("console_log", {
      sinceId: since,
      lines: limit ?? 50,
      filter: filter ?? "",
      severity: minSeverity === "error" ? 3 : minSeverity === "warning" ? 1 : 0,
    });
    const body = lines.map((l: any) => `${l.severity >= 3 ? "ERROR " : l.severity >= 1 ? "WARN " : ""}${l.text}`).join("\n");
    return { content: [text(`${body || "(no output)"}\n[nextId ${nextId}]`)] };
  }
);

tool(
  "gmod_lua_errors",
  "Client Lua errors with file, line, stack, addon and repeat count, identical ones merged. Pass back nextSeq as since, with epoch, to get only newer ones; the epoch changes with the map. For server errors use gmod_console with minSeverity error.",
  {
    since: z.number().optional(),
    epoch: z.string().optional(),
    limit: z.number().optional().describe("Default 20"),
    clear: z.boolean().optional().describe("Forget them after reading"),
  },
  (args) => request("lua_errors", args)
);

// ---------------------------------------------------------------------------
// Seeing and using the game
// ---------------------------------------------------------------------------
tool(
  "gmod_screenshot",
  "Take a screenshot including the HUD and menus. marks draws numbers on clickable panels or visible entities and lists them; use a panel's number as mark in other tools. Needs a loaded map.",
  {
    ...panelTarget,
    padding: z.number().optional().describe("Extra pixels around the panel"),
    x: z.number().optional().describe("Crop left; with y, w, h"),
    y: z.number().optional(),
    w: z.number().optional(),
    h: z.number().optional(),
    marks: z.enum(["panels", "entities", "both"]).optional(),
    maxMarks: z.number().optional().describe("Default 60"),
    radius: z.number().optional().describe("Entity mark radius in units (default 2048)"),
    includeOccluded: z.boolean().optional().describe("Also mark entities behind walls"),
    format: z.enum(["jpeg", "png"]).optional(),
    quality: z.number().min(1).max(100).optional().describe("JPEG quality (default 80)"),
  },
  (args) => run({ tool: "screenshot", args })
);

tool(
  "gmod_panels",
  "Inspect VGUI/Derma. With no target, lists the visible panel tree, optionally filtered. With a target, returns that panel's details: whether a player could click it and why not, its state, parents, and the Lua files and lines that define it.",
  {
    ...pointTarget,
    filter: z.string().optional().describe("List only panels whose text, name or class contains this, with their parents"),
    includeInvisible: z.boolean().optional(),
    maxDepth: z.number().optional().describe("Default 12"),
    limit: z.number().optional().describe("Most panels to list (default 300)"),
  },
  (args) => run({ tool: "panels", args })
);

tool(
  "gmod_mouse",
  "Use the mouse like a player: hover, click, drag, scroll or hold. Fails if the panel is covered, disabled or off-screen. With no menu open, clicks are the player's fire buttons. Never moves the user's real mouse. With no action given, it only hovers.",
  {
    ...pointTarget,
    click: z.boolean().optional(),
    double: z.boolean().optional().describe("Double-click"),
    button: z.enum(["left", "right", "middle"]).optional().describe("Default left"),
    drag: z.object({ x: z.number().optional(), y: z.number().optional() }).optional().describe("Drag by this many pixels"),
    dragTo: z.object(pointTarget).optional().describe("Drag onto another panel or position"),
    scroll: z.number().optional().describe("Wheel notches; positive is up"),
    holdMs: z.number().optional().describe("Keep the button down this long, returning immediately"),
  },
  (args) => run({ tool: "mouse", args })
);

tool(
  "gmod_keyboard",
  "Type text or press real keys, triggering binds and code that checks keys (input.IsKeyDown, PlayerButtonDown). For plain movement or firing use gmod_player. With a panel, clicks it first and replaces its text. Text is typed before key is pressed.",
  {
    ...panelTarget,
    text: z.string().optional(),
    append: z.boolean().optional().describe("Add to the panel's text instead of replacing it"),
    key: z.string().optional().describe("Key or combination: F4, E, ESCAPE, ENTER, LSHIFT, CTRL+A"),
    holdMs: z.number().optional().describe("Keep key down this long, returning immediately. Default is a tap"),
    release: z.boolean().optional().describe("First let go of everything held"),
  },
  (args) => run({ tool: "keyboard", args })
);

tool(
  "gmod_player",
  "Move, look and act as the player, whatever keys are bound. Returns the resulting position and view angles.",
  {
    buttons: z
      .array(z.string())
      .optional()
      .describe("attack, attack2, jump, duck, use, reload, speed, walk, zoom, forward, back, moveleft, moveright..."),
    forward: z.number().optional().describe("-1 to 1; negative is back"),
    side: z.number().optional().describe("-1 to 1; positive is right"),
    up: z.number().optional().describe("-1 to 1; for noclip, water and ladders"),
    look: z
      .object({
        pitch: z.number().optional().describe("-89 to 89; negative is up"),
        yaw: z.number().optional(),
        relative: z.boolean().optional().describe("Offset from the current view"),
        instant: z.boolean().optional(),
        speed: z.number().optional().describe("Degrees per tick (default 8)"),
      })
      .optional(),
    holdMs: z.number().optional().describe("Keep buttons and movement going this long, returning immediately. Default is a 100ms tap"),
    release: z.boolean().optional().describe("First stop all held buttons, keys, movement and looking"),
  },
  (args) => run({ tool: "player", args })
);

// ---------------------------------------------------------------------------
await server.connect(new StdioServerTransport());
// stdout carries the protocol; stderr is safe for logging.
console.error("[gmod-mcp] server ready");
