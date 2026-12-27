import AppKit
import Foundation
import os

/// 执行层：把「切到某个源」落成 TIS 调用，并在需要时修 CJKV 的输入上下文。
///
/// 两条路径都保留运行时切换：
/// - `.temporaryInputWindow`（默认）：透明窗口短暂抢焦点，逼系统重建输入上下文
/// - `.previousInputSourceShortcut`：bounce 到非 CJKV 源，再发系统快捷键切回来
///
/// 失败只记录，不重试（R14）。中间态的读数由 `reconciliationSource()` 屏蔽，
/// 心跳和 TIS 通知都必须走这个口子。
@MainActor
public final class InputSourceSwitcher {
    /// 临时窗口显示期间、以及关闭后 0.5s 内，Baton 自己的激活事件不可信。
    /// 开发版没有 bundle id 时，触发链用这个补上过滤。
    public var suppressesSelfActivation: Bool {
        isShowingTemporaryInputWindow || ProcessInfo.processInfo.systemUptime < activationSuppressionEndTime
    }

    public var onFinish: ((_ target: InputSourceID, _ actual: InputSourceID?) -> Void)?

    private let configuration: () -> InputSourceConfiguration
    private let ownBundleID: String
    private let catalog = InputSourceCatalog()
    private let log = Logger(subsystem: "com.selier.baton", category: "inputsource")

    private var temporarySelection = InputSourceTemporarySelection()
    private var pendingWorkItems: [DispatchWorkItem] = []
    private var syntheticEventEndTime: TimeInterval = 0
    private var temporaryWindow: NSWindow?
    private var temporaryWindowPreviousApplication: NSRunningApplication?
    private var isShowingTemporaryInputWindow = false
    private var activationSuppressionEndTime: TimeInterval = 0

    private let temporaryWindowDuration: TimeInterval = 0.08
    private let temporaryWindowActivationSuppression: TimeInterval = 0.5

    public init(configuration: @escaping () -> InputSourceConfiguration,
                ownBundleID: String = Bundle.main.bundleIdentifier ?? "com.selier.baton") {
        self.configuration = configuration
        self.ownBundleID = ownBundleID
    }

    /// 屏蔽 bounce / 临时窗口的中间态。心跳、TIS 通知读源必须走这里。
    public func reconciliationSource() -> InputSourceID? {
        guard let actual = catalog.currentIdentity else { return nil }
        return temporarySelection.sourceForReconciliation(actual)
    }

    public var isSuppressingSyntheticEvents: Bool {
        ProcessInfo.processInfo.systemUptime < syntheticEventEndTime
    }

    public func switchTo(_ target: InputSourceID, context: InputSourceContext?) {
        cancelPendingWork()

        guard let object = catalog.tisSource(for: target) else {
            log.error("找不到输入源 \(target.persistentID, privacy: .public)")
            ActionLog.shared.write(.fail, "input.switch", "missing target=\(target.persistentID)")
            return
        }

        let strategy = InputSourcePolicy.cjkvStrategy(
            for: context,
            isCJKV: InputSourceCatalog.isCJKV(object),
            configuration: configuration()
        )
        guard let strategy, AXIsProcessTrusted() else {
            switchPlain(target)
            return
        }

        switch strategy {
        case .previousInputSourceShortcut:
            switchWithShortcut(target, context: context)
        case .temporaryInputWindow:
            switchWithTemporaryWindow(target, context: context)
        }
    }

    /// 完整取消语义（§6.1），四步缺一不可。
    public func cancelPendingWork() {
        temporarySelection.cancel()
        syntheticEventEndTime = 0
        if temporaryWindow != nil {
            closeTemporaryInputWindow(restorePreviousApplication: true)
        }
        for item in pendingWorkItems {
            item.cancel()
        }
        pendingWorkItems.removeAll()
    }

    // MARK: - 普通切换

    /// 普通切换也短暂屏蔽旧读数：TIS 通知/心跳可能晚于 select 到达，
    /// 读到的还是旧源。若不屏蔽，会被 reconciler 当成用户手动切换，
    /// 多写一次错误缓存（实测 Finder 切 ABC 时先读到 Doubao）。
    private func switchPlain(_ target: InputSourceID) {
        guard let before = catalog.currentIdentity, !target.matches(before) else {
            selectPlain(target)
            return
        }
        let selection = temporarySelection.begin(target: target, temporary: before)
        selectPlain(target)
        after(0.2) { [weak self] in
            self?.temporarySelection.finish(selection)
        }
    }

    private func selectPlain(_ target: InputSourceID) {
        let outcome = catalog.select(target)
        if !outcome.accepted {
            log.error("TIS 拒绝切换 \(target.persistentID, privacy: .public) status=\(outcome.status)")
            ActionLog.shared.write(.fail, "input.switch",
                                   "status=refused target=\(target.persistentID) code=\(outcome.status)")
        } else {
            ActionLog.shared.write(.action, "input.switch",
                                   "target=\(target.persistentID) from=\(outcome.before ?? "-") "
                                   + "now=\(outcome.after ?? "-")")
        }
    }

    // MARK: - shortcut 策略

    private func switchWithShortcut(_ target: InputSourceID, context: InputSourceContext?) {
        guard let bounce = catalog.nonCJKVIdentity(), !target.matches(bounce),
              let shortcut = CJKVFix.previousInputSourceShortcut() else {
            // 没有非 CJKV 落脚点或读不到系统快捷键：退回一次普通切换，不叠加 bounce
            switchPlain(target)
            return
        }

        let selection = temporarySelection.begin(target: target, temporary: bounce)
        selectPlain(target)

        let bounceOutcome = catalog.select(bounce)
        guard bounceOutcome.accepted else {
            temporarySelection.finish(selection)
            ActionLog.shared.write(.fail, "input.switch",
                                   "bounce=refused source=\(bounce.persistentID) code=\(bounceOutcome.status)")
            return
        }

        after(0.1) { [weak self] in
            guard let self else { return }
            CJKVFix.post(shortcut)
            self.syntheticEventEndTime = ProcessInfo.processInfo.systemUptime + 0.35
            self.after(0.1) { [weak self] in
                self?.finishShortcut(selection, target: target)
            }
        }
    }

    private func finishShortcut(_ selection: UUID, target: InputSourceID, attempt: Int = 0) {
        // 直接读原始源（不经临时屏蔽）才能看出真实结果。
        // 豆包这类输入法在快捷键后约 1s 才真正接管，200ms 时读到的仍是 bounce 源。
        let actual = catalog.currentIdentity
        if let actual, target.matches(actual) {
            temporarySelection.finish(selection)
            if attempt > 0 {
                ActionLog.shared.write(.action, "input.switch",
                                       "status=deferredOk strategy=shortcut "
                                       + "target=\(target.persistentID) actual=\(actual.persistentID)")
            }
            onFinish?(target, actual)
            return
        }

        guard attempt == 0 else {
            temporarySelection.finish(selection)
            let final = catalog.currentIdentity
            if final.map({ !target.matches($0) }) ?? true {
                ActionLog.shared.write(.fail, "input.switch",
                                       "status=failedDeferred strategy=shortcut "
                                       + "target=\(target.persistentID) actual=\(final?.persistentID ?? "-")")
                log.notice("CJKV shortcut 修复未生效：target=\(target.persistentID, privacy: .public)")
            }
            onFinish?(target, final)
            return
        }

        // 还没落定：保持屏蔽再等 1s 看一次，只读不重试
        after(1) { [weak self] in
            self?.finishShortcut(selection, target: target, attempt: 1)
        }
    }

    // MARK: - 临时窗口策略

    private func switchWithTemporaryWindow(_ target: InputSourceID, context: InputSourceContext?) {
        let before = catalog.currentIdentity
        let selection = temporarySelection.begin(target: target,
                                                 temporary: before ?? target)
        selectPlain(target)
        showTemporaryInputWindow()

        after(temporaryWindowDuration) { [weak self] in
            guard let self else { return }
            self.closeTemporaryInputWindow(restorePreviousApplication: true)
            self.after(0.13) { [weak self] in
                self?.finishTemporaryWindow(selection, target: target)
            }
        }
    }

    private func finishTemporaryWindow(_ selection: UUID, target: InputSourceID) {
        temporarySelection.finish(selection)
        let actual = catalog.currentIdentity
        if actual.map({ !target.matches($0) }) ?? true {
            ActionLog.shared.write(.fail, "input.switch",
                                   "status=failedDeferred strategy=temporaryWindow "
                                   + "target=\(target.persistentID) actual=\(actual?.persistentID ?? "-")")
            log.notice("CJKV 临时窗口修复未生效：target=\(target.persistentID, privacy: .public)")
        }
        onFinish?(target, actual)
    }

    private func showTemporaryInputWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 3, height: 3),
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0.01
        window.level = .screenSaver
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false

        temporaryWindowPreviousApplication = NSWorkspace.shared.frontmostApplication
        temporaryWindow = window
        isShowingTemporaryInputWindow = true

        NSApp.activate()
        window.orderFrontRegardless()
        window.makeKey()
    }

    private func closeTemporaryInputWindow(restorePreviousApplication: Bool) {
        temporaryWindow?.orderOut(nil)
        temporaryWindow = nil
        isShowingTemporaryInputWindow = false
        activationSuppressionEndTime = ProcessInfo.processInfo.systemUptime
            + temporaryWindowActivationSuppression

        if restorePreviousApplication,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ownBundleID {
            temporaryWindowPreviousApplication?.activate(options: [])
        }
        temporaryWindowPreviousApplication = nil
    }

    private func after(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        let work = DispatchWorkItem {
            MainActor.assumeIsolated { body() }
        }
        pendingWorkItems.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
