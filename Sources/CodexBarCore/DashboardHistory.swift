import Crypto
import Foundation

/// Shared, read-only history contract. Additional ledgers can supply datasets when their
/// Core readers land; v1 utilization files have no workspace identity or precise source.
public enum DashboardHistoryKind: String, Codable, CaseIterable, Sendable {
    case utilization
    case credits
    case resetCredits = "reset_credits"
}

public struct DashboardHistoryQuery: Sendable {
    public let provider: UsageProvider?
    public let from: Date?
    public let to: Date?
    public let accountKey: String?
    public let workspaceKey: String?
    public let series: String?
    public let kind: DashboardHistoryKind

    public enum ValidationError: Error {
        case invalidParameter
    }

    public init(parameters: [String: String]) throws {
        let provider = parameters["provider"]
        self.provider = provider.flatMap(UsageProvider.init(rawValue:))
        guard provider == nil || self.provider != nil else { throw ValidationError.invalidParameter }
        self.from = try Self.date(parameters["from"])
        self.to = try Self.date(parameters["to"])
        if let from = self.from, let to = self.to, from > to { throw ValidationError.invalidParameter }
        self.accountKey = parameters["accountKey"]
        self.workspaceKey = parameters["workspaceKey"]
        self.series = parameters["series"]
        guard let kind = DashboardHistoryKind(rawValue: parameters["kind"] ?? "utilization") else {
            throw ValidationError.invalidParameter
        }
        self.kind = kind
    }

    func contains(_ date: Date) -> Bool {
        (self.from.map { date >= $0 } ?? true) && (self.to.map { date <= $0 } ?? true)
    }

    private static func date(_ raw: String?) throws -> Date? {
        guard let raw else { return nil }
        // ISO8601DateFormatter accepts prefixes and normalizes out-of-range components.
        // Validate the entire calendar-date / timestamp spelling before using it to decode.
        let pattern = #"\A([0-9]{4})-([0-9]{2})-([0-9]{2})"# +
            #"(?:[Tt]([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.[0-9]+)?"# +
            #"([Zz]|[+-]([0-9]{2})(?::?([0-9]{2}))?))?\z"#
        let text = raw as NSString
        guard let match = try NSRegularExpression(pattern: pattern).firstMatch(
            in: raw, range: NSRange(location: 0, length: text.length))
        else { throw ValidationError.invalidParameter }
        func number(_ group: Int) -> Int {
            let range = match.range(at: group)
            return range.location == NSNotFound ? 0 : (Int(text.substring(with: range)) ?? 0)
        }
        let year = number(1)
        let month = number(2)
        let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let daysInMonth = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year > 0, (1...12).contains(month), (1...daysInMonth[month - 1]).contains(number(3)),
              (0...23).contains(number(4)), (0...59).contains(number(5)), (0...59).contains(number(6)),
              (0...23).contains(number(8)), (0...59).contains(number(9))
        else { throw ValidationError.invalidParameter }

        let formatter = ISO8601DateFormatter()
        // A date-only boundary is midnight UTC, inclusive, just like a timestamp boundary.
        let value = raw.count == 10 ? raw + "T00:00:00Z" : raw.uppercased()
        for options: ISO8601DateFormatter.Options in [
            [.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime],
        ] {
            formatter.formatOptions = options
            if let date = formatter.date(from: value) { return date }
        }
        throw ValidationError.invalidParameter
    }
}

public struct DashboardHistoryPayload: Encodable, Sendable {
    public let schemaVersion = 1
    public let identity = "redacted"
    public let datasets: [DashboardHistoryDataset]
}

public struct DashboardHistoryDataset: Encodable, Sendable {
    public let kind: DashboardHistoryKind
    public let available: Bool
    public let series: [DashboardUtilizationHistory]
}

public struct DashboardHistoryPoint: Encodable, Sendable {
    public let capturedAt: Date
    public let usedPercent: Double
    public let resetsAt: Date?
    public let source = "legacy"

    init(_ entry: PlanUtilizationHistoryEntry) {
        self.capturedAt = entry.capturedAt
        self.usedPercent = entry.usedPercent
        self.resetsAt = entry.resetsAt
    }
}

public struct DashboardHistoryResetChange: Encodable, Sendable {
    public let before: DashboardHistoryPoint
    public let after: DashboardHistoryPoint
}

public struct DashboardHistoryGap: Encodable, Sendable {
    public let from: Date
    public let to: Date
    public let gapSeconds: TimeInterval
    public let gapKind = "inferred"
}

public struct DashboardUtilizationHistory: Encodable, Sendable {
    public let provider: String
    public let accountKey: String?
    public let workspaceKey: String? = nil
    public let series: String
    public let windowMinutes: Int
    public let source = "legacy"
    public let legacy: Bool
    public let legacyHint: String?
    public let entries: [DashboardHistoryPoint]
    public let resetChanges: [DashboardHistoryResetChange]
    public let gaps: [DashboardHistoryGap]
}

public struct DashboardHistoryReader: Sendable {
    public let utilizationStore: PlanUtilizationHistoryStore

    public init(utilizationStore: PlanUtilizationHistoryStore = .defaultAppSupport()) {
        self.utilizationStore = utilizationStore
    }

    /// File loading only: never creates directories, migrates files, refreshes providers,
    /// consults credentials, or writes history. Reserved ledger kinds are explicitly unavailable.
    public func read(_ query: DashboardHistoryQuery) -> DashboardHistoryPayload {
        switch query.kind {
        case .utilization:
            let providers = self.utilizationStore.load()
            let series = providers.sorted { $0.key.rawValue < $1.key.rawValue }.flatMap { instanceID, buckets in
                self.histories(buckets, instanceID: instanceID, query: query)
            }
            return DashboardHistoryPayload(datasets: [
                DashboardHistoryDataset(kind: .utilization, available: true, series: series),
            ])
        case .credits, .resetCredits:
            // Integration point for CodexCreditsHistoryStore / CodexResetCreditHistoryStore.
            return DashboardHistoryPayload(datasets: [
                DashboardHistoryDataset(kind: query.kind, available: false, series: []),
            ])
        }
    }

    /// Domain-separated output keys hide even malformed/older raw identities. Filters accept
    /// these exact stable keys returned by this endpoint, never raw account identifiers.
    public static func accountKey(provider: String, storedKey: String) -> String {
        let digest = SHA256.hash(data: Data("codexbar-history-account-v1:\(provider):\(storedKey)".utf8))
        return "history-account-v1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private func histories(
        _ buckets: PlanUtilizationHistoryBuckets,
        instanceID: ProviderInstanceID,
        query: DashboardHistoryQuery) -> [DashboardUtilizationHistory]
    {
        // Only published provider IDs and pool names are suitable for the redacted wire surface.
        guard let provider = instanceID.firstPartyProvider,
              query.provider == nil || query.provider == provider,
              query.workspaceKey == nil
        else { return [] }
        let scopes: [(String?, [PlanUtilizationSeriesHistory])] = [(nil, buckets.unscoped)] +
            buckets.accounts.sorted { $0.key < $1.key }.map { (Optional($0.key), $0.value) }
        return scopes.flatMap { storedKey, histories in
            let accountKey = storedKey.map { Self.accountKey(provider: provider.rawValue, storedKey: $0) }
            guard query.accountKey == nil || query.accountKey == accountKey else {
                return [DashboardUtilizationHistory]()
            }
            let metadata = buckets.sessionEquivalentWindowPairIdentity(for: storedKey)
            return histories.compactMap { history in
                guard Self.publishedSeries.contains(history.name.rawValue),
                      query.series == nil || query.series == history.name.rawValue
                else { return nil }
                return Self.project(
                    history, provider: provider, accountKey: accountKey, metadata: metadata, query: query)
            }
        }
    }

    private static let publishedSeries: Set<String> = [
        "session", "weekly", "monthly", "opus", "antigravityGemini", "antigravityClaudeGPT",
        "antigravityClaudeGPTSession", "antigravityClaudeGPTWeekly",
        "cursorTotal", "cursorOwn", "cursorThirdParty", "cursorGrokBotStandalone", "cursorGrokBotShared",
    ]

    private static func project(
        _ history: PlanUtilizationSeriesHistory,
        provider: UsageProvider,
        accountKey: String?,
        metadata: String?,
        query: DashboardHistoryQuery) -> DashboardUtilizationHistory?
    {
        let entries = history.entries.filter(\.usedPercent.isFinite)
        let visible = entries.filter { query.contains($0.capturedAt) }
        var changes: [DashboardHistoryResetChange] = []
        var gaps: [DashboardHistoryGap] = []
        for (before, after) in zip(entries, entries.dropFirst()) {
            if query.contains(after.capturedAt),
               let oldReset = before.resetsAt, let newReset = after.resetsAt,
               abs(newReset.timeIntervalSince(oldReset)) >= 120
            {
                changes.append(.init(before: .init(before), after: .init(after)))
            }
            let interval = after.capturedAt.timeIntervalSince(before.capturedAt)
            // The App retains hourly samples even when refreshing faster. Two hours allows
            // normal scheduling jitter; v1 cannot distinguish offline time from failed probes.
            if interval > 7200,
               query.from.map({ after.capturedAt >= $0 }) ?? true,
               query.to.map({ before.capturedAt <= $0 }) ?? true
            {
                gaps.append(.init(from: before.capturedAt, to: after.capturedAt, gapSeconds: interval))
            }
        }
        guard !visible.isEmpty || !gaps.isEmpty else { return nil }
        let legacy = provider == .cursor && history.name == .weekly
        return DashboardUtilizationHistory(
            provider: provider.rawValue,
            accountKey: accountKey,
            series: history.name.rawValue,
            windowMinutes: history.windowMinutes,
            legacy: legacy,
            legacyHint: legacy && metadata?.contains("named:cursor-grok-bot") == true ? "cursor-grok-bot" : nil,
            entries: visible.map(DashboardHistoryPoint.init),
            resetChanges: changes,
            gaps: gaps)
    }
}
