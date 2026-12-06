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
- `swift build --product t3-parity && node harness/check-keybindings.ts [cases] [seed]`: T3Core's keybinding parser, defaults, merge, resolution and menu labels vs `packages/shared/src/keybindings.ts` and `apps/web/src/keybindings.ts` on fuzzed rules, presses and focus contexts.
- `node harness/check-commands.ts`: every command the app sends (built in
  `T3Core/ThreadCommands.swift` and `ThreadAction.swift`) decodes as
  `OrchestrationV2Command`, and every pull request input
  (`T3Core/PullRequestPayloads.swift`) decodes as its contract schema.
- `node harness/check-chat-canvas.ts`: `T3Core/ChatCanvasLayout.swift` vs
  the web's `resolveChatCanvasLayout` (no preview) and
  `resolveThreadDetailsCardLayout`, imported from apps/web source (needs
  `vp i` so apps/web resolves its packages).
- `node harness/check-relay.ts`: the T3 Connect client against a local relay
  stand-in and the dev server. `--serve` keeps it up for app runs with
  `T3_RELAY_URL` and `T3_CONNECT_CLERK_TOKEN` (add `T3_CONNECT_AUTO=1`).
- `t3-parity forward-live <server> <bearer> <port>`: localhost forwarding
  through `/api/preview-tunnel`.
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
- [x] Multiple environments: pair several servers (keychain list, legacy entry migrated), one sidebar across all of them, Servers list with host:port, live status and a confirmed remove, selection and actions routed to the owning server (verified live with two servers)
- [~] T3 Connect. Sign-in uses Clerk's Native API like `@clerk/electron` (`T3Net/Clerk.swift`): GitHub / Google / Apple / Microsoft through `ASWebAuthenticationSession` returning on `t3code://app/`, or an email code, then TOTP / backup code when the account asks; new OAuth accounts transfer to sign-up. The account's environments come from the relay with live status, Add connects (relay DPoP token cached for its 30 minutes and replaced once on `invalid_bearer`, descriptor check, environment DPoP token), and the hour-long environment token renews through the relay a minute before it lapses without dropping the socket (`RelayLease` in `T3Connect.swift`). Sign-out removes T3 Connect environments. UI on the empty start screen and App menu → T3 Connect…. Verified: `node harness/check-relay.ts` runs the relay client against a local relay that decodes requests with the relay contract schemas, verifies DPoP proofs, and mints credentials from the dev server (list, status, connect, WebSocket + HTTP with the grant, renewal with the socket kept, rejected-token retry); the app added and used an environment through it and renewed its token on schedule (`T3_LEASE_RENEW_BEFORE`); `T3_PAIRING_URL=x t3-parity clerk-probe` reaches GitHub's authorize page from the live Clerk instance. Not verified: a real sign-in and the real relay (needs an account); whether `ASWebAuthenticationSession` works from the unbundled debug binary (use `scripts/bundle.sh`); passkey sign-in is not offered; account pages (linked environments removal, mobile clients) are web-only. Hosted pairing links (`app.t3.codes/pair?host=…`) and DPoP proofs as before (`node harness/check-dpop.ts`)

## Sidebar

Two tiers after Apple Mail, a deliberate departure from the web's single tree. Tier 1 (`SourcesSidebar`, a native sidebar list) holds Favourites (All Threads, Needs Attention, Running, Pinned, across every server) and one section per server with its projects; tier 2 (`SidebarView`, a native list beside the transcript) lists the selected source's threads as Mail rows: title and time ("Working…" while running), project (smart lists) and branch with a "Needs approval / input" tag, two lines of the latest agent reply, and a status dot. The toggle (⌘B) hides tier 1, then tier 2, then shows both; the state, the source and tier 2's width persist. Previews come from the shell's `latestVisibleMessage`, which the server now fills with the latest completed agent message cut to 200 characters (migration 070), so streaming never changes a row.

- [x] Projects ordered by activity; pinned / active / snoozed / settled shelves (parity-tested)
- [x] Settled shelf collapsed with count
- [x] Rename, pin/unpin, settle/unsettle, snooze/unsnooze (presets or a custom time), mark unread, fork to another provider, archive, delete (schema-checked), from the row's context menu; swipe to settle / wake / un-settle / archive (trailing) or pin (leading) in place of the web's hover buttons; "⌘Z to undo" notice under the thread list
- [x] Tier 1 project menu: new thread, set color, rename, project settings, remove; server header menu: add project, use for new projects and the footer, remove server. A thread opened elsewhere (palette, ⌘1–9, notification) switches tier 2 to its project and opens its shelf. Tier 2's More menu: archived threads, pull requests, project settings; Filter: all, unread, needs attention. Search filters the selected source only (the web searches every project). Dropped: collapsing a project in place and its tinted group background (a project is now a source; its color fills the tier 1 square)
- [x] Mark read on open (`thread.visit`)
- [x] Archived threads list (`getArchivedShellSnapshot`) with open / unarchive / delete
- [x] Status dots (working, approval, input, waiting, failed, usage limit) and unread completions; status rules parity-tested
- [x] Drag to reorder pinned and active threads (`planPinnedReorder` port, fuzz-tested: `node harness/gen-order.ts` + `t3-parity order`; active reorder gated on `threadActiveReorder`)
- [x] Working shelf (General settings), parity-tested
- [x] ↑/↓ move through tier 2 (native list selection); in the search field they walk the matches, Escape clears
- [x] Project grouping across environments and checkouts (repository / repository path / separate, Settings → General): `buildProjectGroups` port, fuzz-tested (`node harness/gen-grouping.ts` + `t3-parity grouping`), verified live. Not yet: per-project grouping overrides
- [x] Add (folder picker on a local server, typed path on a remote one), rename, remove projects — verified live

## Thread view

- [x] Transcript: user, assistant (block markdown), reasoning, commands, tools, file changes, checkpoints, errors
- [x] Live streaming follows the bottom until the reader scrolls up (wheel or trackpad), and resumes once they scroll back down; verified with a Fake Codex stream and scripted wheel events (`T3_SCROLL_UP_AFTER`)
- [x] "Working for 12s" row while a run is active (ticks once a second while on screen)
- [x] Windowed rendering (60 rows, grows on scroll-up)
- [x] Chat lane placement: transcript, queue and composer sit where `resolveChatCanvasLayout` puts them (sm padding, max width, the details card as an obstacle with 32px clearance), in CSS pixels scaled by the zoom; parity-checked (`check-chat-canvas.ts`). Below the width where the web shows the details card inline, the card opens as a popover from its toggle, as on the web. Not ported: the preview mini-player branch (this app has no mini-player), the find bar as a card obstacle
- [x] Timeline minimap (prompt rail): one tick per loaded prompt at the transcript's left edge, bright while in view; hovering fans the ticks and shows the prompt (bold, one line) with three lines of the turn's last reply; click jumps with the prompt 24px below the top (animated unless Reduce Motion), paging it into the window when needed; previous / next turn buttons above and below; wheel over it scrolls the transcript; visible only when the side gutter is 48px or more, else on hover. Arrow / Home / End / Return / Space once focused. Verified with scripted hover and click (`T3_INPUT` `move:`). Not verified: Tab focus and real wheel events over the rail. Differs: the card text is not selectable; prompts the server has not paged in yet are not on the rail (same as the web)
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
- [x] Queue: queue while running (⌘↩ in the composer, `composer.sendAlternate`), edit, reorder, cancel, steer now, resume a held queue; state derivation parity-tested, operations verified live
- [x] Past-prompt completion (Tab) and ⌃R history search, @ file mentions (`projects.searchEntries`), $ skills and / commands from the provider, `!command` shell runs (verified live). History ranking is simpler than the web's fuzzy scorer
- [~] Saved prompts: "Saved N" tab on the composer (`promptStash.subscribe`), restore into the composer, delete, ⌘S saves the typed prompt (verified live). Not yet: stashing attachments and context records, copying to another environment, the web's tasks badge in the same dock
- [x] Model options (select / boolean descriptors: reasoning effort, fast mode, …), schema-checked and verified live

## App

- [~] Settings window (⌘,): General (project grouping and order, working section, notifications, time format, unpin / archive / delete confirmations, new-thread model / permissions / workspace / submodules, usage-limit switches, auto-settle, streaming, background activity with Git fetch and provider health intervals, update checks, text generation model), Appearance (system / light / dark, the web's built-in themes, imported theme files, the environment's `defaultTheme`, chat width), Providers (status, enable/disable, binary path, refresh, model favorites / hidden / custom models, sign-in flows, managed Codex with ChatGPT, accent colors, Add provider with ACP Registry search, local ACP arguments, usage providers, health check interval), Source control (tools, GitHub accounts and token, auto-pull, Git fetch interval, merge method, branch naming, writing style, writer model, review guides), Projects (name, per-project model and workspace), Integrations (agent browser access, open pull requests in the app), Usage, Scheduled tasks, Connections, Storage, Diagnostics (processes, resource peak, traces, OpenTelemetry export), Server — payloads schema-checked (`node harness/check-commands.ts`: settings patches and provider setup inputs), verified live. Keybindings. Client-only settings live in UserDefaults under the web's key names and the views honor them. New threads resolve defaults like `resolveProjectSettings` (`node harness/check-new-thread-defaults.ts`), except a repository's t3.json is not read. Themes: built-ins come from `node harness/gen-themes.ts`; a custom web theme reaches this app by exporting it from the web or desktop app (Appearance → Export theme file) and importing it, since the web keeps themes in browser storage; published environment themes built from canvas + accent seeds are not rendered yet. Not yet: per-project overrides outside Providers, reset buttons, row search, send shortcut / follow-up behavior / diff / composer client settings, fonts, contrast, Electron-only rows (update track, t3 command, quit shortcut, SnapShots, browser defaults), project drag order (Manual keeps the server's order), ACP native sessions, Antigravity installer, model drag order, custom model editor, Storage worktree cleanup rules, Connections scopes and environments
- [x] View → Zoom In (⌘= / ⌘+), Zoom Out (⌘-), Actual Size (⌘0): Chromium's ±0.5 zoom levels (factor 1.2^level, 53%–207%, capped near 200% so the sidebar and lane fit; the sidebar divider rescales with the zoom), persisted. Fonts, radii, the chat lane and the main views' metrics scale and re-lay out crisply (`Zoom` in `Theme.swift`). Settings pages scale their text only, and the terminal and browser panels keep their own size
- [x] ⌘K palette (CommandPalette.tsx): a panel over the window with a blurred snapshot behind it (half the web's 4px blur), the web's Actions / Recent Threads groups, Projects and Threads search with its ranking and `>` actions filter, message matches, nested "New thread in..." (⌘1…⌘9), theme and appearance pages, Backspace back, Esc and outside click close and return focus. N/A: "No project" rows (no scratch projects), copy prompt link, link / show linked pull requests, restart agent session, forward ports, go to file, search project contents, new project, theme editor, Settings search results. Add project opens the folder panel instead of the in-palette browser
- [x] Keybindings: one key-down monitor (`Shortcuts.swift`) resolves every press like the web: the server's rules merged with the defaults (`T3Core/Keybindings.swift`, a port of the shared parser, `when` evaluator, merge and last-rule-wins resolution, checked by `node harness/check-keybindings.ts`), then the handler the on-screen view registered for that window. `when` reads the press's window: `terminalFocus` (a terminal pane is first responder), `editableFocus` (an editable text view), `composerFocus` / `previewFocus` (first responder inside the composer or browser panel), `terminalOpen`, `previewOpen` / `rightPanelOpen` (browser panel shown), `usagePageOpen`, `turnRunning`, `draftThreadRoute`, `isDesktop`; `modelPickerOpen` is always false (the picker is an NSMenu, which takes the keyboard while open). A handler can decline and the key goes on, so ⌘W / ⌘D / ⌘N mean close / split / new terminal in the terminal and close tab / changes / new thread elsewhere, and plain `c` / `t` / `l` only matter on the usage page. Settings → Keybindings edits apply on the next press. Wired: sidebar, back / forward (opened-thread history), terminal toggle / split / split vertical / new / close, browser panel toggle (`preview.toggle`, `rightPanel.toggle`), new tab, close tab, reopen closed tab, `preview.*` (refresh, focus URL, zoom) on hosted and server tabs, thread details, changes, palette, find, new thread (several projects: the palette's "New thread in"), new thread in the current project, model / options / access pickers (clicked open), draft workspace and base-branch pickers (existing threads: the branch popover), stash, prompt history, alternate send (queue), send in background (drafts), send and new thread, steer / edit queued message, previous / next / jump thread, stop, settle and pin (toggles), copy reference (PR URL else thread ID), copy PR number (review view), undo the last settle / snooze / unpin / archive within 5 s, open in the preferred editor, usage page (Settings → Usage) and its 1 / 7 / 30 / 90-day periods, theme picker (the palette's Change theme page), appearance cycle. N/A: `chat.newWithoutProject` (no scratch projects), `composer.host` / `cycleHost` (a thread stays on its environment), `composer.previousWorktree` (drafts cannot reuse another thread's worktree), `composer.increaseEffort` / `decreaseEffort` (unbound by default), `modelPicker.next/previousProvider` and `modelPicker.jump.N` (the native menu handles arrows and type-select), `filePicker.toggle` / `projectSearch.toggle` (no file picker or project search UI yet), `themeEditor.toggle` (no theme editor), `usage.cost` / `tokens` / `limits` (the usage page shows cost and tokens together, no limits), `rightPanel.toggleMaximized`, `script.*.run` (no project scripts). Verified with scripted keys (`T3_INPUT` now takes `cmd+shift+…`, `focus:terminal`, `focus:composer`, `menu:View`): ⌘B, ⇧⌘B, ⌘J, ⌘D split in a focused terminal and changes elsewhere, ⌘N new terminal vs new thread, ⌃R history in the composer, ⌘Z left to the text field while editing, ⇧⌘C, ⌘U, ⇧⌘1, ⇧⌘A opening the access menu. Not yet: thread previous / next wrap around (the web stops at the ends), unpin skips the confirmation setting, no toast after copy
- [x] Notifications (completed, approval needed, input needed, failed, usage limit) with the web coordinator's rules, Dock badge for threads needing attention; click opens the thread. Requires the app bundle (`scripts/bundle.sh`)
- [x] Terminal (⌘J), SwiftTerm (the web uses ghostty-wasm): `term-N` terminals shared with the web, groups of up to four panes side by side (⌘D) or stacked (⇧⌘D), new group (⌘N), close (⌘W, `deleteHistory`, confirmed like the web; closing the last pane hides the drawer), list with running-process dots and labels from `subscribeTerminalMetadata`, shells still running on the server reappear on first open, exited shells close their pane, layout kept per thread while the app runs (the web persists it). Web palette, cursor and selection colours for light and dark, SF Mono 13 (an installed Nerd Font instead, for prompt glyphs), 10,000 lines of scrollback, resizable drawer (min 180, height remembered). Keys: ⌘C / ⌘V (bracketed) / ⌘A, ⌘K clear, ⌘←/→ line start / end, ⌘⌫, ⌥←/→ by word; drawer shortcuts follow the server's keybindings. ⌘-click opens URLs in the thread's browser panel and paths (`:line:col`) in the preferred editor. Verified live: split, list, theme and ANSI colours. Not verified by real key presses: the custom key mappings (⌥←/→ rides on `performKeyEquivalent`)
- [~] Browser panel (⇧⌘J): per-thread tabs from `preview.list` + `subscribePreviewEvents`, reveal on agent opens, `preview.reportStatus` for hosted WKWebView tabs, which also follow `preview.navigate` from agents or other clients. Server tabs stream over `/api/preview-stream/ws` with control: take / release (auto-taken when unclaimed, as on the web), mouse, wheel, keys, ⌘V as text, page dialogs, back / forward / reload / navigate, fill-mode resize, popups select the new tab, page clipboard copies. Localhost forwarding for remote environments (`T3Net/PortForwarder.swift` over `/api/preview-tunnel`, tickets reused for four minutes). Zoom ladder, appearance and viewport presets (local: `pageZoom` / `NSAppearance` / framed view + `preview.resize`; server: `preview.adjust` / `preview.resize`), hard reload, clear cookies / cache. Profiles: Default, Incognito and user profiles, one website data store per profile per environment, reported with `preview.reportProfiles`, removal clears data (`preview.clearProfile` on the server). Screenshots and 30 fps MP4 recordings of hosted tabs saved to `~/Library/Application Support/T3 Code/browser-artifacts` with Reveal / Copy path. Element picking on hosted tabs puts the element's details (`formatElementDetails` lines) and a crop into the composer. Verified live: forwarding (`t3-parity forward-live` and a forwarded page in the app), element pick into the composer, a server tab streaming under this client's control; all new payloads schema-checked. Not verified: pointer / key input reaching the server page (no scripted input), recording output. Not yet: file chooser uploads and downloads from server tabs, annotations (regions, strokes, style edits), React source lookup for picks, profile management beyond add / remove
- [x] Source control panel: live status (`subscribeVcsStatus`), changed files, ahead/behind, open PR and the thread's linked PRs, pull, commit / commit & push / commit, push & PR / push / create PR with streamed progress (commit verified live), switch / create branch, initialize a repo. link / unlink pull requests (verified live), a Pull requests page (host listing via `pullRequests.list` with state filter and search, plus PRs linked to threads), and a review view: description, comments, review threads and commits, checks, the diff (`/api/pull-requests/diff`, sliced), the review guide, comment / review verdicts and merge / ready / draft / close / reopen / delete-branch per the viewer's permissions. Read paths verified live on a real GitHub PR; write paths schema-checked only (they publish to the host). Not yet: inline review comments, reactions, labels, reviewers, stacks
- [x] Usage (Settings → Usage: cost, cache savings, per model, per day) and scheduled tasks (list, enable, run now, delete, create / edit with interval, time-of-day + weekdays, or webhook triggers) — verified live
- iOS / mobile: out of scope. The React Native app stays the mobile client; this port is the macOS client only.

## Desktop shell

What `apps/desktop/src` adds around the web UI on macOS, and its Swift equivalent.

- [x] Window capture (snapShot/): pressing both Shift keys (or both Control / Option / Command) captures the frontmost window with `screencapture -l`, scales it into 2560×1600 and under 10 MB, and attaches it to the composer on screen, or to a new draft in the current project. The attachment carries the `SnapShotSource` (app, window title, bundle id, accessible text read through AX, ≤32,000 chars), which providers add to the prompt. Settings → General → Window capture: enable, modifier, window text, sound, permission status. Off by default, as on desktop. Capture into a draft verified live (`T3_CAPTURE_AFTER`). Not verified: the global shortcut itself; it uses an `NSEvent` global monitor, which needs Accessibility, and a scripted run cannot grant it. Not yet: the flash and fly-in animation (deliberately skipped), key-chord shortcuts, sending a captured image to a live provider
- [~] SSH environments (ssh/, packages/ssh): Add Server sheet → "Connect over SSH" with `~/.ssh/config` hosts. Runs the desktop's own remote scripts (`SshScripts.swift`, generated by `node harness/gen-ssh-scripts.ts` from `tunnel.ts`): launch or reuse a server from the release archive, `ssh -N -L` to a loopback port, `auth pairing create`, then the normal pairing exchange. Keys and agent first; on an auth failure a password prompt (twice at most) feeds ssh through `SSH_ASKPASS`. Tunnels come back at launch on the same port; forgetting the server stops a server the app started. Tunnelled servers do not count as local (`serverIsLocal`). The filled scripts pass `sh -n`. Not run end to end: sshd is off on this Mac. Not yet: unknown host keys fail under `BatchMode=yes` (same as desktop), the dev-checkout runner, the t3 version is typed or taken from a connected server
- [x] Deep links: `t3code://new?prompt=…&repo=owner/name`, `t3code://threads/<environment>/<thread>?prompt=…` and `https://app.t3.codes/new?…` start a draft (in the repository's project when known) or open the thread with the prompt prefilled; hidden characters are stripped, 8,000-character limit. `bundle.sh` registers `t3code`. A cold-launch link waits up to a minute for a server. Verified live with `T3_OPEN_URL`. Not yet: opening http(s) links in the browser panel (desktop can be the default browser)
- [x] `t3 app [path]` control socket (`$TMPDIR/t3code-<uid>/<hash>.sock`, same address and protocol as desktop): finds or adds the project on the local server and opens a draft. Never takes over a live socket, so it coexists with the Electron app. Verified with the real CLI
- [x] Quit confirmation (window/QuitHold.ts): ⌘Q must be held (default), pressed twice, or quits at once; Settings → General → App
- [x] Open at login (`SMAppService`), Settings → General → App. Needs the bundle; not verified from a debug binary
- [x] Dock badge for threads needing attention, notifications (already in App above)
- [x] Window frame restore: SwiftUI restores the window frame and the Dock icon reopens the window
- [~] Menus (window/DesktopApplicationMenu.ts): App (About, Settings, Services, Hide, Quit), Edit, Window, Help come from SwiftUI. File (New Thread, New Thread in Current Project, Add Server…, Close), View (Toggle Sidebar, Thread Details, Terminal, Browser, Show Changes, Back, Forward, Command Palette, Find, Usage, Cycle Appearance, Themes, Zoom In / Out / Actual Size, full screen) and Thread (previous / next, stop, settle, pin, copy reference, open in editor, jump 1–9) show the user's current binding (the effective shortcut outside any focus, as `shortcutLabelForCommand` gives it, so New Thread shows ⇧⌘O like the web's label) and run the same handler a key press does; key presses never fire them, so a `when` clause cannot be bypassed through a menu key equivalent. N/A: Reload, Force Reload, Developer Tools. Not yet: Edit → Paste as Text (the composer already pastes plain text), Check for Updates
- [ ] `t3` CLI shim (app/DesktopCliShim.ts, DesktopCliCommand.ts): writes `<T3 home>/bin/t3` running the bundled server entry and links it into `/opt/homebrew/bin`, `/usr/local/bin` or `~/.local/bin`. Blocked on the bundled server layout from the local server launcher; once that exists, port `renderCliShim` (direct target) and the link/unlink with the `MARKER` ownership check
- [ ] Self-update (updates/, electron-updater): checks a GitHub release feed per channel (stable / nightly), downloads in the background, shows release notes and an update pill, installs on restart; also updates remote servers (`remoteUpdateFlow.ts`). Plan: Sparkle 2 as a SwiftPM dependency with an EdDSA-signed appcast generated in the release workflow, a "Check for Updates…" app-menu item, and the channel in Settings. Needs signing and notarization of the Swift app first
- Permissions (permissions/): Screen Recording and Accessibility status and System Settings links live in Window capture settings. N/A: the desktop's floating "drag the app here" helper window, Full Disk Access probe (Integrations)
- N/A on macOS or not needed natively: WSL (wsl/), Linux/Windows capture backends, Electron protocol and CSP (electron/ElectronProtocol.ts), legacy localStorage migration, renderer telemetry history, window material/theme files (`setWindowMaterial`, `pickThemeFiles`), `getPathForFile`, `pasteAsText`, trackpad scroll-end events, fullscreen/zoom-factor queries
- Desktop bridge (preload.ts) capabilities with a Swift home elsewhere: local environment bootstrap and bearer (`getLocalEnvironment*`) → local server launcher; connection catalog → keychain server list; server exposure / Tailscale serve / advertised endpoints (backend/DesktopServerExposure.ts) → not yet, belongs with the launcher; browser panel (`preview.*`: tabs, zoom, cookies import, port forwarding, element picking, recording) → see Terminal / Browser panel above; provider auth callbacks (Codex ChatGPT handoff, `receiveProviderAuthCallback`) → not yet; `openExternal` / `pickFolder` / `showContextMenu` / system locale → AppKit directly

## Performance and energy (vs Electron, same data)

Bench of 2026-12-06 (Swift re-run with the two-tier sidebar): both clients on one seeded server (81 threads, a 409-row thread), 1400×900, client processes only; Electron built from this repo. CPU is % of one core; Electron is the median of 3–5 runs, Swift the latest run (repeat runs agree within ~0.5 points). Method and scripts: `/tmp/bench` notes in the PR.

| Scenario                 | Electron       | Swift         |
| ------------------------ | -------------- | ------------- |
| Idle, visible            | 2.2% · 892 MB  | 0.14% · 68 MB |
| Idle, minimized          | 0.17%          | 0.15%         |
| Streaming, visible       | 9.2% · 1020 MB | 3.7% · 120 MB |
| Streaming, minimized     | 5.8%           | 0.4%          |
| Continuous scroll        | 56% (GPU 37%)  | 14% (GPU 4%)  |
| Thread switch every 2 s  | 9.7%           | 6.9%          |
| Sidebar/zoom/resize loop | 10.7%          | 7.1%          |
| Typing                   | 8.7%           | 6.8%          |
| Cold start               | 1.5 s          | 1.0 s         |
| Peak footprint           | 1.3 GB         | 330 MB        |

Panels snap by default, as on the web (`panelAnimationDurationMs` 0); a 200 ms sidebar slide costs about 3× the CPU of a snap, because every frame lays out the whole pane. WindowServer load swings 8–26% with whatever else is on screen, so it is left out.

The two-tier sidebar costs about a point on interaction, all in the native list's selection and row updates: thread switching 4.8% → 6.9% when every switch crosses projects (tier 2 reloads its rows), 5.5% → 6.5% within one project; the sidebar loop 6.1% → 7.1% (⌘B now cycles three states). Idle and cold start are unchanged.

A locked or sleeping screen counts as hidden (no occlusion event arrives): streaming then costs 0.5% instead of 3.7%.
