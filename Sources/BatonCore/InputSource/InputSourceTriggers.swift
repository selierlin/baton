import AppKit
import Carbon
import Foundation

/// 把系统事件收敛成 reconciler 的动作（R4、R9–R13、R15–R16）。
///
/// 只负责「什么时候该重新决策」，不决策也不切源：
/// - 前台 App 激活（EventHub 已做 App 级去重）
/// - 切换 Space
/// - 输入源变化通知 + 1s 心跳（都走调用方给的屏蔽后读数口）
/// - 浏览器焦点变化（地址栏 / 网站）
/// - Spotlight 等浮动面板开关
@MainActor
public final class InputSourceTriggers {
    /// 临时输入窗口显示期间及关闭后 0.5s 内，Baton 自己的激活事件要丢弃。
    /// 由 Switcher 注入；没有临时窗口时保持 false。
    public var suppressesOwnActivation: () -> Bool = { false }

    private let hub: EventHub
    private let reconciler: InputSourceReconciler
    private let configuration: () -> InputSourceConfiguration
    private let readSource: () -> InputSourceID?
    private let ownBundleID: String

    private var started = false
    private var eventTask: Task<Void, Never>?
    private var tisObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var heartbeatTimer: Timer?
    private var browserFallbackWork: DispatchWorkItem?
    private let focusWatcher = BrowserFocusWatcher()
    private let panelWatcher = SpotlightPanelWatcher()
    private var lastFrontPID: pid_t?
    private var lastBrowserContext: InputSourceContext?

    public init(hub: EventHub,
                reconciler: InputSourceReconciler,
                configuration: @escaping () -> InputSourceConfiguration,
                readSource: @escaping () -> InputSourceID?,
                ownBundleID: String = Bundle.main.bundleIdentifier ?? "") {
        self.hub = hub
        self.reconciler = reconciler
        self.configuration = configuration
        self.readSource = readSource
        self.ownBundleID = ownBundleID
    }

    public func start() {
        guard !started else {
            syncFocusWatcher()
            return
        }
        started = true

        eventTask = Task { [weak self] in
            guard let self else { return }
            for await event in self.hub.events(buffering: 8) {
                guard case .frontAppChanged(let app) = event else { continue }
                self.handleActivation(app)
            }
        }

        tisObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportExternalSourceChange() }
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconsiderCurrentApp() }
        }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportExternalSourceChange() }
        }
        // 菜单展开、拖窗口时 RunLoop 默认模式会停，心跳要挂 .common
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer

        panelWatcher.onStateChange = { [weak self] open in
            self?.handlePanel(open)
        }
        panelWatcher.start()

        focusWatcher.onChange = { [weak self] context, key in
            self?.handleFocus(context, key: key)
        }
        syncFocusWatcher()

        reconciler.send(.start)
    }

    public func stop() {
        guard started else { return }
        started = false
        eventTask?.cancel()
        eventTask = nil

        browserFallbackWork?.cancel()
        browserFallbackWork = nil

        if let tisObserver {
            DistributedNotificationCenter.default().removeObserver(tisObserver)
        }
        tisObserver = nil
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        spaceObserver = nil

        heartbeatTimer?.invalidate()
        heartbeatTimer = nil

        focusWatcher.stop()
        focusWatcher.onChange = nil
        panelWatcher.stop()
        panelWatcher.onStateChange = nil

        lastFrontPID = nil
        lastBrowserContext = nil
    }

    /// 设置页改了规则/默认源后调用：重挂 watcher，并让 reconciler 用当前上下文重算一次。
    public func rulesChanged() {
        syncFocusWatcher()
        reconciler.send(.rulesChanged)
    }

    // MARK: - 事件

    private func handleActivation(_ app: FrontApp) {
        guard started else { return }
        if !ownBundleID.isEmpty, app.bundleID == ownBundleID { return }
        // 开发版/裸二进制没有 bundle id，临时窗口期间靠这个兜住
        if app.bundleID == nil, suppressesOwnActivation() { return }
        if app.pid == lastFrontPID { return }
        lastFrontPID = app.pid

        let bundleID = app.bundleID ?? "pid:\(app.pid)"
        browserFallbackWork?.cancel()
        browserFallbackWork = nil

        guard browserWorkEnabled(), BrowserContextReader.isSupported(app.bundleID) else {
            send(.app(bundleID: bundleID))
            return
        }

        // 浏览器：等焦点读取给出地址栏/网站。AX 读不到时 1s 后回落成 App 上下文，
        // 避免「浏览器永远停在旧状态」。
        scheduleBrowserFallback(bundleID: bundleID)
    }

    private func handleFocus(_ focus: BrowserContext, key: String) {
        guard started, !panelWatcher.isOpen, !key.isEmpty else { return }
        // 有辅助功能权限时的 unknown 是焦点迁移的中间态（地址栏 ↔ 网页），
        // 不要用 App 上下文覆盖网站上下文；1s 回落工作项会兜住持续读不到的情况。
        if Self.isTransientUnknown(focus, axTrusted: AXIsProcessTrusted()) { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != ownBundleID,
              BrowserContextReader.isSupported(app.bundleIdentifier) else {
            return
        }

        browserFallbackWork?.cancel()
        browserFallbackWork = nil

        let bundleID = app.bundleIdentifier ?? key
        let context = Self.makeContext(bundleID: bundleID, focus: focus)
        if case .browser = context {
            lastBrowserContext = context
        }
        send(context)
    }

    private func handlePanel(_ open: Bool) {
        guard started else { return }
        browserFallbackWork?.cancel()
        browserFallbackWork = nil

        if open {
            let bundleID = panelWatcher.activeBundleID
                ?? SpotlightPanelWatcher.bundleIDs.sorted().first
                ?? "com.apple.Spotlight"
            send(.floatingApp(bundleID: bundleID))
        } else {
            lastFrontPID = nil
            reconsiderCurrentApp()
        }
    }

    private func reportExternalSourceChange() {
        guard started, let source = readSource() else { return }
        reconciler.send(.sourceChanged(source))
    }

    /// Space 切换、面板关闭后重新判断当前 App。
    private func reconsiderCurrentApp() {
        guard started, !panelWatcher.isOpen else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        if !ownBundleID.isEmpty, app.bundleIdentifier == ownBundleID { return }

        let bundleID = app.bundleIdentifier ?? "pid:\(app.processIdentifier)"
        if let lastBrowserContext, lastBrowserContext.bundleID == bundleID {
            send(lastBrowserContext)
        } else {
            send(.app(bundleID: bundleID))
        }
    }

    private func send(_ context: InputSourceContext) {
        reconciler.send(.contextChanged(context))
    }

    private func scheduleBrowserFallback(bundleID: String) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.started, !self.panelWatcher.isOpen else { return }
                // 焦点一直读不到（没授权/浏览器结构变了）：退回 App 级规则
                self.send(.app(bundleID: bundleID))
            }
        }
        browserFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// R16：浏览器焦点链只在配了地址栏或网站规则时才需要。
    private func browserWorkEnabled() -> Bool {
        let configuration = configuration()
        return configuration.addressBarSourceID != nil || !configuration.browserRules.isEmpty
    }

    private func syncFocusWatcher() {
        guard started else { return }
        let configuration = configuration()
        let browserWork = configuration.addressBarSourceID != nil || !configuration.browserRules.isEmpty
        focusWatcher.watchesBrowsers = browserWork
        focusWatcher.needsHost = !configuration.browserRules.isEmpty
        // v2 没有 App 输入框规则，普通 App 不需要读 AX
        focusWatcher.appBundleIDs = []
        if browserWork {
            focusWatcher.start()
        } else {
            focusWatcher.stop()
        }
    }

    /// 读不到焦点但权限正常：等下一次 tick，不改变上下文。
    static func isTransientUnknown(_ focus: BrowserContext, axTrusted: Bool) -> Bool {
        focus.kind == .unknown && axTrusted
    }

    static func makeContext(bundleID: String, focus: BrowserContext) -> InputSourceContext {
        switch focus.kind {
        case .unknown:
            // 没权限或读不到：降级成 App 级，不套网站规则（R13/R16）
            return .app(bundleID: bundleID)
        case .addressBar:
            return .browser(bundleID: bundleID, host: nil, url: nil, isFocusedOnAddressBar: true)
        case .page, .field:
            return .browser(bundleID: bundleID, host: focus.host, url: nil, isFocusedOnAddressBar: false)
        }
    }
}
