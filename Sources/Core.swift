import Foundation
import Network

// MARK: - Names, ports, files

enum App {
    static let name = "WARP 猫猫"
    static let version = "1.0.0"
    static let bundleID = "io.github.warp-cat"
}

enum Ports {
    /// sing-box mixed (HTTP + SOCKS5) proxy; the system proxy points here.
    static let proxy: UInt16 = 7890
    /// usque's SOCKS5 server; sing-box forwards to it.
    static let socks: UInt16 = 1080
    /// Local relay to a backup WARP entry (optionally splitting the ClientHello).
    static let relay: UInt16 = 18443
}

enum Paths {
    static var data: URL {
        if let o = ProcessInfo.processInfo.environment["WARPCAT_DATA"], !o.isEmpty { return URL(fileURLWithPath: o) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WarpCat")
    }
    static var helpers: URL {
        if let o = ProcessInfo.processInfo.environment["WARPCAT_HELPERS"], !o.isEmpty { return URL(fileURLWithPath: o) }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
    }
    static var usque: URL { helpers.appendingPathComponent("usque") }
    static var singBox: URL { helpers.appendingPathComponent("sing-box") }
    static func file(_ name: String) -> URL { data.appendingPathComponent(name) }
    static var account: URL { file("account.json") }
}

struct UserError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

// MARK: - Settings

struct Settings: Codable, Equatable {
    var sni: String = Defaults.sni
    var autoConnect: Bool = false

    static func load() -> Settings {
        guard let data = try? Data(contentsOf: Paths.file("settings.json")),
              let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }
    func save() {
        try? FileManager.default.createDirectory(at: Paths.data, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Paths.file("settings.json"), options: .atomic) }
    }
}

enum Defaults {
    static let sni = "www.cloudflare.com"
    /// 伪装域名 that reached WARP in the reference project (warp-masque-bypass).
    static let sniCandidates = ["www.cloudflare.com", "cloudflareaccess.com", "www.bing.com"]
}

enum Domain {
    /// Cleans up what people type: full-width letters and 。 from a Chinese input method, spaces,
    /// upper case, and a pasted web address (https://…/path).
    static func normalize(_ input: String) -> String {
        var s = input.precomposedStringWithCompatibilityMapping // full-width → ASCII
        s = s.replacingOccurrences(of: "。", with: ".").replacingOccurrences(of: "｡", with: ".")
        s = String(s.filter { !$0.isWhitespace }).lowercased()
        for scheme in ["https://", "http://"] where s.hasPrefix(scheme) { s.removeFirst(scheme.count) }
        if let cut = s.firstIndex(where: { "/?#".contains($0) }) { s = String(s[..<cut]) }
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }
    static func valid(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 253 else { return false }
        let labels = s.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { l in
            guard (1...63).contains(l.count), l.first != "-", l.last != "-" else { return false }
            return l.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}

// MARK: - Account (usque config)

enum Account {
    static let required = ["private_key", "id", "access_token", "endpoint_pub_key", "ipv4", "ipv6"]

    static func load(_ url: URL = Paths.account) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }
    static func valid(_ url: URL = Paths.account) -> Bool {
        guard let a = load(url) else { return false }
        return required.allSatisfy { (a[$0] as? String)?.isEmpty == false }
    }
}

// MARK: - Routes

enum Transport: String, Codable { case h2, h3 }

/// One way to reach WARP. The reference project uses only the first (HTTP/2 to the default
/// entry). The others are for networks that block that entry or inspect the handshake.
struct Route: Codable, Equatable {
    var transport: Transport
    /// nil = the account's own entry; otherwise one of `Route.entries`.
    var entry: String?
    /// HTTP/2 only: split the TLS ClientHello into small records through the local relay.
    var fragment: Bool

    static let defaultH2Entry = "162.159.198.2"
    static let defaultH3Entry = "162.159.198.1"
    static let entries = ["162.159.198.3", "162.159.198.4", "162.159.198.5", "162.159.198.6",
                          "162.159.198.7", "162.159.198.8", "162.159.199.3", "162.159.199.4"]

    static let direct = Route(transport: .h2, entry: nil, fragment: false)

    var usesRelay: Bool { transport == .h2 && (entry != nil || fragment) }
    var valid: Bool { entry == nil || Route.entries.contains(entry!) }

    var label: String {
        switch transport {
        case .h3: return "HTTP/3 (UDP) · " + (entry.map { "备用入口 " + $0 } ?? "默认入口 " + Route.defaultH3Entry)
        case .h2:
            let where_ = entry.map { "备用入口 " + $0 } ?? "默认入口 " + Route.defaultH2Entry
            return "HTTP/2 · " + where_ + (fragment ? " · 握手分片" : "")
        }
    }

    /// Every route, in the order they are tried.
    static func all(last: Route?) -> [Route] {
        var list: [Route] = [.direct]
        list += entries.map { Route(transport: .h2, entry: $0, fragment: true) }
        list.append(Route(transport: .h2, entry: nil, fragment: true))
        list += entries.map { Route(transport: .h2, entry: $0, fragment: false) }
        // HTTP/3 only on the default entry: the backup entries don't answer QUIC (tested on the build machine).
        list.append(Route(transport: .h3, entry: nil, fragment: false))
        if let last, last.valid { list.removeAll { $0 == last }; list.insert(last, at: 0) }
        return list
    }

    static func loadLast() -> Route? {
        guard let d = try? Data(contentsOf: Paths.file("last-route.json")) else { return nil }
        return try? JSONDecoder().decode(Route.self, from: d)
    }
    func saveAsLast() {
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: Paths.file("last-route.json"), options: .atomic) }
    }
}

// MARK: - Helper processes

enum Helper {
    /// usque arguments, as in the reference project: `socks -b 127.0.0.1 -p PORT [--http2] -s SNI`.
    static func usqueArguments(config: URL, port: UInt16, sni: String, route: Route, relayPort: UInt16 = Ports.relay) -> [String] {
        var a = ["-c", config.path, "socks", "-b", "127.0.0.1", "-p", String(port)]
        if route.transport == .h2 { a.append("--http2") }
        if route.usesRelay { a += ["-P", String(relayPort)] }
        a += ["-s", sni, "--always-reconnect"]
        return a
    }

    /// The config usque runs with for a route: the account, pointed at the relay or a backup entry.
    static func routeConfig(_ route: Route, account: URL = Paths.account, runtime: URL) throws -> URL {
        if route == .direct { return account }
        guard var a = Account.load(account) else { throw UserError("WARP 账号文件损坏，请重新注册。") }
        if route.usesRelay { a["endpoint_h2_v4"] = "127.0.0.1" }
        if route.transport == .h3, let e = route.entry { a["endpoint_v4"] = e }
        let data = try JSONSerialization.data(withJSONObject: a, options: [.prettyPrinted])
        try data.write(to: runtime, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runtime.path)
        return runtime
    }

    /// The reference project's sing-box configuration, with the system proxy left to this app.
    static func singBoxConfig(proxyPort: UInt16 = Ports.proxy, socksPort: UInt16 = Ports.socks) -> String {
        """
        {
          "log": { "level": "warn", "timestamp": true },
          "inbounds": [ { "type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": \(proxyPort) } ],
          "outbounds": [
            { "type": "socks", "tag": "warp-masque", "server": "127.0.0.1", "server_port": \(socksPort), "version": "5" },
            { "type": "direct", "tag": "direct" }
          ],
          "route": {
            "rules": [ { "action": "sniff" }, { "ip_is_private": true, "outbound": "direct" } ],
            "final": "warp-masque"
          }
        }
        """
    }

    static func launch(_ exe: URL, _ args: [String], log: URL) throws -> Process {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.currentDirectoryURL = Paths.data
        FileManager.default.createFile(atPath: log.path, contents: nil) // replace the old log
        let handle = try FileHandle(forWritingTo: log)
        p.standardOutput = handle
        p.standardError = handle
        do { try p.run() } catch {
            throw UserError("无法启动 \(exe.lastPathComponent)：\(error.localizedDescription)。请重新下载完整的 App。")
        }
        Children.add(p)
        return p
    }

    static func stop(_ p: Process?) {
        guard let p, p.isRunning else { return }
        p.terminate()
        let until = Date().addingTimeInterval(2)
        while p.isRunning && Date() < until { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        Children.remove(p)
    }

    /// The last error usque logged, so a failure can say why.
    static func lastError(_ log: URL) -> String? {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").suffix(80).reversed().first {
            $0.localizedCaseInsensitiveContains("failed") || $0.localizedCaseInsensitiveContains("error")
        }.map { String($0.prefix(400)) }
    }
}

/// Helpers end with the app, however it ends (also cleaned up at the next start).
enum Children {
    private static var pids = Set<Int32>()
    private static let lock = NSLock()
    static var pidFile: URL { Paths.file("helpers.pid") }

    static func add(_ p: Process) { lock.lock(); pids.insert(p.processIdentifier); lock.unlock(); save() }
    static func remove(_ p: Process) { lock.lock(); pids.remove(p.processIdentifier); lock.unlock(); save() }
    static func killAll() { lock.lock(); let all = pids; pids.removeAll(); lock.unlock(); all.forEach { kill($0, SIGKILL) }; save() }
    private static func save() {
        lock.lock(); let text = pids.map(String.init).joined(separator: "\n"); lock.unlock()
        try? text.write(to: pidFile, atomically: true, encoding: .utf8)
    }
    /// Kills helpers left running by a previous run that crashed.
    static func cleanupStale() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8) else { return }
        for pid in text.split(separator: "\n").compactMap({ Int32($0) }) {
            let name = Shell.run("/bin/ps", ["-p", String(pid), "-o", "comm="]).out
            if name.hasSuffix("usque") || name.hasSuffix("sing-box") { kill(pid, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: pidFile)
    }
}

// MARK: - Shell, network checks

enum Shell {
    struct Result { let code: Int32; let out: String }
    @discardableResult
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 15) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return Result(code: -1, out: error.localizedDescription) }
        let done = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global().async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); _ = done.wait(timeout: .now() + 2) }
        p.waitUntilExit()
        return Result(code: p.terminationStatus, out: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum Net {
    /// Cloudflare's trace page, through a proxy (http://127.0.0.1:7890 or socks5h://…) or direct.
    static func trace(proxy: String? = "http://127.0.0.1:\(Ports.proxy)", timeout: Int = 6) -> [String: String] {
        var args = ["-fsS", "--max-time", String(timeout), "--connect-timeout", String(min(timeout, 4))]
        if let proxy { args += ["-x", proxy] } else { args += ["--noproxy", "*"] }
        args.append("https://www.cloudflare.com/cdn-cgi/trace")
        let r = Shell.run("/usr/bin/curl", args, timeout: TimeInterval(timeout + 2))
        guard r.code == 0 else { return [:] }
        var out: [String: String] = [:]
        for line in r.out.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out
    }
    static func isWarp(_ t: [String: String]) -> Bool { t["warp"] == "on" || t["warp"] == "plus" }

    /// True when something is already listening on 127.0.0.1:port.
    static func portBusy(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return r != 0
    }

    static func freePort(near base: UInt16) -> UInt16 {
        var p = base
        while portBusy(p) && p < 60000 { p += 1 }
        return p
    }

    /// TCP connect to ip:port within the timeout.
    static func tcpOpen(_ ip: String, _ port: UInt16 = 443, timeout: TimeInterval = 4) -> Bool {
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ok = true; sem.signal()
            case .failed, .waiting: sem.signal()
            default: break
            }
        }
        conn.start(queue: .global())
        _ = sem.wait(timeout: .now() + timeout)
        conn.cancel()
        return ok
    }

    /// TLS handshake to ip:443 with this SNI and ALPN h2, as the reference's diagnose.sh does with curl.
    /// nil = the server answered (the network let the SNI through); otherwise why not.
    static func handshake(_ ip: String, sni: String, timeout: Int = 8) -> String? {
        let r = Shell.run("/usr/bin/curl", ["-sS", "-o", "/dev/null", "--noproxy", "*", "--http2", "-k",
                                            "--max-time", String(timeout), "--connect-timeout", "5",
                                            "--resolve", "\(sni):443:\(ip)", "https://\(sni)/"], timeout: TimeInterval(timeout + 2))
        if r.code == 0 { return nil }
        let text = r.out.lowercased()
        // An HTTP error, an empty reply or a TLS alert still came from Cloudflare's server.
        if [22, 52, 56, 92, 16].contains(r.code) && !text.contains("reset") { return nil }
        if text.contains("reset") { return "连接被重置" }
        if r.code == 28 { return "超时" }
        if r.code == 35 { return text.contains("alert") ? nil : "握手失败" }
        return "curl 错误 \(r.code)"
    }
}

// MARK: - Log

final class LogFile {
    let url: URL
    private let lock = NSLock()
    init(_ name: String, cap: Int = 2_000_000) {
        url = Paths.file(name)
        try? FileManager.default.createDirectory(at: Paths.data, withIntermediateDirectories: true)
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > cap {
            try? FileManager.default.removeItem(at: url)
        }
    }
    func line(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime])
        let data = Data("[\(stamp)] \(text)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }
}
