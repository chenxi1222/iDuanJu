import Foundation

/// 虎牙直播客户端（分类 / 房间列表 / 搜索 / 播放地址）。
///
/// 移植自 Simple Live（dart_simple_live）`simple_live_core` 的
/// `huya_site.dart`。以下接口于 2026-12-22 实测匿名可用（无需登录、
/// 无需 Cookie），全部实时请求，不缓存分类与房间数据。
///
/// 播放（2026-12-24 真机定版）：接口取流优先——wup TARS
/// getCdnTokenInfoEx 换 token 后 buildAntiCode 重签名 FLV
/// （SimpleLive 同款），探速选最快线；页面自带 sFlvUrl +
/// sFlvAntiCode 直连 FLV（能播但真机反馈卡）与移动站 HLS
/// 作后续候选轮换。
enum HuyaLive {
    private static let userAgent =
        "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0"

    private static var mobileHeaders: [String: String] {
        ["User-Agent": userAgent, "Referer": "https://m.huya.com/"]
    }

    /// 播放/wup 请求的 HYSDK 客户端指纹（与上游 PlatformIdentity
    /// 逐字一致，含逗号后空格；换移动 UA 实测 FLV 播几秒被踢）。
    private static let hysdkUA =
        "HYSDK(Windows, 30000002)_APP(pc_exe&7060000&official)_SDK(trans&2.32.3.5646)"

    /// 签名毫秒单调递增（PureLive：seqid 相同会被 CDN 判重复连接关闭）。
    private static var lastSignatureMillis: Int64 = 0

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

        // 清晰度档位：iBitRate == 0 是原画（蓝光20M/30M）。此前封顶
        // 8000（蓝光8M）真机能播但卡：8Mbps 对移动网络/代理出口
        // 余量太小，突发后易断续。封顶降到 4000（蓝光4M，仍是
        // 1080p 档），取不超封顶的最高档；再记一档更低的作末位
        // 兜底候选，自动/手动换线轮换到它时以流畅优先。
        // 只有原画一档时才用原画。
        var qualityName = "原画"
        var bitRate: Int64 = 0
        var lowerName = ""
        var lowerBitRate: Int64 = 0
        let tiers = liveArray(liveDict(streamInfo["vBitRateInfo"])["value"])
            .map { (rate: liveInt($0["iBitRate"]), name: liveStr($0["sDisplayName"])) }
            .filter { $0.rate != 0 && $0.rate <= 4000 }
            .sorted { $0.rate > $1.rate }
        if let top = tiers.first {
            bitRate = top.rate
            qualityName = top.name.isEmpty ? "\(top.rate)" : top.name
        }
        if let lower = tiers.dropFirst().first {
            lowerBitRate = lower.rate
            lowerName = lower.name.isEmpty ? "\(lower.rate)" : lower.name
        }

        // 多线路候选（2026-12-24 真机定版）：页内地址能播但卡，
        // 改接口取流优先。每次解析（自动失败重解析 / 手动点重试）
        // 轮换下一条：接口 FLV（wup 换 token + buildAntiCode
        // 重签名，SimpleLive 同款，探速选最快线）→ 页内 FLV
        // TX/HS/AL（探速，只留真能拉到的线）→ 探测通过的 HLS。
        // HLS 不排第一：走本地代理时 AVPlayer 与 MPV 各失败一次
        // 才换线，白烧失败次数。
        let ordered = lines.sorted { cdnRank(liveStr($0["sCdnType"])) < cdnRank(liveStr($1["sCdnType"])) }
        let presenterUid = channelId(html, key: "lChannelId") ?? channelId(html, key: "lSubChannelId") ?? 0

        var candidates: [LivePlayStream] = []

        // 接口取流：逐线 wup 重签名后并发探速（读前 128KB 计时，
        // 探测与播放同一 HYSDK UA），最快线排第一；探不通的线
        // 不入选。播放地址在探速后重新签名生成新 seqid，避免
        // 探测连接与播放连接同 seqid 被 CDN 判重复踢线。
        var rankedInterfaceCDNs: [String] = []
        if presenterUid > 0 {
            var interfaceFLV: [(cdn: String, url: URL)] = []
            for line in ordered where !liveStr(line["sFlvUrl"]).isEmpty {
                if let flv = await flvURL(line: line, presenterUid: presenterUid, bitRate: bitRate) {
                    interfaceFLV.append((liveStr(line["sCdnType"]).uppercased(), flv))
                }
            }
            let scores = await probeFLVSpeeds(
                interfaceFLV.map(\.url), headers: ["User-Agent": hysdkUA])
            rankedInterfaceCDNs = interfaceFLV.enumerated()
                .filter { scores[$0.offset] != nil }
                .sorted {
                    let a = scores[$0.offset] ?? 0
                    let b = scores[$1.offset] ?? 0
                    return a != b ? a > b : $0.offset < $1.offset
                }
                .map(\.element.cdn)
            for cdn in rankedInterfaceCDNs {
                guard let line = ordered.first(where: {
                    liveStr($0["sCdnType"]).uppercased() == cdn
                }), let fresh = await flvURL(
                    line: line, presenterUid: presenterUid, bitRate: bitRate)
                else { continue }
                candidates.append(LivePlayStream(
                    url: fresh,
                    headers: ["User-Agent": hysdkUA],
                    qualityName: "\(qualityName) · \(cdn) FLV·接口"))
            }
        }

        // 页内地址原样直连作第二梯队（能播但卡，只在接口线
        // 全部失败/轮换时才轮到）。同样探速排序、探不通不入选。
        let pageFLV: [(cdn: String, url: URL)] = ordered.compactMap { line in
            pageFlvURL(line: line, bitRate: bitRate).map {
                (liveStr(line["sCdnType"]).uppercased(), $0)
            }
        }
        let probeScores = await probeFLVSpeeds(pageFLV.map(\.url), headers: mobileHeaders)
        let rankedPageFLV = pageFLV.enumerated()
            .filter { probeScores[$0.offset] != nil }
            .sorted {
                let a = probeScores[$0.offset] ?? 0
                let b = probeScores[$1.offset] ?? 0
                return a != b ? a > b : $0.offset < $1.offset
            }
        for entry in rankedPageFLV {
            candidates.append(LivePlayStream(
                url: entry.element.url, headers: mobileHeaders,
                qualityName: "\(qualityName) · \(entry.element.cdn) FLV·页内"))
        }
        for line in ordered {
            let cdn = liveStr(line["sCdnType"]).uppercased()
            guard let playURL = hlsURL(line: line, bitRate: bitRate),
                  await probePlaylistAndSegment(playURL) else { continue }
            candidates.append(LivePlayStream(
                url: playURL, headers: mobileHeaders,
                qualityName: "\(qualityName) · \(cdn) HLS"))
        }
        // 末位兜底：更低一档码率的最快线（接口优先，无接口线
        // 时用页内）。前面几条都卡/失败轮换到这里时，宁可降
        // 画质也要流畅。
        if lowerBitRate > 0 {
            var appendedLower = false
            if presenterUid > 0, let cdn = rankedInterfaceCDNs.first,
               let line = ordered.first(where: {
                   liveStr($0["sCdnType"]).uppercased() == cdn
               }),
               let lowURL = await flvURL(
                   line: line, presenterUid: presenterUid, bitRate: lowerBitRate) {
                candidates.append(LivePlayStream(
                    url: lowURL, headers: ["User-Agent": hysdkUA],
                    qualityName: "\(lowerName) · \(cdn) FLV·接口"))
                appendedLower = true
            }
            if !appendedLower, let fastest = rankedPageFLV.first {
                let line = ordered.first {
                    liveStr($0["sCdnType"]).uppercased() == fastest.element.cdn
                }
                if let line, let lowURL = pageFlvURL(line: line, bitRate: lowerBitRate) {
                    candidates.append(LivePlayStream(
                        url: lowURL, headers: mobileHeaders,
                        qualityName: "\(lowerName) · \(fastest.element.cdn) FLV·页内"))
                }
            }
        }
        if !candidates.isEmpty {
            let index = nextCandidateIndex(roomId: roomId, count: candidates.count)
            return candidates[index]
        }

        // 兜底：vStreamInfo 为空（或线路都拼不出可用地址）时，
        // 用 roomProfile.liveLineUrl（base64，解码后是 //host/... 形态）。
        if let fallback = fallbackURL(root: root, roomInfo: roomInfo) {
            return LivePlayStream(url: fallback, headers: mobileHeaders,
                                  qualityName: "原画")
        }
        throw LivePlatformError("未获取到播放地址")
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

    private static func channelId(_ html: String, key: String) -> Int64? {
        guard let regex = try? NSRegularExpression(pattern: "\(key)\":([0-9]+)"),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              let range = Range(match.range(at: 1), in: html),
              let value = Int64(html[range]), value > 0 else { return nil }
        return value
    }

    /// {sFlvUrl}/{sStreamName}.flv?{重签名 antiCode}&codec=264[&ratio=]
    private static func flvURL(line: [String: Any], presenterUid: Int64, bitRate: Int64) async -> URL? {
        let streamName = liveStr(line["sStreamName"])
        var base = liveStr(line["sFlvUrl"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if streamName.isEmpty || base.isEmpty { return nil }
        // 上游基址原样使用（http://tx.flv.huya.com/src），不改 https：
        // 改 https 是本地变体，真机节点对 https FLV 拒绝时无从区分。
        if base.hasPrefix("//") {
            base = "http:" + base
        }
        while base.hasSuffix("/") { base = String(base.dropLast()) }
        guard let token = await cdnToken(streamName: streamName),
              let antiCode = buildAntiCode(stream: streamName, presenterUid: presenterUid, token: token)
        else { return nil }
        var urlString = "\(base)/\(streamName).flv?\(antiCode)&codec=264"
        if bitRate > 0 { urlString += "&ratio=\(bitRate)" }
        return URL(string: urlString)
    }

    /// 页面自带地址原样直连：{sFlvUrl}/{sStreamName}.flv?{sFlvAntiCode}
    /// &codec=264[&ratio=]，不重签名（汇流直播同款取法）。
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

    /// 并发探各线 FLV 吞吐：读前 128KB（或 2.5 秒超时）计时，
    /// 返回下标 -> 字节/秒；拉不到或头不是 FLV 的线不入选。
    /// 探测头与播放头一致，避免探通了播放却被 CDN 按 UA 拒绝。
    private static func probeFLVSpeeds(_ urls: [URL], headers: [String: String]) async -> [Int: Double] {
        await withTaskGroup(of: (Int, Double?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask { (index, await probeFLVSpeed(url, headers: headers)) }
            }
            var scores: [Int: Double] = [:]
            for await (index, score) in group {
                if let score { scores[index] = score }
            }
            return scores
        }
    }

    private static func probeFLVSpeed(_ url: URL, headers: [String: String]) async -> Double? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = FLVProbeDelegate(targetBytes: 128 * 1024)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 2.5
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withCheckedContinuation { continuation in
            delegate.continuation = continuation
            session.dataTask(with: req).resume()
        }
    }

    /// 上游 buildAntiCode 原样移植：fm 解码取 `_` 前段作 secretPrefix，
    /// 输出只含上游那组参数（fm 保留在 URL 里、t 缺省 0、wsTime 不改大小写）。
    private static func buildAntiCode(stream: String, presenterUid: Int64, token: String) -> String? {
        var params: [String: String] = [:]
        for pair in token.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { params[String(kv[0])] = String(kv[1]) }
        }
        guard let fmEncoded = params["fm"], let wsTime = params["wsTime"],
              let fmData = Data(base64Encoded: fmEncoded.removingPercentEncoding ?? fmEncoded),
              let fm = String(data: fmData, encoding: .utf8),
              let secretPrefix = fm.split(separator: "_").first
        else { return nil }
        let ctype = params["ctype"] ?? "huya_pc_exe"
        let platformId = Int64(params["t"] ?? "0") ?? 0
        let isWap = platformId == 103
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let millis = max(nowMillis, lastSignatureMillis + 1)
        lastSignatureMillis = millis
        let seqId = presenterUid + millis
        let secretHash = liveMD5Hex("\(seqId)|\(ctype)|\(platformId)")
        let low = UInt64(bitPattern: presenterUid) & 0xFFFF_FFFF
        let rotated = ((low << 8) | (low >> 24)) & 0xFFFF_FFFF
        let convertUid = Int64(bitPattern: (UInt64(bitPattern: presenterUid) & ~UInt64(0xFFFF_FFFF)) | rotated)
        let calcUid = isWap ? presenterUid : convertUid
        let secretStr = "\(secretPrefix)_\(calcUid)_\(stream)_\(secretHash)_\(wsTime)"
        let wsSecret = liveMD5Hex(secretStr)
        var parts = [
            "wsSecret=\(wsSecret)",
            "wsTime=\(wsTime)",
            "seqid=\(seqId)",
            "ctype=\(ctype)",
            "ver=1",
            "fs=\(params["fs"] ?? "")",
            "fm=\(LiveHTTP.enc(fmEncoded.removingPercentEncoding ?? fmEncoded))",
            "t=\(platformId)",
        ]
        if isWap {
            let ct = (Double(Int64(wsTime, radix: 16) ?? 0) + Double.random(in: 0..<1)) * 1000
            let uuid = Int64(((ct.truncatingRemainder(dividingBy: 1e10) + Double.random(in: 0..<1)) * 1e3)
                .truncatingRemainder(dividingBy: 0xFFFF_FFFF))
            parts.append("uid=\(presenterUid)")
            parts.append("uuid=\(uuid)")
        } else {
            parts.append("u=\(convertUid)")
        }
        return parts.joined(separator: "&")
    }

    /// wup TARS `getCdnTokenInfoEx`（servant liveui）换 sFlvToken。
    private static func cdnToken(streamName: String) async -> String? {
        var uid = Data()
        uid += Tars.int(0, tag: 0) + Tars.string("", tag: 1) + Tars.string("", tag: 2)
        uid += Tars.string("pc_exe&7060000&official", tag: 3)
        uid += Tars.string("", tag: 4) + Tars.int(0, tag: 5)
        uid += Tars.string("", tag: 6) + Tars.string("", tag: 7)
        var req = Data()
        req += Tars.string("", tag: 0) + Tars.string(streamName, tag: 1)
        req += Tars.int(0, tag: 2) + Tars.struct(uid, tag: 3) + Tars.int(66, tag: 4)
        let inner = Tars.mapStringBytes(["tReq": Tars.struct(req, tag: 0)], tag: 0)
        var packet = Data()
        packet += Tars.int(3, tag: 1) + Tars.int(0, tag: 2) + Tars.int(0, tag: 3)
        packet += Tars.int(0, tag: 4) + Tars.string("liveui", tag: 5)
        packet += Tars.string("getCdnTokenInfoEx", tag: 6) + Tars.bytes(inner, tag: 7)
        packet += Tars.int(0, tag: 8) + Tars.mapStringString([:], tag: 9)
        packet += Tars.mapStringString([:], tag: 10)
        var payload = Data()
        var size = UInt32(packet.count + 4).bigEndian
        payload.append(Data(bytes: &size, count: 4))
        payload += packet
        guard let (data, http) = try? await LiveHTTP.data(
            url: "https://wup.huya.com", method: "POST",
            headers: ["Content-Type": "application/x-wup", "User-Agent": hysdkUA,
                      "Origin": "https://m.huya.com/", "Referer": "https://m.huya.com/"],
            body: payload),
              let http, http.statusCode == 200, data.count > 4 else { return nil }
        // RequestPacket.sBuffer(tag7) -> map tag0 -> "tRsp" -> struct tag0 sFlvToken
        guard let fields = Tars.parse(data.dropFirst(4)),
              case .bytes(let buffer)? = fields[7],
              let mapFields = Tars.parse(buffer),
              case .map(let entries)? = mapFields[0],
              case .bytes(let rspBytes)? = entries["tRsp"],
              let rspFields = Tars.parse(rspBytes),
              case .struct(let rsp)? = rspFields[0],
              case .string(let token)? = rsp[0], !token.isEmpty else { return nil }
        return token
    }

    private static func cdnRank(_ cdnType: String) -> Int {
        switch cdnType.uppercased() {
        case "TX": return 0
        case "HS": return 1
        case "AL": return 2
        default: return 3
        }
    }

    /// 探测播放列表与首分片都可达（HS 线实测列表 200 但分片 404，
    /// AL 线列表 403，只探列表会把坏线交给播放器）。
    private static func probePlaylistAndSegment(_ url: URL) async -> Bool {
        guard let (data, http) = try? await LiveHTTP.data(
            url: url.absoluteString, headers: mobileHeaders),
              let http, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U") else { return false }
        guard let segment = text.split(separator: "\n")
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let segmentURL = URL(string: segment, relativeTo: url)?.absoluteURL
        else { return false }
        var headers = mobileHeaders
        headers["Range"] = "bytes=0-65535"
        guard let (segData, segHTTP) = try? await LiveHTTP.data(
            url: segmentURL.absoluteString, headers: headers),
              let segHTTP, segHTTP.statusCode == 200 || segHTTP.statusCode == 206,
              segData.first == 0x47 else { return false }
        return true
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

/// 极简 TARS 编解码（只覆盖 wup getCdnTokenInfoEx 用到的类型）。
private enum Tars {
    enum Value {
        case int(Int64)
        case string(String)
        case bytes(Data)
        case map([String: Value])
        case `struct`([Int: Value])
        case other
    }

    private static func head(_ type: UInt8, tag: Int) -> Data {
        tag < 15 ? Data([UInt8(tag << 4) | type]) : Data([0xF0 | type, UInt8(tag)])
    }

    static func int(_ n: Int64, tag: Int) -> Data {
        if n == 0 { return head(12, tag: tag) }
        if (-128...127).contains(n) { return head(0, tag: tag) + Data([UInt8(bitPattern: Int8(n))]) }
        if (-32768...32767).contains(n) {
            var v = Int16(n).bigEndian
            return head(1, tag: tag) + Data(bytes: &v, count: 2)
        }
        if n >= Int64(Int32.min) && n <= Int64(Int32.max) {
            var v = Int32(n).bigEndian
            return head(2, tag: tag) + Data(bytes: &v, count: 4)
        }
        var v = n.bigEndian
        return head(3, tag: tag) + Data(bytes: &v, count: 8)
    }

    static func string(_ s: String, tag: Int) -> Data {
        let bytes = Data(s.utf8)
        if bytes.count > 255 {
            var len = UInt32(bytes.count).bigEndian
            return head(7, tag: tag) + Data(bytes: &len, count: 4) + bytes
        }
        return head(6, tag: tag) + Data([UInt8(bytes.count)]) + bytes
    }

    static func bytes(_ b: Data, tag: Int) -> Data {
        head(13, tag: tag) + head(0, tag: 0) + int(Int64(b.count), tag: 0) + b
    }

    static func `struct`(_ body: Data, tag: Int) -> Data {
        head(10, tag: tag) + body + head(11, tag: 0)
    }

    static func mapStringBytes(_ map: [String: Data], tag: Int) -> Data {
        var out = head(8, tag: tag) + int(Int64(map.count), tag: 0)
        for (k, v) in map { out += string(k, tag: 0) + bytes(v, tag: 1) }
        return out
    }

    static func mapStringString(_ map: [String: String], tag: Int) -> Data {
        var out = head(8, tag: tag) + int(Int64(map.count), tag: 0)
        for (k, v) in map { out += string(k, tag: 0) + string(v, tag: 1) }
        return out
    }

    /// 解析一串 TARS 字段（到 struct end 或数据结束）。
    static func parse(_ data: Data) -> [Int: Value]? {
        var reader = Reader(bytes: [UInt8](data))
        return reader.fields()
    }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func fields() -> [Int: Value]? {
            var result: [Int: Value] = [:]
            while pos < bytes.count {
                guard let (type, tag) = readHead() else { return nil }
                if type == 11 { break }
                guard let value = readValue(type: type) else { return nil }
                result[tag] = value
            }
            return result
        }

        mutating func readHead() -> (UInt8, Int)? {
            guard pos < bytes.count else { return nil }
            let b = bytes[pos]; pos += 1
            let type = b & 0x0F
            var tag = Int(b >> 4)
            if tag == 15 {
                guard pos < bytes.count else { return nil }
                tag = Int(bytes[pos]); pos += 1
            }
            return (type, tag)
        }

        mutating func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, pos + count <= bytes.count else { return nil }
            defer { pos += count }
            return Array(bytes[pos..<(pos + count)])
        }

        mutating func readIntBytes(_ count: Int) -> Int64? {
            guard let raw = take(count) else { return nil }
            var value: Int64 = raw.first.map { $0 & 0x80 != 0 ? -1 : 0 } ?? 0
            for byte in raw { value = (value << 8) | Int64(byte) }
            return value
        }

        mutating func readValue(type: UInt8) -> Value? {
            switch type {
            case 0: return readIntBytes(1).map(Value.int)
            case 1: return readIntBytes(2).map(Value.int)
            case 2: return readIntBytes(4).map(Value.int)
            case 3: return readIntBytes(8).map(Value.int)
            case 4: return take(4) == nil ? nil : .other
            case 5: return take(8) == nil ? nil : .other
            case 6, 7:
                guard let len = type == 6 ? readIntBytes(1) : readIntBytes(4),
                      let raw = take(Int(len)) else { return nil }
                return .string(String(decoding: raw, as: UTF8.self))
            case 8:
                guard let (countType, countTag) = readHead(), countTag == 0,
                      let count = readCount(type: countType) else { return nil }
                var entries: [String: Value] = [:]
                for _ in 0..<count {
                    guard let (kt, _) = readHead(), let key = readValue(type: kt),
                          case .string(let name) = key,
                          let (vt, _) = readHead(), let value = readValue(type: vt)
                    else { return nil }
                    entries[name] = value
                }
                return .map(entries)
            case 9:
                guard let (countType, countTag) = readHead(), countTag == 0,
                      let count = readCount(type: countType) else { return nil }
                for _ in 0..<count {
                    guard let (et, _) = readHead(), readValue(type: et) != nil else { return nil }
                }
                return .other
            case 10:
                return fields().map(Value.struct)
            case 12:
                return .int(0)
            case 13:
                guard let (elemType, _) = readHead(), elemType == 0,
                      let (countType, countTag) = readHead(), countTag == 0,
                      let count = readCount(type: countType),
                      let raw = take(count) else { return nil }
                return .bytes(Data(raw))
            default:
                return nil
            }
        }

        /// map/list/simplelist 的元素个数（个数 head 的类型由调用方传入）。
        mutating func readCount(type: UInt8) -> Int? {
            guard let value = readValue(type: type),
                  case .int(let count) = value, count >= 0 else { return nil }
            return Int(count)
        }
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
