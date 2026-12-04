import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let c = Controller()
    var window: NSWindow?
    var diagnosticsWindow: NSWindow?
    var statusItem: NSStatusItem?
    var autostart = false
    private var observer: Any?

    func applicationDidFinishLaunching(_ note: Notification) {
        setupStatusItem()
        if !autostart { showWindow() } else { NSApp.setActivationPolicy(.accessory) }
        c.startServices(autostart: autostart)
        observer = c.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshStatusItem() } }
        refreshStatusItem()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.c.emergencyStop()
        }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.c.emergencyStop(); exit(0) }
            source.resume()
            signalSources.append(source)
        }
    }
    private var signalSources: [DispatchSourceSignal] = []

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if c.working { c.quit(); return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ note: Notification) { c.emergencyStop() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = App.name
            w.contentView = NSHostingView(rootView: MainView(c: c, openDiagnostics: { [weak self] in self?.showDiagnostics() }))
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ note: Notification) {
        // Keep running in the menu bar; drop the Dock icon when no window is open.
        if (note.object as? NSWindow) === window { NSApp.setActivationPolicy(.accessory) }
    }

    func showDiagnostics() {
        if diagnosticsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "网络诊断 - \(App.name)"
            w.contentView = NSHostingView(rootView: DiagnosticsView(c: c))
            w.isReleasedWhenClosed = false
            w.center()
            diagnosticsWindow = w
        }
        diagnosticsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        button.image = StatusIcon.make(phase: c.state.phase)
        button.toolTip = "\(App.name)：\(c.title)"
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: "\(c.title) · \(c.state.route == "—" ? c.settings.sni : c.state.route)", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: c.working ? "关闭" : (c.needsSetup ? "同意条款并注册…" : "开启"), action: #selector(toggle), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !c.stopping && !c.registering
        menu.addItem(toggle)
        for (title, sel) in [("打开窗口", #selector(open)), ("网络诊断…", #selector(diagnose))] {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; menu.addItem(i)
        }
        menu.addItem(.separator())
        let q = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q"); q.target = self
        menu.addItem(q)
    }
    @objc func toggle() { if c.needsSetup { showWindow() } else if c.working { c.userStop() } else { c.userStart() } }
    @objc func open() { showWindow() }
    @objc func diagnose() { showDiagnostics() }
    @objc func quit() { c.quit() }
}

/// The cat, small, with a dot for the state.
enum StatusIcon {
    static func make(phase: Phase) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let icon = Look.appIcon
            let r = NSRect(x: 1, y: 1, width: 16, height: 16)
            NSGraphicsContext.current?.imageInterpolation = .high
            let clip = NSBezierPath(ovalIn: r)
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            icon.draw(in: r, from: .zero, operation: .sourceOver, fraction: phase == .off ? 0.55 : 1)
            NSGraphicsContext.restoreGraphicsState()
            let dot = NSRect(x: 12, y: 0, width: 8, height: 8)
            NSColor.white.setFill(); NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSColor(Look.color(phase)).setFill(); NSBezierPath(ovalIn: dot).fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}
