// Checks T3Core `Keybindings` (Sources/T3Core/Keybindings.swift) against the
// TS parser, defaults, merge and resolution the web client uses.
//   swift build --product t3-parity && node harness/check-keybindings.ts [cases=4000] [seed=1]
import * as NodeChildProcess from "node:child_process";
import * as NodeModule from "node:module";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import type { KeybindingRule, KeybindingCommand } from "@t3tools/contracts";
import {
  DEFAULT_RESOLVED_KEYBINDINGS,
  compileResolvedKeybindingsConfig,
  mergeWithDefaultKeybindings,
} from "@t3tools/shared/keybindings";

// The web sources import without extensions, which Node's resolver needs.
NodeModule.registerHooks({
  resolve: (specifier, context, next) => {
    try {
      return next(specifier, context);
    } catch (error) {
      if (!specifier.startsWith(".")) throw error;
      return next(`${specifier}.ts`, context);
    }
  },
});
const { effectiveShortcutsForCommand, resolveShortcutCommand } =
  await import("../../web/src/keybindings.ts");

const count = Number(process.argv[2] ?? 4000);
let seed = Number(process.argv[3] ?? 1);
const random = () => ((seed = (seed * 1103515245 + 12345) % 2147483648), seed / 2147483648);
const int = (n: number) => Math.floor(random() * n);
const pick = <T>(items: ReadonlyArray<T>) => items[int(items.length)]!;

const identifiers = [
  "terminalFocus",
  "terminalOpen",
  "previewFocus",
  "previewOpen",
  "editableFocus",
  "modelPickerOpen",
  "composerFocus",
  "draftThreadRoute",
  "turnRunning",
  "composerRequiresModifier",
  "rightPanelOpen",
  "usagePageOpen",
  "isDesktop",
  "isWeb",
  "unknownFlag",
  "true",
  "false",
];
const commands = [...new Set(DEFAULT_RESOLVED_KEYBINDINGS.map((rule) => rule.command))];
// [key, code] pairs a US or non-Latin layout produces, shifted or not.
const keys: ReadonlyArray<[string, string]> = [
  ...[..."abcdefghijklmnopqrstuvwxyz"].map((c): [string, string] => [c, `Key${c.toUpperCase()}`]),
  ...[..."ABZ"].map((c): [string, string] => [c, `Key${c}`]),
  ["å", "KeyA"],
  ["ф", "KeyA"],
  ["и", "KeyB"],
  ["Ω", "KeyZ"],
  ...[..."0123456789"].map((c): [string, string] => [c, `Digit${c}`]),
  ["!", "Digit1"],
  ["@", "Digit2"],
  ["&", "Digit7"],
  ["[", "BracketLeft"],
  ["{", "BracketLeft"],
  ["]", "BracketRight"],
  ["}", "BracketRight"],
  ["=", "Equal"],
  ["+", "Equal"],
  ["-", "Minus"],
  ["_", "Minus"],
  [",", "Comma"],
  [".", "Period"],
  ["/", "Slash"],
  ["?", "Slash"],
  ["`", "Backquote"],
  ["'", "Quote"],
  [";", "Semicolon"],
  ["\\", "Backslash"],
  ["Enter", "Enter"],
  ["Escape", "Escape"],
  ["Tab", "Tab"],
  [" ", "Space"],
  ["Backspace", "Backspace"],
  ["ArrowUp", "ArrowUp"],
  ["ArrowDown", "ArrowDown"],
  ["ArrowLeft", "ArrowLeft"],
  ["F5", "F5"],
];
const keyTokens = [
  ..."abcdeklmnprstwz0123456789[]=-+,./`;'\\",
  "enter",
  "escape",
  "esc",
  "space",
  "tab",
  "arrowup",
  "arrowdown",
  "backspace",
  "f5",
];
const modifierTokens = ["mod", "cmd", "meta", "ctrl", "control", "shift", "alt", "option"];

function randomKey(): string {
  if (random() < 0.06) return pick(["", "+", "mod+", "mod++", "a+b", "mod+ +x", "shift"]);
  const parts = Array.from({ length: int(3) }, () => pick(modifierTokens));
  parts.push(pick(keyTokens));
  const text = parts.join(random() < 0.1 ? " + " : "+");
  return random() < 0.1 ? text.toUpperCase() : text;
}

function randomWhen(depth = 0): string {
  const roll = random();
  if (depth > 2 || roll < 0.4) return (random() < 0.3 ? "!" : "") + pick(identifiers);
  if (roll < 0.55) return `!(${randomWhen(depth + 1)})`;
  if (roll < 0.7) return `(${randomWhen(depth + 1)})`;
  return `${randomWhen(depth + 1)} ${pick(["&&", "||"])} ${randomWhen(depth + 1)}`;
}

function randomWhenSource(): string | undefined {
  const roll = random();
  if (roll < 0.35) return undefined;
  if (roll < 0.4)
    return pick(["", "&&", "a &&", "(a", "a)", "a b", "a & b", "1abc", "!!!x", "a.b-c_d", " x "]);
  return randomWhen();
}

const cases = Array.from({ length: count }, () => {
  const custom: KeybindingRule[] = Array.from({ length: int(4) === 0 ? 0 : int(8) }, () => {
    const when = randomWhenSource();
    const command = (random() < 0.8 ? pick(commands) : "script.build.run") as KeybindingCommand;
    return when === undefined ? { key: randomKey(), command } : { key: randomKey(), command, when };
  });
  const context = Object.fromEntries(
    identifiers
      .filter((name) => name !== "true" && name !== "false")
      .map((name) => [name, random() < 0.3]),
  );
  const [key, code] = pick(keys);
  const event = {
    key,
    code,
    metaKey: random() < 0.6,
    ctrlKey: random() < 0.15,
    shiftKey: random() < 0.3,
    altKey: random() < 0.15,
  };
  const rules = mergeWithDefaultKeybindings(compileResolvedKeybindingsConfig(custom));
  const options = { platform: "MacIntel", context };
  const labelled = pick(commands);
  const effective = effectiveShortcutsForCommand(rules, labelled, options)[0] ?? null;
  return {
    input: { custom, context, event, labelled },
    expected: {
      command: resolveShortcutCommand(event, rules, options),
      effective,
      rules: rules.length,
    },
  };
});

const file = NodePath.join(
  NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "t3-keys-")),
  "cases.json",
);
NodeFS.writeFileSync(file, JSON.stringify(cases.map((entry) => entry.input)));
const parity = new URL("../.build/debug/t3-parity", import.meta.url).pathname;
const actual = JSON.parse(
  NodeChildProcess.execFileSync(parity, ["keybindings", file], {
    encoding: "utf8",
    maxBuffer: 1 << 28,
  }),
);

// Swift writes object keys in its own order.
const canonical = (value: unknown): string =>
  JSON.stringify(value, (_key, inner) =>
    inner && typeof inner === "object" && !Array.isArray(inner)
      ? Object.fromEntries(Object.entries(inner).sort(([a], [b]) => a.localeCompare(b)))
      : inner,
  );
let failed = 0;
// The compiled defaults themselves, rule by rule.
if (canonical(actual.defaults) !== canonical(DEFAULT_RESOLVED_KEYBINDINGS)) {
  failed += 1;
  console.log("FAIL defaults differ from DEFAULT_RESOLVED_KEYBINDINGS");
}
cases.forEach((entry, index) => {
  const got = actual.cases[index];
  const want = entry.expected;
  if (
    got.command !== want.command ||
    got.rules !== want.rules ||
    canonical(got.effective) !== canonical(want.effective)
  ) {
    failed += 1;
    if (failed <= 8)
      console.log(
        `FAIL case ${index}: ${JSON.stringify(entry.input)}\n  want ${JSON.stringify(want)}\n  got  ${JSON.stringify(got)}`,
      );
  }
});
const resolved = cases.filter((entry) => entry.expected.command !== null).length;
console.log(`${resolved}/${cases.length} presses resolve to a command`);
console.log(`${cases.length - failed}/${cases.length} keybinding cases match the TS resolution`);
process.exit(failed === 0 ? 0 : 1);
