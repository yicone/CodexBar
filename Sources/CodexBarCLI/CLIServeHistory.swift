import CodexBarCore
import Foundation

extension CodexBarCLI {
    static func serveDashboardHistoryRoute(
        _ request: CLILocalHTTPRequest,
        runtime: ServeRuntime) async -> CLILocalHTTPResponse
    {
        guard runtime.dashboardAuth.authorize(request) else { return serveUnauthorizedResponse() }
        let query: DashboardHistoryQuery
        do {
            query = try DashboardHistoryQuery(parameters: request.queryItems)
        } catch {
            return Self.addingNoStore(Self.serveError(status: .badRequest, message: "Invalid history query."))
        }
        let reader = runtime.historyReader
        let payload = await Task.detached(priority: .utility) { reader.read(query) }.value
        return Self.addingNoStore(Self.serveJSON(payload))
    }
}
