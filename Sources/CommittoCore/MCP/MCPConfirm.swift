import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: In-app confirmation (SPEC §11.2)

/// What the person is asked to approve.
public struct ConfirmRequest: Codable, Equatable, Sendable {
    public var client: String, tool: String, summary: String
    public init(client: String, tool: String, summary: String) { self.client = String(client.prefix(80)); self.tool = String(tool.prefix(80)); self.summary = String(summary.prefix(600)) }
}

/// Asks a human. Returns false for anything but a clear yes.
public typealias MCPConfirmer = @Sendable (ConfirmRequest) async -> Bool

/// The request/response channel between the `committo mcp` process and the running app: a Unix socket in the support folder.
/// The client sends one JSON line and reads one JSON line (`{"allow":true}`). No app listening, a timeout, a bad reply: all mean no.
public enum MCPConfirmChannel {
    public static let defaultTimeout: TimeInterval = 60
    static let maxLine = 8 * 1024
    /// `sockaddr_un.sun_path` holds 104 bytes on macOS.
    static let maxPath = 100

    public static var defaultPath: String { RepoStore.supportDirectory.appendingPathComponent("mcp-confirm.sock").path }

    private static func address(_ path: String) -> (sockaddr_un, socklen_t)? {
        var a = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxPath else { return nil }
        #if canImport(Darwin)
        a.sun_family = sa_family_t(AF_UNIX)
        #else
        a.sun_family = sa_family_t(AF_UNIX)
        #endif
        withUnsafeMutableBytes(of: &a.sun_path) { buf in for (i, b) in bytes.enumerated() { buf[i] = b }; buf[bytes.count] = 0 }
        return (a, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
    private static func makeSocket() -> Int32 {
        #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        #if canImport(Darwin)
        if fd >= 0 { var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        #endif
        return fd
    }
    private static func setTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        // tv_usec is Int32 on Darwin and Int on Linux.
        var tv = timeval(tv_sec: .init(seconds), tv_usec: .init((seconds - seconds.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
    private static func sendAll(_ fd: Int32, _ data: Data) {
        #if canImport(Glibc)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count { let n = send(fd, raw.baseAddress! + off, raw.count - off, flags); if n <= 0 { return }; off += n }
        }
    }
    /// Reads up to a newline or `maxLine` bytes.
    private static func readLine(_ fd: Int32) -> Data? {
        var out = Data(), byte: UInt8 = 0
        while out.count < maxLine {
            let n = read(fd, &byte, 1)
            if n <= 0 { return out.isEmpty ? nil : out }
            if byte == 0x0A { return out }
            out.append(byte)
        }
        return nil
    }

    /// Client side. Blocks on a background queue, never on the caller's executor. False on any failure.
    public static func ask(_ req: ConfirmRequest, path: String = defaultPath, timeout: TimeInterval = defaultTimeout) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { c.resume(returning: askSync(req, path: path, timeout: timeout)) }
        }
    }
    static func askSync(_ req: ConfirmRequest, path: String, timeout: TimeInterval) -> Bool {
        guard let (addr, len) = address(path), let line = try? JSONEncoder().encode(req) else { return false }
        let fd = makeSocket(); guard fd >= 0 else { return false }
        defer { close(fd) }
        setTimeout(fd, timeout + 3)   // the app enforces `timeout`; this only stops a stuck peer
        var a = addr
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) } }
        guard ok == 0 else { return false }
        sendAll(fd, line + Data("\n".utf8))
        guard let reply = readLine(fd), let o = JSONValue.parse(String(decoding: reply, as: UTF8.self)) else { return false }
        return o["allow"]?.bool == true
    }

    /// App side. `decide` shows the prompt and returns the answer; it is cut off after `timeout`.
    public final class Listener: @unchecked Sendable {
        private let path: String, timeout: TimeInterval, decide: MCPConfirmer
        private let fd = Locked<Int32>(-1)
        public init(path: String = MCPConfirmChannel.defaultPath, timeout: TimeInterval = MCPConfirmChannel.defaultTimeout, decide: @escaping MCPConfirmer) {
            self.path = path; self.timeout = timeout; self.decide = decide
        }
        public func start() -> Bool {
            guard let (addr, len) = MCPConfirmChannel.address(path) else { return false }
            unlink(path)
            let s = MCPConfirmChannel.makeSocket(); guard s >= 0 else { return false }
            var a = addr
            let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) } }
            guard bound == 0, listen(s, 8) == 0 else { close(s); return false }
            chmod(path, 0o600)
            fd.withLock { $0 = s }
            DispatchQueue.global().async { [self] in
                while true {
                    let c = accept(s, nil, nil)
                    if c < 0 { if fd.value < 0 { return }; continue }
                    DispatchQueue.global().async { self.serve(c) }
                }
            }
            return true
        }
        public func stop() {
            let s = fd.withLock { let v = $0; $0 = -1; return v }
            if s >= 0 { shutdown(s, Int32(SHUT_RDWR)); close(s); unlink(path) }
        }
        private func serve(_ c: Int32) {
            defer { close(c) }
            MCPConfirmChannel.setTimeout(c, 5)
            guard let line = MCPConfirmChannel.readLine(c), let req = try? JSONDecoder().decode(ConfirmRequest.self, from: line) else {
                MCPConfirmChannel.sendAll(c, Data("{\"allow\":false}\n".utf8)); return
            }
            let sem = DispatchSemaphore(value: 0), answer = Locked(false)
            let task = Task { let r = await decide(req); answer.withLock { $0 = r }; sem.signal() }
            // After a timeout the answer is never read: a late or cancelled `decide` can still write a yes.
            var allow = false
            if sem.wait(timeout: .now() + timeout) == .timedOut { task.cancel() } else { allow = answer.value }
            MCPConfirmChannel.sendAll(c, Data("{\"allow\":\(allow)}\n".utf8))
        }
    }
}
