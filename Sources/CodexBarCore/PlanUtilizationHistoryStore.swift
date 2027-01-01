import Foundation

public struct PlanUtilizationSeriesName: RawRepresentable, Hashable, Codable, ExpressibleByStringLiteral, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: StringLiteralType) {
        self.rawValue = value
    }

    public static let session: Self = "session"
    public static let weekly: Self = "weekly"
    public static let monthly: Self = "monthly"
    public static let opus: Self = "opus"
    public static let antigravityGemini: Self = "antigravityGemini"
    public static let antigravityClaudeGPT: Self = "antigravityClaudeGPT"
    public static let antigravityClaudeGPTSession: Self = "antigravityClaudeGPTSession"
    public static let antigravityClaudeGPTWeekly: Self = "antigravityClaudeGPTWeekly"

    public var isQuotaObservation: Bool {
        self == .antigravityGemini || self == .antigravityClaudeGPT
    }

    public var isAntigravityStructuredSecondary: Bool {
        self == .antigravityClaudeGPTSession || self == .antigravityClaudeGPTWeekly
    }

    public func canonicalWindowMinutes(_ windowMinutes: Int) -> Int {
        switch self {
        case .session where (295...305).contains(windowMinutes),
             .antigravityClaudeGPTSession where (295...305).contains(windowMinutes):
            300
        case .weekly where (10070...10090).contains(windowMinutes),
             .antigravityClaudeGPTWeekly where (10070...10090).contains(windowMinutes):
            10080
        default:
            windowMinutes
        }
    }
}

public struct PlanUtilizationHistoryEntry: Codable, Equatable, Hashable, Sendable {
    public let capturedAt: Date
    public let usedPercent: Double
    public let resetsAt: Date?

    public init(capturedAt: Date, usedPercent: Double, resetsAt: Date?) {
        self.capturedAt = capturedAt
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    public static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.capturedAt != rhs.capturedAt {
            return lhs.capturedAt < rhs.capturedAt
        }
        if lhs.usedPercent != rhs.usedPercent {
            return lhs.usedPercent < rhs.usedPercent
        }
        let lhsReset = lhs.resetsAt?.timeIntervalSince1970 ?? Date.distantPast.timeIntervalSince1970
        let rhsReset = rhs.resetsAt?.timeIntervalSince1970 ?? Date.distantPast.timeIntervalSince1970
        return lhsReset < rhsReset
    }
}

public struct PlanUtilizationSeriesHistory: Codable, Equatable, Sendable {
    public let name: PlanUtilizationSeriesName
    public let windowMinutes: Int
    public let entries: [PlanUtilizationHistoryEntry]

    /// Zero is reserved for observed quota samples with no advertised reset cadence.
    public var hasSupportedCadence: Bool {
        self.windowMinutes > 0 || (self.windowMinutes == 0 && self.name.isQuotaObservation)
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case windowMinutes
        case entries
    }

    public init(name: PlanUtilizationSeriesName, windowMinutes: Int, entries: [PlanUtilizationHistoryEntry]) {
        self.name = name
        self.windowMinutes = windowMinutes
        self.entries = entries.sorted(by: PlanUtilizationHistoryEntry.precedes)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(PlanUtilizationSeriesName.self, forKey: .name)
        let windowMinutes = try container.decode(Int.self, forKey: .windowMinutes)
        let entries = try container.decode([PlanUtilizationHistoryEntry].self, forKey: .entries)
        self.init(name: name, windowMinutes: windowMinutes, entries: entries)
    }

    public var latestCapturedAt: Date? {
        self.entries.last?.capturedAt
    }

    public static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.windowMinutes != rhs.windowMinutes {
            return lhs.windowMinutes < rhs.windowMinutes
        }
        return lhs.name.rawValue < rhs.name.rawValue
    }
}

public struct PlanUtilizationHistoryBuckets: Equatable, Sendable {
    public var preferredAccountKey: String?
    public var unscoped: [PlanUtilizationSeriesHistory] = []
    public var accounts: [String: [PlanUtilizationSeriesHistory]] = [:]
    public var sessionEquivalentWindowPairIdentities: [String: String] = [:]

    public init(
        preferredAccountKey: String? = nil,
        unscoped: [PlanUtilizationSeriesHistory] = [],
        accounts: [String: [PlanUtilizationSeriesHistory]] = [:],
        sessionEquivalentWindowPairIdentities: [String: String] = [:])
    {
        self.preferredAccountKey = preferredAccountKey
        self.unscoped = unscoped
        self.accounts = accounts
        self.sessionEquivalentWindowPairIdentities = sessionEquivalentWindowPairIdentities
    }

    private static let unscopedIdentityKey = "__codexbar_unscoped__"
    private static let invalidatedIdentity = "__codexbar_invalidated__"

    public func histories(for accountKey: String?) -> [PlanUtilizationSeriesHistory] {
        guard let accountKey, !accountKey.isEmpty else { return self.unscoped }
        return self.accounts[accountKey] ?? []
    }

    public mutating func setHistories(_ histories: [PlanUtilizationSeriesHistory], for accountKey: String?) {
        let sorted = histories.sorted(by: PlanUtilizationSeriesHistory.precedes)
        guard let accountKey, !accountKey.isEmpty else {
            self.unscoped = sorted
            return
        }
        if sorted.isEmpty {
            self.accounts.removeValue(forKey: accountKey)
        } else {
            self.accounts[accountKey] = sorted
        }
    }

    public func sessionEquivalentWindowPairIdentity(for accountKey: String?) -> String? {
        self.sessionEquivalentWindowPairIdentities[Self.identityKey(for: accountKey)]
    }

    public mutating func setSessionEquivalentWindowPairIdentity(_ identity: String?, for accountKey: String?) {
        let key = Self.identityKey(for: accountKey)
        if let identity {
            self.sessionEquivalentWindowPairIdentities[key] = identity
        } else {
            self.sessionEquivalentWindowPairIdentities.removeValue(forKey: key)
        }
    }

    public mutating func invalidateSessionEquivalentWindowPairIdentity(for accountKey: String?) {
        self.sessionEquivalentWindowPairIdentities[Self.identityKey(for: accountKey)] = Self.invalidatedIdentity
    }

    public mutating func moveSessionEquivalentWindowPairIdentity(
        from sourceAccountKey: String?,
        to targetAccountKey: String?)
    {
        let sourceKey = Self.identityKey(for: sourceAccountKey)
        let targetKey = Self.identityKey(for: targetAccountKey)
        guard sourceKey != targetKey,
              let sourceIdentity = self.sessionEquivalentWindowPairIdentities[sourceKey]
        else {
            return
        }

        if let targetIdentity = self.sessionEquivalentWindowPairIdentities[targetKey],
           targetIdentity != sourceIdentity
        {
            self.sessionEquivalentWindowPairIdentities[targetKey] = Self.invalidatedIdentity
        } else {
            self.sessionEquivalentWindowPairIdentities[targetKey] = sourceIdentity
        }
        self.sessionEquivalentWindowPairIdentities.removeValue(forKey: sourceKey)
    }

    public var isEmpty: Bool {
        self.unscoped.isEmpty && self.accounts.values.allSatisfy(\.isEmpty)
    }

    private static func identityKey(for accountKey: String?) -> String {
        guard let accountKey, !accountKey.isEmpty else { return self.unscopedIdentityKey }
        return accountKey
    }
}

package struct ProviderHistoryDocument: Codable, Sendable {
    let version: Int
    let preferredAccountKey: String?
    let unscoped: [PlanUtilizationSeriesHistory]
    let accounts: [String: [PlanUtilizationSeriesHistory]]
    let sessionEquivalentWindowPairIdentities: [String: String]

    package init(
        version: Int,
        preferredAccountKey: String?,
        unscoped: [PlanUtilizationSeriesHistory],
        accounts: [String: [PlanUtilizationSeriesHistory]],
        sessionEquivalentWindowPairIdentities: [String: String])
    {
        self.version = version
        self.preferredAccountKey = preferredAccountKey
        self.unscoped = unscoped
        self.accounts = accounts
        self.sessionEquivalentWindowPairIdentities = sessionEquivalentWindowPairIdentities
    }
}

public struct PlanUtilizationHistoryStore: Sendable {
    package static let providerSchemaVersion = 1

    public let directoryURL: URL?

    public init(directoryURL: URL? = Self.defaultDirectoryURL()) {
        self.directoryURL = directoryURL
    }

    public static func defaultAppSupport() -> Self {
        Self()
    }

    /// Loads the persisted histories on a utility-priority detached task.
    ///
    /// The on-disk decode is synchronous I/O + JSON parsing that can take
    /// ~150 ms for mature two-year histories and must not run on the app
    /// startup main thread. The returned dictionary is safe to apply on the
    /// main actor once decoding completes.
    public func loadAsync() async -> [ProviderInstanceID: PlanUtilizationHistoryBuckets] {
        await Task.detached(priority: .utility) { self.load() }.value
    }

    public func load() -> [ProviderInstanceID: PlanUtilizationHistoryBuckets] {
        guard let directoryURL = self.directoryURL,
              let fileURLs = try? FileManager.default.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: nil)
        else { return [:] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var output: [ProviderInstanceID: PlanUtilizationHistoryBuckets] = [:]

        for fileURL in fileURLs where fileURL.pathExtension == "json" {
            guard let instanceID = ProviderInstanceID(rawValue: fileURL.deletingPathExtension().lastPathComponent)
            else { continue }
            guard let data = try? Data(contentsOf: fileURL),
                  let decoded = try? decoder.decode(ProviderHistoryDocument.self, from: data)
            else {
                continue
            }

            output[instanceID] = Self.decodeProvider(decoded)
        }

        return output
    }

    private static func decodeProvider(_ providerHistory: ProviderHistoryDocument) -> PlanUtilizationHistoryBuckets {
        PlanUtilizationHistoryBuckets(
            preferredAccountKey: providerHistory.preferredAccountKey,
            unscoped: self.sortedHistories(providerHistory.unscoped),
            accounts: self.sortedAccounts(providerHistory.accounts),
            sessionEquivalentWindowPairIdentities: providerHistory.sessionEquivalentWindowPairIdentities)
    }

    package static func sortedAccounts(
        _ accounts: [String: [PlanUtilizationSeriesHistory]]) -> [String: [PlanUtilizationSeriesHistory]]
    {
        Dictionary(
            uniqueKeysWithValues: accounts.compactMap { accountKey, histories in
                let sorted = Self.sortedHistories(histories)
                guard !sorted.isEmpty else { return nil }
                return (accountKey, sorted)
            })
    }

    package static func sortedHistories(_ histories: [PlanUtilizationSeriesHistory]) -> [PlanUtilizationSeriesHistory] {
        histories.filter { $0.hasSupportedCadence && !$0.entries.isEmpty }
            .sorted(by: PlanUtilizationSeriesHistory.precedes)
    }

    public static func defaultDirectoryURL() -> URL? {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = root.appendingPathComponent("com.steipete.codexbar", isDirectory: true)
        return dir.appendingPathComponent("history", isDirectory: true)
    }
}

extension ProviderHistoryDocument {
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == PlanUtilizationHistoryStore.providerSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: "Unsupported provider history schema version \(version)")
        }
        self.version = version
        self.preferredAccountKey = try container.decodeIfPresent(String.self, forKey: .preferredAccountKey)
        self.unscoped = try container.decode([PlanUtilizationSeriesHistory].self, forKey: .unscoped)
        self.accounts = try container.decode([String: [PlanUtilizationSeriesHistory]].self, forKey: .accounts)
        self.sessionEquivalentWindowPairIdentities = try container.decodeIfPresent(
            [String: String].self,
            forKey: .sessionEquivalentWindowPairIdentities) ?? [:]
    }
}
