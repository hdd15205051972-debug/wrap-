import AppKit
import SwiftUI

enum Look {
    static func color(_ phase: Phase) -> Color {
        switch phase {
        case .on: return Color(red: 0.20, green: 0.70, blue: 0.35)
        case .connecting, .reconnecting, .registering, .stopping: return Color(red: 0.16, green: 0.45, blue: 0.90)
        case .error: return Color(red: 0.88, green: 0.45, blue: 0.10)
        case .off: return Color.gray
        }
    }
    static var appIcon: NSImage {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "png"), let img = NSImage(contentsOf: url) { return img }
        if let p = ProcessInfo.processInfo.environment["WARPCAT_ICON"], let img = NSImage(contentsOfFile: p) { return img }
        return NSApp.applicationIconImage ?? NSImage()
    }
}

/// The cat in a ring that shows the state.
struct StatusRing: View {
    let phase: Phase
    let busy: Bool
    @State private var spin = false

    init(phase: Phase, busy: Bool) { self.phase = phase; self.busy = busy }

    var body: some View {
        ZStack {
            Image(nsImage: Look.appIcon)
                .resizable().interpolation(.high).scaledToFill()
                .frame(width: 112, height: 112)
                .frame(width: 92, height: 92)
                .clipShape(Circle())
                .saturation(phase == .off ? 0 : 1)
                .opacity(busy ? 0.75 : 1)
            Circle()
                .trim(from: 0, to: busy ? 0.7 : 1)
                .stroke(Look.color(phase), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .frame(width: 104, height: 104)
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(busy ? .linear(duration: 1.2).repeatForever(autoreverses: false) : .default, value: spin)
            if phase == .on || phase == .error {
                Image(systemName: phase == .on ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white, Look.color(phase))
                    .background(Circle().fill(.white).frame(width: 22, height: 22))
                    .offset(x: 36, y: 36)
            }
        }
        .frame(width: 112, height: 112)
        .onAppear { spin = busy }
        .onChange(of: busy) { spin = $0 }
    }
}

struct MainView: View {
    @ObservedObject var c: Controller
    var openDiagnostics: () -> Void = {}
    @State private var sniText = ""
    @State private var sniError: String?
    @State private var editing = false
    @FocusState private var sniFocused: Bool

    init(c: Controller, openDiagnostics: @escaping () -> Void = {}) { self.c = c; self.openDiagnostics = openDiagnostics }

    var body: some View {
        VStack(spacing: 0) {
            header
            StatusRing(phase: c.state.phase, busy: c.busy).padding(.top, 14)
            Text(c.title).font(.system(size: 22, weight: .bold)).padding(.top, 8)
            Text(c.state.message)
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 32)
                .padding(.top, 4)
            if let detail = c.state.detail, !detail.isEmpty, c.state.phase == .error || c.state.phase == .reconnecting {
                Button("错误详情") { showDetail(detail) }.buttonStyle(.link).font(.system(size: 12)).padding(.top, 2)
            }
            sniSection.padding(.top, 14)
            infoCard.padding(.top, 12)
            Toggle(isOn: Binding(get: { c.settings.autoConnect }, set: { c.setAutoConnect($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("开机时自动连接").font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    Text("睡眠唤醒、网络恢复后也会自动重连").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch).disabled(c.needsSetup)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            mainButton.padding(.top, 14)
            HStack {
                Button("网络诊断", action: openDiagnostics).buttonStyle(.link)
                Spacer()
                Button("打开日志") { NSWorkspace.shared.open(Paths.data) }.buttonStyle(.link)
                Button("退出") { c.quit() }.buttonStyle(.link).padding(.leading, 12)
            }
            .font(.system(size: 12)).padding(.top, 10)
            Text(c.needsSetup ? "首次使用将向 Cloudflare 注册属于你自己的免费账号。" : "系统代理 127.0.0.1:" + String(Ports.proxy) + " · 服务器公钥校验保持开启")
                .font(.system(size: 10)).foregroundStyle(.tertiary).padding(.top, 10)
            if c.needsSetup {
                Link("Cloudflare 服务条款", destination: URL(string: "https://www.cloudflare.com/terms/")!).font(.system(size: 10))
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .frame(width: 400)
        .onAppear { sniText = c.settings.sni }
        .onChange(of: c.settings.sni) { v in if !sniFocused { sniText = v } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: Look.appIcon).resizable().interpolation(.high).frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 1) {
                Text(App.name).font(.system(size: 17, weight: .bold))
                Text("MASQUE · 伪装域名 · 自动换连接方式").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var sniSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("伪装域名（TLS 握手里显示的域名）").font(.system(size: 12)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("www.cloudflare.com", text: $sniText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($sniFocused)
                    .onSubmit(apply)
                    .disableAutocorrection(true)
                    .accessibilityIdentifier("SniField")
                Button("应用", action: apply).accessibilityIdentifier("ApplySni")
            }
            Text(sniError ?? "任何时候都能改。连接中点「应用」只会重启隧道，系统代理不断开。")
                .font(.system(size: 11)).foregroundStyle(sniError == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func apply() {
        do {
            sniText = try c.applySni(sniText)
            sniError = nil
        } catch { sniError = "\(error)" } // keep what they typed
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            row("出口 IP", c.state.ip, mono: true)
            Divider()
            row("节点", c.state.colo, mono: true)
            Divider()
            row("连接方式", c.state.route, mono: false)
        }
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
    }

    private func row(_ key: String, _ value: String, mono: Bool) -> some View {
        HStack {
            Text(key).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).font(.system(size: 12, design: mono ? .monospaced : .default))
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        .frame(height: 32)
    }

    private var mainButton: some View {
        let label = c.working ? (c.registering ? "注册中…" : "关闭") : (c.needsSetup ? "同意条款并注册" : "开启")
        let enabled = !(c.stopping || c.registering)
        return Button {
            if c.working { c.userStop() } else { c.userStart() }
        } label: {
            Text(label)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(c.working ? Color(red: 0.85, green: 0.22, blue: 0.18) : Color(red: 0.12, green: 0.42, blue: 0.85)))
                .opacity(enabled ? 1 : 0.5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("MainButton")
    }

    private func showDetail(_ detail: String) {
        let text = "状态：\(c.state.message)\n\nusque 的错误：\n\(detail)\n\n日志文件夹：\(Paths.data.path)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let alert = NSAlert()
        alert.messageText = "错误详情（已复制）"
        alert.informativeText = text
        alert.runModal()
    }
}

struct DiagnosticsView: View {
    @ObservedObject var c: Controller
    @State private var output = ""
    @State private var best: Diagnostics.Trial?
    @State private var used = false

    init(c: Controller) { self.c = c }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(output.isEmpty ? "正在开始…" : output)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                        .id("end")
                }
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.1)))
                .onChange(of: output) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            HStack {
                if let best, best.sni != c.settings.sni {
                    Button(used ? "已改用 \(best.sni)" : "使用 \(best.sni)") {
                        _ = try? c.applySni(best.sni); used = true
                    }.disabled(used)
                }
                Spacer()
                Button("重新诊断", action: begin).disabled(c.diagnosing)
                Button("复制结果") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(output, forType: .string)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 560, minHeight: 420)
        .onAppear(perform: begin)
    }

    private func begin() {
        guard !c.diagnosing else { return }
        output = ""; best = nil; used = false
        c.diagnose(line: { output += $0 + "\n" }, done: { report in
            best = report.best
            output += "\n结果已保存到 diagnose.txt（点主窗口的「打开日志」可以找到）。\n"
        })
    }
}
