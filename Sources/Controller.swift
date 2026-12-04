import AppKit
import Network
import ServiceManagement

/// Everything the window and the menu bar show, and what their buttons do. Main thread only.
final class Controller: ObservableObject {
    @Published private(set) var state = ConnState()
    @Published private(set) var settings = Settings.load()
    @Published private(set) var needsSetup = !Account.valid()
    @Published private(set) var working = false
    @Published private(set) var registering = false
    @Published private(set) var stopping = false
    @Published var diagnosing = false

    private var engine: Engine?
    private var userStopped = false
    private var retryTimer: Timer?
    private var retryDelay: TimeInterval = 30
    private let pathMonitor = NWPathMonitor()
    private var wasOnline = true
    /// Preview mode for screenshots: no real connection.
    var preview = false

    var title: String {
        switch state.phase {
        case .off: return needsSetup ? "欢迎" : "已关闭"
        case .registering: return "正在注册"
        case .connecting: return "正在连接"
        case .on: return "已连接"
        case .reconnecting: return "正在重连"
        case .stopping: return "正在关闭"
        case .error: return "暂未连接"
        }
    }
    var busy: Bool { [.registering, .connecting, .reconnecting, .stopping].contains(state.phase) }

    init() {
        try? FileManager.default.createDirectory(at: Paths.data, withIntermediateDirectories: true)
        if !Domain.valid(settings.sni) { settings.sni = Defaults.sni; settings.save() }
        if needsSetup { state.message = "首次使用需要向 Cloudflare 注册一个免费的 WARP 账号" }
        state.sni = settings.sni
    }

    /// Called once at launch (not for screenshots/tests).
    func startServices(autostart: Bool) {
        Children.cleanupStale()
        try? SystemProxy.restore() // left over from a crash
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.didWake()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.networkChanged(online: path.status == .satisfied) }
        }
        pathMonitor.start(queue: .global())
        syncLoginItem()
        if settings.autoConnect && !needsSetup { start() }
    }

    // MARK: actions

    func userStart() { userStopped = false; retryDelay = 30; retryTimer?.invalidate(); start() }
    func userStop() { userStopped = true; retryTimer?.invalidate(); stop(nil) }

    func start() {
        guard !working, !stopping, !preview else { return }
        let sni = Domain.normalize(settings.sni)
        guard Domain.valid(sni) else { update(.error, "请先填写有效的伪装域名，例如 www.cloudflare.com"); return }
        if needsSetup { register(); return }
        let e = Engine(sni: sni)
        e.onState = { [weak self] s in DispatchQueue.main.async { self?.engineState(s, from: e) } }
        engine = e
        working = true
        update(.connecting, "正在连接 WARP（伪装域名 \(sni)）…")
        Thread.detachNewThread { [weak self] in
            let ok = e.run()
            DispatchQueue.main.async { self?.finished(e, ok: ok) }
        }
    }

    func stop(_ then: (() -> Void)?) {
        guard let e = engine else { then?(); return }
        afterStop = then
        stopping = true
        update(.stopping, "正在关闭并恢复系统代理…")
        e.cancel()
    }
    private var afterStop: (() -> Void)?

    private func engineState(_ s: ConnState, from e: Engine) {
        guard e === engine else { return }
        state = s
        if s.phase == .on { retryDelay = 30 }
    }

    private func finished(_ e: Engine, ok: Bool) {
        guard e === engine else { return }
        engine = nil
        working = false
        stopping = false
        state = e.snapshot
        if state.phase != .error { state.phase = .off; state.message = "已关闭，系统代理已恢复" }
        if let then = afterStop { afterStop = nil; then(); return }
        if !ok && settings.autoConnect && !userStopped { scheduleRetry() }
    }

    private func scheduleRetry() {
        retryTimer?.invalidate()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 300)
        state.message += "\n\(Int(delay)) 秒后自动重试。"
        retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in self?.start() }
    }

    private func didWake() {
        if let e = engine { e.didWake(); return }
        if settings.autoConnect && !userStopped && !needsSetup { retryDelay = 30; start() }
    }

    private func networkChanged(online: Bool) {
        defer { wasOnline = online }
        guard online, !wasOnline else { return }
        if engine == nil && settings.autoConnect && !userStopped && !needsSetup && state.phase == .error {
            retryTimer?.invalidate(); retryDelay = 30; start()
        }
    }

    /// Saves a new 伪装域名 at any time; while connected only usque restarts with it.
    @discardableResult
    func applySni(_ input: String) throws -> String {
        let value = Domain.normalize(input)
        guard Domain.valid(value) else {
            throw UserError("“\(input.trimmingCharacters(in: .whitespaces))”不是有效的域名。请用英文字母输入，例如 www.cloudflare.com")
        }
        let changed = value != settings.sni
        settings.sni = value
        settings.save()
        state.sni = value
        if changed, let e = engine, !stopping {
            e.changeSni(value)
            update(.reconnecting, "正在用新的伪装域名 \(value) 重新连接…")
        }
        return value
    }

    func setAutoConnect(_ on: Bool) {
        settings.autoConnect = on
        settings.save()
        syncLoginItem()
    }

    private func syncLoginItem() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let item = SMAppService.mainApp
        if settings.autoConnect { if item.status != .enabled { try? item.register() } }
        else if item.status == .enabled { try? item.unregister() }
    }

    var loginItemNeedsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    func register() {
        guard !registering else { return }
        registering = true
        working = true
        update(.registering, "正在向 Cloudflare 注册免费 WARP 账号…")
        Thread.detachNewThread { [weak self] in
            var failure: String?
            do { try Registration.register() } catch { failure = "\(error)" }
            DispatchQueue.main.async {
                guard let self else { return }
                self.registering = false
                self.working = false
                if let failure { self.update(.error, failure); return }
                self.needsSetup = false
                self.start()
            }
        }
    }

    func diagnose(line: @escaping (String) -> Void, done: @escaping (Diagnostics.Report) -> Void) {
        guard !diagnosing else { return }
        diagnosing = true
        let sni = settings.sni
        Thread.detachNewThread { [weak self] in
            let report = Diagnostics(currentSni: sni) { l in DispatchQueue.main.async { line(l) } }.run()
            DispatchQueue.main.async { self?.diagnosing = false; done(report) }
        }
    }

    /// Quits only after the system proxy is restored.
    func quit() {
        if engine != nil { stop { NSApp.terminate(nil) } } else { NSApp.terminate(nil) }
    }

    /// Ends right away (logout or shutdown): restore the proxy, kill the helpers.
    func emergencyStop() {
        engine?.cancel()
        try? SystemProxy.restore()
        Children.killAll()
    }

    private func update(_ phase: Phase, _ message: String) {
        state.phase = phase
        state.message = message
    }

    // For screenshots.
    func show(_ s: ConnState, needsSetup: Bool, working: Bool) {
        preview = true
        state = s; self.needsSetup = needsSetup; self.working = working
    }
}
