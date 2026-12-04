import Foundation

/// 网络诊断: the reference project's diagnose.sh and test-sni.sh, extended to every kind of route.
/// Finds out whether the network blocks WARP by IP, by SNI or by protocol, then really connects
/// with usque on several routes to find what works on this network.
final class Diagnostics {
    struct Trial { let sni: String; let route: Route; var works = false; var detail = "" }

    struct Report {
        var directOk = false
        var tcp: [String: Bool] = [:]
        var handshakes: [String: String?] = [:]   // SNI → nil (went through) or why not
        var udpOk = false
        var trials: [Trial] = []
        var summary = ""
        var text = ""
        var best: Trial? { trials.first { $0.works } }
    }

    let currentSni: String
    let progress: (String) -> Void
    private var report = Report()

    init(currentSni: String, progress: @escaping (String) -> Void) { self.currentSni = currentSni; self.progress = progress }

    private func say(_ line: String) { report.text += line + "\n"; progress(line) }

    func run() -> Report {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        say("\(App.name) 网络诊断  \(f.string(from: Date()))")
        say("")

        say("1. 普通 HTTPS（不经过代理）")
        let direct = Net.trace(proxy: nil, timeout: 8)
        report.directOk = !direct.isEmpty
        say(report.directOk ? "   通：cloudflare.com 可访问（\(direct["loc"] ?? "?")）" : "   不通：基础网络连不上 cloudflare.com")

        say("2. 到 WARP 入口的 TCP 443（HTTP/2 用）")
        let entries = [Route.defaultH2Entry, "162.159.198.3", "162.159.199.3", Route.defaultH3Entry]
        let group = DispatchGroup()
        var tcp: [String: Bool] = [:]
        let tcpLock = NSLock()
        for ip in entries {
            group.enter()
            DispatchQueue.global().async { let ok = Net.tcpOpen(ip); tcpLock.lock(); tcp[ip] = ok; tcpLock.unlock(); group.leave() }
        }
        group.wait()
        report.tcp = tcp
        for ip in entries {
            let note = ip == Route.defaultH2Entry ? "  ← 默认入口" : ip == Route.defaultH3Entry ? "" : "  ← 备用入口"
            say("   \(ip):443 " + (tcp[ip] == true ? "通" : "不通（按 IP 封锁）") + note)
        }

        say("3. SNI 测试（对 \(Route.defaultH2Entry) 做 TLS 握手，和参考项目一样用 curl）")
        var snis = ["consumer-masque.cloudflareclient.com", "www.cloudflare.com"]
        if Domain.valid(currentSni) && !snis.contains(currentSni) { snis.append(currentSni) }
        for sni in snis {
            let why = Net.handshake(Route.defaultH2Entry, sni: sni)
            report.handshakes[sni] = .some(why)
            say("   SNI=\(sni)  " + (why == nil ? "握手成功" : "握手失败（\(why!)）  ← 按 SNI 封锁"))
        }

        say("4. 用 usque 实际连接 WARP（每项最多约 20 秒）")
        guard FileManager.default.isExecutableFile(atPath: Paths.usque.path) else { say("   跳过：App 里缺少 usque"); return finish() }
        guard Account.valid() else { say("   跳过：还没有 WARP 账号，请先点「同意条款并注册」"); return finish() }
        var trials: [Trial] = []
        let primary = Domain.valid(currentSni) ? currentSni : Defaults.sni
        for r in [Route.direct,
                  Route(transport: .h2, entry: "162.159.198.3", fragment: true),
                  Route(transport: .h2, entry: "162.159.199.3", fragment: true),
                  Route(transport: .h2, entry: "162.159.198.3", fragment: false),
                  Route(transport: .h3, entry: nil, fragment: false)] {
            trials.append(Trial(sni: primary, route: r))
        }
        for sni in Defaults.sniCandidates where sni != primary {
            trials.append(Trial(sni: sni, route: .direct))
            trials.append(Trial(sni: sni, route: Route(transport: .h2, entry: "162.159.198.3", fragment: true)))
        }
        var done: [Trial] = []
        var base: UInt16 = 21000
        for start in stride(from: 0, to: trials.count, by: 4) {
            let batch = Array(trials[start..<min(start + 4, trials.count)])
            var results = batch
            let g = DispatchGroup()
            for (i, t) in batch.enumerated() {
                let socks = Net.freePort(near: base); base = socks + 1
                let relayPort = Net.freePort(near: base); base = relayPort + 1
                g.enter()
                DispatchQueue.global().async {
                    results[i] = Diagnostics.test(t, socksPort: socks, relayPort: relayPort)
                    g.leave()
                }
            }
            g.wait()
            for r in results { say("   " + (r.works ? "✅ 可用  " : "❌ 失败  ") + "\(r.sni)  [\(r.route.label)]" + (r.detail.isEmpty ? "" : "  \(r.detail)")) }
            done += results
        }
        report.trials = done
        report.udpOk = done.contains { $0.route.transport == .h3 && $0.works }
        return finish()
    }

    private func finish() -> Report {
        say("")
        report.summary = interpret()
        say("结论：" + report.summary)
        try? report.text.write(to: Paths.file("diagnose.txt"), atomically: true, encoding: .utf8)
        return report
    }

    private func interpret() -> String {
        if !report.directOk {
            return "这台 Mac 现在连普通网站都打不开。先确认连上了 Wi-Fi，并在浏览器里完成校园网登录（认证页面），再重新诊断。"
        }
        if let best = report.best {
            let others = Array(Set(report.trials.filter { $0.works && $0.sni != best.sni }.map(\.sni))).sorted()
            var s: String
            if best.route == .direct && best.sni == currentSni {
                s = "当前伪装域名 \(best.sni) 用参考项目的方式（默认入口）就能连上，直接点「开启」。"
            } else if best.route == .direct {
                s = "当前伪装域名 \(currentSni) 连不上，换成 \(best.sni) 就行：点「使用 \(best.sni)」。"
            } else {
                s = "这个网络拦了默认的连接方式，但「\(best.route.label)」配伪装域名 \(best.sni) 能连上。点「开启」时 App 会自动找到这种方式"
                    + (best.sni != currentSni ? "（先点「使用 \(best.sni)」换上这个伪装域名）。" : "。")
            }
            if !others.isEmpty { s += "其他可用的伪装域名：" + others.joined(separator: "、") + "。" }
            return s
        }
        let tcpBlocked = report.tcp[Route.defaultH2Entry] == false && report.tcp["162.159.198.3"] == false
        if tcpBlocked { return "这个网络按 IP 封了 WARP 的所有入口（TCP 443 不通），换伪装域名没有用。请换网络（例如手机热点）。" }
        let defaultBlocked = report.handshakes["consumer-masque.cloudflareclient.com"].map { $0 != nil } ?? false
        let disguisedOk = report.handshakes["www.cloudflare.com"].map { $0 == nil } ?? false
        if defaultBlocked && disguisedOk {
            return "这个网络按 SNI 封锁 WARP（伪装域名能解决的情况），但测试的几种方式都没建成隧道。在窗口里换一个常见网站的域名（例如 www.microsoft.com）再诊断，并把 diagnose.txt 发给开发者。"
        }
        if !disguisedOk && defaultBlocked {
            return "到 WARP 入口的握手不管用什么域名都被重置，这个网络可能深度检测流量。请换网络。"
        }
        return "入口和握手都正常，但隧道没建成。点「错误详情」或「打开日志」看 usque 的错误，发给开发者。"
    }

    /// test-sni.sh: a temporary usque on its own port (and relay), then a trace through it.
    static func test(_ t: Trial, socksPort: UInt16, relayPort: UInt16) -> Trial {
        var t = t
        let log = Paths.file("diagnose-usque-\(socksPort).log")
        let runtime = Paths.file("diagnose-runtime-\(socksPort).json")
        var relay: HelloRelay?
        var p: Process?
        defer {
            Helper.stop(p)
            relay?.stop()
            try? FileManager.default.removeItem(at: log)
            try? FileManager.default.removeItem(at: runtime)
        }
        do {
            if t.route.usesRelay {
                let r = HelloRelay(entry: t.route.entry ?? Route.defaultH2Entry, fragment: t.route.fragment, port: relayPort)
                try r.start(); relay = r
            }
            let config = try Helper.routeConfig(t.route, runtime: runtime)
            p = try Helper.launch(Paths.usque, Helper.usqueArguments(config: config, port: socksPort, sni: t.sni, route: t.route, relayPort: relayPort), log: log)
            let until = Date().addingTimeInterval(20)
            while Date() < until {
                sleep(2)
                let trace = Net.trace(proxy: "socks5h://127.0.0.1:\(socksPort)", timeout: 6)
                if Net.isWarp(trace) { t.works = true; t.detail = "warp=\(trace["warp"]!) 节点=\(trace["colo"] ?? "?")"; return t }
                if p?.isRunning != true { break }
            }
            t.detail = Helper.lastError(log).map { String($0.prefix(160)) } ?? "20 秒内没有连上"
        } catch { t.detail = "\(error)" }
        return t
    }
}
