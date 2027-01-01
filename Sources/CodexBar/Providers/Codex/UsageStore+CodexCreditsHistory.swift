import CodexBarCore
import Foundation

extension UsageStore {
    /// Persist only the fresh OAuth payload, never preserved display credits or browser enrichment.
    func recordCodexCreditsHistory(result: ProviderFetchResult, owner: CodexAccountScopedRefreshGuard?) {
        guard result.strategyKind == .oauth, let credits = result.credits else { return }
        self.recordCodexCreditsHistory(credits: credits, owner: owner)
    }

    func recordCodexCreditsHistory(credits: CreditsSnapshot, owner: CodexAccountScopedRefreshGuard?) {
        guard let store = self.codexCreditsHistoryStore,
              let owner, case let .providerAccount(workspaceID) = owner.identity,
              let scope = CodexCreditsHistoryStore.Scope(accountEmail: owner.accountKey, workspaceID: workspaceID)
        else { return }
        do {
            try store.record(credits, scope: scope)
        } catch {
            // Do not include identity, provider text, paths or file contents in diagnostics.
            CodexBarLog.logger("codex-credits-history").error("Could not persist Codex credits history")
        }
    }
}
