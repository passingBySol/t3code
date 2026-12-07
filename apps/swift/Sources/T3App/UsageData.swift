import Foundation
import SwiftUI
import T3Core

// Ports of packages/shared/src/usageMerge.ts, usageFormat.ts and usageLimits.ts,
// plus the provider presentation from apps/web/src/components/usage/usageProviders.ts.

enum UsageProvider {
  static let order = ["codex", "claude", "grok", "cursor", "opencode", "antigravity", "pi"]

  static func label(_ provider: String) -> String {
    [
      "codex": "Codex", "claude": "Claude Code", "grok": "Grok Build", "cursor": "Cursor", "opencode": "OpenCode",
      "antigravity": "Antigravity", "pi": "Pi",
    ][provider] ?? provider
  }

  static func driver(_ provider: String) -> String { provider == "claude" ? "claudeAgent" : provider }

  static func color(_ provider: String) -> Color {
    switch provider {
    case "codex": Theme.foreground
    case "claude": Color(hex: 0xD97757)
    case "grok": Theme.foreground.opacity(0.72)
    case "cursor": Color(hex: 0x8B8B8B)
    case "opencode": Color(hex: 0x5B9BBD)
    case "antigravity": Color(hex: 0x8C7BD1)
    case "pi": Color(hex: 0x4D9F8A)
    default: Theme.foreground
    }
  }

  static func color(driver: String) -> Color { color(driver == "claudeAgent" ? "claude" : driver) }
}

enum UsageFormat {
  private static let currency: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.numberStyle = .currency
    formatter.currencyCode = "USD"
    formatter.minimumFractionDigits = 2
    formatter.maximumFractionDigits = 2
    return formatter
  }()
  private static let integer: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.numberStyle = .decimal
    formatter.maximumFractionDigits = 0
    return formatter
  }()

  static func usd(_ value: Double) -> String { currency.string(from: NSNumber(value: value)) ?? "$0.00" }
  static func count(_ value: Double) -> String { integer.string(from: NSNumber(value: value.rounded())) ?? "0" }

  static func tokens(_ value: Double) -> String {
    let magnitude = abs(value)
    for (limit, suffix) in [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")] where magnitude >= limit {
      return trim(value / limit) + suffix
    }
    return count(value)
  }

  private static func trim(_ value: Double) -> String {
    let magnitude = abs(value)
    let digits = magnitude >= 100 ? 0 : magnitude >= 10 ? 1 : 2
    var text = String(format: "%.\(digits)f", value)
    if text.contains(".") {
      while text.hasSuffix("0") { text.removeLast() }
      if text.hasSuffix(".") { text.removeLast() }
    }
    return text
  }

  static func percent(_ share: Double, digits: Int = 1) -> String {
    let percent = share * 100
    let smallest = pow(10, -Double(digits))
    if percent > 0 && percent < smallest { return "<" + String(format: "%.\(digits)f", smallest) + "%" }
    return String(format: "%.\(digits)f", percent) + "%"
  }

  static func duration(_ seconds: TimeInterval) -> String {
    let minutes = Int(max(0, seconds) / 60)
    let days = minutes / 1440
    let hours = minutes % 1440 / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes % 60)m" }
    return "\(minutes % 60)m"
  }

  static func dayShort(_ day: String) -> String {
    guard let date = UsageWindow.dayFormatter.date(from: day) else { return day }
    return date.formatted(.dateTime.month(.abbreviated).day())
  }

  static func date(_ iso: String?) -> Date? {
    guard let iso else { return nil }
    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso))
      ?? (try? Date.ISO8601FormatStyle().parse(iso))
  }
}

/// `makeWindow`: calendar days in the viewer's zone, or the rolling past 24 hours by hour.
struct UsageWindow: Equatable {
  let sinceDay: String
  let untilDay: String
  let timeZone: String
  /// Set for the hourly window.
  let since: Date?
  let until: Date?

  /// A wire format: fixed digits and calendar whatever the user's locale.
  static let dayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()

  init(days: Int, now: Date = Date()) {
    let format = Self.dayFormatter
    timeZone = TimeZone.current.identifier
    untilDay = format.string(from: now)
    if days == 1 {
      let until = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60)
      let since = until.addingTimeInterval(-86_400)
      self.since = since
      self.until = until
      sinceDay = format.string(from: since)
    } else {
      since = nil
      until = nil
      // Calendar arithmetic, not fixed seconds, so a DST change lands on the right day.
      let start = Calendar.current.date(byAdding: .day, value: -(days - 1), to: now) ?? now
      sinceDay = format.string(from: start)
    }
  }

  var hourly: Bool { since != nil }

  var payload: JSON {
    var fields: [String: JSON] = [
      "sinceDay": .string(sinceDay), "untilDay": .string(untilDay), "timeZone": .string(timeZone),
      "resolution": .string(hourly ? "hour" : "day"),
    ]
    if let since, let until {
      fields["sinceTime"] = .string(since.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true)))
      fields["untilTime"] = .string(until.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true)))
    }
    return .object(fields)
  }

  /// Every period in the window, so the chart draws empty days as zero.
  var periods: [Date] {
    if let since, let until {
      return stride(from: since.timeIntervalSince1970, to: until.timeIntervalSince1970, by: 3600)
        .map { Date(timeIntervalSince1970: $0) }
    }
    guard var day = Self.dayFormatter.date(from: sinceDay), let last = Self.dayFormatter.date(from: untilDay) else { return [] }
    var days: [Date] = []
    while day <= last {
      days.append(day)
      day = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? last.addingTimeInterval(1)
    }
    return days
  }
}

struct UsageSplit: Equatable {
  var cost = 0.0
  var tokens = 0.0
}

struct UsageProviderTotals: Equatable, Identifiable {
  let id: String
  var cost = 0.0
  var tokens = 0.0
  var sessions = 0.0
  var costShare = 0.0
  var tokenShare = 0.0
}

struct UsageModelTotals: Equatable, Identifiable {
  let model: String
  let provider: String
  var cost = 0.0
  var tokens = 0.0
  var records = 0.0
  var unpricedRecords = 0.0
  var costShare = 0.0
  var tokenShare = 0.0
  var id: String { "\(provider):\(model)" }
  /// Every record lacked rates: the cost is unknown, not zero.
  var costUnknown: Bool { records > 0 && unpricedRecords >= records }
}

struct UsagePeriod: Equatable, Identifiable {
  let id: String
  let date: Date
  var cost = 0.0
  var tokens = 0.0
  var byProvider: [String: UsageSplit] = [:]
}

struct UsageCategoryCost: Equatable {
  var input = 0.0, cacheRead = 0.0, cacheWrite = 0.0, output = 0.0, unsplit = 0.0
}

struct UsageSpeedCost: Equatable {
  var standard = 0.0, fast = 0.0, ultrafast = 0.0, premium = 0.0
}

struct MergedUsage: Equatable {
  var cost = 0.0
  var uncachedInputTokens = 0.0
  var cachedInputTokens = 0.0
  var cacheCreationTokens = 0.0
  var outputTokens = 0.0
  var totalTokens = 0.0
  var records = 0.0
  var unpricedRecords = 0.0
  var sessions = 0.0
  var cacheSavings = 0.0
  var providers: [UsageProviderTotals] = []
  var models: [UsageModelTotals] = []
  /// Oldest first.
  var periods: [UsagePeriod] = []
  var categoryCost = UsageCategoryCost()
  var speedCost = UsageSpeedCost()
  var duplicateSources: [String] = []
  var excluded: [String] = []

  var unpricedShare: Double { records == 0 ? 0 : unpricedRecords / records }

  /// Providers with tokens or cost, in presentation order.
  var activeProviders: [String] {
    let active = Set(providers.filter { $0.tokens > 0 || $0.cost > 0 }.map(\.id))
    return UsageProvider.order.filter(active.contains)
  }
}

struct UsageEnvironment {
  let id: String
  let label: String
  let summary: JSON
}

extension MergedUsage {
  /// `mergeUsage`: each transcript directory counts once even when several
  /// environments read it; the newest complete scan owns it.
  init(_ environments: [UsageEnvironment], hiding hidden: Set<String>) {
    // USAGE_MERGE_COMPATIBLE_SINCE ... USAGE_CONTRACT_VERSION.
    let current = environments.filter { (4...6).contains($0.summary["contractVersion"]?.int ?? 0) }
    excluded = environments.filter { env in !current.contains { $0.id == env.id } }.map(\.label)
    let readAt = { (env: UsageEnvironment) in UsageFormat.date(env.summary["readAt"]?.string) ?? .distantPast }
    let ordered = current.sorted { readAt($0) != readAt($1) ? readAt($0) > readAt($1) : $0.id < $1.id }
    let sources = { (env: UsageEnvironment) in
      (env.summary["sources"]?.array ?? []).filter { !hidden.contains($0["fingerprint"]?["provider"]?.string ?? "") }
    }
    let buckets = { (env: UsageEnvironment) in env.summary["buckets"]?.array ?? [] }

    var owner: [String: String] = [:]
    var ownerScan: [String: (env: UsageEnvironment, source: JSON)] = [:]
    var sessionsByKey: [String: Double] = [:]
    for status in ["ok", "partial", "failed"] {
      for env in ordered {
        for source in sources(env) where source["status"]?.string == status {
          let key = Self.fingerprintKey(source)
          if owner[key] != nil {
            duplicateSources.append("\(env.label): \(source["fingerprint"]?["resolvedHomePath"]?.string ?? "")")
            continue
          }
          owner[key] = env.id
          ownerScan[key] = (env, source)
          sessionsByKey[key] = source["distinctSessions"]?.number ?? 0
        }
      }
    }

    // A newer partial scan may hold usage recorded after an older complete one:
    // keep only the cells the complete scan lacks, since aggregated cells cannot
    // be reconciled without double counting.
    var supplemental: [String: Set<Int>] = [:]
    var seenByKey: [String: Set<String>] = [:]
    for env in ordered {
      for source in sources(env) where source["status"]?.string == "partial" {
        let key = Self.fingerprintKey(source)
        guard let scan = ownerScan[key], scan.source["status"]?.string == "ok", readAt(env) > readAt(scan.env) else { continue }
        var seen = seenByKey[key]
          ?? Set(Self.bucketIndices(scan.env.summary, scan.source).map { Self.cellKey(buckets(scan.env)[$0]) })
        var added = false
        for index in Self.bucketIndices(env.summary, source) where seen.insert(Self.cellKey(buckets(env)[index])).inserted {
          supplemental[env.id, default: []].insert(index)
          added = true
        }
        seenByKey[key] = seen
        if added { sessionsByKey[key] = max(sessionsByKey[key] ?? 0, source["distinctSessions"]?.number ?? 0) }
      }
    }

    var providerTotals: [String: UsageProviderTotals] = [:]
    var modelTotals: [String: UsageModelTotals] = [:]
    var periodTotals: [String: UsagePeriod] = [:]
    var providerReported = 0.0
    for env in current {
      var ownedProviders = Set<String>()
      var ownedSources = Set<String>()
      for source in sources(env) where source["status"]?.string != "missing" {
        let key = Self.fingerprintKey(source)
        guard owner[key] == env.id, let provider = source["fingerprint"]?["provider"]?.string else { continue }
        ownedProviders.insert(provider)
        ownedSources.insert(provider + "\u{0}" + (source["fingerprint"]?["resolvedHomePath"]?.string ?? ""))
        // Distinct within a directory; per-bucket counts would count a session once per day and model.
        let count = sessionsByKey[key] ?? 0
        sessions += count
        if count > 0 { providerTotals[provider, default: UsageProviderTotals(id: provider)].sessions += count }
      }
      for (index, bucket) in buckets(env).enumerated() {
        let provider = bucket["provider"]?.string ?? ""
        guard !hidden.contains(provider) else { continue }
        let owned = supplemental[env.id]?.contains(index) == true
          || (bucket["sourcePath"]?.string.map { ownedSources.contains(provider + "\u{0}" + $0) } ?? ownedProviders.contains(provider))
        guard owned else { continue }
        let totals = bucket["totals"] ?? .null
        let number = { (key: String) in totals[key]?.number ?? 0 }
        // reasoningTokens is a subset of outputTokens and is not added again.
        let tokens = number("uncachedInputTokens") + number("cachedInputTokens") + number("cacheCreationTokens") + number("outputTokens")
        let cost = bucket["costUsd"]?.number ?? 0
        let records = bucket["records"]?.number ?? 0
        let unpriced = bucket["unpricedRecords"]?.number ?? 0

        self.cost += cost
        cacheSavings += bucket["cacheSavingsUsd"]?.number ?? 0
        uncachedInputTokens += number("uncachedInputTokens")
        cachedInputTokens += number("cachedInputTokens")
        cacheCreationTokens += number("cacheCreationTokens")
        outputTokens += number("outputTokens")
        self.records += records
        unpricedRecords += unpriced
        if bucket["costSource"]?.string == "providerReported" { providerReported += records }
        if let category = bucket["categoryCostUsd"] {
          categoryCost.input += category["input"]?.number ?? 0
          categoryCost.cacheRead += category["cacheRead"]?.number ?? 0
          categoryCost.cacheWrite += category["cacheWrite"]?.number ?? 0
          categoryCost.output += category["output"]?.number ?? 0
        }
        speedCost.fast += bucket["fastCostUsd"]?.number ?? 0
        speedCost.ultrafast += bucket["ultrafastCostUsd"]?.number ?? 0
        speedCost.premium += bucket["speedPremiumUsd"]?.number ?? 0

        providerTotals[provider, default: UsageProviderTotals(id: provider)].cost += cost
        providerTotals[provider, default: UsageProviderTotals(id: provider)].tokens += tokens

        let model = bucket["model"]?.string ?? ""
        var modelEntry = modelTotals["\(provider) \(model)"] ?? UsageModelTotals(model: model, provider: provider)
        modelEntry.cost += cost
        modelEntry.tokens += tokens
        modelEntry.records += records
        modelEntry.unpricedRecords += unpriced
        modelTotals["\(provider) \(model)"] = modelEntry

        let hourStart = bucket["hourStart"]?.string
        let day = bucket["day"]?.string ?? ""
        guard let date = hourStart.flatMap(UsageFormat.date) ?? UsageWindow.dayFormatter.date(from: day) else { continue }
        let periodKey = hourStart.map { _ in "\(Int(date.timeIntervalSince1970))" } ?? day
        var period = periodTotals[periodKey] ?? UsagePeriod(id: periodKey, date: date)
        period.cost += cost
        period.tokens += tokens
        period.byProvider[provider, default: UsageSplit()].cost += cost
        period.byProvider[provider, default: UsageSplit()].tokens += tokens
        periodTotals[periodKey] = period
      }
    }

    totalTokens = uncachedInputTokens + cachedInputTokens + cacheCreationTokens + outputTokens
    let total = (cost: cost, tokens: totalTokens)
    providers = providerTotals.values.map { entry in
      var entry = entry
      entry.costShare = total.cost == 0 ? 0 : entry.cost / total.cost
      entry.tokenShare = total.tokens == 0 ? 0 : entry.tokens / total.tokens
      return entry
    }
    .sorted { $0.cost > $1.cost }
    models = modelTotals.values.map { entry in
      var entry = entry
      entry.costShare = total.cost == 0 ? 0 : entry.cost / total.cost
      entry.tokenShare = total.tokens == 0 ? 0 : entry.tokens / total.tokens
      return entry
    }
    .sorted { $0.cost != $1.cost ? $0.cost > $1.cost : $0.tokens > $1.tokens }
    periods = periodTotals.values.sorted { $0.date < $1.date }
    categoryCost.unsplit = max(
      0, cost - categoryCost.input - categoryCost.cacheRead - categoryCost.cacheWrite - categoryCost.output)
    speedCost.standard = max(0, cost - speedCost.fast - speedCost.ultrafast)
  }

  /// `volumeId` keeps two Macs that share a hostname and home path from collapsing into one source.
  private static func fingerprintKey(_ source: JSON) -> String {
    let fingerprint = source["fingerprint"] ?? .null
    return ["hostId", "provider", "resolvedHomePath", "volumeId"].map { fingerprint[$0]?.string ?? "" }.joined(separator: " ")
  }

  private static func cellKey(_ bucket: JSON) -> String {
    [bucket["day"]?.string ?? "", bucket["hourStart"]?.string ?? "", bucket["provider"]?.string ?? "", bucket["model"]?.string ?? ""]
      .joined(separator: "\u{0}")
  }

  private static func bucketIndices(_ summary: JSON, _ source: JSON) -> [Int] {
    let provider = source["fingerprint"]?["provider"]?.string
    let path = source["fingerprint"]?["resolvedHomePath"]?.string
    let single = (summary["sources"]?.array ?? []).filter { $0["fingerprint"]?["provider"]?.string == provider }.count == 1
    return (summary["buckets"]?.array ?? []).enumerated().compactMap { index, bucket in
      guard bucket["provider"]?.string == provider else { return nil }
      let sourcePath = bucket["sourcePath"]?.string
      return sourcePath == path || (sourcePath == nil && single) ? index : nil
    }
  }
}

// MARK: - Limits (usageLimits.ts)

enum LimitPace {
  case ahead, on, under

  init(used: Double, elapsed: Double) {
    let gap = used - elapsed * 100
    self = gap > 5 ? .ahead : gap < -5 ? .under : .on
  }

  var label: String {
    switch self {
    case .ahead: "Ahead of pace: spending faster than the window elapses"
    case .on: "On pace with the window"
    case .under: "Under pace: headroom left for the rest of the window"
    }
  }

  var icon: String {
    switch self {
    case .ahead: "chart.line.uptrend.xyaxis"
    case .on: "gauge.with.dots.needle.50percent"
    case .under: "chart.line.downtrend.xyaxis"
    }
  }
}

struct LimitWindow: Equatable {
  let id: String
  let kind: String
  let label: String
  var used: Double
  var resetsAt: Date?
  var minutes: Double?

  init(_ json: JSON) {
    id = json["id"]?.string ?? ""
    kind = json["kind"]?.string ?? "other"
    label = json["label"]?.string ?? ""
    used = json["usedPercent"]?.number ?? 0
    resetsAt = UsageFormat.date(json["resetsAt"]?.string)
    minutes = json["windowDurationMins"]?.number
  }

  var remaining: Int { Int((100 - min(max(used, 0), 100)).rounded()) }

  func elapsedShare(_ now: Date) -> Double? {
    guard let resetsAt, let minutes, minutes > 0 else { return nil }
    let length = minutes * 60
    return min(1, max(0, (length - resetsAt.timeIntervalSince(now)) / length))
  }

  /// Bars show quota remaining, so even pace tracks time remaining.
  func paceRemaining(_ now: Date) -> Int? { elapsedShare(now).map { Int(((1 - $0) * 100).rounded()) } }

  func resetsIn(_ now: Date) -> String? {
    guard let resetsAt else { return nil }
    let seconds = resetsAt.timeIntervalSince(now)
    if seconds <= 0 { return "resets now" }
    if seconds < 60 { return "Resets momentarily" }
    return "resets in " + UsageFormat.duration(seconds)
  }

  static let kindOrder = ["session": 0, "weekly": 1, "monthly": 2, "other": 3]
  var kindRank: Int { Self.kindOrder[kind] ?? 3 }
}

struct LimitAccount: Equatable {
  let key: String
  let driver: String
  var displayName: String?
  var email: String?
  var plan: String?
  var environments: [String]
  var sourceLabel: String?
  var checkedAt: Date
  var windows: [LimitWindow]
  var resetCredits: Int?

  var name: String {
    displayName ?? email.map(Self.initials) ?? ProviderDriver.label(driver) ?? driver
  }

  static func initials(_ email: String) -> String {
    let parts = email.split(separator: "@", omittingEmptySubsequences: false)
    let text = "\(parts.first?.first.map(String.init) ?? "")\(parts.count > 1 ? parts[1].first.map(String.init) ?? "" : "")"
    return text.isEmpty ? "?" : text.uppercased()
  }
}

struct LimitPoolMember: Equatable {
  let account: LimitAccount
  let window: LimitWindow
  let refillPercent: Double
}

struct LimitPoolWindow: Equatable {
  let id: String
  let kind: String
  let label: String
  let members: [LimitPoolMember]
  /// One per pool account; `nil` where the account lacks this window.
  let columns: [(account: LimitAccount, member: LimitPoolMember?)]
  let remainingPercent: Int
  let pace: LimitPace?
  let resets: [(member: LimitPoolMember, at: Date, restoresPercent: Int)]

  static func == (left: Self, right: Self) -> Bool {
    left.id == right.id && left.kind == right.kind && left.members == right.members
  }
}

struct LimitPool: Equatable {
  let driver: String
  let windows: [LimitPoolWindow]
}

/// One environment's server config, as `LimitPresentations` gives it.
struct LimitPresentation {
  let id: String
  let label: String
  let config: JSON
}

enum UsageLimits {
  static let cursorWindows: [(id: String, label: String, description: String)] = [
    ("totalPercentUsed", "Overall", "Combined usage across both allowances, not a third quota."),
    ("autoPercentUsed", "Cursor Models", "Grok and Composer use this first. Auto can use either pool."),
    ("apiPercentUsed", "Other Models", "Claude, GPT, and Gemini use this pool. Grok and Composer fall back here."),
  ]

  static func providersWithLimits(_ config: JSON) -> [JSON] {
    (config["providers"]?.array ?? []).filter {
      $0["enabled"]?.bool == true && $0["installed"]?.bool == true && $0["availability"]?.string != "unavailable"
        && $0["usageLimits"] != nil
    }
  }

  static func notice(_ limits: JSON) -> String? {
    switch limits["unavailable"]?["reason"]?.string {
    case "unsupported": return limits["unavailable"]?["message"]?.string ?? "This account has no subscription limits."
    case "probeFailed": return limits["unavailable"]?["message"]?.string ?? "Could not read limits."
    default: return (limits["windows"]?.array ?? []).isEmpty ? "No limits reported." : nil
    }
  }

  private static func accountKey(driver: String, email: String?, limits: JSON?) -> String? {
    if let email = email?.trimmingCharacters(in: .whitespaces).lowercased(), !email.isEmpty { return "\(driver):\(email)" }
    return limits?["credentialFingerprint"]?.string.map { "\(driver):credential:\($0)" }
  }

  /// Every enabled login, read or not, so an unreadable workspace still counts as one.
  private struct AccountReport {
    let driver: String
    let email: String?
    let workspace: String?
    let limits: JSON?
  }

  private static func keyResolver(_ reports: [AccountReport])
    -> ((String, String?, String?, JSON?) -> String?)
  {
    var workspaces: [String: Set<String>] = [:]
    for report in reports {
      if let key = accountKey(driver: report.driver, email: report.email, limits: report.limits), let workspace = report.workspace {
        workspaces[key, default: []].insert(workspace)
      }
    }
    return { driver, email, workspace, limits in
      guard let key = accountKey(driver: driver, email: email, limits: limits) else { return nil }
      if let workspace { return "\(key):\(workspace)" }
      guard let known = workspaces[key] else { return key }
      return known.count == 1 ? "\(key):\(known.first!)" : nil
    }
  }

  static func accounts(_ presentations: [LimitPresentation]) -> [LimitAccount] {
    var order: [String] = []
    var accounts: [String: LimitAccount] = [:]
    var creditSources: [String: LimitAccount] = [:]
    func merge(_ key: String, _ next: LimitAccount) {
      if next.resetCredits != nil, creditSources[key].map({ next.checkedAt > $0.checkedAt }) ?? true {
        creditSources[key] = next
      }
      guard let previous = accounts[key] else {
        order.append(key)
        accounts[key] = next
        return
      }
      let winner = next.checkedAt > previous.checkedAt ? next : previous
      let environments = previous.environments + next.environments.filter { !previous.environments.contains($0) }
      var merged = previous
      merged.displayName = previous.displayName ?? next.displayName
      merged.plan = previous.plan ?? next.plan
      merged.environments = environments
      merged.sourceLabel = environments.isEmpty ? previous.sourceLabel ?? next.sourceLabel : nil
      merged.checkedAt = winner.checkedAt
      merged.windows = winner.windows
      merged.resetCredits = creditSources[key]?.resetCredits
      accounts[key] = merged
    }
    var reports: [AccountReport] = []
    for presentation in presentations {
      for provider in presentation.config["providers"]?.array ?? [] where provider["enabled"]?.bool == true {
        let auth = provider["auth"]
        reports.append(
          AccountReport(
            driver: provider["driver"]?.string ?? "", email: auth?["email"]?.string, workspace: auth?["workspaceId"]?.string,
            limits: provider["usageLimits"]))
      }
      for source in presentation.config["usageLimitSources"]?.array ?? [] {
        for hubAccount in source["accounts"]?.array ?? [] {
          reports.append(
            AccountReport(
              driver: hubAccount["driver"]?.string ?? "", email: hubAccount["email"]?.string,
              workspace: hubAccount["workspaceId"]?.string, limits: hubAccount["usageLimits"]))
        }
      }
    }
    let resolve = keyResolver(reports)
    let account = { (key: String, driver: String, limits: JSON) in
      LimitAccount(
        key: key, driver: driver, environments: [], checkedAt: UsageFormat.date(limits["checkedAt"]?.string) ?? .distantPast,
        windows: (limits["windows"]?.array ?? []).map(LimitWindow.init),
        resetCredits: limits["resetCredits"]?["availableCount"]?.int)
    }
    for presentation in presentations {
      for provider in providersWithLimits(presentation.config) {
        guard let limits = provider["usageLimits"], notice(limits) == nil else { continue }
        let driver = provider["driver"]?.string ?? ""
        let instance = provider["instanceId"]?.string ?? ""
        var entry = account("\(presentation.id):\(instance)", driver, limits)
        entry.displayName = provider["displayName"]?.string?.trimmingCharacters(in: .whitespaces).nonEmpty
        entry.email = provider["auth"]?["email"]?.string
        entry.plan = provider["auth"]?["label"]?.string
        entry.environments = [presentation.label]
        let key = resolve(driver, entry.email, provider["auth"]?["workspaceId"]?.string, limits) ?? entry.key
        merge(key, entry)
      }
    }
    for presentation in presentations {
      for source in presentation.config["usageLimitSources"]?.array ?? [] {
        let label = source["label"]?.string ?? ""
        for hubAccount in source["accounts"]?.array ?? [] {
          guard let limits = hubAccount["usageLimits"], notice(limits) == nil else { continue }
          let id = hubAccount["id"]?.string ?? ""
          let workspace = hubAccount["workspaceId"]?.string
          let driver = hubAccount["driver"]?.string ?? ""
          var entry = account("\(source.id ?? ""):\(id)\(workspace.map { ":\($0)" } ?? "")", driver, limits)
          entry.email = hubAccount["email"]?.string
          entry.displayName = entry.email == nil ? id.replacingOccurrences(of: ".json", with: "", options: [.caseInsensitive, .anchored, .backwards]) : nil
          entry.plan = hubAccount["plan"]?.string
          entry.sourceLabel = presentations.count > 1 ? "\(presentation.label) · \(label)" : label
          merge(resolve(driver, entry.email, workspace, limits) ?? entry.key, entry)
        }
      }
    }
    return order.compactMap { accounts[$0] }
  }

  static func notices(_ presentations: [LimitPresentation]) -> [String] {
    let label = { (environment: String, subject: String) in presentations.count > 1 ? "\(environment) · \(subject)" : subject }
    var notices: [String] = []
    for presentation in presentations {
      for provider in providersWithLimits(presentation.config) {
        guard let limits = provider["usageLimits"], limits["unavailable"]?["reason"]?.string != "unsupported",
          let notice = notice(limits)
        else { continue }
        let name = provider["displayName"]?.string?.trimmingCharacters(in: .whitespaces).nonEmpty ?? provider["driver"]?.string ?? ""
        notices.append("\(label(presentation.label, name)): \(notice)")
      }
      for source in presentation.config["usageLimitSources"]?.array ?? [] {
        let name = label(presentation.label, source["label"]?.string ?? "")
        if let error = source["error"]?.string {
          notices.append("\(name): \(error)")
        } else if (source["accounts"]?.array ?? []).isEmpty {
          notices.append("\(name): No accounts reported.")
        }
      }
    }
    return notices
  }

  static func externalLinks(_ presentations: [LimitPresentation]) -> [(label: String, url: String, message: String?)] {
    var links: [(label: String, url: String, message: String?)] = []
    for presentation in presentations {
      for provider in providersWithLimits(presentation.config) {
        guard let external = provider["usageLimits"]?["externalUsage"], provider["auth"]?["status"]?.string == "authenticated",
          let url = external["url"]?.string
        else { continue }
        links.removeAll { $0.url == url }
        links.append((external["label"]?.string ?? url, url, provider["usageLimits"]?["unavailable"]?["message"]?.string))
      }
    }
    return links
  }

  static func pools(_ accounts: [LimitAccount], now: Date) -> [LimitPool] {
    var drivers: [String] = []
    var byDriver: [String: [LimitAccount]] = [:]
    for account in accounts {
      if byDriver[account.driver] == nil { drivers.append(account.driver) }
      byDriver[account.driver, default: []].append(account)
    }
    return drivers.map { driver in
      let members = byDriver[driver] ?? []
      let orderWindow = members.flatMap(\.windows).enumerated()
        .min { ($0.element.kindRank, $0.offset) < ($1.element.kindRank, $1.offset) }?.element
      let orderReset = { (account: LimitAccount) -> Double in
        guard let orderWindow, let window = account.windows.first(where: { poolKey(driver, $0) == poolKey(driver, orderWindow) })
        else { return .infinity }
        return member(account, window, now).window.resetsAt?.timeIntervalSince1970 ?? .infinity
      }
      let sortName = { (account: LimitAccount) in (account.displayName ?? account.email ?? account.key).lowercased() }
      let sorted = members.sorted {
        let (left, right) = (orderReset($0), orderReset($1))
        if left != right { return left < right }
        if sortName($0) != sortName($1) { return sortName($0) < sortName($1) }
        return $0.key < $1.key
      }
      return LimitPool(driver: driver, windows: windows(sorted, now: now))
    }
  }

  /// Codex ids are slots, not allowances (a weekly-only plan reports its weekly
  /// window as `primary`), so its windows pool by kind; other drivers' ids name allowances.
  private static func poolKey(_ driver: String, _ window: LimitWindow) -> String {
    driver == "codex" ? window.kind : "\(window.kind):\(window.id)"
  }

  /// A spent weekly window blocks the session window too: show the session as
  /// spent, refilling when the weekly one resets.
  private static func member(_ account: LimitAccount, _ reported: LimitWindow, _ now: Date) -> LimitPoolMember {
    let spentWeekly = reported.kind == "session"
      ? account.windows.first {
        $0.used >= 100 && (account.driver == "claudeAgent" ? $0.id == "seven_day" : account.driver == "codex" && $0.kind == "weekly")
      } : nil
    guard let spentWeekly else { return LimitPoolMember(account: account, window: reported, refillPercent: reported.used) }
    let cutoff = max(now, account.checkedAt)
    var window = reported
    window.used = 100
    window.resetsAt = nil
    // Suppression is not session spending, so it has no session pace clock.
    window.minutes = nil
    var refill = 0.0
    // A stale or missing clock cannot tell when blocked quota becomes usable.
    if let weeklyReset = spentWeekly.resetsAt, let sessionReset = reported.resetsAt, weeklyReset > cutoff, sessionReset > cutoff {
      if sessionReset <= weeklyReset {
        window.resetsAt = weeklyReset
        refill = 100
      } else if reported.used >= 100 {
        window.resetsAt = sessionReset
        refill = 100
      } else {
        window.resetsAt = weeklyReset
        refill = 100 - min(max(reported.used, 0), 100)
      }
    }
    return LimitPoolMember(account: account, window: window, refillPercent: refill)
  }

  private static func windows(_ accounts: [LimitAccount], now: Date) -> [LimitPoolWindow] {
    var keys: [String] = []
    var byKey: [String: [LimitPoolMember]] = [:]
    for account in accounts {
      for reported in account.windows {
        let member = member(account, reported, now)
        let pooled = poolKey(account.driver, member.window)
        let key = byKey[pooled]?.contains { $0.account.key == account.key } == true
          ? "\(member.window.kind):\(member.window.id)" : pooled
        if byKey[key] == nil { keys.append(key) }
        byKey[key, default: []].append(member)
      }
    }
    let pools = keys.map { key -> LimitPoolWindow in
      let members = byKey[key] ?? []
      let first = members[0].window
      let used = members.map(\.window.used).reduce(0, +) / Double(members.count)
      // Pace is judged only over members with a clock: a window without a reset
      // would count as spend with no time elapsed.
      let timed = members.compactMap { member in member.window.elapsedShare(now).map { (used: member.window.used, elapsed: $0) } }
      let pace = timed.isEmpty
        ? nil
        : LimitPace(
          used: timed.map(\.used).reduce(0, +) / Double(timed.count),
          elapsed: timed.map(\.elapsed).reduce(0, +) / Double(timed.count))
      let resets = members.compactMap { member in
        member.window.resetsAt.map {
          (member: member, at: $0, restoresPercent: Int((member.refillPercent / Double(members.count)).rounded()))
        }
      }
      .sorted { $0.at < $1.at }
      return LimitPoolWindow(
        id: members[0].account.driver == "codex" ? key : first.id, kind: first.kind, label: first.label, members: members,
        columns: accounts.map { account in (account, members.first { $0.account.key == account.key }) },
        remainingPercent: Int((100 - used).rounded()), pace: pace, resets: resets)
    }
    return pools.enumerated().sorted {
      ($0.element.kindRank, $0.offset) < ($1.element.kindRank, $1.offset)
    }.map(\.element)
  }

  static func displayWindows(_ pool: LimitPool) -> [LimitPoolWindow] {
    if pool.driver == "antigravity" {
      let family = { (id: String) in id.replacingOccurrences(of: "-(5h|weekly|quota)$", with: "", options: .regularExpression) }
      return pool.windows.sorted { left, right in
        let (leftGemini, rightGemini) = (left.id.hasPrefix("gemini-"), right.id.hasPrefix("gemini-"))
        if leftGemini != rightGemini { return leftGemini }
        if family(left.id) != family(right.id) { return family(left.id) < family(right.id) }
        return left.kindRank < right.kindRank
      }
    }
    guard pool.driver == "cursor" else { return pool.windows }
    let ids = Set(pool.windows.map(\.id))
    let hasBothPools = ids.contains("autoPercentUsed") && ids.contains("apiPercentUsed")
    let rank = { (id: String) in cursorWindows.firstIndex { $0.id == id } ?? cursorWindows.count }
    return pool.windows.filter { !hasBothPools || $0.id != "totalPercentUsed" }.sorted { rank($0.id) < rank($1.id) }
  }
}

extension LimitPoolWindow {
  var kindRank: Int { LimitWindow.kindOrder[kind] ?? 3 }
}

extension String {
  fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}
