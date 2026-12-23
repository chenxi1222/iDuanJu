import Foundation

/// 抖音直播客户端。
///
/// 接口移植自 PureLive (liuchuancong/pure_live) 的 `douyin_site.dart`
/// / `douyin_search.dart`，2026-12-23 实测匿名可用（只需首页下发的
/// ttwid Cookie，无需登录）：
/// - 推荐 `webcast/feed/`（免签名）
/// - 分类从首页 HTML 的 categoryData 解析
/// - 分类房间 `webcast/web/partition/detail/room/v2/` 必须带
///   a_bogus 签名，无签名返回空 body（见 DouyinABogus）
/// - 房间详情/取流 `webcast/room/web/enter/`（免签名实测可用，
///   仍带签名与 PureLive 一致）
/// - 搜索：aweme 搜索接口匿名返回 2483 需登录，只能走
///   `webcast/web/partition/search/` 匹配分区后列该分区房间
///   （PureLive 的第三级兜底，匿名唯一可用路径）
///
/// 房间标识用复合 id `webRid|roomId`：webRid 拼房间页/enter 接口，
/// roomId（id_str）给弹幕 WS 用；缺失时弹幕启动时从 enter 接口补。
enum DouyinLive {

    static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    static func webRid(of roomId: String) -> String {
        String(roomId.split(separator: "|", maxSplits: 1).first ?? "")
    }

    static func realRoomId(of roomId: String) -> String {
        let parts = roomId.split(separator: "|", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : ""
    }

    private static func composite(webRid: String, roomId: String) -> String {
        roomId.isEmpty ? webRid : "\(webRid)|\(roomId)"
    }

    // MARK: - 匿名 Cookie (ttwid)

    private static let cookieLock = NSLock()
    private static var cachedCookie = ""

    /// 首页下发的 ttwid/UIFID_TEMP，进程内缓存复用。
    private static func readCachedCookie() -> String {
        cookieLock.withLock { cachedCookie }
    }

    static func cookie() async -> String {
        let cached = readCachedCookie()
        if !cached.isEmpty { return cached }
        _ = try? await LiveHTTP.data(
            url: "https://live.douyin.com/?from_nav=1",
            headers: ["User-Agent": userAgent, "Referer": "https://live.douyin.com"]
        )
        var pairs: [String] = []
        if let url = URL(string: "https://live.douyin.com/"),
           let cookies = HTTPCookieStorage.shared.cookies(for: url) {
            for c in cookies where c.name == "ttwid" || c.name == "UIFID_TEMP" {
                pairs.append("\(c.name)=\(c.value)")
            }
        }
        let value = pairs.joined(separator: "; ")
        if !value.isEmpty {
            cookieLock.withLock { cachedCookie = value }
        }
        return value
    }

    private static func headers() async -> [String: String] {
        var h = ["User-Agent": userAgent, "Referer": "https://live.douyin.com"]
        let c = await cookie()
        if !c.isEmpty { h["Cookie"] = c }
        return h
    }

    /// 匿名访客 id：19 位，7.3e18..<8e18（PureLive 镜像网页端范围），
    /// 进程内固定一个，弹幕 WS 的 user_unique_id 用。
    static let userUniqueId: String = {
        var s = "7\(3 + Int.random(in: 0..<7))"
        for _ in 0..<17 { s += String(Int.random(in: 0..<10)) }
        return s
    }()

    // MARK: - 分类

    /// 首页 HTML 内嵌 categoryData：一级分区 + 子分区平铺，
    /// id 编码为 `partitionId,partitionType`。
    static func categories() async throws -> [LiveCategoryItem] {
        let html = try await LiveHTTP.text(
            url: "https://live.douyin.com/?from_nav=1",
            headers: await headers()
        )
        guard let data = categoryData(html) else { return [] }
        var result: [LiveCategoryItem] = []
        for item in data {
            let partition = liveDict(item["partition"])
            let parentId = "\(liveStr(partition["id_str"])),\(liveStr(partition["type"]))"
            let parentName = liveStr(partition["title"])
            guard !liveStr(partition["id_str"]).isEmpty else { continue }
            result.append(LiveCategoryItem(id: parentId, name: parentName, parentName: ""))
            for sub in liveArray(item["sub_partition"]) {
                let sp = liveDict(sub["partition"])
                guard !liveStr(sp["id_str"]).isEmpty else { continue }
                result.append(LiveCategoryItem(
                    id: "\(liveStr(sp["id_str"])),\(liveStr(sp["type"]))",
                    name: liveStr(sp["title"]),
                    parentName: parentName
                ))
            }
        }
        return result
    }

    /// 截取 `{\"pathname\":\"/\",\"categoryData\":...}` 并还原转义后解析。
    private static func categoryData(_ html: String) -> [[String: Any]]? {
        let marker = "{\\\"pathname\\\":\\\"/\\\",\\\"categoryData\\\":"
        guard let start = html.range(of: marker)?.lowerBound else { return nil }
        var depth = 0
        var end: String.Index?
        var i = start
        while i < html.endIndex {
            let c = html[i]
            if c == "{" { depth += 1 }
            else if c == "}" {
                depth -= 1
                if depth == 0 { end = html.index(after: i); break }
            }
            i = html.index(after: i)
        }
        guard let end else { return nil }
        let raw = String(html[start..<end])
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return nil }
        return liveArray(dict["categoryData"])
    }

    // MARK: - 房间列表

    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let page = max(page, 1)
        guard let category else {
            // 推荐 feed：每次返回一批（约 20 间），翻页再拉一批，
            // 视图层按 id 去重。
            let json = try await LiveHTTP.json(
                url: "https://live.douyin.com/webcast/feed/?aid=6383&app_name=douyin_web" +
                     "&need_map=1&is_draw=1&inner_from_drawer=0" +
                     "&enter_source=web_homepage_hot_web_live_card" +
                     "&source_key=web_homepage_hot_web_live_card",
                headers: await headers()
            )
            if liveInt(json["status_code"]) != 0 {
                throw LivePlatformError("抖音推荐拉取失败（\(liveStr(json["status_code"]))）")
            }
            return (parseFeed(json), true)
        }
        let ids = category.id.split(separator: ",")
        guard ids.count == 2 else { return ([], false) }
        return try await partitionRooms(
            partitionId: String(ids[0]), partitionType: String(ids[1]), page: page)
    }

    private static func partitionRooms(partitionId: String, partitionType: String, page: Int)
        async throws -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let params: [(String, String)] = [
            ("aid", "6383"), ("app_name", "douyin_web"), ("live_id", "1"),
            ("device_platform", "web"), ("language", "zh-CN"),
            ("enter_from", "link_share"), ("cookie_enabled", "true"),
            ("screen_width", "1980"), ("screen_height", "1080"),
            ("browser_language", "zh-CN"), ("browser_platform", "Win32"),
            ("browser_name", "Edge"), ("browser_version", "125.0.0.0"),
            ("browser_online", "true"), ("count", "15"),
            ("offset", String((page - 1) * 15)),
            ("partition", partitionId), ("partition_type", partitionType),
            ("req_from", "2"),
        ]
        let url = DouyinABogus.signedURL(
            base: "https://live.douyin.com/webcast/web/partition/detail/room/v2/",
            params: params, userAgent: userAgent)
        let json = try await LiveHTTP.json(url: url, headers: await headers())
        let list = liveArray(liveDict(json["data"])["data"])
        var result: [LiveRoomItem] = []
        for item in list {
            let room = liveDict(item["room"])
            let owner = liveDict(room["owner"])
            let webRid = liveStr(item["web_rid"])
            guard !webRid.isEmpty else { continue }
            result.append(LiveRoomItem(
                platform: .douyin,
                roomId: composite(webRid: webRid, roomId: liveStr(room["id_str"])),
                title: liveStr(room["title"]),
                anchor: liveStr(owner["nickname"]),
                cover: firstURL(room["cover"]),
                avatar: firstURL(owner["avatar_thumb"]),
                online: onlineCount(room),
                category: liveStr(item["tag_name"])
            ))
        }
        return (result, list.count >= 15)
    }

    /// feed 两种形态：`data.data` 旧版 / `data` 数组信封新版
    /// （信封 data 字段是房间对象），与 PureLive parseRecommendRooms 一致。
    private static func parseFeed(_ json: [String: Any]) -> [LiveRoomItem] {
        var rawRooms: [Any] = []
        if let list = json["data"] as? [Any] {
            rawRooms = list
        } else if let dict = json["data"] as? [String: Any],
                  let list = dict["data"] as? [Any] {
            rawRooms = list
        }
        var result: [LiveRoomItem] = []
        var seen = Set<String>()
        for case let envelope as [String: Any] in rawRooms {
            var room = liveDict(envelope["data"])
            if room["owner"] == nil, room["title"] == nil {
                room = liveDict(envelope["room"])
            }
            if room["owner"] == nil, room["title"] == nil {
                room = envelope
            }
            let owner = liveDict(room["owner"])
            var webRid = liveStr(envelope["web_rid"])
            if webRid.isEmpty { webRid = liveStr(owner["web_rid"]) }
            if webRid.isEmpty { webRid = liveStr(room["web_rid"]) }
            guard !webRid.isEmpty, seen.insert(webRid).inserted else { continue }
            let title = liveStr(room["title"])
            result.append(LiveRoomItem(
                platform: .douyin,
                roomId: composite(webRid: webRid, roomId: liveStr(room["id_str"])),
                title: title.isEmpty ? liveStr(owner["nickname"]) : title,
                anchor: liveStr(owner["nickname"]),
                cover: firstURL(room["cover"]),
                avatar: firstURL(owner["avatar_thumb"]),
                online: onlineCount(room),
                category: feedArea(envelope: envelope, room: room)
            ))
        }
        return result
    }

    private static func feedArea(envelope: [String: Any], room: [String: Any]) -> String {
        let direct = liveStr(room["tag_name"])
        if !direct.isEmpty { return direct }
        let envTag = liveStr(envelope["tag_name"])
        if !envTag.isEmpty { return envTag }
        for tag in liveArray(room["partition_road_map"]) {
            let title = liveStr(liveDict(tag["partition"])["title"])
            if !title.isEmpty { return title }
        }
        return "热门推荐"
    }

    private static func firstURL(_ value: Any?) -> String {
        let list = liveDict(value)["url_list"] as? [Any] ?? []
        for item in list {
            let s = liveStr(item)
            if s.hasPrefix("http") { return s }
        }
        return ""
    }

    /// 在线人数：user_count / stats.user_count_str 等，带「万」后缀解析。
    private static func onlineCount(_ room: [String: Any]) -> Int64 {
        let stats = liveDict(room["stats"])
        for candidate in [room["user_count"], room["user_count_str"],
                          stats["user_count"], stats["user_count_str"],
                          stats["total_user_str"]] {
            let text = liveStr(candidate).replacingOccurrences(of: "+", with: "")
            let value = liveParseHeat(text)
            if value > 0 { return value }
        }
        return 0
    }

    // MARK: - 搜索

    /// 匿名搜索只能匹配分区：partition/search 找到分区后列其房间。
    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return ([], false) }
        let json = try await LiveHTTP.json(
            url: "https://live.douyin.com/webcast/web/partition/search/?keyword=\(LiveHTTP.enc(kw))&aid=6383",
            headers: await headers()
        )
        let partitions = liveArray(liveDict(json["data"])["SearchResult"])
        var result: [LiveRoomItem] = []
        var seen = Set<String>()
        for item in partitions.prefix(3) {
            let partition = liveDict(item["partition"])
            let pid = liveStr(partition["id_str"])
            guard !pid.isEmpty else { continue }
            let rooms = try await partitionRooms(
                partitionId: pid, partitionType: liveStr(partition["type"]),
                page: max(page, 1)).rooms
            for room in rooms where seen.insert(room.id).inserted {
                result.append(room)
            }
        }
        return (result, false)
    }

    // MARK: - 播放

    /// enter 接口现取 stream_url，优先 FLV 最高档（FULL_HD1）。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let room = try await enterRoom(webRid: webRid(of: roomId))
        guard liveInt(room["status"]) == 2 else {
            throw LivePlatformError("抖音房间未开播")
        }
        let streamURL = liveDict(room["stream_url"])
        let flv = liveDict(streamURL["flv_pull_url"])
        let hls = liveDict(streamURL["hls_pull_url_map"])
        let qualityNames = ["FULL_HD1": "蓝光", "HD1": "超清", "SD1": "高清", "SD2": "标清"]
        for key in ["FULL_HD1", "HD1", "SD1", "SD2"] {
            let raw = liveStr(flv[key])
            if let url = URL(string: raw), raw.hasPrefix("http") {
                return LivePlayStream(
                    url: url,
                    headers: ["User-Agent": userAgent,
                              "Referer": "https://live.douyin.com/\(webRid(of: roomId))"],
                    qualityName: qualityNames[key] ?? key
                )
            }
        }
        for key in ["FULL_HD1", "HD1", "SD1", "SD2"] {
            let raw = liveStr(hls[key])
            if let url = URL(string: raw), raw.hasPrefix("http") {
                return LivePlayStream(
                    url: url,
                    headers: ["User-Agent": userAgent,
                              "Referer": "https://live.douyin.com/\(webRid(of: roomId))"],
                    qualityName: qualityNames[key] ?? key
                )
            }
        }
        throw LivePlatformError("抖音未返回播放地址，房间可能未开播")
    }

    /// 弹幕 WS 需要的真实 roomId；复合 id 里没有时从 enter 接口补。
    static func resolveRealRoomId(roomId: String) async throws -> String {
        let known = realRoomId(of: roomId)
        if !known.isEmpty { return known }
        let room = try await enterRoom(webRid: webRid(of: roomId))
        let id = liveStr(room["id_str"])
        guard !id.isEmpty else { throw LivePlatformError("抖音房间未开播") }
        return id
    }

    private static func enterRoom(webRid: String) async throws -> [String: Any] {
        guard !webRid.isEmpty else { throw LivePlatformError("抖音房间号无效") }
        let params: [(String, String)] = [
            ("app_name", "douyin_web"), ("enter_from", "web_live"),
            ("live_id", "1"), ("web_rid", webRid),
            ("is_need_double_stream", "false"),
        ]
        let url = DouyinABogus.signedURL(
            base: "https://live.douyin.com/webcast/room/web/enter/",
            params: params, userAgent: userAgent)
        let json = try await LiveHTTP.json(url: url, headers: await headers())
        let rooms = liveArray(liveDict(json["data"])["data"])
        guard let room = rooms.first else {
            throw LivePlatformError("抖音房间不存在或未开播")
        }
        return room
    }
}
