import Foundation

public enum InputSourceResolutionReason: String, Equatable, Sendable {
    /// 浮动 App 的强制源
    case floatingApp
    /// 记忆里上次用过的源
    case cache
    case addressBar
    case browserRule
    case appRule
    case defaultSource
}

public struct InputSourceResolution: Equatable, Sendable {
    public let target: InputSourceID
    public let reason: InputSourceResolutionReason

    public init(target: InputSourceID, reason: InputSourceResolutionReason) {
        self.target = target
        self.reason = reason
    }
}

/// 纯决策层：给定上下文和配置，算出该用哪个源。不读系统状态、不切源。
///
/// 顺序与 ISP 一致（R2）：
/// 忽略 > 浮动 App 强制 > 缓存 > 地址栏 > 网站规则 > App 强制 > 全局默认。
/// 缓存排在强制规则前是有意的：强制源只决定「默认值」，用户手动切过之后以用户为准。
public enum InputSourcePolicy {
    public static func resolve(_ context: InputSourceContext,
                               configuration: InputSourceConfiguration) -> InputSourceResolution? {
        guard configuration.enabled else { return nil }
        guard !configuration.ignored.contains(context.bundleID) else { return nil }

        if case .floatingApp = context {
            // 浮动 App 不参与记忆、不套全局默认，没配置就不干预
            guard let forced = nonEmpty(configuration.floatingApps[context.bundleID]) else { return nil }
            return InputSourceResolution(target: InputSourceID(persistentID: forced), reason: .floatingApp)
        }

        if needsCache(context, configuration),
           let key = context.cacheKey,
           let cached = nonEmpty(configuration.memory[key]) {
            return InputSourceResolution(target: InputSourceID(persistentID: cached), reason: .cache)
        }

        return defaultTarget(context, configuration)
    }

    /// 忽略缓存时的目标：地址栏 > 网站规则 > App 强制 > 全局默认。
    public static func defaultTarget(_ context: InputSourceContext,
                                     _ configuration: InputSourceConfiguration) -> InputSourceResolution? {
        if case .browser(_, let host, let url, let isFocusedOnAddressBar) = context {
            if isFocusedOnAddressBar,
               let bar = nonEmpty(configuration.addressBarSourceID) {
                return InputSourceResolution(target: InputSourceID(persistentID: bar), reason: .addressBar)
            }
            if let rule = matchBrowserRule(host: host, url: url, rules: configuration.browserRules),
               let source = nonEmpty(rule.sourceID) {
                return InputSourceResolution(target: InputSourceID(persistentID: source), reason: .browserRule)
            }
        }

        if let forced = nonEmpty(configuration.apps[context.bundleID]?.forcedSourceID) {
            return InputSourceResolution(target: InputSourceID(persistentID: forced), reason: .appRule)
        }

        if let fallback = nonEmpty(configuration.defaultSourceID) {
            return InputSourceResolution(target: InputSourceID(persistentID: fallback), reason: .defaultSource)
        }

        return nil
    }

    /// 这个上下文是否允许恢复上次用过的源（R3）。
    /// 网站规则可覆盖全局；App 规则可覆盖全局；浮动 App 与地址栏永远不缓存。
    public static func needsCache(_ context: InputSourceContext,
                                  _ configuration: InputSourceConfiguration) -> Bool {
        guard configuration.enabled else { return false }
        switch context {
        case .floatingApp:
            return false

        case .browser(_, let host, let url, let isFocusedOnAddressBar):
            guard !isFocusedOnAddressBar else { return false }
            if let rule = matchBrowserRule(host: host, url: url, rules: configuration.browserRules) {
                switch rule.restore {
                case .restore:
                    return true
                case .useDefault:
                    return false
                case .inherit:
                    break
                }
            }
            return configuration.restorePreviouslyUsed

        case .app(let bundleID):
            switch configuration.apps[bundleID]?.restore ?? .inherit {
            case .restore:
                return true
            case .useDefault:
                return false
            case .inherit:
                return configuration.restorePreviouslyUsed
            }
        }
    }

    /// 是否该把这个源写进缓存（R3）。
    public static func shouldCache(_ context: InputSourceContext,
                                   source: InputSourceID,
                                   configuration: InputSourceConfiguration) -> Bool {
        guard needsCache(context, configuration) else { return false }
        // 没有默认/强制源时，用户当前用的源就是基线，照常记
        guard let baseline = defaultTarget(context, configuration) else { return true }
        return !baseline.target.matches(source)
    }

    /// CJKV 修复的前置门（§6）。返回 nil 表示按普通 TIS 切换即可。
    /// 临时窗口会抢焦点，浮动 App 上不给它用；shortcut 策略没有这个限制。
    public static func cjkvStrategy(for context: InputSourceContext?,
                                    isCJKV: Bool,
                                    configuration: InputSourceConfiguration) -> InputSourceCJKVStrategy? {
        guard isCJKV, configuration.cjkvFixEnabled else { return nil }
        if configuration.cjkvFixStrategy == .temporaryInputWindow,
           case .some(.floatingApp) = context {
            return nil
        }
        return configuration.cjkvFixStrategy
    }

    /// 网站规则按列表顺序先命中先赢（与 ISP 的 firstEnabledRule 一致）。
    public static func matchBrowserRule(host: String?,
                                       url: URL?,
                                       rules: [InputSourceBrowserRule]) -> InputSourceBrowserRule? {
        guard !rules.isEmpty else { return nil }
        let normalizedHost = normalizeHost(host)
        for rule in rules where !rule.disabled {
            switch rule.type {
            case .domainSuffix:
                guard let value = normalizeHost(rule.value), let normalizedHost else { continue }
                if normalizedHost == value || normalizedHost.hasSuffix("." + value) {
                    return rule
                }
            case .domain:
                guard let value = normalizeHost(rule.value), let normalizedHost else { continue }
                if normalizedHost == value {
                    return rule
                }
            case .urlRegex:
                guard let url, let pattern = nonEmpty(rule.value),
                      let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
                    continue
                }
                let text = url.absoluteString
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if regex.firstMatch(in: text, range: range) != nil {
                    return rule
                }
            }
        }
        return nil
    }

    private static func normalizeHost(_ raw: String?) -> String? {
        InputSourceHostNormalizer.normalize(raw)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
