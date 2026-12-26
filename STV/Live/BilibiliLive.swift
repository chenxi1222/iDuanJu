import Foundation

/// 哔哩哔哩直播客户端（分类 / 房间列表 / 搜索 / 播放地址）。
///
/// 接口与 Simple Live / PureLive 的 bilibili 实现同源，
/// 2026-12-24 实测匿名可用（无需登录、无需 Cookie）：
/// 分类 `room/v1/Area/getList`、房间 `room/v3/area/getRoomList`
/// （二级 parent_area_id 可直接拉「全部」）、搜索
/// `x/web-interface/search/type?search_type=live_room`、
/// 取流 `xlive/web-room/v2/index/getRoomPlayInfo`。
/// 取流三组参数轮询、避 mcdn 优先 HLS、旧 playUrl 兜底
/// （2026-12-26 参考 live-a3r 改）；多线路轮换，失败自动/手动换线，
/// 与斗鱼/虎牙同一套机制。
enum BilibiliLive {
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private static func headers(roomId: String = "") -> [String: String] {
        ["User-Agent": userAgent,
         "Referer": roomId.isEmpty ? "https://live.bilibili.com/"
                                   : "https://live.bilibili.com/\(roomId)"]
    }

    // MARK: - 分类

    /// 三级分类：二级为 Area/getList 的父分区（网游/手游/娱乐…），
    /// 三级 id 编码为「parentId_childId」；二级本身可拉「全部」房间。
    static func categories() async throws -> [LiveCategoryItem] {
        let resp = try await LiveHTTP.json(
            url: "https://api.live.bilibili.com/room/v1/Area/getList",
            headers: headers())
        guard liveInt(resp["code"]) == 0 else {
            throw LivePlatformError("哔哩哔哩分类拉取失败（\(liveStr(resp["message"]))）")
        }
        var result: [LiveCategoryItem] = []
        var seen = Set<String>()
        for parent in liveArray(resp["data"]) {
            let parentId = liveStr(parent["id"])
            let parentName = liveStr(parent["name"])
            guard !parentId.isEmpty, !parentName.isEmpty else { continue }
            for child in liveArray(parent["list"]) {
                let childId = liveStr(child["id"])
                let name = liveStr(child["name"])
                guard !childId.isEmpty, !name.isEmpty,
                      seen.insert("\(parentId)|\(childId)").inserted else { continue }
                result.append(LiveCategoryItem(
                    id: "\(parentId)_\(childId)", name: name,
                    parentName: parentName, parentId: parentId))
            }
        }
        return result
    }

    // MARK: - 房间列表（推荐 / 分类）

    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let p = max(1, page)
        var parentAreaId = "0"
        var areaId = "0"
        if let category {
            let parts = category.id.split(separator: "_", maxSplits: 1)
            if parts.count == 2 {
                parentAreaId = String(parts[0])
                areaId = String(parts[1])
            } else {
                // 二级「全部」：id 即 parentId。
                parentAreaId = category.id
            }
        }
        let url = "https://api.live.bilibili.com/room/v3/area/getRoomList"
            + "?platform=web&parent_area_id=\(parentAreaId)&area_id=\(areaId)"
            + "&sort_type=online&page=\(p)&page_size=30"
        let resp = try await LiveHTTP.json(url: url, headers: headers())
        guard liveInt(resp["code"]) == 0 else {
            throw LivePlatformError("哔哩哔哩直播间拉取失败（\(liveStr(resp["message"]))）")
        }
        let data = liveDict(resp["data"])
        let list = liveArray(data["list"])
        let rooms = list.compactMap(parseRoom)
        return (rooms, !list.isEmpty && Int64(p * 30) < liveInt(data["count"]))
    }

    private static func parseRoom(_ item: [String: Any]) -> LiveRoomItem? {
        let roomId = liveStr(item["roomid"])
        guard !roomId.isEmpty, roomId != "0" else { return nil }
        var cover = liveStr(item["cover"])
        if cover.isEmpty { cover = liveStr(item["user_cover"]) }
        if cover.isEmpty { cover = liveStr(item["system_cover"]) }
        return LiveRoomItem(
            platform: .bilibili,
            roomId: roomId,
            title: liveStr(item["title"]),
            anchor: liveStr(item["uname"]),
            cover: httpsURL(cover),
            avatar: httpsURL(liveStr(item["face"])),
            online: liveInt(item["online"]),
            category: liveStr(item["area_v2_name"]).isEmpty
                ? liveStr(item["area_name"]) : liveStr(item["area_v2_name"])
        )
    }

    // MARK: - 搜索

    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let p = max(1, page)
        let url = "https://api.bilibili.com/x/web-interface/search/type"
            + "?search_type=live_room&keyword=\(LiveHTTP.enc(keyword))&page=\(p)"
        let resp = try await LiveHTTP.json(url: url, headers: headers())
        guard liveInt(resp["code"]) == 0 else {
            throw LivePlatformError("哔哩哔哩搜索失败（\(liveStr(resp["message"]))）")
        }
        let data = liveDict(resp["data"])
        var rooms: [LiveRoomItem] = []
        for item in liveArray(data["result"]) {
            // 只保留正在直播的房间。
            guard liveInt(item["live_status"]) == 1 else { continue }
            let roomId = liveStr(item["roomid"])
            guard !roomId.isEmpty, roomId != "0" else { continue }
            var cover = liveStr(item["user_cover"])
            if cover.isEmpty || cover.contains("transparent.gif") {
                cover = liveStr(item["cover"])
            }
            if cover.isEmpty { cover = liveStr(item["pic"]) }
            rooms.append(LiveRoomItem(
                platform: .bilibili,
                roomId: roomId,
                title: stripTags(liveStr(item["title"])),
                anchor: stripTags(liveStr(item["uname"])),
                cover: httpsURL(cover),
                avatar: httpsURL(liveStr(item["uface"])),
                online: liveInt(item["online"]),
                category: stripTags(liveStr(item["cate_name"]))
            ))
        }
        return (rooms, Int64(p) < liveInt(data["numPages"]))
    }

    private static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: "<em class=\"keyword\">", with: "")
            .replacingOccurrences(of: "</em>", with: "")
    }

    private static func httpsURL(_ s: String) -> String {
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("http://") { return "https://" + String(s.dropFirst(7)) }
        return s
    }

    // MARK: - 播放地址

    /// 取流：getRoomPlayInfo 三组参数轮询（web / html5 /
    /// html5 仅 avc，参考 live-a3r），候选避 mcdn 线、优先
    /// HLS（fmp4/ts），其次 FLV；同档 avc 先于 hevc。
    /// 三组都拿不到再走旧 playUrl 兜底。候选轮换与斗鱼/
    /// 虎牙一致：连续重解析换下一条，间隔 10 分钟重置。
    /// 本次运行内手动选的画质 qn；nil = 原画 10000。
    private static var sessionQn: Int64?
    /// 手动选的线路序号（候选排序后下标）；nil = 自动轮换。
    private static var sessionLineIndex: Int?

    static func setSessionQuality(qn: Int64?) { sessionQn = qn }
    static func setSessionLine(index: Int?) { sessionLineIndex = index }

    static func playStream(roomId: String) async throws -> LivePlayStream {
        let realId = try await resolveRoomId(roomId)
        let qn = sessionQn ?? 10000
        let paramGroups = [
            "protocol=0,1&format=0,1,2&codec=0,1&qn=\(qn)&platform=web&ptype=8",
            "protocol=0,1&format=0,1,2&codec=0,1&qn=\(qn)&platform=html5&dolby=5",
            "protocol=0,1&format=0,1,2&codec=0&platform=html5&dolby=5&qn=\(qn)",
        ]
        var lastError: Error?
        for params in paramGroups {
            do {
                let url = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo"
                    + "?room_id=\(realId)&\(params)"
                let resp = try await LiveHTTP.json(url: url, headers: headers(roomId: realId))
                guard liveInt(resp["code"]) == 0 else {
                    throw LivePlatformError(
                        "哔哩哔哩取流失败（\(liveStr(resp["message"]))）")
                }
                let data = liveDict(resp["data"])
                guard liveInt(data["live_status"]) == 1 else {
                    throw LivePlatformError("哔哩哔哩房间未开播")
                }
                let ordered = candidates(from: data, roomId: realId)
                if !ordered.isEmpty {
                    let index = sessionLineIndex.flatMap {
                        ordered.indices.contains($0) ? $0 : nil
                    } ?? nextCandidateIndex(roomId: realId, count: ordered.count)
                    await publishPanel(data: data, roomId: roomId,
                                       ordered: ordered, pickedIndex: index, qn: qn)
                    return ordered[index]
                }
                lastError = LivePlatformError("哔哩哔哩未返回播放地址")
            } catch let error as LivePlatformError
                where error.message.contains("未开播") {
                throw error
            } catch {
                lastError = error
            }
        }
        // 旧 playUrl 兜底（durl 直链）。
        if let fallback = try? await legacyPlayStream(roomId: realId, qn: qn) {
            return fallback
        }
        throw lastError ?? LivePlatformError("哔哩哔哩取流失败，房间可能未开播")
    }

    private static func candidates(from data: [String: Any],
                                   roomId: String) -> [LivePlayStream] {
        let playurl = liveDict(liveDict(data["playurl_info"])["playurl"])
        struct Candidate { let rank: Int; let stream: LivePlayStream }
        var candidates: [Candidate] = []
        for stream in liveArray(playurl["stream"]) {
            let protocolName = liveStr(stream["protocol_name"])
            for format in liveArray(stream["format"]) {
                let formatName = liveStr(format["format_name"])
                for codec in liveArray(format["codec"]) {
                    let codecName = liveStr(codec["codec_name"])
                    let baseURL = liveStr(codec["base_url"])
                    guard !baseURL.isEmpty else { continue }
                    for info in liveArray(codec["url_info"]) {
                        let host = liveStr(info["host"])
                        guard !host.isEmpty,
                              let url = URL(string: host + baseURL + liveStr(info["extra"]))
                        else { continue }
                        let rank = candidateRank(
                            protocolName: protocolName, formatName: formatName,
                            codecName: codecName, url: url.absoluteString)
                        candidates.append(Candidate(
                            rank: rank,
                            stream: LivePlayStream(
                                url: url,
                                headers: headers(roomId: roomId),
                                qualityName: "\(qualityName(qn: liveInt(codec["current_qn"]))) · \(formatName.uppercased()) \(codecName)")))
                    }
                }
            }
        }
        return candidates.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.stream)
    }

    /// 面板：accept_qn 全部画质档 + 候选线路（格式/编码/主机）。
    private static func publishPanel(
        data: [String: Any], roomId: String,
        ordered: [LivePlayStream], pickedIndex: Int, qn: Int64
    ) async {
        let playurl = liveDict(liveDict(data["playurl_info"])["playurl"])
        var qns = (playurl["accept_qn"] as? [Any] ?? []).map { liveInt($0) }
            .filter { $0 > 0 }
        if qns.isEmpty { qns = [10000, 400, 250, 150, 80] }
        if !qns.contains(qn) { qns.insert(qn, at: 0) }
        let qualityOptions = qns.map {
            LiveQualityOption(id: "q:\($0)", name: qualityName(qn: $0),
                              detail: "", group: "画质")
        }
        let lineOptions = ordered.enumerated().map { i, stream in
            LiveQualityOption(
                id: "l:\(i)", name: "线路\(i + 1)",
                detail: "\(stream.qualityName) · \(stream.url.host ?? "")",
                group: "线路")
        }
        var selected: Set<String> = ["q:\(qn)"]
        if sessionLineIndex != nil { selected.insert("l:\(pickedIndex)") }
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: "bilibili|\(roomId)",
                options: qualityOptions + lineOptions, selectedIds: selected)
        }
    }

    private static func legacyPlayStream(roomId: String, qn: Int64) async throws -> LivePlayStream {
        let url = "https://api.live.bilibili.com/room/v1/Room/playUrl"
            + "?cid=\(roomId)&qn=\(qn)&platform=web"
        let resp = try await LiveHTTP.json(url: url, headers: headers(roomId: roomId))
        guard liveInt(resp["code"]) == 0 else {
            throw LivePlatformError("哔哩哔哩取流失败（\(liveStr(resp["message"]))）")
        }
        let durl = liveArray(liveDict(resp["data"])["durl"])
        // 同样避 mcdn 线，取第一条非 mcdn，没有再用第一条。
        let picked = durl.first { !isMcdn(liveStr($0["url"])) } ?? durl.first
        let urlString = liveStr(picked?["url"])
        guard !urlString.isEmpty, let streamURL = URL(string: urlString) else {
            throw LivePlatformError("哔哩哔哩未返回播放地址，房间可能未开播")
        }
        return LivePlayStream(url: streamURL, headers: headers(roomId: roomId),
                              qualityName: "原画")
    }

    /// mcdn/边缘节点线易断流，排到最后（参考实现同款识别）。
    private static func isMcdn(_ url: String) -> Bool {
        url.range(of: "mcdn|szbdyd|\\.edge\\.|szext",
                  options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func candidateRank(protocolName: String, formatName: String,
                                      codecName: String, url: String) -> Int {
        // 非 mcdn 优先，其次 HLS（fmp4/ts）优先于 FLV，
        // 同格式 avc 先于 hevc。
        var rank = isMcdn(url) ? 100 : 0
        if protocolName == "http_hls" || formatName == "fmp4" || formatName == "ts" {
            rank += formatName == "fmp4" ? 0 : 2
        } else {
            rank += 4
        }
        if codecName != "avc" { rank += 1 }
        return rank
    }

    private static func qualityName(qn: Int64) -> String {
        switch qn {
        case 30000: return "杜比"
        case 20000: return "4K"
        case 10000: return "原画"
        case 401, 400: return "蓝光"
        case 250: return "超清"
        case 150: return "高清"
        case 80: return "流畅"
        default: return qn > 0 ? "\(qn)" : "原画"
        }
    }

    /// 短号转真实房间号并校验开播；接口失败时用原号继续取流。
    static func resolveRoomId(_ roomId: String) async throws -> String {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LivePlatformError("哔哩哔哩房间号无效") }
        guard let resp = try? await LiveHTTP.json(
            url: "https://api.live.bilibili.com/room/v1/Room/room_init?id=\(LiveHTTP.enc(trimmed))",
            headers: headers(roomId: trimmed)),
              liveInt(resp["code"]) == 0 else { return trimmed }
        let data = liveDict(resp["data"])
        if liveInt(data["live_status"]) != 1 {
            throw LivePlatformError("哔哩哔哩房间未开播")
        }
        let real = liveStr(data["room_id"])
        return real.isEmpty || real == "0" ? trimmed : real
    }

    private static var candidateAttempts: [String: (count: Int, at: Date)] = [:]
    private static func nextCandidateIndex(roomId: String, count: Int) -> Int {
        let now = Date()
        var attempt = 0
        if let prev = candidateAttempts[roomId], now.timeIntervalSince(prev.at) < 600 {
            attempt = prev.count
        }
        candidateAttempts[roomId] = (count: attempt + 1, at: now)
        return count > 0 ? attempt % count : 0
    }
}
