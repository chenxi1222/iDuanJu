import Foundation

/// 虎牙直播客户端（分类 / 房间列表 / 搜索 / 播放地址）。
///
/// 移植自 Simple Live（dart_simple_live）`simple_live_core` 的
/// `huya_site.dart`。以下接口于 2026-12-22 实测匿名可用（无需登录、
/// 无需 Cookie），全部实时请求，不缓存分类与房间数据。
///
/// 播放（2026-12-24 借鉴用户提供的虎牙 py 优化卡顿）：
/// mp.huya.com profileRoom 取 baseSteamInfoList，本地按
/// Android App 身份（ctype=huya_adr、t=102）重签名 HTTPS
/// FLV，Android SDK UA 播放；按 iMobilePriorityRate 排序后
/// 顺序探速（不再 6 条并发探速抢带宽/触发限速），默认封顶
/// 超清 2000。页内地址与 HLS 只作后续轮换兜底。
enum HuyaLive {
    private static let userAgent =
        "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0"

    private static var mobileHeaders: [String: String] {
        ["User-Agent": userAgent, "Referer": "https://m.huya.com/"]
    }

    /// 虎牙 py 实测的 Android App SDK UA：与 huya_adr 本地签名
    /// 配套，FLV 持续连接不被踢；Accept-Encoding identity
    /// 避免 CDN 压缩干扰码率。
    private static let androidMediaUA =
        "android, 20000313_APP(adr&13.6.10&tencent&35)_SDK(trans&2.36.10-rel)_IPSTACK(3)"
    private static var androidMediaHeaders: [String: String] {
        ["User-Agent": androidMediaUA, "Accept-Encoding": "identity"]
    }

    // MARK: - 分类

    /// 三级分类：id = String(gid)，parentName = 二级分类名
    /// （网游/单机/娱乐/手游），parentId = bussType。
    /// 二级硬编码（与上游一致），4 个二级顺序请求后合并；
    /// 接口没有二级聚合房间，二级选中时落到其第一个三级。
    static func categories() async throws -> [LiveCategoryItem] {
        let parents: [(id: Int, name: String)] = [
            (1, "网游"), (2, "单机"), (8, "娱乐"), (3, "手游"),
        ]
        var result: [LiveCategoryItem] = []
        var seen = Set<String>()
        for parent in parents {
            let url = "https://live.cdn.huya.com/liveconfig/game/bussLive?bussType=\(parent.id)"
            let resp = try await LiveHTTP.json(url: url, headers: mobileHeaders)
            for item in liveArray(resp["data"]) {
                // profileNum 为该分类当前在播房间数，0 的分类不展示。
                if liveInt(item["profileNum"]) == 0 { continue }
                let gid = gidString(item["gid"])
                let name = liveStr(item["gameFullName"])
                if gid.isEmpty || name.isEmpty { continue }
                guard seen.insert("\(parent.id)|\(gid)").inserted else { continue }
                result.append(LiveCategoryItem(
                    id: gid, name: name, parentName: parent.name,
                    parentId: String(parent.id)))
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

    // MARK: - 播放地址（借鉴虎牙 py：Android 本地签名 FLV）

    /// 取流顺序（py 同款）：mp.huya.com profileRoom 的
    /// baseSteamInfoList 优先，移动站 HNF_GLOBAL_INIT 兜底。
    /// 每条线用 fm 本地重签名成 Android App 身份的 HTTPS FLV，
    /// 按服务端 iMobilePriorityRate 排序后顺序探速选线；
    /// 默认封顶超清 2000（此前蓝光 4000 + 6 条并发探速真机卡）；
    /// 面板可手动切换全部档位与 CDN 线路。
    /// 本次运行内手动选的画质（码率，0 = 原画）；nil = 默认封顶超清。
    private static var sessionBitRate: Int64?
    /// 手动选的线路 "CDN|flv/hls"；nil = 探速自动选线。
    private static var sessionLine: String?

    static func setSessionQuality(bitRate: Int64?) { sessionBitRate = bitRate }
    static func setSessionLine(_ line: String) {
        sessionLine = line.isEmpty ? nil : line
    }

    static func playStream(roomId: String) async throws -> LivePlayStream {
        var lines: [[String: Any]] = []
        var tierRows: [[String: Any]] = []
        var fallback: URL?

        // 1) mp 接口（py 的 _room_info 首选）。
        let mpURL = "https://mp.huya.com/cache.php?m=Live&do=profileRoom"
            + "&roomid=\(LiveHTTP.enc(roomId))"
        if let resp = try? await LiveHTTP.json(url: mpURL, headers: mobileHeaders) {
            let data = liveDict(resp["data"])
            let stream = liveDict(data["stream"])
            let baseLines = liveArray(stream["baseSteamInfoList"])
            if !baseLines.isEmpty {
                guard liveStr(data["liveStatus"]) == "ON" else {
                    throw LivePlatformError("主播未开播")
                }
                lines = baseLines
                tierRows = liveArray(liveDict(data["liveData"])["bitRateInfo"])
                if tierRows.isEmpty {
                    tierRows = liveArray(liveDict(stream["flv"])["rateArray"])
                }
            }
        }

        // 2) mp 无流信息时回退移动站页面解析（py 的 fallback）。
        if lines.isEmpty {
            let url = "https://m.huya.com/\(LiveHTTP.enc(roomId))"
            let html = try await LiveHTTP.text(url: url, headers: mobileHeaders)
            let root = try parseGlobalInit(html)
            let roomInfo = liveDict(root["roomInfo"])
            guard liveInt(roomInfo["eLiveStatus"]) == 2 else {
                throw LivePlatformError("主播未开播")
            }
            let streamInfo = liveDict(liveDict(roomInfo["tLiveInfo"])["tLiveStreamInfo"])
            lines = liveArray(liveDict(streamInfo["vStreamInfo"])["value"])
            tierRows = liveArray(liveDict(streamInfo["vBitRateInfo"])["value"])
            fallback = fallbackURL(root: root, roomInfo: roomInfo)
        }

        // 清晰度：封顶 2000（超清），取不超封顶最高档；没有
        // ≤2000 的档时取最低档（宁可降画质也要流畅）；只有
        // 原画（iBitRate=0）时才用原画。再记一档更低的作末位兜底。
        let tiers = tierRows
            .map { (rate: liveInt($0["iBitRate"]), name: liveStr($0["sDisplayName"])) }
            .filter { $0.rate > 0 }
            .sorted { $0.rate > $1.rate }
        var qualityName = "原画"
        var bitRate: Int64 = 0
        var lowerName = ""
        var lowerBitRate: Int64 = 0
        if let want = sessionBitRate {
            // 手动档：0 = 原画；档位不存在时回落默认封顶逻辑。
            if want == 0 {
                bitRate = 0
                qualityName = "原画"
            } else if let tier = tiers.first(where: { $0.rate == want }) {
                bitRate = tier.rate
                qualityName = tier.name.isEmpty ? "\(tier.rate)" : tier.name
            }
            // 原画的降档兜底取最高命名档，其余取更低一档。
            if let lower = bitRate == 0 ? tiers.first
                : tiers.first(where: { $0.rate < bitRate }) {
                lowerBitRate = lower.rate
                lowerName = lower.name.isEmpty ? "\(lower.rate)" : lower.name
            }
        }
        if sessionBitRate == nil || (bitRate == 0 && sessionBitRate != 0),
           let top = tiers.first(where: { $0.rate <= 2000 }) ?? tiers.last {
            bitRate = top.rate
            qualityName = top.name.isEmpty ? "\(top.rate)" : top.name
            if let lower = tiers.first(where: { $0.rate < top.rate }) {
                lowerBitRate = lower.rate
                lowerName = lower.name.isEmpty ? "\(lower.rate)" : lower.name
            }
        }

        // 线路排序：服务端移动优先级高者先（py 的 priority），
        // 其次 Web 优先级、线路号；不再写死 TX>HS>AL。
        let ordered = lines.sorted {
            let aMobile = liveInt($0["iMobilePriorityRate"])
            let bMobile = liveInt($1["iMobilePriorityRate"])
            if aMobile != bMobile { return aMobile > bMobile }
            let aWeb = liveInt($0["iWebPriorityRate"])
            let bWeb = liveInt($1["iWebPriorityRate"])
            if aWeb != bWeb { return aWeb > bWeb }
            return liveInt($0["iLineIndex"]) < liveInt($1["iLineIndex"])
        }

        // 面板：全部画质档（含原画）+ 每条 CDN 线的 FLV/HLS。
        var seenCdn = Set<String>()
        let lineOptions: [LiveQualityOption] = ordered.flatMap { line -> [LiveQualityOption] in
            let cdn = liveStr(line["sCdnType"]).uppercased()
            guard !cdn.isEmpty, seenCdn.insert(cdn).inserted else { return [] }
            return ["flv", "hls"].map { kind in
                LiveQualityOption(
                    id: "l:\(cdn)|\(kind)", name: "\(cdn) \(kind.uppercased())",
                    detail: "", group: "线路")
            }
        }
        var selected: Set<String> = ["q:\(bitRate)"]
        if let line = sessionLine { selected.insert("l:\(line)") }
        let panelOptions = ([LiveQualityOption(
            id: "q:0", name: "原画", detail: "", group: "画质")]
            + tiers.map {
                LiveQualityOption(
                    id: "q:\($0.rate)",
                    name: $0.name.isEmpty ? "\($0.rate)" : $0.name,
                    detail: String(format: "%.1f Mbps", Double($0.rate) / 1000),
                    group: "画质")
            } + lineOptions)
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: "huya|\(roomId)", options: panelOptions,
                selectedIds: selected)
        }

        var candidates: [LivePlayStream] = []

        // Android 本地签名 FLV：顺序逐线探速（读 384KB 计时，
        // 单线最长 1.5 秒），不并发——此前接口+页内 6 条并发
        // 探速会抢带宽并可能触发 CDN 限速，探出的“最快”也
        // 只是突发。探速后为每条入选线重新签名（新 uid/seqid），
        // 避免与探测连接同身份被判重复。
        var scored: [(line: [String: Any], cdn: String, score: Double, order: Int)] = []
        for (order, line) in ordered.enumerated() {
            guard let probeURL = signedURL(line: line, kind: "flv", bitRate: bitRate)
            else { continue }
            if let score = await probeFLVSpeed(
                probeURL, headers: androidMediaHeaders,
                targetBytes: 384 * 1024, timeout: 1.5) {
                scored.append((line, liveStr(line["sCdnType"]).uppercased(), score, order))
            }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        for entry in scored {
            guard let fresh = signedURL(line: entry.line, kind: "flv", bitRate: bitRate)
            else { continue }
            candidates.append(LivePlayStream(
                url: fresh, headers: androidMediaHeaders,
                qualityName: "\(qualityName) · \(entry.cdn) FLV"))
        }

        // HLS 同样 Android 签名作轮换候选（py：FLV 持续连接
        // 优先，HLS 易 403，只排在 FLV 之后；不预探分片，
        // 避免再增加开播前连接）。
        for line in ordered {
            guard let playURL = signedURL(line: line, kind: "hls", bitRate: bitRate)
            else { continue }
            let cdn = liveStr(line["sCdnType"]).uppercased()
            candidates.append(LivePlayStream(
                url: playURL, headers: androidMediaHeaders,
                qualityName: "\(qualityName) · \(cdn) HLS"))
        }

        // 末位兜底：更低一档码率的最优线。前面都卡/失败轮换
        // 到这里时，宁可降画质也要流畅。
        if lowerBitRate > 0, let best = scored.first,
           let lowURL = signedURL(line: best.line, kind: "flv", bitRate: lowerBitRate) {
            candidates.append(LivePlayStream(
                url: lowURL, headers: androidMediaHeaders,
                qualityName: "\(lowerName) · \(best.cdn) FLV"))
        }

        // 签名全失败时才用页内地址原样直连（旧路径，能播但卡）。
        if candidates.isEmpty {
            for line in ordered {
                guard let playURL = pageFlvURL(line: line, bitRate: bitRate)
                else { continue }
                let cdn = liveStr(line["sCdnType"]).uppercased()
                candidates.append(LivePlayStream(
                    url: playURL, headers: mobileHeaders,
                    qualityName: "\(qualityName) · \(cdn) FLV·页内"))
            }
        }
        if !candidates.isEmpty {
            // 手动选线优先，其余候选仍作轮换兜底。
            if let want = sessionLine {
                let parts = want.split(separator: "|")
                if parts.count == 2,
                   let i = candidates.firstIndex(where: {
                       $0.qualityName.contains("\(parts[0]) \(parts[1].uppercased())")
                   }) {
                    return candidates[i]
                }
            }
            let index = nextCandidateIndex(roomId: roomId, count: candidates.count)
            return candidates[index]
        }
        if let fallback {
            return LivePlayStream(url: fallback, headers: mobileHeaders,
                                  qualityName: "原画")
        }
        throw LivePlatformError("未获取到播放地址")
    }

    /// py 的 _sign_huya_url 本地移植：从 sFlvAntiCode/sHlsAntiCode
    /// 的 fm 解出前缀，随机 uid + 当前时间重算 wsSecret，
    /// ctype=huya_adr、t=102、codec=264；FLV 强制 HTTPS，
    /// HLS 保持 HTTP（py 实测 HLS 走 https 更易被限）。
    private static func signedURL(line: [String: Any], kind: String, bitRate: Int64) -> URL? {
        let streamName = liveStr(line["sStreamName"])
        var base = liveStr(line[kind == "flv" ? "sFlvUrl" : "sHlsUrl"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = liveStr(line[kind == "flv" ? "sFlvUrlSuffix" : "sHlsUrlSuffix"])
        let anti = liveStr(line[kind == "flv" ? "sFlvAntiCode" : "sHlsAntiCode"])
        if streamName.isEmpty || base.isEmpty || anti.isEmpty { return nil }
        if base.hasPrefix("//") {
            base = (kind == "flv" ? "https:" : "http:") + base
        } else if kind == "flv", base.hasPrefix("http://") {
            base = "https://" + String(base.dropFirst("http://".count))
        } else if kind != "flv", base.hasPrefix("https://") {
            base = "http://" + String(base.dropFirst("https://".count))
        }
        while base.hasSuffix("/") { base = String(base.dropLast()) }

        var params: [String: String] = [:]
        for pair in anti.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                params[String(kv[0])] =
                    String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        guard let fmEncoded = params["fm"],
              let fmData = Data(base64Encoded: fmEncoded),
              let fm = String(data: fmData, encoding: .utf8),
              let prefix = fm.split(separator: "_").first, !prefix.isEmpty
        else { return nil }

        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let uid = 1_400_000_000_000 + Int64.random(in: 0..<99_999_999_999)
        let seqId = uid + nowMillis
        let wsTime = String(Int64(Date().timeIntervalSince1970) + 21600, radix: 16)
        let ss = liveMD5Hex("\(seqId)|huya_adr|102")
        let wsSecret = liveMD5Hex("\(prefix)_\(uid)_\(streamName)_\(ss)_\(wsTime)")
        var parts = [
            "wsSecret=\(wsSecret)",
            "wsTime=\(wsTime)",
            "seqid=\(seqId)",
            "ctype=huya_adr",
            "ver=1",
            "fs=\(params["fs"] ?? "bgct")",
            "u=\(uid)",
            "t=102",
            "sv=2401090219",
            "sdk_sid=\(nowMillis)",
            "codec=264",
        ]
        if bitRate > 0 { parts.append("ratio=\(bitRate)") }
        let ext = suffix.isEmpty ? (kind == "flv" ? "flv" : "m3u8") : suffix
        return URL(string: "\(base)/\(streamName).\(ext)?\(parts.joined(separator: "&"))")
    }

    /// 同一房间连续解析时轮换候选线路（自动切线/手动重试）；
    /// 间隔超过 10 分钟视为重新进入，从第一条（接口最快线）开始。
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

    /// 页面自带地址原样直连：{sFlvUrl}/{sStreamName}.flv?{sFlvAntiCode}
    /// &codec=264[&ratio=]，不重签名（签名全失败时兜底）。
    private static func pageFlvURL(line: [String: Any], bitRate: Int64) -> URL? {
        let streamName = liveStr(line["sStreamName"])
        var base = liveStr(line["sFlvUrl"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var antiCode = liveStr(line["sFlvAntiCode"])
        if streamName.isEmpty || base.isEmpty || antiCode.isEmpty { return nil }
        if base.hasPrefix("//") { base = "http:" + base }
        while base.hasSuffix("/") { base = String(base.dropLast()) }
        while antiCode.hasPrefix("?") || antiCode.hasPrefix("&") {
            antiCode = String(antiCode.dropFirst())
        }
        var urlString = "\(base)/\(streamName).flv?\(antiCode)&codec=264"
        if bitRate > 0 { urlString += "&ratio=\(bitRate)" }
        return URL(string: urlString)
    }

    /// 顺序探单线 FLV 吞吐：读满目标字节或超时计时，
    /// 返回字节/秒；拉不到或头不是 FLV 判失败。
    /// 探测头与播放头一致，避免探通了播放却被 CDN 按 UA 拒绝。
    private static func probeFLVSpeed(
        _ url: URL, headers: [String: String],
        targetBytes: Int = 128 * 1024, timeout: TimeInterval = 2.5
    ) async -> Double? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = FLVProbeDelegate(targetBytes: targetBytes)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withCheckedContinuation { continuation in
            delegate.continuation = continuation
            session.dataTask(with: req).resume()
        }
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

/// FLV 探速代理：累积到目标字节数或请求结束/失败即回调吞吐
/// （字节/秒），首 3 字节不是 "FLV" 或 HTTP 非 200 判失败。
/// 回调只触发一次，之后取消任务释放连接。
private final class FLVProbeDelegate: NSObject, URLSessionDataDelegate {
    var continuation: CheckedContinuation<Double?, Never>?
    private let targetBytes: Int
    private let started = Date()
    private var received = 0
    private var head: [UInt8] = []
    private var finished = false
    private let lock = NSLock()

    init(targetBytes: Int) { self.targetBytes = targetBytes }

    private func finish(_ score: Double?, task: URLSessionTask?) {
        lock.lock()
        let first = !finished
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard first else { return }
        task?.cancel()
        continuation?.resume(returning: score)
    }

    private func score() -> Double? {
        guard head == [0x46, 0x4C, 0x56], received > 0 else { return nil }
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        return Double(received) / elapsed
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if (response as? HTTPURLResponse)?.statusCode == 200 {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
            finish(nil, task: dataTask)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if head.count < 3 {
            head.append(contentsOf: data.prefix(3 - head.count))
            if head.count == 3, head != [0x46, 0x4C, 0x56] {
                finish(nil, task: dataTask)
                return
            }
        }
        received += data.count
        if received >= targetBytes {
            finish(score(), task: dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // 读满目标时已在 didReceive 回调；这里处理提前结束/超时：
        // 已收到数据且头正确时按已收字节计分，慢线自然排后面。
        finish(error == nil || received > 0 ? score() : nil, task: nil)
    }
}
