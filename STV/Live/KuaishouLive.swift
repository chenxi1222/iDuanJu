import Foundation

/// 快手直播客户端。
///
/// 接口移植自 PureLive (liuchuancong/pure_live) 的
/// `kuaishou_site.dart`，匿名可用（无需登录 Cookie）：
/// 推荐 `live_api/home/list`、分类 `live_api/category/data`、
/// 分类房间 `live_api/gameboard|non-gameboard/list`、
/// 搜索主播 `live_api/search/author`。
///
/// 取流优先用列表接口自带的 `playUrls`（签名 FLV，实测匿名可播、
/// 签名有效期约十几小时，缓存 30 分钟）：2026-12-24 实测房间页
/// `window.__INITIAL_STATE__` 与 `live_api/liveroom/livedetail`
/// 对匿名请求返回风控占位（`errorType`「请求过快」/ `result=2`，
/// `liveStream` 与 `author` 为空、`isLiving=false`），此前代码把
/// 占位当未开播，导致所有房间都报「房间未开播」。列表没有地址时
/// （搜索进入）才走 livedetail / 房间页，并把风控占位与真未开播
/// 分开报错。注意列表项的 `living` 字段在播房间也是 `false`，
/// 不能拿它判定开播。
///
/// 房间标识用复合 id `authorId|liveStreamId`：authorId 拼房间页取流，
/// liveStreamId 给弹幕增量 feed 用；搜索结果没有 liveStreamId 时
/// 只有 authorId，弹幕启动时再从房间页补。
enum KuaishouLive {

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/107.0.0.0 Safari/537.36"

    private static func headers() -> [String: String] {
        ["User-Agent": userAgent, "Referer": "https://live.kuaishou.com/"]
    }

    static func authorId(of roomId: String) -> String {
        String(roomId.split(separator: "|", maxSplits: 1).first ?? "")
    }

    static func liveStreamId(of roomId: String) -> String {
        let parts = roomId.split(separator: "|", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : ""
    }

    private static func composite(authorId: String, liveStreamId: String) -> String {
        liveStreamId.isEmpty ? authorId : "\(authorId)|\(liveStreamId)"
    }

    // MARK: - 列表 playUrls 缓存

    /// 列表接口（推荐/分类）每项自带签名 `playUrls`，解析房间时
    /// 按复合 id 与 authorId 各存一份，点开时直接取流，不再依赖
    /// 易被风控的房间页。签名实测约十几小时有效，只缓存 30 分钟，
    /// 过期后回落到 livedetail / 房间页现取。
    private static let cacheLock = NSLock()
    private static var playURLCache: [String: (raw: Any, at: Date)] = [:]

    private static func cachePlayURLs(roomId: String, authorId: String, raw: Any?) {
        guard let raw, bestRepresentation(raw) != nil else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if playURLCache.count > 300 { playURLCache.removeAll() }
        let entry = (raw: raw, at: Date())
        playURLCache[roomId] = entry
        playURLCache[authorId] = entry
    }

    private static func cachedPlayURLs(roomId: String) -> Any? {
        // 复合 id 精确到场次；只有 authorId（搜索进入）时才用
        // authorId 键，避免主播重开一场后拿到旧场次地址。
        let key = liveStreamId(of: roomId).isEmpty ? authorId(of: roomId) : roomId
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = playURLCache[key],
              Date().timeIntervalSince(entry.at) < 1800 else { return nil }
        return entry.raw
    }

    // MARK: - 分类

    /// PureLive 的八个二级分类固定写死，三级分类逐个拉取，
    /// parentName/parentId 记二级。单个二级拉取失败不影响其余；
    /// 同一三级可同时挂在热门与所属二级下，不跨组去重。
    /// 接口没有二级聚合房间，二级选中时落到其第一个三级。
    static func categories() async throws -> [LiveCategoryItem] {
        let parents: [(id: String, name: String)] = [
            ("1", "热门"), ("2", "网游"), ("3", "单机"), ("4", "手游"),
            ("5", "棋牌"), ("6", "娱乐"), ("7", "综合"), ("8", "文化"),
        ]
        var result: [LiveCategoryItem] = []
        var seen = Set<String>()
        for parent in parents {
            guard let json = try? await LiveHTTP.json(
                url: "https://live.kuaishou.com/live_api/category/data?type=\(parent.id)&page=1&size=30",
                headers: headers()
            ) else { continue }
            for item in liveArray(liveDict(json["data"])["list"]) {
                let id = liveStr(item["id"])
                guard !id.isEmpty,
                      seen.insert("\(parent.id)|\(id)").inserted else { continue }
                result.append(LiveCategoryItem(
                    id: id,
                    name: liveStr(item["name"]),
                    parentName: parent.name,
                    parentId: parent.id
                ))
            }
        }
        return result
    }

    // MARK: - 房间列表

    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let page = max(page, 1)
        guard let category else {
            // 推荐：home/list 一次返回全部板块，展平去重，无分页。
            let json = try await LiveHTTP.json(
                url: "https://live.kuaishou.com/live_api/home/list",
                headers: headers()
            )
            var result: [LiveRoomItem] = []
            var seen = Set<String>()
            for group in liveArray(liveDict(json["data"])["list"]) {
                for sub in liveArray(group["gameLiveInfo"]) {
                    for item in liveArray(sub["liveInfo"]) {
                        if let room = parseRoom(item), seen.insert(room.id).inserted {
                            result.append(room)
                        }
                    }
                }
            }
            return (result, false)
        }
        // 分类房间：短 id 走 gameboard，长 id 走 non-gameboard（PureLive 经验）。
        let api = category.id.count < 7
            ? "https://live.kuaishou.com/live_api/gameboard/list"
            : "https://live.kuaishou.com/live_api/non-gameboard/list"
        let json = try await LiveHTTP.json(
            url: "\(api)?filterType=0&pageSize=20&gameId=\(LiveHTTP.enc(category.id))&page=\(page)",
            headers: headers()
        )
        let list = liveArray(liveDict(json["data"])["list"])
        return (list.compactMap(parseRoom), list.count >= 20)
    }

    private static func parseRoom(_ item: [String: Any]) -> LiveRoomItem? {
        let author = liveDict(item["author"])
        let authorId = liveStr(author["id"])
        guard !authorId.isEmpty else { return nil }
        let poster = liveStr(item["poster"])
        let roomId = composite(authorId: authorId, liveStreamId: liveStr(item["id"]))
        cachePlayURLs(roomId: roomId, authorId: authorId, raw: item["playUrls"])
        return LiveRoomItem(
            platform: .kuaishou,
            roomId: roomId,
            title: {
                let caption = liveStr(item["caption"])
                if !caption.isEmpty { return caption }
                return liveStr(author["description"]).replacingOccurrences(of: "\n", with: " ")
            }(),
            anchor: liveStr(author["name"]),
            cover: coverURL(poster),
            avatar: liveStr(author["avatar"]),
            online: liveParseHeat(liveStr(item["watchingCount"])),
            category: liveStr(liveDict(item["gameInfo"])["name"])
        )
    }

    /// poster 有时不带扩展名，PureLive 的做法是补 `.jpg`。
    private static func coverURL(_ poster: String) -> String {
        guard !poster.isEmpty else { return "" }
        let ext = poster.split(separator: "?").first?
            .split(separator: ".").last.map(String.init)?.lowercased() ?? ""
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "avif"]
        return imageExts.contains(ext) ? poster : poster + ".jpg"
    }

    // MARK: - 搜索

    /// 网页搜索不列房间（PureLive 注释），用主播搜索，只保留正在直播的。
    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return ([], false) }
        var h = headers()
        h["Referer"] = "https://live.kuaishou.com/search?keyword=\(LiveHTTP.enc(kw))"
        let json = try await LiveHTTP.json(
            url: "https://live.kuaishou.com/live_api/search/author?keyword=\(LiveHTTP.enc(kw))&page=\(max(page, 1))&lssid=",
            headers: h
        )
        var result: [LiveRoomItem] = []
        for author in liveArray(liveDict(json["data"])["list"]) {
            let id = liveStr(author["id"])
            guard !id.isEmpty else { continue }
            let living = (author["living"] as? Bool) ?? (liveInt(author["living"]) == 1)
            let banned = (liveDict(author["bannedStatus"])["banned"] as? Bool) ?? false
            guard living, !banned else { continue }
            let name = liveStr(author["name"])
            result.append(LiveRoomItem(
                platform: .kuaishou,
                roomId: id,
                title: name,
                anchor: name,
                cover: liveStr(author["avatar"]),
                avatar: liveStr(author["avatar"]),
                online: 0,
                category: ""
            ))
        }
        return (result, false)
    }

    // MARK: - 播放

    /// 本次运行内手动选的画质档名；nil = 最高档。
    private static var sessionQualityName: String?

    static func setSessionQuality(name: String) {
        sessionQualityName = name.isEmpty ? nil : name
    }

    /// 取签名 FLV（默认最高档，蓝光约 8M 不封顶；面板可手动
    /// 切换全部档位）：先用列表缓存的 `playUrls`，没有再走
    /// livedetail / 房间页现取。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let authorId = authorId(of: roomId)
        guard !authorId.isEmpty else { throw LivePlatformError("快手房间号无效") }
        if let raw = cachedPlayURLs(roomId: roomId),
           let stream = await pickStream(raw: raw, roomId: roomId, authorId: authorId) {
            return stream
        }
        do {
            return try await liveDetailStream(roomId: roomId, authorId: authorId)
        } catch let error as LivePlatformError where error.message.contains("未开播") {
            throw error
        } catch {
            // 风控/网络失败不下结论，继续走房间页。
        }
        let room = try await loadRoom(authorId: authorId)
        let liveStream = liveDict(room["liveStream"])
        let living = (room["isLiving"] as? Bool) ?? (liveInt(room["isLiving"]) == 1)
        guard living else { throw LivePlatformError("快手房间未开播") }
        guard let stream = await pickStream(
            raw: liveStream["playUrls"], roomId: roomId, authorId: authorId) else {
            throw LivePlatformError("快手未返回播放地址，房间可能未开播")
        }
        return stream
    }

    /// 全部档位发给面板，选手动档（不存在回落最高档）。
    private static func pickStream(
        raw: Any?, roomId: String, authorId: String
    ) async -> LivePlayStream? {
        let reps = representations(raw)
        guard let best = reps.first else { return nil }
        let picked = sessionQualityName.flatMap { name in
            reps.first { $0.name == name }
        } ?? best
        let options = reps.map {
            LiveQualityOption(
                id: "q:\($0.name)", name: $0.name,
                detail: $0.level > 0
                    ? String(format: "%.1f Mbps", Double($0.level) / 1_000_000)
                    : "",
                group: "画质")
        }
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: "kuaishou|\(roomId)", options: options,
                selectedIds: ["q:\(picked.name)"])
        }
        return makeStream(best: (picked.url, picked.name), authorId: authorId)
    }

    private static func makeStream(
        best: (url: String, name: String), authorId: String
    ) -> LivePlayStream? {
        guard let url = URL(string: best.url) else { return nil }
        return LivePlayStream(
            url: url,
            headers: ["User-Agent": userAgent,
                      "Referer": "https://live.kuaishou.com/u/\(authorId)"],
            qualityName: best.name
        )
    }

    /// 网页端房间详情接口。风控时返回 `result=2` 且 `playUrls`
    /// 为空壳（h264/hevc 均为空对象），此时抛错让调用方回落到
    /// 房间页；只有 `result=1` 且主播信息完整、未在播才算真未开播，
    /// 其余情况不下未开播结论。
    private static func liveDetailStream(roomId: String, authorId: String) async throws -> LivePlayStream {
        var h = headers()
        h["Referer"] = "https://live.kuaishou.com/u/\(authorId)"
        let json = try await LiveHTTP.json(
            url: "https://live.kuaishou.com/live_api/liveroom/livedetail?principalId=\(LiveHTTP.enc(authorId))",
            headers: h
        )
        let data = liveDict(json["data"])
        let liveStream = liveDict(data["liveStream"])
        if let stream = await pickStream(
            raw: liveStream["playUrls"], roomId: roomId, authorId: authorId) {
            return stream
        }
        let author = liveDict(data["author"])
        let living = (author["living"] as? Bool) ?? (liveInt(author["living"]) == 1)
        if liveInt(data["result"]) == 1, !author.isEmpty, !living {
            throw LivePlatformError("快手房间未开播")
        }
        throw LivePlatformError("快手接口被风控（请求过快），稍后再试")
    }

    /// 弹幕 feed 需要的 liveStreamId；复合 id 里没有时从房间页补。
    static func resolveLiveStreamId(roomId: String) async throws -> String {
        let known = liveStreamId(of: roomId)
        if !known.isEmpty { return known }
        let authorId = authorId(of: roomId)
        guard !authorId.isEmpty else { throw LivePlatformError("快手房间号无效") }
        let room = try await loadRoom(authorId: authorId)
        let id = liveStr(liveDict(room["liveStream"])["id"])
        guard !id.isEmpty else { throw LivePlatformError("快手房间未开播") }
        return id
    }

    /// 拉房间页并解析 `__INITIAL_STATE__`，返回 playList[0]。
    /// 首次匿名访问可能只下发 did Cookie 不给数据，失败重试一次
    /// （URLSession.shared 会带上刚存的 Cookie）。
    private static func loadRoom(authorId: String) async throws -> [String: Any] {
        var lastError: Error?
        for _ in 0..<2 {
            do {
                let html = try await LiveHTTP.text(
                    url: "https://live.kuaishou.com/u/\(LiveHTTP.enc(authorId))",
                    headers: headers()
                )
                guard let state = initialState(html) else {
                    throw LivePlatformError("快手房间页解析失败，可能被风控，稍后再试")
                }
                let playList = (liveDict(state["liveroom"])["playList"] as? [Any]) ?? []
                guard let first = playList.first as? [String: Any] else {
                    throw LivePlatformError("快手房间不存在或未开播")
                }
                // 风控占位：playList[0] 存在但 liveStream/author 均为空、
                // isLiving=false、errorType「请求过快」。不能当未开播，
                // 抛错走重试（带上刚下发的 did Cookie 再试一次）。
                if liveDict(first["liveStream"]).isEmpty,
                   liveDict(first["author"]).isEmpty {
                    throw LivePlatformError("快手接口被风控（请求过快），稍后再试")
                }
                return first
            } catch {
                lastError = error
            }
        }
        throw lastError ?? LivePlatformError("快手房间加载失败")
    }

    /// 截取 `window.__INITIAL_STATE__={...}` 的 JSON 对象：
    /// 按括号配平扫描（跳过字符串内括号），比 PureLive 的
    /// `(.*?);` 正则稳，JSON 里出现 `;` 也不会截断。
    private static func initialState(_ html: String) -> [String: Any]? {
        guard let marker = html.range(of: "window.__INITIAL_STATE__=") else { return nil }
        let rest = html[marker.upperBound...]
        guard let start = rest.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var end: String.Index?
        var i = start
        while i < rest.endIndex {
            let c = rest[i]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 { end = rest.index(after: i); break }
            }
            i = rest.index(after: i)
        }
        guard let end else { return nil }
        let jsonText = String(rest[start..<end])
            .replacingOccurrences(of: "undefined", with: "null")
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    /// playUrls 两种形态：房间页 `{h264:{adaptationSet:{representation:[...]}}, hevc:...}`，
    /// 列表接口 `[{adaptationSet:{representation:[...]}}]`。
    /// 只取 h264（MPV/AVPlayer 都稳）；全部档位按 level 降序、
    /// 同名取最高 level，供面板手动切换。
    private static func representations(
        _ raw: Any?
    ) -> [(url: String, name: String, level: Int64)] {
        var descriptors: [[String: Any]] = []
        if let list = raw as? [Any] {
            descriptors = list.compactMap { $0 as? [String: Any] }
        } else if let dict = raw as? [String: Any] {
            descriptors = [dict]
        }
        var all: [(url: String, name: String, level: Int64)] = []
        for descriptor in descriptors {
            var sets: [[String: Any]] = []
            for codec in ["h264", "avc"] {
                if let set = descriptor[codec] as? [String: Any] { sets.append(set); break }
            }
            if sets.isEmpty { sets.append(descriptor) }
            for set in sets {
                let adaptation = liveDict(set["adaptationSet"])
                let reps = (adaptation["representation"] as? [Any])
                    ?? (set["representation"] as? [Any]) ?? []
                for case let rep as [String: Any] in reps {
                    let url = liveStr(rep["url"]).trimmingCharacters(in: .whitespaces)
                    guard url.hasPrefix("http://") || url.hasPrefix("https://") else { continue }
                    let level = liveInt(rep["level"]) != 0
                        ? liveInt(rep["level"]) : liveInt(rep["bitrate"])
                    let name = liveStr(rep["name"])
                    all.append((url, name.isEmpty ? "最高画质" : name, level))
                }
            }
        }
        var seen = Set<String>()
        return all.sorted { $0.level > $1.level }
            .filter { seen.insert($0.name).inserted }
    }

    private static func bestRepresentation(_ raw: Any?) -> (url: String, name: String)? {
        representations(raw).first.map { ($0.url, $0.name) }
    }
}
