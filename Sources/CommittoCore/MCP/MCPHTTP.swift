import Foundation
#if canImport(Network)
import Network
#endif

// MARK: Streamable HTTP transport (SPEC §11.4)

/// The parts of an HTTP request the gateway needs. Parsed by hand so hostile input is bounded and testable without sockets.
struct HTTPHead: Equatable {
    var method: String, path: String, headers: [String: String], length: Int
    enum Failure: Error, Equatable { case incomplete, malformed, tooLarge }
    static let maxHead = 16 * 1024

    /// `length` is the head's byte count including the blank line.
    static func parse(_ data: Data) -> Result<HTTPHead, Failure> {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return .failure(data.count > maxHead ? .tooLarge : .incomplete) }
        guard sep.lowerBound <= maxHead, let text = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return .failure(.malformed) }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard first.count == 3, first[2].hasPrefix("HTTP/1."), first[0].allSatisfy({ $0.isASCII && $0.isUppercase }) else { return .failure(.malformed) }
        var h: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let i = l.firstIndex(of: ":"), i != l.startIndex else { return .failure(.malformed) }
            let k = l[..<i].lowercased()
            guard !k.contains(" ") else { return .failure(.malformed) }
            if h[k] != nil, k == "content-length" || k == "authorization" || k == "host" { return .failure(.malformed) }   // duplicates of these are request-smuggling shaped
            h[k] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        return .success(HTTPHead(method: String(first[0]), path: String(first[1]), headers: h, length: sep.upperBound))
    }
}

/// Localhost-only MCP over HTTP: `POST /mcp` with one JSON-RPC message, a bearer token, and a `Host` / `Origin` that is loopback.
/// Replies are plain JSON (no SSE stream): `GET` answers 405 as the spec allows. A session is created at `initialize`
/// and named in `Mcp-Session-Id`; a per-agent token pins the identity, so such a client cannot claim another agent's scope.
public final class MCPHTTPGateway: Sendable {
    public static let maxBody = MCPServer.maxMessageBytes
    static let maxSessions = 64
    public struct Response: Sendable, Equatable {
        public var status: Int, headers: [String: String] = [:], body = Data()
    }

    let server: MCPServer
    private let token: @Sendable () -> String
    private let agents: @Sendable () -> AgentScopes
    private let agentToken: @Sendable (String) -> String?
    private let sessions = Locked<[(id: String, session: MCPSession)]>([])

    public init(server: MCPServer, token: @escaping @Sendable () -> String = { MCPTokens.httpToken() },
                agents: @escaping @Sendable () -> AgentScopes = { MCPAgentStore.shared.load() },
                agentToken: @escaping @Sendable (String) -> String? = { MCPTokens.agentToken($0) }) {
        self.server = server; self.token = token; self.agents = agents; self.agentToken = agentToken
    }

    static func isLoopbackHost(_ hostport: String) -> Bool {
        var h = hostport.lowercased()
        if h.hasPrefix("[") { guard let e = h.firstIndex(of: "]") else { return false }; h = String(h[h.startIndex...e]) }
        else if let c = h.firstIndex(of: ":") { h = String(h[..<c]) }
        return ["localhost", "127.0.0.1", "[::1]"].contains(h)
    }
    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let u = URLComponents(string: origin), u.scheme == "http" || u.scheme == "https", let host = u.host else { return false }
        return ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
    }

    private func json(_ status: Int, _ message: String, code: Int = -32600) -> Response {
        Response(status: status, headers: ["Content-Type": "application/json"], body: Data(MCPServer.error(.null, code, message).serialized().utf8))
    }

    /// Who the bearer token proves: `.some(nil)` the shared token, `.some(name)` an agent's own token, `.none` not valid.
    func authenticate(_ header: String?) -> String?? {
        guard let header, header.hasPrefix("Bearer ") else { return .none }
        let given = String(header.dropFirst(7))
        var result: String?? = .none
        // Check everything so timing does not say which token matched.
        if MCPTokens.equal(given, token()) { result = .some(nil) }
        for s in agents().scopes where s.hasToken { if let t = agentToken(s.name), MCPTokens.equal(given, t) { result = .some(s.name) } }
        return result
    }

    public func respond(method: String, path: String, headers h: [String: String], body: Data) async -> Response {
        let p = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard p == "/mcp" else { return json(404, "Not found") }
        guard let host = h["host"], Self.isLoopbackHost(host) else { return json(403, "Forbidden: Host must be localhost") }
        if let o = h["origin"], !Self.isLoopbackOrigin(o) { return json(403, "Forbidden: cross-origin requests are refused") }
        guard let pin = authenticate(h["authorization"]) else {
            var r = json(401, "Unauthorized: bearer token required"); r.headers["WWW-Authenticate"] = "Bearer realm=\"committo\""; return r
        }
        switch method {
        case "POST": break
        case "DELETE":
            guard let sid = h["mcp-session-id"] else { return json(400, "Mcp-Session-Id required") }
            let gone = sessions.withLock { s -> Bool in let n = s.count; s.removeAll { $0.id == sid && $0.session.pinnedAgent == pin }; return s.count < n }
            return gone ? Response(status: 204) : json(404, "Unknown session")
        default:
            var r = json(405, "Method not allowed"); r.headers["Allow"] = "POST, DELETE"; return r
        }
        guard (h["content-type"] ?? "").lowercased().hasPrefix("application/json") else { return json(415, "Content-Type must be application/json") }
        guard !body.isEmpty else { return json(400, "Empty body") }
        guard body.count <= Self.maxBody else { return json(413, "Message too large (max \(Self.maxBody) bytes)") }
        guard let text = String(data: body, encoding: .utf8) else { return json(400, "Body is not UTF-8", code: -32700) }

        var session: MCPSession
        var newID: String? = nil
        if let sid = h["mcp-session-id"] {
            guard let found = sessions.withLock({ $0.first { $0.id == sid && $0.session.pinnedAgent == pin }?.session }) else { return json(404, "Unknown session") }
            session = found
        } else {
            session = MCPSession(via: "http", pinnedAgent: pin)
            if text.contains("\"initialize\"") { newID = MCPTokens.generate() }
        }
        guard let reply = await server.handleLine(text, session: session) else { return Response(status: 202) }
        var r = Response(status: 200, headers: ["Content-Type": "application/json"], body: Data(reply.utf8))
        if let newID, reply.contains("\"result\"") {
            sessions.withLock { s in s.append((newID, session)); if s.count > Self.maxSessions { s.removeFirst(s.count - Self.maxSessions) } }
            r.headers["Mcp-Session-Id"] = newID
        }
        return r
    }

    public var sessionCount: Int { sessions.value.count }
}

#if canImport(Network)
/// Binds 127.0.0.1 only and feeds the gateway. Reads at most a 16 KB head and `maxBody` bytes of body, and gives up after 20 s.
public final class MCPHTTPListener: Sendable {
    private let gateway: MCPHTTPGateway, port: UInt16
    private let listener = Locked<NWListener?>(nil)
    private let queue = DispatchQueue(label: "committo.mcp-http")

    public init(gateway: MCPHTTPGateway, port: UInt16) { self.gateway = gateway; self.port = port }

    public func start() throws {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw ProviderError(message: "Invalid port") }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: p)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [self] c in c.start(queue: queue); serve(c); queue.asyncAfter(deadline: .now() + 20) { c.cancel() } }
        // Binding is asynchronous: wait for the outcome, so a taken port is an error and not a silent no-op.
        let settled = DispatchSemaphore(value: 0), failure = Locked<NWError?>(nil)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: settled.signal()
            case .failed(let e), .waiting(let e): failure.withLock { $0 = e }; settled.signal()
            default: break
            }
        }
        l.start(queue: queue)
        let timedOut = settled.wait(timeout: .now() + 5) == .timedOut
        if timedOut || failure.value != nil {
            l.cancel()
            throw ProviderError(message: "Could not listen on 127.0.0.1:\(port): \(failure.value?.localizedDescription ?? "timed out"). Another Committo may already be serving it.")
        }
        listener.withLock { $0 = l }
    }
    public func stop() { listener.withLock { $0?.cancel(); $0 = nil } }

    private func reply(_ c: NWConnection, _ r: MCPHTTPGateway.Response) {
        let reason = [200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 411: "Length Required", 413: "Payload Too Large", 415: "Unsupported Media Type"][r.status] ?? "Error"
        var head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        c.send(content: Data((head + "\r\n").utf8) + r.body, completion: .contentProcessed { _ in c.cancel() })
    }
    private func fail(_ c: NWConnection, _ status: Int) { reply(c, MCPHTTPGateway.Response(status: status)) }

    private func serve(_ c: NWConnection, buffer: Data = Data()) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, err in
            var buf = buffer; if let data { buf.append(data) }
            switch HTTPHead.parse(buf) {
            case .failure(.incomplete): if done || err != nil { c.cancel() } else { serve(c, buffer: buf) }
            case .failure: fail(c, 400)
            case .success(let head):
                if head.headers["transfer-encoding"] != nil { return fail(c, 411) }
                guard let len = Int(head.headers["content-length"] ?? "0"), len >= 0 else { return fail(c, 400) }
                if len > MCPHTTPGateway.maxBody { return fail(c, 413) }
                if buf.count - head.length < len { if done || err != nil { c.cancel() } else { serve(c, buffer: buf) }; return }
                let body = Data(buf[head.length..<(head.length + len)])
                Task { reply(c, await gateway.respond(method: head.method, path: head.path, headers: head.headers, body: body)) }
            }
        }
    }
}
#endif
