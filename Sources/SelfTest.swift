import AppKit
import SwiftUI

/// Tests the build machine runs on every push (see .github/workflows/build.yml).
final class Report {
    private var failures = 0
    private var lines: [String] = []
    let out: String?
    init(_ out: String?) { self.out = out }
    func check(_ ok: Bool, _ what: String) { line((ok ? "ok    " : "FAIL  ") + what); if !ok { failures += 1 } }
    func line(_ s: String) {
        print(s); fflush(stdout); lines.append(s)
        if let out { try? (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8) }
    }
    func done(_ summary: String) -> Int32 {
        line(failures == 0 ? "PASS: \(summary)" : "FAILED: \(failures) check(s)")
        return failures == 0 ? 0 : 1
    }
}

enum SelfTest {
    static func temp(_ name: String) -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("warpcat-\(name)-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    // MARK: units (no network)

    static func units(_ out: String?) -> Int32 {
        let r = Report(out)
        // Domains
        r.check(Domain.normalize("dock。schoology。com") == "dock.schoology.com", "Chinese full stop becomes '.'")
        r.check(Domain.normalize(" ＷＷＷ．Bing．com ") == "www.bing.com", "full-width letters, spaces and upper case cleaned up")
        r.check(Domain.normalize("https://dock.schoology.com/home?x=1") == "dock.schoology.com", "a pasted web address keeps only the domain")
        r.check(Domain.valid("www.cloudflare.com") && !Domain.valid("学校网站") && !Domain.valid("evil; rm") && !Domain.valid("localhost") && !Domain.valid("-a.com"), "domain validation")

        // Routes
        let all = Route.all(last: nil)
        r.check(all.first == .direct, "first route is the reference project's: HTTP/2 to the default entry")
        r.check(all.count == Set(all.map(\.label)).count && all.count == 19, "19 different routes (\(all.count))")
        r.check(all.contains(Route(transport: .h2, entry: "162.159.198.4", fragment: true)) && all.contains { $0.transport == .h3 }, "backup entries with a split handshake, and HTTP/3")
        let last = Route(transport: .h2, entry: "162.159.199.4", fragment: true)
        r.check(Route.all(last: last).first == last && Route.all(last: last).count == 19, "the last working route is tried first")

        // Commands, as in the reference project
        let a = Helper.usqueArguments(config: URL(fileURLWithPath: "/d/account.json"), port: 1080, sni: "www.cloudflare.com", route: .direct)
        r.check(a.joined(separator: " ") == "-c /d/account.json socks -b 127.0.0.1 -p 1080 --http2 -s www.cloudflare.com --always-reconnect", "usque (default): \(a.joined(separator: " "))")
        let b = Helper.usqueArguments(config: URL(fileURLWithPath: "/d/runtime.json"), port: 1080, sni: "dock.schoology.com", route: last)
        r.check(b.joined(separator: " ").contains("--http2 -P 18443 -s dock.schoology.com"), "usque (backup entry via the relay): \(b.joined(separator: " "))")
        let h3 = Helper.usqueArguments(config: URL(fileURLWithPath: "/d/runtime.json"), port: 1080, sni: "x.com", route: Route(transport: .h3, entry: nil, fragment: false))
        r.check(!h3.contains("--http2") && !h3.contains("-P"), "usque (HTTP/3): no --http2, no relay")
        let sb = Helper.singBoxConfig()
        let json = (try? JSONSerialization.jsonObject(with: Data(sb.utf8))) as? [String: Any]
        let inbound = (json?["inbounds"] as? [[String: Any]])?.first
        r.check(inbound?["type"] as? String == "mixed" && inbound?["listen_port"] as? Int == 7890 && inbound?["set_system_proxy"] == nil, "sing-box: mixed proxy on 127.0.0.1:7890; the app sets the system proxy itself")
        r.check(((json?["route"] as? [String: Any])?["final"] as? String) == "warp-masque", "sing-box sends everything else to usque")

        // ClientHello splitting
        var hello = Data([22, 3, 1, 1, 44, 1]); hello.append(Data(repeating: 7, count: 299))
        let trailer = Data([20, 3, 3, 0, 1, 1])
        let parts = splitClientHello(hello + trailer, size: 48)!
        var rebuilt = Data(); for p in parts.dropLast() { rebuilt.append(p.dropFirst(5)) }
        r.check(parts.count == 8 && rebuilt == hello.dropFirst(5) && parts.last == trailer && parts.dropLast().allSatisfy { $0[0] == 22 && Int($0[3]) << 8 | Int($0[4]) == $0.count - 5 },
                "ClientHello split into 7 records with the same bytes; what follows passes unchanged")
        r.check(splitClientHello(hello.prefix(100)) == nil && splitClientHello(Data([23, 3, 3, 0, 1, 9])) == [Data([23, 3, 3, 0, 1, 9])], "waits for a whole ClientHello; leaves other data alone")

        // Files (in a temporary data folder)
        setenv("WARPCAT_DATA", temp("unit").path, 1)
        Settings(sni: "dock.schoology.com", autoConnect: true).save()
        r.check(Settings.load() == Settings(sni: "dock.schoology.com", autoConnect: true), "settings saved and read back")
        let fake = ["private_key": "k", "id": "i", "access_token": "t", "endpoint_pub_key": "p", "ipv4": "1", "ipv6": "2", "endpoint_h2_v4": "162.159.198.2"]
        try? JSONSerialization.data(withJSONObject: fake).write(to: Paths.account)
        r.check(Account.valid(), "account file recognised")
        let rt = Paths.file("runtime.json")
        _ = try? Helper.routeConfig(last, runtime: rt)
        r.check((Account.load(rt)?["endpoint_h2_v4"] as? String) == "127.0.0.1", "backup route: usque points at the local relay")
        _ = try? Helper.routeConfig(Route(transport: .h3, entry: "162.159.198.3", fragment: false), runtime: rt)
        r.check((Account.load(rt)?["endpoint_v4"] as? String) == "162.159.198.3", "HTTP/3 backup route: usque uses that entry")
        r.check(FileManager.default.isExecutableFile(atPath: Paths.usque.path) && FileManager.default.isExecutableFile(atPath: Paths.singBox.path), "usque and sing-box are inside the app")
        let v = Shell.run(Paths.singBox.path, ["version"])
        r.check(v.code == 0 && v.out.contains("1.14"), "sing-box runs: \(v.out.split(separator: "\n").first ?? "")")
        return r.done("units: domains, routes, usque and sing-box set up like the reference, ClientHello splitting, files")
    }

    // MARK: real connection (build machine)

    static func register(_ r: Report) -> Bool {
        if Account.valid() { return true }
        do { try Registration.register(); r.check(true, "registered a new WARP account (usque register -a)"); return true }
        catch { r.check(false, "register: \(error)"); return false }
    }

    static func connect(_ out: String?) -> Int32 {
        let r = Report(out)
        if ProcessInfo.processInfo.environment["WARPCAT_DATA"] == nil { setenv("WARPCAT_DATA", temp("connect").path, 1) }
        r.line("info  data: \(Paths.data.path)")
        guard register(r) else { return r.done("") }

        // 1. Every kind of route, alone, without touching the system proxy.
        let routes = [Route.direct,
                      Route(transport: .h2, entry: "162.159.198.4", fragment: true),
                      Route(transport: .h2, entry: "162.159.199.3", fragment: false),
                      Route(transport: .h2, entry: nil, fragment: true),
                      Route(transport: .h3, entry: nil, fragment: false)]
        for route in routes {
            let e = Engine(sni: "dock.schoology.com", testOnly: true)
            e.onlyRoutes = [route]
            let start = Date()
            let ok = e.run()
            let s = e.snapshot
            r.check(ok && s.phase == .on && s.route == route.label,
                    "\(route.label): \(ok ? "connected, exit IP \(s.ip), node \(s.colo)" : s.message) (\(Int(Date().timeIntervalSince(start))) s)")
        }
        r.check(!FileManager.default.fileExists(atPath: Paths.file("runtime.json").path), "runtime config removed after closing")
        r.check(!Net.portBusy(Ports.proxy) && !Net.portBusy(Ports.socks) && !Net.portBusy(Ports.relay), "ports 7890, 1080 and 18443 free again after each test")
        try? FileManager.default.removeItem(at: Paths.file("last-route.json"))

        // 2. As the app runs: the system proxy on, a 伪装域名 change while connected, then off.
        let e = Engine(sni: "www.cloudflare.com")
        var seen = ""
        e.onState = { s in let l = "      [\(s.phase.rawValue)] \(s.message)"; if l != seen { seen = l; r.line(l) } }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { e.run(); done.signal() }
        func wait(_ seconds: Double, _ ok: (ConnState) -> Bool) -> Bool {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until { if ok(e.snapshot) { return true }; usleep(300_000) }
            return ok(e.snapshot)
        }
        let on = wait(120) { $0.phase == .on }
        r.check(on, "connected (已连接) with \(e.snapshot.route)")
        if on {
            let scutil = Shell.run("/usr/sbin/scutil", ["--proxy"]).out
            r.check(scutil.contains("HTTPSProxy : 127.0.0.1") && scutil.contains("HTTPSPort : 7890"), "macOS system proxy points at 127.0.0.1:7890")
            let t = Net.trace()
            r.check(Net.isWarp(t), "HTTPS through the proxy arrives via WARP (warp=\(t["warp"] ?? "?"), ip=\(t["ip"] ?? "?"))")
            e.changeSni("dock。schoology。com".replacingOccurrences(of: "。", with: "."))
            let again = wait(120) { $0.phase == .on && $0.sni == "dock.schoology.com" }
            let ps = Shell.run("/bin/ps", ["-axo", "args"]).out
            r.check(again && ps.contains("-s dock.schoology.com"), "changed the 伪装域名 while connected: usque restarted with it and connected again")
            r.check(Shell.run("/usr/sbin/scutil", ["--proxy"]).out.contains("HTTPSPort : 7890"), "system proxy stayed on during the change")
        }
        e.cancel()
        r.check(done.wait(timeout: .now() + 30) == .success, "closing finished within 30 seconds")
        let after = Shell.run("/usr/sbin/scutil", ["--proxy"]).out
        r.check(!after.contains("HTTPSPort : 7890"), "system proxy restored after closing")
        r.check(!Shell.run("/bin/ps", ["-axo", "comm"]).out.contains("usque"), "no usque left running")

        // 3. The controller, as the window uses it.
        let c = Controller()
        do {
            let saved = try c.applySni("ｄｏｃｋ。schoology。com")
            r.check(saved == "dock.schoology.com" && Settings.load().sni == "dock.schoology.com", "applySni cleans up Chinese input and saves it")
        } catch { r.check(false, "applySni: \(error)") }
        r.check((try? c.applySni("学校网站")) == nil && Settings.load().sni == "dock.schoology.com", "invalid input refused, nothing saved")
        return r.done("registered, connected on every kind of route, used the system proxy, changed the 伪装域名 while connected, restored the proxy")
    }

    static func diagnose(_ out: String?) -> Int32 {
        let r = Report(out)
        if ProcessInfo.processInfo.environment["WARPCAT_DATA"] == nil { setenv("WARPCAT_DATA", temp("diag").path, 1) }
        guard register(r) else { return r.done("") }
        let start = Date()
        let report = Diagnostics(currentSni: "dock.schoology.com") { r.line("    | " + $0) }.run()
        r.line("info  took \(Int(Date().timeIntervalSince(start))) s")
        r.check(report.directOk, "direct HTTPS check works")
        r.check(report.tcp[Route.defaultH2Entry] == true, "TCP 443 to the WARP entry is open")
        r.check(report.handshakes["www.cloudflare.com"].map { $0 == nil } ?? false, "TLS handshake with SNI www.cloudflare.com goes through")
        r.check(report.trials.count == 5 + 2 * Defaults.sniCandidates.filter { $0 != "dock.schoology.com" }.count, "tested \(report.trials.count) combinations")
        r.check(report.trials.contains { $0.works && $0.route.fragment }, "a split handshake through the relay works")
        r.check(report.best != nil && !report.summary.isEmpty, "suggests what works: \(report.summary)")
        r.check(FileManager.default.fileExists(atPath: Paths.file("diagnose.txt").path), "diagnose.txt saved")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: Paths.data.path))?.filter { $0.hasPrefix("diagnose-") } ?? []
        r.check(left.isEmpty, "temporary files cleaned up" + (left.isEmpty ? "" : ": \(left)"))
        return r.done("网络诊断 checked the network and found what works with real usque connections")
    }

    // MARK: screenshots

    static func screenshots(_ folder: String, _ out: String?) -> Int32 {
        let r = Report(out)
        setenv("WARPCAT_DATA", temp("shots").path, 1)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        func scene(_ p: Phase, _ m: String, route: String = "—", ip: String = "—", colo: String = "—", detail: String? = nil) -> ConnState {
            var s = ConnState(); s.phase = p; s.message = m; s.route = route; s.ip = ip; s.colo = colo; s.detail = detail; return s
        }
        let scenes: [(String, ConnState, Bool, Bool)] = [
            ("1-first-run", scene(.off, "首次使用需要向 Cloudflare 注册一个免费的 WARP 账号"), true, false),
            ("2-connecting", scene(.connecting, "正在尝试 3/19：HTTP/2 · 备用入口 162.159.198.4 · 握手分片"), false, true),
            ("3-connected", scene(.on, "已连接 · 浏览器和使用系统代理的 App 都经过 WARP", route: "HTTP/2 · 备用入口 162.159.198.4 · 握手分片", ip: "2a09:bac5:9f23:2828::400:3d", colo: "EWR"), false, true),
            ("4-error", scene(.error, "用 dock.schoology.com 试了全部 19 种连接方式都连不上。点「网络诊断」查原因。",
                              detail: "Failed to connect tunnel: failed to dial connect-ip over HTTP/2: connection reset by peer"), false, false),
            ("5-off", scene(.off, "已关闭，系统代理已恢复"), false, false),
        ]
        for (name, s, setup, working) in scenes {
            let c = Controller()
            c.show(s, needsSetup: setup, working: working)
            let view = NSHostingView(rootView: MainView(c: c).background(Color(nsColor: .windowBackgroundColor)))
            let size = view.fittingSize
            view.frame = NSRect(origin: .zero, size: size)
            let w = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            w.contentView = view
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { r.check(false, "render \(name)"); continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
            let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: url)) != nil
            r.check(ok && size.height < 900, "\(name): \(Int(size.width))×\(Int(size.height)) pt")
        }
        for phase in [Phase.off, .connecting, .on, .error] {
            let icon = StatusIcon.make(phase: phase)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 56, pixelsHigh: 72, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = icon.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            icon.draw(in: NSRect(origin: .zero, size: icon.size))
            NSGraphicsContext.restoreGraphicsState()
            // The centre pixel has the state's colour (or is empty for the hollow "off" ring).
            let centre = rep.colorAt(x: 28, y: 36)
            let ok = phase == .off ? (centre?.alphaComponent ?? 0) < 0.1 : (centre?.alphaComponent ?? 0) > 0.9
            let green = phase == .on ? (centre?.usingColorSpace(.deviceRGB)).map { $0.greenComponent > 0.5 && $0.redComponent < 0.4 } ?? false : true
            r.check(ok && green, "menu bar icon for \(phase.rawValue): a dot only" + (phase == .on ? ", green" : ""))
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("6-menu-bar-\(phase.rawValue).png"))
        }
        return r.done("window rendered in every state")
    }
}
