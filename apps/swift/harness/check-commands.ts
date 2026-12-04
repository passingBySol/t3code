// Decodes every command the Swift app builds with the contract's JSON codec.
import * as NodeChildProcess from "node:child_process";
import { OrchestrationV2Command } from "@t3tools/contracts";
import * as Schema from "effect/Schema";

const decode = Schema.decodeUnknownSync(Schema.toCodecJson(OrchestrationV2Command));
const commands = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/release/t3-parity", import.meta.url).pathname,
    ["commands"],
    {
      encoding: "utf8",
    },
  ),
);
let failed = 0;
for (const command of commands) {
  try {
    decode(command);
  } catch (error: any) {
    failed += 1;
    console.log(`FAIL ${command.type}: ${String(error.message).split("\n").slice(0, 2).join(" ")}`);
  }
}
console.log(
  `${commands.length - failed}/${commands.length} sidebar commands decode as OrchestrationV2Command`,
);

// Pull request RPC inputs, by the method they are sent to.
import {
  PullRequestActionInput,
  PullRequestCommentInput,
  PullRequestDiffInput,
  PullRequestListInput,
  PullRequestRef,
  PullRequestSubmitReviewInput,
} from "@t3tools/contracts";
const inputs: Record<string, Schema.Top> = {
  "pullRequests.list": PullRequestListInput,
  "pullRequests.detail": PullRequestRef,
  "pullRequests.diff": PullRequestDiffInput,
  "pullRequests.comment": PullRequestCommentInput,
  "pullRequests.submitReview": PullRequestSubmitReviewInput,
  "pullRequests.runAction": PullRequestActionInput,
};
const payloads = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/release/t3-parity", import.meta.url).pathname,
    ["pr-payloads"],
    {
      encoding: "utf8",
    },
  ),
);
let payloadFailures = 0;
for (const { method, payload } of payloads) {
  try {
    Schema.decodeUnknownSync(Schema.toCodecJson(inputs[method] as never))(payload);
  } catch (error: any) {
    payloadFailures += 1;
    console.log(`FAIL ${method}: ${String(error.message).split("\n").slice(0, 2).join(" ")}`);
  }
}
console.log(`${payloads.length - payloadFailures}/${payloads.length} pull request inputs decode`);

// Preview (browser panel) RPC inputs.
import {
  PreviewAdjustInput,
  PreviewClearProfileInput,
  PreviewCloseInput,
  PreviewListInput,
  PreviewOpenInput,
  PreviewReportProfilesInput,
  PreviewReportStatusInput,
  PreviewResizeInput,
} from "@t3tools/contracts";
const previewInputs: Record<string, Schema.Top> = {
  "preview.open": PreviewOpenInput,
  "preview.close": PreviewCloseInput,
  "preview.list": PreviewListInput,
  "preview.reportStatus": PreviewReportStatusInput,
  "preview.resize": PreviewResizeInput,
  "preview.adjust": PreviewAdjustInput,
  "preview.reportProfiles": PreviewReportProfilesInput,
  "preview.clearProfile": PreviewClearProfileInput,
};
const previewPayloads = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/release/t3-parity", import.meta.url).pathname,
    ["preview-payloads"],
    { encoding: "utf8" },
  ),
);
let previewFailures = 0;
for (const { method, payload } of previewPayloads) {
  try {
    Schema.decodeUnknownSync(Schema.toCodecJson(previewInputs[method] as never), {
      onExcessProperty: "error",
    })(payload);
  } catch (error: any) {
    previewFailures += 1;
    console.log(`FAIL ${method}: ${String(error.message).split("\n").slice(0, 2).join(" ")}`);
  }
}
console.log(
  `${previewPayloads.length - previewFailures}/${previewPayloads.length} preview inputs decode`,
);

// Settings window `server.updateSettings` payloads.
import { ProviderInstanceMutation, ServerSettingsPatch } from "@t3tools/contracts";
const decodeUpdate = Schema.decodeUnknownSync(
  Schema.toCodecJson(
    Schema.Struct({
      patch: ServerSettingsPatch,
      providerInstanceMutation: Schema.optionalKey(ProviderInstanceMutation),
    }),
  ),
  // A misspelled key would otherwise decode and be silently dropped.
  { onExcessProperty: "error" },
);
// The patch types `sourceControlHosts` values as unknown; the GitHub driver owns their shape.
// Not a harness dependency, so it is imported by path.
const { settings: GitHubSettings } =
  await import("../../../packages/source-control-github/src/client/definition.ts");
const decodeGitHub = Schema.decodeUnknownSync(Schema.toCodecJson(GitHubSettings as Schema.Top), {
  onExcessProperty: "error",
});
const updates = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/release/t3-parity", import.meta.url).pathname,
    ["settings-patches"],
    {
      encoding: "utf8",
    },
  ),
);
let updateFailures = 0;
for (const update of updates) {
  try {
    decodeUpdate(update);
    const github = update.patch.sourceControlHosts?.github;
    if (github) decodeGitHub(github);
  } catch (error: any) {
    updateFailures += 1;
    console.log(
      `FAIL ${JSON.stringify(update).slice(0, 120)}: ${String(error.message).split("\n").slice(0, 2).join(" ")}`,
    );
  }
}
console.log(`${updates.length - updateFailures}/${updates.length} settings updates decode`);

// Provider sign-in, install and ACP Registry inputs, decoded with each RPC's payload schema.
import { WsRpcGroup } from "@t3tools/contracts";
const providerPayloads = JSON.parse(
  NodeChildProcess.execFileSync(
    new URL("../.build/release/t3-parity", import.meta.url).pathname,
    ["provider-payloads"],
    { encoding: "utf8" },
  ),
);
let providerFailures = 0;
for (const { method, payload } of providerPayloads) {
  try {
    const rpc = WsRpcGroup.requests.get(method);
    if (rpc === undefined) throw new Error("unknown RPC method");
    Schema.decodeUnknownSync(Schema.toCodecJson(rpc.payloadSchema as Schema.Top), {
      onExcessProperty: "error",
    })(payload);
  } catch (error: any) {
    providerFailures += 1;
    console.log(`FAIL ${method}: ${String(error.message).split("\n").slice(0, 2).join(" ")}`);
  }
}
console.log(
  `${providerPayloads.length - providerFailures}/${providerPayloads.length} provider setup inputs decode`,
);
