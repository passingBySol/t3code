# Swift client parity

Native macOS client (SwiftUI) for a T3 Code server. This file tracks feature
parity with the TypeScript clients (`apps/web`, `apps/desktop`,
`packages/client-runtime`).

Legend: [x] done and verified · [~] partial · [ ] not started

## Build and run

- `swift build -c release` from `apps/swift` (macOS 15+, Swift 6).
- `scripts/bundle.sh` wraps the binary in `.build/T3 Code (Swift).app`.
  Notifications and the Dock badge need the bundle. It also builds the server
  (`vp pack` in `apps/server`, after `vp i`), installs the server's runtime
  native packages into `.build/server-runtime` with npm (re-run only when
  their versions change), and copies the server, those packages, the host's
  Node and `apps/web/dist` (when built) into `Contents/Resources/server`.
  `T3_BUNDLE_SERVER=0` skips that.
- On launch the app starts its own server and connects to it, like the
  desktop app. Its data lives in the T3 home: `T3CODE_HOME`, else Settings →
  Server → T3 home, else `~/.t3` (the desktop app's default). Only one server
  can own a home, so quit the desktop app first or pick another home. Node
  and the server entry default to the bundled ones; `T3CODE_NODE` /
  `T3CODE_SERVER_ENTRY` or the same settings page override them (without a
  bundled Node the app asks the login shell). `T3_LOCAL_SERVER=0` or the
  toggle turns it off. The log is `<home>/userdata/logs/server-child.log`.
- For remote servers, paste a pairing link from `t3 pair` or Settings → Connections.
- Scripted runs: `T3_SKIP_SAVED_SERVERS=1` skips the keychain's saved servers.

## Verification

- `node harness/gen.ts <cases-per-thread> <seed>` then
  `.build/release/t3-parity fixtures/cases`: Swift reducers vs the real TS
  reducers on fuzzed streams built from recorded threads (shell, thread,
  sidebar shelves), plus incremental-markdown vs full-parse.
- `node harness/gen-grouping.ts` then `.build/release/t3-parity grouping`:
  sidebar project groups vs `projectGrouping.ts` `buildProjectGroups`.
- `node harness/gen-terminal.ts` then `.build/release/t3-parity terminal`:
  terminal output model vs `packages/shared/src/terminalOutput.ts`.
- `node harness/check-commands.ts`: every command the app sends (built in
  `T3Core/ThreadCommands.swift` and `ThreadAction.swift`) decodes as
  `OrchestrationV2Command`, and every pull request input
  (`T3Core/PullRequestPayloads.swift`) decodes as its contract schema.
- `harness/fake-codex.mjs`: free, scripted Codex stand-in (`[approval]`,
  `[question]` in a prompt trigger requests). Register it as a provider
  instance with `binaryPath` pointing at a launcher for it.
- `harness/bench.py`, `harness/energy.py`: resource and energy comparisons.

## Connection and sync

- [x] Local server (`LocalBackend.swift`, the desktop app's `src/backend`): starts the bundled server with the desktop bootstrap envelope on fd 3 (desktop mode, port scanned from 3773, T3 home, rotating bootstrap secret, network / Tailscale exposure read from the desktop app's `desktop-settings.json`), signs in with the bootstrap token without pairing, restarts with backoff (0.5 s doubling to 10 s; not after exit 78, another server owns the home), installs the `<home>/bin/t3` shim, stops on quit (SIGTERM, SIGKILL after 5 s); the server exits by itself when the app dies. Verified with a temp home: connect, restart after killing the server, exit on quit and on app SIGKILL, exit 78 shown. Not yet: changing exposure from this app (it reads the desktop app's setting), resource monitor, desktop telemetry / browser fds, the local server's session is not kept across launches (a new one each launch, as the desktop app does)
- [x] Pairing link → OAuth token exchange → bearer; keychain storage
- [x] Effect RPC over WebSocket (acks, interrupts, pings, 15 s liveness)
- [x] Reconnect with exponential backoff
- [x] Shell subscription + reducer (parity-tested)
- [x] Thread subscription + projection reducer, bounded/compact snapshots (parity-tested)
- [x] Load earlier history: HTTP history pages, merge parity-tested (`history` cases)
- [x] Multiple environments: pair several servers (keychain list, legacy entry migrated), one sidebar across all of them, Servers list with live status and remove, selection and actions routed to the owning server (verified live with two servers)
- [~] T3 Connect relay, DPoP: hosted pairing links (`app.t3.codes/pair?host=…`) reach tunnelled environments; ES256 DPoP proofs (`T3Net/DPoP.swift`, key in keychain) verified by the server's `verifyDpopProof` and live against a dev server (`node harness/check-dpop.ts`); relay connect (`T3Net/Relay.swift`) written but not run. Not yet: T3 Connect sign-in (Clerk session JWT), so no UI reaches the relay; renewing the 1-hour DPoP token

## Sidebar

- [x] Projects ordered by activity; pinned / active / snoozed / settled shelves (parity-tested)
- [x] Settled shelf collapsed with count
- [x] Rename, pin/unpin, settle/unsettle, snooze/unsnooze, archive, delete (schema-checked)
- [x] Mark read on open (`thread.visit`)
- [x] Archived threads list (`getArchivedShellSnapshot`) with open / unarchive / delete
- [x] Status dots (working, approval, input, waiting, failed, usage limit) and unread completions; status rules parity-tested
- [x] Drag to reorder pinned and active threads (`planPinnedReorder` port, fuzz-tested: `node harness/gen-order.ts` + `t3-parity order`; active reorder gated on `threadActiveReorder`)
- [x] Working shelf (General settings), parity-tested
- [x] Project grouping across environments and checkouts (repository / repository path / separate, Settings → General): `buildProjectGroups` port, fuzz-tested (`node harness/gen-grouping.ts` + `t3-parity grouping`), verified live. Not yet: per-project grouping overrides
- [x] Add (folder picker on a local server, typed path on a remote one), rename, remove projects — verified live

## Thread view

- [x] Transcript: user, assistant (block markdown), reasoning, commands, tools, file changes, checkpoints, errors
- [x] Live streaming, bottom-follow only when at bottom
- [x] Windowed rendering (60 rows, grows on scroll-up)
- [x] Expandable command output (`subscribeCommandOutput`); terminal model ported from shared/terminalOutput.ts, fuzz-tested (`t3-parity terminal`); colours not rendered yet
- [x] Diffs per turn (click a checkpoint) and full thread (toolbar), verified live
- [x] Checkpoint restore: conversation only, or conversation + files for worktree threads (the server refuses worktrees nested in a path another thread uses). Both verified live: a file restore removed the later turn's file and reset `NOTES.md` in the worktree
- [x] Subagent rows (prompt, progress/result, open child thread), parent-thread button, subagent count badge, subagents hidden from the sidebar (parity-tested); side questions (ask, follow up, delete); fork from an assistant message (verified live)
- [x] Proposed plans (markdown, Implement, Implement in new thread with `sourcePlanRef`) and to-do lists with step status
- [x] Find in thread (⌘F) via `orchestration.searchThread`, paging in history to reach older matches

## Composer

- [x] Send, steer (server-resolved delivery), stop
- [x] Model picker, access mode, plan mode (new and existing threads)
- [x] New thread via `orchestration.launchThread`
- [x] Approvals and user-input questions (respond, dismiss)
- [x] New thread in project folder or a new worktree from a local branch (`vcs.listRefs`), verified live
- [x] Attachments: images (≤10 MB) and files (≤50 MB) by picker, drop or paste, uploaded through signed URLs (`attachments.createUploadUrl`), with image thumbnails and file chips on sent messages (`assets.createUrl`); upload and preview verified live (paste not exercised by tests)
- [x] Queue: queue while running (⌥⌘↩), edit, reorder, cancel, steer now, resume a held queue; state derivation parity-tested, operations verified live
- [x] Past-prompt completion (Tab) and ⌃R history search, @ file mentions (`projects.searchEntries`), $ skills and / commands from the provider, `!command` shell runs (verified live). History ranking is simpler than the web's fuzzy scorer
- [x] Model options (select / boolean descriptors: reasoning effort, fast mode, …), schema-checked and verified live

## App

- [~] Settings window (⌘,): General (working shelf, notifications, new-thread model / permissions / workspace / submodules, usage-limit switches, auto-settle, streaming, background activity, update checks, text generation model), Appearance, Providers (status, enable/disable, binary path, refresh, model favorites / hidden / custom models), Source control (tools, GitHub accounts and token, auto-pull, merge method, branch naming, writing style, writer model, review guides), Projects (name, per-project model and workspace), Integrations (agent browser access), Usage, Scheduled tasks, Connections, Storage, Diagnostics (processes, resource peak, traces, OpenTelemetry export), Server — payloads schema-checked (`t3-parity settings-patches`), verified live. Keybindings. Not yet: Git fetch interval is read-only (server bug: Duration patches return a Defect), client-only settings (project sort, timestamps, archive/delete confirmations, PR links in app), Swift new-thread drafts still ignore the global default model / permissions
- [x] ⌘K palette (titles, message search, actions incl. pull requests); shortcuts come from the server's keybindings (new thread, palette, terminal, find, stop, prompt history, previous / next / jump-to thread, settle, pin), and Settings → Keybindings re-records or removes any binding, conditional ones included (verified live)
- [x] Notifications (completed, approval needed, input needed, failed, usage limit) with the web coordinator's rules, Dock badge for threads needing attention; click opens the thread. Requires the app bundle (`scripts/bundle.sh`)
- [~] Terminal (⌘J): per-thread shell via `terminal.attach` / write / clear / restart / close, emulated by SwiftTerm (the web uses ghostty-wasm) with resize, so full-screen TUIs work (`top` verified live). Browser panel (⇧⌘J): per-thread tabs from `preview.list` + `subscribePreviewEvents`; this Mac hosts its own tabs in WKWebView and reports `preview.reportStatus`; agent tabs run in the server's browser and are watched read-only over `/api/preview-stream/ws`; tabs another client or agent opens reveal the panel (schema-checked, verified live). Not yet: taking control of server tabs, localhost forwarding for remote environments, zoom / viewport / appearance, profiles, recording, element picking
- [x] Source control panel: live status (`subscribeVcsStatus`), changed files, ahead/behind, open PR and the thread's linked PRs, pull, commit / commit & push / commit, push & PR / push / create PR with streamed progress (commit verified live), switch / create branch, initialize a repo. link / unlink pull requests (verified live), a Pull requests page (host listing via `pullRequests.list` with state filter and search, plus PRs linked to threads), and a review view: description, comments, review threads and commits, checks, the diff (`/api/pull-requests/diff`, sliced), the review guide, comment / review verdicts and merge / ready / draft / close / reopen / delete-branch per the viewer's permissions. Read paths verified live on a real GitHub PR; write paths schema-checked only (they publish to the host). Not yet: inline review comments, reactions, labels, reviewers, stacks
- [x] Usage (Settings → Usage: cost, cache savings, per model, per day) and scheduled tasks (list, enable, run now, delete, create / edit with interval, time-of-day + weekdays, or webhook triggers) — verified live
- iOS / mobile: out of scope. The React Native app stays the mobile client; this port is the macOS client only.

## Performance and energy (vs Electron, same data)

- Memory: 48 MB vs 430 MB phys footprint
- Idle energy impact: 0.01 vs 2.2; wakeups 0–2/s vs ~1,000/s
- Streaming energy impact: 7.1 (focused) / 2.5 (unfocused) / 0.24 (hidden) vs 8.6 / — / 3.9
- Thread switching: 1.2 vs 4.0 CPU-s for 20 threads
