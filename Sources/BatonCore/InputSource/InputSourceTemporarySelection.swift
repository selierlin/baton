import Foundation

/// 屏蔽「自己切换过程中的中间态」。
///
/// CJKV 修复要先把源 bounce 到非 CJKV，再发快捷键切回来。这一小段时间里
/// TIS 通知和 1s 心跳会读到 bounce 源；如果原样交给 reconciler，就会被当成
/// 用户手动切换，写进缓存甚至把状态改成 bounce 源。
///
/// 做法与 ISP 相同：切换开始时登记 `(target, temporary)`，切换结束或取消时清掉。
/// 读数恰好等于临时源时对外返回 target，复读完全无感。
public struct InputSourceTemporarySelection: Sendable {
    private var pending: (id: UUID, target: InputSourceID, temporary: InputSourceID)?

    public init() {}

    /// 返回的 id 必须原样传给 `finish(_:)`，防止旧的结束回调误清新的一次切换。
    public mutating func begin(target: InputSourceID, temporary: InputSourceID) -> UUID {
        let id = UUID()
        pending = (id, target, temporary)
        return id
    }

    public mutating func finish(_ id: UUID) {
        guard pending?.id == id else { return }
        pending = nil
    }

    public mutating func cancel() {
        pending = nil
    }

    public var isActive: Bool { pending != nil }

    public func sourceForReconciliation(_ actual: InputSourceID) -> InputSourceID {
        guard let pending, pending.temporary.matches(actual) else { return actual }
        return pending.target
    }
}
