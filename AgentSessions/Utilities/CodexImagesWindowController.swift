import SwiftUI
import AppKit
import Combine

@MainActor
final class CodexImagesWindowController: NSObject, NSWindowDelegate {
    static let shared = CodexImagesWindowController()

    private var window: NSWindow?
    private var hostingView: AppearanceHostingView?
    private var currentSession: Session?
    private let viewModel = ImageBrowserViewModel()
    private var distributedObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    private var lastAppAppearanceRaw: String = UserDefaults.standard.string(forKey: "AppAppearance") ?? AppAppearance.system.rawValue
    /// New and changed sessions from the index while the window is open.
    private var sessionsSubscription: AnyCancellable?
    /// Re-checks the session files in scope while the window is on screen, so
    /// images an agent adds show up without reopening the window.
    private var refreshTimer: Timer?
    private static let refreshInterval: TimeInterval = 5

    func show(session: Session, unified: UnifiedSessionIndexer) {
        currentSession = session
        viewModel.sessionsProvider = { [weak unified] in unified?.allSessions }
        viewModel.updateSessions(allSessions: unified.allSessions, seedSession: session)
        sessionsSubscription = unified.$allSessions
            .dropFirst()
            .throttle(for: .seconds(2), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.viewModel.refresh() }
        startRefreshTimer()
        let wrapped = AnyView(CodexImagesWindowRoot(viewModel: viewModel))

        if let win = window, let hv = hostingView {
            hv.rootView = wrapped
            applyAppearance(forceRedraw: true)
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            viewModel.markWindowShown()
            return
        }

        let hv = AppearanceHostingView(rootView: wrapped)
        // The gallery's filters and actions are a SwiftUI toolbar; title and
        // image-count subtitle come from the view too.
        hv.sceneBridgingOptions = [.toolbars, .title]
        hv.onAppearanceChanged = { [weak self] in
            Task { @MainActor in
                self?.handleEffectiveAppearanceChange()
            }
        }

        let win = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.contentView = hv
        win.title = String(localized: "Image Browser", comment: "Title of the image browser window.")
        win.isReleasedWhenClosed = false
        let autosaveName = "CodexImagesWindow"
        win.setFrameAutosaveName(autosaveName)
        win.isRestorable = true
        win.minSize = NSSize(width: 720, height: 480)
        if !win.setFrameUsingName(autosaveName) {
            win.setContentSize(NSSize(width: 920, height: 640))
            win.center()
        }
        win.delegate = self
        self.window = win
        self.hostingView = hv
        applyAppearance(forceRedraw: false)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        viewModel.markWindowShown()

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleEffectiveAppearanceChange()
            }
        }

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppearancePreferenceChange()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win == window {
            window = nil
            hostingView = nil
            currentSession = nil
            sessionsSubscription = nil
            refreshTimer?.invalidate()
            refreshTimer = nil
            if let o = distributedObserver { DistributedNotificationCenter.default().removeObserver(o) }
            distributedObserver = nil
            if let o = defaultsObserver { NotificationCenter.default.removeObserver(o) }
            defaultsObserver = nil
        }
    }

    func sendToBack() {
        window?.orderBack(nil)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let window = self.window, window.occlusionState.contains(.visible) else { return }
                self.viewModel.refresh()
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }
}

private struct CodexImagesWindowRoot: View {
    @ObservedObject var viewModel: ImageBrowserViewModel
    @AppStorage("AppAppearance") private var appAppearanceRaw: String = AppAppearance.system.rawValue

    var body: some View {
        let content = CodexSessionImagesGalleryView(viewModel: viewModel)

        let appAppearance = AppAppearance(rawValue: appAppearanceRaw) ?? .system
        Group {
            switch appAppearance {
            case .light: content.preferredColorScheme(.light)
            case .dark: content.preferredColorScheme(.dark)
            case .system: content
            }
        }
    }
}

private extension CodexImagesWindowController {
    func handleEffectiveAppearanceChange() {
        let raw = UserDefaults.standard.string(forKey: "AppAppearance") ?? AppAppearance.system.rawValue
        let appAppearance = AppAppearance(rawValue: raw) ?? .system
        guard appAppearance == .system else { return }
        applyAppearance(forceRedraw: true)
    }

    func handleAppearancePreferenceChange() {
        let raw = UserDefaults.standard.string(forKey: "AppAppearance") ?? AppAppearance.system.rawValue
        guard raw != lastAppAppearanceRaw else { return }
        lastAppAppearanceRaw = raw
        applyAppearance(forceRedraw: true)
    }

    func applyAppearance(forceRedraw: Bool) {
        let raw = UserDefaults.standard.string(forKey: "AppAppearance") ?? AppAppearance.system.rawValue
        let appAppearance = AppAppearance(rawValue: raw) ?? .system
        switch appAppearance {
        case .system:
            window?.appearance = nil
        case .light:
            window?.appearance = NSAppearance(named: .aqua)
        case .dark:
            window?.appearance = NSAppearance(named: .darkAqua)
        }
        guard forceRedraw, let hv = hostingView else { return }
        hv.needsLayout = true
        hv.setNeedsDisplay(hv.bounds)
        hv.displayIfNeeded()
    }
}
