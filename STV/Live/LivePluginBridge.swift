import Foundation

/// 直播插件化桥接（1.0.3811，3902 改订阅版）：斗鱼/虎牙/快手/哔哩哔哩/电视的分类、
/// 房间、搜索、取流只走已安装的 type=live JS 插件
/// （com.idj.live.<平台>，从合并订阅安装）；插件缺失/停用/报错不回退原生，
/// 删掉插件直播栏对应平台即消失。平台接口改版只需更新插件，不用重新打包 App。
/// 插件契约：home/category/search 返回 {categories:[{id,name,group}],
/// items:[{id,title,cover,author,avatar,remarks,playCount}],hasMore}，
/// play({episodeId}) 返回 {streams:[{name,url,format,headers}]}。
/// 弹幕仍走原生（插件不接弹幕协议）。
enum LivePluginBridge {
    static func pluginID(for platform: LivePlatformKind) -> String {
        platform.pluginID
    }

    /// 已安装且启用的全部 live 插件（3907 动态平台行的数据源）：
    /// 直播栏按此生成平台，删掉/停用插件对应平台即消失。
    static func activeLivePlugins() -> [InstalledPlugin] {
        PluginStore.allSnapshot().filter { $0.enabled && $0.manifest.type == .live }
    }
    static let tvPluginID = "com.idj.live.tv"

    /// 已安装且启用、类型为 live 的平台插件 id；没有则 nil（直播栏不显示该平台）。
    static func activePluginID(for platform: LivePlatformKind) -> String? {
        let id = pluginID(for: platform)
        guard let rec = PluginStore.snapshot(id), rec.enabled,
              rec.manifest.type == .live else { return nil }
        return id
    }

    static var activeTVPluginID: String? {
        guard let rec = PluginStore.snapshot(tvPluginID), rec.enabled,
              rec.manifest.type == .live else { return nil }
        return tvPluginID
    }

    // MARK: - 会话线路选择（画质/线路面板选的 stream 名，只记本次运行）

    private static let lock = NSLock()
    nonisolated(unsafe) private static var sessionStreamName: [String: String] = [:]

    static func setSessionStream(platform: LivePlatformKind, name: String) {
        lock.lock(); sessionStreamName[platform.rawValue] = name; lock.unlock()
    }
    private static func sessionStream(platform: LivePlatformKind) -> String? {
        lock.lock(); defer { lock.unlock() }
        return sessionStreamName[platform.rawValue]
    }

    // MARK: - 分类 / 房间 / 搜索

    static func categories(platform: LivePlatformKind) async throws -> [LiveCategoryItem] {
        guard let pid = activePluginID(for: platform) else {
            throw LivePlatformError("无直播插件")
        }
        let r = try await PluginRuntime.call(pid, "home", [:], timeout: 20)
        let o = r as? [String: Any] ?? [:]
        return parseCategories(o["categories"], platform: platform)
    }

    static func rooms(platform: LivePlatformKind, category: LiveCategoryItem?, page: Int)
        async throws -> (rooms: [LiveRoomItem], hasMore: Bool) {
        guard let pid = activePluginID(for: platform) else {
            throw LivePlatformError("无直播插件")
        }
        let r: Any
        if category == nil && page <= 1 {
            r = try await PluginRuntime.call(pid, "home", [:], timeout: 20)
        } else {
            r = try await PluginRuntime.call(
                pid, "category",
                ["id": category?.id ?? "", "page": page, "filters": [String: String]()],
                timeout: 20)
        }
        return parseRooms(r, platform: platform)
    }

    static func search(platform: LivePlatformKind, keyword: String, page: Int)
        async throws -> (rooms: [LiveRoomItem], hasMore: Bool) {
        guard let pid = activePluginID(for: platform) else {
            throw LivePlatformError("无直播插件")
        }
        let r = try await PluginRuntime.call(
            pid, "search", ["keyword": keyword, "page": page], timeout: 20)
        return parseRooms(r, platform: platform)
    }

    // MARK: - 取流

    static func playStream(platform: LivePlatformKind, roomId: String) async throws -> LivePlayStream {
        guard let pid = activePluginID(for: platform) else {
            throw LivePlatformError("无直播插件")
        }
        let r = try await PluginRuntime.call(
            pid, "play",
            ["episodeId": roomId, "id": roomId, "line": ""],
            timeout: 25)
        let o = r as? [String: Any] ?? [:]
        let streams = parseStreams(o)
        guard !streams.isEmpty else {
            throw LivePlatformError("插件没有返回播放地址，房间可能未开播")
        }
        // 面板：全部 stream 作为线路选项，选中 = 会话选择或第一条（默认档）。
        let pickedName = sessionStream(platform: platform)
        let picked = streams.first { $0.name == pickedName } ?? streams[0]
        let options = streams.map {
            LiveQualityOption(id: "l:\($0.name)", name: $0.name,
                              detail: URL(string: $0.url)?.host ?? "",
                              group: "线路")
        }
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: "\(platform.rawValue)|\(roomId)",
                options: options, selectedIds: ["l:\(picked.name)"])
        }
        guard let url = URL(string: picked.url) else {
            throw LivePlatformError("插件返回的播放地址无效")
        }
        return LivePlayStream(url: url, headers: picked.headers, qualityName: picked.name)
    }

    // MARK: - 电视直播（频道清单来自插件，播放地址即频道 id）

    /// 电视插件 home 的全部频道；插件把完整清单放在 items 里
    /// （id=流地址、title=频道名、remarks=分组、cover=台标）。
    static func tvChannels() async throws -> [LiveChannel] {
        guard let pid = activeTVPluginID else { throw LivePlatformError("无电视插件") }
        let r = try await PluginRuntime.call(pid, "home", [:], timeout: 25)
        let o = r as? [String: Any] ?? [:]
        let items = (o["items"] as? [[String: Any]]) ?? []
        var channels: [LiveChannel] = []
        for item in items {
            let url = liveStr(item["id"])
            let name = liveStr(item["title"])
            guard !url.isEmpty, !name.isEmpty,
                  url.hasPrefix("http://") || url.hasPrefix("https://") else { continue }
            channels.append(LiveChannel(
                index: channels.count, name: name,
                group: liveStr(item["remarks"]).isEmpty ? "其他" : liveStr(item["remarks"]),
                logo: liveStr(item["cover"]), tvgName: liveStr(item["author"]),
                url: url, headers: [:]))
        }
        guard !channels.isEmpty else { throw LivePlatformError("电视插件没有返回频道") }
        return channels
    }

    // MARK: - 解析

    private struct ParsedStream {
        let name: String
        let url: String
        let headers: [String: String]
    }

    private static func parseStreams(_ o: [String: Any]) -> [ParsedStream] {
        var raw = (o["streams"] as? [[String: Any]]) ?? []
        if raw.isEmpty, !liveStr(o["url"]).isEmpty { raw = [o] }
        var seen = Set<String>()
        return raw.prefix(12).compactMap { st in
            var url = liveStr(st["url"])
            if url.hasPrefix("http://") {
                // 平台 CDN 多支持 https；电视清单的 http 频道不走这里。
                url = "https://" + String(url.dropFirst(7))
            }
            guard url.hasPrefix("https://"), seen.insert(url).inserted else { return nil }
            let name = liveStr(st["name"]).isEmpty ? "线路" : liveStr(st["name"])
            var headers: [String: String] = [:]
            for (k, v) in liveDict(st["headers"]) { headers[k] = liveStr(v) }
            return ParsedStream(name: name, url: url, headers: headers)
        }
    }

    private static func parseCategories(_ raw: Any?, platform: LivePlatformKind) -> [LiveCategoryItem] {
        let list = (raw as? [[String: Any]]) ?? []
        return list.prefix(500).compactMap { c in
            let id = liveStr(c["id"]), name = liveStr(c["name"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let group = liveStr(c["group"]).isEmpty ? platform.title : liveStr(c["group"])
            // 斗鱼/哔哩插件支持 parent:<group> 二级聚合（视图的「全部」）。
            let parentId = (platform == .douyu || platform == .bilibili)
                ? "parent:\(group)" : ""
            return LiveCategoryItem(id: id, name: name, parentName: group, parentId: parentId)
        }
    }

    private static func parseRooms(_ r: Any, platform: LivePlatformKind)
        -> (rooms: [LiveRoomItem], hasMore: Bool) {
        let o = r as? [String: Any] ?? [:]
        let items = (o["items"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        let rooms: [LiveRoomItem] = items.prefix(500).compactMap { item in
            let roomId = liveStr(item["id"])
            guard !roomId.isEmpty, seen.insert(roomId).inserted else { return nil }
            return LiveRoomItem(
                platform: platform, roomId: roomId,
                title: liveStr(item["title"]),
                anchor: liveStr(item["author"]),
                cover: liveStr(item["cover"]),
                avatar: liveStr(item["avatar"]),
                online: liveInt(item["playCount"]),
                category: liveStr(item["remarks"]))
        }
        return (rooms, (o["hasMore"] as? Bool ?? false) && !rooms.isEmpty)
    }
}
