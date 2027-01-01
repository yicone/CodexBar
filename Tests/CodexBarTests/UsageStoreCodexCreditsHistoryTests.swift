import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
extension CodexAccountScopedRefreshTests {
    @Test
    func `single account OAuth usage and standalone credits refresh retain fresh observations`() async throws {
        let directory = CodexCredentialFixtures.root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = CodexCreditsHistoryStore(fileURL: directory.appendingPathComponent("credits.json"))
        let settings = self.makeSettingsStore(suite: "credits-history-single")
        settings.refreshFrequency = .manual
        settings.codexCookieSource = .off
        settings._test_liveSystemCodexAccount = self.liveAccount(
            email: "person@example.com", identity: .providerAccount(id: "workspace-one"))
        let store = self.makeUsageStore(settings: settings, codexCreditsHistoryStore: history)
        self.installCreditsHistoryProvider(on: store)

        await store.refreshProvider(.codex, allowDisabled: true)
        #expect(try history.load().histories.count == 1)
        #expect(try history.load().histories[0].samples[0].remaining == 100)
        let previousObservation = try history.load().histories[0].samples[0].lastObservedAt
        await store.refreshCreditsIfNeeded()
        #expect(try history.load().histories[0].samples.count == 1)
        #expect(try history.load().histories[0].samples[0].lastObservedAt >
            previousObservation)
    }

    @Test
    func `multi account OAuth refresh records both workspaces for one email`() async throws {
        let directory = CodexCredentialFixtures.root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = CodexCreditsHistoryStore(fileURL: directory.appendingPathComponent("credits.json"))
        let settings = self.makeSettingsStore(suite: "credits-history-multiple")
        settings.refreshFrequency = .manual
        settings.multiAccountMenuLayout = .stacked
        settings.codexCookieSource = .off
        let accounts = try ["workspace-one", "workspace-two"].map { workspace in
            try self.makeManagedCodexWeeklyPublicationAccount(
                id: UUID(),
                email: "person@example.com",
                workspaceID: workspace,
                workspaceLabel: "Private \(workspace)",
                homeURL: directory.appendingPathComponent(workspace))
        }
        let accountURL = try self.makeManagedAccountStoreURL(accounts: accounts)
        defer { try? FileManager.default.removeItem(at: accountURL) }
        settings._test_managedCodexAccountStoreURL = accountURL
        settings.codexActiveSource = .managedAccount(id: accounts[0].id)
        let store = self.makeUsageStore(settings: settings, codexCreditsHistoryStore: history)
        self.installCreditsHistoryProvider(on: store)

        await store.refreshCodexVisibleAccountsForMenu()

        let histories = try history.load().histories
        #expect(histories.count == 2)
        #expect(Set(histories.map(\.scope.accountKey)).count == 1)
        #expect(Set(histories.map(\.scope.workspaceKey)).count == 2)
        #expect(histories.allSatisfy { $0.samples.count == 1 && $0.samples[0].remaining == 100 })
    }

    @Test
    func `CLI results and unresolved workspaces do not produce OAuth history`() throws {
        let directory = CodexCredentialFixtures.root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = CodexCreditsHistoryStore(fileURL: directory.appendingPathComponent("credits.json"))
        let settings = self.makeSettingsStore(suite: "credits-history-no-owner")
        let store = self.makeUsageStore(settings: settings, codexCreditsHistoryStore: history)
        let result = ProviderFetchResult(
            usage: self.codexSnapshot(email: "person@example.com", usedPercent: 10),
            credits: self.credits(remaining: 100),
            dashboard: nil,
            sourceLabel: "cli",
            strategyID: "test",
            strategyKind: .cli)
        store.recordCodexCreditsHistory(result: result, owner: CodexAccountScopedRefreshGuard(
            source: .liveSystem,
            identity: .providerAccount(id: "workspace-one"),
            accountKey: "person@example.com"))
        store.recordCodexCreditsHistory(credits: self.credits(remaining: 100), owner: CodexAccountScopedRefreshGuard(
            source: .liveSystem,
            identity: .emailOnly(normalizedEmail: "person@example.com"),
            accountKey: "person@example.com"))
        #expect(try history.load().histories.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: history.fileURL.path))
    }

    private func installCreditsHistoryProvider(on store: UsageStore) {
        let base = store.providerSpecs[.codex]!
        let descriptor = base.descriptor
        store.providerSpecs[.codex] = ProviderSpec(
            style: base.style,
            isEnabled: base.isEnabled,
            descriptor: ProviderDescriptor(
                id: .codex,
                metadata: descriptor.metadata,
                branding: descriptor.branding,
                tokenCost: descriptor.tokenCost,
                fetchPlan: ProviderFetchPlan(
                    sourceModes: [.auto, .oauth],
                    pipeline: ProviderFetchPipeline { _ in [CreditsHistoryFetchStrategy()] }),
                cli: descriptor.cli),
            makeFetchContext: base.makeFetchContext)
        store._test_codexResetCreditsFetcherOverride = { _ in nil }
    }
}

private struct CreditsHistoryFetchStrategy: ProviderFetchStrategy {
    let id = "credits-history-test"
    let kind: ProviderFetchKind = .oauth

    func isAvailable(_: ProviderFetchContext) async -> Bool { true }

    func fetch(_: ProviderFetchContext) async throws -> ProviderFetchResult {
        let date = Date()
        return self.makeResult(
            usage: CodexAccountTestFixtures.usage(
                usedPercent: 10,
                updatedAt: date,
                identity: CodexAccountTestFixtures.identity(email: "person@example.com", loginMethod: "Pro")),
            credits: CreditsSnapshot(remaining: 100, events: [], updatedAt: date, balanceIsWorkspace: true),
            sourceLabel: "oauth")
    }

    func shouldFallback(on _: Error, context _: ProviderFetchContext) -> Bool { false }
}
