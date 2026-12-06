import * as Effect from "effect/Effect";
import * as SqlClient from "effect/sql/SqlClient";

import { visibleMessagePreview } from "../../orchestration-v2/visibleMessagePreview.ts";

// The thread shell carries a short preview of the latest completed assistant
// message. It is stored per message when the message completes, so hot shell
// queries read ~200 chars instead of a body. Backfill the one message each
// thread currently shows; older messages fill in when they next complete.
export default Effect.gen(function* () {
  const sql = yield* SqlClient.SqlClient;

  const columns = yield* sql<{ readonly name: string }>`
    PRAGMA table_info(orchestration_v2_projection_messages)
  `;
  if (!columns.some((column) => column.name === "preview")) {
    yield* sql`
      ALTER TABLE orchestration_v2_projection_messages
      ADD COLUMN preview TEXT
    `;
  }

  const latestByThread = yield* sql<{
    readonly message_id: string;
    readonly text: string | null;
  }>`
    SELECT message_id, text
    FROM (
      SELECT
        message.message_id,
        json_extract(message.payload_json, '$.text') AS text,
        ROW_NUMBER() OVER (
          PARTITION BY message.thread_id
          ORDER BY message.updated_at DESC, message.message_id DESC
        ) AS row_number
      FROM orchestration_v2_projection_messages message
      LEFT JOIN orchestration_v2_projection_runs run ON run.run_id = message.run_id
      WHERE message.role = 'assistant'
        AND message.streaming = 0
        AND (run.status IS NULL OR run.status <> 'rolled_back')
    )
    WHERE row_number = 1
  `;

  yield* Effect.forEach(
    latestByThread,
    (row) => sql`
      UPDATE orchestration_v2_projection_messages
      SET preview = ${visibleMessagePreview(row.text ?? "")}
      WHERE message_id = ${row.message_id}
    `,
    { discard: true },
  );
});
