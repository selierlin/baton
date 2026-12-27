import Foundation

/// 一次决策需要的输入上下文。
///
/// 对应 ISP 的 `AppKind`，但只保留「会改变决策结果」的字段。
/// 浏览器只区分到网站，不按页面里的输入框区分——那是旧 App 输入框规则，
/// 已按决定删除。
public enum InputSourceContext: Equatable, Sendable, CustomStringConvertible {
    case app(bundleID: String)
    /// Spotlight / Alfred / Raycast 这类不成为 frontmost 的面板
    case floatingApp(bundleID: String)
    case browser(bundleID: String, host: String?, url: URL?, isFocusedOnAddressBar: Bool)

    public var bundleID: String {
        switch self {
        case .app(let id), .floatingApp(let id):
            return id
        case .browser(let id, _, _, _):
            return id
        }
    }

    /// 缓存键。地址栏与浮动 App 不参与记忆，返回 nil。
    /// 与 v2 JSON 的 `memory` 键一致：
    ///
    ///     app:com.tencent.xinWeChat
    ///     site:com.google.Chrome|github.com
    public var description: String {
        switch self {
        case .app(let bundleID):
            return "app:\(bundleID)"
        case .floatingApp(let bundleID):
            return "floating:\(bundleID)"
        case .browser(let bundleID, let host, let url, let isAddressBar):
            let target = isAddressBar ? "addressBar" : (host ?? url?.absoluteString ?? "-")
            return "browser:\(bundleID)@\(target)"
        }
    }

    /// 是否算「同一个上下文」（R11 的 context 级去重）。
    /// 地址栏里的 URL 变化不算：用户在同一地址栏里敲字，不该反复触发切换。
    public func isSame(as other: InputSourceContext) -> Bool {
        switch (self, other) {
        case let (.app(lhs), .app(rhs)):
            return lhs == rhs
        case let (.floatingApp(lhs), .floatingApp(rhs)):
            return lhs == rhs
        case let (.browser(lhsID, lhsHost, _, lhsBar), .browser(rhsID, rhsHost, _, rhsBar)):
            return lhsID == rhsID && lhsHost == rhsHost && lhsBar == rhsBar
        default:
            return false
        }
    }

    public var cacheKey: String? {
        switch self {
        case .app(let bundleID):
            return "app:" + bundleID
        case .floatingApp:
            return nil
        case .browser(let bundleID, let host, _, let isAddressBar):
            guard !isAddressBar, let host, !host.isEmpty else { return nil }
            return "site:\(bundleID)|\(host)"
        }
    }
}
