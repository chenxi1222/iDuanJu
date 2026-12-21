import Foundation

/// `AppBackup` 为 WebDAV 三方合并提供的恢复辅助：删除合并结果里没有的本机条目、按 id 更新列表、归档容错解码。
extension AppBackup {
    /// 已移除功能在旧备份 `portable` 中的字段：恢复时直接丢弃。
    private static let removedPortableFields: Set<String> = [
        "tgChannels", "novelBooks", "novelProgress", "novelMeta",
        "legadoReplaceRulesJson", "legadoAuth", "music"
    ]
    /// 已移除功能在旧备份 `portable.homePrefs` 中的字段。
    private static let removedHomePrefsFields: Set<String> = [
        "showChannelsTab", "showNovelTab", "showMusicTab", "showTVBoxTab", "adultChannels"
    ]

    // MARK: 删除合并结果里没有的条目

    /// 先于文件恢复执行：卸载合并结果里没有的插件（`PluginStore` 同步写 `index.json`，不会覆盖随后合并进来的记录）。
    @MainActor
    static func removePluginsBeforeRestore(_ removals: SyncRemovals) {
        let ids = removals.ids(in: SyncArchiveDoc.CollectionName.pluginBundles)
        guard !ids.isEmpty else { return }
        PluginStore.shared.uninstallBatch(ids)
    }

    /// 先于 `mergeDefaults` / `applyPortable` 执行：删除本机多出的键与条目。
    @MainActor
    static func applyRemovalsBeforeMerge(_ removals: SyncRemovals) {
        guard !removals.isEmpty else { return }
        for key in removals.defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        filterStored(key: PluginStore.subsKey, removing: removals.ids(in: SyncArchiveDoc.CollectionName.pluginSubscriptions), id: \PluginSubscription.url)
        filterStored(key: "stv.home.folders", removing: removals.ids(in: SyncArchiveDoc.CollectionName.homeFolders), id: \HomeFolder.id)
    }

    private static func filterStored<T: Codable>(key: String, removing ids: Set<String>, id: (T) -> String) {
        let defaults = UserDefaults.standard
        guard !ids.isEmpty,
              let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([T].self, from: data) else { return }
        let kept = list.filter { !ids.contains(id($0)) }
        guard let encoded = try? JSONEncoder().encode(kept) else { return }
        defaults.set(encoded, forKey: key)
    }

    // MARK: 按 id 更新

    /// 恢复内容在前、按 id 去重；本机已有的条目由 `update` 写入可同步字段，保留 portable 未携带的本机字段（缓存、头像等）。
    static func upsertByID<T>(_ incoming: [T], into current: [T], id: (T) -> String, update: (T, T) -> T) -> [T] {
        var localByID: [String: T] = [:]
        for item in current where localByID[id(item)] == nil { localByID[id(item)] = item }
        var seen = Set<String>()
        var out: [T] = []
        for item in incoming where seen.insert(id(item)).inserted {
            out.append(localByID[id(item)].map { update($0, item) } ?? item)
        }
        for item in current where seen.insert(id(item)).inserted {
            out.append(item)
        }
        return out
    }

    // MARK: 容错解码

    /// 丢弃 `portable` 中已移除功能的字段与无法解码的字段，其余原样保留。
    nonisolated static func sanitizedPortable(_ portable: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in portable where !removedPortableFields.contains(key) {
            var candidate = value
            if key == "homePrefs", var prefs = value as? [String: Any] {
                for field in removedHomePrefsFields { prefs.removeValue(forKey: field) }
                candidate = prefs
            }
            guard decodes(PortableData.self, [key: candidate]) else { continue }
            out[key] = candidate
        }
        return out
    }

    private nonisolated static func decodes<T: Decodable>(_ type: T.Type, _ value: Any) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]) else { return false }
        return (try? JSONDecoder().decode([T].self, from: data)) != nil
    }
}
