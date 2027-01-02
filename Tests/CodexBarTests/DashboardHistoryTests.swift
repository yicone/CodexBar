import CodexBarCore
import Foundation
import Testing
@testable import CodexBarCLI

struct DashboardHistoryTests {
    @Test(arguments: ["from", "to"], DashboardHistoryDateTestCases.invalid)
    func `Core rejects invalid complete ISO calendar boundaries`(parameter: String, value: String) {
        #expect(throws: DashboardHistoryQuery.ValidationError.self) {
            try DashboardHistoryQuery(parameters: [parameter: value])
        }
    }

    @Test
    func `Core preserves valid calendar dates fractional seconds and timezone boundaries`() throws {
        for parameter in ["from", "to"] {
            for (value, expected) in DashboardHistoryDateTestCases.valid {
                let query = try DashboardHistoryQuery(parameters: [parameter: value])
                let date = try #require(parameter == "from" ? query.from : query.to)
                #expect(abs(date.timeIntervalSince1970 - expected) < 0.000001)
            }
        }
    }

    @Test
    func `Core decodes literal v1 and tolerates missing optional metadata without writing`() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let data = Data("""
        {"version":1,"unscoped":[{"name":"weekly","windowMinutes":10080,"entries":[
          {"capturedAt":"2027-01-01T00:00:00Z","usedPercent":42,"resetsAt":"2027-01-07T00:00:00Z"}
        ]}],"accounts":{}}
        """.utf8)
        try data.write(to: fixture.root.appendingPathComponent("cursor.json"))
        let loaded = PlanUtilizationHistoryStore(directoryURL: fixture.root).load()
        #expect(loaded[.cursor]?.unscoped.first?.entries.first?.usedPercent == 42)
        let series = try #require(fixture.read().datasets.first?.series.first)
        #expect(series.source == "legacy")
        #expect(series.entries.first?.source == "legacy")
        #expect(series.legacy)
        #expect(series.legacyHint == nil)
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent("cursor.json")) == data)
    }

    @Test
    func `all filters isolate provider account series and inclusive ISO date boundaries`() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        try fixture.populate()
        let all = try fixture.read().datasets[0].series
        #expect(Set(all.map(\.provider)) == ["codex", "cursor"])
        let scoped = try #require(all.first { $0.provider == "cursor" && $0.series == "weekly" })
        let key = try #require(scoped.accountKey)
        #expect(key == DashboardHistoryReader.accountKey(provider: "cursor", storedKey: HistoryFixture.rawAccount))
        #expect(key != DashboardHistoryReader.accountKey(provider: "codex", storedKey: HistoryFixture.rawAccount))
        let selected = try fixture.read([
            "provider": "cursor", "accountKey": key, "series": "weekly",
            "from": "2027-01-01T01:00:00.000Z", "to": "2027-01-01T02:00:00+00:00",
        ]).datasets[0].series
        #expect(selected.count == 1)
        #expect(selected.first?.entries.map(\.usedPercent) == [30, 40])
        #expect(selected.first?.legacyHint == "cursor-grok-bot")
        #expect(try fixture.read(["from": "2027-01-01", "to": "2027-01-01"]).datasets[0]
            .series.flatMap(\.entries).allSatisfy { $0.capturedAt == HistoryFixture.start })
        for parameters in [
            ["provider": "claude"], ["accountKey": "missing"], ["accountKey": HistoryFixture.rawAccount],
            ["workspaceKey": "opaque-workspace"], ["series": "missing"], ["from": "2028-01-01"],
        ] {
            #expect(try fixture.read(parameters).datasets[0].series.isEmpty)
        }
    }

    @Test
    func `reset changes use two minute threshold and inferred gaps tolerate hourly sampling`() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        try fixture.populate()
        let series = try #require(fixture.read(["provider": "cursor", "series": "weekly"])
            .datasets[0].series.first)
        #expect(series.resetChanges.count == 1)
        let change = try #require(series.resetChanges.first)
        #expect(change.before.usedPercent == 30)
        #expect(change.after.usedPercent == 40)
        #expect(try change.after.resetsAt?.timeIntervalSince(#require(change.before.resetsAt)) == 120)
        #expect(series.gaps.count == 1)
        #expect(series.gaps.first?.gapKind == "inferred")
        #expect(series.gaps.first?.gapSeconds == 10800)
        // Keep predecessor context at the date boundary, and gaps crossing a range with no samples.
        let boundary = try fixture.read([
            "provider": "cursor", "series": "weekly", "from": "2027-01-01T02:00:00Z",
            "to": "2027-01-01T02:00:00Z",
        ]).datasets[0].series
        #expect(boundary.first?.resetChanges.count == 1)
        let gapOnly = try fixture.read([
            "provider": "cursor", "series": "weekly", "from": "2027-01-01T03:00:00Z",
            "to": "2027-01-01T04:00:00Z",
        ]).datasets[0].series
        #expect(gapOnly.first?.entries.isEmpty == true)
        #expect(gapOnly.first?.gaps.count == 1)
    }

    @Test
    func `legacy weekly and all five future Cursor pools remain distinct and metadata is scoped`() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let names = [
            "weekly",
            "cursorTotal",
            "cursorOwn",
            "cursorThirdParty",
            "cursorGrokBotStandalone",
            "cursorGrokBotShared",
        ]
        try fixture.write(
            provider: "cursor",
            unscoped: names.map {
                HistoryFixture.series($0, entries: [HistoryFixture.point(0, 20)])
            },
            accounts: ["other": [HistoryFixture.series("weekly", entries: [HistoryFixture.point(0, 10)])]],
            identities: ["other": "named:cursor-grok-bot"])
        let all = try fixture.read().datasets[0].series
        #expect(all.count == 7)
        #expect(all.filter(\.legacy).count == 2)
        #expect(all.first { $0.accountKey == nil && $0.series == "weekly" }?.legacyHint == nil)
        #expect(all.filter { $0.series != "weekly" }.allSatisfy { !$0.legacy && $0.legacyHint == nil })
    }

    @Test
    func `malformed unsupported and additional ledger files fail soft and reads never create directories`() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        for (name, json) in [
            ("codex", "{broken"), ("cursor", "{\"version\":999,\"unscoped\":[],\"accounts\":{}}"),
            ("codex-credits", "{\"version\":1,\"balances\":[]}"),
        ] {
            try Data(json.utf8).write(to: fixture.root.appendingPathComponent(name + ".json"))
        }
        #expect(try fixture.read().datasets[0].series.isEmpty)
        let missing = fixture.root.appendingPathComponent("missing")
        let reader = DashboardHistoryReader(utilizationStore: PlanUtilizationHistoryStore(directoryURL: missing))
        #expect(try reader.read(DashboardHistoryQuery(parameters: [:])).datasets[0].series.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        for kind in ["credits", "reset_credits"] {
            let dataset = try fixture.read(["kind": kind]).datasets[0]
            #expect(dataset.kind.rawValue == kind)
            #expect(!dataset.available)
            #expect(dataset.series.isEmpty)
        }
    }

    @Test
    func `route authenticates before parsing and keeps all responses out of caches`() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        try fixture.populate()
        let original = try fixture.files()
        let modificationDates = try fixture.modificationDates()
        let runtime = fixture.runtime()
        for authorization in [nil, "Bearer wrong"] as [String?] {
            let response = await Self.request(runtime, authorization: authorization, query: ["from": "bad"])
            #expect(response.status == .unauthorized)
            #expect(Self.noStore(response))
            #expect(response.extraHeaders.contains { $0.0 == "WWW-Authenticate" && $0.1 == "Bearer" })
        }
        let response = await Self.request(runtime)
        #expect(response.status == .ok)
        #expect(Self.noStore(response))
        let body = try #require(String(data: response.body, encoding: .utf8))
        #expect(body.contains("redacted"))
        for sensitive in [
            HistoryFixture.rawAccount,
            "person@example.test",
            "fixture-token",
            "Secret Workspace",
            "metadata-secret",
        ] {
            #expect(!body.contains(sensitive))
        }
        let object = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        let second = await Self.request(runtime)
        #expect(try (JSONSerialization.jsonObject(with: second.body) as? NSDictionary)
            == (JSONSerialization.jsonObject(with: response.body) as? NSDictionary))
        #expect(try fixture.modificationDates() == modificationDates)
        // Fresh disk changes are visible immediately, without response-cache reuse.
        try fixture.write(provider: "codex", unscoped: [], accounts: [:])
        let fresh = await Self.request(runtime)
        let freshObject = try #require(JSONSerialization.jsonObject(with: fresh.body) as? [String: Any])
        #expect((freshObject as NSDictionary) != (object as NSDictionary))
        try fixture.populate()
        for parameters in [
            ["from": "bad"], ["to": "bad"], ["from": "2028-01-01", "to": "2027-01-01"],
            ["provider": "secret@example.test"], ["kind": "unknown"],
        ] {
            let rejected = await Self.request(runtime, query: parameters)
            #expect(rejected.status == .badRequest)
            #expect(Self.noStore(rejected))
            #expect(!(String(data: rejected.body, encoding: .utf8) ?? "").contains("secret@example.test"))
        }
        let post = await Self.request(runtime, method: "POST")
        #expect(post.status == .methodNotAllowed)
        #expect(Self.noStore(post))
        #expect(try fixture.files() == original)
        await runtime.cache.operations.shutdown()
        await runtime.providerOperations.shutdown()
        await runtime.costOperations.shutdown()
    }

    @Test
    func `route applies filters and remains redacted even with full identity configured`() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        try fixture.populate()
        let runtime = fixture.runtime(identity: .full)
        let key = DashboardHistoryReader.accountKey(provider: "cursor", storedKey: HistoryFixture.rawAccount)
        let response = await Self.request(runtime, query: [
            "provider": "cursor", "accountKey": key, "series": "weekly",
            "from": "2027-01-01T01:00:00Z", "to": "2027-01-01T02:00:00Z",
        ])
        #expect(response.status == .ok)
        let object = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(object["identity"] as? String == "redacted")
        let datasets = try #require(object["datasets"] as? [[String: Any]])
        let series = try #require(datasets.first?["series"] as? [[String: Any]])
        #expect(series.count == 1)
        #expect(series.first?["accountKey"] as? String == key)
        let entries = try #require(series.first?["entries"] as? [[String: Any]])
        #expect(entries.map { $0["usedPercent"] as? Double } == [30, 40])
        let unconfigured = await Self.request(fixture.runtime(bearer: nil))
        #expect(unconfigured.status == .unauthorized)
        #expect(Self.noStore(unconfigured))
        await runtime.cache.operations.shutdown()
        await runtime.providerOperations.shutdown()
        await runtime.costOperations.shutdown()
    }

    private static func noStore(_ response: CLILocalHTTPResponse) -> Bool {
        response.extraHeaders.contains { $0.0 == "Cache-Control" && $0.1 == "no-store" }
    }

    private static func request(
        _ runtime: ServeRuntime,
        authorization: String? = "Bearer fixture-token",
        query: [String: String] = [:],
        method: String = "GET") async -> CLILocalHTTPResponse
    {
        await CodexBarCLI.handleServeRequest(CLILocalHTTPRequest(
            method: method,
            target: "/dashboard/v1/history",
            host: "localhost",
            path: "/dashboard/v1/history",
            queryItems: query,
            authorization: authorization), runtime: runtime)
    }
}

private struct HistoryFixture {
    static let rawAccount = "person@example.test:Secret Workspace:fixture-token"
    static let start = Date(timeIntervalSince1970: 1_798_761_600)
    let root: URL

    init() throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: self.root) }

    static func point(_ hours: Double, _ used: Double, resetShift: Double = 0) -> PlanUtilizationHistoryEntry {
        .init(
            capturedAt: self.start.addingTimeInterval(hours * 3600),
            usedPercent: used,
            resetsAt: self.start.addingTimeInterval(86400 + resetShift))
    }

    static func series(_ name: String, entries: [PlanUtilizationHistoryEntry]) -> PlanUtilizationSeriesHistory {
        .init(name: .init(rawValue: name), windowMinutes: 10080, entries: entries)
    }

    func populate() throws {
        let entries = [
            Self.point(5, 50, resetShift: 239),
            Self.point(2, 40, resetShift: 239),
            Self.point(0, 20),
            Self.point(1, 30, resetShift: 119),
        ]
        try self.write(
            provider: "cursor",
            unscoped: [],
            accounts: [
                Self.rawAccount: [
                    Self.series("weekly", entries: entries),
                    Self.series("cursorOwn", entries: entries),
                    Self.series("metadata-secret", entries: entries),
                ],
                "other": [Self.series("monthly", entries: [Self.point(0, 5)])],
            ], identities: [Self.rawAccount: "metadata-secret:named:cursor-grok-bot"])
        try self.write(
            provider: "codex",
            unscoped: [Self.series("session", entries: [Self.point(0, 10)])],
            accounts: [:])
    }

    func write(
        provider: String,
        unscoped: [PlanUtilizationSeriesHistory],
        accounts: [String: [PlanUtilizationSeriesHistory]],
        identities: [String: String] = [:]) throws
    {
        struct Document: Encodable {
            let version = 1
            let preferredAccountKey = HistoryFixture.rawAccount
            let unscoped: [PlanUtilizationSeriesHistory]
            let accounts: [String: [PlanUtilizationSeriesHistory]]
            let sessionEquivalentWindowPairIdentities: [String: String]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Document(
            unscoped: unscoped,
            accounts: accounts,
            sessionEquivalentWindowPairIdentities: identities))
            .write(to: self.root.appendingPathComponent(provider + ".json"))
    }

    func read(_ parameters: [String: String] = [:]) throws -> DashboardHistoryPayload {
        let reader = DashboardHistoryReader(utilizationStore: PlanUtilizationHistoryStore(directoryURL: self.root))
        return try reader.read(DashboardHistoryQuery(parameters: parameters))
    }

    func files() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: self.root.path).map {
            try ($0, Data(contentsOf: self.root.appendingPathComponent($0)))
        })
    }

    func modificationDates() throws -> [String: Date] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: self.root.path).map {
            let attributes = try FileManager.default.attributesOfItem(atPath: self.root.appendingPathComponent($0).path)
            return try ($0, #require(attributes[.modificationDate] as? Date))
        })
    }

    func runtime(bearer: String? = "fixture-token", identity: DashboardIdentityMode = .redacted) -> ServeRuntime {
        ServeRuntime(
            configStore: testConfigStore(suiteName: "HistoryFixture-\(UUID().uuidString)"),
            cache: CLIServeResponseCache(),
            providerOperations: CLIServeOperationCoordinator(),
            costOperations: CLIServeOperationCoordinator(),
            refreshInterval: 60,
            requestTimeout: 5,
            healthVersion: "fixture",
            dashboardAuth: CLIServeDashboardAuth(bearer: bearer),
            dashboardIdentityMode: identity,
            bindHost: "127.0.0.1",
            historyReader: DashboardHistoryReader(utilizationStore: PlanUtilizationHistoryStore(directoryURL: self
                    .root)))
    }
}

/// Shared inputs for Core validation and real HTTP history-route regressions.
enum DashboardHistoryDateTestCases {
    static let invalid: [String] = [
        "2027-02-30",
        "2027-02-29",
        "1900-02-29",
        "2100-02-29",
        "2027-04-31",
        "2027-00-01",
        "2027-13-01",
        "2027-01-00",
        "2027-01-32",
        "2027-1-01",
        "2027-01-1",
        "2027-01-01T00:00:00Zjunk",
        "2027-01-01T00:00:00Z\n",
        "2027-01-01T00:00:00Z ",
        " 2027-01-01",
        "2027-02-30T12:00:00Z",
        "2027-01-01T24:00:00Z",
        "2027-01-01T00:60:00Z",
        "2027-01-01T00:00:60Z",
        "2027-01-01T00:00:00+24:00",
        "2027-01-01T00:00:00+05:60",
        "2027-01-01T00:00:00+05:30junk",
        "2027-01-01T00:00:00.Z",
        "2027-01-01T00:00:00",
        "2027-01-01T00:00",
        "2027-01-01Z",
    ]

    static let valid: [(String, TimeInterval)] = [
        ("2027-01-01", 1_798_761_600.0),
        ("2027-01-01T00:00:00Z", 1_798_761_600.0),
        ("2027-01-01t00:00:00z", 1_798_761_600.0),
        ("2027-01-01T05:30:00+05:30", 1_798_761_600.0),
        ("2027-01-01T05:30:00+0530", 1_798_761_600.0),
        ("2027-01-01T05:00:00+05", 1_798_761_600.0),
        ("2026-12-31T17:00:00-07:00", 1_798_761_600.0),
        ("2027-01-01T00:00:00.125Z", 1_798_761_600.125),
        ("2028-02-29", 1_835_395_200.0),
        ("2000-02-29T12:34:56.500-03:30", 951_840_296.5),
        ("2027-04-30T23:59:59+14:00", 1_809_079_199.0),
    ]
}
