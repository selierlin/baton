import Foundation

/// 设置持久化。配置量很小，一个 JSON 文件足够，也方便直接看。
public struct InputSourceStore: Sendable {
    public let url: URL

    public init(directory: URL? = nil) throws {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            dir = base.appendingPathComponent("Baton", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("input-source.json")
    }

    /// v2 备份。迁移只做一次，之后 `input-source.json` 就是 v2 了。
    public var legacyBackupURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("input-source.v1.bak.json")
    }

    /// 只读当前版本的配置。旧文件（没有 `version` 或 `< 2`）返回 nil，
    /// 由调用方决定怎么迁移。
    public func loadCurrent() -> InputSourceConfiguration? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        struct VersionProbe: Decodable { let version: Int? }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
              (probe.version ?? 0) >= InputSourceConfiguration.currentVersion else {
            return nil
        }
        return try? JSONDecoder().decode(InputSourceConfiguration.self, from: data)
    }

    /// 读旧版配置。文件不存在或已经是 v2 时返回 nil。
    public func loadLegacy() -> LegacyInputSourceSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        struct VersionProbe: Decodable { let version: Int? }
        if let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
           (probe.version ?? 0) >= InputSourceConfiguration.currentVersion {
            return nil
        }
        return try? JSONDecoder().decode(LegacyInputSourceSettings.self, from: data)
    }

    /// 迁移前把原文件留一份，出问题时能手工对照/回滚。
    public func backupLegacyFile() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        try data.write(to: legacyBackupURL, options: .atomic)
    }

    public func save(_ configuration: InputSourceConfiguration) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(configuration).write(to: url, options: .atomic)
    }

    public func load() -> InputSourceConfiguration {
        loadCurrent() ?? InputSourceConfiguration()
    }
}
