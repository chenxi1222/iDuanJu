import Foundation
import JavaScriptCore

/// 斗鱼直播客户端。
///
/// 接口移植自 Simple Live (dart_simple_live) 的 `douyu_site.dart`，
/// 2026-12-22 实测全部匿名可用（无需登录 Cookie，仅播放签名需要
/// 本地生成的 did）。
enum DouyuLive {

    // MARK: - 通用请求头

    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    /// 搜索接口用 Edge 变体 UA（与原版一致，普通 UA 会被风控）。
    private static let searchUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51"

    private static func baseHeaders() -> [String: String] {
        ["User-Agent": userAgent, "Referer": "https://www.douyu.com/"]
    }

    /// 房间相关接口：Referer 指向房间页，并带 did Cookie。
    private static func roomHeaders(roomId: String, did: String) -> [String: String] {
        [
            "User-Agent": userAgent,
            "Referer": "https://www.douyu.com/\(roomId)",
            "Cookie": "dy_did=\(did); acf_did=\(did)",
        ]
    }

    /// error 字段存在且不为 0 时抛服务端 msg；部分接口（如 mixList）
    /// 没有 error 字段，此时直接放行。
    private static func checkError(_ json: [String: Any], fallback: String) throws {
        guard json["error"] != nil, liveInt(json["error"]) != 0 else { return }
        let msg = liveStr(json["msg"])
        throw LivePlatformError(msg.isEmpty ? fallback : msg)
    }

    // MARK: - 分类

    /// 三级分类列表（二级=cate1 如娱乐天地，三级=cate2 如户外），
    /// 按二级的返回顺序分组输出，跳过 count=0 的空分类。
    /// id 编码层级：三级 "2_<cate2Id>"、二级 "1_<cate1Id>"，
    /// mixList 两种都能拉（二级即该组全部房间）。
    static func categories() async throws -> [LiveCategoryItem] {
        let json = try await LiveHTTP.json(
            url: "https://m.douyu.com/api/cate/list",
            headers: baseHeaders()
        )
        try checkError(json, fallback: "斗鱼分类加载失败")
        let data = liveDict(json["data"])
        let cate1List = liveArray(data["cate1Info"])
        let cate2List = liveArray(data["cate2Info"])

        var result: [LiveCategoryItem] = []
        var emittedCate2Ids = Set<Int64>()
        for cate1 in cate1List {
            let cate1Id = liveInt(cate1["cate1Id"])
            let cate1Name = liveStr(cate1["cate1Name"])
            for cate2 in cate2List where liveInt(cate2["cate1Id"]) == cate1Id {
                let cate2Id = liveInt(cate2["cate2Id"])
                guard liveInt(cate2["count"]) != 0 else { continue }
                guard emittedCate2Ids.insert(cate2Id).inserted else { continue }
                result.append(LiveCategoryItem(
                    id: "2_\(cate2Id)",
                    name: liveStr(cate2["cate2Name"]),
                    parentName: cate1Name,
                    parentId: "1_\(cate1Id)"
                ))
            }
        }
        // 一级分类表里找不到归属的二级分类也保留，避免整类丢失。
        for cate2 in cate2List {
            let cate2Id = liveInt(cate2["cate2Id"])
            guard liveInt(cate2["count"]) != 0 else { continue }
            guard emittedCate2Ids.insert(cate2Id).inserted else { continue }
            result.append(LiveCategoryItem(
                id: "2_\(cate2Id)",
                name: liveStr(cate2["cate2Name"]),
                parentName: "其他"
            ))
        }
        return result
    }

    // MARK: - 房间列表

    /// category 为 nil 时取推荐列表，否则按 id 层级取房间
    /// （"1_<cate1Id>" 二级全部 / "2_<cate2Id>" 三级）。
    static func rooms(category: LiveCategoryItem?, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let page = max(page, 1)
        if let category {
            // 分类房间：pgcnt 是真实总页数；此接口可能没有 error 字段。
            let json = try await LiveHTTP.json(
                url: "https://www.douyu.com/gapi/rkc/directory/mixList/\(LiveHTTP.enc(category.id))/\(page)",
                headers: baseHeaders()
            )
            try checkError(json, fallback: "斗鱼房间列表加载失败")
            let data = liveDict(json["data"])
            let list = liveArray(data["rl"])
            let pageCount = liveInt(data["pgcnt"])
            return (parseRooms(list), Int64(page) < pageCount)
        } else {
            // 推荐：pgcnt 恒为 0，只能靠本页条数判断是否还有下一页。
            let json = try await LiveHTTP.json(
                url: "https://www.douyu.com/japi/weblist/apinc/allpage/6/\(page)",
                headers: baseHeaders()
            )
            try checkError(json, fallback: "斗鱼推荐列表加载失败")
            let data = liveDict(json["data"])
            let list = liveArray(data["rl"])
            return (parseRooms(list), !list.isEmpty && list.count >= 40)
        }
    }

    /// 推荐/分类接口共用的 rl 解析：只保留 type==1 的直播间
    /// （其余是广告/活动卡片）。
    private static func parseRooms(_ list: [[String: Any]]) -> [LiveRoomItem] {
        var result: [LiveRoomItem] = []
        for item in list {
            guard liveInt(item["type"]) == 1 else { continue }
            let roomId = liveStr(item["rid"])
            guard !roomId.isEmpty else { continue }
            result.append(LiveRoomItem(
                platform: .douyu,
                roomId: roomId,
                title: liveStr(item["rn"]),
                anchor: liveStr(item["nn"]),
                cover: liveStr(item["rs16"]),
                avatar: liveStr(item["av"]),
                online: liveInt(item["ol"]),
                category: liveStr(item["c2name"])
            ))
        }
        return result
    }

    // MARK: - 搜索

    static func search(_ keyword: String, page: Int) async throws
        -> (rooms: [LiveRoomItem], hasMore: Bool)
    {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return ([], false) }
        let page = max(page, 1)
        let pageSize = 20
        let json = try await LiveHTTP.json(
            url: "https://www.douyu.com/japi/search/api/searchShow?kw=\(LiveHTTP.enc(kw))&page=\(page)&pageSize=\(pageSize)",
            headers: [
                "User-Agent": searchUserAgent,
                "Referer": "https://www.douyu.com/search/",
            ]
        )
        try checkError(json, fallback: "斗鱼搜索失败")
        let data = liveDict(json["data"])
        let total = liveInt(data["total"])

        var result: [LiveRoomItem] = []
        for item in liveArray(data["relateShow"]) {
            // 只保留正在直播的房间。
            guard liveInt(item["isLive"]) == 1 else { continue }
            let roomId = liveStr(item["rid"])
            guard !roomId.isEmpty else { continue }
            result.append(LiveRoomItem(
                platform: .douyu,
                roomId: roomId,
                title: liveStr(item["roomName"]),
                anchor: liveStr(item["nickName"]),
                cover: liveStr(item["roomSrc"]),
                avatar: liveStr(item["avatar"]),
                // hot 是 "326.0万" 这类字符串。
                online: liveParseHeat(liveStr(item["hot"])),
                category: liveStr(item["cateName"])
            ))
        }
        return (result, Int64(page * pageSize) < total)
    }

    // MARK: - 播放

    /// 取最高画质档的 HTTP-FLV 流。多线路候选轮换（与虎牙一致）：
    /// cdnsWithName 全部线路（scdn 排最后）逐条取流成候选，同一房间
    /// 连续解析（自动失败重解析 / 手动点重试）取下一条，间隔超过
    /// 10 分钟从第一条重新开始。自动切线由播放器 Failover 触发重解析。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let rid = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else { throw LivePlatformError("斗鱼房间号无效") }
        let did = deviceId()
        let headers = roomHeaders(roomId: rid, did: did)
        let playURL = "https://www.douyu.com/lapi/live/getH5Play/\(LiveHTTP.enc(rid))"

        // 第一步：签名后请求一次，拿到可用线路与画质档位。
        let signed = try await sign(roomId: rid, did: did)
        let info = try await LiveHTTP.postForm(
            url: playURL,
            headers: headers,
            form: "\(signed)&cdn=&rate=-1&ver=Douyu_223061205&iar=1&ive=1&hevc=0&fa=0"
        )
        try checkError(info, fallback: "斗鱼取流失败，房间可能未开播")
        let data = liveDict(info["data"])

        // 线路：scdn 开头的排最后（原版经验，稳定性较差）；按 cdn
        // 代码去重，保留显示名拼进画质名方便手动切换时辨认。
        let cdnItems = liveArray(data["cdnsWithName"])
        let normalCdns = cdnItems.filter {
            !liveStr($0["cdn"]).lowercased().hasPrefix("scdn")
        }
        let scdnCdns = cdnItems.filter {
            liveStr($0["cdn"]).lowercased().hasPrefix("scdn")
        }
        var seenCdns = Set<String>()
        var cdns: [(code: String, name: String)] = []
        for item in normalCdns + scdnCdns {
            let code = liveStr(item["cdn"])
            guard !code.isEmpty, seenCdns.insert(code).inserted else { continue }
            let name = liveStr(item["name"])
            cdns.append((code, name.isEmpty ? code : name))
        }
        if cdns.isEmpty { cdns = [("", "默认线路")] }

        // 画质：按 bit 降序取最高档；没有档位信息时 rate=-1 即最高画质。
        let rates = liveArray(data["multirates"])
            .sorted { liveInt($0["bit"]) > liveInt($1["bit"]) }
        let rate: String
        let qualityName: String
        if let best = rates.first {
            let bestRate = liveStr(best["rate"])
            rate = bestRate.isEmpty ? "-1" : bestRate
            let bestName = liveStr(best["name"])
            qualityName = bestName.isEmpty ? "最高画质" : bestName
        } else {
            rate = "-1"
            qualityName = "最高画质"
        }

        // 第二步：全部线路并发取流成候选（签名约 10 分钟失效，
        // 每条取流前重新签名），按线路顺序轮换返回一条。
        let fetched = await withTaskGroup(
            of: (Int, LivePlayStream?, String?).self
        ) { group in
            for (index, cdn) in cdns.enumerated() {
                group.addTask {
                    do {
                        let stream = try await fetchStream(
                            roomId: rid, did: did, headers: headers,
                            playURL: playURL, cdn: cdn, rate: rate,
                            qualityName: qualityName
                        )
                        return (index, stream, nil)
                    } catch {
                        return (index, nil, error.localizedDescription)
                    }
                }
            }
            var results: [(Int, LivePlayStream?, String?)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }
        }
        var candidates: [LivePlayStream] = []
        var seenURLs = Set<String>()
        var lastError: Error?
        for (_, stream, errorMessage) in fetched {
            if let stream {
                if seenURLs.insert(stream.url.absoluteString).inserted {
                    candidates.append(stream)
                }
            } else if let errorMessage {
                lastError = LivePlatformError(errorMessage)
            }
        }
        if !candidates.isEmpty {
            let index = nextCandidateIndex(roomId: rid, count: candidates.count)
            return candidates[index]
        }
        if let lastError {
            throw lastError
        }
        throw LivePlatformError("斗鱼取流失败，所有线路均不可用")
    }

    /// 单条线路取流：重新签名后按 cdn 代码请求播放地址。
    private static func fetchStream(
        roomId: String, did: String, headers: [String: String],
        playURL: String, cdn: (code: String, name: String),
        rate: String, qualityName: String
    ) async throws -> LivePlayStream {
        let freshSigned = try await sign(roomId: roomId, did: did)
        let json = try await LiveHTTP.postForm(
            url: playURL,
            headers: headers,
            form: "\(freshSigned)&cdn=\(cdn.code)&rate=\(rate)"
        )
        try checkError(json, fallback: "斗鱼取流失败，房间可能未开播")
        let playData = liveDict(json["data"])
        let base = liveStr(playData["rtmp_url"])
        let path = htmlUnescape(liveStr(playData["rtmp_live"]))
        guard !base.isEmpty, !path.isEmpty else {
            throw LivePlatformError("斗鱼未返回播放地址，房间可能未开播")
        }
        var urlString = base.hasSuffix("/") ? base + path : base + "/" + path
        // ws 线路的 expire=300 会让地址很快失效，改成不过期。
        if urlString.contains("expire=300"), urlString.contains("fcdn=ws") {
            urlString += urlString.contains("?") ? "&expire=0" : "?expire=0"
        }
        guard let url = URL(string: urlString) else {
            throw LivePlatformError("斗鱼播放地址无效")
        }
        return LivePlayStream(
            url: url,
            headers: baseHeaders(),
            qualityName: "\(qualityName) · \(cdn.name)"
        )
    }

    /// 同一房间连续解析时轮换候选线路（自动切线/手动重试）；
    /// 间隔超过 10 分钟视为重新进入，从第一条开始。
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

    /// 本地生成的设备 id：32 位小写 hex，首次生成后存 UserDefaults 复用。
    private static func deviceId() -> String {
        let key = "stv.live.douyu.did"
        if let saved = UserDefaults.standard.string(forKey: key),
           saved.count == 32,
           saved.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            return saved
        }
        let did = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        UserDefaults.standard.set(did, forKey: key)
        return did
    }

    /// 拉取房间的混淆签名脚本并在 JavaScriptCore 中执行，
    /// 返回 "v=...&did=...&tt=...&sign=..." 签名串。
    private static func sign(roomId: String, did: String) async throws -> String {
        let json = try await LiveHTTP.json(
            url: "https://www.douyu.com/swf_api/homeH5Enc?rids=\(LiveHTTP.enc(roomId))",
            headers: roomHeaders(roomId: roomId, did: did)
        )
        try checkError(json, fallback: "斗鱼签名脚本获取失败")
        let script = liveStr(liveDict(json["data"])["room\(roomId)"])
        guard !script.isEmpty else {
            throw LivePlatformError("斗鱼签名脚本为空，稍后再试")
        }

        guard let context = JSContext() else {
            throw LivePlatformError("斗鱼签名环境初始化失败")
        }
        // 脚本依赖 CryptoJS.MD5，桥接到原生 MD5 实现。
        let nativeMD5: @convention(block) (String) -> String = { value in
            liveMD5Hex(value)
        }
        context.setObject(nativeMD5, forKeyedSubscript: "__nativeMD5" as NSString)
        context.evaluateScript(
            "var CryptoJS={MD5:function(s){return __nativeMD5(s);}};"
        )
        if let message = jsExceptionMessage(context) {
            throw LivePlatformError("斗鱼签名脚本执行失败：\(message)")
        }
        context.evaluateScript(script)
        if let message = jsExceptionMessage(context) {
            throw LivePlatformError("斗鱼签名脚本执行失败：\(message)")
        }
        guard let function = context.objectForKeyedSubscript("ub98484234"),
              !function.isUndefined, !function.isNull else {
            throw LivePlatformError("斗鱼签名脚本异常，未找到签名函数")
        }
        let tt = String(Int(Date().timeIntervalSince1970))
        guard let result = function.call(withArguments: [roomId, did, tt]) else {
            throw LivePlatformError("斗鱼签名失败，稍后再试")
        }
        if let message = jsExceptionMessage(context) {
            throw LivePlatformError("斗鱼签名脚本执行失败：\(message)")
        }
        guard result.isString,
              let signed = result.toString(),
              signed.contains("sign=") else {
            throw LivePlatformError("斗鱼签名失败，稍后再试")
        }
        return signed
    }

    private static func jsExceptionMessage(_ context: JSContext) -> String? {
        guard let exception = context.exception else { return nil }
        let message = exception.toString() ?? ""
        return message.isEmpty ? "未知错误" : message
    }

    /// rtmp_live 里的基本 HTML 实体还原（&amp; 最后处理，避免二次解码）。
    private static func htmlUnescape(_ s: String) -> String {
        var result = s
        result = result.replacingOccurrences(of: "&lt;", with: "<")
        result = result.replacingOccurrences(of: "&gt;", with: ">")
        result = result.replacingOccurrences(of: "&quot;", with: "\"")
        result = result.replacingOccurrences(of: "&#39;", with: "'")
        result = result.replacingOccurrences(of: "&apos;", with: "'")
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        return result
    }
}
