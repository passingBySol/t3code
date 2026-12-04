// Checks T3Core `NewThreadDefaults` against the TS resolution a new thread uses
// (`resolveProjectSettings` + `resolveNewThreadEnvMode`, no t3.json).
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import { ProjectId, ServerSettings } from "@t3tools/contracts";
import { resolveNewThreadEnvMode, resolveProjectSettings } from "@t3tools/shared/projectSettings";
import * as Schema from "effect/Schema";

const decode = Schema.decodeUnknownSync(ServerSettings);
const encode = Schema.encodeSync(Schema.toCodecJson(ServerSettings));
const projectId = ProjectId.make("project-1");
const codex = { instanceId: "codex", model: "gpt-5.4" };
const claude = { instanceId: "claudeAgent", model: "claude-opus-4-6" };
const cursor = { instanceId: "cursor", model: "auto" };
const root = "/Users/me/projects";

const settingsVariants: ReadonlyArray<Record<string, unknown>> = [
  {},
  { defaultModelSelection: codex, defaultRuntimeMode: "approval-required" },
  { defaultThreadEnvMode: "worktree" },
  {
    defaultModelSelection: claude,
    projectSettingsOverrides: { [projectId]: { defaultModelSelection: codex } },
  },
  {
    projectSettingsOverrides: {
      [projectId]: { defaultModelSelection: null, defaultThreadEnvMode: "local" },
    },
  },
  {
    defaultModelSelection: codex,
    projectSettingsOverrides: { [projectId]: { defaultModelSelection: cursor } },
  },
  {
    projectSettingsOverrides: { [projectId]: { defaultModelSelection: cursor } },
    providerInstances: { cursor: { driver: "cursor", enabled: true } },
  },
  {
    projectSettingsOverrides: {
      [projectId]: {
        defaultModelSelection: claude,
        providerInstances: { claudeAgent: { enabled: false } },
      },
    },
  },
  { projectSettingsOverrides: { [projectId]: { defaultRuntimeMode: "auto-accept-edits" } } },
  { projectSettingsFolded: true, defaultThreadEnvMode: "worktree" },
];
const projects = [
  undefined,
  { workspaceRoot: `${root}/app` },
  {
    workspaceRoot: "/elsewhere/app",
    defaultModelSelection: claude,
    defaultThreadEnvMode: "worktree",
  },
  { workspaceRoot: `${root}/nested/app` },
];

const cases = settingsVariants.flatMap((partial) => {
  const settings = decode(partial);
  return projects.flatMap((project) =>
    [false, true].map((projectHasThreads) => {
      const resolved = resolveProjectSettings(settings, projectId, project as never, null);
      return {
        input: {
          settings: encode(settings),
          project: project ?? null,
          projectHasThreads,
          newProjectsRoot: root,
        },
        expected: {
          model: resolved.settings.defaultModelSelection?.model ?? null,
          instanceId: resolved.settings.defaultModelSelection?.instanceId ?? null,
          runtimeMode: resolved.settings.defaultRuntimeMode,
          envMode: resolveNewThreadEnvMode({
            projectSettings: resolved,
            workspaceRoot: project?.workspaceRoot ?? null,
            newProjectsRoot: root,
            projectHasThreads,
          }),
        },
      };
    }),
  );
});

const file = NodePath.join(
  NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "t3-defaults-")),
  "cases.json",
);
NodeFS.writeFileSync(file, JSON.stringify(cases.map((entry) => entry.input)));
const actual = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/debug/t3-parity", import.meta.url).pathname,
    ["new-thread-defaults", file],
    { encoding: "utf8" },
  ),
);
let failed = 0;
cases.forEach((entry, index) => {
  const got = actual[index];
  const want = entry.expected;
  const same =
    (got.modelSelection?.model ?? null) === want.model &&
    (got.modelSelection?.instanceId ?? null) === want.instanceId &&
    got.runtimeMode === want.runtimeMode &&
    got.envMode === want.envMode;
  if (!same) {
    failed += 1;
    console.log(`FAIL case ${index}: want ${JSON.stringify(want)} got ${JSON.stringify(got)}`);
  }
});
console.log(
  new Set(cases.map((entry) => JSON.stringify(entry.expected))).size,
  "distinct outcomes",
);
console.log(`${cases.length - failed}/${cases.length} new-thread defaults match the TS resolution`);
process.exit(failed === 0 ? 0 : 1);
