import Foundation

/// 旧 `LegacyInputSourceSettings` → v2 配置。
///
/// 只做字段搬家，不猜策略：
/// - App 输入框规则直接丢弃（D2 已确认）
/// - 旧记忆键 `bundleID` 改成 `app:bundleID`
/// - 网站规则只保留 `app == nil` 的整站规则，转成 domainSuffix
/// - `switchDelayMs` 不保留（D3 已确认）
///
/// `defaultSourceID` 由调用方决定：迁移时不能拿「当前的源」，否则正用着中文输入法
/// 会被固化成全局默认。调用方应传第一个 ASCII-capable 的拉丁源。
extension InputSourceConfiguration {
    public init(legacy settings: LegacyInputSourceSettings,
                defaultSourceID: String?,
                droppedFieldRuleCount: inout Int) {
        var apps: [String: InputSourceAppRule] = [:]
        for (bundleID, sourceID) in settings.rules where !sourceID.isEmpty {
            apps[bundleID] = InputSourceAppRule(forcedSourceID: sourceID)
        }

        var floating: [String: String] = [:]
        if let spotlight = settings.spotlightSourceID, !spotlight.isEmpty {
            floating["com.apple.Spotlight"] = spotlight
        }

        var browserRules: [InputSourceBrowserRule] = []
        droppedFieldRuleCount = 0
        for rule in settings.siteRules {
            if rule.app != nil {
                droppedFieldRuleCount += 1
                continue
            }
            let host = InputSourceHostNormalizer.normalize(rule.host)
            guard let host, !rule.sourceID.isEmpty else { continue }
            browserRules.append(InputSourceBrowserRule(type: .domainSuffix,
                                                       value: host,
                                                       sourceID: rule.sourceID,
                                                       lastUsed: rule.lastUsed))
        }

        let memory = Dictionary(uniqueKeysWithValues: settings.memory.map { ("app:" + $0.key, $0.value) })

        self.init(version: Self.currentVersion,
                  enabled: settings.enabled,
                  defaultSourceID: defaultSourceID,
                  restorePreviouslyUsed: false,
                  addressBarSourceID: settings.addressBarSourceID,
                  apps: apps,
                  floatingApps: floating,
                  browserRules: browserRules,
                  memory: memory,
                  ignored: settings.ignored,
                  sourceNames: settings.sourceNames)
    }
}
