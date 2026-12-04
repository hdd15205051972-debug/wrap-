import AppKit

func option(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
let args = CommandLine.arguments
if args.contains("--self-test") { exit(SelfTest.units(option("--out"))) }
if args.contains("--connect-test") { exit(SelfTest.connect(option("--out"))) }
if args.contains("--diagnose-test") { exit(SelfTest.diagnose(option("--out"))) }

let app = NSApplication.shared
if args.contains("--screenshots") {
    app.setActivationPolicy(.prohibited)
    exit(SelfTest.screenshots(option("--screenshots") ?? "screenshots", option("--out")))
}

// One copy at a time: a second launch shows the first one's window.
if let other = NSRunningApplication.runningApplications(withBundleIdentifier: App.bundleID).first(where: { $0.processIdentifier != getpid() }) {
    other.activate(options: [])
    exit(0)
}

let delegate = AppDelegate()
// Started by macOS at login (登录项): connect quietly from the menu bar.
let event = NSAppleEventManager.shared().currentAppleEvent
delegate.autostart = args.contains("--autostart") || (event?.eventID == AEEventID(kAEOpenApplication)
    && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem))
app.delegate = delegate

// Edit menu, so ⌘C / ⌘V / ⌘A work in the 伪装域名 field.
let mainMenu = NSMenu()
let appItem = NSMenuItem(); mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "隐藏 \(App.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "退出 \(App.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
let editItem = NSMenuItem(); mainMenu.addItem(editItem)
let edit = NSMenu(title: "编辑")
edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
edit.addItem(.separator())
edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = edit
app.mainMenu = mainMenu
app.run()
