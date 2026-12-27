import SwiftUI
import AppKit
import CommittoCore

@main
struct CommittoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings { SettingsView().environment(AppModel.shared).frame(width: 640, height: 480) }
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("New Window") { WindowManager.shared.openWindow(nil) }.keyboardShortcut("n", modifiers: .command)
                    Button("New Tab") { WindowManager.shared.openTab(nil) }.keyboardShortcut("t", modifiers: .command)
                    Button("New Repository…") { WindowManager.shared.activeModel.showNewRepo = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                }
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { UpdateModel.shared.checkNow() }
                }
                CommandGroup(replacing: .help) {
                    Button("Keyboard Shortcuts") { WindowManager.shared.activeModel.showShortcuts = true }.keyboardShortcut("/", modifiers: .command)
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusController: StatusItemController?
    private let memoryPressure = MemoryPressureMonitor()
    var windowController: MainWindowController? { WindowManager.shared.main }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel.shared
        WindowManager.shared.main = MainWindowController(model: model, primary: true)
        statusController = StatusItemController(model: model) { [weak self] in self?.windowController?.show() }
        model.openMainWindow = { [weak self] in self?.windowController?.show() }
        model.openNewWindow = { WindowManager.shared.openWindow($0) }
        model.closePopover = { [weak self] in self?.statusController?.close() }
        memoryPressure.start()
        Task { await model.bootstrap(); AmbientCI.shared.start { await AppModel.watchedCIPaths() } }
        MCPHost.shared.start()
        let updates = UpdateModel.shared
        updates.activity = { await WindowManager.shared.updateActivity() }
        UpdateHub.shared.service = AppUpdateService()
        updates.start()
        if !UserDefaults.standard.bool(forKey: "menuBarOnly") { windowController?.show() }
    }
    func applicationWillTerminate(_ notification: Notification) { statusController?.tearDown(); AmbientCI.shared.stop(); ProcessSupervisor.shared.terminateAll() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { windowController?.show(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// The main window (shared model, menu-bar popover) plus any extra windows, each with a model of its own,
/// so two repositories can be open side by side.
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    var main: MainWindowController?
    private var extra: [MainWindowController] = []

    var allModels: [AppModel] { ([main] + extra).compactMap { $0?.model } }

    /// The model of the window in front, for menu commands; the main model when no window is key.
    var activeModel: AppModel {
        (extra.first { $0.isKey } ?? main)?.model ?? AppModel.shared
    }

    /// Opens a tab in the front window; `url` nil starts on that window's repository.
    func openTab(_ url: URL?) {
        let front = (extra.first { $0.isKey } ?? main)?.visibleWindow
        openWindow(url, tabbedWith: front)
    }

    /// Opens a new window; `url` nil starts on the main window's repository.
    func openWindow(_ url: URL?, tabbedWith host: NSWindow? = nil) {
        let target = url ?? activeModel.current?.url
        let model = AppModel()
        let controller = MainWindowController(model: model, primary: false)
        controller.onClose = { [weak self, weak controller] in
            model.shutdown()
            self?.extra.removeAll { $0 === controller }
        }
        model.openMainWindow = { [weak controller] in controller?.show() }
        model.openNewWindow = { [weak self] in self?.openWindow($0) }
        extra.append(controller)
        controller.show(tabbedWith: host)
        Task {
            await model.refreshRecents()
            if let target { await model.open(target) }
            model.startAutoFetch()
        }
    }
}

/// Implementing `newWindowForTab` is what puts the "+" button in the tab bar.
final class TabbingWindow: NSWindow {
    override func newWindowForTab(_ sender: Any?) { WindowManager.shared.openTab(nil) }
}

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    let model: AppModel
    private let primary: Bool
    var onClose: (() -> Void)?
    var isKey: Bool { window?.isKeyWindow == true }
    init(model: AppModel, primary: Bool = true) { self.model = model; self.primary = primary }

    func windowWillClose(_ notification: Notification) {
        guard !primary else { return }
        onClose?(); onClose = nil
    }

    var visibleWindow: NSWindow? { window?.isVisible == true ? window : nil }

    /// Tab titles follow the repository; the title is hidden in the toolbar.
    private func trackTitle() {
        withObservationTracking { window?.title = model.current?.name ?? "Committo" } onChange: { [weak self] in
            Task { @MainActor in self?.trackTitle() }
        }
    }

    func show(tabbedWith tabHost: NSWindow? = nil) {
        if window == nil {
            let host = NSHostingController(rootView: MainWindow().environment(model))
            let w = TabbingWindow(contentViewController: host)
            w.title = "Committo"
            w.titleVisibility = .hidden  // keep the name for the Window menu, not in the toolbar
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.setContentSize(NSSize(width: 1220, height: 780))
            w.minSize = NSSize(width: 900, height: 600)
            w.delegate = self
            if primary {
                w.setFrameAutosaveName("CommittoMain")
                w.center()
            } else {
                w.isReleasedWhenClosed = false
                if let front = WindowManager.shared.main?.frame ?? NSApp.keyWindow?.frame {
                    w.setFrame(front, display: false)
                    w.setFrameTopLeftPoint(NSPoint(x: front.minX + 28, y: front.maxY - 28))
                } else { w.center() }
            }
            w.tabbingIdentifier = "CommittoMain"
            window = w
            trackTitle()
            if let tabHost { tabHost.addTabbedWindow(w, ordered: .above) }
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    var frame: NSRect? { window?.isVisible == true ? window?.frame : nil }
}

/// Menu-bar icon + NSPopover. NSPopover (rather than MenuBarExtra's window) gives the native arrow
/// that visually links the popover to the status icon.
@MainActor
final class StatusItemController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model: AppModel
    private var monitor: Any?
    private var badgeTimer: Timer?
    private var spinTimer: Timer?
    private var spinStep = 0
    private var badged = false

    init(model: AppModel, openMain: @escaping () -> Void) {
        self.model = model
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 400, height: 560)
        popover.contentViewController = NSHostingController(rootView: PopoverView().environment(model))
        if let b = item.button {
            b.image = Self.icon(badge: false)
            b.target = self; b.action = #selector(toggle(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        badgeTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in Task { @MainActor in self?.updateBadge() } }
        trackCI()
    }

    private func trackCI() {
        let summary = withObservationTracking { AmbientCI.shared.summary } onChange: { [weak self] in
            Task { @MainActor in self?.trackCI() }
        }
        let spin = summary.isBusy && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if spin, spinTimer == nil {
            spinTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.spinStep += 1; self?.redraw(AmbientCI.shared.summary) }
            }
        } else if !spin { spinTimer?.invalidate(); spinTimer = nil }
        redraw(summary)
        item.button?.toolTip = summary.isIdle ? "Committo" : "Committo — CI: \(summary.text)"
    }

    private func redraw(_ summary: CISummary) {
        item.button?.image = Self.icon(badge: badged, spin: summary.isBusy ? CGFloat(spinStep % 12) / 12 : nil, failed: summary.failed > 0)
    }

    /// The approved Committo glyph (docs/assets/menubar.svg, 24-unit grid, y down) drawn as a template image.
    /// `badge` adds a dot at the top left to show live agent or dirty-repo activity.
    /// `spin` (0..<1) draws a turning arc at the left while CI runs; `failed` colors the icon's corner dot red.
    static func icon(badge: Bool, spin: CGFloat? = nil, failed: Bool = false) -> NSImage {
        let side: CGFloat = 18
        let img = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            let u = rect.width / 24
            func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * u, y: y * u) }
            func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> NSBezierPath {
                NSBezierPath(ovalIn: NSRect(x: (x - r) * u, y: (y - r) * u, width: 2 * r * u, height: 2 * r * u))
            }
            // A colored image cannot be a template, so it takes the menu bar's text color itself.
            (failed ? NSColor.labelColor : .black).set()
            let lane = NSBezierPath(); lane.move(to: P(15.5, 21)); lane.line(to: P(15.5, 6.5))
            let branch = NSBezierPath(); branch.move(to: P(8.5, 20.5))
            branch.curve(to: P(15.5, 12.5), controlPoint1: P(8.5, 15.5), controlPoint2: P(15.5, 17))
            let head = disc(15.5, 4.2, 2.5)
            for path in [lane, branch, head] { path.lineWidth = 2.3 * u; path.lineCapStyle = .round; path.stroke() }
            disc(15.5, 12.8, 2.1).fill()
            disc(8.5, 20.2, 1.9).fill()
            if let spin {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: P(5, 12), radius: 3.4 * u, startAngle: spin * 360, endAngle: spin * 360 + 260)
                arc.lineWidth = 1.8 * u; arc.lineCapStyle = .round; arc.stroke()
            }
            if failed { NSColor.systemRed.set(); disc(4.5, 4.5, 3.6).fill() }
            else if badge { disc(4.5, 4.5, 3).fill() }
            return true
        }
        img.isTemplate = !failed
        img.accessibilityDescription = failed ? "Committo, CI failing" : spin != nil ? "Committo, CI running" : "Committo"
        return img
    }

    /// Stops the badge timer and removes the status item; called on quit.
    func tearDown() {
        badgeTimer?.invalidate(); badgeTimer = nil
        spinTimer?.invalidate(); spinTimer = nil
        popover.performClose(nil)
        NSStatusBar.system.removeStatusItem(item)
    }

    func updateBadge() {
        let live = model.recents.contains { $0.dirty > 0 } || model.lens.contains { $0.isLive }
        badged = live
        redraw(AmbientCI.shared.summary)
        let behind = model.recents.reduce(0) { $0 + $1.behind }
        item.button?.title = behind > 0 ? " \(behind)" : ""
    }

    @objc func toggle(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        if popover.isShown { close() } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            Task { await model.refreshRecents() }
        }
    }
    func close() { popover.performClose(nil) }

    private func showMenu() {
        let m = NSMenu()
        m.addItem(withTitle: "Open Committo", action: #selector(openMain), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = m; item.button?.performClick(nil); item.menu = nil
    }
    @objc func openMain() { model.openMainWindow?() }
}
