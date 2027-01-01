import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct CodexCreditsHistoryStoreTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    @Test
    func `anonymous account and workspace scopes are independently isolated`() throws {
        try self.withStore { store in
            let first = try self.scope()
            let second = try self.scope(email: "other@example.com")
            let workspace = try self.scope(workspace: "Other private workspace")
            #expect(first == CodexCreditsHistoryStore.Scope(
                accountEmail: "  PERSON@EXAMPLE.COM ", workspaceID: " Private workspace "))
            #expect(CodexCreditsHistoryStore.Scope(accountEmail: "", workspaceID: "w") == nil)
            #expect(CodexCreditsHistoryStore.Scope(accountEmail: "a@b.com", workspaceID: nil) == nil)
            for (index, scope) in [first, second, workspace].enumerated() {
                try store.record(self.snapshot(Double(index), at: 0), scope: scope)
            }
            let document = try store.load()
            #expect(document.histories.count == 3)
            #expect(document.histories.map { $0.samples.first?.remaining } == [0, 1, 2])
            #expect(document.histories.allSatisfy { $0.samples.first?.delta == nil })
            let text = try String(contentsOf: store.fileURL, encoding: .utf8)
            for secret in [
                "person@example.com",
                "other@example.com",
                "Private workspace",
                "Other private workspace",
                "SECRET-TOKEN",
                "private title",
            ] {
                #expect(!text.lowercased().contains(secret.lowercased()))
            }
            #expect(first.accountKey == CodexHistoryOwnership.canonicalEmailHashKey(for: "person@example.com"))
        }
    }

    @Test
    func `deltas bridge failed reads without inventing zero and preserve confirmed zero`() throws {
        try self.withStore { store in
            let scope = try self.scope()
            for (time, value) in [100.0, 75, 0, 50, 0, 20].enumerated() {
                try store.record(self.snapshot(value, at: time, succeeded: time != 2), scope: scope)
            }
            let samples = try #require(store.load().histories.first?.samples)
            #expect(samples.map(\.remaining) == [100, 75, nil, 50, 0, 20])
            #expect(samples.map(\.delta) == [nil, -25, nil, -25, -50, 20])
            #expect(samples[2].balanceReadSucceeded == false)
        }
    }

    @Test
    func `unread initial balance and changed balance kind start without a delta`() throws {
        try self.withStore { store in
            let scope = try self.scope()
            try store.record(self.snapshot(0, at: 0, succeeded: false), scope: scope)
            try store.record(self.snapshot(50, at: 1), scope: scope)
            try store.record(self.snapshot(1000, at: 2, workspace: false), scope: scope)
            #expect(try store.load().histories[0].samples.allSatisfy { $0.delta == nil })
        }
    }

    @Test
    func `equal observations compact their time range including refreshed limit timestamps`() throws {
        try self.withStore { store in
            let scope = try self.scope()
            for time in 0..<100 {
                try store.record(self.snapshot(100, at: time), scope: scope)
            }
            try store.record(self.snapshot(10, at: 50), scope: scope)
            let samples = try #require(store.load().histories.first?.samples)
            #expect(samples.count == 1)
            #expect(samples[0].capturedAt == self.start)
            #expect(samples[0].lastObservedAt == self.start.addingTimeInterval(99))
            #expect(samples[0].source == "oauth")
            #expect(samples[0].balanceIsWorkspace)
            #expect(samples[0].codexMonthlyCreditsUsed == 12)
            #expect(samples[0].codexCreditLimit?.used == 10)
            #expect(samples[0].codexCreditLimit?.limit == 100)
            #expect(samples[0].codexCreditLimit?.remaining == 90)
            #expect(samples[0].codexCreditLimit?.remainingPercent == 90)
            #expect(samples[0].codexCreditLimit?.resetsAt == self.start.addingTimeInterval(86400))
            try store.record(self.snapshot(80, at: 100), scope: scope)
            try store.record(self.snapshot(80, at: 101), scope: scope)
            let changed = try store.load().histories[0].samples
            #expect(changed.count == 2)
            #expect(changed[1].delta == -20)
            #expect(changed[1].capturedAt == self.start.addingTimeInterval(100))
            #expect(changed[1].lastObservedAt == self.start.addingTimeInterval(101))
        }
    }

    @Test
    func `round trip and optional service day extension survive subsequent writes`() throws {
        try self.withStore { store in
            let scope = try self.scope()
            try store.record(self.snapshot(100, at: 0), scope: scope)
            let document = try store.load()
            #expect(try JSONDecoder().decode(
                CodexCreditsHistoryStore.Document.self, from: JSONEncoder().encode(document)) == document)
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL))
                as? [String: Any])
            var histories = try #require(json["histories"] as? [[String: Any]])
            histories[0]["creditEvents"] = [["serviceDay": "2027-01-01", "service": "codex", "creditsUsed": 5]]
            json["histories"] = histories
            try JSONSerialization.data(withJSONObject: json).write(to: store.fileURL)
            try store.record(self.snapshot(80, at: 1), scope: scope)
            let reloaded = try CodexCreditsHistoryStore(fileURL: store.fileURL).load()
            #expect(reloaded.histories[0].creditEvents?.first?.creditsUsed == 5)
            #expect(reloaded.histories[0].samples.last?.delta == -20)
        }
    }

    @Test
    func `atomic writes are private before publication and leave old bytes intact on failure`() throws {
        try self.withStore { store in
            let scope = try self.scope()
            try store.record(self.snapshot(100, at: 0), scope: scope)
            let original = try Data(contentsOf: store.fileURL)
            enum Failure: Error { case injected }
            let failBeforePublish: @Sendable (URL) throws -> Void = { staged in
                let mode = try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int
                #expect(mode == 0o600)
                #expect(try Data(contentsOf: store.fileURL) == original)
                throw Failure.injected
            }
            CredentialFileWriter.$beforePublishForTesting.withValue(failBeforePublish) {
                #expect(throws: Failure.self) {
                    try store.record(self.snapshot(80, at: 1), scope: scope)
                }
            }
            #expect(try Data(contentsOf: store.fileURL) == original)
            try store.record(self.snapshot(80, at: 1), scope: scope)
            #expect(try store.load().histories[0].samples.last?.delta == -20)
            let mode = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            let files = try FileManager.default
                .contentsOfDirectory(atPath: store.fileURL.deletingLastPathComponent().path)
            #expect(!files.contains { $0.hasPrefix(".codexbar-staged-") })
        }
    }

    @Test
    func `readers do not create files and corrupt or future documents are never overwritten`() throws {
        try self.withStore { store in
            #expect(try store.load().histories.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
            for text in ["broken", "{\"schemaVersion\":2,\"histories\":[]}"] {
                try Data(text.utf8).write(to: store.fileURL)
                #expect(throws: (any Error).self) { try store.record(self.snapshot(1, at: 0), scope: self.scope()) }
                #expect(try String(contentsOf: store.fileURL, encoding: .utf8) == text)
            }
        }
    }

    private func withStore(_ body: (CodexCreditsHistoryStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(CodexCreditsHistoryStore(fileURL: directory.appendingPathComponent("credits.json")))
    }

    private func scope(email: String = "person@example.com", workspace: String = "Private workspace") throws
        -> CodexCreditsHistoryStore.Scope
    {
        try #require(CodexCreditsHistoryStore.Scope(accountEmail: email, workspaceID: workspace))
    }

    private func snapshot(_ balance: Double, at time: Int, succeeded: Bool = true, workspace: Bool = true)
        -> CreditsSnapshot
    {
        let date = self.start.addingTimeInterval(Double(time))
        return CreditsSnapshot(
            remaining: balance,
            events: [CreditEvent(date: date, service: "SECRET-TOKEN", creditsUsed: 1)],
            updatedAt: date,
            codexCreditLimit: .init(
                title: "private title",
                used: 10,
                limit: 100,
                remainingPercent: 90,
                resetsAt: self.start.addingTimeInterval(86400),
                updatedAt: date),
            codexMonthlyCreditsUsed: 12,
            balanceReadSucceeded: succeeded,
            balanceIsWorkspace: workspace)
    }
}
