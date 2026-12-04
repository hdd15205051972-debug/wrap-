import Foundation

/// The macOS system proxy (HTTP and HTTPS) for every network service, set with networksetup.
/// What was there before is saved to disk first, so it is restored even after a crash; a proxy
/// someone else set is never overwritten, and one the user changes while connected is kept.
enum SystemProxy {
    struct Saved: Codable {
        var service: String, kind: String, server: String, port: Int, enabled: Bool
        var bypass: [String]?, appliedBypass: [String]?
    }

    static let kinds = ["web", "secureweb"]
    static let localBypass = ["localhost", "127.0.0.1", "::1", "*.local", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
    static var snapshot: URL { Paths.file("proxy-snapshot.json") }
    static let tool = "/usr/sbin/networksetup"

    static func services() throws -> [String] {
        let r = Shell.run(tool, ["-listallnetworkservices"])
        guard r.code == 0 else { throw UserError("无法读取网络服务列表（networksetup）。") }
        return r.out.split(separator: "\n").dropFirst().map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }

    static func get(_ kind: String, _ service: String) throws -> (server: String, port: Int, enabled: Bool, auth: Bool) {
        let r = Shell.run(tool, ["-get\(kind)proxy", service])
        guard r.code == 0, r.out.contains("Enabled:") else { throw UserError("无法读取「\(service)」的代理设置。") }
        var v: [String: String] = [:]
        for line in r.out.split(separator: "\n") {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 { v[String(kv[0])] = kv[1].trimmingCharacters(in: .whitespaces) }
        }
        return (v["Server"] ?? "", Int(v["Port"] ?? "0") ?? 0, v["Enabled"] == "Yes", v["Authenticated Proxy Enabled"] == "1")
    }

    static func bypass(_ service: String) throws -> [String] {
        let r = Shell.run(tool, ["-getproxybypassdomains", service])
        guard r.code == 0 else { throw UserError("无法读取「\(service)」的直连例外。") }
        if r.out.contains("There aren't any") { return [] }
        return r.out.split(separator: "\n").map(String.init)
    }

    static func isOurs(_ server: String, _ port: Int) -> Bool { server == "127.0.0.1" && port == Int(Ports.proxy) }

    static func enable() throws {
        if FileManager.default.fileExists(atPath: snapshot.path) { try restore() }
        var saved: [Saved] = []
        for service in try services() {
            let prior = try bypass(service)
            var applied = prior
            for d in localBypass where !applied.contains(d) { applied.append(d) }
            for kind in kinds {
                let c = try get(kind, service)
                if c.enabled && c.auth { throw UserError("「\(service)」正在使用需要密码的代理，请先关闭它再连接。") }
                if c.enabled && !isOurs(c.server, c.port) {
                    throw UserError("「\(service)」正在使用另一个代理（\(c.server):\(c.port)），可能是旧版 WARP 新开关或其他代理软件。请先关闭它再连接。")
                }
                saved.append(Saved(service: service, kind: kind, server: c.server, port: c.port, enabled: c.enabled, bypass: prior, appliedBypass: applied))
            }
        }
        guard !saved.isEmpty else { throw UserError("没有可用的网络服务。") }
        let data = try JSONEncoder().encode(saved)
        try data.write(to: snapshot, options: .atomic)
        do {
            for s in saved where s.kind == "web" {
                guard Shell.run(tool, ["-setproxybypassdomains", s.service] + (s.appliedBypass ?? [])).code == 0 else {
                    throw UserError("无法设置「\(s.service)」的直连例外。")
                }
            }
            for s in saved {
                guard Shell.run(tool, ["-set\(s.kind)proxy", s.service, "127.0.0.1", String(Ports.proxy)]).code == 0 else {
                    throw UserError("无法设置「\(s.service)」的系统代理。如果系统弹出授权提示，请允许。")
                }
                let c = try get(s.kind, s.service)
                guard isOurs(c.server, c.port), c.enabled else { throw UserError("系统代理没有生效。如果系统弹出授权提示，请允许。") }
            }
        } catch { try? restore(); throw error }
    }

    static func restore() throws {
        guard FileManager.default.fileExists(atPath: snapshot.path) else { return }
        guard let data = try? Data(contentsOf: snapshot), let saved = try? JSONDecoder().decode([Saved].self, from: data) else {
            throw UserError("代理恢复记录损坏。请在「系统设置 → 网络 → 详细信息 → 代理」里关闭 127.0.0.1:\(Ports.proxy)。")
        }
        var failed = false
        for s in saved where s.kind == "web" {
            if let prior = s.bypass, let applied = s.appliedBypass, (try? bypass(s.service)) == applied {
                if Shell.run(tool, ["-setproxybypassdomains", s.service] + (prior.isEmpty ? ["Empty"] : prior)).code != 0 { failed = true }
            }
        }
        for s in saved {
            guard let c = try? get(s.kind, s.service) else { failed = true; continue }
            guard isOurs(c.server, c.port) else { continue } // changed by the user since: leave it
            if !s.server.isEmpty && s.port > 0 {
                if Shell.run(tool, ["-set\(s.kind)proxy", s.service, s.server, String(s.port)]).code != 0 { failed = true }
            }
            if Shell.run(tool, ["-set\(s.kind)proxystate", s.service, s.enabled ? "on" : "off"]).code != 0 { failed = true }
        }
        if failed { throw UserError("部分系统代理没能恢复，请到「系统设置 → 网络」检查代理设置。") }
        try? FileManager.default.removeItem(at: snapshot)
    }

    /// True when some network service currently uses this app's proxy.
    static func active() -> Bool {
        guard let list = try? services() else { return false }
        return list.contains { s in kinds.contains { k in (try? get(k, s)).map { $0.enabled && isOurs($0.server, $0.port) } ?? false } }
    }
}
