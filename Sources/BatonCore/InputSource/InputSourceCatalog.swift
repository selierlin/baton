import Carbon
import Foundation

public struct InputSourceInfo: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    /// `.keylayout`（ABC、Dvorak）还是输入法模式（拼音、双拼）
    public let isASCIICapable: Bool
    public let isCurrent: Bool
}

/// TIS（Text Input Sources）薄封装。
///
/// 只暴露「列出可选的键盘输入源」「读当前」「按 ID 选」三件事，
/// 不做规则、不做记忆——那些在 `InputSourceService` 里。
@MainActor
public final class InputSourceCatalog {
    public init() {}

    public var currentID: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return Self.stringProperty(source, kTISPropertyInputSourceID)
    }

    public var currentName: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return Self.stringProperty(source, kTISPropertyLocalizedName)
    }

    /// 当前源的完整身份（含输入法 mode）。CJKV 输入法的 sourceID 只能定位到
    /// 「这个输入法」，modeID 才区分拼音/双拼/五笔。
    public var currentIdentity: InputSourceIdentity? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = Self.stringProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return InputSourceIdentity(sourceID: id,
                                   inputModeID: Self.stringProperty(source, kTISPropertyInputModeID))
    }

    /// 只列「能选、已启用、属于键盘类」的源，避免把 Touch Bar / 手写之类混进来。
    public var all: [InputSourceInfo] {
        let conditions: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource,
            kTISPropertyInputSourceIsSelectCapable: true,
            kTISPropertyInputSourceIsEnabled: true,
        ]
        guard let raw = TISCreateInputSourceList(conditions as CFDictionary, false)?.takeRetainedValue(),
              let sources = raw as? [TISInputSource] else {
            return []
        }

        let current = currentID
        return sources.compactMap { source in
            guard let id = Self.stringProperty(source, kTISPropertyInputSourceID) else { return nil }
            return InputSourceInfo(
                id: id,
                name: Self.stringProperty(source, kTISPropertyLocalizedName) ?? id,
                isASCIICapable: Self.boolProperty(source, kTISPropertyInputSourceIsASCIICapable),
                isCurrent: id == current
            )
        }
    }

    /// 一次切换的结果。
    ///
    /// `TISSelectInputSource` 返回 noErr 只代表请求被接受——第三方输入法（豆包这类）
    /// 在 App 刚激活、输入上下文没就绪时会出现「接受但不生效」。所以把调用前后
    /// 读到的当前源一起带出来，调用方才能判断到底切没切过去。
    public struct SelectOutcome: Sendable, Equatable {
        public let target: String
        public let before: String?
        /// 调用返回后立刻读到的源。异步生效时会仍然等于 `before`。
        public let after: String?
        public let status: OSStatus

        /// 系统接受了请求（不等于已经切过去）。
        public var accepted: Bool { status == noErr }
        /// 请求返回时已经切到目标源。
        public var changed: Bool { after == target }
    }

    /// 按 ID 切换。找不到或已经在该源上时不报错，结果里能看出是哪一种。
    @discardableResult
    public func select(id: String) -> SelectOutcome {
        let before = currentID
        guard id != before else {
            return SelectOutcome(target: id, before: before, after: before, status: noErr)
        }
        guard let source = source(withID: id) else {
            return SelectOutcome(target: id, before: before, after: before, status: OSStatus(paramErr))
        }
        let status = TISSelectInputSource(source)
        return SelectOutcome(target: id, before: before, after: currentID, status: status)
    }

    public func contains(id: String) -> Bool {
        source(withID: id) != nil
    }

    /// 按完整身份找 TIS 对象（R1）：先按 inputModeID 精确匹配，再退回 sourceID。
    /// 每次都重新枚举，不长期持有 TIS 引用——输入源启停后旧引用可能失效。
    public func tisSource(for identity: InputSourceIdentity) -> TISInputSource? {
        let candidates = selectableKeyboardSources()
        if let modeID = identity.inputModeID,
           let match = candidates.first(where: {
               Self.stringProperty($0, kTISPropertyInputModeID) == modeID
           }) {
            return match
        }
        return candidates.first {
            Self.stringProperty($0, kTISPropertyInputSourceID) == identity.sourceID
        } ?? source(withID: identity.sourceID)
    }

    /// 按完整身份切换。`TISSelectInputSource` 返回 noErr 只代表请求被接受。
    @discardableResult
    public func select(_ identity: InputSourceIdentity) -> SelectOutcome {
        let before = currentID
        guard let source = tisSource(for: identity) else {
            return SelectOutcome(target: identity.persistentID, before: before, after: before,
                                 status: OSStatus(paramErr))
        }
        let status = TISSelectInputSource(source)
        return SelectOutcome(target: identity.persistentID, before: before, after: currentID, status: status)
    }

    public func isCJKV(_ identity: InputSourceIdentity) -> Bool {
        tisSource(for: identity).map(Self.isCJKV) ?? false
    }

    /// 一个非 CJKV 的可选源。bounce 修复要拿它当临时落脚点。
    public func nonCJKVIdentity() -> InputSourceIdentity? {
        let candidates = selectableKeyboardSources().filter { !Self.isCJKV($0) }
        let preferred = candidates.first {
            Self.boolProperty($0, kTISPropertyInputSourceIsASCIICapable)
        }
        guard let chosen = preferred ?? candidates.first,
              let id = Self.stringProperty(chosen, kTISPropertyInputSourceID) else {
            return nil
        }
        return InputSourceIdentity(sourceID: id,
                                   inputModeID: Self.stringProperty(chosen, kTISPropertyInputModeID))
    }

    private func selectableKeyboardSources() -> [TISInputSource] {
        let conditions: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource,
            kTISPropertyInputSourceIsSelectCapable: true,
            kTISPropertyInputSourceIsEnabled: true,
        ]
        guard let raw = TISCreateInputSourceList(conditions as CFDictionary, false)?.takeRetainedValue(),
              let sources = raw as? [TISInputSource] else {
            return []
        }
        return sources
    }

    /// 给进程级直接激活用：私有通道需要 TIS 对象本身，不能只给 ID。
    func tisSource(id: String) -> TISInputSource? {
        source(withID: id)
    }

    /// 中日韩 / 俄 / 越这类需要组字的输入源。它们切换后容易「图标变了、输入上下文没变」，
    /// 要走 `CJKVFix` 补一次系统快捷键。
    public func isCJKV(id: String) -> Bool {
        source(withID: id).map(Self.isCJKV) ?? false
    }

    /// 一个当前可用、可选的 CJKV 之外的源，一般是 ABC。给 CJKV 修复当「先切走」的落脚点。
    public func nonCJKVSourceID() -> String? {
        let conditions: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource,
            kTISPropertyInputSourceIsSelectCapable: true,
            kTISPropertyInputSourceIsEnabled: true,
        ]
        guard let raw = TISCreateInputSourceList(conditions as CFDictionary, false)?.takeRetainedValue(),
              let sources = raw as? [TISInputSource] else {
            return nil
        }
        let candidates = sources.filter { !Self.isCJKV($0) }
        let preferred = candidates.first {
            Self.boolProperty($0, kTISPropertyInputSourceIsASCIICapable)
        }
        return (preferred ?? candidates.first).flatMap {
            Self.stringProperty($0, kTISPropertyInputSourceID)
        }
    }

    private func source(withID target: String) -> TISInputSource? {
        let conditions: [CFString: Any] = [
            kTISPropertyInputSourceID: target,
        ]
        guard let raw = TISCreateInputSourceList(conditions as CFDictionary, false)?.takeRetainedValue(),
              let sources = raw as? [TISInputSource] else {
            return nil
        }
        return sources.first
    }

    // MARK: - 属性读取

    nonisolated static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }

    nonisolated static func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return false }
        let value = Unmanaged<CFBoolean>.fromOpaque(pointer).takeUnretainedValue()
        return CFBooleanGetValue(value)
    }

    /// 和 Input Source Pro 的判定一致：看输入源声明的语言。
    nonisolated static func isCJKV(_ source: TISInputSource) -> Bool {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else {
            return false
        }
        let languages = Unmanaged<CFArray>.fromOpaque(pointer).takeUnretainedValue() as? [String] ?? []
        return languages.contains {
            $0 == "ja" || $0 == "ko" || $0 == "ru" || $0 == "vi" || $0.hasPrefix("zh")
        }
    }
}
