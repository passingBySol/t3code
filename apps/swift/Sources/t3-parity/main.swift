import Foundation
import T3Core
import T3Net

// Folds each fixtures/cases/*.json stream with the Swift reducers and compares
// the canonical result with the TS reducers' *.expected output.
//
//   t3-parity [cases-dir]           check parity
//   t3-parity bench [cases-dir] N   time N folds of every case

func queueJSON(_ projection: JSON?) -> JSON {
  guard let projection else { return .null }
  let queue = QueueState.derive(projection)
  return [
    "activeRunId": queue.activeRunId.map(JSON.string) ?? .null,
    "queued": .array(queue.queued.map {
      ["runId": .string($0.runId), "messageId": .string($0.messageId), "text": .string($0.text)]
    }),
    "isHeld": .bool(queue.isHeld), "canReorder": .bool(queue.canReorder),
    "canPromoteToSteer": .bool(queue.canPromoteToSteer),
  ]
}

func canonicalThread(_ state: ThreadState, queue: Bool = true) -> String {
  var fields: [String: JSON] = [
    "projection": state.projection ?? .null,
    "status": .string(state.status.rawValue),
    "lastSequence": .number(state.lastSequence),
    "history": .object([
      "historyCursor": state.history.historyCursor.map(JSON.string) ?? .null,
      "hasMoreHistory": .bool(state.history.hasMoreHistory),
      "latestLocalTurnOrdinal": state.history.latestLocalTurnOrdinal.map(JSON.number) ?? .null,
    ]),
  ]
  if queue { fields["queue"] = queueJSON(state.projection) }
  return JSON.object(fields).serialized(sortedKeys: true)
}

/// Same instant as harness/reference.ts SIDEBAR_NOW.
let sidebarNow = Date(timeIntervalSince1970: 1_796_385_600)

func canonicalShell(_ state: ShellState) -> String {
  let ids = { (threads: [SidebarThread]) in JSON.array(threads.map { $0.json["id"] ?? .null }) }
  let shelves = state.snapshot.map { Sidebar.shelves($0, now: sidebarNow) } ?? []
  let workingShelves = state.snapshot.map { Sidebar.shelves($0, now: sidebarNow, workingShelf: true) } ?? []
  let encode = { (list: [ProjectShelves]) in
    JSON.array(list.map {
      [
        "projectId": .string($0.projectId), "pinned": ids($0.pinned), "active": ids($0.active),
        "working": ids($0.working), "snoozed": ids($0.snoozed), "settled": ids($0.settled),
      ]
    })
  }
  return JSON.object([
    "snapshot": state.snapshot ?? .null,
    "status": .string(state.status.rawValue),
    "statuses": .object(Dictionary(
      (state.snapshot?["threads"]?.array ?? []).map {
        ($0.id ?? "", JSON.object(["status": .string(Sidebar.status($0)), "unread": .bool(Sidebar.isUnread($0))]))
      }, uniquingKeysWith: { _, last in last })),
    "shelves": encode(shelves),
    "workingShelves": encode(workingShelves),
  ]).serialized(sortedKeys: true)
}

func fold(_ testCase: JSON) -> String {
  let items = testCase["items"]?.array ?? []
  if testCase["kind"]?.string == "shell" {
    var state = ShellState()
    state.apply(items: items)
    return canonicalShell(state)
  }
  var state = ThreadState()
  for item in items {
    if item["kind"]?.string == "history-page", let page = item["page"] {
      state.applyHistoryPage(page)
    } else {
      state.apply(items: [item])
    }
  }
  return canonicalThread(state, queue: testCase["kind"]?.string != "history")
}

/// First JSON path where two documents differ, for a readable failure.
func firstDifference(_ left: JSON, _ right: JSON, path: String = "$") -> String? {
  switch (left, right) {
  case (.object(let a), .object(let b)):
    for key in Set(a.keys).union(b.keys).sorted() {
      guard let x = a[key] else { return "\(path).\(key): extra in Swift" }
      guard let y = b[key] else { return "\(path).\(key): missing in Swift" }
      if let found = firstDifference(x, y, path: "\(path).\(key)") { return found }
    }
    return nil
  case (.array(let a), .array(let b)):
    if a.count != b.count { return "\(path): length \(b.count) in Swift, \(a.count) in TS" }
    for index in a.indices {
      if let found = firstDifference(a[index], b[index], path: "\(path)[\(index)]") { return found }
    }
    return nil
  default:
    return left == right
      ? nil
      : "\(path): TS \(left.serialized().prefix(80)) vs Swift \(right.serialized().prefix(80))"
  }
}

let arguments = Array(CommandLine.arguments.dropFirst())

// `t3-parity terminal [dir]` checks the terminalOutput.ts port.
if arguments.first == "terminal" {
  let dir = URL(fileURLWithPath: arguments.dropFirst().first ?? "fixtures/terminal", isDirectory: true)
  let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }.sorted()
  var failed = 0
  for name in names {
    let testCase = try JSON.parse(Data(contentsOf: dir.appendingPathComponent(name)))
    let expected = try JSON.parse(
      Data(contentsOf: dir.appendingPathComponent(name.replacingOccurrences(of: ".json", with: ".expected"))))
    var state = TerminalOutputState.empty
    let maxChars = Int(testCase["maxChars"]?.number ?? 65536)
    for chunk in testCase["chunks"]?.array ?? [] {
      let units = (chunk.array ?? []).compactMap { $0.number.map { UInt16($0) } }
      state = TerminalOutput.append(state, units: units, maxChars: maxChars)
    }
    let (row, col, pen, saved) = state.debugCursor
    let actual: JSON = [
      "text": .array(state.text.map { .number(Double($0)) }), "truncated": .bool(state.truncated),
      "pending": .array(state.pending.map { .number(Double($0)) }),
      "row": .number(Double(row)), "col": .number(Double(col)), "pen": .string(pen),
      "saved": saved.map { ["row": .number(Double($0.row)), "col": .number(Double($0.col))] } ?? .null,
    ]
    if actual != expected {
      failed += 1
      if failed <= 5 { print("FAIL \(name): \(firstDifference(expected, actual) ?? "?")") }
    }
  }
  print("\(names.count - failed)/\(names.count) terminal cases match terminalOutput.ts")
  exit(failed == 0 ? 0 : 1)
}

// `t3-parity order [dir]` checks the order-key port.
if arguments.first == "order" {
  let dir = URL(fileURLWithPath: arguments.dropFirst().first ?? "fixtures/order", isDirectory: true)
  let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }.sorted()
  var failed = 0
  for name in names {
    let input = try JSON.parse(Data(contentsOf: dir.appendingPathComponent(name)))
    let expected = try JSON.parse(
      Data(contentsOf: dir.appendingPathComponent(name.replacingOccurrences(of: ".json", with: ".expected"))))
    if expected["error"] != nil { continue }
    let plan = ThreadOrder.plan(
      orderedIds: (input["orderedIds"]?.array ?? []).compactMap(\.string),
      keysById: (input["keysById"]?.array ?? []).map { ($0.array?[0].string ?? "", $0.array?[1].string) },
      movedId: input["movedId"]?.string ?? "")
    let actual = JSON.array(plan.map { ["id": .string($0.id), "orderKey": .string($0.orderKey)] })
    if actual != expected {
      failed += 1
      if failed <= 3 { print("FAIL \(name): expected \(expected.serialized()) got \(actual.serialized())") }
    }
  }
  print("\(names.count - failed)/\(names.count) order cases match threadSort.ts")
  exit(failed == 0 ? 0 : 1)
}

// `t3-parity grouping [dir]` checks ProjectGrouping against buildProjectGroups.
if arguments.first == "grouping" {
  let dir = URL(fileURLWithPath: arguments.dropFirst().first ?? "fixtures/grouping", isDirectory: true)
  let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }.sorted()
  var failed = 0
  for name in names {
    let input = try JSON.parse(Data(contentsOf: dir.appendingPathComponent(name)))
    let projects = (input["projects"]?.array ?? []).map { (environment: $0["environmentId"]?.string ?? "", project: $0) }
    let groups = ProjectGrouping.groups(
      projects, mode: input["mode"]?.string ?? "", preferredEnvironment: input["preferredEnvironmentId"]?.string)
    let actual = JSON.array(groups.map { group in
      [
        "key": .string(group.key), "label": .string(group.label),
        "representative": .string("\(group.representative.environment)/\(group.representative.projectId)"),
        "members": .array(group.members.map { .string("\($0.environment)/\($0.projectId)") }),
      ]
    })
    if let expected = input["expected"], let difference = firstDifference(expected, actual) {
      failed += 1
      if failed <= 3 { print("FAIL \(name): \(difference)") }
    }
  }
  print("\(names.count - failed)/\(names.count) grouping cases match projectGrouping.ts")
  exit(failed == 0 ? 0 : 1)
}

// `t3-parity dpop [n]` prints DPoP proofs for harness/check-dpop.ts to verify
// with packages/shared/src/dpop.ts, the server's verifier.
if arguments.first == "dpop" {
  let urls = [
    "http://127.0.0.1:14449/oauth/token", "https://Env.Example.com:443/api/auth/session?x=1#frag",
    "wss://env.example.com/ws?orchestrationProtocol=2", "http://localhost:80", "https://relay.t3.codes/v1/environments/e%201/connect",
  ]
  let now = Date()
  let cases = (0..<(Int(arguments.dropFirst().first ?? "") ?? 200)).map { index -> JSON in
    let key = DPoPKey()
    let url = urls[index % urls.count]
    let token: String? = index % 3 == 0 ? nil : "token-\(index)"
    return [
      "proof": .string(key.proof(method: index % 2 == 0 ? "post" : "GET", url: URL(string: url)!, accessToken: token, now: now)),
      "method": index % 2 == 0 ? "POST" : "GET", "url": .string(url), "accessToken": token.map(JSON.string) ?? .null,
      "thumbprint": .string(key.thumbprint), "now": .number(now.timeIntervalSince1970.rounded(.down)),
    ]
  }
  print(JSON.array(cases).serialized())
  exit(0)
}

// `t3-parity dpop-live <server> <pairing credential>` pairs through a hosted
// link, exchanges for a proof-bound token, and uses it over HTTP and the WebSocket.
if arguments.first == "dpop-live", arguments.count == 3 {
  let key = DPoPKey()
  var failed = false
  func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "ok  " : "FAIL") \(name) \(detail)")
    failed = failed || !ok
  }
  let hosted = "https://app.t3.codes/pair?host=\(arguments[1])&label=dev#token=\(arguments[2])"
  guard let (server, credential) = Auth.parsePairingURL(hosted) else { fatalError("unparsed \(hosted)") }
  check("hosted pairing link names the environment", server.httpBase.absoluteString == arguments[1], server.httpBase.absoluteString)
  let token = try await Auth.exchange(server: server, credential: credential, dpop: key)
  check("exchange returns a DPoP token", token.hasPrefix("DPoP "))
  let session = try await RpcConnection(server: server, bearer: token, dpop: key).get("/api/auth/session")
  check("GET /api/auth/session with proof", session["authenticated"]?.bool == true, session["sessionMethod"]?.string ?? "")
  // The session endpoint answers rejected credentials with `authenticated: false`.
  let otherKey = try await RpcConnection(server: server, bearer: token, dpop: DPoPKey()).get("/api/auth/session")
  check("proof from another key is rejected", otherKey["authenticated"]?.bool == false)
  let noProof = try await RpcConnection(server: server, bearer: String(token.dropFirst(5))).get("/api/auth/session")
  check("token without proof is rejected", noProof["authenticated"]?.bool == false)
  let connection = RpcConnection(server: server, bearer: token, dpop: key)
  connection.start()
  let config = try await connection.call("server.getConfig", payload: [:])
  check("WebSocket upgrade with proof, server.getConfig", config["environment"] != nil)
  connection.close()
  exit(failed ? 1 : 0)
}

// `t3-parity relay-live <relay> <clerk token> <environment>` runs the T3 Connect
// client against harness/check-relay.ts: list, status, connect, use, renew.
if arguments.first == "relay-live", arguments.count == 4 {
  var failed = false
  func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "ok  " : "FAIL") \(name) \(detail)")
    failed = failed || !ok
  }
  let relayURL = URL(string: arguments[1])!
  let clerkToken = arguments[2]
  let environmentId = arguments[3]
  let relay = Relay(url: relayURL, key: DPoPKey(), clerkToken: { clerkToken })
  func stats() async throws -> JSON {
    let (data, _) = try await URLSession.shared.data(from: relayURL.appendingPathComponent("control/stats"))
    return try JSON.parse(data)
  }
  let listed = try await relay.environments()
  check("lists the account's environments", listed.map(\.environmentId) == [environmentId], listed.map(\.label).joined())
  let availability = try await relay.status(environmentId: environmentId)
  check("status reports online", availability == .online)
  let grant = try await relay.connect(environmentId: environmentId)
  check("connect grants a DPoP environment token", grant.bearer.hasPrefix("DPoP "))
  let lifetime = grant.expiresAt.timeIntervalSinceNow
  check("environment token lasts about an hour", lifetime > 3000 && lifetime <= 3600, "\(Int(lifetime)) s")
  check("one relay token covers status and connect", try await stats()["mints"]?.int == 1)
  let connection = RpcConnection(server: grant.server, bearer: grant.bearer, dpop: relay.key)
  connection.start()
  let config = try await connection.call("server.getConfig", payload: [:])
  check("WebSocket through the grant, server.getConfig", config["environment"]?["environmentId"]?.string == environmentId)
  let session = try await connection.get("/api/auth/session")
  check("HTTP with the grant", session["authenticated"]?.bool == true)
  let renewed = try await relay.connect(environmentId: environmentId)
  check("renewal issues a new token", renewed.bearer != grant.bearer)
  connection.updateCredential(renewed.bearer)
  let afterRenewal = try await connection.get("/api/auth/session")
  check("HTTP after updateCredential", afterRenewal["authenticated"]?.bool == true)
  let stillLive = try await connection.call("server.getConfig", payload: [:])
  check("the open socket survives renewal", stillLive["environment"] != nil)
  connection.close()
  var reject = URLRequest(url: relayURL.appendingPathComponent("control/reject-next"))
  reject.httpMethod = "POST"
  _ = try await URLSession.shared.data(for: reject)
  let retried = try await relay.status(environmentId: environmentId)
  let counts = try await stats()
  check(
    "a rejected relay token is replaced once", retried == .online && counts["rejected"]?.int == 1 && counts["mints"]?.int == 2,
    counts.serialized())
  do {
    _ = try await relay.connect(environmentId: "00000000-0000-4000-8000-000000000000")
    check("unknown environment fails", false)
  } catch {
    check("unknown environment fails", true, "\(error)".prefix(60).description)
  }
  exit(failed ? 1 : 0)
}

// `t3-parity forward-live <server> <bearer> <port>` forwards the environment's
// `localhost:<port>` through `/api/preview-tunnel` and fetches through it.
if arguments.first == "forward-live", arguments.count == 4 {
  let connection = RpcConnection(server: ServerAddress(httpBase: URL(string: arguments[1])!), bearer: arguments[2])
  let remotePort = Int(arguments[3])!
  let forward = try await PortForwarder.start(remotePort: remotePort) {
    let ticket = try await connection.post("/api/auth/websocket-ticket", body: [:])["ticket"]?.string ?? ""
    var components = URLComponents(url: connection.server.httpBase, resolvingAgainstBaseURL: false)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    components.path = "/api/preview-tunnel"
    components.queryItems = [URLQueryItem(name: "port", value: String(remotePort)), URLQueryItem(name: "wsTicket", value: ticket)]
    return components.url!
  }
  print("forwarding remote \(remotePort) on local \(forward.localPort)")
  let direct = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(remotePort)/.well-known/t3/environment")!).0
  var bodies: [Data] = []
  // Several requests at once: each gets its own tunnel socket.
  try await withThrowingTaskGroup(of: Data.self) { group in
    for _ in 0..<4 {
      group.addTask {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        return try await URLSession(configuration: config)
          .data(from: URL(string: "http://localhost:\(forward.localPort)/.well-known/t3/environment")!).0
      }
    }
    for try await body in group { bodies.append(body) }
  }
  let ok = bodies.count == 4 && bodies.allSatisfy { $0 == direct } && forward.localPort != remotePort
  print("\(ok ? "ok  " : "FAIL") 4 concurrent fetches through the tunnel match the direct response (\(direct.count) bytes)")
  print("Loopback.rewrite: \(Loopback.rewrite("http://0.0.0.0:\(remotePort)/a?b=1", localPort: forward.localPort))")
  forward.stop()
  exit(ok ? 0 : 1)
}

// `T3_PAIRING_URL=x t3-parity clerk-probe` checks the Native API sign-in start
// against the live T3 Clerk instance, up to the provider page (no account needed).
// The variable keeps the probe's throwaway client out of the keychain.
if arguments.first == "clerk-probe" {
  let clerk = Clerk()
  print("frontend API \(clerk.frontendAPI.absoluteString)")
  let (signInId, url) = try await clerk.startOAuth(strategy: "oauth_github")
  print("sign-in \(signInId.prefix(4))… opens \(url.host() ?? "?")\(url.path())")
  print("native client issued: \(clerk.hasClient)")
  print("signed-in user: \(String(describing: try await clerk.currentUser()))")
  exit(url.host() == "github.com" && clerk.hasClient ? 0 : 1)
}

// `t3-parity pr-payloads` prints every pull request input, for schema checks.
if arguments.first == "pr-payloads" {
  print(JSON.array(PullRequestRef.catalog.map { ["method": .string($0.method), "payload": $0.payload] }).serialized())
  exit(0)
}

// `t3-parity preview-payloads` prints every preview RPC input, for schema checks.
if arguments.first == "preview-payloads" {
  print(JSON.array(Preview.catalog.map { ["method": .string($0.method), "payload": $0.payload] }).serialized())
  exit(0)
}

// `t3-parity provider-payloads` prints every provider setup RPC input, for schema checks.
if arguments.first == "provider-payloads" {
  print(JSON.array(ProviderSetupPayload.catalog.map { ["method": .string($0.method), "payload": $0.payload] }).serialized())
  exit(0)
}

// `t3-parity settings-patches` prints every Settings `server.updateSettings` payload.
if arguments.first == "settings-patches" {
  print(JSON.array(SettingsPatch.catalog).serialized())
  exit(0)
}

// `t3-parity new-thread-defaults <cases.json>` resolves each case, for
// harness/check-new-thread-defaults.ts.
if arguments.first == "new-thread-defaults", arguments.count == 2 {
  let cases = try JSON.parse(Data(contentsOf: URL(fileURLWithPath: arguments[1]))).array ?? []
  let results = cases.map { input -> JSON in
    let resolved = NewThreadDefaults.resolve(
      settings: input["settings"] ?? .null, projectId: "project-1",
      project: input["project"].flatMap { $0.isNull ? nil : $0 },
      projectHasThreads: input["projectHasThreads"]?.bool ?? false, newProjectsRoot: input["newProjectsRoot"]?.string)
    return [
      "modelSelection": resolved.modelSelection ?? .null, "runtimeMode": .string(resolved.runtimeMode),
      "envMode": .string(resolved.envMode),
    ]
  }
  print(JSON.array(results).serialized())
  exit(0)
}

// `t3-parity keybindings <file>`: resolves `harness/check-keybindings.ts` cases.
if arguments.first == "keybindings", arguments.count == 2 {
  func shortcutJSON(_ shortcut: KeyShortcut) -> JSON {
    [
      "key": .string(shortcut.key), "metaKey": .bool(shortcut.meta), "ctrlKey": .bool(shortcut.ctrl),
      "shiftKey": .bool(shortcut.shift), "altKey": .bool(shortcut.alt), "modKey": .bool(shortcut.mod),
    ]
  }
  func whenJSON(_ node: WhenNode) -> JSON {
    switch node {
    case .identifier(let name): return ["type": "identifier", "name": .string(name)]
    case .not(let inner): return ["type": "not", "node": whenJSON(inner)]
    case .and(let left, let right): return ["type": "and", "left": whenJSON(left), "right": whenJSON(right)]
    case .or(let left, let right): return ["type": "or", "left": whenJSON(left), "right": whenJSON(right)]
    }
  }
  let defaults = Keybindings.defaults.map { rule -> JSON in
    var fields: [String: JSON] = ["command": .string(rule.command), "shortcut": shortcutJSON(rule.shortcut)]
    if let when = rule.when { fields["whenAst"] = whenJSON(when) }
    return .object(fields)
  }
  let cases = try JSON.parse(Data(contentsOf: URL(fileURLWithPath: arguments[1]))).array ?? []
  let results = cases.map { input -> JSON in
    let custom = (input["custom"]?.array ?? []).map {
      (key: $0["key"]?.string ?? "", command: $0["command"]?.string ?? "", when: $0["when"]?.string)
    }
    let rules = Keybindings.merge(Keybindings.compile(custom))
    let flags = input["context"]?.object ?? [:]
    let context: Keybindings.Context = { flags[$0]?.bool == true }
    let event = input["event"] ?? .null
    let press = KeyStroke(
      key: event["key"]?.string ?? "", code: event["code"]?.string ?? "", meta: event["metaKey"]?.bool == true,
      ctrl: event["ctrlKey"]?.bool == true, shift: event["shiftKey"]?.bool == true, alt: event["altKey"]?.bool == true)
    let effective = Keybindings.shortcut(for: input["labelled"]?.string ?? "", in: rules, context: context)
    return [
      "command": Keybindings.resolve(press, in: rules, context: context).map(JSON.string) ?? .null,
      "effective": effective.map(shortcutJSON) ?? .null, "rules": .number(Double(rules.count)),
    ]
  }
  print(JSON.object(["defaults": .array(defaults), "cases": .array(results)]).serialized())
  exit(0)
}

// `t3-parity chat-canvas <cases.json>` lays out each case, for harness/check-chat-canvas.ts.
if arguments.first == "chat-canvas", arguments.count == 2 {
  let cases = try JSON.parse(Data(contentsOf: URL(fileURLWithPath: arguments[1]))).array ?? []
  let results = cases.map { input -> JSON in
    let number = { (key: String) in input[key]?.number ?? 0 }
    let card = ChatCanvasLayout.detailsCard(
      containerWidth: number("width"), containerHeight: number("height"), padding: number("padding"),
      minChatWidth: number("minChatWidth"))
    let chat = ChatCanvasLayout.chat(
      containerWidth: number("width"), padding: number("padding"), maxChatWidth: number("maxChatWidth"),
      detailsCard: input["detailsOpen"]?.bool == true
        ? card.map { .init(left: $0.x, right: $0.x + $0.width, bottom: $0.y + $0.height) } : nil)
    return [
      "card": card.map { ["x": .number($0.x), "width": .number($0.width), "y": .number($0.y), "height": .number($0.height)] }
        ?? .null,
      "chat": [
        "left": .number(chat.left), "width": .number(chat.width), "insetStart": .number(chat.insetStart),
        "insetEnd": .number(chat.insetEnd),
      ],
    ]
  }
  print(JSON.array(results).serialized())
  exit(0)
}

// `t3-parity commands` prints every sidebar action command, for schema checks.
if arguments.first == "commands" {
  let actions: [ThreadAction] = [
    .pin, .unpin, .settle, .unsettle, .unsnooze, .archive, .unarchive, .delete, .visit, .markUnread,
    .snooze(until: Date(timeIntervalSince1970: 1_800_000_000)), .rename("New title"), .regenerateTitle,
    .reorderPinned(orderKey: "mn"), .reorderActive(orderKey: "b"),
  ]
  let commands = actions.map { action -> JSON in
    var command = action.command(threadId: "thread-1")
    command["commandId"] = "command-1"
    return .object(command)
  }
  let threadCommands = ThreadCommands.catalog.map { command -> JSON in
    var command = command
    command["commandId"] = "command-1"
    return .object(command)
  }
  print(JSON.array(commands + threadCommands).serialized())
  exit(0)
}
let bench = arguments.first == "bench"
let rest = bench ? Array(arguments.dropFirst()) : arguments
let directory = URL(
  fileURLWithPath: rest.first ?? "fixtures/cases", isDirectory: true)
let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  .filter { $0.hasSuffix(".json") }.sorted()

if bench {
  let rounds = Int(rest.dropFirst().first ?? "5") ?? 5
  let raw = try files.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
  var events = 0
  let start = ContinuousClock.now
  for _ in 0..<rounds {
    for data in raw {
      let testCase = try JSON.parse(data)
      events += testCase["items"]?.array?.count ?? 0
      _ = fold(testCase)
    }
  }
  let elapsed = ContinuousClock.now - start
  let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
  print(
    String(
      format: "swift: %d stream items in %.3fs (%.0f items/s), parse+fold", events, seconds,
      Double(events) / seconds))
  exit(0)
}

/// Streaming markdown: resuming from checkpoints must equal a full parse.
func checkIncrementalMarkdown(_ directory: URL) throws -> (checked: Int, failed: Int) {
  let threads = directory.deletingLastPathComponent().appendingPathComponent("threads")
  var checked = 0, failed = 0
  func check(_ text: String, step: Int) {
    let utf8 = Array(text.utf8)
    var checkpoint: MarkdownBlock.Checkpoint?
    var end = 0
    while end < utf8.count {
      end = min(utf8.count, end + step)
      guard let prefix = String(bytes: utf8[..<end], encoding: .utf8) else { continue }
      let resumed = MarkdownBlock.parse(prefix, resume: checkpoint)
      checkpoint = resumed.checkpoint
      checked += 1
      if resumed.blocks != MarkdownBlock.parse(prefix) { failed += 1 }
    }
  }
  for file in try FileManager.default.contentsOfDirectory(atPath: threads.path) {
    let snapshot = try JSON.parse(Data(contentsOf: threads.appendingPathComponent(file)))
    for item in snapshot["projection"]?["turnItems"]?.array ?? [] {
      guard item["type"]?.string == "assistant_message", let text = item["text"]?.string else { continue }
      check(text, step: 1 + text.utf8.count / 37)
    }
  }
  // Recorded replies rarely hold tables or nested fences; stream this one a byte at a time.
  check(gfmSample, step: 1)
  return (checked, failed)
}

let gfmSample = """
  Intro with ~~strike~~.
  Title
  ===

  | Name | Count |
  | :--- | ----: |
  | a \\| b | `1` |
  | c |

  - [x] done
  - [ ] todo
    lazy line
  > quote one
  > quote two
  ---
  ````md
  ```swift
  let x = 1
  ```
  ````
  # Heading ##
  """

/// The GFM block shapes the web renders, from one parse of `gfmSample`.
func checkGFMBlocks() -> Bool {
  let expected: [MarkdownBlock] = [
    .heading(level: 1, text: "Intro with ~~strike~~.\nTitle"),
    .table(.init(alignments: [.leading, .trailing], header: ["Name", "Count"], rows: [["a | b", "`1`"], ["c", ""]])),
    .listItem(marker: "[x]", indent: 0, text: "done"),
    .listItem(marker: "[ ]", indent: 0, text: "todo\nlazy line"),
    .quote("quote one\nquote two"),
    .rule,
    .code(language: "md", text: "```swift\nlet x = 1\n```"),
    .heading(level: 1, text: "Heading"),
  ]
  let actual = MarkdownBlock.parse(gfmSample)
  if actual != expected { print("GFM blocks: FAIL\n\(actual)") }
  return actual == expected
}

// JSON.stringify output with lone surrogates must still parse (binary command output).
let surrogates = try JSON.parse(#"{"lone":"x\ud83dy","pair":"\ud83d\ude00","escaped":"\\ud83d"}"#)
let surrogatesOK =
  surrogates["lone"]?.string == "x\u{FFFD}y" && surrogates["pair"]?.string == "😀"
  && surrogates["escaped"]?.string == "\\ud83d"
print(surrogatesOK ? "lone-surrogate JSON repair: ok" : "lone-surrogate JSON repair: FAIL \(surrogates.serialized())")

let markdown = try checkIncrementalMarkdown(directory)
print("\(markdown.checked - markdown.failed)/\(markdown.checked) streamed markdown prefixes match a full parse")

let gfmOK = checkGFMBlocks()
print(gfmOK ? "GFM blocks: ok" : "GFM blocks: FAIL")

var failures = markdown.failed + (surrogatesOK ? 0 : 1) + (gfmOK ? 0 : 1)
for file in files {
  let testCase = try JSON.parse(Data(contentsOf: directory.appendingPathComponent(file)))
  let expectedURL = directory.appendingPathComponent(
    file.replacingOccurrences(of: ".json", with: ".expected"))
  let expected = try String(contentsOf: expectedURL, encoding: .utf8)
  let actual = fold(testCase)
  if actual == expected { continue }
  failures += 1
  let difference =
    firstDifference(try JSON.parse(expected), try JSON.parse(actual))
    ?? "serialization differs (number or string formatting)"
  print("FAIL \(file) [\(testCase["kind"]?.string ?? "?")] \(difference)")
}
print("\(files.count - failures)/\(files.count) cases match the TS reducers")
exit(failures == 0 ? 0 : 1)
