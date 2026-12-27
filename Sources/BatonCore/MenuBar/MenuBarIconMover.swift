import AppKit
import CoreGraphics

public enum MenuBarMoveError: LocalizedError, Sendable {
    case accessibilityDenied
    case windowNotFound
    case didNotMove
    case unsupported

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "需要「辅助功能」权限才能移动菜单栏图标。到 系统设置 → 隐私与安全性 → 辅助功能 里勾上 Baton。"
        case .windowNotFound:
            return "找不到这个菜单栏图标了，可能它刚刚随 App 退出。刷新列表再试。"
        case .didNotMove:
            return "图标没有移动。系统这次没接受合成事件，再试一次；连续失败就把 Baton 图标拖到最右边再试。"
        case .unsupported:
            return "当前系统版本不支持这个操作。"
        }
    }
}

/// 把菜单栏图标挪到指定横坐标。
///
/// 系统没有提供「重排别人的菜单栏项」的公开接口，只能伪造一次拖拽：
/// 给图标所属进程发 `leftMouseDown`（坐标故意放到屏幕外，避免真的在菜单栏上按下），
/// 再发 `leftMouseUp` 到目标位置，由它自己完成重排。
///
/// 关键在于**事件不能直接 postToPid**。直接投递会被系统丢掉（实测四种直投方式全部无效），
/// 必须经一次事件流往返：先往目标进程投一个带唯一 userData 的 null 事件，
/// 在 pid tap 回调里把真事件投到 session tap，再在 session tap 回调里把真事件 postToPid。
/// 这一步是照 Ice 的 `scrombleEvent` 做的——每个事件都走两跳，系统才认它的来源。
///
/// 这套做法依赖事件字段里的窗口号（`0x33` 私有字段），是整块功能里最容易随系统版本失效的一环；
/// 所有私有字段都收在这个文件里，坏了好定位。
@MainActor
public enum MenuBarIconMover {
    /// CGEvent 的窗口号字段，未公开。
    private static let windowIDField = CGEventField(rawValue: 0x33)!

    /// - Parameter targetWindowID: 落点位置上那个图标的窗口号。系统按它判断「放到谁旁边」，
    ///   不传就退回用被移动图标自己的窗口号（只适用于落回原位）。
    public static func move(_ icon: MenuBarIcon,
                            toX x: CGFloat,
                            targetWindowID: CGWindowID? = nil) async throws {
        guard AXIsProcessTrusted() else {
            throw MenuBarMoveError.accessibilityDenied
        }
        guard let startFrame = MenuBarScanner.frame(of: icon.windowID) else {
            throw MenuBarMoveError.windowNotFound
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw MenuBarMoveError.unsupported
        }

        // 拖拽期间放行本机事件，并取消系统的合成事件抑制间隔，否则第一下会被吞掉。
        // CGEventFilterMask 没有现成的「全部放行」，三个位或起来。
        let permitAll: CGEventFilterMask = [.permitLocalMouseEvents,
                                            .permitLocalKeyboardEvents,
                                            .permitSystemDefinedEvents]
        source.setLocalEventsFilterDuringSuppressionState(permitAll,
                                                         state: .eventSuppressionStateRemoteMouseDrag)
        source.setLocalEventsFilterDuringSuppressionState(permitAll,
                                                         state: .eventSuppressionStateSuppressionInterval)
        source.localEventsSuppressionInterval = 0

        let cursorBefore = CGEvent(source: nil)?.location

        for attempt in 1...3 {
            let relay = EventRelay()

            if let down = makeEvent(type: .leftMouseDown,
                                    location: CGPoint(x: 20_000, y: 20_000),
                                    icon: icon,
                                    source: source,
                                    flags: .maskCommand) {
                _ = await relay.deliver(down, to: icon.ownerPID)
            }
            try await Task.sleep(for: .milliseconds(70))

            if let up = makeEvent(type: .leftMouseUp,
                                  location: CGPoint(x: x, y: startFrame.midY),
                                  icon: icon,
                                  windowID: targetWindowID ?? icon.windowID,
                                  source: source,
                                  flags: []) {
                _ = await relay.deliver(up, to: icon.ownerPID)
            }

            if await waitForFrameChange(of: icon.windowID, from: startFrame) {
                restoreCursor(cursorBefore)
                return
            }

            // 第 2 次起先点一下图标：某些 App 的菜单栏项在后台时不理合成拖拽
            if attempt < 3 {
                wakeUp(icon, source: source)
                try await Task.sleep(for: .milliseconds(120))
            }
        }

        restoreCursor(cursorBefore)
        throw MenuBarMoveError.didNotMove
    }

    // MARK: - 事件

    private static func makeEvent(type: CGEventType,
                                  location: CGPoint,
                                  icon: MenuBarIcon,
                                  windowID: CGWindowID? = nil,
                                  source: CGEventSource,
                                  flags: CGEventFlags) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: location,
                                  mouseButton: .left) else {
            return nil
        }
        event.flags = flags
        let window = Int64(windowID ?? icon.windowID)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(icon.ownerPID))
        // 每个事件要有唯一 userData，pid tap 靠它认出「这个是我们要转发的事件」
        event.setIntegerValueField(.eventSourceUserData,
                                   value: Int64(truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(event))))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: window)
        event.setIntegerValueField(windowIDField, value: window)
        return event
    }

    /// 在原地点一下，把「睡着」的菜单栏项叫醒。
    ///
    /// 点击不需要绕事件流，目标进程会正常收到。
    private static func wakeUp(_ icon: MenuBarIcon, source: CGEventSource) {
        let point = CGPoint(x: icon.frame.midX, y: icon.frame.midY)
        makeEvent(type: .leftMouseDown, location: point, icon: icon, source: source, flags: [])?
            .postToPid(icon.ownerPID)
        makeEvent(type: .leftMouseUp, location: point, icon: icon, source: source, flags: [])?
            .postToPid(icon.ownerPID)
    }

    // MARK: - 结果核对

    /// 等窗口位置真的变了才算成功；合成事件是「投出去就不管」的，不能假设它生效。
    private static func waitForFrameChange(of windowID: CGWindowID,
                                           from startFrame: CGRect) async -> Bool {
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(40))
            guard let current = MenuBarScanner.frame(of: windowID) else { return false }
            if current.origin != startFrame.origin { return true }
        }
        return false
    }

    private static func restoreCursor(_ location: CGPoint?) {
        guard let location, let current = CGEvent(source: nil)?.location, current != location else {
            return
        }
        CGWarpMouseCursorPosition(location)
    }
}

// MARK: - 事件中继

/// 把单个事件绕一圈送进目标进程：pid tap → session tap → postToPid。
///
/// 每次投递建一对一次性 tap，投完就拆。状态只在这一个实例里，
/// tap 回调通过 refcon 拿回实例，所以回调是 C 函数指针也不怕。
// 所有状态只在主线程 runloop 上访问（deliver 在主 actor，tap 回调也在主 runloop），
// 所以用 @unchecked Sendable 绕开编译期的隔离检查。
private final class EventRelay: @unchecked Sendable {
    /// 和 Ice 一致：这几个字段相同才算「这就是我们发出的那个事件」
    private static let matchFields: [CGEventField] = [
        .eventSourceUserData,
        .mouseEventWindowUnderMousePointer,
        .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
        CGEventField(rawValue: 0x33)!,
    ]

    private var firstTap: CFMachPort?
    private var secondTap: CFMachPort?
    private var firstSource: CFRunLoopSource?
    private var secondSource: CFRunLoopSource?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var realEvent: CGEvent?
    private var nullUserData: Int64 = 0
    private var targetPID: pid_t = 0
    private var hasFinished = false

    /// - Returns: 事件确实被送进了目标进程的事件流。
    @MainActor
    func deliver(_ event: CGEvent, to pid: pid_t, timeout: Duration = .milliseconds(400)) async -> Bool {
        guard let nullEvent = CGEvent(source: nil) else { return false }
        nullUserData = Int64(truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(nullEvent)))
        nullEvent.setIntegerValueField(.eventSourceUserData, value: nullUserData)
        realEvent = event
        targetPID = pid
        hasFinished = false

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let first = CGEvent.tapCreateForPid(
                pid: pid,
                place: .tailAppendEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(1 << CGEventType.null.rawValue),
                callback: relayFirstCallback,
                userInfo: refcon),
              let second = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .tailAppendEventTap,
                options: .listenOnly,
                eventsOfInterest: CGEventMask(1 << event.type.rawValue),
                callback: relaySecondCallback,
                userInfo: refcon)
        else {
            return false
        }

        firstTap = first
        secondTap = second
        firstSource = addSource(first)
        secondSource = addSource(second)
        CGEvent.tapEnable(tap: first, enable: true)
        CGEvent.tapEnable(tap: second, enable: true)

        let sent: Bool = await withCheckedContinuation { cont in
            continuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finish(false)
            }
            nullEvent.postToPid(pid)
        }

        tearDown()
        return sent
    }

    fileprivate func handleFirst(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            return Unmanaged.passUnretained(event)
        }
        guard event.getIntegerValueField(.eventSourceUserData) == nullUserData else {
            return Unmanaged.passUnretained(event)
        }
        // 收到探路事件，说明 pid tap 通了：把真事件投到 session 层
        if let firstTap { CGEvent.tapEnable(tap: firstTap, enable: false) }
        realEvent?.post(tap: .cgSessionEventTap)
        return nil
    }

    fileprivate func handleSecond(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            return Unmanaged.passUnretained(event)
        }
        guard let real = realEvent,
              Self.matchFields.allSatisfy({
                  event.getIntegerValueField($0) == real.getIntegerValueField($0)
              }) else {
            return Unmanaged.passUnretained(event)
        }
        // 真事件已经到了 session 层，这时再投给目标进程，系统才认
        if let secondTap { CGEvent.tapEnable(tap: secondTap, enable: false) }
        real.postToPid(targetPID)
        finish(true)
        return Unmanaged.passUnretained(event)
    }

    private func addSource(_ port: CFMachPort) -> CFRunLoopSource? {
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return nil }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        return source
    }

    private func finish(_ received: Bool) {
        guard !hasFinished else { return }
        hasFinished = true
        let cont = continuation
        continuation = nil
        cont?.resume(returning: received)
    }

    private func tearDown() {
        if let firstTap { CGEvent.tapEnable(tap: firstTap, enable: false) }
        if let secondTap { CGEvent.tapEnable(tap: secondTap, enable: false) }
        if let firstSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), firstSource, .commonModes) }
        if let secondSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), secondSource, .commonModes) }
        if let firstTap { CFMachPortInvalidate(firstTap) }
        if let secondTap { CFMachPortInvalidate(secondTap) }
        firstTap = nil
        secondTap = nil
        firstSource = nil
        secondSource = nil
        realEvent = nil
    }
}

// MARK: - C 回调

/// tap 回调必须是 C 函数指针，不能捕获上下文；实例从 refcon 里取。
private let relayFirstCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<EventRelay>.fromOpaque(refcon).takeUnretainedValue()
        .handleFirst(type: type, event: event)
}

private let relaySecondCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<EventRelay>.fromOpaque(refcon).takeUnretainedValue()
        .handleSecond(type: type, event: event)
}
