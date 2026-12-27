import Foundation

/// v1 `input-source.json` 的结构，只用于迁移旧配置和解码旧版导出的配置包。
/// 新代码不要读写这些字段——输入源逻辑一律走 `InputSourceConfiguration`。
public struct LegacySiteRule: Codable, Sendable, Equatable {
    public var host: String
    public var app: String?
    public var keyword: String?
    public var sourceID: String
    public var lastUsed: Date?

    public init(host: String = "",
                app: String? = nil,
                keyword: String? = nil,
                sourceID: String,
                lastUsed: Date? = nil) {
        self.host = host
        self.app = app
        self.keyword = (keyword?.isEmpty ?? true) ? nil : keyword
        self.sourceID = sourceID
        self.lastUsed = lastUsed
    }
}

/// v1 的完整配置。缺省字段补默认值，这样只写了三个键的老文件也能解出来。
public struct LegacyInputSourceSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var rules: [String: String]
    public var memory: [String: String]
    public var ignored: Set<String>
    public var addressBarSourceID: String?
    public var spotlightSourceID: String?
    public var siteRules: [LegacySiteRule]
    public var sourceNames: [String: String]

    public init(enabled: Bool = true,
                rules: [String: String] = [:],
                memory: [String: String] = [:],
                ignored: Set<String> = [],
                addressBarSourceID: String? = nil,
                spotlightSourceID: String? = nil,
                siteRules: [LegacySiteRule] = [],
                sourceNames: [String: String] = [:]) {
        self.enabled = enabled
        self.rules = rules
        self.memory = memory
        self.ignored = ignored
        self.addressBarSourceID = addressBarSourceID
        self.spotlightSourceID = spotlightSourceID
        self.siteRules = siteRules
        self.sourceNames = sourceNames
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, rules, memory, ignored, addressBarSourceID,
             spotlightSourceID, siteRules, sourceNames
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        rules = try container.decodeIfPresent([String: String].self, forKey: .rules) ?? [:]
        memory = try container.decodeIfPresent([String: String].self, forKey: .memory) ?? [:]
        ignored = Set(try container.decodeIfPresent([String].self, forKey: .ignored) ?? [])
        addressBarSourceID = try container.decodeIfPresent(String.self, forKey: .addressBarSourceID)
        spotlightSourceID = try container.decodeIfPresent(String.self, forKey: .spotlightSourceID)
        siteRules = try container.decodeIfPresent([LegacySiteRule].self, forKey: .siteRules) ?? []
        sourceNames = try container.decodeIfPresent([String: String].self, forKey: .sourceNames) ?? [:]
    }
}

/// 一条配了、但当前系统里找不到的输入源。
///
/// 只描述「有多少处在引用它」，不持有配置本身：迁移时按 sourceID 原值批量替换，
/// 用户不点迁移就什么都不动。
public struct MissingSource: Sendable, Equatable, Identifiable {
    public let sourceID: String
    /// 从名字缓存里取的。真查不到就退回 ID，至少不是空白
    public let name: String
    /// 引用了它的 App 数（规则和记忆里同一个 App 只算一次）
    public let appCount: Int
    public let siteRuleCount: Int
    public let addressBar: Bool
    /// Spotlight 搜索框是不是也指着它
    public let spotlight: Bool
    /// 全局默认源是不是指着它
    public let defaultSource: Bool

    public init(sourceID: String,
                name: String,
                appCount: Int,
                siteRuleCount: Int,
                addressBar: Bool,
                spotlight: Bool = false,
                defaultSource: Bool = false) {
        self.sourceID = sourceID
        self.name = name
        self.appCount = appCount
        self.siteRuleCount = siteRuleCount
        self.addressBar = addressBar
        self.spotlight = spotlight
        self.defaultSource = defaultSource
    }

    public var id: String { sourceID }
    public var total: Int {
        appCount + siteRuleCount + (addressBar ? 1 : 0)
            + (spotlight ? 1 : 0) + (defaultSource ? 1 : 0)
    }

    /// 「2 个 App、1 条网站规则」这种给人看的明细
    public var breakdown: String {
        var parts: [String] = []
        if appCount > 0 { parts.append("\(appCount) 个 App") }
        if siteRuleCount > 0 { parts.append("\(siteRuleCount) 条网站规则") }
        if addressBar { parts.append("地址栏") }
        if spotlight { parts.append("Spotlight") }
        if defaultSource { parts.append("全局默认") }
        return parts.isEmpty ? "没有引用" : parts.joined(separator: "、")
    }
}

/// 一次迁移改了多少处。用来在界面上回一句「已迁移 4 处」，也方便测试断言。
public struct MigrationSummary: Sendable, Equatable {
    public let apps: Int
    public let siteRules: Int
    public let addressBar: Bool
    public let spotlight: Bool

    public init(apps: Int = 0, siteRules: Int = 0,
                addressBar: Bool = false, spotlight: Bool = false) {
        self.apps = apps
        self.siteRules = siteRules
        self.addressBar = addressBar
        self.spotlight = spotlight
    }

    public static let none = MigrationSummary()
    public var total: Int { apps + siteRules + (addressBar ? 1 : 0) + (spotlight ? 1 : 0) }
    public var isEmpty: Bool { total == 0 }
}
