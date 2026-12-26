import Foundation

/// 抖音直播客户端（推荐 / 分区 / 搜索 / 播放地址）。
/// 弹幕在 DouyinDanmaku.swift（webcast WSS + frontierSign）。
///
/// 实现参考 live-a3r.pages.dev 前端（pure_live 同路）：
/// 推荐 `live.douyin.com/webcast/feed`，分区抓
/// `live.douyin.com/category/{partitionId}` 页面转义 JSON，
/// 取流依次试 web/enter → reflow/info（live.douyin.com 与
/// webcast.amemv.com 两域），PC UA + Referer、无签名。
/// 2026-12-26 本机实测：feed 通且房间自带 stream_url
/// （flv_pull_url 多档），故列表时缓存流地址优先取流
/// （与快手 playUrls 缓存同路）；enter 返回非 JSON、
/// reflow 404（机房出口被风控），手机出口可能通，保留作
/// 缓存过期后的兜底。搜索无匿名接口，在推荐流里过滤，
/// 纯数字按房间号直达。
enum DouyinLive {
    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private static func headers() -> [String: String] {
        ["User-Agent": userAgent,
         "Referer": "https://live.douyin.com/",
         "Origin": "https://live.douyin.com",
         "Accept": "application/json, text/plain, */*"]
    }

    private static func mediaHeaders() -> [String: String] {
        ["User-Agent": userAgent, "Referer": "https://live.douyin.com/"]
    }

    // MARK: - 分类

    /// 二级为大分区、三级为子分区（id 即 partitionId）。
    /// 抖音无匿名分类接口，partitionId 取参考实现内置表。
    static func categories() async throws -> [LiveCategoryItem] {
        let table: [(parent: String, items: [(String, String)])] = [
            ("娱乐", [("101", "聊天"), ("102", "音乐"), ("105", "舞蹈"),
                      ("106", "文化"), ("107", "生活"), ("108", "运动")]),
            ("游戏", [("103", "游戏"), ("1", "射击游戏"), ("2", "竞技游戏"),
                      ("1010045", "王者荣耀"), ("1010032", "和平精英"),
                      ("1010014", "英雄联盟"), ("1010017", "无畏契约"),
                      ("1011032", "三角洲行动"), ("1010039", "原神"),
                      ("1010055", "金铲铲"), ("1010016", "永劫无间"),
                      ("1010003", "CSGO"), ("1010037", "穿越火线"),
                      ("1010042", "火影忍者手游"), ("1010146", "QQ飞车")]),
            ("其他", [("104", "二次元")]),
        ]
        return table.flatMap { group in
            group.items.map {
                LiveCategoryItem(id: $0.0, name: $0.1, parentName: group.parent)
            }
        }
    }

    // MARK: - 房间列表

    /// category 为 nil 取推荐 feed（max_time 游标翻页），
    /// 否则抓分区页 HTML 解析房间（单页）。
    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        if let category {
            guard page <= 1 else { return ([], false) }
            return (try await categoryRooms(partitionId: category.id), false)
        }
        return try await feed(page: max(1, page))
    }

    /// feed 翻页游标（extra.max_time），按推荐流一份。
    private static var feedMaxTime: String = ""

    /// feed 单页实测只给 6 间且翻页重复多（count 调大无效），
    /// 一次逻辑页连翻最多 6 个原始页合并去重，凑够约 24 间
    /// 再返回，不然频道列表显得没几间。
    private static func feed(page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        if page <= 1 { feedMaxTime = "" }
        var collected: [LiveRoomItem] = []
        var seen = Set<String>()
        var hasMore = false
        var staleRounds = 0
        for round in 0..<6 {
            let batch: (rooms: [LiveRoomItem], hasMore: Bool)
            do {
                batch = try await feedOnce(first: round == 0 && page <= 1)
            } catch {
                if collected.isEmpty { throw error }
                break
            }
            hasMore = batch.hasMore
            let fresh = batch.rooms.filter { seen.insert($0.roomId).inserted }
            collected += fresh
            staleRounds = fresh.isEmpty ? staleRounds + 1 : 0
            if collected.count >= 24 || !hasMore || staleRounds >= 2 { break }
        }
        return (collected, hasMore)
    }

    private static func feedOnce(first: Bool) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        var qs = "count=20"
        if !first, !feedMaxTime.isEmpty {
            qs += "&max_time=\(LiveHTTP.enc(feedMaxTime))"
        }
        let urls = [
            "https://live.douyin.com/webcast/feed/?aid=6383&app_name=douyin_web&live_id=1&device_platform=web&\(qs)",
            "https://live.douyin.com/webcast/feed/?aid=6383&\(qs)",
            "https://webcast.amemv.com/webcast/feed/?aid=1128&device_platform=android&\(qs)",
        ]
        var lastError: Error?
        for url in urls {
            do {
                let json = try await LiveHTTP.json(url: url, headers: headers())
                let rooms = liveArray(json["data"]).compactMap { item -> LiveRoomItem? in
                    let room = liveDict(item["data"]).isEmpty ? item : liveDict(item["data"])
                    return parseRoom(room)
                }
                let extra = liveDict(json["extra"])
                let maxTime = liveStr(extra["max_time"])
                if !maxTime.isEmpty, maxTime != "0" { feedMaxTime = maxTime }
                let hasMore = (extra["has_more"] as? Bool) ?? false
                if !rooms.isEmpty { return (rooms, hasMore) }
                lastError = LivePlatformError("抖音推荐流为空，可能被风控，稍后再试")
            } catch {
                lastError = error
            }
        }
        throw lastError ?? LivePlatformError("抖音接口无响应，可能被拦截或需代理")
    }

    private static func parseRoom(_ room: [String: Any]) -> LiveRoomItem? {
        let status = liveInt(room["status"])
        if status != 0, status != 2 { return nil }
        let roomId = liveStr(room["id_str"]).isEmpty
            ? liveStr(room["id"]) : liveStr(room["id_str"])
        guard !roomId.isEmpty, roomId != "0" else { return nil }
        let owner = liveDict(room["owner"])
        let stats = liveDict(room["stats"]).isEmpty
            ? liveDict(room["room_view_stats"]) : liveDict(room["stats"])
        // 列表自带 stream_url，缓存供取流优先用（地址有时效，
        // 过期后走 enter/reflow 兜底）。
        cacheStream(roomId: roomId, streamURL: liveDict(room["stream_url"]))
        let webRid = liveStr(owner["web_rid"]).isEmpty
            ? liveStr(owner["display_id"]) : liveStr(owner["web_rid"])
        if !webRid.isEmpty { webRids[roomId] = webRid }
        return LiveRoomItem(
            platform: .douyin,
            roomId: roomId,
            title: stripTags(liveStr(room["title"])),
            anchor: liveStr(owner["nickname"]),
            cover: pickCover(room["cover"]).isEmpty
                ? pickCover(owner["avatar_thumb"]) : pickCover(room["cover"]),
            avatar: pickCover(owner["avatar_thumb"]),
            online: heat(stats),
            category: liveStr(liveDict(room["category"])["category_name"])
        )
    }

    private static func heat(_ stats: [String: Any]) -> Int64 {
        for key in ["user_count_str", "total_user_str"] {
            let v = liveParseHeat(liveStr(stats[key]))
            if v > 0 { return v }
        }
        return liveInt(stats["total_user"])
    }

    private static func pickCover(_ v: Any?) -> String {
        if let s = v as? String { return fixURL(s) }
        let dict = liveDict(v)
        if let list = dict["url_list"] as? [Any], let first = list.first {
            return fixURL(liveStr(first))
        }
        return fixURL(liveStr(dict["uri"]))
    }

    private static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "",
                               options: .regularExpression)
    }

    private static func fixURL(_ s: String) -> String {
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("http://") { return "https://" + String(s.dropFirst(7)) }
        return s
    }

    // MARK: - 分区页解析

    /// 分区页是服务端渲染的转义 JSON，按参考实现正则抠
    /// id_str/title/封面/主播/热度，并顺带缓存 FULL_HD1 流。
    private static func categoryRooms(partitionId: String) async throws -> [LiveRoomItem] {
        let html = try await LiveHTTP.text(
            url: "https://live.douyin.com/category/\(LiveHTTP.enc(partitionId))",
            headers: ["User-Agent": userAgent,
                      "Accept": "text/html,application/xhtml+xml",
                      "Referer": "https://live.douyin.com/"])
        var rooms: [LiveRoomItem] = []
        var seen = Set<String>()
        let pattern = #"\\"id_str\\":\\"(\d{19})\\",\\"title\\":\\"([^\\]*)\\""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = html as NSString
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let roomId = ns.substring(with: match.range(at: 1))
            guard seen.insert(roomId).inserted else { continue }
            let title = unescape(ns.substring(with: match.range(at: 2)))
            let blockStart = match.range.location
            let block = ns.substring(with: NSRange(
                location: blockStart,
                length: min(3500, ns.length - blockStart)))
            let cover = unescape(firstCapture(#"\\"url_list\\":\[\\"(.*?)\\""#, in: block))
            let anchor = unescape(firstCapture(#"\\"nickname\\":\\"([^\\]*)\\""#, in: block))
            let views = firstCapture(#"\\"user_count_str\\":\\"([^"\\]+)\\""#, in: block)
            let flv = unescape(firstCapture(
                #"\\"(?:FULL_HD1|ORIGION|HD1)\\":\\"(https?:.*?)\\""#, in: block))
            if !flv.isEmpty {
                streamCache[roomId] = (url: fixURL(flv),
                                       tiers: [("FULL_HD1", fixURL(flv))],
                                       at: Date())
            }
            rooms.append(LiveRoomItem(
                platform: .douyin, roomId: roomId,
                title: title.isEmpty ? "(抖音直播)" : title,
                anchor: anchor, cover: fixURL(cover),
                online: liveParseHeat(views), category: ""))
        }
        if rooms.isEmpty {
            throw LivePlatformError("该分区暂无直播或解析失败，可能被拦截")
        }
        return rooms
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges > 1 else { return "" }
        return (text as NSString).substring(with: match.range(at: 1))
    }

    private static func unescape(_ s: String) -> String {
        var r = s
        r = r.replacingOccurrences(of: "\\u0026", with: "&")
        r = r.replacingOccurrences(of: "\\u003c", with: "<")
        r = r.replacingOccurrences(of: "\\u003e", with: ">")
        r = r.replacingOccurrences(of: "\\u002F", with: "/")
        r = r.replacingOccurrences(of: "\\/", with: "/")
        r = r.replacingOccurrences(of: "\\\"", with: "\"")
        r = r.replacingOccurrences(of: "\\\\", with: "\\")
        return r
    }

    // MARK: - 搜索

    /// 无匿名搜索接口：推荐流内按标题/主播过滤；
    /// 纯数字（房间号/web_rid）直达。
    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return ([], false) }
        let (all, _) = try await feed(page: 1)
        let lower = kw.lowercased()
        let hit = all.filter {
            $0.title.lowercased().contains(lower)
                || $0.anchor.lowercased().contains(lower)
                || $0.roomId.contains(kw)
                || (webRids[$0.roomId] ?? "").lowercased().contains(lower)
        }
        if !hit.isEmpty { return (hit, false) }
        if kw.count >= 6, kw.allSatisfy(\.isNumber) {
            return ([LiveRoomItem(platform: .douyin, roomId: kw,
                                  title: "房间 \(kw)", anchor: "",
                                  cover: "", online: 0, category: "")], false)
        }
        return ([], false)
    }

    // MARK: - 播放地址

    /// 列表缓存的流地址（30 分钟内优先，与快手同路）。
    /// tiers 为全部档位（档键 -> 地址），供面板手动切换。
    private static var streamCache: [String: (url: String, tiers: [(key: String, url: String)], at: Date)] = [:]

    /// 本次运行内手动选的档键（FULL_HD1/HD1/SD1…）；nil = 默认 HD1 优先。
    private static var sessionTierKey: String?

    static func setSessionQuality(tierKey: String) {
        sessionTierKey = tierKey.isEmpty ? nil : tierKey
    }

    private static func tierName(_ key: String) -> String {
        switch key {
        case "ORIGION", "ORIGIN": return "原画"
        case "FULL_HD1": return "蓝光"
        case "HD1", "HD": return "超清"
        case "SD2": return "高清"
        case "SD1", "SD": return "流畅"
        default: return key
        }
    }

    /// stream_url 全部档位：FLV 优先、同档不重复 HLS。
    private static func tiers(
        from su: [String: Any]
    ) -> [(key: String, url: String)] {
        let order = ["ORIGION", "ORIGIN", "FULL_HD1", "HD1", "HD", "SD2", "SD1", "SD"]
        var result: [(key: String, url: String)] = []
        var seen = Set<String>()
        for mapKey in ["flv_pull_url", "hls_pull_url_map"] {
            let map = liveDict(su[mapKey])
            for key in order + map.keys.sorted() {
                let url = liveStr(map[key])
                guard !url.isEmpty, seen.insert(key).inserted else { continue }
                result.append((key, fixURL(url)))
            }
        }
        if result.isEmpty {
            let hls = liveStr(su["hls_pull_url"])
            if !hls.isEmpty { result.append(("HD1", fixURL(hls))) }
        }
        return result
    }

    /// 选档：手动档 > HD1 > FULL_HD1 > SD2 > SD1 > 原画；
    /// 全部档位发给面板。
    private static func pickTier(
        roomId: String, tiers: [(key: String, url: String)]
    ) async -> (key: String, url: String)? {
        guard !tiers.isEmpty else { return nil }
        let preference = ["HD1", "FULL_HD1", "SD2", "SD1", "ORIGION", "ORIGIN"]
        let picked = sessionTierKey.flatMap { key in
            tiers.first { $0.key == key }
        } ?? preference.lazy.compactMap { key in
            tiers.first { $0.key == key }
        }.first ?? tiers[0]
        let options = tiers.map {
            LiveQualityOption(id: "q:\($0.key)", name: tierName($0.key),
                              detail: $0.key, group: "画质")
        }
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: "douyin|\(roomId)", options: options,
                selectedIds: ["q:\(picked.key)"])
        }
        return picked
    }
    /// roomId -> web_rid（enter 接口用）。
    private static var webRids: [String: String] = [:]

    private static func cacheStream(roomId: String, streamURL: [String: Any]) {
        let all = tiers(from: streamURL)
        guard let url = extractStreamURL(streamURL) else { return }
        streamCache[roomId] = (url: url, tiers: all, at: Date())
    }

    /// flv_pull_url 多档优先 HD1（720P 级，默认不拉原画），
    /// 其次 FULL_HD1/HD/SD；无 FLV 用 HLS。
    private static func extractStreamURL(_ su: [String: Any]) -> String? {
        let order = ["HD1", "FULL_HD1", "SD2", "SD1", "ORIGION", "ORIGIN"]
        for key in ["flv_pull_url", "hls_pull_url_map"] {
            let map = liveDict(su[key])
            for tier in order {
                let url = liveStr(map[tier])
                if !url.isEmpty { return fixURL(url) }
            }
            if let any = map.values.compactMap({ liveStr($0) })
                .first(where: { !$0.isEmpty }) {
                return fixURL(any)
            }
        }
        let hls = liveStr(su["hls_pull_url"])
        return hls.isEmpty ? nil : fixURL(hls)
    }

    static func playStream(roomId: String) async throws -> LivePlayStream {
        let rid = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else { throw LivePlatformError("抖音房间号无效") }
        if let cached = streamCache[rid],
           Date().timeIntervalSince(cached.at) < 1800,
           let picked = await pickTier(roomId: rid, tiers: cached.tiers),
           let url = URL(string: picked.url) {
            return LivePlayStream(url: url, headers: mediaHeaders(),
                                  qualityName: tierName(picked.key))
        }
        // 缓存过期/没有：web/enter → reflow/info 两域依次试。
        let webRid = webRids[rid] ?? rid
        let tries = [
            "https://live.douyin.com/webcast/room/web/enter/?aid=6383&app_name=douyin_web&live_id=1&device_platform=web&language=zh-CN&enter_from=web_live&cookie_enabled=true&screen_width=1920&screen_height=1080&browser_language=zh-CN&browser_platform=Win32&browser_name=Chrome&browser_version=122.0.0.0&web_rid=\(LiveHTTP.enc(webRid))",
            "https://live.douyin.com/webcast/room/reflow/info/?type_id=0&live_id=1&room_id=\(LiveHTTP.enc(rid))&app_id=1128",
            "https://webcast.amemv.com/webcast/room/reflow/info/?type_id=0&live_id=1&room_id=\(LiveHTTP.enc(rid))&app_id=1128",
        ]
        var lastError: Error?
        for url in tries {
            do {
                let json = try await LiveHTTP.json(url: url, headers: headers())
                let data = liveDict(json["data"])
                var room = liveDict(data["room"])
                if room.isEmpty {
                    let inner = liveDict(data["data"])
                    room = liveDict(inner["room"])
                    if room.isEmpty, let first = liveArray(inner["data"]).first {
                        room = liveDict(first["room"])
                    }
                }
                if liveInt(room["status"]) == 4 {
                    throw LivePlatformError("抖音房间未开播")
                }
                let su = liveDict(room["stream_url"])
                if let stream = extractStreamURL(su),
                   let picked = await pickTier(roomId: rid, tiers: tiers(from: su)),
                   let u = URL(string: picked.url) {
                    streamCache[rid] = (url: stream, tiers: tiers(from: su),
                                        at: Date())
                    return LivePlayStream(url: u, headers: mediaHeaders(),
                                          qualityName: tierName(picked.key))
                }
                lastError = LivePlatformError("抖音未返回播放地址")
            } catch let error as LivePlatformError
                where error.message.contains("未开播") {
                throw error
            } catch {
                lastError = error
            }
        }
        // 缓存虽过期也比报错强，最后兜底用一次。
        if let cached = streamCache[rid],
           let picked = await pickTier(roomId: rid, tiers: cached.tiers),
           let url = URL(string: picked.url) {
            return LivePlayStream(url: url, headers: mediaHeaders(),
                                  qualityName: tierName(picked.key))
        }
        throw lastError ?? LivePlatformError("抖音取流失败，可能被拦截或需代理")
    }
}
