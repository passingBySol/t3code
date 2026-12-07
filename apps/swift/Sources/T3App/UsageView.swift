import AppKit
import Charts
import SwiftUI
import T3Core
import T3Net

enum UsageMetric: String, CaseIterable {
  case cost, tokens, limits

  var label: String { rawValue.capitalized }
}

/// Settings → Usage (UsagePage.tsx): spend and tokens from `server.getUsageSummary`
/// across environments, and subscription limits from each server's provider snapshots.
struct UsageView: View {
  let state: AppState
  @AppStorage("usage.metric") private var metric = UsageMetric.cost
  @AppStorage("usage.days") private var days = 7
  /// Comma-separated `UsageProvider` kinds the provider filter hides.
  @AppStorage("usage.hiddenProviders") private var hiddenProviders = ""
  /// `nil` is every environment.
  @State private var environmentKey: String?
  @State private var summaries: [String: JSON] = [:]
  @State private var errors: [String: String] = [:]
  @State private var shown: (window: UsageWindow, usage: MergedUsage)?
  @State private var loading = false
  @State private var refreshing = false
  /// Limits advance `now` on refresh rather than ticking: a live clock would repaint for nothing.
  @State private var limitsNow = Date()

  private var hidden: Set<String> { Set(hiddenProviders.split(separator: ",").map(String.init)) }

  private var selected: [AppModel] {
    state.environments.filter { environmentKey == nil || $0.key == environmentKey }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(28)) {
      toolbar
      if selected.isEmpty {
        Text("Connect an environment to see \(metric == .limits ? "limits" : "usage").")
          .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      } else if metric == .limits {
        UsageLimitsSection(
          presentations: selected.map { LimitPresentation(id: $0.key, label: state.label($0), config: $0.config) },
          hiddenDrivers: Set(hidden.map(UsageProvider.driver)), now: limitsNow)
      } else if let shown {
        UsageOverview(
          usage: shown.usage, window: shown.window, metric: metric,
          messages: sourceMessages + selected.compactMap { model in errors[model.key].map { "\(state.label(model)): \($0)" } })
        .opacity(loading ? 0.5 : 1)
      } else if !errors.isEmpty {
        ForEach(selected, id: \.key) { model in
          if let error = errors[model.key] {
            Text("\(state.label(model)): \(error)").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
          }
        }
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: Zoom.px(240))
      }
    }
    .task(id: "\(days)|\(environmentKey ?? "")|\(state.environments.count)") { await load() }
    .task(id: "\(metric == .limits)|\(environmentKey ?? "")") {
      guard metric == .limits else { return }
      limitsNow = Date()
      await refreshLimits(automatic: true)
    }
    .onChange(of: hiddenProviders) { remerge() }
    .shortcutHandlers(
      Dictionary(uniqueKeysWithValues: UsageMetric.allCases.map { option in
        ("usage.\(option.rawValue)", { () -> Bool in
          metric = option
          return true
        })
      })
        .merging(
          [("usage.period.day", 1), ("usage.period.week", 7), ("usage.period.month", 30), ("usage.period.quarter", 90)]
            .map { command, value in
              (command, { () -> Bool in
                guard metric != .limits else { return false }
                days = value
                return true
              })
            }
        ) { first, _ in first })
  }

  private var toolbar: some View {
    HStack(spacing: Zoom.px(10)) {
      HStack(spacing: Zoom.px(8)) {
        Text("Usage").fontWeight(.medium).foregroundStyle(Theme.foreground)
        separator
        Menu {
          Picker("Environment", selection: $environmentKey) {
            Text("All environments").tag(String?.none)
            Divider()
            ForEach(state.environments, id: \.key) { Text(state.label($0)).tag(Optional($0.key)) }
          }
          .pickerStyle(.inline)
        } label: {
          filterLabel(environmentKey.flatMap(state.environment).map(state.label) ?? "All environments")
        }
        .usageMenuStyle()
        separator
        Menu {
          Button("All providers") { hiddenProviders = "" }
          Divider()
          ForEach(UsageProvider.order, id: \.self) { provider in
            Toggle(UsageProvider.label(provider), isOn: Binding(
              get: { !hidden.contains(provider) },
              set: { visible in
                var next = hidden
                if visible { next.remove(provider) } else { next.insert(provider) }
                hiddenProviders = UsageProvider.order.filter(next.contains).joined(separator: ",")
              }))
          }
        } label: {
          filterLabel(providerFilterLabel)
        }
        .usageMenuStyle()
      }
      .font(.scaled(14))
      .lineLimit(1)
      Spacer(minLength: Zoom.px(12))
      Picker("Metric", selection: $metric) {
        ForEach(UsageMetric.allCases, id: \.self) { Text($0.label).tag($0) }
      }
      .labelsHidden().pickerStyle(.segmented).fixedSize()
      Picker("Period", selection: $days) {
        Text("Past 24h").tag(1)
        Text("7 days").tag(7)
        Text("30 days").tag(30)
        Text("90 days").tag(90)
      }
      .labelsHidden().pickerStyle(.segmented).fixedSize()
      .disabled(metric == .limits)
      Button {
        Task { await refresh() }
      } label: {
        Image(systemName: "arrow.clockwise").font(.scaled(13, weight: .medium))
      }
      .buttonStyle(.borderless)
      .disabled(refreshing)
      .help(metric == .limits ? "Refresh limits" : "Refresh usage")
    }
  }

  private var separator: some View { Text("/").foregroundStyle(Theme.mutedForeground.opacity(0.6)) }

  private func filterLabel(_ text: String) -> some View {
    HStack(spacing: Zoom.px(4)) {
      Text(text).fontWeight(.medium).foregroundStyle(Theme.foreground)
      Image(systemName: "chevron.down").font(.scaled(9, weight: .semibold)).foregroundStyle(Theme.mutedForeground)
    }
    .contentShape(Rectangle())
  }

  private var providerFilterLabel: String {
    let visible = UsageProvider.order.filter { !hidden.contains($0) }
    switch visible.count {
    case UsageProvider.order.count: return "All providers"
    case 0: return "No providers"
    case 1: return UsageProvider.label(visible[0])
    default: return "\(visible.count) providers"
    }
  }

  /// Scan warnings worth surfacing; ones with an action belong to the Cursor prompt in Providers settings.
  private var sourceMessages: [String] {
    var seen = Set<String>()
    return selected.flatMap { model in summaries[model.key]?["sources"]?.array ?? [] }.compactMap { source in
      let provider = source["fingerprint"]?["provider"]?.string ?? ""
      let status = source["status"]?.string
      guard let message = source["message"]?.string, source["action"] == nil, !hidden.contains(provider),
        status == "partial" || status == "failed" || provider == "cursor", seen.insert(message).inserted
      else { return nil }
      return message
    }
  }

  private func load(refreshRates: Bool = false) async {
    let window = UsageWindow(days: days)
    let targets = selected.compactMap { model in model.viewConnection.map { (key: model.key, connection: $0) } }
    loading = true
    defer { loading = false }
    let results = await withTaskGroup(of: (String, Result<JSON, Error>).self) { group in
      for target in targets {
        group.addTask {
          do {
            if refreshRates { _ = try? await target.connection.call("server.refreshUsageRates", payload: [:]) }
            return (target.key, .success(try await target.connection.call("server.getUsageSummary", payload: window.payload)))
          } catch {
            return (target.key, .failure(error))
          }
        }
      }
      var results: [String: Result<JSON, Error>] = [:]
      for await (key, result) in group { results[key] = result }
      return results
    }
    guard !Task.isCancelled else { return }
    for (key, result) in results {
      switch result {
      case .success(let summary):
        summaries[key] = summary
        errors[key] = nil
      case .failure:
        summaries[key] = nil
        errors[key] = "This environment could not report usage."
      }
    }
    remerge(window)
  }

  private func remerge(_ window: UsageWindow? = nil) {
    guard let window = window ?? shown?.window else { return }
    let environments = selected.compactMap { model in
      summaries[model.key].map { UsageEnvironment(id: model.key, label: state.label(model), summary: $0) }
    }
    guard !environments.isEmpty || errors.isEmpty else { return }
    shown = (window, MergedUsage(environments, hiding: hidden))
  }

  private func refresh() async {
    refreshing = true
    defer { refreshing = false }
    if metric == .limits {
      await refreshLimits(automatic: false)
    } else {
      await load(refreshRates: true)
    }
  }

  private func refreshLimits(automatic: Bool) async {
    for model in selected where model.viewConnection != nil {
      if automatic, let after = UsageLimitsRefresh.after[model.key], Date() < after { continue }
      await model.providerCall("server.refreshProviders", [:])
      UsageLimitsRefresh.after[model.key] = Date().addingTimeInterval(300)
    }
    limitsNow = Date()
  }
}

/// Opening Limits refreshes providers at most every five minutes per environment, as the web does.
@MainActor private enum UsageLimitsRefresh {
  static var after: [String: Date] = [:]
}

extension View {
  fileprivate func usageMenuStyle() -> some View {
    menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
  }

  /// `rounded-lg border border-border/60`, the web's usage cards.
  fileprivate func usageCard(padding: CGFloat = 16) -> some View {
    self.padding(Zoom.px(padding))
      .background(Theme.card.opacity(0.4), in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
      .overlay { RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.border.opacity(0.6)) }
  }
}

// MARK: - Cost and tokens

private struct UsageOverview: View {
  let usage: MergedUsage
  let window: UsageWindow
  let metric: UsageMetric
  let messages: [String]
  @State private var byModel = true

  private var tokens: Bool { metric == .tokens }
  private func amount(_ cost: Double, _ tokenCount: Double) -> String {
    tokens ? UsageFormat.tokens(tokenCount) : UsageFormat.usd(cost)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(32)) {
      ForEach(messages, id: \.self) { Text($0).font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground) }
      HStack(alignment: .top, spacing: Zoom.px(32)) {
        summary.frame(width: Zoom.px(280), alignment: .leading)
        VStack(alignment: .leading, spacing: Zoom.px(12)) {
          heading("\(window.hourly ? "Hourly" : "Daily") \(tokens ? "processed tokens" : "cost")")
          UsageChart(
            series: UsageChart.series(usage, window: window, tokens: tokens), hourly: window.hourly, tokens: tokens
          )
          .equatable()
          .frame(height: Zoom.px(260))
        }
      }
      totals
      if usage.totalTokens > 0 {
        HStack(alignment: .top, spacing: Zoom.px(48)) {
          if tokens {
            UsageShareBar(
              label: "Tokens by type",
              segments: [
                ("Input", usage.uncachedInputTokens, 0.6), ("Cache read", usage.cachedInputTokens, 0.3),
                ("Cache write", usage.cacheCreationTokens, 0.72), ("Output", usage.outputTokens, 1),
              ],
              format: UsageFormat.tokens)
            Spacer().frame(maxWidth: .infinity)
          } else {
            let category = usage.categoryCost
            UsageShareBar(
              label: "Cost by type",
              segments: [
                ("Input", category.input, 0.6), ("Cache read", category.cacheRead, 0.3), ("Cache write", category.cacheWrite, 0.72),
                ("Output", category.output, 1), ("Other", category.unsplit >= 0.005 ? category.unsplit : 0, 0.44),
              ],
              format: UsageFormat.usd)
            if usage.speedCost.fast + usage.speedCost.ultrafast > 0 {
              UsageShareBar(
                label: "Cost by speed",
                segments: [
                  ("Standard", usage.speedCost.standard, 0.34), ("Fast", usage.speedCost.fast, 0.66),
                  ("Ultrafast", usage.speedCost.ultrafast, 1),
                ],
                format: UsageFormat.usd,
                aside: usage.speedCost.premium > 0 ? "\(UsageFormat.usd(usage.speedCost.premium)) speed premium" : nil)
            } else {
              Spacer().frame(maxWidth: .infinity)
            }
          }
        }
      }
      breakdown
    }
  }

  private func heading(_ text: String) -> some View {
    Text(text).font(.scaled(13, weight: .medium)).foregroundStyle(Theme.foreground)
  }

  private var summary: some View {
    VStack(alignment: .leading, spacing: Zoom.px(20)) {
      VStack(alignment: .leading, spacing: Zoom.px(4)) {
        Text(amount(usage.cost, usage.totalTokens))
          .font(.scaled(36, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.foreground)
          .lineLimit(1).minimumScaleFactor(0.6)
        HStack(spacing: Zoom.px(4)) {
          Text("\(UsageFormat.count(usage.sessions)) sessions" + (tokens ? "" : " · API estimate"))
          if !tokens && usage.unpricedShare > 0 {
            Image(systemName: "info.circle")
              .help("API estimate excludes \(UsageFormat.percent(usage.unpricedShare)) unpriced records.")
          }
        }
        .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      }
      ForEach(usage.activeProviders, id: \.self) { provider in
        let totals = usage.providers.first { $0.id == provider } ?? UsageProviderTotals(id: provider)
        VStack(alignment: .leading, spacing: Zoom.px(3)) {
          HStack(alignment: .firstTextBaseline, spacing: Zoom.px(8)) {
            Circle().fill(UsageProvider.color(provider)).frame(width: Zoom.px(8), height: Zoom.px(8))
              .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Zoom.px(4) }
            ProviderMarkView(driver: UsageProvider.driver(provider)).frame(width: Zoom.px(15), height: Zoom.px(15))
              .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Zoom.px(4) }
            Text(UsageProvider.label(provider)).font(Theme.Text.sm).foregroundStyle(Theme.foreground)
            Text("\(UsageFormat.count(totals.sessions)) \(totals.sessions == 1 ? "session" : "sessions")")
              .font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground).monospacedDigit()
            Spacer(minLength: Zoom.px(8))
            Text(amount(totals.cost, totals.tokens))
              .font(.scaled(13, weight: .medium)).monospacedDigit().foregroundStyle(Theme.foreground)
          }
          .lineLimit(1)
          Text(
            tokens
              ? "\(UsageFormat.percent(totals.tokenShare)) of tokens · \(UsageFormat.usd(totals.cost))"
              : "\(UsageFormat.percent(totals.costShare)) of cost · \(UsageFormat.tokens(totals.tokens)) tokens"
          )
          .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).monospacedDigit()
        }
      }
    }
  }

  private var totals: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      heading("Totals")
      HStack(spacing: Zoom.px(10)) {
        tile("Processed tokens", UsageFormat.tokens(usage.totalTokens), icon: "sum")
        tile("Cached input", UsageFormat.tokens(usage.cachedInputTokens), icon: "arrow.triangle.2.circlepath")
        tile("Uncached input", UsageFormat.tokens(usage.uncachedInputTokens), icon: "arrow.down.circle")
        tile("Output", UsageFormat.tokens(usage.outputTokens), icon: "arrow.up.circle")
        tile("Cache savings", UsageFormat.usd(usage.cacheSavings), icon: "leaf")
      }
    }
  }

  private func tile(_ label: String, _ value: String, icon: String) -> some View {
    VStack(alignment: .leading, spacing: Zoom.px(4)) {
      Label(label, systemImage: icon).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).lineLimit(1)
      Text(value).font(.scaled(16, weight: .medium)).monospacedDigit().foregroundStyle(Theme.foreground).lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .usageCard(padding: 12)
  }

  private var breakdown: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      HStack {
        heading("Breakdown")
        Spacer()
        Picker("Breakdown", selection: $byModel) {
          Text("Model").tag(true)
          Text(window.hourly ? "Hour" : "Day").tag(false)
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
      }
      if byModel { modelTable } else { periodTable }
    }
  }

  private var modelTable: some View {
    let models = tokens
      ? usage.models.sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.cost > $1.cost } : usage.models
    let value = { (model: UsageModelTotals) in tokens ? model.tokens : model.cost }
    let peak = models.map(value).max() ?? 0
    return Grid(alignment: .trailing, horizontalSpacing: Zoom.px(24), verticalSpacing: 0) {
      GridRow {
        Text("#").gridColumnAlignment(.leading)
        Text("Model").gridColumnAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        Text("Cost")
        Text("Share")
        Text("Tokens")
      }
      .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      .padding(.vertical, Zoom.px(8))
      Divider().gridCellUnsizedAxes(.horizontal)
      if models.isEmpty {
        Text("No activity in this window.").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
          .gridCellColumns(5).frame(maxWidth: .infinity).padding(.vertical, Zoom.px(20))
      }
      ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
        let share = tokens ? model.tokenShare : model.costUnknown ? nil : model.costShare
        GridRow {
          Text("\(index + 1)").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          VStack(alignment: .leading, spacing: Zoom.px(6)) {
            HStack(spacing: Zoom.px(8)) {
              ProviderMarkView(driver: UsageProvider.driver(model.provider)).frame(width: Zoom.px(13), height: Zoom.px(13))
              Text(model.model).foregroundStyle(Theme.foreground).lineLimit(1)
            }
            if peak > 0 && value(model) > 0 {
              Capsule().fill(UsageProvider.color(model.provider))
                .frame(width: max(Zoom.px(8), Zoom.px(192) * value(model) / peak), height: Zoom.px(2))
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          Group {
            if model.costUnknown {
              Text("Unpriced").foregroundStyle(Theme.mutedForeground)
            } else {
              Text(UsageFormat.usd(model.cost)).foregroundStyle(Theme.foreground)
            }
          }
          Text(share.map { UsageFormat.percent($0) } ?? "").foregroundStyle(Theme.mutedForeground)
          Text(UsageFormat.tokens(model.tokens)).foregroundStyle(Theme.mutedForeground)
        }
        .font(Theme.Text.sm).monospacedDigit()
        .padding(.vertical, Zoom.px(9))
        Divider().opacity(0.5).gridCellUnsizedAxes(.horizontal)
      }
    }
  }

  private var periodTable: some View {
    let providers = usage.activeProviders
    let periods = Array(usage.periods.reversed())
    return Grid(alignment: .trailing, horizontalSpacing: Zoom.px(20), verticalSpacing: 0) {
      GridRow {
        Text(window.hourly ? "Hour" : "Day").gridColumnAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        ForEach(providers, id: \.self) { Text(UsageProvider.label($0)) }
        Text("Total")
        Text("Tokens")
      }
      .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      .padding(.vertical, Zoom.px(8))
      Divider().gridCellUnsizedAxes(.horizontal)
      if periods.isEmpty {
        Text("No activity in this window.").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
          .gridCellColumns(providers.count + 3).frame(maxWidth: .infinity).padding(.vertical, Zoom.px(20))
      }
      ForEach(periods) { period in
        GridRow {
          Text(window.hourly ? period.date.formatted(.dateTime.hour()) : UsageFormat.dayShort(period.id))
            .foregroundStyle(Theme.foreground)
          ForEach(providers, id: \.self) { provider in
            Text(UsageFormat.usd(period.byProvider[provider]?.cost ?? 0)).foregroundStyle(Theme.mutedForeground)
          }
          Text(UsageFormat.usd(period.cost)).foregroundStyle(Theme.foreground)
          Text(UsageFormat.tokens(period.tokens)).foregroundStyle(Theme.mutedForeground)
        }
        .font(Theme.Text.sm).monospacedDigit()
        .padding(.vertical, Zoom.px(7))
        Divider().opacity(0.5).gridCellUnsizedAxes(.horizontal)
      }
    }
  }
}

/// Each provider is its own series measured from zero, as on the web: stacking
/// would hide a small provider under a large one.
private struct UsageChart: View, Equatable {
  struct Point: Equatable, Identifiable {
    let provider: String
    let date: Date
    let value: Double
    var id: String { "\(provider)|\(date.timeIntervalSince1970)" }
  }

  let series: [Point]
  let hourly: Bool
  let tokens: Bool

  static func series(_ usage: MergedUsage, window: UsageWindow, tokens: Bool) -> [Point] {
    let byDate = Dictionary(usage.periods.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
    return usage.activeProviders.flatMap { provider in
      window.periods.map { date in
        let split = byDate[date]?.byProvider[provider]
        return Point(provider: provider, date: date, value: (tokens ? split?.tokens : split?.cost) ?? 0)
      }
    }
  }

  var body: some View {
    Chart(series) { point in
      let color = UsageProvider.color(point.provider)
      AreaMark(
        x: .value("Time", point.date), y: .value("Value", point.value), series: .value("Provider", point.provider),
        stacking: .unstacked
      )
      .interpolationMethod(.monotone)
      .foregroundStyle(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
      LineMark(x: .value("Time", point.date), y: .value("Value", point.value), series: .value("Provider", point.provider))
        .interpolationMethod(.monotone)
        .foregroundStyle(color)
        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }
    .chartYAxis {
      AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine().foregroundStyle(Theme.border.opacity(0.6))
        AxisValueLabel {
          if let number = value.as(Double.self) {
            Text(number == 0 ? "0" : tokens ? UsageFormat.tokens(number) : UsageFormat.usd(number))
          }
        }
        .font(Theme.Text.xxs)
      }
    }
    .chartXAxis {
      AxisMarks(values: .automatic(desiredCount: hourly ? 6 : 5)) { _ in
        AxisValueLabel(format: hourly ? .dateTime.hour() : .dateTime.month(.abbreviated).day()).font(Theme.Text.xxs)
      }
    }
  }
}

private struct UsageShareBar: View {
  let label: String
  /// Label, value, and the foreground's opacity over the background.
  let segments: [(String, Double, Double)]
  let format: (Double) -> String
  var aside: String?

  var body: some View {
    let visible = segments.filter { $0.1 > 0 }
    let total = visible.map(\.1).reduce(0, +)
    if total > 0 {
      VStack(alignment: .leading, spacing: Zoom.px(10)) {
        HStack(alignment: .firstTextBaseline) {
          Text(label).font(.scaled(13, weight: .medium)).foregroundStyle(Theme.foreground)
          Spacer()
          if let aside { Text(aside).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground) }
        }
        GeometryReader { geometry in
          let gap = Zoom.px(2)
          let width = geometry.size.width - gap * CGFloat(visible.count - 1)
          HStack(spacing: gap) {
            ForEach(visible, id: \.0) { segment in
              Capsule()
                .fill(Theme.foreground.opacity(segment.2))
                .frame(width: max(Zoom.px(4), width * segment.1 / total))
                .help("\(segment.0) · \(format(segment.1)) · \(UsageFormat.percent(segment.1 / total))")
            }
          }
        }
        .frame(height: Zoom.px(8))
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Zoom.px(130)), alignment: .leading)], alignment: .leading, spacing: Zoom.px(4)) {
          ForEach(visible, id: \.0) { segment in
            HStack(spacing: Zoom.px(6)) {
              RoundedRectangle(cornerRadius: 2).fill(Theme.foreground.opacity(segment.2)).frame(width: Zoom.px(8), height: Zoom.px(8))
              Text(segment.0).foregroundStyle(Theme.mutedForeground)
              Text(format(segment.1)).foregroundStyle(Theme.foreground).monospacedDigit()
            }
            .font(Theme.Text.xs)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

// MARK: - Limits (UsageLimitsPooled.tsx)

private struct UsageLimitsSection: View {
  let presentations: [LimitPresentation]
  let hiddenDrivers: Set<String>
  let now: Date

  var body: some View {
    let accounts = UsageLimits.accounts(presentations).filter { !hiddenDrivers.contains($0.driver) }
    let pools = UsageLimits.pools(accounts, now: now)
    let notices = UsageLimits.notices(presentations)
    let links = UsageLimits.externalLinks(presentations)
    VStack(alignment: .leading, spacing: Zoom.px(32)) {
      if pools.isEmpty && notices.isEmpty && links.isEmpty {
        Text("No provider on the selected environments reports subscription limits.")
          .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      }
      ForEach(pools, id: \.driver) { pool in
        VStack(alignment: .leading, spacing: Zoom.px(12)) {
          HStack(spacing: Zoom.px(8)) {
            ProviderMarkView(driver: pool.driver).frame(width: Zoom.px(16), height: Zoom.px(16))
            Text(ProviderDriver.label(pool.driver) ?? pool.driver).font(.scaled(14, weight: .medium))
          }
          ForEach(UsageLimits.displayWindows(pool), id: \.id) { window in
            let details = pool.driver == "cursor" ? UsageLimits.cursorWindows.first { $0.id == window.id } : nil
            LimitWindowCard(
              window: window, color: UsageProvider.color(driver: pool.driver), now: now, label: details?.label,
              description: details?.description)
          }
        }
      }
      ForEach(links, id: \.url) { link in
        HStack(spacing: Zoom.px(12)) {
          VStack(alignment: .leading, spacing: Zoom.px(4)) {
            Text(link.label).font(.scaled(13, weight: .medium))
            if let message = link.message { Text(message).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground) }
          }
          Spacer()
          Button {
            if let url = URL(string: link.url) { NSWorkspace.shared.open(url) }
          } label: {
            Label("Manage usage", systemImage: "arrow.up.right.square")
          }
          .controlSize(.small)
        }
        .usageCard()
      }
      if !notices.isEmpty {
        Label {
          VStack(alignment: .leading, spacing: Zoom.px(4)) { ForEach(notices, id: \.self) { Text($0) } }
        } icon: {
          Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
        }
        .font(Theme.Text.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageCard(padding: 12)
      }
    }
  }
}

private struct LimitWindowCard: View {
  let window: LimitPoolWindow
  let color: Color
  let now: Date
  var label: String?
  var description: String?

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(12)) {
      HStack(spacing: Zoom.px(24)) {
        VStack(alignment: .leading, spacing: Zoom.px(4)) {
          Text(label ?? window.label).font(.scaled(13, weight: .medium)).foregroundStyle(Theme.foreground)
          HStack(alignment: .firstTextBaseline, spacing: Zoom.px(8)) {
            Text("\(window.remainingPercent)%").font(.scaled(30, weight: .semibold)).monospacedDigit()
            Text("left").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
            if let pace = window.pace {
              Image(systemName: pace.icon).font(.scaled(12)).foregroundStyle(Theme.mutedForeground).help(pace.label)
            }
          }
          if window.columns.count > 1, let next = window.resets.first(where: { $0.restoresPercent > 0 }) {
            Text("↻ +\(next.restoresPercent)%").font(.scaled(12, weight: .medium)).monospacedDigit()
          }
        }
        .frame(width: Zoom.px(176), alignment: .leading)
        HStack(spacing: Zoom.px(4)) {
          ForEach(window.columns, id: \.account.key) { column in
            if let member = column.member {
              LimitSegment(
                member: member, restores: window.resets.contains { $0.member.account.key == member.account.key },
                color: color, now: now, showName: window.columns.count > 1)
            } else {
              Color.clear.frame(maxWidth: .infinity)
            }
          }
        }
      }
      if let description { Text(description).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground) }
    }
    .usageCard()
  }
}

/// One account's bar: the remaining share, a tick where even spending would be,
/// and hatching for the quota the next reset restores.
private struct LimitSegment: View {
  let member: LimitPoolMember
  let restores: Bool
  let color: Color
  let now: Date
  let showName: Bool

  var body: some View {
    let window = member.window
    let remaining = window.remaining
    let pace = window.paceRemaining(now)
    let resetsIn = window.resetsIn(now)
    let credits = member.account.resetCredits ?? 0
    ZStack {
      GeometryReader { geometry in
        let width = geometry.size.width
        ZStack(alignment: .leading) {
          Theme.muted
          color.opacity(0.35).frame(width: width * CGFloat(remaining) / 100)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
          if remaining < 100 && restores && member.refillPercent > 0 {
            let hatched = width * min(CGFloat(100 - remaining), member.refillPercent) / 100
            Hatching().stroke(color.opacity(0.35), lineWidth: 1).frame(width: hatched).offset(x: width - hatched).clipped()
          }
          if let pace, width >= 6 {
            let x = min(max(width * CGFloat(pace) / 100, 3), width - 3)
            Theme.background.frame(width: 6).offset(x: x - 3)
            Capsule().fill(Theme.foreground).frame(width: 2).padding(.vertical, 2).offset(x: x - 1)
          }
        }
      }
      HStack(spacing: Zoom.px(6)) {
        if showName { Text(member.account.name).font(.scaled(12, weight: .medium)).lineLimit(1) }
        Text("\(remaining)%").font(.scaled(12, weight: .semibold)).monospacedDigit()
        Spacer(minLength: 0)
        if resetsIn != nil || credits > 0 {
          HStack(spacing: Zoom.px(4)) {
            if let resetsIn {
              if resetsIn.hasPrefix("resets in ") {
                Image(systemName: "arrow.clockwise")
                Text(resetsIn.dropFirst("resets in ".count))
              } else {
                Text(resetsIn)
              }
            }
            if resetsIn != nil && credits > 0 { Text("·").foregroundStyle(Theme.mutedForeground) }
            if credits > 0 {
              Image(systemName: "ticket")
              Text("\(credits)").fontWeight(.semibold)
            }
          }
          .font(.scaled(11)).monospacedDigit()
          .padding(.horizontal, Zoom.px(6)).padding(.vertical, Zoom.px(2))
          .background(Theme.background.opacity(0.85), in: RoundedRectangle(cornerRadius: Zoom.px(4)))
        }
      }
      .foregroundStyle(Theme.foreground)
      .padding(.horizontal, Zoom.px(8))
    }
    .frame(maxWidth: .infinity)
    .frame(height: Zoom.px(32))
    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    .help(tooltip(remaining: remaining, pace: pace, resetsIn: resetsIn, credits: credits))
  }

  private func tooltip(remaining: Int, pace: Int?, resetsIn: String?, credits: Int) -> String {
    let account = member.account
    var lines = [account.displayName ?? account.email ?? ProviderDriver.label(account.driver) ?? account.driver]
    if let plan = account.plan { lines.append("Plan: \(plan)") }
    let place = account.environments.isEmpty ? account.sourceLabel : account.environments.joined(separator: ", ")
    if let place { lines.append("\(account.environments.isEmpty ? "Via" : "Signed in"): \(place)") }
    lines.append("\(remaining)% left" + (pace.map { " · \($0)% of the window left" } ?? ""))
    if pace != nil { lines.append("The line is where even spending would be.") }
    if let resetsAt = member.window.resetsAt {
      lines.append("Resets \(resetsAt.formatted(date: .abbreviated, time: .shortened))" + (resetsIn.map { " · \($0)" } ?? ""))
    }
    if credits > 0 { lines.append("\(credits) reset \(credits == 1 ? "credit" : "credits") banked") }
    return lines.joined(separator: "\n")
  }
}

private struct Hatching: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    var x = rect.minX - rect.height
    while x < rect.maxX {
      path.move(to: CGPoint(x: x, y: rect.maxY))
      path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
      x += 5
    }
    return path
  }
}
