// Checks T3Core `ChatCanvasLayout` against the web's `resolveChatCanvasLayout`
// (no preview) and `resolveThreadDetailsCardLayout`, imported from apps/web
// source. A resolve hook maps the web's `~/` alias and extensionless imports.
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeModule from "node:module";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

const webSrc = new URL("../../web/src/", import.meta.url).href;
NodeModule.register(
  "data:text/javascript," +
    encodeURIComponent(`
      export async function resolve(specifier, context, next) {
        if (specifier.startsWith("~/")) specifier = ${JSON.stringify(webSrc)} + specifier.slice(2);
        if (/^(\\.|file:)/.test(specifier) && !/\\.[cm]?[jt]s$/.test(specifier)) {
          try { return await next(specifier + ".ts", context); } catch {}
        }
        return next(specifier, context);
      }`),
);

const { resolveChatCanvasLayout } = await import(`${webSrc}components/chat/chatCanvasLayout.ts`);
const { resolveThreadDetailsCardLayout } = await import(
  `${webSrc}components/chat/threadDetailsCardLayout.ts`
);

// Widths cross every branch: popover card, card squeezing the lane, centered
// lane beside the card, and narrow canvases below the lane's minimum.
const cases = [];
for (let width = 0; width <= 2600; width += 7)
  for (const height of [100, 183, 184, 900])
    for (const padding of [12, 48])
      for (const maxChatWidth of [736, 1152, width])
        for (const detailsOpen of [false, true])
          cases.push({ width, height, padding, maxChatWidth, minChatWidth: 640, detailsOpen });

const expected = cases.map((input) => {
  const container = { width: input.width, height: input.height };
  const card = resolveThreadDetailsCardLayout({
    container,
    lane: { padding: input.padding, minChatWidth: input.minChatWidth },
    frame: null,
  });
  const { chat } = resolveChatCanvasLayout({
    container,
    preview: null,
    padding: input.padding,
    maxChatWidth: input.maxChatWidth,
    minChatWidth: input.minChatWidth,
    detailsCard:
      input.detailsOpen && card
        ? { left: card.x, right: card.x + card.width, bottom: card.y + card.height }
        : null,
  });
  return {
    card: card && { x: card.x, width: card.width, y: card.y, height: card.height },
    chat,
  };
});

const file = NodePath.join(
  NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "t3-canvas-")),
  "cases.json",
);
NodeFS.writeFileSync(file, JSON.stringify(cases));
const actual = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/debug/t3-parity", import.meta.url).pathname,
    ["chat-canvas", file],
    { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
  ),
);
const canonical = (value: unknown): string =>
  JSON.stringify(value, (_, inner) =>
    inner && typeof inner === "object" && !Array.isArray(inner)
      ? Object.fromEntries(Object.entries(inner).sort(([a], [b]) => a.localeCompare(b)))
      : inner,
  );
let failed = 0;
cases.forEach((input, index) => {
  if (canonical(actual[index]) === canonical(expected[index])) return;
  failed += 1;
  if (failed <= 5) {
    console.log(`FAIL ${JSON.stringify(input)}`);
    console.log(`  TS    ${JSON.stringify(expected[index])}`);
    console.log(`  Swift ${JSON.stringify(actual[index])}`);
  }
});
console.log(
  `${cases.length - failed}/${cases.length} chat canvas layouts match chatCanvasLayout.ts`,
);
process.exit(failed === 0 ? 0 : 1);
