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

    /// 播放头：UA + Referer（SimpleLive 方式，不带 py 的 identity）。
    private static func mediaHeaders() -> [String: String] {
        [
            "User-Agent": userAgent,
            "Referer": "https://www.douyu.com/",
        ]
    }

    /// 本次运行内手动选的画质档（rate 值）；nil = 默认标准画质。
    /// 不持久化：每次启动都回到默认档，避免测一次高画质后
    /// 以后全是高码率。手动切换只影响本次运行。
    private static var sessionQualityRate: String?

    static func setSessionQuality(rate: String) {
        sessionQualityRate = rate.isEmpty ? nil : rate
    }

    /// 默认标准画质：优先超清（720P），没有超清时最多到蓝光
    /// （1080P），再没有就高清；原画（2K/高码率）只在手动选
    /// 或只剩这一档时才用，避免默认高码率卡画面。
    private static func defaultTierIndex(
        _ tiers: [(rate: String, name: String, bit: Int64)]
    ) -> Int {
        if let want = sessionQualityRate,
           let i = tiers.firstIndex(where: { $0.rate == want }) { return i }
        for keyword in ["超清", "蓝光", "高清", "1080"] {
            if let i = tiers.firstIndex(where: { $0.name.contains(keyword) }) { return i }
        }
        return tiers.indices.min(by: { tiers[$0].bit < tiers[$1].bit }) ?? 0
    }

    /// 回退 SimpleLive (dart_simple_live douyu_site.dart) 取流方式，
    /// 不再用 py/plain 参数与探速降档：
    /// - 签名只算一次（固定 did，见 deviceId），菜单与各线路共用；
    /// - 菜单请求带 rate=-1&ver=Douyu_223061205&iar=1&ive=1&
    ///   hevc=0&fa=0，拿 multirates 与 cdnsWithName；
    /// - 线路按 cdnsWithName 顺序、scdn 开头的排最后；画质默认
    ///   标准档（见 defaultTierIndex），播放器里可手动切换全部
    ///   multirates 档位；逐线路以同一签名 + cdn + rate 取流。
    /// 本 App 是单流接口：候选线路轮换起点随连续重解析（Failover/
    /// 手动重试）前进，等价于 SimpleLive 播放器按 urls 顺序换线；
    /// 选中档全部线路失败时先顺延更低档、再试更高档，不直接报错。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let rid = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else { throw LivePlatformError("斗鱼房间号无效") }
        // 服务端中转优先（py 中转部署在美国 VPS）：直连斗鱼
        // FLV 真机花屏卡顿，中转做 FLV 预取/无缝续播/卡顿换线。
        // 中转失败自动回退下面的直连取流。
        do {
            return try await relayStream(roomId: rid)
        } catch {
            // 诊断期不静默回退：把中转失败原因显示出来。
            throw LivePlatformError("斗鱼中转失败：\(error.localizedDescription)")
        }
        let did = deviceId()
        let headers = roomHeaders(roomId: rid, did: did)
        let playURL = "https://www.douyu.com/lapi/live/getH5Play/\(LiveHTTP.enc(rid))"
        let signed = try await sign(roomId: rid, did: did)

        let menu = try await fetchPlayData(
            headers: headers, playURL: playURL,
            form: "\(signed)&cdn=&rate=-1&ver=Douyu_223061205&iar=1&ive=1&hevc=0&fa=0")

        // 线路：cdnsWithName 顺序，scdn 开头的排最后（SimpleLive 同款）。
        var lines: [(cdn: String, name: String)] = liveArray(menu["cdnsWithName"])
            .map { (cdn: liveStr($0["cdn"]), name: liveStr($0["name"])) }
            .filter { !$0.cdn.isEmpty }
        // ws 线路真机反复缓冲/卡画面，排到 hw/hs 之后（scdn 仍最后）。
        func lineRank(_ cdn: String) -> Int {
            if cdn.hasPrefix("scdn") { return 2 }
            if cdn.hasPrefix("ws") { return 1 }
            return 0
        }
        lines.sort { lineRank($0.cdn) < lineRank($1.cdn) }
        if lines.isEmpty { lines = [(cdn: "", name: "")] }

        // 画质档：multirates 全部保留供手动切换，按 rate 去重。
        var seenRates = Set<String>()
        let tiers: [(rate: String, name: String, bit: Int64)] =
            liveArray(menu["multirates"]).compactMap { row in
                let rate = liveStr(row["rate"])
                guard !rate.isEmpty, seenRates.insert(rate).inserted else { return nil }
                let name = liveStr(row["name"])
                return (rate: rate,
                        name: name.isEmpty ? "画质\(rate)" : name,
                        bit: liveInt(row["bit"]))
            }
        let options = tiers.map { tier in
            LiveQualityOption(
                id: tier.rate, name: tier.name,
                detail: tier.bit > 0
                    ? String(format: "%.1f Mbps", Double(tier.bit) / 1000)
                    : "")
        }
        guard !tiers.isEmpty else {
            // 菜单没给档位时也不要用 rate=-1 的原画流（高码率卡
            // 画面），明确要超清档。
            let data = try await fetchPlayData(
                headers: headers, playURL: playURL,
                form: "\(signed)&cdn=\(lines[0].cdn)&rate=3")
            return try stream(
                from: data, qualityName: "超清", lineName: lines[0].name)
        }
        // 先把档位发给播放器面板，再逐线路取流：取流重试期间
        // 面板也不能是空的。
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: rid, options: options,
                selectedId: tiers[defaultTierIndex(tiers)].rate)
        }

        let startTier = defaultTierIndex(tiers)
        // 尝试顺序：选中档 → 更低档 → 更高档。
        let tierOrder = [startTier]
            + Array((startTier + 1)..<tiers.count)
            + Array((0..<startTier).reversed())
        let startLine = nextCandidateIndex(roomId: rid, count: lines.count)
        let rotated = Array(lines[startLine...]) + Array(lines[..<startLine])
        var lastError: Error?
        for tierIndex in tierOrder {
            let tier = tiers[tierIndex]
            for line in rotated {
                do {
                    let data = try await fetchPlayData(
                        headers: headers, playURL: playURL,
                        form: "\(signed)&cdn=\(line.cdn)&rate=\(tier.rate)")
                    let result = try stream(
                        from: data, qualityName: tier.name, lineName: line.name)
                    await MainActor.run {
                        LiveQualityCenter.shared.publish(
                            roomId: rid, options: options, selectedId: tier.rate)
                    }
                    return result
                } catch {
                    lastError = error
                }
            }
        }
        if let lastError { throw lastError }
        throw LivePlatformError("斗鱼取流失败，房间可能未开播")
    }

    private static func relayStream(roomId rid: String) async throws -> LivePlayStream {
        let rate = sessionQualityRate ?? "3"
        let tiers: [(rate: String, name: String)] = [
            ("0", "原画"), ("4", "蓝光"), ("3", "超清"), ("2", "高清"),
        ]
        await MainActor.run {
            LiveQualityCenter.shared.publish(
                roomId: rid,
                options: tiers.map { LiveQualityOption(id: $0.rate, name: $0.name, detail: "") },
                selectedId: rate)
        }
        let json = try await LiveHTTP.json(
            url: "https://douyu.weidc.cc.cd/start?room=\(LiveHTTP.enc(rid))&rate=\(rate)",
            headers: ["X-STV-Relay": "douyu"])
        let urlString = liveStr(json["url"])
        guard let url = URL(string: urlString), url.host == "douyu.weidc.cc.cd" else {
            throw LivePlatformError("斗鱼中转未返回播放地址")
        }
        let name = tiers.first(where: { $0.rate == rate })?.name ?? "超清"
        return LivePlayStream(url: url, headers: ["X-STV-Relay": "douyu"],
                              qualityName: "\(name) · 中转")
    }

    private static func fetchPlayData(
        headers: [String: String], playURL: String, form: String
    ) async throws -> [String: Any] {
        let json = try await LiveHTTP.postForm(
            url: playURL, headers: headers, form: form)
        try checkError(json, fallback: "斗鱼取流失败，房间可能未开播")
        return liveDict(json["data"])
    }

    private static func stream(
        from playData: [String: Any], qualityName: String, lineName: String
    ) throws -> LivePlayStream {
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
            headers: mediaHeaders(),
            qualityName: lineName.isEmpty ? qualityName : "\(qualityName) · \(lineName)"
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

    /// SimpleLive 固定 did（douyu_sign.dart 同款），不再随机生成。
    private static func deviceId() -> String {
        "10000000000000000000000000001501"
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

