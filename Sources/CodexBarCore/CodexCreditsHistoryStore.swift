import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// OAuth observations only. The desktop app is the writer; other clients may call `load()`.
public struct CodexCreditsHistoryStore: Sendable {
    public struct Scope: Codable, Equatable, Sendable {
        public let accountKey: String
        public let workspaceKey: String

        /// Missing workspace proof is deliberately not folded into an email-only bucket.
        public init?(accountEmail: String?, workspaceID: String?) {
            guard let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !email.isEmpty,
                  let workspace = ManagedCodexAccount.normalizeWorkspaceAccountID(workspaceID),
                  !workspace.isEmpty else { return nil }
            self.accountKey = "codex:v1:email-hash:\(Self.hash(email))"
            self.workspaceKey = "codex:v1:workspace-hash:\(Self.hash(workspace))"
        }

        private static func hash(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Keep only numeric limit metadata, never provider-supplied titles or identity text.
    public struct CreditLimit: Codable, Equatable, Sendable {
        public let used: Double
        public let limit: Double
        public let remaining: Double
        public let remainingPercent: Double
        public let resetsAt: Date?

        init(_ snapshot: CodexCreditLimitSnapshot) {
            self.used = snapshot.used
            self.limit = snapshot.limit
            self.remaining = snapshot.remaining
            self.remainingPercent = snapshot.remainingPercent
            self.resetsAt = snapshot.resetsAt
        }
    }

    public struct Sample: Codable, Equatable, Sendable {
        /// Beginning and end of a run of equal observations.
        public let capturedAt: Date
        public var lastObservedAt: Date
        public let remaining: Double?
        public let balanceReadSucceeded: Bool
        public let balanceIsWorkspace: Bool
        public let codexMonthlyCreditsUsed: Double?
        public let codexCreditLimit: CreditLimit?
        public let source: String
        /// New minus previous valid balance: negative is consumption, positive is a net addition.
        /// It is not a transaction ledger and cannot distinguish simultaneous spend and top-ups.
        public var delta: Double?

        init(_ snapshot: CreditsSnapshot) {
            self.capturedAt = snapshot.updatedAt
            self.lastObservedAt = snapshot.updatedAt
            self.balanceReadSucceeded = snapshot.balanceReadSucceeded && snapshot.remaining.isFinite
            self.remaining = self.balanceReadSucceeded ? snapshot.remaining : nil
            self.balanceIsWorkspace = snapshot.balanceIsWorkspace
            self.codexMonthlyCreditsUsed = snapshot.codexMonthlyCreditsUsed
            self.codexCreditLimit = snapshot.codexCreditLimit.map(CreditLimit.init)
            self.source = "oauth"
            self.delta = nil
        }

        func hasSameObservation(as other: Self) -> Bool {
            self.remaining == other.remaining && self.balanceReadSucceeded == other.balanceReadSucceeded &&
                self.balanceIsWorkspace == other.balanceIsWorkspace &&
                self.codexMonthlyCreditsUsed == other.codexMonthlyCreditsUsed &&
                self.codexCreditLimit == other.codexCreditLimit && self.source == other.source
        }
    }

    /// Reserved Phase 2 service/day totals, separate from refresh-level balance deltas.
    public struct CreditEvent: Codable, Equatable, Sendable {
        public let serviceDay: String
        public let service: String
        public let creditsUsed: Double
    }

    public struct History: Codable, Equatable, Sendable {
        public let scope: Scope
        public var samples: [Sample]
        public var creditEvents: [CreditEvent]?
    }

    public struct Document: Codable, Equatable, Sendable {
        public var schemaVersion: Int = 1
        public var histories: [History] = []

        public init() {}
    }

    public let fileURL: URL

    public init(fileURL: URL = Self.defaultURL()) {
        self.fileURL = fileURL
    }

    public static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/com.steipete.codexbar/history/codex-credits.json")
    }

    /// Read-only: no directory creation, permission repair or migration on the CLI path.
    public func load() throws -> Document {
        guard FileManager.default.fileExists(atPath: self.fileURL.path) else { return Document() }
        let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: self.fileURL))
        guard document.schemaVersion == 1 else { throw StoreError.unsupportedSchema }
        return document
    }

    /// Serialize read/modify/replace across store instances; corrupt/newer files fail closed.
    public func record(_ snapshot: CreditsSnapshot, scope: Scope) throws {
        try PrivateFileWriteLock.withLock(for: self.fileURL) {
            var document = try self.load()
            let index: Int
            if let existing = document.histories.firstIndex(where: { $0.scope == scope }) {
                index = existing
            } else {
                index = document.histories.count
                document.histories.append(History(scope: scope, samples: [], creditEvents: nil))
            }
            var sample = Sample(snapshot)
            var samples = document.histories[index].samples
            if let last = samples.last {
                // Replayed/cached or out-of-order results must not rewrite the observed timeline.
                guard sample.capturedAt > last.lastObservedAt else { return }
                if last.hasSameObservation(as: sample) {
                    samples[samples.count - 1].lastObservedAt = sample.capturedAt
                    document.histories[index].samples = samples
                    try self.save(document)
                    return
                }
            }
            if let remaining = sample.remaining,
               let previous = samples.last(where: { $0.balanceReadSucceeded }),
               previous.balanceIsWorkspace == sample.balanceIsWorkspace,
               let previousRemaining = previous.remaining
            {
                sample.delta = remaining - previousRemaining
            }
            samples.append(sample)
            document.histories[index].samples = samples
            try self.save(document)
        }
    }

    private func save(_ document: Document) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try CredentialFileWriter.writePrivate(encoder.encode(document), to: self.fileURL)
    }

    private enum StoreError: Error {
        case unsupportedSchema
    }
}
