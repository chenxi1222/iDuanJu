import Foundation
import UIKit

/// Full-fidelity local backup & smart-merge restore (`.idjbackup`).
///
/// Why this exists:
/// - When iOS sideload users switch signing certificates (or a certificate gets revoked) or move to a new device,
///   iOS `installd` forbids overwriting an app signed with a different `TeamIdentifier`.
/// - `AppBackup` packages all installed plugins (including JS sources, hashes, extra domains, settings & cookies),
///   subscriptions, watch history, favorites, source gates/order, and manga favorites + progress
///   into one compact `.idjbackup` file. Sections for removed features (novel / music / Telegram
///   channels / TVBox) in old backups are ignored on restore and never written again.
/// - Alongside `UIFileSharingEnabled = true`, `writeAutoBackupIfNeeded()` keeps `Documents/AutoBackup/latest.idjbackup`
///   up to date so users can still copy their backup out from Apple's built-in "Files" app even after a certificate revoke.
enum AppBackup {
    static let fileExtension = "idjbackup"
    static let magicString = "idjbackup-v1"
    private static let binaryHeader = Data([0x49, 0x44, 0x4A, 0x42, 0x01]) // "IDJB" + v1

    struct Archive: Codable {
        var magic: String = AppBackup.magicString
        var version: Int = 1
        var createdAt: Date = Date()
        var appVersion: String
        var defaultsPlistBase64: String?
        var pluginsIndexBase64: String?
        /// `<safePluginDir>` -> `<fileName>` -> base64 bytes
        var pluginFiles: [String: [String: String]] = [:]
        /// Legacy (removed TVBox feature): kept only so old backups still decode; never written, ignored on restore.
        var tvboxFiles: [String: String] = [:]
        /// Legacy (removed novel book sources): kept only so old backups still decode; never written, ignored on restore.
        var legadoSourcesBase64: String?
        /// Legacy (removed novel files): kept only so old backups still decode; never written, ignored on restore.
        var novelFiles: [String: String] = [:]
        /// Cross-platform iOS <-> Android smart-merge payload (optional for backward compatibility).
        var portable: PortableData? = nil
        /// Android-only prefs blob (preserved untouched if present).
        var androidPrefsBase64: String? = nil
    }

    /// Peer-platform native blobs carried over during cross-platform WebDAV two-way sync so iOS and Android
    /// never wipe each other's native snapshots when taking turns uploading `sync.idjbackup`.
    struct RemoteCarryover: Sendable {
        var androidPrefsBase64: String? = nil
    }

    nonisolated static func extractCarryover(from rawData: Data) -> RemoteCarryover? {
        guard let archive = try? decodeArchive(rawData) else { return nil }
        return RemoteCarryover(androidPrefsBase64: archive.androidPrefsBase64)
    }

    struct PortableData: Codable {
        struct Progress: Codable {
            var sid: String
            var title: String
            var cover: String
            var epIndex: Int
            var ep: Int
            var sec: Double
            var dur: Double
            var updatedAtMs: Int64
            var epTitle: String? = nil
            var epGroup: String? = nil
        }
        struct Favorite: Codable {
            var sid: String
            var title: String
            var cover: String
            var updatedAtMs: Int64
        }
        struct CMSSiteItem: Codable {
            var key: String
            var name: String
            var api: String
            var adult: Bool? = nil
            var enabled: Bool? = nil
            var origin: String? = nil
        }
        struct PluginSubItem: Codable {
            var url: String
            var name: String? = nil
        }
        struct PluginBundleItem: Codable {
            var id: String
            var enabled: Bool? = nil
            var origin: String? = nil
            var bundleText: String
            var storageJson: String? = nil
            var settings: [String: String]? = nil
            var extraDomains: [String]? = nil
            var cookies: [PortableCookie]? = nil
        }
        struct PluginAccountItem: Codable {
            var id: String? = nil
            var nickname: String
            var avatarURL: String? = nil
            var subtitle: String? = nil
        }
        struct HomeFolderItem: Codable {
            var id: String
            var name: String
            var icon: String? = nil
            var sourceKeys: [String]
            var lastActiveKey: String? = nil
            var locked: Bool? = nil
        }
        struct HomePrefs: Codable {
            var homeOrder: [String]? = nil
            var homeHidden: [String]? = nil
            var homeFolders: [HomeFolderItem]? = nil
            var homeAliases: [String: String]? = nil
            var bottomTabOrder: [String]? = nil
            var bottomTabLabels: [String: String]? = nil
            var pinnedSearchSources: [String]? = nil
            var showMangaTab: Bool? = nil
            var enableCMS: Bool? = nil
            var adultManga: Bool? = nil
        }
        struct MangaProgressItem: Codable {
            var item: MangaItem
            var chapterId: String
            var chapterTitle: String
            var chapterIndex: Int? = nil
            var page: Int
            var pages: Int
            var updatedAtMs: Int64
        }
        struct PortableCookie: Codable {
            var name: String
            var value: String
            var domain: String
            var path: String
            var secure: Bool
            var expiresMs: Int64? = nil
        }
        struct ContentFilterData: Codable {
            var cjk: [String]
            var latin: [String]
            var nonConsent: [String]
            var updatedAtMs: Int64
        }

        var progress: [Progress]? = nil
        var progressMeta: WatchHistoryMeta? = nil
        var favorites: [Favorite]? = nil
        var favoritesMeta: FavoritesMeta? = nil
        var searchHistory: [String]? = nil
        var searchHistoryMeta: SearchHistoryMeta? = nil
        var cmsSites: [CMSSiteItem]? = nil
        var pluginSubscriptions: [PluginSubItem]? = nil
        var pluginBundles: [PluginBundleItem]? = nil
        var mangaFavorites: [MangaItem]? = nil
        var mangaProgress: [MangaProgressItem]? = nil
        var mangaFavMeta: MangaFavMeta? = nil
        var mangaProgressMeta: MangaProgressMeta? = nil
        var hongguoAccount: HongguoWebAccount.PortableAuth? = nil
        var contentFilter: ContentFilterData? = nil
        var pluginAccounts: [String: PluginAccountItem]? = nil
        var homePrefs: HomePrefs? = nil
        var adultUnlocked: Bool? = nil
        var adStripEnabled: Bool? = nil
        /// 配置类集合的删除记录（集合名 → 条目 id → 删除时间毫秒），见 `shared/sync/README.md`。
        var configTombstones: [String: [String: Int64]]? = nil
    }

    struct RestoreSummary: Equatable {
        var plugins: Int = 0
        var cmsSites: Int = 0
        var favorites: Int = 0
        var history: Int = 0

        var toastText: String {
            var parts: [String] = []
            if plugins > 0 { parts.append("插件 \(plugins) 个") }
            if cmsSites > 0 { parts.append("采集站 \(cmsSites) 个") }
            if favorites > 0 { parts.append("收藏 \(favorites) 部") }
            if history > 0 { parts.append("历史 \(history) 条") }
            return parts.isEmpty ? "已恢复备份设置" : "已恢复：" + parts.joined(separator: " · ")
        }
    }

    enum BackupError: LocalizedError {
        case invalidFormat
        case corruptData

        var errorDescription: String? {
            switch self {
            case .invalidFormat: return "不是有效的 i短剧 备份文件（.idjbackup）"
            case .corruptData: return "备份文件已损坏或版本不受支持"
            }
        }
    }

    nonisolated static func isBackupData(_ data: Data) -> Bool {
        if data.count >= binaryHeader.count, data.prefix(binaryHeader.count) == binaryHeader {
            return true
        }
        guard data.first == UInt8(ascii: "{") else { return false }
        let head = String(decoding: data.prefix(256), as: UTF8.self)
        return head.contains("\"\(magicString)\"")
    }

    // MARK: Export

    static func createBackupData(preserving carryover: RemoteCarryover? = nil, tombstones: SyncTombstones? = nil) async throws -> Data {
        await MainActor.run { LibraryStore.shared.flush() }

        let defaultsSnap: [String: Any] = await MainActor.run {
            let all = UserDefaults.standard.dictionaryRepresentation()
            var filtered: [String: Any] = [:]
            for (k, v) in all where shouldBackupDefaultsKey(k) {
                if PropertyListSerialization.propertyList(v, isValidFor: .binary) {
                    filtered[k] = v
                }
            }
            return filtered
        }

        let appVer: String = await MainActor.run {
            let info = Bundle.main.infoDictionary
            let s = info?["CFBundleShortVersionString"] as? String ?? "1.6"
            let b = info?["CFBundleVersion"] as? String ?? "0"
            return "\(s) (\(b))"
        }

        let hgAuth = await HongguoWebAccount.shared.exportPortableAuth()
        let portableSnap: PortableData = await MainActor.run {
            var snapshot = buildPortableSnapshot(hongguoAccount: hgAuth)
            snapshot.configTombstones = tombstones?.isEmpty == false ? tombstones : nil
            return snapshot
        }

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var archive = Archive(appVersion: appVer)
            archive.portable = portableSnap
            archive.androidPrefsBase64 = carryover?.androidPrefsBase64

            if !defaultsSnap.isEmpty {
                let plist = try PropertyListSerialization.data(fromPropertyList: defaultsSnap, format: .binary, options: 0)
                archive.defaultsPlistBase64 = plist.base64EncodedString()
            }

            // 1. Installed plugins & per-plugin files
            let pluginsRoot = PluginPaths.root
            let indexURL = pluginsRoot.appendingPathComponent("index.json")
            if let indexData = try? Data(contentsOf: indexURL) {
                archive.pluginsIndexBase64 = indexData.base64EncodedString()
            }
            if let children = try? fm.contentsOfDirectory(at: pluginsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for dir in children {
                    guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    let dirName = dir.lastPathComponent
                    guard isSafeSingleName(dirName) else { continue }
                    var filesMap: [String: String] = [:]
                    let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                    for f in items {
                        let name = f.lastPathComponent
                        guard name != "plugin.log", name != "log.txt", isSafeSingleName(name) else { continue }
                        let rv = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard rv?.isRegularFile == true, (rv?.fileSize ?? 0) <= (4 << 20),
                              let d = try? Data(contentsOf: f) else { continue }
                        filesMap[name] = d.base64EncodedString()
                    }
                    if !filesMap.isEmpty {
                        archive.pluginFiles[dirName] = filesMap
                    }
                }
            }

            return try encodeArchive(archive)
        }.value
    }

    @MainActor
    static func exportTemporaryFile() async throws -> URL {
        let data = try await createBackupData()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmm"
        let stamp = df.string(from: Date())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BackupExport", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("i短剧备份-\(stamp).\(fileExtension)")
        try data.write(to: url, options: .atomic)
        // Keep Documents/AutoBackup synchronized whenever the user exports manually.
        Task.detached(priority: .utility) { writeAutoBackupFile(data) }
        return url
    }

    // MARK: Restore (Smart Merge)

    /// - Parameter removals: WebDAV 三方合并算出的本机待删条目与键；手动恢复备份时为空。
    static func restore(from rawData: Data, removing removals: SyncRemovals = .none) async throws -> RestoreSummary {
        guard isBackupData(rawData) else { throw BackupError.invalidFormat }
        await MainActor.run { LibraryStore.shared.flush() }
        // 动手前拍一张状态快照：结束时用它判断这一轮恢复到底有没有真的改动本机数据。
        let before = await HomeRestoreSnapshot.capture()
        await MainActor.run { removePluginsBeforeRestore(removals) }

        let archive: Archive = try await Task.detached(priority: .userInitiated) {
            let archive = try decodeArchive(rawData)
            guard archive.magic == magicString else { throw BackupError.invalidFormat }
            let fm = FileManager.default

            // 1. Restore plugin directories & merge index.json
            let pluginsRoot = PluginPaths.root
            let sortedEncoder = JSONEncoder()
            sortedEncoder.outputFormatting = [.sortedKeys]
            for (dirName, files) in archive.pluginFiles where isSafeSingleName(dirName) {
                let targetDir = pluginsRoot.appendingPathComponent(dirName, isDirectory: true)
                try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                for (fileName, b64) in files where isSafeSingleName(fileName) {
                    guard let bytes = Data(base64Encoded: b64) else { continue }
                    let fileURL = targetDir.appendingPathComponent(fileName)
                    if (try? Data(contentsOf: fileURL)) != bytes {
                        try? bytes.write(to: fileURL, options: .atomic)
                    }
                }
            }
            if let idxB64 = archive.pluginsIndexBase64,
               let idxData = Data(base64Encoded: idxB64),
               let incomingPlugins = try? JSONDecoder().decode([InstalledPlugin].self, from: idxData) {
                let indexURL = pluginsRoot.appendingPathComponent("index.json")
                let existingPlugins = (try? Data(contentsOf: indexURL)).flatMap { try? JSONDecoder().decode([InstalledPlugin].self, from: $0) } ?? []
                let incomingIDs = Set(incomingPlugins.map(\.id))
                // Incoming records win for restored plugins so fileHashes match restored JS files; extra local plugins stay.
                let merged = incomingPlugins + existingPlugins.filter { !incomingIDs.contains($0.id) }
                if merged != existingPlugins, let out = try? sortedEncoder.encode(merged) {
                    try? out.write(to: indexURL, options: .atomic)
                }
            }

            // Legacy sections (tvboxFiles / novelFiles / legadoSourcesBase64) are ignored on restore.
            return archive
        }.value

        // 2. Merge UserDefaults & reload live stores on MainActor
        await MainActor.run {
            applyRemovalsBeforeMerge(removals)
            if let plistB64 = archive.defaultsPlistBase64,
               let plistData = Data(base64Encoded: plistB64),
               let incoming = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                mergeDefaults(incoming, into: UserDefaults.standard)
            }
            if let portable = archive.portable {
                applyPortable(portable)
            }
        }
        // 写回完成后再比一次：文件哈希在后台线程做，随后的 Store 重载只读不写，不算进这次比对。
        let changed = await HomeRestoreSnapshot.capture().differs(from: before)
        await MainActor.run {
            if changed {
                reloadStoresAfterRestore()
                ActorRankStore.shared.invalidate()
            }
            // 只有真改动了本机数据才清首页缓存；备份与本机一致时首页与各 Store 都保持原样。
            BoardCache.shared.reloadIfChanged(changed)
        }
        if let hgAuth = archive.portable?.hongguoAccount {
            await HongguoWebAccount.shared.applyPortableAuth(hgAuth)
        }

        let summary = await MainActor.run {
            RestoreSummary(
                plugins: PluginStore.shared.plugins.count,
                cmsSites: 0,
                favorites: LibraryStore.shared.allFavorites.count,
                history: LibraryStore.shared.progress.count
            )
        }
        Task { await writeAutoBackupIfNeeded(force: true) }
        return summary
    }

    /// 恢复写回后重载所有与恢复相关的 Store。没有实际改动时不必调用：重载本身会重置剧星榜等首页状态。
    @MainActor
    private static func reloadStoresAfterRestore() {
        PluginStore.shared.reloadFromDisk()
        PluginAccountManager.shared.reloadFromDefaults()
        SourceGate.shared.reloadFromDefaults()
        LibraryStore.shared.reloadFromDefaults()
        MangaStore.shared.reloadFromDefaults()
        ContentFilterStore.shared.reloadFromDefaults()
        AppThemeStore.shared.reloadFromDefaults()
        DanmakuSettings.shared.reloadFromDefaults()
    }

    // MARK: Automatic Files-App Anti-Revoke Snapshot

    private nonisolated(unsafe) static var lastAutoBackupAt: Date?
    private nonisolated static let autoLock = NSLock()

    static func writeAutoBackupIfNeeded(force: Bool = false) async {
        // Skip during XCTest / screenshot harness runs.
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["STV_SHOTS"] == "1" { return }

        let hasUserData = await MainActor.run {
            !PluginStore.shared.plugins.isEmpty
                || !PluginStore.shared.subscriptions.isEmpty
                || !LibraryStore.shared.allFavorites.isEmpty
                || !LibraryStore.shared.progress.isEmpty
                || !MangaStore.shared.favorites.isEmpty
        }
        guard hasUserData else { return }

        let shouldRun: Bool = autoLock.withLock {
            if !force, let last = lastAutoBackupAt, Date().timeIntervalSince(last) < 45 {
                return false
            }
            lastAutoBackupAt = Date()
            return true
        }
        guard shouldRun else { return }

        guard let data = try? await createBackupData() else { return }
        await Task.detached(priority: .utility) {
            writeAutoBackupFile(data)
        }.value
    }

    private nonisolated static func writeAutoBackupFile(_ data: Data) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("AutoBackup", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let latest = dir.appendingPathComponent("latest.\(fileExtension)")
        try? data.write(to: latest, options: .atomic)
        let readme = dir.appendingPathComponent("防掉签恢复说明.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            let note = """
            i短剧 自动防掉签备份目录
            ------------------------
            1. latest.idjbackup 会在 App 退到后台或导出备份时自动更新，包含你的已安装插件、片源、观看进度、收藏与漫画进度。
            2. 如果以后签名证书过期/掉签导致无法打开 App，请【先不要急着删数据】：
               先在系统自带「文件」App →「我的 iPhone」→「i短剧」→「AutoBackup」中把 latest.idjbackup 复制保存到别的目录（如 iCloud 云盘或下载项）。
            3. 卸载旧包并安装新签名的 i短剧 后，打开「我的 → 数据备份与迁移 → 从备份文件恢复」，选择 latest.idjbackup 即可一键无损恢复。
            """
            try? Data(note.utf8).write(to: readme, options: .atomic)
        }
    }

    // MARK: Serialization & Merge Helpers

    nonisolated static func encodeArchive(_ archive: Archive) throws -> Data {
        let json = try JSONEncoder().encode(archive)
        if let compressed = try? (json as NSData).compressed(using: .zlib) as Data {
            var out = binaryHeader
            out.append(compressed)
            return out
        }
        return json
    }

    nonisolated static func decodeArchive(_ raw: Data) throws -> Archive {
        let jsonData: Data
        if raw.count >= binaryHeader.count, raw.prefix(binaryHeader.count) == binaryHeader {
            let payload = raw.dropFirst(binaryHeader.count) as NSData
            guard let decompressed = try? payload.decompressed(using: .zlib) as Data else {
                throw BackupError.corruptData
            }
            jsonData = decompressed
        } else {
            jsonData = raw
        }
        guard let archive = try? JSONDecoder().decode(Archive.self, from: jsonData) else {
            return try decodeWithEmptyPeerSections(jsonData)
        }
        return archive
    }

    /// Desktop-first exports omit the peer-native snapshot sections (`pluginFiles` / `tvboxFiles` /
    /// `novelFiles`). Swift's synthesized Codable rejects those missing keys even though the
    /// properties carry defaults, so re-inject empty dictionaries instead of surfacing
    /// `corruptData` for an otherwise valid archive.
    private nonisolated static func decodeWithEmptyPeerSections(_ jsonData: Data) throws -> Archive {
        guard var obj = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            throw BackupError.corruptData
        }
        for key in ["pluginFiles", "tvboxFiles", "novelFiles"] where obj[key] == nil {
            obj[key] = [String: Any]()
        }
        guard let patched = try? JSONSerialization.data(withJSONObject: obj) else { throw BackupError.corruptData }
        if let archive = try? JSONDecoder().decode(Archive.self, from: patched) { return archive }
        // 系统边界容错：portable 中某个字段解码失败（或属于已移除功能）时只丢弃该字段。
        if let portable = obj["portable"] as? [String: Any] { obj["portable"] = sanitizedPortable(portable) }
        guard let sanitized = try? JSONSerialization.data(withJSONObject: obj),
              let archive = try? JSONDecoder().decode(Archive.self, from: sanitized) else {
            throw BackupError.corruptData
        }
        return archive
    }

    nonisolated static func shouldBackupDefaultsKey(_ k: String) -> Bool {
        guard k.hasPrefix("stv.") else { return false }
        // 设备本地键（WebDAV 凭据、红果登录、设备 ID、播放内核等）与已移除功能的键不导出也不导入。
        return !SyncDefaultsKeys.isDeviceLocal(k) && !SyncDefaultsKeys.isRemovedFeature(k)
    }

    @MainActor
    private static func mergeDefaults(_ incoming: [String: Any], into d: UserDefaults) {
        for (key, value) in incoming where shouldBackupDefaultsKey(key) {
            switch key {
            case "stv.progress", "stv.progressMeta",
                 "stv.favorites", "stv.favoritesMeta",
                 "stv.searchHistory", "stv.searchHistoryMeta",
                 "stv.manga.favorites", "stv.manga.favMeta",
                 "stv.manga.progress", "stv.manga.progressMeta",
                 "stv.contentFilter.cjk", "stv.contentFilter.latin", "stv.contentFilter.nonConsent", "stv.contentFilter.updatedAt":
                // Handled atomically right after the loop so collections and their LWW tombstones always merge together.
                break
            case "stv.plugin.account.profiles":
                if let incData = value as? Data,
                   let incMap = try? JSONDecoder().decode([String: PluginAccountProfile].self, from: incData) {
                    let curMap = d.data(forKey: key).flatMap { try? JSONDecoder().decode([String: PluginAccountProfile].self, from: $0) } ?? [:]
                    let merged = curMap.merging(incMap) { _, inc in inc }
                    writeJSONDefaultIfChanged(merged, current: curMap, key: key, into: d)
                }
            default:
                // 配置项直接赋值：WebDAV 同步时本机改动已由三方合并保护（见 `SyncThreeWay`）。
                if let existing = d.object(forKey: key),
                   SyncValue.same(SyncValue(foundation: existing), SyncValue(foundation: value)) {
                    break
                }
                d.set(value, forKey: key)
            }
        }

        // Atomic tombstone-aware merge: watch history
        if incoming["stv.progress"] != nil || incoming["stv.progressMeta"] != nil {
            let curMap = d.data(forKey: "stv.progress").flatMap { try? JSONDecoder().decode([String: WatchProgress].self, from: $0) } ?? [:]
            let curMeta = d.data(forKey: "stv.progressMeta").flatMap { try? JSONDecoder().decode(WatchHistoryMeta.self, from: $0) } ?? WatchHistoryMeta()
            let incMap = (incoming["stv.progress"] as? Data).flatMap { try? JSONDecoder().decode([String: WatchProgress].self, from: $0) } ?? [:]
            let incMeta = (incoming["stv.progressMeta"] as? Data).flatMap { try? JSONDecoder().decode(WatchHistoryMeta.self, from: $0) } ?? WatchHistoryMeta()
            let (merged, mergedMeta) = LibraryStore.mergeWatchHistory(
                localItems: curMap,
                localMeta: curMeta,
                incomingItems: incMap,
                incomingMeta: incMeta
            )
            writeJSONDefaultIfChanged(merged, current: curMap, key: "stv.progress", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.progressMeta", into: d)
        }

        // Atomic tombstone-aware merge: favorites
        if incoming["stv.favorites"] != nil || incoming["stv.favoritesMeta"] != nil {
            let curList = d.data(forKey: "stv.favorites").flatMap { try? JSONDecoder().decode([HGSeries].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.favoritesMeta").flatMap { try? JSONDecoder().decode(FavoritesMeta.self, from: $0) } ?? FavoritesMeta()
            let incList = (incoming["stv.favorites"] as? Data).flatMap { try? JSONDecoder().decode([HGSeries].self, from: $0) } ?? []
            let incMeta = (incoming["stv.favoritesMeta"] as? Data).flatMap { try? JSONDecoder().decode(FavoritesMeta.self, from: $0) } ?? FavoritesMeta()
            let (merged, mergedMeta) = LibraryStore.mergeFavorites(
                localItems: curList,
                localMeta: curMeta,
                incomingItems: incList,
                incomingMeta: incMeta
            )
            writeJSONDefaultIfChanged(merged, current: curList, key: "stv.favorites", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.favoritesMeta", into: d)
        }

        // Atomic tombstone-aware merge: search history
        if incoming["stv.searchHistory"] != nil || incoming["stv.searchHistoryMeta"] != nil {
            let curList = d.data(forKey: "stv.searchHistory").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.searchHistoryMeta").flatMap { try? JSONDecoder().decode(SearchHistoryMeta.self, from: $0) } ?? SearchHistoryMeta()
            let incList = (incoming["stv.searchHistory"] as? Data).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let incMeta = (incoming["stv.searchHistoryMeta"] as? Data).flatMap { try? JSONDecoder().decode(SearchHistoryMeta.self, from: $0) } ?? SearchHistoryMeta()
            let (merged, mergedMeta) = LibraryStore.mergeSearchHistory(
                localItems: curList,
                localMeta: curMeta,
                incomingItems: incList,
                incomingMeta: incMeta,
                limit: 10
            )
            writeJSONDefaultIfChanged(merged, current: curList, key: "stv.searchHistory", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.searchHistoryMeta", into: d)
        }

        // Atomic tombstone-aware merge: manga favorites
        if incoming["stv.manga.favorites"] != nil || incoming["stv.manga.favMeta"] != nil {
            let curList = d.data(forKey: "stv.manga.favorites").flatMap { try? JSONDecoder().decode([MangaItem].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.manga.favMeta").flatMap { try? JSONDecoder().decode(MangaFavMeta.self, from: $0) } ?? MangaFavMeta()
            let incList = (incoming["stv.manga.favorites"] as? Data).flatMap { try? JSONDecoder().decode([MangaItem].self, from: $0) } ?? []
            let incMeta = (incoming["stv.manga.favMeta"] as? Data).flatMap { try? JSONDecoder().decode(MangaFavMeta.self, from: $0) } ?? MangaFavMeta()
            let (merged, mergedMeta) = MangaStore.mergeFavorites(
                localItems: curList,
                localMeta: curMeta,
                incomingItems: incList,
                incomingMeta: incMeta
            )
            writeJSONDefaultIfChanged(merged, current: curList, key: "stv.manga.favorites", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.manga.favMeta", into: d)
        }

        // Atomic tombstone-aware merge: manga reading progress
        if incoming["stv.manga.progress"] != nil || incoming["stv.manga.progressMeta"] != nil {
            let curMap = d.data(forKey: "stv.manga.progress").flatMap { try? JSONDecoder().decode([String: MangaProgress].self, from: $0) } ?? [:]
            let curMeta = d.data(forKey: "stv.manga.progressMeta").flatMap { try? JSONDecoder().decode(MangaProgressMeta.self, from: $0) } ?? MangaProgressMeta()
            let incMap = (incoming["stv.manga.progress"] as? Data).flatMap { try? JSONDecoder().decode([String: MangaProgress].self, from: $0) } ?? [:]
            let incMeta = (incoming["stv.manga.progressMeta"] as? Data).flatMap { try? JSONDecoder().decode(MangaProgressMeta.self, from: $0) } ?? MangaProgressMeta()
            let (merged, mergedMeta) = MangaStore.mergeProgress(local: curMap, localMeta: curMeta, incoming: incMap, incomingMeta: incMeta)
            writeJSONDefaultIfChanged(merged, current: curMap, key: "stv.manga.progress", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.manga.progressMeta", into: d)
        }

        // LWW merge: content filter word lists
        if incoming["stv.contentFilter.cjk"] != nil || incoming["stv.contentFilter.latin"] != nil || incoming["stv.contentFilter.nonConsent"] != nil {
            let curTs = Int64(d.double(forKey: "stv.contentFilter.updatedAt"))
            let incTs = Int64((incoming["stv.contentFilter.updatedAt"] as? Double) ?? 0)
            if incTs >= curTs {
                for k in ["stv.contentFilter.cjk", "stv.contentFilter.latin", "stv.contentFilter.nonConsent"] {
                    if let v = incoming[k] { d.set(v, forKey: k) }
                }
                if incTs > 0 { d.set(Double(incTs), forKey: "stv.contentFilter.updatedAt") }
            }
        }
    }

    private nonisolated static func isSafeSingleName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    // MARK: Cross-Platform Portable Bridge (iOS <-> Android)

    private nonisolated static func portableSid(for series: HGSeries) -> String {
        LibraryStore.portableSid(for: series)
    }

    private nonisolated static func parsePortableSid(_ sid: String) -> (DramaSource, String) {
        LibraryStore.parsePortableSid(sid)
    }

    @MainActor
    private static func buildPortableSnapshot(hongguoAccount: HongguoWebAccount.PortableAuth?) -> PortableData {
        let lib = LibraryStore.shared
        let progs = lib.progress.values.map { p in
            PortableData.Progress(
                sid: portableSid(for: p.series),
                title: p.series.title,
                cover: p.series.cover,
                epIndex: p.episodeIndex,
                ep: p.episodeNumber,
                sec: p.seconds,
                dur: p.duration,
                updatedAtMs: Int64((p.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
            )
        }
        let favs = lib.allFavorites.enumerated().map { idx, s -> PortableData.Favorite in
            let psid = portableSid(for: s)
            let ts = lib.favoritesMeta.added[psid] ?? max(1, Int64(lib.allFavorites.count - idx))
            return PortableData.Favorite(
                sid: psid,
                title: s.title,
                cover: s.cover,
                updatedAtMs: ts
            )
        }
        let pluginSubs = PluginStore.shared.subscriptions.map { sub in
            PortableData.PluginSubItem(url: sub.url, name: sub.name)
        }
        var bundles: [PortableData.PluginBundleItem] = []
        // 键序固定，保证同一插件每次导出的 bundleText 相同，三方合并才不会误判为本机修改。
        let sortedKeysEncoder = JSONEncoder()
        sortedKeysEncoder.outputFormatting = [.sortedKeys]
        let pluginsRoot = PluginPaths.root
        for p in PluginStore.shared.plugins {
            let dir = pluginsRoot.appendingPathComponent(p.id, isDirectory: true)
            let entryURL = dir.appendingPathComponent(p.manifest.entry)
            if let jsData = try? Data(contentsOf: entryURL),
               let jsText = String(data: jsData, encoding: .utf8),
               let bundleData = try? sortedKeysEncoder.encode(PluginBundle(manifest: p.manifest, files: [p.manifest.entry: jsText])),
               let bundleText = String(data: bundleData, encoding: .utf8) {
                let storageText = (try? Data(contentsOf: dir.appendingPathComponent("storage.json"))).flatMap { String(data: $0, encoding: .utf8) }
                let secretKeys = Set((p.manifest.settings ?? []).filter { $0.type == "secret" }.map(\.key))
                let safeSettings = p.settings.filter { !secretKeys.contains($0.key) }
                let jar = PluginRuntime.jar(p.id)
                let cookieItems: [PortableData.PortableCookie]? = jar.exportJSONData().flatMap { data in
                    try? JSONDecoder().decode([PortableData.PortableCookie].self, from: data)
                }
                bundles.append(PortableData.PluginBundleItem(
                    id: p.id,
                    enabled: p.enabled,
                    origin: p.origin,
                    bundleText: bundleText,
                    storageJson: storageText ?? "",
                    settings: safeSettings,
                    extraDomains: p.extraDomains,
                    cookies: cookieItems?.isEmpty == false ? cookieItems : nil
                ))
            }
        }
        // Manga
        let mangaStore = MangaStore.shared
        let mangaProg = mangaStore.recent.prefix(100).map { p in
            PortableData.MangaProgressItem(
                item: p.item,
                chapterId: p.chapterId,
                chapterTitle: p.chapterTitle,
                chapterIndex: p.chapterIndex,
                page: p.page,
                pages: p.pageCount,
                updatedAtMs: Int64((p.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
            )
        }

        // Content filter
        let cf = ContentFilterStore.shared
        let cfData: PortableData.ContentFilterData? = cf.updatedAtMs > 0
            ? PortableData.ContentFilterData(cjk: cf.cjk, latin: cf.latin, nonConsent: cf.nonConsent, updatedAtMs: cf.updatedAtMs)
            : nil

        // Generic plugin login account profiles
        let rawAcct = PluginAccountManager.shared.profiles
        let acctMap: [String: PortableData.PluginAccountItem]? = rawAcct.isEmpty ? nil : Dictionary(uniqueKeysWithValues: rawAcct.map { k, v in
            (k, PortableData.PluginAccountItem(id: v.id, nickname: v.nickname, avatarURL: v.avatarUrl, subtitle: v.subtitle))
        })

        // Home ordering, folded sources & feature tab switches
        let gate = SourceGate.shared
        let homePrefs = PortableData.HomePrefs(
            // 排序、隐藏、别名、置顶为空时也导出空值，「恢复默认」才能经三方合并同步到其他设备。
            homeOrder: gate.homeOrder,
            homeHidden: gate.homeHidden.sorted(),
            homeFolders: gate.homeFolders.isEmpty ? nil : gate.homeFolders.map {
                PortableData.HomeFolderItem(id: $0.id, name: $0.name, icon: $0.icon, sourceKeys: $0.sourceKeys, lastActiveKey: $0.lastActiveKey, locked: $0.locked)
            },
            homeAliases: gate.homeAliases,
            bottomTabOrder: gate.bottomTabOrder,
            bottomTabLabels: gate.bottomTabLabels,
            pinnedSearchSources: gate.pinnedSearchSources,
            showMangaTab: gate.showMangaTab,
            enableCMS: nil,
            adultManga: gate.adultManga
        )

        return PortableData(
            progress: progs,
            progressMeta: lib.progressMeta,
            favorites: favs,
            favoritesMeta: lib.favoritesMeta,
            searchHistory: lib.searchHistory,
            searchHistoryMeta: lib.searchHistoryMeta,
            cmsSites: nil,
            pluginSubscriptions: pluginSubs,
            pluginBundles: bundles,
            mangaFavorites: mangaStore.favorites,
            mangaProgress: mangaProg,
            mangaFavMeta: mangaStore.favMeta,
            mangaProgressMeta: mangaStore.progressMeta,
            hongguoAccount: hongguoAccount,
            contentFilter: cfData,
            pluginAccounts: acctMap,
            homePrefs: homePrefs,
            // 导出持久化的黄果开关（与 Android「显示成人片源」对应），不混入本次会话的面容解锁状态。
            adultUnlocked: gate.huangguo,
            adStripEnabled: HLSAdFilter.enabled
        )
    }

    @MainActor
    private static func applyPortable(_ portable: PortableData) {
        let d = UserDefaults.standard

        // 1. Watch progress + LWW deletion tombstones
        let incProgs = portable.progress ?? []
        let incProgMeta = portable.progressMeta ?? WatchHistoryMeta()
        if !incProgs.isEmpty || incProgMeta.clearedAt > 0 || !incProgMeta.deleted.isEmpty {
            let curMap = d.data(forKey: "stv.progress").flatMap { try? JSONDecoder().decode([String: WatchProgress].self, from: $0) } ?? [:]
            let curMeta = d.data(forKey: "stv.progressMeta").flatMap { try? JSONDecoder().decode(WatchHistoryMeta.self, from: $0) } ?? WatchHistoryMeta()
            var incMap: [String: WatchProgress] = [:]
            for p in incProgs {
                let (src, sid) = parsePortableSid(p.sid)
                let series = HGSeries(source: src, seriesId: sid, title: p.title, cover: p.cover)
                let wp = WatchProgress(series: series, episodeIndex: p.epIndex, episodeNumber: p.ep, seconds: p.sec, duration: p.dur, updatedAt: Date(timeIntervalSince1970: Double(p.updatedAtMs) / 1000.0))
                if let prev = incMap[series.id], prev.updatedAt > wp.updatedAt { continue }
                incMap[series.id] = wp
            }
            let (merged, mergedMeta) = LibraryStore.mergeWatchHistory(
                localItems: curMap,
                localMeta: curMeta,
                incomingItems: incMap,
                incomingMeta: incProgMeta
            )
            writeJSONDefaultIfChanged(merged, current: curMap, key: "stv.progress", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.progressMeta", into: d)
        }

        // 2. Favorites + LWW deletion tombstones
        let incFavs = portable.favorites ?? []
        var incFavMeta = portable.favoritesMeta ?? FavoritesMeta()
        if !incFavs.isEmpty || incFavMeta.clearedAt > 0 || !incFavMeta.deleted.isEmpty {
            let cur = d.data(forKey: "stv.favorites").flatMap { try? JSONDecoder().decode([HGSeries].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.favoritesMeta").flatMap { try? JSONDecoder().decode(FavoritesMeta.self, from: $0) } ?? FavoritesMeta()
            let incomingSeries = incFavs.sorted { $0.updatedAtMs > $1.updatedAtMs }.map { f -> HGSeries in
                let (src, sid) = parsePortableSid(f.sid)
                let series = HGSeries(source: src, seriesId: sid, title: f.title, cover: f.cover)
                let ck = LibraryStore.portableSid(for: series)
                if f.updatedAtMs > (incFavMeta.added[ck] ?? 0) { incFavMeta.added[ck] = f.updatedAtMs }
                return series
            }
            let (merged, mergedMeta) = LibraryStore.mergeFavorites(
                localItems: cur,
                localMeta: curMeta,
                incomingItems: incomingSeries,
                incomingMeta: incFavMeta
            )
            writeJSONDefaultIfChanged(merged, current: cur, key: "stv.favorites", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.favoritesMeta", into: d)
        }

        // 3. Search history + tombstones
        let incSearch = portable.searchHistory ?? []
        let incSearchMeta = portable.searchHistoryMeta ?? SearchHistoryMeta()
        if !incSearch.isEmpty || incSearchMeta.clearedAt > 0 || !incSearchMeta.deleted.isEmpty {
            let cur = d.data(forKey: "stv.searchHistory").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.searchHistoryMeta").flatMap { try? JSONDecoder().decode(SearchHistoryMeta.self, from: $0) } ?? SearchHistoryMeta()
            let (merged, mergedMeta) = LibraryStore.mergeSearchHistory(
                localItems: cur,
                localMeta: curMeta,
                incomingItems: incSearch,
                incomingMeta: incSearchMeta,
                limit: 10
            )
            writeJSONDefaultIfChanged(merged, current: cur, key: "stv.searchHistory", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.searchHistoryMeta", into: d)
        }

        // 4. Plugin subscriptions (legacy cmsSites field is silently ignored)
        if let incSubs = portable.pluginSubscriptions, !incSubs.isEmpty {
            let cur = d.data(forKey: "stv.plugins.subscriptions").flatMap { try? JSONDecoder().decode([PluginSubscription].self, from: $0) } ?? []
            let mapped = incSubs.filter { !$0.url.isEmpty }.map { PluginSubscription(url: $0.url, name: $0.name ?? "") }
            let merged = upsertByID(mapped, into: cur, id: \.url) { local, inc in
                var sub = local
                if !inc.name.isEmpty { sub.name = inc.name }
                return sub
            }
            writeJSONDefaultIfChanged(merged, current: cur, key: "stv.plugins.subscriptions", into: d)
        }

        // 5. Manga favorites (with tombstones) & reading progress
        let incMangaFavs = portable.mangaFavorites ?? []
        let incMangaMeta = portable.mangaFavMeta ?? MangaFavMeta()
        if !incMangaFavs.isEmpty || !incMangaMeta.deleted.isEmpty {
            let curFavs = d.data(forKey: "stv.manga.favorites").flatMap { try? JSONDecoder().decode([MangaItem].self, from: $0) } ?? []
            let curMeta = d.data(forKey: "stv.manga.favMeta").flatMap { try? JSONDecoder().decode(MangaFavMeta.self, from: $0) } ?? MangaFavMeta()
            let (merged, mergedMeta) = MangaStore.mergeFavorites(localItems: curFavs, localMeta: curMeta, incomingItems: incMangaFavs, incomingMeta: incMangaMeta)
            writeJSONDefaultIfChanged(merged, current: curFavs, key: "stv.manga.favorites", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.manga.favMeta", into: d)
        }
        let incMangaProg = portable.mangaProgress ?? []
        let incMangaProgMeta = portable.mangaProgressMeta ?? MangaProgressMeta()
        if !incMangaProg.isEmpty || !incMangaProgMeta.deleted.isEmpty {
            let curMap = d.data(forKey: "stv.manga.progress").flatMap { try? JSONDecoder().decode([String: MangaProgress].self, from: $0) } ?? [:]
            let curMeta = d.data(forKey: "stv.manga.progressMeta").flatMap { try? JSONDecoder().decode(MangaProgressMeta.self, from: $0) } ?? MangaProgressMeta()
            var incMap: [String: MangaProgress] = [:]
            for p in incMangaProg {
                incMap[p.item.id] = MangaProgress(
                    item: p.item,
                    chapterId: p.chapterId,
                    chapterTitle: p.chapterTitle,
                    chapterIndex: p.chapterIndex ?? 0,
                    page: p.page,
                    pageCount: p.pages,
                    updatedAt: Date(timeIntervalSince1970: Double(p.updatedAtMs) / 1000.0)
                )
            }
            let (merged, mergedMeta) = MangaStore.mergeProgress(local: curMap, localMeta: curMeta, incoming: incMap, incomingMeta: incMangaProgMeta)
            writeJSONDefaultIfChanged(merged, current: curMap, key: "stv.manga.progress", into: d)
            writeJSONDefaultIfChanged(mergedMeta, current: curMeta, key: "stv.manga.progressMeta", into: d)
        }

        // 6. Content filter word lists (LWW)
        if let cf = portable.contentFilter {
            ContentFilterStore.shared.mergeFromSync(cjk: cf.cjk, latin: cf.latin, nonConsent: cf.nonConsent, updatedAtMs: cf.updatedAtMs)
        }

        // 7. Plugin bundles (merge cleanly — NEVER wipe existing settings/extraDomains/exported/publicKey/learnedUA!)
        if let incBundles = portable.pluginBundles, !incBundles.isEmpty {
            let fm = FileManager.default
            let sortedEncoder = JSONEncoder()
            sortedEncoder.outputFormatting = [.sortedKeys]
            let pluginsRoot = PluginPaths.root
            let indexURL = pluginsRoot.appendingPathComponent("index.json")
            var installed = (try? Data(contentsOf: indexURL)).flatMap { try? JSONDecoder().decode([InstalledPlugin].self, from: $0) } ?? []
            var changed = false
            for item in incBundles {
                guard let bData = item.bundleText.data(using: .utf8),
                      let bundle = try? JSONDecoder().decode(PluginBundle.self, from: bData),
                      let js = bundle.files[bundle.manifest.entry] else { continue }
                let pid = bundle.manifest.id
                guard isSafeSingleName(pid), isSafeSingleName(bundle.manifest.entry) else { continue }
                let idx = installed.firstIndex(where: { $0.id == pid })
                let dir = pluginsRoot.appendingPathComponent(pid, isDirectory: true)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let jsData = Data(js.utf8)
                let entryURL = dir.appendingPathComponent(bundle.manifest.entry)
                if (try? Data(contentsOf: entryURL)) != jsData {
                    try? jsData.write(to: entryURL, options: .atomic)
                }
                let manifestURL = dir.appendingPathComponent("manifest.json")
                let manifestChanged = idx.map { installed[$0].manifest != bundle.manifest } ?? true
                if (!fm.fileExists(atPath: manifestURL.path) || manifestChanged),
                   let mData = try? sortedEncoder.encode(bundle.manifest) {
                    try? mData.write(to: manifestURL, options: .atomic)
                }
                let storageURL = dir.appendingPathComponent("storage.json")
                if let st = item.storageJson {
                    if st.isEmpty {
                        if fm.fileExists(atPath: storageURL.path) {
                            try? fm.removeItem(at: storageURL)
                        }
                    } else {
                        let stData = Data(st.utf8)
                        if (try? Data(contentsOf: storageURL)) != stData {
                            try? stData.write(to: storageURL, options: .atomic)
                        }
                    }
                }
                if let incCookies = item.cookies, !incCookies.isEmpty,
                   let cData = try? sortedEncoder.encode(incCookies) {
                    let jar = PluginCookieJar(file: dir.appendingPathComponent("cookies.plist"), persistSessionCookies: bundle.manifest.allowsLogin)
                    jar.importJSONData(cData)
                }
                let hash = PluginManifest.fileHash(jsData)
                if let idx {
                    let prev = installed[idx]
                    var rec = prev
                    rec.manifest = bundle.manifest
                    rec.enabled = item.enabled ?? rec.enabled
                    rec.fileHashes = [bundle.manifest.entry: hash]
                    if let org = item.origin, !org.isEmpty { rec.origin = org }
                    if let incSettings = item.settings {
                        // 直接赋值，只保留本机的 secret 设置（它们不进 portable）。
                        let secretKeys = Set((bundle.manifest.settings ?? []).filter { $0.type == "secret" }.map(\.key))
                        rec.settings = rec.settings.filter { secretKeys.contains($0.key) }.merging(incSettings) { _, inc in inc }
                    }
                    if let incDomains = item.extraDomains {
                        rec.extraDomains = incDomains
                    }
                    if rec != prev {
                        installed[idx] = rec
                        changed = true
                    }
                } else {
                    var rec = InstalledPlugin(
                        manifest: bundle.manifest,
                        enabled: item.enabled ?? true,
                        fileHashes: [bundle.manifest.entry: hash],
                        origin: item.origin ?? "同步"
                    )
                    if let incSettings = item.settings { rec.settings = incSettings }
                    if let incDomains = item.extraDomains { rec.extraDomains = incDomains }
                    installed.append(rec)
                    changed = true
                }
            }
            if changed, let out = try? sortedEncoder.encode(installed) {
                try? out.write(to: indexURL, options: .atomic)
            }
        }

        // 8. Generic plugin account profiles
        if let accts = portable.pluginAccounts, !accts.isEmpty {
            let curMap = d.data(forKey: "stv.plugin.account.profiles").flatMap { try? JSONDecoder().decode([String: PluginAccountProfile].self, from: $0) } ?? [:]
            var merged = curMap
            for (pid, item) in accts where !item.nickname.isEmpty {
                if merged[pid] == nil {
                    merged[pid] = PluginAccountProfile(id: item.id ?? "", nickname: item.nickname, avatarUrl: item.avatarURL ?? "", subtitle: item.subtitle ?? "")
                }
            }
            writeJSONDefaultIfChanged(merged, current: curMap, key: "stv.plugin.account.profiles", into: d)
        }

        // 9. Home layout & feature tab preferences
        let gate = SourceGate.shared
        if let hp = portable.homePrefs {
            if let incOrder = hp.homeOrder {
                writeFoundationDefaultIfChanged(incOrder, current: gate.homeOrder, key: "stv.home.sourceOrder", into: d)
            }
            if let incHidden = hp.homeHidden {
                let normalized = incHidden.map(SourceGate.normalizeHomeKey)
                if Set(normalized) != gate.homeHidden || (d.object(forKey: "stv.home.hiddenSources") != nil && (d.stringArray(forKey: "stv.home.hiddenSources") ?? []) != normalized) {
                    d.set(normalized, forKey: "stv.home.hiddenSources")
                }
            }
            if let incFolders = hp.homeFolders, !incFolders.isEmpty {
                let mapped = incFolders.map {
                    HomeFolder(
                        id: $0.id,
                        name: $0.name,
                        icon: $0.icon ?? "folder",
                        sourceKeys: $0.sourceKeys.map(SourceGate.normalizeHomeKey),
                        lastActiveKey: $0.lastActiveKey.map(SourceGate.normalizeHomeKey),
                        locked: $0.locked ?? false
                    )
                }
                writeJSONDefaultIfChanged(mapped, current: gate.homeFolders, key: "stv.home.folders", into: d)
            }
            if let incAliases = hp.homeAliases {
                var aliases: [String: String] = [:]
                for (k, v) in incAliases where !v.isEmpty {
                    aliases[SourceGate.normalizeHomeKey(k)] = v
                }
                writeFoundationDefaultIfChanged(aliases, current: gate.homeAliases, key: "stv.home.sourceAliases", into: d)
            }
            if let incBottomOrder = hp.bottomTabOrder {
                let cleanOrder = SourceGate.sanitizeBottomTabOrder(incBottomOrder)
                writeFoundationDefaultIfChanged(cleanOrder, current: gate.bottomTabOrder, key: SourceGate.bottomTabOrderKey, into: d)
            }
            if let incBottomLabels = hp.bottomTabLabels {
                let cleanLabels = SourceGate.sanitizeBottomTabLabels(incBottomLabels)
                writeFoundationDefaultIfChanged(cleanLabels, current: gate.bottomTabLabels, key: SourceGate.bottomTabLabelsKey, into: d)
            }
            if let incPinned = hp.pinnedSearchSources {
                writeFoundationDefaultIfChanged(incPinned, current: gate.pinnedSearchSources, key: "stv.search.pinnedSources", into: d)
            }
            if let v = hp.showMangaTab { writeBoolDefaultIfChanged(v, current: gate.showMangaTab, key: "stv.home.showManga", into: d) }
            if let v = hp.adultManga { writeBoolDefaultIfChanged(v, current: gate.adultManga, key: "stv.sources.adultManga", into: d) }
        }

        if let v = portable.adultUnlocked {
            writeBoolDefaultIfChanged(v, current: gate.huangguo, key: "stv.sources.huangguo", into: d)
        }
        if let adStrip = portable.adStripEnabled, HLSAdFilter.enabled != adStrip {
            HLSAdFilter.enabled = adStrip
        }
    }

    private static func writeJSONDefaultIfChanged<T: Encodable>(_ value: T, current: T, key: String, into d: UserDefaults) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let nextData = try? enc.encode(value) else { return }
        if let existingData = d.data(forKey: key) {
            if let a = SyncValue(jsonData: existingData), let b = SyncValue(jsonData: nextData), SyncValue.same(a, b) {
                return
            }
            d.set(nextData, forKey: key)
            return
        }
        if let curData = try? enc.encode(current),
           let a = SyncValue(jsonData: curData),
           let b = SyncValue(jsonData: nextData),
           SyncValue.same(a, b) {
            return
        }
        d.set(nextData, forKey: key)
    }

    private static func writeFoundationDefaultIfChanged(_ value: Any, current: Any, key: String, into d: UserDefaults) {
        let nextVal = SyncValue(foundation: value)
        if let existing = d.object(forKey: key) {
            if SyncValue.same(SyncValue(foundation: existing), nextVal) { return }
            d.set(value, forKey: key)
            return
        }
        if SyncValue.same(SyncValue(foundation: current), nextVal) { return }
        d.set(value, forKey: key)
    }

    private static func writeBoolDefaultIfChanged(_ value: Bool, current: Bool, key: String, into d: UserDefaults) {
        if d.object(forKey: key) != nil {
            if d.bool(forKey: key) != value { d.set(value, forKey: key) }
            return
        }
        if value != current { d.set(value, forKey: key) }
    }
}
