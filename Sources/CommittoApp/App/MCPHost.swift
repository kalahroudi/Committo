import AppKit
import CommittoCore

/// Runs what the MCP server needs from the app: the prompt that approves a destructive agent call (reached by the
/// `committo mcp` process over a local socket) and, when switched on in Settings → MCP, the localhost HTTP transport.
@MainActor
final class MCPHost {
    static let shared = MCPHost()
    private var confirmListener: MCPConfirmChannel.Listener?
    private var http: MCPHTTPListener?
    private(set) var httpError: String?

    func start() {
        let l = MCPConfirmChannel.Listener { await MCPHost.prompt($0) }
        if l.start() { confirmListener = l }
        applyHTTP()
    }

    /// Starts or stops the HTTP listener to match the saved setting.
    func applyHTTP() {
        http?.stop(); http = nil; httpError = nil
        let s = MCPHTTPSettings.load()
        guard s.enabled else { return }
        let l = MCPHTTPListener(gateway: MCPHTTPGateway(server: MCPServer(confirmer: { await MCPHost.prompt($0) })), port: s.port)
        do { try l.start(); http = l } catch { httpError = error.localizedDescription }
    }

    /// Deny is the default button; the dialog closes itself after 55 s, just before the channel gives up.
    static func prompt(_ r: ConfirmRequest) async -> Bool {
        await MainActor.run {
            let a = NSAlert()
            a.alertStyle = .critical
            a.messageText = "Let \(r.client) run “\(r.tool)”?"
            a.informativeText = "This is a destructive action and may lose work or change the remote.\n\n\(r.summary)"
            a.addButton(withTitle: "Deny"); a.addButton(withTitle: "Allow once")
            NSApp.activate(ignoringOtherApps: true)
            let t = Timer(timeInterval: 55, repeats: false) { _ in NSApp.stopModal(withCode: .alertFirstButtonReturn) }
            RunLoop.main.add(t, forMode: .common)
            defer { t.invalidate() }
            return a.runModal() == .alertSecondButtonReturn
        }
    }
}
