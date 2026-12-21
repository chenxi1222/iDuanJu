import Foundation

/// 把 `.idjbackup` 归档中参与三方合并的部分抽取成 `SyncDoc`（iOS 适配层，规格见 `shared/sync/README.md`）。
///
/// - 分组 `ios:defaults`：`defaultsPlistBase64` 中参与三方合并的键，完整快照；
/// - 分组 `homePrefs`：`portable.homePrefs` 除文件夹外的字段，非完整快照；
/// - 分组 `portable`：`portable` 顶层标量，非完整快照；
/// - 集合：跨端统一命名，`pluginBundles` 的 `cookies` 不参与比较。
/// 已移除功能（小说 / 音乐 / Telegram 频道 / TVBox）的旧段不抽取、不合并。
enum SyncArchiveDoc {
    enum GroupName {
        static let defaults = "ios:defaults"
        static let homePrefs = "homePrefs"
        static let portable = "portable"
    }

    enum CollectionName {
        static let cmsSites = "cmsSites"
        static let pluginSubscriptions = "pluginSubscriptions"
        static let pluginBundles = "pluginBundles"
        static let homeFolders = "homeFolders"
    }

    static let homeFoldersField = "homeFolders"
    static let pluginCookiesField = "cookies"

    static func extract(_ archive: AppBackup.Archive) -> SyncDoc {
        var doc = SyncDoc()
        if let defaults = defaultsGroup(archive) { doc.groups[GroupName.defaults] = defaults }
        if let portable = archive.portable { addPortable(portable, to: &doc) }
        doc.tombstones = archive.portable?.configTombstones ?? [:]
        return doc
    }

    // MARK: 原生设置

    static func defaultsPlist(_ archive: AppBackup.Archive) -> [String: Any]? {
        guard let base64 = archive.defaultsPlistBase64, let data = Data(base64Encoded: base64) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    private static func defaultsGroup(_ archive: AppBackup.Archive) -> SyncGroup? {
        guard let plist = defaultsPlist(archive) else { return nil }
        var values: [String: SyncValue] = [:]
        for (key, value) in plist where SyncDefaultsKeys.isThreeWay(key) {
            values[key] = SyncValue(foundation: value)
        }
        return SyncGroup(isComplete: true, values: values)
    }

    // MARK: portable

    private static func addPortable(_ portable: AppBackup.PortableData, to doc: inout SyncDoc) {
        if let homePrefs = portable.homePrefs, var values = encodedObject(homePrefs) {
            values.removeValue(forKey: homeFoldersField)
            doc.groups[GroupName.homePrefs] = SyncGroup(isComplete: false, values: values)
            doc.collections[CollectionName.homeFolders] = collection(homePrefs.homeFolders ?? [], id: \.id)
        }
        let scalars = portableScalars(portable)
        if !scalars.isEmpty { doc.groups[GroupName.portable] = SyncGroup(isComplete: false, values: scalars) }
        if let list = portable.cmsSites { doc.collections[CollectionName.cmsSites] = collection(list, id: \.key) }
        if let list = portable.pluginSubscriptions {
            doc.collections[CollectionName.pluginSubscriptions] = collection(list, id: \.url)
        }
        if let list = portable.pluginBundles {
            let items = collection(list, id: \.id)
            doc.collections[CollectionName.pluginBundles] = items.mapValues { $0.filter { $0.key != pluginCookiesField } }
        }
    }

    private static func portableScalars(_ portable: AppBackup.PortableData) -> [String: SyncValue] {
        var values: [String: SyncValue] = [:]
        if let flag = portable.adultUnlocked { values["adultUnlocked"] = .bool(flag) }
        if let flag = portable.adStripEnabled { values["adStripEnabled"] = .bool(flag) }
        return values
    }

    // MARK: 工具

    static func collection<T: Encodable>(_ list: [T], id: (T) -> String) -> [String: SyncItem] {
        var out: [String: SyncItem] = [:]
        for element in list {
            let key = id(element)
            guard !key.isEmpty, out[key] == nil, let item = encodedObject(element) else { continue }
            out[key] = item
        }
        return out
    }

    static func encodedObject<T: Encodable>(_ value: T) -> [String: SyncValue]? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return SyncValue(jsonData: data)?.objectValue
    }
}
