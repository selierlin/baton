import Foundation

public enum InputSourceChangeReason: Equatable, Sendable {
    case resolution(InputSourceResolutionReason)
    /// 目标与当前源一致，没有真正切换
    case noChanges
    /// 外部切换（用户手动切、系统/其它 App 改）
    case system
    case shortcut
}

/// reducer 每次产出的状态。`reason` 只用于日志/HUD，不参与去重。
public struct InputSourceSnapshot: Equatable, Sendable {
    public let context: InputSourceContext?
    public let source: InputSourceID
    public let reason: InputSourceChangeReason

    public init(context: InputSourceContext?, source: InputSourceID, reason: InputSourceChangeReason) {
        self.context = context
        self.source = source
        self.reason = reason
    }

    func isSameContent(as other: InputSourceSnapshot) -> Bool {
        guard InputSourceIdentity.sameSource(source, other.source) else { return false }
        switch (context, other.context) {
        case (nil, nil):
            return true
        case let (.some(lhs), .some(rhs)):
            return lhs.isSame(as: rhs)
        default:
            return false
        }
    }
}

public enum InputSourceAction: Equatable, Sendable {
    case start
    case contextChanged(InputSourceContext)
    case sourceChanged(InputSourceID)
    case switchByShortcut(InputSourceID)
    case rulesChanged
}

/// 动作串行器。
///
/// `select` 可能同步触发 TIS 通知，通知又回头调 `send`；如果直接递归处理，
/// 「切 A 的通知」会插在「处理切 A」的中间执行，顺序就乱了。这里把嵌套动作
/// 排进 FIFO，等当前动作处理完再依次处理。
@MainActor
final class SerializedActionRelay<Action> {
    private var pending: [Action] = []
    private var head = 0
    private var draining = false
    private let limit: Int
    private let onOverflow: () -> Void

    init(limit: Int = 256, onOverflow: @escaping () -> Void = {}) {
        self.limit = limit
        self.onOverflow = onOverflow
    }

    func send(_ action: Action, handle: (Action) -> Void) {
        // 正常频率很低（切 App、心跳、快捷键），溢出说明出现了自激回路。
        // 清空待处理动作比无限增长安全，同时留下日志。
        guard pending.count - head < limit else {
            pending.removeAll(keepingCapacity: false)
            head = 0
            onOverflow()
            return
        }

        pending.append(action)
        guard !draining else { return }

        draining = true
        while head < pending.count {
            let next = pending[head]
            head += 1
            handle(next)
        }
        pending.removeAll(keepingCapacity: false)
        head = 0
        draining = false
    }
}

/// 单一状态机（R4–R7、R11、R15）。
///
/// 只做决策与调用依赖，不碰 TIS、不读 AX、不持有定时器。
/// `readActual` 必须由调用方接到 `InputSourceTemporarySelection` 屏蔽后的读数口，
/// 否则 CJKV bounce 中间态会被当作外部切换。
@MainActor
public final class InputSourceReconciler {
    public struct Dependencies {
        public let readActual: () -> InputSourceID?
        public let rule: (InputSourceContext) -> InputSourceResolution?
        public let select: (InputSourceID, InputSourceContext?) -> Void
        /// 唯一缓存写入口。调用方内部按 `InputSourcePolicy.shouldCache` 决定是否落盘。
        public let cache: (InputSourceContext, InputSourceID) -> Void

        public init(readActual: @escaping () -> InputSourceID?,
                    rule: @escaping (InputSourceContext) -> InputSourceResolution?,
                    select: @escaping (InputSourceID, InputSourceContext?) -> Void,
                    cache: @escaping (InputSourceContext, InputSourceID) -> Void) {
            self.readActual = readActual
            self.rule = rule
            self.select = select
            self.cache = cache
        }
    }

    public private(set) var snapshot: InputSourceSnapshot?
    /// 只有 context / source 变化才回调；同 App 同源的重复通知不会重复触发。
    public var onSnapshot: ((InputSourceSnapshot) -> Void)?

    private let dependencies: Dependencies
    private let relay: SerializedActionRelay<InputSourceAction>

    public init(dependencies: Dependencies) {
        self.dependencies = dependencies
        self.relay = SerializedActionRelay { [weak log = ActionLog.shared] in
            log?.write(.fail, "input.reconciler", "queue-overflow")
        }
    }

    public func send(_ action: InputSourceAction) {
        relay.send(action) { [weak self] in
            self?.reduce($0)
        }
    }

    private func reduce(_ action: InputSourceAction) {
        switch action {
        case .start:
            guard let source = dependencies.readActual() else { return }
            commit(InputSourceSnapshot(context: nil, source: source, reason: .system))

        case .contextChanged(let context):
            apply(context)

        case .sourceChanged(let source):
            let context = snapshot?.context
            guard let state = snapshot else {
                commit(InputSourceSnapshot(context: nil, source: source, reason: .system))
                return
            }
            guard !state.source.matches(source) else { return }
            if let context { dependencies.cache(context, source) }
            commit(InputSourceSnapshot(context: context, source: source, reason: .system))

        case .switchByShortcut(let source):
            let context = snapshot?.context
            dependencies.select(source, context)
            if let context { dependencies.cache(context, source) }
            commit(InputSourceSnapshot(context: context, source: source, reason: .shortcut))

        case .rulesChanged:
            guard let context = snapshot?.context else { return }
            apply(context)
        }
    }

    private func apply(_ context: InputSourceContext) {
        if let rule = dependencies.rule(context) {
            guard let actual = dependencies.readActual() else {
                dependencies.select(rule.target, context)
                dependencies.cache(context, rule.target)
                commit(InputSourceSnapshot(context: context, source: rule.target,
                                           reason: .resolution(rule.reason)))
                return
            }
            if rule.target.matches(actual) {
                dependencies.cache(context, actual)
                commit(InputSourceSnapshot(context: context, source: actual, reason: .noChanges))
                return
            }
            dependencies.select(rule.target, context)
            dependencies.cache(context, rule.target)
            commit(InputSourceSnapshot(context: context, source: rule.target, reason: .resolution(rule.reason)))
            return
        }

        guard let actual = dependencies.readActual() else { return }
        dependencies.cache(context, actual)
        let reason: InputSourceChangeReason = snapshot?.source.matches(actual) == true ? .noChanges : .system
        commit(InputSourceSnapshot(context: context, source: actual, reason: reason))
    }

    private func commit(_ next: InputSourceSnapshot) {
        let previous = snapshot
        snapshot = next
        guard previous?.isSameContent(as: next) != true else { return }
        onSnapshot?(next)
    }
}
