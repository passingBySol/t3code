// Prepares or drives the energy benchmark's streaming thread.
//
//   T3_SERVER=… T3_BEARER=… node stream-setup.ts create     → prints thread id
//   T3_SERVER=… T3_BEARER=… node stream-setup.ts send <id>  → starts one turn
import * as NodeCrypto from "node:crypto";
import { connect } from "./rpc.ts";

const [mode, existingThreadId] = process.argv.slice(2);
const client = await connect();
const ROOT = "/tmp/t3seed/bench-project";

if (mode === "create") {
  let shell: any;
  await client.stream("orchestration.subscribeShell", {}, (item) => {
    if (item.kind !== "snapshot") return false;
    shell = item.snapshot;
    return true;
  });
  let project = shell.projects.find((candidate: any) => candidate.workspaceRoot === ROOT);
  if (!project) {
    const projectId = NodeCrypto.randomUUID();
    await client.call("projects.mutate", {
      type: "project.create",
      commandId: NodeCrypto.randomUUID(),
      projectId,
      title: "energy-bench",
      workspaceRoot: ROOT,
    });
    project = { id: projectId };
  }
  const threadId = NodeCrypto.randomUUID();
  await client.call("orchestration.dispatchCommand", {
    type: "thread.create",
    createdBy: "user",
    creationSource: "web",
    commandId: NodeCrypto.randomUUID(),
    threadId,
    projectId: project.id,
    title: "Energy bench stream",
    modelSelection: { instanceId: "fakecodex", model: "gpt-6-luna" },
    runtimeMode: "full-access",
    interactionMode: "default",
    branch: null,
    worktreePath: null,
  });
  console.log(threadId);
} else if (mode === "send") {
  const result = await client.call("orchestration.dispatchCommand", {
    type: "message.dispatch",
    createdBy: "user",
    creationSource: "web",
    commandId: NodeCrypto.randomUUID(),
    threadId: existingThreadId,
    messageId: NodeCrypto.randomUUID(),
    text: "Explain the orchestration pipeline in detail.",
    attachments: [],
    dispatchMode: { type: "start_immediately" },
  });
  console.log(JSON.stringify(result));
}
client.close();
