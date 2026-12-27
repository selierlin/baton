import Foundation

/// 某个 App / 网站是否需要「恢复上次用过的源」。
///
/// - `inherit`：跟随全局 `restorePreviouslyUsed`
/// - `restore`：永远记住
/// - `useDefault`（JSON 里写 `default`）：永远用规则/默认源
public enum InputSourceRestorePolicy: String, Codable, Sendable, CaseIterable {
    case inherit
    case restore
    case useDefault = "default"
}

/// CJKV 修复的两种执行路径，运行时可切换。
public enum InputSourceCJKVStrategy: String, Codable, Sendable, CaseIterable {
    /// bounce 到非 CJKV 源，再发系统「选择上一个输入法」快捷键
    case previousInputSourceShortcut
    /// 建一个透明的临时输入窗口，逼系统重建输入上下文
    case temporaryInputWindow
}

public struct InputSourceAppRule: Codable, Sendable, Equatable {
    /// nil 或空串 = 不强制，落到全局默认源
    public var forcedSourceID: String?
    public var restore: InputSourceRestorePolicy
    public var hideIndicator: Bool

    public init(forcedSourceID: String? = nil,
                restore: InputSourceRestorePolicy = .inherit,
                hideIndicator: Bool = false) {
        self.forcedSourceID = forcedSourceID
        self.restore = restore
        self.hideIndicator = hideIndicator
    }

    private enum CodingKeys: String, CodingKey {
        case forcedSourceID, restore, hideIndicator
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        forcedSourceID = try container.decodeIfPresent(String.self, forKey: .forcedSourceID)
        restore = try container.decodeIfPresent(InputSourceRestorePolicy.self, forKey: .restore) ?? .inherit
        hideIndicator = try container.decodeIfPresent(Bool.self, forKey: .hideIndicator) ?? false
    }
}

public enum InputSourceBrowserRuleType: String, Codable, Sendable, CaseIterable {
    case domainSuffix
    case domain
    case urlRegex
}

public struct InputSourceBrowserRule: Codable, Sendable, Equatable, Identifiable {
    public var type: InputSourceBrowserRuleType
    public var value: String
    public var sourceID: String
    public var restore: InputSourceRestorePolicy
    public var hideIndicator: Bool
    public var disabled: Bool
    public var lastUsed: Date?

    public init(type: InputSourceBrowserRuleType,
                value: String,
                sourceID: String,
                restore: InputSourceRestorePolicy = .inherit,
                hideIndicator: Bool = false,
                disabled: Bool = false,
                lastUsed: Date? = nil) {
        self.type = type
        self.value = value
        self.sourceID = sourceID
        self.restore = restore
        self.hideIndicator = hideIndicator
        self.disabled = disabled
        self.lastUsed = lastUsed
    }

    /// 规则在列表里按顺序生效（先命中先赢），id 只用于界面去重。
    public var id: String { "\(type.rawValue):\(value)" }

    private enum CodingKeys: String, CodingKey {
        case type, value, sourceID, restore, hideIndicator, disabled, lastUsed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(InputSourceBrowserRuleType.self, forKey: .type) ?? .domainSuffix
        value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
        sourceID = try container.decodeIfPresent(String.self, forKey: .sourceID) ?? ""
        restore = try container.decodeIfPresent(InputSourceRestorePolicy.self, forKey: .restore) ?? .inherit
        hideIndicator = try container.decodeIfPresent(Bool.self, forKey: .hideIndicator) ?? false
        disabled = try container.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
        lastUsed = try container.decodeIfPresent(Date.self, forKey: .lastUsed)
    }
}

/// `input-source.json` 的 v2 结构。
///
/// 解析对缺省字段宽容：未知键忽略，缺的键补默认值。这样旧版本读新文件、
/// 新版本读迁移中途的文件都不会整份失败。
public struct InputSourceConfiguration: Codable, Sendable, Equatable {
    public static let currentVersion = 2

    public var version: Int
    public var enabled: Bool
    public var defaultSourceID: String?
    public var restorePreviouslyUsed: Bool
    public var addressBarSourceID: String?
    public var apps: [String: InputSourceAppRule]
    public var floatingApps: [String: String]
    public var browserRules: [InputSourceBrowserRule]
    /// 缓存。键见 `InputSourceContext.cacheKey`
    public var memory: [String: String]
    public var ignored: Set<String>
    public var sourceNames: [String: String]
    /// CJKV 修复默认关闭：ISP 出厂也默认关闭，先保证主路径简单
    public var cjkvFixEnabled: Bool
    public var cjkvFixStrategy: InputSourceCJKVStrategy

    public init(version: Int = InputSourceConfiguration.currentVersion,
                enabled: Bool = true,
                defaultSourceID: String? = nil,
                restorePreviouslyUsed: Bool = false,
                addressBarSourceID: String? = nil,
                apps: [String: InputSourceAppRule] = [:],
                floatingApps: [String: String] = [:],
                browserRules: [InputSourceBrowserRule] = [],
                memory: [String: String] = [:],
                ignored: Set<String> = [],
                sourceNames: [String: String] = [:],
                cjkvFixEnabled: Bool = false,
                cjkvFixStrategy: InputSourceCJKVStrategy = .temporaryInputWindow) {
        self.version = version
        self.enabled = enabled
        self.defaultSourceID = defaultSourceID
        self.restorePreviouslyUsed = restorePreviouslyUsed
        self.addressBarSourceID = addressBarSourceID
        self.apps = apps
        self.floatingApps = floatingApps
        self.browserRules = browserRules
        self.memory = memory
        self.ignored = ignored
        self.sourceNames = sourceNames
        self.cjkvFixEnabled = cjkvFixEnabled
        self.cjkvFixStrategy = cjkvFixStrategy
    }

    private enum CodingKeys: String, CodingKey {
        case version, enabled, defaultSourceID, restorePreviouslyUsed, addressBarSourceID,
             apps, floatingApps, browserRules, memory, ignored, sourceNames,
             cjkvFixEnabled, cjkvFixStrategy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 旧版 input-source.json 没有 version，按 0 处理，迁移层据此识别
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        defaultSourceID = try container.decodeIfPresent(String.self, forKey: .defaultSourceID)
        restorePreviouslyUsed = try container.decodeIfPresent(Bool.self, forKey: .restorePreviouslyUsed) ?? false
        addressBarSourceID = try container.decodeIfPresent(String.self, forKey: .addressBarSourceID)
        apps = try container.decodeIfPresent([String: InputSourceAppRule].self, forKey: .apps) ?? [:]
        floatingApps = try container.decodeIfPresent([String: String].self, forKey: .floatingApps) ?? [:]
        browserRules = try container.decodeIfPresent([InputSourceBrowserRule].self, forKey: .browserRules) ?? []
        memory = try container.decodeIfPresent([String: String].self, forKey: .memory) ?? [:]
        ignored = Set(try container.decodeIfPresent([String].self, forKey: .ignored) ?? [])
        sourceNames = try container.decodeIfPresent([String: String].self, forKey: .sourceNames) ?? [:]
        cjkvFixEnabled = try container.decodeIfPresent(Bool.self, forKey: .cjkvFixEnabled) ?? false
        cjkvFixStrategy = try container.decodeIfPresent(InputSourceCJKVStrategy.self,
                                                        forKey: .cjkvFixStrategy) ?? .temporaryInputWindow
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(enabled, forKey: .enabled)
        try container.encodeIfPresent(defaultSourceID, forKey: .defaultSourceID)
        try container.encode(restorePreviouslyUsed, forKey: .restorePreviouslyUsed)
        try container.encodeIfPresent(addressBarSourceID, forKey: .addressBarSourceID)
        try container.encode(apps, forKey: .apps)
        try container.encode(floatingApps, forKey: .floatingApps)
        try container.encode(browserRules, forKey: .browserRules)
        try container.encode(memory, forKey: .memory)
        // Set 无序，写文件前排序，diff 才看得出真正改了什么
        try container.encode(ignored.sorted(), forKey: .ignored)
        try container.encode(sourceNames, forKey: .sourceNames)
        try container.encode(cjkvFixEnabled, forKey: .cjkvFixEnabled)
        try container.encode(cjkvFixStrategy, forKey: .cjkvFixStrategy)
    }
}

/// 域名收敛：地址栏可能给 `dev-box.example.com:8443/session/abc`，
/// 用户也可能直接粘 `https://GitHub.com/foo`，两种都要变成 `example.com`。
public enum InputSourceHostNormalizer {
    public static func normalize(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !text.isEmpty else {
            return nil
        }
        if let scheme = text.range(of: "://") {
            text = String(text[scheme.upperBound...])
        }
        if let cut = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            text = String(text[..<cut])
        }
        // 去端口。IPv6 的 [::1]:3000 这种情况先不处理，个人用不到
        if let colon = text.firstIndex(of: ":"), !text.hasPrefix("[") {
            text = String(text[..<colon])
        }
        while text.hasPrefix("www.") {
            text = String(text.dropFirst(4))
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return text.isEmpty ? nil : text
    }
}
