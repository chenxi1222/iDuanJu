import Foundation

/// 虎牙直播客户端（分类 / 房间列表 / 搜索 / 播放地址）。
///
/// 移植自 Simple Live（dart_simple_live）`simple_live_core` 的
/// `huya_site.dart`。以下接口于 2026-12-22 实测匿名可用（无需登录、
/// 无需 Cookie），全部实时请求，不缓存分类与房间数据。
///
/// 播放走 HLS 直达：移动站页面 `window.HNF_GLOBAL_INIT` 里已经带了
/// 带防盗链参数（sHlsAntiCode）的 HLS 线路，拼上即可播放，实测可用。
/// 因此不实现上游 Simple Live 的 wup TARS 二进制协议 FLV 路径
/// （那条路要自己组 TARS 包换 FLV 防盗链参数，复杂度高且收益有限）。
enum HuyaLive {
    private static let userAgent =
        "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0"

    private static var mobileHeaders: [String: String] {
        ["User-Agent": userAgent, "Referer": "https://m.huya.com/"]
    }

    // MARK: - 分类

    /// 二级分类：id = String(gid)，parentName = 一级分类名。
    /// 一级分类硬编码（与上游一致），4 个一级顺序请求后合并。
    static func categories() async throws -> [LiveCategoryItem] {
        let parents: [(id: Int, name: String)] = [
            (1, "网游"), (2, "单机"), (8, "娱乐"), (3, "手游"),
        ]
        var result: [LiveCategoryItem] = []
        for parent in parents {
            let url = "https://live.cdn.huya.com/liveconfig/game/bussLive?bussType=\(parent.id)"
            let resp = try await LiveHTTP.json(url: url, headers: mobileHeaders)
            for item in liveArray(resp["data"]) {
                // profileNum 为该分类当前在播房间数，0 的分类不展示。
                if liveInt(item["profileNum"]) == 0 { continue }
                let gid = gidString(item["gid"])
                let name = liveStr(item["gameFullName"])
                if gid.isEmpty || name.isEmpty { continue }
                result.append(LiveCategoryItem(id: gid, name: name, parentName: parent.name))
            }
        }
        return result
    }

    /// gid 类型不稳定：可能是 Int / Double / String，
    /// 也可能是 Map{"value": ...}；统一转 String 并取逗号前段。
    private static func gidString(_ v: Any?) -> String {
        if let dict = v as? [String: Any] {
            return gidString(dict["value"])
        }
        var s = liveStr(v).trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = s.firstIndex(of: ",") {
            s = String(s[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Double 形态（如 "1234.0"）归一成整型字符串。
        if s.hasSuffix(".0") { s = String(s.dropLast(2)) }
        return s
    }

    // MARK: - 房间列表（推荐 / 分类）

    /// category 为 nil 时取推荐列表，否则按 gameId 取该分类列表。
    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let p = max(1, page)
        var url = "https://www.huya.com/cache.php?m=LiveList&do=getLiveListByPage"
            + "&tagAll=0&page=\(p)"
        if let category {
            url += "&gameId=\(LiveHTTP.enc(category.id))"
        }
        var headers = mobileHeaders
        headers["Referer"] = "https://www.huya.com/"
        let resp = try await LiveHTTP.json(url: url, headers: headers)
        let data = liveDict(resp["data"])
        let totalPage = liveInt(data["totalPage"])

        var rooms: [LiveRoomItem] = []
        for item in liveArray(data["datas"]) {
            let roomId = liveStr(item["profileRoom"])
            if roomId.isEmpty { continue }
            var title = liveStr(item["introduction"])
            if title.isEmpty { title = liveStr(item["roomName"]) }
            var cover = liveStr(item["screenshot"])
            // 封面无处理参数时追加 OSS 缩略图样式，减小流量。
            if !cover.isEmpty && !cover.contains("?") {
                cover += "?x-oss-process=style/w338_h190&"
            }
            rooms.append(LiveRoomItem(
                platform: .huya,
                roomId: roomId,
                title: title,
                anchor: liveStr(item["nick"]),
                cover: cover,
                avatar: liveStr(item["avatar180"]),
                online: heat(item["totalCount"]),
                category: liveStr(item["gameFullName"])
            ))
        }
        return (rooms: rooms, hasMore: Int64(p) < totalPage)
    }

    // MARK: - 搜索

    /// 搜索接口的 rows 是「从 start 起的累积窗口」而非每页条数，
    /// 且窗口上限 40；这里按页放大窗口再本地截取当前页，
    /// 因此最多只能翻 2 页（每页 20 条）。
    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let p = max(1, page)
        if p > 2 { return (rooms: [], hasMore: false) }
        let rows = min(p * 20, 40)
        let url = "https://search.cdn.huya.com/?m=Search&do=getSearchContent"
            + "&q=\(LiveHTTP.enc(keyword))&uid=0&v=4&typ=-5&livestate=0"
            + "&rows=\(rows)&start=0"
        var headers = mobileHeaders
        headers["Referer"] = "https://www.huya.com/"
        let resp = try await LiveHTTP.json(url: url, headers: headers)
        // response["3"] 是直播间类型的搜索结果。
        let section = liveDict(liveDict(resp["response"])["3"])
        let numFound = liveInt(section["numFound"])
        let docs = liveArray(section["docs"])

        let start = (p - 1) * 20
        let end = min(p * 20, docs.count)
        var rooms: [LiveRoomItem] = []
        if start < end {
            for item in docs[start..<end] {
                let roomId = liveStr(item["room_id"])
                if roomId.isEmpty { continue }
                var title = liveStr(item["game_introduction"])
                if title.isEmpty { title = liveStr(item["game_roomName"]) }
                rooms.append(LiveRoomItem(
                    platform: .huya,
                    roomId: roomId,
                    title: title,
                    anchor: liveStr(item["game_nick"]),
                    cover: liveStr(item["game_screenshot"]),
                    avatar: liveStr(item["game_avatarUrl180"]),
                    online: heat(item["game_total_count"]),
                    category: liveStr(item["gameName"])
                ))
            }
        }
        return (rooms: rooms, hasMore: numFound > Int64(p * 20) && p < 2)
    }

    /// 热度字段可能是数字、纯数字字符串或「1.8万」形态，统一转 Int64。
    private static func heat(_ v: Any?) -> Int64 {
        if let s = v as? String, s.contains("万") || s.contains("亿") {
            return liveParseHeat(s)
        }
        return liveInt(v)
    }

    // MARK: - 播放地址（HLS 直达）

    /// 解析移动站直播间页的 `window.HNF_GLOBAL_INIT`，取最高清晰度档
    /// 的 HLS 线路。roomId 为 profileRoom（房间号）。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let url = "https://m.huya.com/\(LiveHTTP.enc(roomId))"
        let html = try await LiveHTTP.text(url: url, headers: mobileHeaders)
        let root = try parseGlobalInit(html)

        let roomInfo = liveDict(root["roomInfo"])
        // eLiveStatus == 2 才是在播。
        guard liveInt(roomInfo["eLiveStatus"]) == 2 else {
            throw LivePlatformError("主播未开播")
        }
        let streamInfo = liveDict(liveDict(roomInfo["tLiveInfo"])["tLiveStreamInfo"])
        let lines = liveArray(liveDict(streamInfo["vStreamInfo"])["value"])

        // 清晰度档位：iBitRate == 0 表示原画（最高档），空列表兜底原画。
        var qualityName = "原画"
        var bitRate: Int64 = 0
        var bestKey: Int64 = -1
        for item in liveArray(liveDict(streamInfo["vBitRateInfo"])["value"]) {
            let rate = liveInt(item["iBitRate"])
            let key = rate == 0 ? Int64.max : rate
            if key > bestKey {
                bestKey = key
                bitRate = rate
                let name = liveStr(item["sDisplayName"])
                qualityName = name.isEmpty ? (rate == 0 ? "原画" : "\(rate)") : name
            }
        }

        // 线路顺序：TX 优先，其次 HS / AL（2026-12-23 实测 AL 线路
        // https 返回 403、HS 时通时不通，TX 稳定）。
        let ordered = lines.sorted { cdnRank(liveStr($0["sCdnType"])) < cdnRank(liveStr($1["sCdnType"])) }
        // 优先 FLV 直连（与斗鱼同一条 .remote+头 路径，MPV 播放）：
        // 2026-12-23 实测 TX/HS FLV https 均 200 返回 FLV 头。HLS 经
        // LocalHLSProxy 转发在真机报 MPV loading failed (-13)：直播
        // 播放列表只有 3 个分片约 8 秒窗口，代理逐片转发+播放器轮询
        // 容易过期/断流；FLV 是连续流，无此问题且延迟更低。
        for line in ordered where liveStr(line["sCdnType"]).uppercased() != "AL" {
            if let flv = flvURL(line: line, bitRate: bitRate) {
                return LivePlayStream(url: flv, headers: mobileHeaders,
                                      qualityName: qualityName)
            }
        }
        // HLS 兜底：逐线探测播放列表，选第一条真正返回 #EXTM3U 的，
        // 避免把 403 线路交给播放器（真机报片源拒绝访问 -1102/-12660）。
        var firstCandidate: URL?
        for line in ordered {
            guard let playURL = hlsURL(line: line, bitRate: bitRate) else { continue }
            if firstCandidate == nil { firstCandidate = playURL }
            if await probePlaylist(playURL) {
                return LivePlayStream(url: playURL, headers: mobileHeaders,
                                      qualityName: qualityName)
            }
        }
        if let firstCandidate {
            return LivePlayStream(url: firstCandidate, headers: mobileHeaders,
                                  qualityName: qualityName)
        }

        // 兜底：vStreamInfo 为空（或线路都拼不出可用地址）时，
        // 用 roomProfile.liveLineUrl（base64，解码后是 //host/... 形态）。
        if let fallback = fallbackURL(root: root, roomInfo: roomInfo) {
            return LivePlayStream(url: fallback, headers: mobileHeaders,
                                  qualityName: "原画")
        }
        throw LivePlatformError("未获取到播放地址")
    }

    private static func cdnRank(_ cdnType: String) -> Int {
        switch cdnType.uppercased() {
        case "TX": return 0
        case "HS": return 1
        case "AL": return 2
        default: return 3
        }
    }

    /// 探测播放列表是否真的可达（带防盗链头请求，200 且为 m3u8）。
    private static func probePlaylist(_ url: URL) async -> Bool {
        guard let (data, http) = try? await LiveHTTP.data(
            url: url.absoluteString, headers: mobileHeaders),
              let http, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("#EXTM3U")
    }

    /// 拼 FLV 地址：{sFlvUrl 换 https}/{sStreamName}.flv?{sFlvAntiCode}，
    /// 非原画档追加 &ratio={iBitRate}。
    private static func flvURL(line: [String: Any], bitRate: Int64) -> URL? {
        let streamName = liveStr(line["sStreamName"])
        var base = liveStr(line["sFlvUrl"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if streamName.isEmpty || base.isEmpty { return nil }
        if base.hasPrefix("http://") {
            base = "https://" + String(base.dropFirst("http://".count))
        } else if base.hasPrefix("//") {
            base = "https:" + base
        } else if !base.hasPrefix("https://") {
            base = "https://" + base
        }
        while base.hasSuffix("/") { base = String(base.dropLast()) }
        var antiCode = liveStr(line["sFlvAntiCode"])
        while antiCode.hasPrefix("?") || antiCode.hasPrefix("&") {
            antiCode = String(antiCode.dropFirst())
        }
        var urlString = "\(base)/\(streamName).flv"
        if !antiCode.isEmpty { urlString += "?\(antiCode)" }
        if bitRate > 0 {
            urlString += (antiCode.isEmpty ? "?" : "&") + "ratio=\(bitRate)"
        }
        guard let url = URL(string: urlString), url.scheme == "https" else { return nil }
        return url
    }

    /// 拼 HLS 地址：{sHlsUrl 换 https}/{sStreamName}.m3u8?{sHlsAntiCode}，
    /// 非原画档追加 &ratio={iBitRate} 指定码率。
    private static func hlsURL(line: [String: Any], bitRate: Int64) -> URL? {
        let streamName = liveStr(line["sStreamName"])
        var base = liveStr(line["sHlsUrl"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if streamName.isEmpty || base.isEmpty { return nil }
        // sHlsUrl 原始是 http://tx.hls.huya.com/src 形态，统一换 https。
        if base.hasPrefix("http://") {
            base = "https://" + String(base.dropFirst("http://".count))
        } else if base.hasPrefix("//") {
            base = "https:" + base
        } else if !base.hasPrefix("https://") {
            base = "https://" + base
        }
        while base.hasSuffix("/") { base = String(base.dropLast()) }

        var antiCode = liveStr(line["sHlsAntiCode"])
        while antiCode.hasPrefix("?") || antiCode.hasPrefix("&") {
            antiCode = String(antiCode.dropFirst())
        }
        var urlString = "\(base)/\(streamName).m3u8"
        if !antiCode.isEmpty { urlString += "?\(antiCode)" }
        if bitRate > 0 {
            urlString += (antiCode.isEmpty ? "?" : "&") + "ratio=\(bitRate)"
        }
        guard let url = URL(string: urlString), url.scheme == "https" else { return nil }
        return url
    }

    private static func fallbackURL(root: [String: Any], roomInfo: [String: Any]) -> URL? {
        var profile = liveDict(root["roomProfile"])
        if profile.isEmpty { profile = liveDict(roomInfo["roomProfile"]) }
        let encoded = liveStr(profile["liveLineUrl"])
        if encoded.isEmpty { return nil }
        guard let data = Data(base64Encoded: encoded, options: [.ignoreUnknownCharacters]),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        var s = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        // 解码结果通常是 //host/... 形态，加 https: 前缀；
        // 其余形态做等价归一，避免拼出 https:/ 这类坏地址。
        if s.hasPrefix("//") {
            s = "https:" + s
        } else if s.hasPrefix("http://") {
            s = "https://" + String(s.dropFirst("http://".count))
        } else if !s.hasPrefix("https://") {
            while s.hasPrefix("/") { s = String(s.dropFirst()) }
            s = "https://" + s
        }
        guard let url = URL(string: s), url.scheme == "https" else { return nil }
        return url
    }

    /// 从 HTML 提取 `window.HNF_GLOBAL_INIT = {...}</script>` 并解 JSON。
    /// 对象里混有 JS function 值（非 JSON），先正则替换成空字符串。
    private static func parseGlobalInit(_ html: String) throws -> [String: Any] {
        guard let extract = try? NSRegularExpression(
            // 非贪婪到第一个 </script>，避免同行后续 script 被吞进来。
            pattern: #"window\.HNF_GLOBAL_INIT\s*=\s*(.+?)</script>"#) else {
            throw LivePlatformError("直播间数据解析失败")
        }
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = extract.firstMatch(in: html, range: fullRange),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: html) else {
            throw LivePlatformError("直播间数据解析失败")
        }
        var text = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix(";") { text = String(text.dropLast()) }

        if let fnRegex = try? NSRegularExpression(
            pattern: #"function\s*\w*\s*\([^)]*\)\s*\{[^}]*\}"#) {
            let textRange = NSRange(text.startIndex..<text.endIndex, in: text)
            text = fnRegex.stringByReplacingMatches(
                in: text, range: textRange, withTemplate: "\"\"")
        }

        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw LivePlatformError("直播间数据解析失败")
        }
        return dict
    }
}
