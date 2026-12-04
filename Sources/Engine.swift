import Foundation

enum Phase: String { case off, registering, connecting, on, reconnecting, stopping, error }

struct ConnState: Equatable {
    var phase: Phase = .off
    var message = "点「开启」连接"
    var sni = "—"
    var route = "—"
    var ip = "—"
    var colo = "—"
    /// usque's own last error, shown in full by 错误详情.
    var detail: String?
}

/// One connection, built the way the reference project (warp-masque-bypass) does it:
///   usque -c account.json socks -b 127.0.0.1 -p 1080 --http2 -s <伪装域名>
///   sing-box: mixed proxy 127.0.0.1:7890 → usque, private addresses direct
/// plus the routes that got the old app through school networks (backup entries, a split
/// ClientHello) and HTTP/3. Runs on its own thread; `run()` returns when it ends.
final class Engine {
    private(set) var sni: String
    let testOnly: Bool
    var onState: ((ConnState) -> Void)?

    private let lock = NSLock()
    private var state = ConnState()
    private var stopped = false
    private var pendingSni: String?
    private var woke = false
    private let wakeup = DispatchSemaphore(value: 0)

    private var usque: Process?, singBox: Process?
    private var relay: HelloRelay?
    private var route = Route.direct
    private var lastError: String?
    private let log = LogFile("engine.log")
    private var usqueLog: URL { Paths.file("usque.log") }
    private var runtime: URL { Paths.file("runtime.json") }
    /// For tests: try only these routes.
    var onlyRoutes: [Route]?

    init(sni: String, testOnly: Bool = false) { self.sni = sni; self.testOnly = testOnly }

    // Called from any thread.
    func cancel() { lock.lock(); stopped = true; lock.unlock(); wakeup.signal() }
    func changeSni(_ value: String) { lock.lock(); pendingSni = value; lock.unlock(); wakeup.signal() }
    func didWake() { lock.lock(); woke = true; lock.unlock(); wakeup.signal() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var snapshot: ConnState { lock.lock(); defer { lock.unlock() }; return state }
    private func takePendingSni() -> String? { lock.lock(); defer { lock.unlock() }; let v = pendingSni; pendingSni = nil; return v }
    private var hasPendingSni: Bool { lock.lock(); defer { lock.unlock() }; return pendingSni != nil }

    private func publish(_ phase: Phase, _ message: String, _ change: ((inout ConnState) -> Void)? = nil) {
        lock.lock()
        let same = state.phase == phase && state.message == message
        state.phase = phase; state.message = message
        change?(&state)
        let copy = state
        lock.unlock()
        if !same { log.line("[\(phase.rawValue)] \(message)") }
        onState?(copy)
    }

    /// Sleeps up to `seconds`; true if stopped meanwhile. Wakes early for a new 伪装域名 or a wake event.
    private func pause(_ seconds: Double) -> Bool {
        _ = wakeup.wait(timeout: .now() + seconds)
        return isStopped
    }

    // MARK: helpers

    private func startSingBox() throws {
        Helper.stop(singBox)
        let config = Paths.file("sing-box.json")
        try Helper.singBoxConfig().write(to: config, atomically: true, encoding: .utf8)
        singBox = try Helper.launch(Paths.singBox, ["run", "-c", config.path, "--disable-color"], log: Paths.file("sing-box.log"))
    }

    private func startUsque() throws {
        Helper.stop(usque); usque = nil
        relay?.stop(); relay = nil
        if route.usesRelay {
            let r = HelloRelay(entry: route.entry ?? Route.defaultH2Entry, fragment: route.fragment, port: Ports.relay)
            try r.start()
            relay = r
        }
        let config = try Helper.routeConfig(route, runtime: runtime)
        usque = try Helper.launch(Paths.usque, Helper.usqueArguments(config: config, port: Ports.socks, sni: sni, route: route), log: usqueLog)
        let label = route.label, sni = self.sni
        lock.lock(); state.sni = sni; state.route = label; state.ip = "—"; state.colo = "—"; lock.unlock()
    }

    /// Waits until traffic through 127.0.0.1:7890 arrives over WARP.
    private func waitForWarp(_ seconds: Double, restartDeadUsque: Bool) throws -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if pause(1.5) || hasPendingSni { return false }
            if singBox?.isRunning != true { try startSingBox() }
            let t = Net.trace()
            if Net.isWarp(t) {
                lock.lock(); state.ip = t["ip"] ?? "—"; state.colo = t["colo"] ?? "—"; lock.unlock()
                return true
            }
            if usque?.isRunning != true {
                if !restartDeadUsque { return false } // usque gave up on this route: next one
                try startUsque()
            }
        }
        return false
    }

    /// Tries routes until one works. False when none does, we are stopped, or the 伪装域名 changed.
    private func search(_ phase: Phase, currentFirst: Bool) throws -> Bool {
        var routes = onlyRoutes ?? Route.all(last: Route.loadLast())
        if currentFirst && onlyRoutes == nil { routes.removeAll { $0 == route }; routes.insert(route, at: 0) }
        for (i, r) in routes.enumerated() {
            if isStopped || hasPendingSni { return false }
            route = r
            publish(phase, "正在尝试 \(i + 1)/\(routes.count)：\(r.label)")
            do { try startUsque() } catch { lastError = "\(error)"; continue }
            if try waitForWarp(r == .direct ? 20 : 14, restartDeadUsque: false) {
                r.saveAsLast()
                return true
            }
            lastError = Helper.lastError(usqueLog) ?? lastError
        }
        return false
    }

    private func failure() -> String {
        let why = Helper.lastError(usqueLog) ?? lastError
        lock.lock(); state.detail = why; lock.unlock()
        let count = onlyRoutes?.count ?? Route.all(last: nil).count
        return "用 \(sni) 试了全部 \(count) 种连接方式都连不上。点「网络诊断」查原因。"
    }

    private var connectedMessage: String { "已连接 · 浏览器和使用系统代理的 App 都经过 WARP" }

    // MARK: run

    /// Connects and keeps the connection up until cancelled. Always cleans up before returning:
    /// helpers stopped, relay closed, system proxy restored.
    @discardableResult
    func run() -> Bool {
        let ok = connectAndWatch()
        cleanup()
        if !(testOnly && ok) && snapshot.phase != .error { publish(.off, "已关闭，系统代理已恢复") }
        return ok
    }

    private func connectAndWatch() -> Bool {
        do {
            guard Domain.valid(sni) else { throw UserError("请先填写有效的伪装域名，例如 www.cloudflare.com") }
            guard FileManager.default.isExecutableFile(atPath: Paths.usque.path),
                  FileManager.default.isExecutableFile(atPath: Paths.singBox.path) else { throw UserError("App 里缺少连接组件（usque / sing-box），请重新下载完整的 App。") }
            guard Account.valid() else { throw UserError("还没有 WARP 账号，请先点「同意条款并注册」。") }
            for port in [Ports.proxy, Ports.socks, Ports.relay] where Net.portBusy(port) {
                throw UserError("本机端口 \(port) 已被其他程序占用（常见是旧版 WARP 新开关、Clash 等），请先退出它再连接。")
            }
            if !testOnly { try SystemProxy.restore() }
            lock.lock(); state.detail = nil; lock.unlock()

            try startSingBox()
            while try !search(.connecting, currentFirst: false) {
                if isStopped { return true }
                guard let next = takePendingSni() else { publish(.error, failure()); return false }
                sni = next
            }
            if testOnly { publish(.on, "测试通过：已通过 \(route.label) 连上 WARP"); return true }
            try SystemProxy.enable()
            publish(.on, connectedMessage)

            var failures = 0, restarts = 0
            while !isStopped {
                if pause(5) { break }
                if let next = takePendingSni() {
                    sni = next
                    if try search(.reconnecting, currentFirst: true) { failures = 0; restarts = 0; publish(.on, connectedMessage); continue }
                    if isStopped || hasPendingSni { continue }
                    try? SystemProxy.restore()
                    publish(.error, failure() + "\n系统代理已恢复。"); return false
                }
                lock.lock(); let justWoke = woke; woke = false; lock.unlock()
                if singBox?.isRunning != true { try startSingBox() }
                let t = Net.trace()
                if Net.isWarp(t), usque?.isRunning == true, !justWoke {
                    failures = 0; restarts = 0
                    publish(.on, connectedMessage) { $0.ip = t["ip"] ?? "—"; $0.colo = t["colo"] ?? "—" }
                    continue
                }
                if Net.isWarp(t) && justWoke { continue }
                failures += 1
                if !justWoke && failures < 3 && usque?.isRunning == true {
                    publish(.reconnecting, "连接中断，等待隧道恢复（\(failures)/3）"); continue
                }
                // After sleep, a dead usque, or a long drop: the same route again, then the others.
                publish(.reconnecting, "正在重新连接（\(route.label)）…")
                try startUsque()
                if try waitForWarp(20, restartDeadUsque: true) { failures = 0; restarts = 0; publish(.on, connectedMessage); continue }
                if isStopped { break }
                restarts += 1
                if restarts >= 2 {
                    if try search(.reconnecting, currentFirst: true) { failures = 0; restarts = 0; publish(.on, connectedMessage); continue }
                    if isStopped || hasPendingSni { continue }
                    try? SystemProxy.restore()
                    publish(.error, failure() + "\n系统代理已恢复。"); return false
                }
            }
        } catch {
            log.line("error: \(error)")
            publish(.error, "\(error)")
            return false
        }
        return true
    }

    private func cleanup() {
        if !testOnly {
            do { try SystemProxy.restore() } catch { publish(.error, "\(error)") }
        }
        Helper.stop(usque); usque = nil
        Helper.stop(singBox); singBox = nil
        relay?.stop(); relay = nil
        try? FileManager.default.removeItem(at: runtime)
    }
}

/// Registers a new WARP account with usque (the user agreed to Cloudflare's terms first).
enum Registration {
    static func register() throws {
        try FileManager.default.createDirectory(at: Paths.data, withIntermediateDirectories: true)
        let pending = Paths.file("account.pending.json")
        try? FileManager.default.removeItem(at: pending)
        let p = Process()
        p.executableURL = Paths.usque
        p.arguments = ["-c", pending.path, "register", "-a"]
        p.currentDirectoryURL = Paths.data
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning && Date() < deadline { usleep(200_000) }
        if p.isRunning { p.terminate(); throw UserError("注册超时。请检查网络后重试。") }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard p.terminationStatus == 0, Account.valid(pending) else {
            throw UserError("注册失败：" + (out.split(separator: "\n").last.map(String.init) ?? "usque 没有返回原因"))
        }
        try? FileManager.default.removeItem(at: Paths.account)
        try FileManager.default.moveItem(at: pending, to: Paths.account)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.account.path)
    }
}
