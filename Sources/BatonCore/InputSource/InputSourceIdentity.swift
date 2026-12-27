import Foundation

/// 输入源的持久身份。
///
/// 同一个输入法在 macOS 上可能暴露多个 mode（拼音、双拼、五笔……），
/// 只记 `sourceID` 会切到「同名输入法的另一个模式」。持久标识用：
///
///     sourceID
///     sourceID::inputModeID
///
/// 旧配置里只有 sourceID，解析时照常可用；带 mode 的新值在切换时会由
/// `InputSourceCatalog` 优先按 `kTISPropertyInputModeID` 找到 mode 级对象。
public struct InputSourceIdentity: Hashable, Sendable, CustomStringConvertible {
    public static let separator = "::"

    public let sourceID: String
    public let inputModeID: String?

    public init(sourceID: String, inputModeID: String? = nil) {
        self.sourceID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = inputModeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.inputModeID = (mode?.isEmpty ?? true) ? nil : mode
    }

    /// 兼容旧配置与外部输入：没有分隔符时整串就是 sourceID。
    public init(persistentID: String) {
        let trimmed = persistentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: Self.separator) else {
            self.init(sourceID: trimmed)
            return
        }
        self.init(
            sourceID: String(trimmed[..<range.lowerBound]),
            inputModeID: String(trimmed[range.upperBound...])
        )
    }

    public var persistentID: String {
        guard let inputModeID else { return sourceID }
        return sourceID + Self.separator + inputModeID
    }

    public var isEmpty: Bool { sourceID.isEmpty }

    /// R1 的匹配规则：自己有 inputModeID 就比 mode，否则比 sourceID。
    ///
    /// 旧配置/旧记忆只有 sourceID，而系统读回来的是 `sourceID::modeID`；
    /// 严格比较会把「同一个源」误判成外部切换，进而多切一次并污染缓存。
    public func matches(_ other: InputSourceIdentity) -> Bool {
        if let inputModeID {
            return other.inputModeID == inputModeID
        }
        return other.sourceID == sourceID
    }

    /// 去重用：任意一侧能确认是同一个源即可。
    public static func sameSource(_ lhs: InputSourceIdentity, _ rhs: InputSourceIdentity) -> Bool {
        lhs.matches(rhs) || rhs.matches(lhs)
    }

    public var description: String { persistentID }
}

public typealias InputSourceID = InputSourceIdentity
