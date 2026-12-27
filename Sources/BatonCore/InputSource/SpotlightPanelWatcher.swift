import AppKit
import os

/// 盯住 ⌘空格 打开的 Spotlight 面板，开 / 合各回调一次。
///
/// Spotlight 是 `.accessory` 进程：面板弹出时 `frontmostApplication` 往往还是原来的 App，
/// `didActivateApplicationNotification` 不会发，所以按 App 切输入法那一套永远看不到它。
/// 这里照 Input Source Pro 的思路：给 Spotlight 挂 AX 窗口通知拿到「可能开了」的信号，
/// 再用系统级 AX 的 `AXFocusedApplication` 确认它是不是真的拿到了键盘焦点。
///
/// 需要「辅助功能」权限。没有权限时 `start()` 静默返回，下次配置变化会再试一次。
@MainActor
final class SpotlightPanelWatcher {
    /// 新旧两代 Spotlight。macOS 27 起 Spotlight 交给 Siri AI（com.apple.campo）承载。
    nonisolated static let bundleIDs: Set<String> = ["com.apple.Spotlight", "com.apple.campo"]

    nonisolated static func isSpotlight(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }

    /// 只在状态真的变了时回调。
    var onStateChange: ((Bool) -> Void)?

    private(set) var isOpen = false
    /// 面板打开时拿到焦点的那个进程的 bundle id。新旧 Spotlight 的 id 不同，
    /// v2 的浮动 App 规则要按真实 id 匹配。
    private(set) var activeBundleID: String?

    private var running = false
    private var observers: [pid_t: AXObserver] = [:]
    private var launchTask: Task<Void, Never>?
    private var terminateTask: Task<Void, Never>?
    private var evaluateWork: DispatchWorkItem?
    private var followUpWork: DispatchWorkItem?
    /// 已经挂过「销毁」通知的窗口（CFHash）。面板每次打开都是新窗口，关掉时清空
    private var observedWindows: Set<CFHashCode> = []
    private let log = Logger(subsystem: "com.selier.baton", category: "inputsource")

    func start() {
        guard !running else { return }
        guard AXIsProcessTrusted() else {
            log.info("没有辅助功能权限，Spotlight 面板检测未启动")
            return
        }
        running = true
        attachRunning()

        // Spotlight 是按需启动/退出的，进程换了要重新挂观察者
        let center = NSWorkspace.shared.notificationCenter
        launchTask = Task { [weak self] in
            for await note in center.notifications(named: NSWorkspace.didLaunchApplicationNotification) {
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      Self.isSpotlight(app.bundleIdentifier) else { continue }
                self?.attach(pid: app.processIdentifier)
            }
        }
        terminateTask = Task { [weak self] in
            for await note in center.notifications(named: NSWorkspace.didTerminateApplicationNotification) {
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      Self.isSpotlight(app.bundleIdentifier) else { continue }
                self?.detach(pid: app.processIdentifier)
            }
        }

        // 启动时面板可能本来就开着（比如刚授完权）
        scheduleEvaluate(after: 0.1)
        log.info("Spotlight 面板检测已启动")
    }

    func stop() {
        guard running else { return }
        running = false
        evaluateWork?.cancel()
        evaluateWork = nil
        followUpWork?.cancel()
        followUpWork = nil

        launchTask?.cancel()
        launchTask = nil
        terminateTask?.cancel()
        terminateTask = nil

        for pid in Array(observers.keys) {
            detach(pid: pid)
        }
        // 停掉不代表面板关了，不回调——由服务自己重置状态
        isOpen = false
        activeBundleID = nil
    }

    private func attachRunning() {
        for app in NSWorkspace.shared.runningApplications where Self.isSpotlight(app.bundleIdentifier) {
            attach(pid: app.processIdentifier)
        }
    }

    private func attach(pid: pid_t) {
        guard observers[pid] == nil else { return }
        var created: AXObserver?
        guard AXObserverCreate(pid, spotlightAXCallback, &created) == .success,
              let observer = created else {
            log.error("挂 Spotlight AX 通知失败（pid \(pid)）")
            ActionLog.fail("input.panel.attach", "create-failed pid=\(pid)")
            return
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.notifications {
            let error = AXObserverAddNotification(observer, app, name as CFString, refcon)
            if error != .success {
                log.error("Spotlight AX 通知注册失败：\(name as String) error=\(error.rawValue)")
                ActionLog.fail("input.panel.attach", "notify-failed name=\(name) error=\(error.rawValue)")
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
        ActionLog.state("input.panel.attach", "pid=\(pid)")
    }

    private func detach(pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        let app = AXUIElementCreateApplication(pid)
        for name in Self.notifications {
            AXObserverRemoveNotification(observer, app, name as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    /// 窗口销毁通知必须挂在窗口元素本身上，挂在 App 元素上收不到。
    /// 每次确认面板开着时补挂一次，面板关掉才能及时切回原输入法。
    /// AXObserver 回调里只拿得到 CF 对象、跨隔离域会被判成 data race，
    /// 所以挂窗口这一步放在主线程的 evaluate 里做。
    private func observeCurrentWindows() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for (pid, observer) in observers {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { continue }
            for window in windows {
                let key = CFHash(window)
                guard observedWindows.insert(key).inserted else { continue }
                AXObserverAddNotification(observer, window,
                                          kAXUIElementDestroyedNotification as CFString,
                                          refcon)
            }
        }
    }

    /// AX 通知会连续来（打开面板时窗口创建 + 焦点变化），去抖成一次判断。
    /// 留 50ms 是因为「窗口刚建出来」和「焦点真的落到面板上」之间有时序差。
    fileprivate func scheduleEvaluate(after delay: TimeInterval = 0.05) {
        guard running else { return }
        evaluateWork?.cancel()
        followUpWork?.cancel()

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        evaluateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        // 第一次读可能赶上焦点迁移的中间态：打开时焦点还没落过去、关闭时还没退回。
        // 300ms 后再对一次；不继续往下排，所以不会变成常驻轮询。
        let followUp = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        followUpWork = followUp
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.3, execute: followUp)
    }

    private func evaluate() {
        guard running else { return }
        let focusedBundleID = Self.focusedApplicationBundleID()
        let open = Self.isSpotlight(focusedBundleID)
        if open {
            observeCurrentWindows()
            activeBundleID = focusedBundleID
        } else {
            observedWindows.removeAll()
            activeBundleID = nil
        }
        guard open != isOpen else { return }
        isOpen = open
        onStateChange?(open)
    }

    /// 系统级 AX 的「焦点 App」是谁。Spotlight 面板打开时，即使它不是 frontmost，
    /// 也会在这里出现——这正是激活通知抓不到它的原因。
    nonisolated static func focusedApplicationBundleID() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = unsafeDowncast(value, to: AXUIElement.self)
        var pid: pid_t = 0
        guard AXUIElementGetPid(focused, &pid) == .success else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    nonisolated static func spotlightHasFocus() -> Bool {
        isSpotlight(focusedApplicationBundleID())
    }

    private static let notifications = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
    ]
}

private func spotlightAXCallback(observer: AXObserver,
                                 element: AXUIElement,
                                 notification: CFString,
                                 refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let watcher = Unmanaged<SpotlightPanelWatcher>.fromOpaque(refcon).takeUnretainedValue()
    // 观察者 source 挂在主 RunLoop 上，AX 通知就在主线程送达
    MainActor.assumeIsolated {
        watcher.scheduleEvaluate()
    }
}
