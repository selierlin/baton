import Foundation

/// 一条输入源规则。网站和普通 App 共用一套结构，区别只在「作用域」：
///
/// - `app == nil` → 网站规则，`host` 是域名，**整站一条**
/// - `app != nil` → App 输入框规则，`app` 是 bundle id，`host` 留空
///
/// 浏览器只按域名切：网页里的输入框长得千奇百怪，文案又会随页面改，按输入框细分
/// 记不住也维护不起。真正需要区分输入框的是 App（钉钉聊天框一个源、搜索框另一个）。
/// 所以 `keyword` 只对 App 规则有效，网站规则一律忽略。
public struct SiteRule: Codable, Sendable, Equatable, Identifiable {
    /// 已是规范化后的域名：小写、无 scheme、无 www.、无端口、无路径。App 规则为空串
    public var host: String
    /// App 规则的 bundle id。网站规则为 nil
    public var app: String?
    /// App 输入框关键字（placeholder / aria-label 里的一段）。nil 或空串 = 整个 App。
    /// 网站规则不使用这个字段。
    public var keyword: String?
    public var sourceID: String
    /// 旧版本自动学出来的规则标记。现在字段级规则一律手动指定，新规则不会再有这个值；
    /// 保留只是为了在启动时认出旧配置里学出来的行并清掉。
    public var learned: Bool?
    /// 最近一次真的被用上（焦点落进去、因此换了源）。重启后仍然有效。
    public var lastUsed: Date?

    public init(host: String = "",
                app: String? = nil,
                keyword: String? = nil,
                sourceID: String,
                learned: Bool? = nil,
                lastUsed: Date? = nil) {
        self.host = host
        self.app = app
        self.keyword = (keyword?.isEmpty ?? true) ? nil : keyword
        self.sourceID = sourceID
        self.learned = learned
        self.lastUsed = lastUsed
    }

    /// 作用域标识。App 规则用 `app:` 前缀，和域名不可能撞。
    public var scope: String { app.map { "app:\($0)" } ?? host }

    /// 网站规则一个域名只有一条；App 规则按「App + 关键字」区分。
    public var id: String { app.map { "app:\($0)|\(keyword ?? "")" } ?? host }

    /// 带关键字的 App 规则更具体，界面上也用它来决定显示「整个 App」还是「含 xx」
    public var isSiteWide: Bool { keyword == nil }

    public var isAppRule: Bool { app != nil }

    public var displayKeyword: String { keyword ?? (isAppRule ? "整个 App" : "整站") }
}

public enum SiteRuleMatcher {
    /// 把用户输入或地址栏里的东西收敛成域名。
    ///
    /// 地址栏给的是 `dev-box.example.com:8443/session/xxx`（没有 scheme），
    /// 用户可能直接粘 `https://github.com/foo`，两种都要能用。
    public static func normalizeHost(_ raw: String?) -> String? {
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
        return text.isEmpty ? nil : text
    }

    /// 子域算命中：配了 `github.com`，`gist.github.com` 也算。
    public static func hostMatches(_ host: String, ruleHost: String) -> Bool {
        host == ruleHost || host.hasSuffix("." + ruleHost)
    }

    /// 找最贴合的一条网站规则：只看域名，域名长的优先（`docs.google.com` 比 `google.com` 具体）。
    ///
    /// 不看输入框文案：浏览器按链接级别切换，同一站点所有输入框用同一个源。
    public static func match(host: String?, rules: [SiteRule]) -> SiteRule? {
        guard let host = normalizeHost(host), !rules.isEmpty else { return nil }
        var best: SiteRule?
        for rule in rules {
            guard rule.app == nil else { continue }
            guard let ruleHost = normalizeHost(rule.host),
                  hostMatches(host, ruleHost: ruleHost) else { continue }
            if best == nil || ruleHost.count > (normalizeHost(best?.host) ?? "").count {
                best = rule
            }
        }
        return best
    }

    /// 找这个 App 里命中的输入框规则。
    ///
    /// 同一个 App 可能配了不止一个框（钉钉：聊天框中文、搜索框英文），
    /// 所以按关键字挑：带关键字的优先，其次才是 `keyword == nil` 的整 App 规则。
    public static func match(app: String?, label: String?, rules: [SiteRule]) -> SiteRule? {
        guard let app, !app.isEmpty, !rules.isEmpty else { return nil }
        var best: SiteRule?
        for rule in rules {
            guard let ruleApp = rule.app,
                  ruleApp.caseInsensitiveCompare(app) == .orderedSame else { continue }
            if let keyword = rule.keyword {
                guard let label, !label.isEmpty,
                      label.localizedCaseInsensitiveContains(keyword) else {
                    continue
                }
            }
            if best == nil || (best?.keyword == nil && rule.keyword != nil) {
                best = rule
            }
        }
        return best
    }

}
