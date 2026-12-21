import Foundation

/// 本机存在、但合并结果里没有的条目和键；同步恢复前删除。
struct SyncRemovals: Equatable, Sendable {
    /// 要删除的 `UserDefaults` 键。
    var defaultsKeys: Set<String> = []
    /// 集合名 → 要删除的条目 id。
    var items: [String: Set<String>] = [:]

    static let none = SyncRemovals()

    var isEmpty: Bool { defaultsKeys.isEmpty && items.isEmpty }

    func ids(in collection: String) -> Set<String> { items[collection] ?? [] }

    init() {}

    init(local: SyncDoc, merged: SyncDoc) {
        let ownKeys = Self.removedKeys(SyncArchiveDoc.GroupName.defaults, local: local, merged: merged)
        let homeKeys = Self.removedKeys(SyncArchiveDoc.GroupName.homePrefs, local: local, merged: merged)
            .compactMap { SyncDefaultsKeys.homePrefsKeys[$0] }
        let portableKeys = Self.removedKeys(SyncArchiveDoc.GroupName.portable, local: local, merged: merged)
            .compactMap { SyncDefaultsKeys.portableScalarKeys[$0] }
        defaultsKeys = ownKeys.union(homeKeys).union(portableKeys)
        for (name, localItems) in local.collections {
            let gone = Set(localItems.keys).subtracting(merged.collections[name]?.keys.map { $0 } ?? [])
            if !gone.isEmpty { items[name] = gone }
        }
    }

    private static func removedKeys(_ group: String, local: SyncDoc, merged: SyncDoc) -> Set<String> {
        let localKeys = Set(local.groups[group]?.values.keys.map { $0 } ?? [])
        return localKeys.subtracting(merged.groups[group]?.values.keys.map { $0 } ?? [])
    }
}

/// 把合并结果 M 写回云端归档 R，得到用于恢复的 R'。M 之外的部分（观看进度、收藏等按时间戳合并的数据）保持 R 原样。
extension SyncArchiveDoc {
    private struct Sides {
        let merged: SyncDoc
        let remote: AppBackup.Archive
        let local: AppBackup.Archive
    }

    static func applying(_ merged: SyncDoc, toRemote remote: AppBackup.Archive, local: AppBackup.Archive) -> AppBackup.Archive {
        let sides = Sides(merged: merged, remote: remote, local: local)
        var out = remote
        out.defaultsPlistBase64 = mergedDefaultsPlist(sides)
        out.portable = mergedPortable(sides)
        // 已移除功能的旧段不随合并结果写回云端。
        out.tvboxFiles = [:]
        out.novelFiles = [:]
        out.legadoSourcesBase64 = nil
        restrictPluginFiles(sides, archive: &out)
        return out
    }

    // MARK: 原生设置

    private static func mergedDefaultsPlist(_ sides: Sides) -> String? {
        let remotePlist = defaultsPlist(sides.remote) ?? [:]
        let localPlist = defaultsPlist(sides.local) ?? [:]
        var out = remotePlist.filter { SyncDefaultsKeys.selfMergingKeys.contains($0.key) }
        for (key, value) in sides.merged.groups[GroupName.defaults]?.values ?? [:] {
            out[key] = [remotePlist[key], localPlist[key]].compactMap { $0 }
                .first { SyncValue.same(SyncValue(foundation: $0), value) }
        }
        guard !out.isEmpty,
              let data = try? PropertyListSerialization.data(fromPropertyList: out, format: .binary, options: 0) else { return nil }
        return data.base64EncodedString()
    }

    // MARK: portable

    private static func mergedPortable(_ sides: Sides) -> AppBackup.PortableData {
        var portable = sides.remote.portable ?? AppBackup.PortableData()
        let remote = sides.remote.portable
        let local = sides.local.portable
        portable.cmsSites = typedList(CollectionName.cmsSites, sides, orders: [remote?.cmsSites?.map(\.key), local?.cmsSites?.map(\.key)])
        portable.pluginSubscriptions = typedList(CollectionName.pluginSubscriptions, sides,
                                                 orders: [remote?.pluginSubscriptions?.map(\.url), local?.pluginSubscriptions?.map(\.url)])
        portable.pluginBundles = mergedBundles(sides)
        portable.homePrefs = mergedHomePrefs(sides) ?? portable.homePrefs
        applyScalars(sides.merged.groups[GroupName.portable]?.values ?? [:], to: &portable)
        portable.configTombstones = sides.merged.tombstones.isEmpty ? nil : sides.merged.tombstones
        return portable
    }

    private static func mergedBundles(_ sides: Sides) -> [AppBackup.PortableData.PluginBundleItem]? {
        let remoteBundles = sides.remote.portable?.pluginBundles
        let orders = [remoteBundles?.map(\.id), sides.local.portable?.pluginBundles?.map(\.id)]
        guard var bundles: [AppBackup.PortableData.PluginBundleItem] = typedList(CollectionName.pluginBundles, sides, orders: orders) else {
            return nil
        }
        let remoteCookies = Dictionary((remoteBundles ?? []).map { ($0.id, $0.cookies) }, uniquingKeysWith: { first, _ in first })
        for index in bundles.indices {
            bundles[index].cookies = remoteCookies[bundles[index].id] ?? nil
        }
        return bundles
    }

    private static func mergedHomePrefs(_ sides: Sides) -> AppBackup.PortableData.HomePrefs? {
        let group = sides.merged.groups[GroupName.homePrefs]?.values
        let folders = sides.merged.collections[CollectionName.homeFolders]
        guard group != nil || folders != nil || sides.local.portable?.homePrefs != nil else { return nil }
        var object = group ?? [:]
        let orders = [sides.remote.portable?.homePrefs?.homeFolders?.map(\.id), sides.local.portable?.homePrefs?.homeFolders?.map(\.id)]
        let folderValues = orderedIDs(folders ?? [:], orders: orders).compactMap { folders?[$0].map(SyncValue.object) }
        if !folderValues.isEmpty { object[homeFoldersField] = .array(folderValues) }
        return decode(AppBackup.PortableData.HomePrefs.self, from: .object(object))
    }

    private static func applyScalars(_ values: [String: SyncValue], to portable: inout AppBackup.PortableData) {
        portable.adultUnlocked = boolValue(values["adultUnlocked"])
        portable.adStripEnabled = boolValue(values["adStripEnabled"])
    }

    // MARK: 插件目录

    /// 同一插件同时出现在 `pluginFiles` 与 `pluginBundles` 时以 `pluginBundles` 为准：
    /// 目录文件与 `index.json` 只为本机还没有的插件保留，已安装的插件由 `pluginBundles` 更新。
    private static func restrictPluginFiles(_ sides: Sides, archive: inout AppBackup.Archive) {
        guard sides.remote.portable?.pluginBundles != nil else { return }
        let installed = Set(sides.local.portable?.pluginBundles?.map(\.id) ?? []).union(sides.local.pluginFiles.keys)
        let fresh = Set(sides.merged.collections[CollectionName.pluginBundles]?.keys.map { $0 } ?? []).subtracting(installed)
        archive.pluginFiles = sides.remote.pluginFiles.filter { fresh.contains($0.key) }
        guard let base64 = sides.remote.pluginsIndexBase64, let data = Data(base64Encoded: base64),
              let records = try? JSONDecoder().decode([InstalledPlugin].self, from: data) else {
            archive.pluginsIndexBase64 = nil
            return
        }
        let kept = records.filter { fresh.contains($0.id) }
        archive.pluginsIndexBase64 = kept.isEmpty ? nil : (try? JSONEncoder().encode(kept))?.base64EncodedString()
    }

    // MARK: 工具

    /// 合并结果的条目按「云端顺序 → 本机顺序」排列；集合不存在时返回 nil。
    private static func typedList<T: Decodable>(_ name: String, _ sides: Sides, orders: [[String]?]) -> [T]? {
        guard let items = sides.merged.collections[name] else {
            let hadSection = sides.remote.portable != nil || sides.local.portable != nil
            return hadSection ? [] : nil
        }
        return orderedIDs(items, orders: orders).compactMap { id in items[id].flatMap { decode(T.self, from: .object($0)) } }
    }

    private static func orderedIDs(_ items: [String: SyncItem], orders: [[String]?]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in Array(orders.compactMap { $0 }.joined()) + items.keys.sorted() where items[id] != nil {
            if seen.insert(id).inserted { out.append(id) }
        }
        return out
    }

    private static func decode<T: Decodable>(_ type: T.Type, from value: SyncValue) -> T? {
        guard let data = try? value.jsonData() else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func boolValue(_ value: SyncValue?) -> Bool? {
        if case .bool(let flag) = value { return flag }
        return nil
    }
}
